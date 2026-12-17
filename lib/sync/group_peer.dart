import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Variable;

import '../core/annotation_anchor.dart';
import '../core/text_util.dart';
import '../data/database.dart';
import '../data/file_store.dart';
import 'collab_link.dart';
import 'group_data.dart';

/// 协作失败类别：让界面的处理决定（重试 / 结束协作 / 提示改地址）不必
/// 解析中文消息。`refused` 与 `timeout` 都是网络层问题（可重试/改地址），
/// `unauthorized`/`forbidden` 是身份问题（继续重试没有意义）。
enum CollabFailure { refused, timeout, unauthorized, forbidden, other }

/// 协作失败。消息直接面向用户，不做技术包装。
class CollabException implements Exception {
  CollabException(
    this.message, {
    this.statusCode,
    this.failure = CollabFailure.other,
  });

  final String message;

  /// HTTP 状态码。401 表示"邀请码失效 / 已被移出小组"，
  /// 与网络不可达要分开处理——后者会自动重试，前者应当结束协作。
  final int? statusCode;

  /// 失败类别，供 UI 决定下一步动作。
  final CollabFailure failure;

  @override
  String toString() => message;
}

/// 报到结果：我在这个组里的身份，以及组里现有的内容。
class JoinResult {
  const JoinResult({
    required this.groupId,
    required this.groupName,
    required this.displayName,
    required this.userId,
    required this.idBase,
    required this.pulled,
    required this.downloaded,
    required this.warnings,
  });

  final int groupId;
  final String groupName;
  final String displayName;
  final int userId;
  final int idBase;
  final int pulled;
  final int downloaded;
  final List<String> warnings;
}

/// 一轮协作往返的统计。界面只在出错时用它说话。
class CollabRound {
  const CollabRound({
    required this.pushed,
    required this.pulled,
    required this.downloaded,
    required this.uploaded,
    required this.warnings,
  });

  final int pushed;
  final int pulled;
  final int downloaded;
  final int uploaded;
  final List<String> warnings;
}

/// 协作参与者：加入某个组，并与之保持内容一致。
///
/// 每次 [roundTrip] 做四件事，顺序不能改：
/// 1. 把自己写的东西交上去（避免本地旧副本覆盖别人刚改的内容）；
/// 2. 拿回组的最新全貌并写入本地；
/// 3. 补下本地缺的 PDF；
/// 4. 补上主机缺的 PDF。
class GroupPeer {
  GroupPeer({
    required this.db,
    required this.store,
    this.localUserId = 1,
  });

  final AppDatabase db;
  final FileStore store;

  /// 本机身份在 `users` 表里的 id。首次报到时会随 id 区段一起迁移。
  int localUserId;

  static const defaultPort = 8787;

  /// 单轮 HTTP 请求的超时。半死 TCP（对端拔网线/休眠）不会主动发 RST，
  /// 没有超时的话 `roundTrip` 会永远挂在这一步，协作界面也就永远"忙"。
  static const _requestTimeout = Duration(seconds: 30);

  /// 文件传输单独放宽：大 PDF 在慢速 Wi-Fi 上 30 秒传不完是正常的。
  static const _fileTimeout = Duration(seconds: 120);

  static const _connectTimeout = Duration(seconds: 6);

  /// 把用户输入（`192.168.1.5`、`192.168.1.5:8787`、`http://…`）规范化为基地址。
  static Uri parseAddress(String input) {
    var text = input.trim();
    if (text.isEmpty) throw CollabException('请填写主机地址');
    if (!text.contains('://')) text = 'http://$text';
    final uri = Uri.tryParse(text);
    if (uri == null || uri.host.isEmpty) {
      throw CollabException('地址格式不对，应形如 192.168.1.5:8787');
    }
    return uri.hasPort ? uri : uri.replace(port: defaultPort);
  }

  Future<void> probe(Uri base) async {
    final body = await _getJson(base, '/ping');
    if (body['app'] != 'paper_reader') {
      throw CollabException('对面不是 Paper Reader 主机');
    }
  }

