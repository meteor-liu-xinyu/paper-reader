import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';

import '../core/text_util.dart';
import '../data/collab_mutations.dart';
import '../data/database.dart';
import '../data/local_identity.dart';
import '../data/file_store.dart';
import 'group_data.dart';

/// 协作主机：把本机的某个小组变成局域网内可加入的共享空间。
///
/// 它不是"文件服务器"也不是"同步服务"，只回答三个问题：
/// 这个邀请码对应哪个组；这台设备在组里是谁；这个组现在有什么。
/// 组主开着它，其他人在同一 Wi-Fi 下用邀请码加入，随后看到的是同一个组。
///
/// 安全边界写清楚：明文 HTTP、邀请码即口令、无 TLS、无会话。
/// 它挡的是同网段的误连，不是有备而来的攻击。仅用于课堂演示。
class GroupHost {
  GroupHost({required this.db, required this.store});

  final AppDatabase db;
  final FileStore store;

  HttpServer? _server;

  bool get running => _server != null;

  int? get port => _server?.port;

  static const defaultPort = 8787;

  /// 绑定全部 IPv4 接口。端口被占用时向上抛 SocketException，由界面提示。
  Future<void> start({int port = defaultPort}) async {
    if (_server != null) return;
    final server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    _server = server;
    server.listen(_handle, onError: (_) {});
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  /// 本机在局域网里的 IPv4 地址，多网卡时取第一个可用的。
  static Future<String?> localIpv4() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final interface in interfaces) {
        for (final address in interface.addresses) {
          if (!address.address.startsWith('169.254.')) return address.address;
        }
      }
    } catch (_) {
      // 桌面沙箱可能不允许枚举网卡，返回 null 由界面提示手填。
    }
    return null;
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    response.headers.set('Cache-Control', 'no-store');
    try {
      switch ('${request.method} ${request.uri.path}') {
        case 'GET /ping':
          _json(response, HttpStatus.ok, {
            'app': 'paper_reader',
            'schema': db.schemaVersion,
          });

        // 报到：成员第一次进来时还没有身份，这一步之后才有。
        case 'POST /join':
          await _join(request, response);

        case 'GET /group/data':
          final peer = await _authenticate(request);
          if (peer == null) return _deny(response);
          await _sendGroup(response, peer);

        case 'POST /group/data':
          final peer = await _authenticate(request);
          if (peer == null) return _deny(response);
          await _receiveGroup(request, response, peer);

        case 'GET /group/files':
          final peer = await _authenticate(request);
          if (peer == null) return _deny(response);
          _json(response, HttpStatus.ok, {
            'files': (await groupPdfPaths(db, peer.groupId))
                .where((rel) => _exists(rel))
                .toList(),
          });

        case 'GET /file':
          final peer = await _authenticate(request);
          if (peer == null) return _deny(response);
          await _sendFile(request, response, peer.groupId);

        case 'POST /file':
          final peer = await _authenticate(request);
          if (peer == null) return _deny(response);
          await _receiveFile(request, response, peer.groupId);

        default:
          _json(response, HttpStatus.notFound, {'error': 'unknown route'});
      }
    } catch (e) {
      _json(response, HttpStatus.internalServerError, {'error': '$e'});
    } finally {
      await response.close();
    }
  }

  // ---------------------------------------------------------------- 报到

  Future<void> _join(HttpRequest request, HttpResponse response) async {
    final code = request.headers.value('x-collab-code');
    if (code == null || code.isEmpty) {
      await request.drain<void>();
      return _json(response, HttpStatus.unauthorized, {'error': '缺少邀请码'});
    }
    final body = await _readJson(request);
    final uuid = '${body['clientUuid'] ?? ''}'.trim();
    if (uuid.isEmpty) {
      return _json(response, HttpStatus.badRequest, {'error': '缺少设备标识'});
    }

    final group = await (db.select(db.readingGroups)
          ..where((t) =>
              t.inviteCode.equals(code.trim().toUpperCase()) &
              t.archivedAt.isNull()))
        .getSingleOrNull();
    if (group == null) {
      return _json(
          response, HttpStatus.notFound, {'error': '邀请码无效，或小组已解散'});
    }

    // 没报名就按设备标识给个能区分的名字。默认成「我」会让组里出现两个
    // 一模一样的「我」，成员列表立刻失去意义。
    final wanted = '${body['displayName'] ?? ''}'.trim().isEmpty
        ? '设备${uuid.length >= 4 ? uuid.substring(0, 4).toUpperCase() : ''}'
        : '${body['displayName']}'.trim();
    final now = DateTime.now();

    var user = await (db.select(db.users)
          ..where((t) => t.clientUuid.equals(uuid)))
        .getSingleOrNull();

    // 组主只能是主机自己。请求要是被解析成组主，说明这台设备和主机共用同一个
    // client_uuid——同一台设备加入自己主持的小组，或身份行被整库复制过。
    // 继续往下走会把主机自己那行改成对方的名字，成员表也只剩一行：组里出现
    // 一个"名字是对方、权限是组主"的人，且原组主不可恢复，只能重建小组。
    if (user != null && user.id == group.ownerId) {
      return _json(response, HttpStatus.conflict, {
        'error': '这台设备被识别成组主（身份标识与主机相同），不能加入。'
            '请换一台设备加入，不要在主机上加入自己主持的小组。',
      });
    }

    if (user == null) {
      final id = await _newUserId(body['preferredUserId']);
      final name = await _dedupeName(wanted, null);
      final color = kIdentityColors[id % kIdentityColors.length];
      await db.into(db.users).insert(UsersCompanion.insert(
            id: Value(id),
            displayName: name,
            nameNorm: personNameKey(name),
            avatarColor: Value(color),
            clientUuid: Value(uuid),
          ));
      user = await (db.select(db.users)..where((t) => t.id.equals(id)))
          .getSingle();
    } else if (user.displayName != wanted) {
      // 改名要避开组内已有的重名，否则 name_norm 唯一索引会把整步挡掉。
      final name = await _dedupeName(wanted, user.id);
      await (db.update(db.users)..where((t) => t.id.equals(user!.id))).write(
        UsersCompanion(
          displayName: Value(name),
          nameNorm: Value(personNameKey(name)),
        ),
      );
      user = await (db.select(db.users)..where((t) => t.id.equals(user!.id)))
          .getSingle();
    }

    final member = await (db.select(db.groupMembers)
          ..where((t) => t.groupId.equals(group.id) & t.userId.equals(user!.id)))
        .getSingleOrNull();
    if (member == null) {
      await db.into(db.groupMembers).insert(GroupMembersCompanion.insert(
            groupId: group.id,
            userId: user.id,
            role: 'editor',
            joinedAt: Value(now),
          ));
    } else if (member.revokedAt != null) {
      await (db.update(db.groupMembers)
            ..where(
                (t) => t.groupId.equals(group.id) & t.userId.equals(user!.id)))
          .write(GroupMembersCompanion(
        revokedAt: const Value(null),
        role: const Value('editor'),
        joinedAt: Value(now),
      ));
    } else {
      // 已在组内：幂等，不重复记活动。
      return _json(response, HttpStatus.ok, await _joinPayload(group, user));
    }

    await db.recordLog(
      kind: 'join',
      groupId: group.id,
      actorId: user.id,
      summary: '加入了小组「${group.name}」',
    );

    _json(response, HttpStatus.ok, await _joinPayload(group, user));
  }

  Future<Map<String, Object?>> _joinPayload(
      ReadingGroup group, User user) async {
    final groupId = group.id;
    final userId = user.id;
    return {
      'groupId': groupId,
      'groupName': group.name,
      'userId': userId,
      'displayName': user.displayName,
      // 客户端据此把自己的自增 id 整体挪到本设备的区段，避免与主机对撞。
      'idBase': userId >= 1000000 ? (userId ~/ 1000000) * 1000000 : 0,
      'snapshot': await dumpGroupData(db, groupId),
      'missingFiles': await _missingFiles(groupId),
    };
  }

  /// 下一台设备的 id 段起点。主机占 0 段，第一台加入的设备从 1,000,000 起。
  Future<int> _nextIdBase() async {
    final row = await db
        .customSelect('SELECT COALESCE(MAX(id), 0) AS max_id FROM users')
        .getSingle();
    final maxId = (row.data['max_id'] as num?)?.toInt() ?? 0;
    if (maxId < 1000000) return 1000000;
    return ((maxId ~/ 1000000) + 1) * 1000000;
  }

  /// 给新成员分配 user id。
  ///
  /// 优先沿用对方自报的 id：那台设备可能加过别的小组，本机行早已落在某个
  /// 百万段里，硬塞一个新的会让"设置里的 localUserId"和"库里的行"错位，
  /// 之后它推上来的写全被当成别人。只有该 id 已被占用才另开一段。
  Future<int> _newUserId(Object? preferred) async {
    final wanted = preferred is num ? preferred.toInt() : null;
    if (wanted != null && wanted >= 1000000) {
      final taken = await (db.select(db.users)..where((t) => t.id.equals(wanted)))
          .getSingleOrNull();
      if (taken == null) return wanted;
    }
    return (await _nextIdBase()) + 1;
  }

  Future<String> _dedupeName(String name, int? self) async {
    final rows = await db
        .customSelect('SELECT id, name_norm FROM users WHERE deleted_at IS NULL')
        .get();
    final taken = <String>{
      for (final row in rows)
        if (row.data['id'] != self) row.data['name_norm'] as String,
    };
    var candidate = name;
    var suffix = 2;
    while (taken.contains(personNameKey(candidate))) {
      candidate = '$name $suffix';
      suffix++;
    }
    return candidate;
  }

  // ---------------------------------------------------------------- 组数据

  Future<void> _sendGroup(HttpResponse response, _Peer peer) async {
    _json(response, HttpStatus.ok, {
      'snapshot': await dumpGroupData(db, peer.groupId),
      'missingFiles': await _missingFiles(peer.groupId),
    });
  }

  Future<void> _receiveGroup(
      HttpRequest request, HttpResponse response, _Peer peer) async {
    final body = await _readJson(request);
    final tables = body['tables'];
    final result = tables is Map<String, dynamic>
        ? await applyGroupData(db, tables,
            groupId: peer.groupId, actorId: peer.userId)
        : GroupApplyResult.empty();

    _json(response, HttpStatus.ok, {
      'applied': result.applied,
      'skipped': result.skipped,
      'errors': result.errors,
      'snapshot': await dumpGroupData(db, peer.groupId),
      'missingFiles': await _missingFiles(peer.groupId),
    });
  }

  /// 组内附件里，本机还没有字节的那些。客户端据此只上传缺的。
  Future<List<String>> _missingFiles(int groupId) async {
    final rels = await groupPdfPaths(db, groupId);
    return [
      for (final rel in rels)
        if (!await store.exists(rel)) rel,
    ];
  }

  bool _exists(String rel) => File(store.absolutePath(rel)).existsSync();

  // ---------------------------------------------------------------- 文件

  Future<void> _sendFile(
      HttpRequest request, HttpResponse response, int groupId) async {
    final rel = request.uri.queryParameters['rel'];
    if (rel == null || !await _ownsFile(groupId, rel)) {
      return _json(response, HttpStatus.forbidden, {'error': '不属于本组的文件'});
    }
    final file = File(store.absolutePath(rel));
    if (!await file.exists()) {
      return _json(response, HttpStatus.notFound, {'error': '文件不存在'});
    }
    response.headers.contentType = ContentType('application', 'pdf');
    response.contentLength = await file.length();
    await response.addStream(file.openRead());
  }

  Future<void> _receiveFile(
      HttpRequest request, HttpResponse response, int groupId) async {
    final rel = request.uri.queryParameters['rel'];
    if (rel == null || !await _ownsFile(groupId, rel)) {
      await request.drain<void>();
      return _json(response, HttpStatus.forbidden, {'error': '不属于本组的文件'});
    }
    final target = File(store.absolutePath(rel));
    if (await target.exists()) {
      await request.drain<void>();
      return _json(response, HttpStatus.ok, {'skipped': true});
    }
    await target.parent.create(recursive: true);
    final temp = File('${target.path}.collab.tmp');
    try {
      final sink = temp.openWrite();
      try {
        await sink.addStream(request);
      } finally {
        await sink.close();
      }
      // 别信客户端：魔数不对就丢弃，避免把任意文件塞进仓库。
      if (!await _looksLikePdf(temp)) {
        await temp.delete();
        return _json(response, HttpStatus.badRequest, {'error': '不是 PDF'});
      }
      await temp.rename(target.path);
      _json(response, HttpStatus.ok, {'stored': true});
    } catch (e) {
      if (await temp.exists()) await temp.delete();
      _json(response, HttpStatus.internalServerError, {'error': '$e'});
    }
  }

  /// 只允许组内 PDF：挡住 `..` 穿越，也挡住"拿邀请码来读我的私人论文"。
  Future<bool> _ownsFile(int groupId, String rel) async {
    if (!rel.startsWith('pdf/') || rel.contains('..')) return false;
    final paths = await groupPdfPaths(db, groupId);
    return paths.contains(rel);
  }

  Future<bool> _looksLikePdf(File file) async {
    final handle = await file.open();
    try {
      final head = await handle.read(5);
      return head.length == 5 && String.fromCharCodes(head) == '%PDF-';
    } finally {
      await handle.close();
    }
  }

  // ---------------------------------------------------------------- 鉴权

  Future<_Peer?> _authenticate(HttpRequest request) async {
    final code = request.headers.value('x-collab-code');
    final uuid = request.headers.value('x-collab-device');
    if (code == null || uuid == null || uuid.isEmpty) return null;

    final group = await (db.select(db.readingGroups)
          ..where((t) =>
              t.inviteCode.equals(code.trim().toUpperCase()) &
              t.archivedAt.isNull()))
        .getSingleOrNull();
    if (group == null) return null;

    final user = await (db.select(db.users)
          ..where((t) => t.clientUuid.equals(uuid)))
        .getSingleOrNull();
    if (user == null) return null;

    final member = await (db.select(db.groupMembers)
          ..where((t) =>
              t.groupId.equals(group.id) &
              t.userId.equals(user.id) &
              t.revokedAt.isNull()))
        .getSingleOrNull();
    if (member == null) return null;

    return _Peer(groupId: group.id, userId: user.id);
  }

  void _deny(HttpResponse response) => _json(
      response, HttpStatus.unauthorized, {'error': '邀请码或成员身份无效'});

  // ---------------------------------------------------------------- 工具

  Future<Map<String, dynamic>> _readJson(HttpRequest request) async {
    final text = await utf8.decoder.bind(request).join();
    if (text.trim().isEmpty) return const {};
    final decoded = jsonDecode(text);
    return decoded is Map<String, dynamic> ? decoded : const {};
  }

  void _json(HttpResponse response, int status, Object? body) {
    response.statusCode = status;
    response.headers.contentType =
        ContentType('application', 'json', charset: 'utf-8');
    response.write(jsonEncode(body));
  }
}

class _Peer {
  const _Peer({required this.groupId, required this.userId});

  final int groupId;
  final int userId;
}
