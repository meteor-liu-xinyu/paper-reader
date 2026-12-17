import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/collab_mutations.dart';
import 'package:paper_reader/data/collab_queries.dart';
import 'package:paper_reader/data/database.dart';
import 'package:paper_reader/data/file_store.dart';
import 'package:paper_reader/data/mutations.dart';
import 'package:paper_reader/sync/collab_link.dart';
import 'package:paper_reader/sync/group_data.dart';
import 'package:paper_reader/sync/group_host.dart';
import 'package:paper_reader/sync/group_peer.dart';

/// 局域网小组协作：报到、共享边界、双向写入、身份 id 区段。
///
/// 这里验证的是"协作"而不是"同步"：加入之后成员看到的是同一个组，
/// 任何一方的写都会在下一轮往返里出现在对方界面上。
void main() {
  late AppDatabase host;
  late AppDatabase peer;
  late Directory rootHost;
  late Directory rootPeer;
  late FileStore storeHost;
  late FileStore storePeer;

  setUp(() async {
    host = AppDatabase.forTesting(NativeDatabase.memory());
    peer = AppDatabase.forTesting(NativeDatabase.memory());
    await host.customSelect('SELECT 1').get();
    await peer.customSelect('SELECT 1').get();
    rootHost = await Directory.systemTemp.createTemp('collab_host');
    rootPeer = await Directory.systemTemp.createTemp('collab_peer');
    storeHost = FileStore(rootHost);
    storePeer = FileStore(rootPeer);
  });

  tearDown(() async {
    await host.close();
    await peer.close();
    await rootHost.delete(recursive: true);
    await rootPeer.delete(recursive: true);
  });

  /// 主机上准备：一篇共享论文 + PDF + 组；另有一篇私人论文和私人标注。
  Future<({int groupId, int itemId, int attachmentId, String code})> seedHost() async {
    final sharedItem = await host.insertItem(title: '共读：多模态对齐');
    final sharedAttachment = await host.insertAttachment(
      relPath: 'pdf/aa/aa.pdf',
      sha256: 'aa',
      originalName: 'aa.pdf',
      byteSize: 8,
      pageCount: 12,
      itemId: sharedItem,
    );
    final pdf = File('${rootHost.path}/pdf/aa/aa.pdf');
    pdf.createSync(recursive: true);
    pdf.writeAsBytesSync('%PDF-1.7'.codeUnits);

    final groupId = await host.createGroup('多模态精读');
    await host.shareItemToGroup(groupId, sharedItem);
    await host.createAnnotation(
      attachmentId: sharedAttachment,
      page: 2,
      quote: '主机写的第一条',
      rects: [
        [1.0, 1.0, 2.0, 2.0]
      ],
      groupId: groupId,
    );

    // 私人内容：同步边界之外，不该出现在成员设备上。
    final privateItem = await host.insertItem(title: '私人草稿');
    final privateAttachment = await host.insertAttachment(
      relPath: 'pdf/bb/bb.pdf',
      sha256: 'bb',
      originalName: 'bb.pdf',
      byteSize: 8,
      pageCount: 3,
      itemId: privateItem,
    );
    await host.createAnnotation(
      attachmentId: privateAttachment,
      page: 1,
      quote: '只给自己看',
      rects: [
        [3.0, 3.0, 4.0, 4.0]
      ],
    );

    final group = await (host.select(host.readingGroups)
          ..where((t) => t.id.equals(groupId)))
        .getSingle();
    return (
      groupId: groupId,
      itemId: sharedItem,
      attachmentId: sharedAttachment,
      code: group.inviteCode,
    );
  }

  Future<(GroupHost, Uri)> startHost() async {
    final server = GroupHost(db: host, store: storeHost);
    await server.start(port: 0);
    addTearDown(server.stop);
    return (server, Uri.parse('http://127.0.0.1:${server.port}'));
  }

  CollabLink linkOf(Uri base, int groupId, String code) => CollabLink(
        groupId: groupId,
        hostUrl: base.toString(),
        code: code,
        displayName: '同学',
        idBase: 1000000,
      );

  group('报到', () {
    test('新设备加入后拥有组、共享论文与 PDF', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);

      final join = await client.join(base, code: seed.code, displayName: '同学');

      expect(join.groupId, seed.groupId);
      expect(join.idBase, 1000000);
      expect(join.userId, 1000001);
      expect(join.downloaded, 1, reason: '组内 PDF 应随加入一起拿到');

      final groups = await peer.select(peer.readingGroups).get();
      expect(groups.single.name, '多模态精读');

      final members = await peer.select(peer.groupMembers).get();
      expect(members.map((m) => m.userId), containsAll([1, 1000001]));
      expect(
        members.firstWhere((m) => m.userId == 1000001).role,
        'editor',
        reason: '加入即可批注，否则"协作"无从谈起',
      );

      expect(await File('${rootPeer.path}/pdf/aa/aa.pdf').exists(), isTrue);
      expect(await File('${rootPeer.path}/pdf/aa/aa.pdf').readAsString(),
          '%PDF-1.7');
    });

    test('快照不携带设备凭据与邀请码，成员端落库不失败也不清空本机行', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);
      final join = await client.join(base, code: seed.code, displayName: '同学');

      final snapshot = await dumpGroupData(host, seed.groupId);
      expect(snapshot['users'], isNotEmpty);
      expect(
          snapshot['users']!.any((u) => u.containsKey('client_uuid')), isFalse,
          reason: 'client_uuid 是主机认证用的设备凭据，不能随快照下发');
      expect(snapshot['reading_groups'], hasLength(1));
      expect(snapshot['reading_groups']!.single.containsKey('invite_code'),
          isFalse,
          reason: '邀请码是准入凭证，成员端没有任何场景需要它');

      // 成员端：快照里缺 client_uuid 列，`DO UPDATE` 只覆盖 payload 里
      // 出现的列，因此本机身份行上的 uuid 必须原样保留（清掉的话下一轮
      // 请求就认不出自己了）。
      final mine = await peer.customSelect(
        'SELECT client_uuid, display_name FROM users WHERE id = ?',
        variables: [Variable<int>(join.userId)],
      ).getSingle();
      expect(mine.data['client_uuid'], isNotNull,
          reason: '本机设备标识不能被快照的清空更新抹掉');
      expect(mine.data['display_name'], '同学');

      // 第二轮快照：reading_groups 缺 invite_code 既不能触发 NOT NULL
      // 插库失败，也不能把本机已有的值清成 NULL（apply 侧插占位、更新不碰它）。
      final round = await client.roundTrip(linkOf(base, seed.groupId, seed.code));
      expect(round.warnings.where((w) => w.contains('invite_code')), isEmpty);
      final groupRow = await peer.customSelect(
        'SELECT invite_code FROM reading_groups WHERE id = ?',
        variables: [Variable<int>(seed.groupId)],
      ).getSingle();
      expect(groupRow.data['invite_code'], isNotEmpty);

      // 成员推上来的 users 行同样不带 client_uuid：主机侧的设备凭据
      // 只能由报到写入，不能被日常同步改写。
      final hostRow = await host.customSelect(
        'SELECT client_uuid FROM users WHERE id = ?',
        variables: [Variable<int>(join.userId)],
      ).getSingle();
      expect(hostRow.data['client_uuid'], mine.data['client_uuid']);
    });

    test('私人文献与私人标注不出本机', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);

      await client.join(base, code: seed.code, displayName: '同学');

      final items = await peer.select(peer.items).get();
      expect(items.map((i) => i.title), ['共读：多模态对齐'],
          reason: '只有共享到组的那篇会过去');

      final annotations = await peer.select(peer.annotations).get();
      expect(annotations.every((a) => a.groupId == seed.groupId), isTrue,
          reason: '私人标注不应跨设备');
      expect(annotations, hasLength(1));
    });

    test('邀请码错误时被拒绝，本地不落任何组', () async {
      await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);

      expect(
        () => client.join(base, code: 'ZZZZZZ', displayName: '同学'),
        throwsA(isA<CollabException>()),
      );
      final groups = await peer.select(peer.readingGroups).get();
      expect(groups, isEmpty);
    });

    test('地址省略协议与端口时补默认值', () {
      final uri = GroupPeer.parseAddress('192.168.1.5');
      expect(uri.scheme, 'http');
      expect(uri.port, GroupPeer.defaultPort);
      expect(GroupPeer.parseAddress('http://10.0.0.2:9000').port, 9000);
      expect(() => GroupPeer.parseAddress('   '),
          throwsA(isA<CollabException>()));
    });

    test('主机不能把自己当成成员加入', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      // 用主机的库当"加入方"：报到时带的正是主机自己那行的 client_uuid。
      // 不拦住的话，主机身份行会被改成对方的名字，成员表也只剩一行——
      // 组里出现一个"名字是对方、权限是组主"的人，且不可恢复。
      final client = GroupPeer(db: host, store: storeHost);

      await expectLater(
        client.join(base, code: seed.code, displayName: 'PHONE'),
        throwsA(isA<CollabException>()),
      );

      final users = await host.select(host.users).get();
      expect(users.single.displayName, '我', reason: '主机身份行不能被加入方改名');
      expect(users.single.id, 1);

      final members = await host.select(host.groupMembers).get();
      expect(members, hasLength(1));
      expect(members.single.role, 'owner');
    });

    test('同名用户落库时自动加序号，不从成员名单里消失', () async {
      await seedHost();
      // peer 库里已有一个「我」。对方也叫「我」时，唯一索引会把整行挡掉，
      // 成员列表是 JOIN users，人就直接消失。
      final result = await applyGroupData(peer, {
        'users': [
          {
            'id': 90000001,
            'display_name': '我',
            'name_norm': '我',
            'avatar_color': '#123456',
            'created_at': 1700000000,
          },
        ],
      }, groupId: 1);

      expect(result.applied, 1);
      final added = (await peer.select(peer.users).get())
          .firstWhere((u) => u.id == 90000001);
      expect(added.displayName, '我 2');
    });
  });

  group('协作往返', () {
    test('成员写的组标注出现在主机上，署名是成员', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);
      final join = await client.join(base, code: seed.code, displayName: '同学');

      await peer.createAnnotation(
        attachmentId: seed.attachmentId,
        page: 4,
        quote: '同学的批注',
        rects: [
          [5.0, 5.0, 6.0, 6.0]
        ],
        groupId: seed.groupId,
        userId: join.userId,
      );

      final round =
          await client.roundTrip(linkOf(base, seed.groupId, seed.code));
      expect(round.pushed, greaterThan(0));

      final annotations = await host.select(host.annotations).get();
      final mine = annotations.firstWhere((a) => a.quote == '同学的批注');
      expect(mine.userId, 1000001);
      expect(mine.groupId, seed.groupId);
    });

    test('主机新共享的论文出现在成员端', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);
      await client.join(base, code: seed.code, displayName: '同学');

      final second = await host.insertItem(title: '第二篇共读');
      await host.insertAttachment(
        relPath: 'pdf/cc/cc.pdf',
        sha256: 'cc',
        originalName: 'cc.pdf',
        byteSize: 8,
        pageCount: 6,
        itemId: second,
      );
      final pdf = File('${rootHost.path}/pdf/cc/cc.pdf');
      pdf.createSync(recursive: true);
      pdf.writeAsBytesSync('%PDF-1.7'.codeUnits);
      await host.shareItemToGroup(seed.groupId, second);

      await client.roundTrip(linkOf(base, seed.groupId, seed.code));

      final items = await peer.select(peer.items).get();
      expect(items.map((i) => i.title), contains('第二篇共读'));
    });

    test('成员本机的写不会被主机旧快照覆盖回去', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);
      final join = await client.join(base, code: seed.code, displayName: '同学');

      final annotationId = await peer.createAnnotation(
        attachmentId: seed.attachmentId,
        page: 5,
        quote: '先写，后同步',
        rects: [
          [7.0, 7.0, 8.0, 8.0]
        ],
        groupId: seed.groupId,
        userId: join.userId,
      );

      // 连续两轮：第二轮若处理不当会把第一轮的结果覆盖回旧值。
      await client.roundTrip(linkOf(base, seed.groupId, seed.code));
      await client.roundTrip(linkOf(base, seed.groupId, seed.code));

      final row = await peer
          .customSelect('SELECT quote, user_id FROM annotations WHERE id = ?',
              variables: [Variable<int>(annotationId)])
          .getSingle();
      expect(row.data['quote'], '先写，后同步');
      expect(row.data['user_id'], 1000001);
    });

    test('伪造他人署名的标注被主机丢弃', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);
      final join = await client.join(base, code: seed.code, displayName: '同学');

      await peer.createAnnotation(
        attachmentId: seed.attachmentId,
        page: 6,
        quote: '冒名顶替',
        rects: [
          [9.0, 9.0, 10.0, 10.0]
        ],
        groupId: seed.groupId,
        userId: join.userId,
      );
      final forged = await peer.select(peer.annotations).get();
      final row = forged.firstWhere((a) => a.quote == '冒名顶替');

      final payload = {
        'annotations': [
          {
            'id': row.id,
            'client_uuid': row.clientUuid,
            'attachment_id': row.attachmentId,
            'user_id': 1, // 冒充主机本人
            'group_id': seed.groupId,
            'page': row.page,
            'color': row.color,
            'quote': row.quote,
            'comment': row.comment,
            'anchor_hash': row.anchorHash,
            'rects_json': row.rectsJson,
            'version': row.version,
            'created_at': row.createdAt.millisecondsSinceEpoch,
            'updated_at': row.updatedAt.millisecondsSinceEpoch,
          }
        ],
      };
      final result = await applyGroupData(
        host,
        payload,
        groupId: seed.groupId,
        actorId: join.userId,
      );
      expect(result.applied, 0);
      final onHost = await host.select(host.annotations).get();
      expect(onHost.any((a) => a.quote == '冒名顶替'), isFalse);
    });
  });

  group('成员资格', () {
    test('被移出后，后续往返被主机拒绝', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);
      final join = await client.join(base, code: seed.code, displayName: '同学');

      await host.revokeMember(seed.groupId, join.userId, 1);

      expect(
        () => client.roundTrip(linkOf(base, seed.groupId, seed.code)),
        throwsA(isA<CollabException>()
            .having((e) => e.statusCode, 'statusCode', 401)),
      );
    });

    test('被移出后重新报到被 403 拒绝，墓碑不被邀请码清掉', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);
      final join = await client.join(base, code: seed.code, displayName: '同学');

      await host.revokeMember(seed.groupId, join.userId, 1);
      final activitiesBefore = await host.select(host.activities).get();

      await expectLater(
        client.join(base, code: seed.code, displayName: '换个名字再来'),
        throwsA(isA<CollabException>()
            .having((e) => e.statusCode, 'statusCode', 403)
            .having((e) => e.message, 'message', contains('移出'))),
      );

      // 没有复活：成员行仍是墓碑，角色不再被抬回 editor，也不产生新活动。
      final member = (await host.select(host.groupMembers).get())
          .firstWhere((m) => m.userId == join.userId);
      expect(member.revokedAt, isNotNull);
      final user = await (host.select(host.users)..where((t) => t.id.equals(join.userId)))
          .getSingle();
      expect(user.displayName, '同学', reason: '被拒的报到不该改主机上的用户行');
      final activitiesAfter = await host.select(host.activities).get();
      expect(activitiesAfter.length, activitiesBefore.length,
          reason: '被拒的报到不记活动');
    });

    test('旧快照中的 reader 角色在接收端归一为 editor', () async {
      final user = await peer.into(peer.users).insert(UsersCompanion.insert(
          displayName: '旧成员', nameNorm: '旧成员'));
      final groupId = await peer.into(peer.readingGroups).insert(
          ReadingGroupsCompanion.insert(
              name: '旧组', inviteCode: 'OLD-1', ownerId: user));
      final result = await applyGroupData(peer, {
        'group_members': [
          {
            'group_id': groupId,
            'user_id': user,
            'role': 'reader',
            'joined_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          },
        ],
      }, groupId: groupId);
      expect(result.applied, 1);
      final member = (await peer.select(peer.groupMembers).get()).single;
      expect(member.role, 'editor',
          reason: 'v8 起没有只读角色，旧客户端快照按成员处理');
    });
  });

  group('成员越权', () {
    test('成员不能伪造他人共享、组结构或他人署名', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);
      final join = await client.join(base, code: seed.code, displayName: '同学');

      final result = await applyGroupData(
        host,
        {
          // 试图把自己提升为 owner。
          'group_members': [
            {
              'group_id': seed.groupId,
              'user_id': join.userId,
              'role': 'owner',
            }
          ],
          // 冒用组主名义共享。
          'group_items': [
            {
              'group_id': seed.groupId,
              'item_id': 9000001,
              'shared_by': 1,
            }
          ],
          'items': [
            {'id': 9000001, 'title': '越权条目'},
          ],
          'attachments': [
            {
              'id': 9000001,
              'item_id': 9000001,
              'rel_path': 'pdf/zz/zz.pdf',
              'sha256': 'zz',
              'original_name': 'zz.pdf',
              'byte_size': 8,
            }
          ],
          'annotations': [
            {
              'id': 9000001,
              'client_uuid': 'forged-ann',
              'attachment_id': seed.attachmentId,
              'user_id': 1, // 冒充主机本人
              'group_id': seed.groupId,
              'page': 1,
              'quote': '越权标注',
              'anchor_hash': 'x',
              'rects_json': '[]',
            }
          ],
        },
        groupId: seed.groupId,
        actorId: join.userId,
      );

      expect(result.applied, 0, reason: '组结构、他人共享与他人署名都不可伪造');
      expect(result.skipped, greaterThanOrEqualTo(5));
      final member = (await host.select(host.groupMembers).get())
          .firstWhere((m) => m.userId == join.userId);
      expect(member.role, 'editor', reason: '成员不能把自己提升为组主');
      expect(await host.select(host.groupItems).get(), hasLength(1),
          reason: '组里仍只有组主共享的那一篇');
      expect((await host.select(host.items).get()).map((i) => i.id),
          isNot(contains(9000001)));
      expect((await host.select(host.annotations).get()).map((a) => a.quote),
          isNot(contains('越权标注')));
    });

    test('成员的端到端往返：共享论文、讨论与进度都会同步', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);
      final join = await client.join(base, code: seed.code, displayName: '同学');

      final second = await peer.insertItem(title: '成员共享的论文');
      await peer.insertAttachment(
        relPath: 'pdf/ee/ee.pdf',
        sha256: 'ee',
        originalName: 'ee.pdf',
        byteSize: 8,
        pageCount: 2,
        itemId: second,
      );
      final pdf = File('${rootPeer.path}/pdf/ee/ee.pdf');
      pdf.createSync(recursive: true);
      pdf.writeAsBytesSync('%PDF-1.7'.codeUnits);
      expect(
          await peer.shareItemToGroup(seed.groupId, second,
              userId: join.userId),
          isTrue,
          reason: '成员（editor）与组主协作权限相同：可共享论文');

      await peer.postGroupMessage(seed.groupId, '成员也能发言',
          userId: join.userId);
      await peer.saveReadingProgress(seed.attachmentId, 7, userId: join.userId);
      await client.roundTrip(linkOf(base, seed.groupId, seed.code));

      expect(
          (await host.select(host.groupItems).get()).any((g) => g.itemId == second),
          isTrue,
          reason: '成员共享的论文要进组');
      expect(
          (await host.select(host.items).get()).any((i) => i.title == '成员共享的论文'),
          isTrue);
      expect(
          (await host.select(host.attachments).get())
              .any((a) => a.relPath == 'pdf/ee/ee.pdf'),
          isTrue);
      expect(await File('${rootHost.path}/pdf/ee/ee.pdf').exists(), isTrue,
          reason: '成员共享的 PDF 文件也要上传到主机');
      final posts = await host.select(host.groupPosts).get();
      expect(posts.map((p) => p.body), contains('成员也能发言'));
      final progress = await host.select(host.readingProgress).get();
      expect(
          progress.any((p) =>
              p.attachmentId == seed.attachmentId && p.userId == join.userId),
          isTrue,
          reason: '成员的阅读进度要能同步');
    });
  });

  group('请求防护', () {
    /// 取本机身份行的设备标识（与 GroupPeer 内部读的是同一列）。
    Future<String> deviceUuidOf(int userId) async {
      final row = await peer.customSelect(
        'SELECT client_uuid FROM users WHERE id = ?',
        variables: [Variable<int>(userId)],
      ).getSingle();
      return row.data['client_uuid'] as String;
    }

    test('超过 2MB 的 JSON 请求体被 413 拒绝，不会被整段读进内存', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);
      final join = await client.join(base, code: seed.code, displayName: '同学');
      final uuid = await deviceUuidOf(join.userId);

      final http = HttpClient();
      try {
        final request = await http.postUrl(base.replace(path: '/group/data'));
        request.headers.set('x-collab-code', seed.code);
        request.headers.set('x-collab-device', uuid);
        request.headers.contentType =
            ContentType('application', 'json', charset: 'utf-8');
        // 3MB > 2MB 上限。
        final payload = '{"tables":{"pad":"${'x' * (3 * 1024 * 1024)}"}}';
        request.contentLength = payload.length;
        request.write(payload);
        final response = await request.close();
        await response.drain<void>();
        expect(response.statusCode, 413);
      } finally {
        http.close(force: true);
      }
    });

    test('未声明长度的超大请求体同样会被中止（chunked）', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);
      final join = await client.join(base, code: seed.code, displayName: '同学');
      final uuid = await deviceUuidOf(join.userId);

      final http = HttpClient();
      int? status;
      var aborted = false;
      try {
        final request = await http.postUrl(base.replace(path: '/group/data'));
        request.headers.set('x-collab-code', seed.code);
        request.headers.set('x-collab-device', uuid);
        request.headers.contentType =
            ContentType('application', 'json', charset: 'utf-8');
        // 不设 contentLength：走 chunked，服务端没有声明值可查，只能
        // 边读边计数，超限立刻中止。
        request.write('{"tables":{"pad":"${'x' * (3 * 1024 * 1024)}"}}');
        try {
          final response = await request.close();
          status = response.statusCode;
          await response.drain<void>();
        } on HttpException {
          aborted = true;
        } on SocketException {
          aborted = true;
        }
      } finally {
        http.close(force: true);
      }
      // 中止可能在响应送出前就断开连接（客户端看到 SocketException），
      // 也可能先收到 413。两种都算挡住；唯一不能接受的是正常处理。
      expect(status == 413 || aborted, isTrue,
          reason: 'chunked 超大请求体必须在读满上限前被中止，实际 status=$status');
      expect(status, isNot(HttpStatus.ok));
    });

    test('上传内容与附件登记大小不符时拒收，不落盘', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);
      final join = await client.join(base, code: seed.code, displayName: '同学');
      final uuid = await deviceUuidOf(join.userId);

      // 一条组内附件行，但主机上还没有对应的文件（正常场景：主机的
      // 那一侧也还没补齐 PDF）。
      final second = await host.insertItem(title: '待补 PDF');
      await host.insertAttachment(
        relPath: 'pdf/ff/ff.pdf',
        sha256: 'ff',
        originalName: 'ff.pdf',
        byteSize: 8,
        pageCount: 2,
        itemId: second,
      );
      await host.shareItemToGroup(seed.groupId, second);

      final http = HttpClient();
      try {
        Future<int> upload(List<int> bytes) async {
          final request = await http.postUrl(base.replace(
              path: '/file', queryParameters: {'rel': 'pdf/ff/ff.pdf'}));
          request.headers.set('x-collab-code', seed.code);
          request.headers.set('x-collab-device', uuid);
          request.contentLength = bytes.length;
          request.add(bytes);
          final response = await request.close();
          await response.drain<void>();
          return response.statusCode;
        }

        // contentLength = 9，登记值 = 8：声明值与登记值不符，拒收。
        expect(await upload('%PDF-1.7X'.codeUnits), 400);
        expect(await File('${rootHost.path}/pdf/ff/ff.pdf').exists(), isFalse,
            reason: '大小不符的字节不能落盘');

        // 与登记一致且魔数正确：接受。
        expect(await upload('%PDF-1.7'.codeUnits), 200);
        expect(await File('${rootHost.path}/pdf/ff/ff.pdf').exists(), isTrue);
      } finally {
        http.close(force: true);
      }
    });
  });

  group('网络错误分类', () {
    test('连接被拒与超时给出不同的可操作信号', () async {
      // 先占一个端口再关掉，得到一个确定没人监听的本地端口。
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      await socket.close();

      final client = GroupPeer(db: peer, store: storePeer);
      try {
        await client.probe(Uri.parse('http://127.0.0.1:$port'));
        fail('端口已关闭，探活应当失败');
      } on CollabException catch (e) {
        expect(e.failure, CollabFailure.refused,
            reason: 'ECONNREFUSED 要能与超时区分，UI 才能提示改地址/开协作');
        expect(e.message, contains('拒绝'));
      }
    });
  });

  group('身份 id 区段', () {
    test('迁移后新插入的行不会与主机 id 撞车', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();
      final client = GroupPeer(db: peer, store: storePeer);
      await client.join(base, code: seed.code, displayName: '同学');

      // 偏移必须同时修正 sqlite_sequence：只改行不改序列的话，
      // 下一行会从旧序列取号，正好落在主机的 id 空间里。
      final local = await peer.insertItem(title: '同学自己导入的论文');
      expect(local, greaterThan(1000000));

      final second = await peer.insertItem(title: '再来一篇');
      expect(second, greaterThan(local));
    });

    test('本机历史数据随身份一起迁移', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();

      // 成员加入前已经有一篇自己的论文与标注。
      final before = await peer.insertItem(title: '加入之前就有的论文');
      final beforeAttachment = await peer.insertAttachment(
        relPath: 'pdf/dd/dd.pdf',
        sha256: 'dd',
        originalName: 'dd.pdf',
        byteSize: 8,
        pageCount: 2,
        itemId: before,
      );
      await peer.createAnnotation(
        attachmentId: beforeAttachment,
        page: 1,
        quote: '加入前的私人标注',
        rects: [
          [1.0, 1.0, 2.0, 2.0]
        ],
      );

      final client = GroupPeer(db: peer, store: storePeer);
      await client.join(base, code: seed.code, displayName: '同学');

      final row = await peer
          .customSelect('SELECT user_id FROM annotations WHERE quote = ?',
              variables: [Variable<String>('加入前的私人标注')])
          .getSingle();
      expect(row.data['user_id'], 1000001,
          reason: '标注归属要跟着身份一起挪，否则会挂到主机用户上');
    });

    test('空库先建本地组讨论、再加入主机组：本地讨论保留，组内讨论照常同步', () async {
      final seed = await seedHost();
      final (_, base) = await startHost();

      // 加入前：本机库为空，先建一个本地组「开题讨论」并发一条消息。
      expect(await peer.select(peer.items).get(), isEmpty);
      final localGroup = await peer.createGroup('开题讨论');
      await peer.postGroupMessage(localGroup, '开题：先读 Attention');
      final before = await peer.watchGroupPosts(localGroup).first;
      expect(before.map((p) => p.body), ['开题：先读 Attention']);

      // 之后扫码加入主机组（模拟手机先空库讨论、再加入电脑的组）。
      final client = GroupPeer(db: peer, store: storePeer);
      final join = await client.join(base, code: seed.code, displayName: '手机');

      // 本地组与消息都还在（id 已迁到本机区段），主机组与共享论文也进来了。
      final groups = await peer.select(peer.readingGroups).get();
      expect(groups.map((g) => g.name), containsAll(['开题讨论', '多模态精读']));
      final localGroupAfter = groups.firstWhere((g) => g.name == '开题讨论');
      expect(localGroupAfter.id, isNot(join.groupId));
      final localPostAfter = await (peer.select(peer.groupPosts)
            ..where((t) => t.body.equals('开题：先读 Attention')))
          .getSingle();
      expect(localPostAfter.groupId, localGroupAfter.id);
      expect(await peer.watchGroupPosts(localGroupAfter.id).first, hasLength(1));
      expect((await peer.select(peer.items).get()).map((i) => i.title),
          contains('共读：多模态对齐'));

      // 手机在主机组里发讨论，一轮往返后主机能看到，且没有报错。
      await peer.postGroupMessage(join.groupId, '我负责 3.2 节', userId: join.userId);
      final round = await client.roundTrip(linkOf(base, seed.groupId, seed.code));
      expect(round.warnings, isEmpty);
      final hostPosts = await host.watchGroupPosts(seed.groupId).first;
      expect(hostPosts.map((p) => p.body), contains('我负责 3.2 节'));
    });
  });
}