  /// 用邀请码加入主机上的小组。
  ///
  /// 报到会在主机侧建立（或复用）我的身份，并把本机自增 id 整体挪到
  /// 属于这台设备的区段——两台设备都用 id = 1 起步，不挪开就会互相覆盖。
  Future<JoinResult> join(
    Uri base, {
    required String code,
    required String displayName,
    void Function(String step)? onStep,
  }) async {
    onStep?.call('连接主机');
    final uuid = await _localUuid();
    if (uuid.isEmpty) throw CollabException('本机身份尚未初始化');

    onStep?.call('报到');
    final body = await _postJson(
      base,
      '/join',
      {
        'clientUuid': uuid,
        'displayName': displayName,
        // 本机行已经在自己的 id 段里（加过别的小组），让主机沿用这个 id。
        // 否则主机另发一个号，库里的行和设置里的 localUserId 就错位了。
        if (localUserId >= 1000000) 'preferredUserId': localUserId,
      },
      code: code,
    );
    final groupId = (body['groupId'] as num?)?.toInt();
    final userId = (body['userId'] as num?)?.toInt();
    final idBase = (body['idBase'] as num?)?.toInt() ?? 0;
    if (groupId == null || userId == null) {
      throw CollabException('主机返回的组信息不完整');
    }
    // 主机没给 id 段 = 它把这个身份认成了本机自己的一条历史用户行，而不是
    // 一台新设备。常见于"在主机上加入自己主持的小组"。继续下去本机会以别人的
    // 身份推写，且没有迁移 id，直接中止比半截加入好。
    if (idBase == 0) {
      throw CollabException(
          '主机把本机认成了它自己的一个用户身份，加入已中止。'
          '请确认填的是对方设备的地址，而不是自己的。');
    }
    final warnings = <String>[];

    // 只在第一次加入时迁移：已经把 id 挪到本设备区段后再挪一次，会撞上
    // 上一轮的自己（同一张表里两段 id 不重叠，但引用关系会断）。
    if (idBase > 0 && localUserId < 1000000) {
      onStep?.call('准备本机空间');
      await relocateLocalIds(idBase);
      localUserId = idBase + 1;
    }

    // 本机默认叫「我」，而主机自己那行也叫「我」。不改名的话，
    // 两行在 `users.name_norm` 的唯一索引上直接撞车，整批写入从第一步就失败。
    final remoteName = '${body['displayName'] ?? displayName}'.trim();
    if (remoteName.isNotEmpty) {
      await db.customStatement(
        'UPDATE users SET display_name = ?, name_norm = ? WHERE id = ?',
        [remoteName, personNameKey(remoteName), localUserId],
      );
    }

    onStep?.call('载入小组内容');
    final snapshot = body['snapshot'];
    final applied = snapshot is Map<String, dynamic>
        ? await applyGroupData(db, snapshot, groupId: groupId)
        : GroupApplyResult.empty();
    warnings.addAll(applied.errors);
    await _protectIdSpace();

    onStep?.call('下载 PDF');
    final downloaded = await _downloadMissing(
      base,
      code: code,
      uuid: uuid,
      snapshot: snapshot,
    );

    return JoinResult(
      groupId: groupId,
      groupName: '${body['groupName'] ?? ''}',
      displayName: '${body['displayName'] ?? displayName}',
      userId: userId,
      idBase: idBase,
      pulled: applied.applied,
      downloaded: downloaded,
      warnings: warnings,
    );
  }

