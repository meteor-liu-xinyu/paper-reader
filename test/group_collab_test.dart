import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/collab_mutations.dart';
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
  });
}
