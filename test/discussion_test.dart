import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/collab_mutations.dart';
import 'package:paper_reader/data/collab_queries.dart';
import 'package:paper_reader/data/database.dart';
import 'package:paper_reader/data/file_store.dart';
import 'package:paper_reader/sync/collab_link.dart';
import 'package:paper_reader/sync/group_data.dart';
import 'package:paper_reader/sync/group_host.dart';
import 'package:paper_reader/sync/group_peer.dart';

/// 组内讨论：不依赖论文、按组归属、随协作同步。
void main() {
  group('本地讨论', () {
    late AppDatabase db;

    setUp(() async {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      // 强制打开迁移（内存库是惰性连接）。
      await db.customSelect('SELECT 1').get();
    });

    tearDown(() async => db.close());

    test('空组也能发讨论，作者与时间都落库', () async {
      final groupId = await db.createGroup('空组');
      expect(await db.select(db.items).get(), isEmpty,
          reason: '讨论不该依赖任何论文');

      await db.postGroupMessage(groupId, '  先定个题目  ');

      final posts = await db.watchGroupPosts(groupId).first;
      expect(posts, hasLength(1));
      expect(posts.single.body, '先定个题目', reason: '首尾空白应被裁掉');
      expect(posts.single.authorName, isNotEmpty);
      expect(posts.single.groupId, groupId);
    });

    test('发言按时间正序，删除后不再出现', () async {
      final groupId = await db.createGroup('讨论组');
      await db.postGroupMessage(groupId, '第一句');
      await db.postGroupMessage(groupId, '第二句');

      final before = await db.watchGroupPosts(groupId).first;
      expect(before.map((p) => p.body), ['第一句', '第二句']);

      final removed = await db.deleteGroupPost(before.first.id);
      expect(removed, isTrue);

      final after = await db.watchGroupPosts(groupId).first;
      expect(after.map((p) => p.body), ['第二句']);
    });

    test('删不掉别人的发言', () async {
      final groupId = await db.createGroup('讨论组');
      final other = await db.createUser('同学');
      final group = await (db.select(db.readingGroups)
            ..where((t) => t.id.equals(groupId)))
          .getSingle();
      await db.joinGroupByCode(group.inviteCode, userId: other.id);
      final postId =
          await db.postGroupMessage(groupId, '别人的话', userId: other.id);

      // 以本机身份（id = 1）删别人的行：WHERE 带 user_id，影响 0 行。
      final removed = await db.deleteGroupPost(postId);
      expect(removed, isFalse);

      final posts = await db.watchGroupPosts(groupId).first;
      expect(posts.single.body, '别人的话');
    });

    test('非成员发言被数据库触发器拒绝', () async {
      final groupId = await db.createGroup('讨论组');
      final outsider = await db.createUser('路人');

      await expectLater(
        db.postGroupMessage(groupId, '插一句', userId: outsider.id),
        throwsA(predicate((e) => '$e'.contains('不在该小组内'))),
        reason: '应用层先给出可读错误',
      );

      // 绕过应用层直接插行：触发器是最后一道边界。
      await expectLater(
        db.into(db.groupPosts).insert(GroupPostsCompanion.insert(
              clientUuid: newTestUuid(),
              groupId: groupId,
              userId: outsider.id,
              body: '插一句',
            )),
        throwsA(predicate((e) => '$e'.contains('not a group member'))),
      );
    });

    test('空内容与超长内容被拒绝', () async {
      final groupId = await db.createGroup('讨论组');
      expect(() => db.postGroupMessage(groupId, '   '),
          throwsA(isA<ArgumentError>()));
      expect(() => db.postGroupMessage(groupId, 'x' * 4001),
          throwsA(isA<ArgumentError>()));
    });

    test('组归档后讨论仍可读，但组不再出现在列表里', () async {
      final groupId = await db.createGroup('讨论组');
      await db.postGroupMessage(groupId, '解散前的最后一句');
      await db.archiveGroup(groupId, 1);

      expect(await db.watchMyGroups().first, isEmpty);
      // 数据没被级联删掉：归档是软删，讨论留在本机。
      final posts = await db.watchGroupPosts(groupId).first;
      expect(posts.single.body, '解散前的最后一句');
    });
  });

  group('讨论的局域网协作', () {
    late AppDatabase host;
    late AppDatabase peer;
    late Directory rootHost;
    late Directory rootPeer;
    late GroupHost server;
    late Uri base;

    setUp(() async {
      host = AppDatabase.forTesting(NativeDatabase.memory());
      peer = AppDatabase.forTesting(NativeDatabase.memory());
      await host.customSelect('SELECT 1').get();
      await peer.customSelect('SELECT 1').get();
      rootHost = await Directory.systemTemp.createTemp('disc_host');
      rootPeer = await Directory.systemTemp.createTemp('disc_peer');
      server = GroupHost(db: host, store: FileStore(rootHost));
      await server.start(port: 0);
      base = Uri.parse('http://127.0.0.1:${server.port}');
    });

    tearDown(() async {
      await server.stop();
      await host.close();
      await peer.close();
      await rootHost.delete(recursive: true);
      await rootPeer.delete(recursive: true);
    });

    Future<({int groupId, String code})> seed() async {
      final groupId = await host.createGroup('讨论组');
      final group = await (host.select(host.readingGroups)
            ..where((t) => t.id.equals(groupId)))
          .getSingle();
      return (groupId: groupId, code: group.inviteCode);
    }

    test('主机的发言随加入同步到成员设备', () async {
      final seedInfo = await seed();
      await host.postGroupMessage(seedInfo.groupId, '主机先说一句');

      final client = GroupPeer(db: peer, store: FileStore(rootPeer));
      await client.join(base, code: seedInfo.code, displayName: '同学');

      final posts = await peer.watchGroupPosts(seedInfo.groupId).first;
      expect(posts.map((p) => p.body), contains('主机先说一句'));
    });

    test('成员的发言一轮往返后出现在主机上', () async {
      final seedInfo = await seed();
      final client = GroupPeer(db: peer, store: FileStore(rootPeer));
      final join =
          await client.join(base, code: seedInfo.code, displayName: '同学');

      await peer.postGroupMessage(seedInfo.groupId, '成员回一句',
          userId: join.userId);
      await client.roundTrip(CollabLink(
        groupId: seedInfo.groupId,
        hostUrl: base.toString(),
        code: seedInfo.code,
        displayName: '同学',
        idBase: join.idBase,
      ));

      final posts = await host.watchGroupPosts(seedInfo.groupId).first;
      expect(posts.map((p) => p.body), contains('成员回一句'));
    });

    test('成员不能替别人发言：署名不符的行被丢弃', () async {
      final seedInfo = await seed();
      final join = await GroupPeer(db: peer, store: FileStore(rootPeer))
          .join(base, code: seedInfo.code, displayName: '同学');
      final someoneElse = await host.createUser('另一个人');

      final forged = {
        'tables': {
          'group_posts': [
            {
              'id': 7000001,
              'client_uuid': newTestUuid(),
              'group_id': seedInfo.groupId,
              'user_id': someoneElse.id,
              'body': '我冒充他说话',
              'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
              'updated_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
              'deleted_at': null,
            }
          ],
        },
      };

      final result = await applyGroupData(
        host,
        forged,
        groupId: seedInfo.groupId,
        actorId: join.userId,
      );

      final posts = await host.watchGroupPosts(seedInfo.groupId).first;
      expect(posts.any((p) => p.body == '我冒充他说话'), isFalse,
          reason: '署名不是提交者的行不该落库');
      expect(result.applied, 0);
    });

    test('成员身份经过 id 平移后，讨论的 user_id 指向自己', () async {
      final seedInfo = await seed();
      final client = GroupPeer(db: peer, store: FileStore(rootPeer));
      final join =
          await client.join(base, code: seedInfo.code, displayName: '同学');

      await peer.postGroupMessage(seedInfo.groupId, '平移后的一句话',
          userId: join.userId);
      await client.roundTrip(CollabLink(
        groupId: seedInfo.groupId,
        hostUrl: base.toString(),
        code: seedInfo.code,
        displayName: '同学',
        idBase: join.idBase,
      ));

      final onHost = await host.watchGroupPosts(seedInfo.groupId).first;
      final mine = onHost.firstWhere((p) => p.body == '平移后的一句话');
      expect(mine.userId, join.userId,
          reason: 'id 平移后仍应指向同一个成员');
      expect(mine.authorName, '同学');
    });
  });
}

/// 测试里的幂等键：只要求唯一，不参与业务断言。
String newTestUuid() =>
    'test-${DateTime.now().microsecondsSinceEpoch}-${_seq++}';

int _seq = 0;