  /// 一轮协作：交上自己的写，拿回组的最新状态，补齐两边的 PDF。
  Future<CollabRound> roundTrip(
    CollabLink link, {
    void Function(String step)? onStep,
  }) async {
    final uuid = await _localUuid();

    onStep?.call('提交本机改动');
    final mine = await dumpMineData(db, link.groupId, localUserId);
    final body = await _postJson(
      Uri.parse(link.hostUrl),
      '/group/data',
      {'tables': mine},
      code: link.code,
      uuid: uuid,
    );

    final warnings = <String>[];
    final errors = body['errors'];
    if (errors is List) warnings.addAll(errors.map((e) => '$e'));

    onStep?.call('读取小组动态');
    final snapshot = body['snapshot'];
    final applied = snapshot is Map<String, dynamic>
        ? await applyGroupData(db, snapshot, groupId: link.groupId)
        : GroupApplyResult.empty();
    warnings.addAll(applied.errors);
    await _protectIdSpace();

    onStep?.call('补齐 PDF');
    final downloaded = await _downloadMissing(
      Uri.parse(link.hostUrl),
      code: link.code,
      uuid: uuid,
      snapshot: snapshot,
    );
    final uploaded = await _uploadMissing(
      Uri.parse(link.hostUrl),
      code: link.code,
      uuid: uuid,
      rels: body['missingFiles'],
    );

    return CollabRound(
      pushed: (body['applied'] as num?)?.toInt() ?? 0,
      pulled: applied.applied,
      downloaded: downloaded,
      uploaded: uploaded,
      warnings: warnings,
    );
  }

  /// 本机身份行的设备标识。
  ///
  /// 不能直接用 `kLocalUserId`：加入小组后本机 id 已经移到自己的区段，
  /// 再按 id = 1 去查，查到的是主机那一行——请求会被主机当成它自己。
  Future<String> _localUuid() async {
    final rows = await db.customSelect(
      'SELECT client_uuid FROM users WHERE id = ?',
      variables: [Variable<int>(localUserId)],
    ).get();
    final existing = rows.isEmpty ? null : rows.single.data['client_uuid'];
    if (existing is String && existing.isNotEmpty) return existing;
    final fresh = newClientUuid();
    await db.customStatement(
      'UPDATE users SET client_uuid = ? WHERE id = ?',
      [fresh, localUserId],
    );
    return fresh;
  }

  // ------------------------------------------------------------ id 区段迁移

  /// 把自己站内的自增 id 整体平移到 [offset] 起的安全区段。
  ///
  /// 三件事缺一不可：id 本身、引用它们的列、以及 `sqlite_sequence`。
  /// 只改前两者的话，下一行新数据仍从旧序列取号，会立刻撞上主机推来的行。
  ///
  /// 权限触发器也必须先摘掉：迁移时 `group_posts.group_id` 会先于
  /// `group_members.group_id` 更新，`trg_group_post_require_member_u`
  /// 看到"新组号 + 旧成员表"会误判成非成员，导致"本机先建组讨论、
  /// 再加入局域网小组"整批失败。标注与讨论的触发器都在迁移后重建。
  Future<void> relocateLocalIds(int offset) async {
    final triggerNames = [
      ...kAnnotationTriggerNames,
      ...kGroupPostTriggerNames,
    ];
    for (final name in triggerNames) {
      await db.customStatement('DROP TRIGGER IF EXISTS $name');
    }
    try {
      await db.transaction(() async {
        // 父表先改、子表后改，外键检查推迟到提交——中间态必然违约。
        await db.customStatement('PRAGMA defer_foreign_keys = ON');
        for (final table in _idTables) {
          await db.customStatement('UPDATE $table SET id = id + ?', [offset]);
        }
        for (final (table, column) in _idReferences) {
          await db.customStatement(
            'UPDATE $table SET $column = $column + ? WHERE $column IS NOT NULL',
            [offset],
          );
        }
      });
      // 自增序列不在事务里改：它由 SQLite 维护，回滚语义与普通表不同。
      final hasSequence = await db.customSelect(
        "SELECT name FROM sqlite_master WHERE type = 'table' "
        "AND name = 'sqlite_sequence'",
      ).get();
      if (hasSequence.isNotEmpty) {
        final names = _idTables.map((t) => "'$t'").join(', ');
        await db.customStatement(
          'UPDATE sqlite_sequence SET seq = seq + ? WHERE name IN ($names)',
          [offset],
        );
      }
      localUserId = localUserId + offset;
    } finally {
      for (final statement in [
        ...kAnnotationTriggerStatements,
        ...kGroupPostStatements,
      ]) {
        await db.customStatement(statement);
      }
    }
  }

