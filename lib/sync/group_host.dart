import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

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

  /// 单个 JSON 请求体上限。快照与提交都在百 KB 量级，2MB 已足够宽裕。
  /// 超限直接拒绝，避免同网段设备把整段 body 读进内存。
  static const int maxJsonBytes = 2 * 1024 * 1024;

  /// 单个 PDF 上限。与导入层的体积限制同一量级；超过的附件同步不了，
  /// 但绝不能让它变成内存/磁盘打满的入口。
  static const int maxUploadBytes = 512 * 1024 * 1024;

  /// 绑定全部 IPv4 接口。端口被占用时向上抛 SocketException，由界面提示。
  Future<void> start({int port = defaultPort}) async {
    if (_server != null) return;
    final server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    // 半开连接不能一直占着：30 秒没有新请求就回收，避免同网段的空闲
    // /半死连接堆积到把服务端拖死。
    server.idleTimeout = const Duration(seconds: 30);
    // 传的是 PDF 与 JSON，压缩只会增加 CPU 与内存占用，没有收益。
    server.autoCompress = false;
    _server = server;
    server.listen(_handle, onError: (_) {});
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  /// 本机在局域网里的 IPv4 地址，多网卡时优先选其他设备真能访问到的那块。
  ///
  /// 两个真实踩过的坑：
  /// 1. Windows 上装了 Hyper-V / WSL / Docker 时，会多出 `vEthernet (Default Switch)`
  ///    这类虚拟网卡，而且在网卡枚举里常常排在 WLAN 前面。若直接取第一个地址，
  ///    二维码里的主机地址会变成 172.x 的虚拟网段，手机扫码必然连不上。
  /// 2. 两台设备不在同一 Wi-Fi（如校园网开了客户端隔离）时，常用 Tailscale 组网；
  ///    此时本机有 100.64.0.0/10 的地址，手机只能通过它连过来。
  ///
  /// 所以优先级：Tailscale/组网地址 > Wi-Fi > 有线/移动数据 > 其它；
  /// Hyper-V/WSL/Docker/VMware 等虚拟网卡只作为实在没有别的地址时的兜底。
  static Future<String?> localIpv4() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      return pickLanIpv4([
        for (final i in interfaces)
          (name: i.name, addresses: [for (final a in i.addresses) a.address]),
      ]);
    } catch (_) {
      // 桌面沙箱可能不允许枚举网卡，返回 null 由界面提示手填。
    }
    return null;
  }

  /// 从网卡列表里挑一个对外可达的 IPv4；纯函数，便于单测。
  ///
  /// 规则：跳过链路本地地址；Tailscale/组网地址优先（手机跨网也能连），
  /// 其次 Wi-Fi，再其次有线/移动数据；Hyper-V、WSL、Docker、VMware 等
  /// 虚拟网卡垫底（仅当没有别的地址时才用）。
  static String? pickLanIpv4(
      List<({String name, List<String> addresses})> interfaces) {
    String? best;
    var bestScore = -1;
    for (final iface in interfaces) {
      final score = _interfaceScore(iface.name);
      for (final ip in iface.addresses) {
        if (ip.startsWith('169.254.') || ip == '0.0.0.0') continue;
        final total = score + _addressBoost(iface.name, ip);
        if (total > bestScore) {
          best = ip;
          bestScore = total;
        }
      }
    }
    return best;
  }

  /// Tailscale（100.64.0.0/10）与常见组网网卡优先；其余保持网卡类型排序。
  static int _addressBoost(String name, String ip) {
    final n = name.toLowerCase();
    if (n.contains('tailscale') ||
        n.contains('zerotier') ||
        n.contains('wireguard')) {
      return 10;
    }
    final parts = ip.split('.');
    if (parts.length == 4) {
      final a = int.tryParse(parts[0]);
      final b = int.tryParse(parts[1]);
      if (a == 100 && b != null && b >= 64 && b <= 127) return 10;
    }
    return 0;
  }

  static int _interfaceScore(String name) {
    final n = name.toLowerCase();
    // 先认虚拟网卡：Windows 的 vEthernet 名字里也含 ethernet，必须先排除。
    if (n.contains('vethernet') ||
        n.contains('hyper-v') ||
        n.contains('default switch') ||
        n.contains('vmware') ||
        n.contains('vmnet') ||
        n.contains('vbox') ||
        n.contains('virtualbox') ||
        n.contains('docker') ||
        n.contains('wsl')) {
      return 0;
    }
    if (n.contains('wlan') ||
        n.contains('wi-fi') ||
        n.contains('wifi') ||
        n.contains('wireless') ||
        n.contains('wlp')) {
      return 3;
    }
    if (n.contains('ethernet') ||
        n.contains('以太网') ||
        n.contains('eth') ||
        n.contains('rmnet') ||
        n.contains('cellular') ||
        n.contains('wwan')) {
      return 2;
    }
    if (n.contains('tailscale') ||
        n.contains('zerotier') ||
        n.contains('tun') ||
        n.contains('utun') ||
        n.contains('ppp')) {
      return 1;
    }
    return 1;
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
    } on _RequestError catch (e) {
      // 预期内的拒绝：消息是我们自己写的，可以回给对端。
      await _tryJson(response, e.status, {'error': e.message});
    } catch (e, stack) {
      // 异常原文可能含文件路径、SQL、内部状态，只留在服务端日志里，
      // 对端统一收到通用错误。
      stderr.writeln('group host error: $e\n$stack');
      await _tryJson(response, HttpStatus.internalServerError,
          {'error': '主机内部错误'});
    } finally {
      // 对端可能已断开、请求体也没读完；close 报错不应把整轮请求变成
      // 未捕获异常。
      try {
        await response.close();
      } catch (_) {
        // 连接已由底层关闭，忽略。
      }
    }
  }

  // ---------------------------------------------------------------- 报到

  Future<void> _join(HttpRequest request, HttpResponse response) async {
    final code = request.headers.value('x-collab-code');
    if (code == null || code.isEmpty) {
      await _drainQuietly(request);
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

    // 被移出的成员不能凭邀请码复活。撤销是组主的决定，邀请码只是准入
    // 凭证；在这里清墓碑会把"移出"变成一次无效操作。必须在改名/建行之前
    // 判定，避免先把对方的名字改回组里。
    final existingMember = user == null
        ? null
        : await (db.select(db.groupMembers)
              ..where((t) =>
                  t.groupId.equals(group.id) & t.userId.equals(user!.id)))
            .getSingleOrNull();
    if (existingMember?.revokedAt != null) {
      return _json(response, HttpStatus.forbidden, {
        'error': '你已被移出该小组，需组主重新邀请后才能加入',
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

    final member = existingMember ??
        await (db.select(db.groupMembers)
              ..where((t) =>
                  t.groupId.equals(group.id) & t.userId.equals(user!.id)))
            .getSingleOrNull();
    if (member == null) {
      await db.into(db.groupMembers).insert(GroupMembersCompanion.insert(
            groupId: group.id,
            userId: user.id,
            role: 'editor',
            joinedAt: Value(now),
          ));
    } else {
      // 已在组内（只可能是活跃成员，revoked 上面已拒绝）：幂等，不重复记活动。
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
    // 这是"主机应用成员数据"的路径：角色校验必须开。成员应用主机快照走
    // GroupPeer 里 actorId 为空的调用，不经过这里。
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
      await _drainQuietly(request);
      return _json(response, HttpStatus.forbidden, {'error': '不属于本组的文件'});
    }
    final target = File(store.absolutePath(rel));
    if (await target.exists()) {
      await _drainQuietly(request);
      return _json(response, HttpStatus.ok, {'skipped': true});
    }

    // contentLength 先于任何落盘动作检查：声明值就超限的请求根本不该开始
    // 接收字节。chunked 上传（-1）稍后按实际收到的字节数兜底。
    final declared = request.contentLength;
    if (declared > maxUploadBytes) {
      await _drainQuietly(request);
      throw _RequestError(HttpStatus.requestEntityTooLarge, '文件过大，主机拒收');
    }
    // 附件行登记过 byte_size：声明值与登记值不符的请求直接拒绝，避免把
    // "内容与行对不上"的字节写进库。取不到登记值（老行/无行）时跳过。
    final registered = await _registeredByteSize(rel);
    if (registered != null && declared >= 0 && declared != registered) {
      await _drainQuietly(request);
      throw _RequestError(
          HttpStatus.badRequest, '文件大小与登记不符，主机拒收');
    }

    await target.parent.create(recursive: true);
    final temp = File('${target.path}.collab.tmp');
    final sink = temp.openWrite();
    var received = 0;
    var tooLarge = false;
    try {
      try {
        // 手写循环而不是 addStream：chunked 上传没有 contentLength 可查，
        // 只有边收边计数才能在越界时立刻停手，而不是先写满磁盘。
        await for (final chunk in request) {
          received += chunk.length;
          if (received > maxUploadBytes) {
            tooLarge = true;
            break;
          }
          sink.add(chunk);
        }
      } finally {
        await sink.close();
      }
    } catch (_) {
      // 对端中途断开：临时文件不能留在仓库里。
      await _deleteQuietly(temp);
      rethrow;
    }
    if (tooLarge) {
      await _deleteQuietly(temp);
      throw _RequestError(HttpStatus.requestEntityTooLarge, '文件过大，主机拒收');
    }
    if (registered != null && received != registered) {
      await _deleteQuietly(temp);
      throw _RequestError(
          HttpStatus.badRequest, '文件大小与登记不符，主机拒收');
    }

    try {
      // 别信客户端：魔数不对就丢弃，避免把任意文件塞进仓库。
      if (!await _looksLikePdf(temp)) {
        await temp.delete();
        return _json(response, HttpStatus.badRequest, {'error': '不是 PDF'});
      }
      await temp.rename(target.path);
      _json(response, HttpStatus.ok, {'stored': true});
    } catch (_) {
      await _deleteQuietly(temp);
      rethrow;
    }
  }

  /// `attachments.byte_size`：用于校验上传内容是否与登记一致。
  /// 主机本地查，不依赖对端声明。
  Future<int?> _registeredByteSize(String rel) async {
    final rows = await db.customSelect(
      'SELECT byte_size FROM attachments '
      'WHERE rel_path = ? AND deleted_at IS NULL LIMIT 1',
      variables: [Variable<String>(rel)],
    ).get();
    final value = rows.isEmpty ? null : rows.first.data['byte_size'];
    return value is num ? value.toInt() : null;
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

  /// 鉴权：邀请码 + 设备标识 -> 活跃成员。
  ///
  /// `client_uuid` **只从主机本地 `users` 表读取**，不依赖任何快照内容；
  /// [dumpGroupData] 也因此不下发这一列（下发了就等于把别人的设备凭据
  /// 交给任一成员）。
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

  /// 读 JSON 请求体，带上限。
  ///
  /// 不用 `utf8.decoder.bind(request).join()`：那会先把整个 body 收进内存，
  /// 同网段任何一台设备发一个超大 body 就能把主机内存打满。这里先看声明
  /// 长度，再边读边计数，超限立刻中止并返回 413。
  Future<Map<String, dynamic>> _readJson(HttpRequest request) async {
    final declared = request.contentLength;
    if (declared > maxJsonBytes) {
      await _drainQuietly(request);
      throw _RequestError(HttpStatus.requestEntityTooLarge, '请求体过大');
    }
    final builder = BytesBuilder(copy: false);
    var tooLarge = false;
    await for (final chunk in request) {
      if (builder.length + chunk.length > maxJsonBytes) {
        tooLarge = true;
        break;
      }
      builder.add(chunk);
    }
    if (tooLarge) {
      throw _RequestError(HttpStatus.requestEntityTooLarge, '请求体过大');
    }
    final bytes = builder.takeBytes();
    if (bytes.isEmpty) return const {};
    final Object? decoded;
    try {
      final text = utf8.decode(bytes);
      if (text.trim().isEmpty) return const {};
      decoded = jsonDecode(text);
    } on FormatException {
      throw _RequestError(HttpStatus.badRequest, '请求体不是合法 JSON');
    }
    return decoded is Map<String, dynamic> ? decoded : const {};
  }

  /// 丢弃还没读的请求体。有超时：对端若只发声明长度不发字节，
  /// 不能把主机的处理线程挂在这里。
  Future<void> _drainQuietly(HttpRequest request) async {
    try {
      await request.drain<void>().timeout(const Duration(seconds: 5));
    } catch (_) {
      // 对端已断开或发不完：交给 HttpServer 关闭连接。
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 临时文件删不掉不影响响应；下次同路径上传会覆盖它。
    }
  }

  void _json(HttpResponse response, int status, Object? body) {
    response.statusCode = status;
    response.headers.contentType =
        ContentType('application', 'json', charset: 'utf-8');
    response.write(jsonEncode(body));
  }

  /// 错误路径写响应：连接可能已被对端关闭，写失败不能盖掉原始错误。
  Future<void> _tryJson(HttpResponse response, int status, Object? body) async {
    try {
      _json(response, status, body);
    } catch (_) {
      // 响应头已经发出去或连接已断，忽略。
    }
  }
}

/// 预期内的请求拒绝：带上 HTTP 状态码与可回给对端的消息。
class _RequestError implements Exception {
  const _RequestError(this.status, this.message);

  final int status;
  final String message;
}

class _Peer {
  const _Peer({required this.groupId, required this.userId});

  final int groupId;
  final int userId;
}