  /// 把本机各表的自增序列抬到自己的 id 段。
  ///
  /// 主机的行 id 都小，`INSERT` 显式写入时 SQLite 会把 `sqlite_sequence`
  /// 按 max(seq, rowid) 收敛——刚加入时 items 的序列会被拉到 1，之后本机
  /// 新建的条目就落进主机的 id 空间，下一轮合并直接撞车。
  bool _idSpaceProtected = false;

  Future<void> _protectIdSpace() async {
    if (_idSpaceProtected) return;
    final base = (localUserId ~/ 1000000) * 1000000;
    if (base == 0) return;
    final hasSequence = await db.customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name = 'sqlite_sequence'",
    ).get();
    if (hasSequence.isEmpty) return;
    for (final table in _idTables) {
      await db.customStatement(
        'UPDATE sqlite_sequence SET seq = ? WHERE name = ? AND seq < ?',
        [base, table, base],
      );
    }
    _idSpaceProtected = true;
  }

  static const _idTables = [
    'users',
    'authors',
    'tags',
    'collections',
    'items',
    'attachments',
    'notes',
    'item_sources',
    'reading_groups',
    'annotations',
    'annotation_comments',
    'activities',
    'group_posts',
  ];

  /// 引用自增 id 的列。`annotations` 的 UPDATE 触发器会校验组权限，
  /// 迁移期间已拆掉，改完重建。
  static const _idReferences = [
    ('annotations', 'attachment_id'),
    ('annotations', 'user_id'),
    ('annotations', 'group_id'),
    ('annotation_comments', 'annotation_id'),
    ('annotation_comments', 'user_id'),
    ('reading_progress', 'attachment_id'),
    ('reading_progress', 'user_id'),
    ('activities', 'actor_id'),
    ('activities', 'group_id'),
    ('activities', 'item_id'),
    ('activities', 'attachment_id'),
    ('reading_groups', 'owner_id'),
    ('group_members', 'group_id'),
    ('group_members', 'user_id'),
    ('group_items', 'group_id'),
    ('group_items', 'item_id'),
    ('group_items', 'shared_by'),
    ('item_authors', 'item_id'),
    ('item_authors', 'author_id'),
    ('item_tags', 'item_id'),
    ('item_tags', 'tag_id'),
    ('item_collections', 'item_id'),
    ('item_collections', 'collection_id'),
    ('notes', 'item_id'),
    ('notes', 'user_id'),
    ('attachments', 'item_id'),
    ('item_sources', 'item_id'),
    ('collections', 'parent_id'),
    ('group_posts', 'group_id'),
    ('group_posts', 'user_id'),
  ];

  // ------------------------------------------------------------ 文件补齐

  Future<int> _downloadMissing(
    Uri base, {
    required String code,
    required String uuid,
    Object? snapshot,
  }) async {
    if (snapshot is! Map) return 0;
    final rows = snapshot['attachments'];
    if (rows is! List) return 0;

    var downloaded = 0;
    final client = HttpClient()..connectionTimeout = _connectTimeout;
    try {
      for (final raw in rows) {
        if (raw is! Map) continue;
        if (raw['deleted_at'] != null) continue;
        final rel = raw['rel_path'];
        if (rel is! String || rel.isEmpty || rel.contains('..')) continue;
        if (await store.exists(rel)) continue;

        final target = File(store.absolutePath(rel));
        await target.parent.create(recursive: true);
        final temp = File('${target.path}.collab.tmp');
        final request = await client
            .getUrl(base.replace(path: '/file', queryParameters: {'rel': rel}))
            .timeout(const Duration(seconds: 10));
        request.headers.set('x-collab-code', code);
        request.headers.set('x-collab-device', uuid);
        final response =
            await request.close().timeout(_fileTimeout);
        if (response.statusCode == HttpStatus.notFound) {
          // 行在、文件不在：主机那边可能还没补齐。跳过，不打断这一轮，
          // 下一轮再试——比让整个组卡在一个坏引用上要好。
          await response.drain<void>();
          await _deleteQuietly(temp);
          continue;
        }
        if (response.statusCode != HttpStatus.ok) {
          await response.drain<void>();
          await _deleteQuietly(temp);
          throw CollabException(
            '下载 $rel 失败（HTTP ${response.statusCode}）',
            statusCode: response.statusCode,
            failure: _httpFailure(response.statusCode),
          );
        }
        final sink = temp.openWrite();
        try {
          // 文件体单独放宽超时，但仍是有限等待：半死 TCP 不能拖死整轮。
          await response.pipe(sink).timeout(_fileTimeout);
        } catch (_) {
          await _deleteQuietly(temp);
          rethrow;
        }
        await temp.rename(target.path);
        downloaded++;
      }
    } on SocketException catch (e) {
      throw CollabException(_socketMessage(e, base),
          failure: _socketFailure(e));
    } on TimeoutException {
      throw CollabException('下载超时：${_fileTimeout.inSeconds} 秒内没传完，'
          '对方可能已经离开',
          failure: CollabFailure.timeout);
    } finally {
      client.close(force: true);
    }
    return downloaded;
  }

  Future<int> _uploadMissing(
    Uri base, {
    required String code,
    required String uuid,
    Object? rels,
  }) async {
    if (rels is! List || rels.isEmpty) return 0;
    var uploaded = 0;
    final client = HttpClient()..connectionTimeout = _connectTimeout;
    try {
      for (final raw in rels) {
        if (raw is! String || raw.contains('..')) continue;
        final file = File(store.absolutePath(raw));
        if (!await file.exists()) continue;
        final request = await client
            .postUrl(base.replace(path: '/file', queryParameters: {'rel': raw}))
            .timeout(const Duration(seconds: 10));
        request.headers.set('x-collab-code', code);
        request.headers.set('x-collab-device', uuid);
        request.headers.contentType = ContentType('application', 'pdf');
        request.contentLength = await file.length();
        await request.addStream(file.openRead()).timeout(_fileTimeout);
        final response = await request.close().timeout(_fileTimeout);
        await response.drain<void>();
        if (response.statusCode != HttpStatus.ok) {
          throw CollabException(
            '上传 $raw 失败（HTTP ${response.statusCode}）',
            statusCode: response.statusCode,
            failure: _httpFailure(response.statusCode),
          );
        }
        uploaded++;
      }
    } on SocketException catch (e) {
      throw CollabException(_socketMessage(e, base),
          failure: _socketFailure(e));
    } on TimeoutException {
      throw CollabException('上传超时：${_fileTimeout.inSeconds} 秒内没传完，'
          '对方可能已经离开',
          failure: CollabFailure.timeout);
    } finally {
      client.close(force: true);
    }
    return uploaded;
  }

  // ------------------------------------------------------------ HTTP

  Future<Map<String, dynamic>> _getJson(
    Uri base,
    String path, {
    String? code,
    String? uuid,
  }) async {
    final client = HttpClient()..connectionTimeout = _connectTimeout;
    try {
      final request = await client
          .getUrl(base.replace(path: path))
          .timeout(const Duration(seconds: 10));
      if (code != null) request.headers.set('x-collab-code', code);
      if (uuid != null) request.headers.set('x-collab-device', uuid);
      final response = await request.close().timeout(_requestTimeout);
      final text = await utf8.decoder
          .bind(response)
          .join()
          .timeout(_requestTimeout);
      if (response.statusCode != HttpStatus.ok) {
        throw CollabException(_errorText(response.statusCode, text),
            statusCode: response.statusCode,
            failure: _httpFailure(response.statusCode));
      }
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) {
        throw CollabException('响应不是 JSON 对象');
      }
      return decoded;
    } on SocketException catch (e) {
      throw CollabException(_socketMessage(e, base),
          failure: _socketFailure(e));
    } on TimeoutException {
      throw CollabException('连接超时：主机 ${_requestTimeout.inSeconds} 秒无响应，'
          '对方可能已经离开或被防火墙拦截',
          failure: CollabFailure.timeout);
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>> _postJson(
    Uri base,
    String path,
    Object body, {
    required String code,
    String? uuid,
  }) async {
    final client = HttpClient()..connectionTimeout = _connectTimeout;
    try {
      final request = await client
          .postUrl(base.replace(path: path))
          .timeout(const Duration(seconds: 10));
      request.headers.contentType =
          ContentType('application', 'json', charset: 'utf-8');
      request.headers.set('x-collab-code', code);
      if (uuid != null) request.headers.set('x-collab-device', uuid);
      request.write(jsonEncode(body));
      final response = await request.close().timeout(_requestTimeout);
      final text = await utf8.decoder
          .bind(response)
          .join()
          .timeout(_requestTimeout);
      if (response.statusCode != HttpStatus.ok) {
        throw CollabException(_errorText(response.statusCode, text),
            statusCode: response.statusCode,
            failure: _httpFailure(response.statusCode));
      }
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) {
        throw CollabException('响应不是 JSON 对象');
      }
      return decoded;
    } on SocketException catch (e) {
      throw CollabException(_socketMessage(e, base),
          failure: _socketFailure(e));
    } on TimeoutException {
      throw CollabException('连接超时：主机 ${_requestTimeout.inSeconds} 秒无响应，'
          '对方可能已经离开或被防火墙拦截',
          failure: CollabFailure.timeout);
    } finally {
      client.close(force: true);
    }
  }

  /// 把 SDK 的网络异常翻译成用户能据此行动的提示。
  /// "连接被拒"意味着地址/端口/主机开关有问题（改地址或让组主开协作），
  /// 与"超时"（网络在但对方不响应）是两种不同的处置。
  String _socketMessage(SocketException e, Uri base) {
    if (_socketFailure(e) == CollabFailure.refused) {
      return '连接被拒绝：${base.host}:${base.port} 上没有协作主机在监听。'
          '确认对方已开启协作、地址与端口正确';
    }
    return '连不上 $base，确认两台设备在同一 Wi-Fi、对方已开启协作';
  }

  CollabFailure _socketFailure(SocketException e) {
    final code = e.osError?.errorCode;
    // Windows 上同一语义有两个错误码：WSAECONNREFUSED = 10061，
    // ERROR_CONNECTION_REFUSED = 1225（本地化系统上报后者，消息也被
    // 本地化，英文 contains 不可靠）；POSIX 是 ECONNREFUSED = 111。
    final refused = code == 10061 ||
        code == 1225 ||
        code == 111 ||
        e.message.toLowerCase().contains('refused') ||
        e.message.contains('拒绝');
    return refused ? CollabFailure.refused : CollabFailure.other;
  }

  CollabFailure _httpFailure(int status) => switch (status) {
        HttpStatus.unauthorized => CollabFailure.unauthorized,
        HttpStatus.forbidden => CollabFailure.forbidden,
        HttpStatus.requestTimeout => CollabFailure.timeout,
        _ => CollabFailure.other,
      };

  String _errorText(int status, String body) {
    String? decoded;
    try {
      final value = jsonDecode(body);
      if (value is Map && value['error'] is String) {
        decoded = value['error'] as String;
      }
    } catch (_) {
      // 非 JSON 错误体，退回状态码分类。
    }
    // 401/403 单独标注：这两类不是网络抖动，继续重试没有意义。
    switch (status) {
      case HttpStatus.unauthorized:
        return '认证失败（HTTP 401）：${decoded ?? '邀请码失效或你已被移出小组'}';
      case HttpStatus.forbidden:
        return '访问被拒绝（HTTP 403）：${decoded ?? '可能你已被移出小组'}';
      case HttpStatus.requestEntityTooLarge:
        return '主机拒绝接收：${decoded ?? '内容超过大小上限'}（HTTP 413）';
      default:
        return decoded ?? 'HTTP $status';
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// 读取本机身份行，供界面显示当前称呼。
  Future<String?> localDisplayName() async {
    final rows = await db.customSelect(
      'SELECT display_name FROM users WHERE id = ?',
      variables: [Variable<int>(localUserId)],
    ).get();
    if (rows.isEmpty) return null;
    return rows.single.data['display_name'] as String?;
  }
}
