import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/collab_mutations.dart';
import 'package:paper_reader/data/collab_queries.dart';
import 'package:paper_reader/data/database.dart';
import 'package:paper_reader/data/library_queries.dart';
import 'package:paper_reader/data/local_identity.dart';
import 'package:paper_reader/data/models.dart';
import 'package:paper_reader/data/mutations.dart';

/// M2 协作层测试：建组/加入、角色矩阵、共享权限、活动流。
void main() {
  late AppDatabase db;
  late int itemId;
  late int attId;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db.customSelect('SELECT 1').get();
    itemId = await db.insertItem(title: 'Multimodal survey');
    attId = await db.insertAttachment(
      relPath: 'pdf/mm/mm.pdf',
      sha256: 'mm',
      originalName: 'mm.pdf',
      byteSize: 10,
      pageCount: 30,
      itemId: itemId,
    );
  });

  tearDown(() async => db.close());

  group('身份', () {
    test('同名复用既有用户（规范化：首尾/多重空白、大小写、全角）', () async {
      final a = await db.createUser('张三');
      final b = await db.createUser('  张三 ');
      expect(a.id, b.id);
      final e1 = await db.createUser('Alice WANG');
      final e2 = await db.createUser('ＡＬＩＣＥ ｗａｎｇ');
      expect(e1.id, e2.id, reason: '全角转半角 + 大小写不敏感');
      final c = await db.createUser('李四');
      expect(c.id, isNot(a.id));
      expect(c.avatarColor, isNotEmpty);
    });
  });

  group('小组与成员', () {
    test('建者自动成为 owner，出现在我的组列表', () async {
      final gid = await db.createGroup('精读组');
      final groups = await db.watchMyGroups().first;
      expect(groups.single.id, gid);
      expect(groups.single.myRole, 'owner');
      expect(groups.single.memberCount, 1);
      expect(groups.single.inviteCode.length, 6);
    });

    test('凭邀请码加入即为可协作成员（editor）；重复加入幂等；错码返回 null', () async {
      final gid = await db.createGroup('精读组');
      final group = await (db.select(db.readingGroups)
            ..where((t) => t.id.equals(gid)))
          .getSingle();
      final me2 = await db.createUser('王五');
      final joined = await db.joinGroupByCode(group.inviteCode, userId: me2.id);
      expect(joined, gid);
      final member = (await db.watchGroupMembers(gid).first)
          .firstWhere((m) => m.userId == me2.id);
      expect(member.role, 'editor', reason: '没有只读角色，加入即可参与协作');
      // 第二次不报错、不重复记录
      await db.joinGroupByCode(group.inviteCode, userId: me2.id);
      expect(await db.watchGroupMembers(gid).first, hasLength(2));
      expect(await db.joinGroupByCode('WRONG1', userId: me2.id), isNull);
    });

    test('被移出后不能凭邀请码重新加入（墓碑不复活）', () async {
      final gid = await db.createGroup('精读组');
      final code = (await (db.select(db.readingGroups)
              ..where((t) => t.id.equals(gid)))
          .getSingle())
          .inviteCode;
      final me2 = await db.createUser('赵六');
      await db.joinGroupByCode(code, userId: me2.id);
      expect(await db.revokeMember(gid, me2.id, kLocalUserId), isTrue);
      expect((await db.watchGroupMembers(gid).first).length, 1);

      // 撤销是组主的决定：邀请码只是准入凭证，不能把墓碑翻回来。
      // 返回 null 与"邀请码错误"同口径，调用方只需处理"没加入成功"。
      expect(await db.joinGroupByCode(code, userId: me2.id), isNull,
          reason: '邀请码不能替组主撤回移除决定');
      final members = await db.watchGroupMembers(gid).first;
      expect(members, hasLength(1));
      expect(members.any((m) => m.userId == me2.id), isFalse,
          reason: '被移出的人不该重新出现在成员列表里');
      final tombstone = (await db.select(db.groupMembers).get())
          .firstWhere((m) => m.groupId == gid && m.userId == me2.id);
      expect(tombstone.revokedAt, isNotNull, reason: '墓碑必须保留');
    });

    test('转让组主：owner_id 同步、原组主降为编辑', () async {
      final gid = await db.createGroup('精读组');
      final code = (await (db.select(db.readingGroups)
              ..where((t) => t.id.equals(gid)))
          .getSingle())
          .inviteCode;
      final heir = await db.createUser('接班人');
      await db.joinGroupByCode(code, userId: heir.id);

      expect(await db.setMemberRole(gid, heir.id, 'owner', kLocalUserId), isTrue);

      final group = await (db.select(db.readingGroups)
            ..where((t) => t.id.equals(gid)))
          .getSingle();
      expect(group.ownerId, heir.id, reason: '组表的 owner_id 必须随转让更新');

      final members = await db.watchGroupMembers(gid).first;
      expect(members.firstWhere((m) => m.userId == heir.id).role, 'owner');
      expect(members.firstWhere((m) => m.userId == kLocalUserId).role, 'editor',
          reason: '原组主降为编辑，避免两个 owner 让"谁能移出谁"出现歧义');

      // 原组主现在可被新组主移出；新组主不能移出自己。
      expect(await db.revokeMember(gid, kLocalUserId, heir.id), isTrue);
      expect(await db.revokeMember(gid, heir.id, heir.id), isFalse);
    });

    test('组主不能被移出，只能先转让', () async {
      final gid = await db.createGroup('精读组');
      final code = (await (db.select(db.readingGroups)
              ..where((t) => t.id.equals(gid)))
          .getSingle())
          .inviteCode;
      final member = await db.createUser('普通成员');
      await db.joinGroupByCode(code, userId: member.id);
      // 我先把自己设为 editor 之外的路径走不通，直接验证"目标是组主"这条守卫：
      expect(await db.revokeMember(gid, kLocalUserId, kLocalUserId), isFalse);
      // 普通成员正常可移。
      expect(await db.revokeMember(gid, member.id, kLocalUserId), isTrue);
    });

    test('非 owner 不能改角色 / 移人；owner 可；最后一个 owner 不可降级',
        () async {
      final gid = await db.createGroup('精读组');
      final editor = await db.createUser('编辑者');
      await db.joinGroupByCode(
          (await (db.select(db.readingGroups)..where((t) => t.id.equals(gid)))
                  .getSingle())
              .inviteCode,
          userId: editor.id);
      final other = await db.createUser('路人');

      // 普通成员（editor）可以协作，但不能做管理操作。
      expect(await db.setMemberRole(gid, other.id, 'editor', editor.id), isFalse);
      expect(await db.revokeMember(gid, other.id, editor.id), isFalse);

      // owner 提升 + 降级。
      expect(await db.setMemberRole(gid, editor.id, 'editor', kLocalUserId), isTrue);
      final members = await db.watchGroupMembers(gid).first;
      expect(
          members.firstWhere((m) => m.userId == editor.id).role, 'editor');

      // owner 移除非 owner 成员。
      expect(await db.revokeMember(gid, editor.id, kLocalUserId), isTrue);
      final after = await db.watchGroupMembers(gid).first;
      expect(after.any((m) => m.userId == editor.id), isFalse);

      // 唯一 owner 不能被自己降级。
      expect(await db.setMemberRole(gid, kLocalUserId, 'editor', kLocalUserId), isFalse);
      // 已取消的只读角色不再被接受。
      expect(() => db.setMemberRole(gid, editor.id, 'reader', kLocalUserId),
          throwsArgumentError);
    });

    test('组主解散：列表消失、邀请码失效、非组主不可解散', () async {
      final gid = await db.createGroup('临时组');
      final code = (await (db.select(db.readingGroups)
              ..where((t) => t.id.equals(gid)))
          .getSingle())
          .inviteCode;
      final mate = await db.createUser('组员');
      await db.joinGroupByCode(code, userId: mate.id);

      expect(await db.archiveGroup(gid, mate.id), isFalse,
          reason: '非组主不可解散');
      expect(await db.archiveGroup(gid, kLocalUserId), isTrue);
      // 重复解散幂等拒绝。
      expect(await db.archiveGroup(gid, kLocalUserId), isFalse);

      expect(await db.watchMyGroups().first, isEmpty);
      expect(await db.watchMyGroups(userId: mate.id).first, isEmpty,
          reason: '解散对组内所有人同时生效');

      final newcomer = await db.createUser('新人');
      expect(await db.joinGroupByCode(code, userId: newcomer.id), isNull,
          reason: '归档组的邀请码必须失效');
    });

    test('成员退出后留墓碑、不能自助重入；组主不能直接退出', () async {
      final gid = await db.createGroup('精读组');
      final code = (await (db.select(db.readingGroups)
              ..where((t) => t.id.equals(gid)))
          .getSingle())
          .inviteCode;
      final mate = await db.createUser('组员');
      await db.joinGroupByCode(code, userId: mate.id);

      expect(await db.leaveGroup(gid, kLocalUserId), isFalse,
          reason: '组主须先转让或解散');
      expect(await db.leaveGroup(gid, mate.id), isTrue);
      expect(await db.watchMyGroups(userId: mate.id).first, isEmpty);
      expect(await db.watchGroupMembers(gid).first, hasLength(1));

      // revoked_at 只打墓碑、不物理删行（历史归属要留），而"撤销"与"退出"
      // 在 schema 里是同一列——所以邀请码对两者都不再是自助重入的入口。
      final tombstone = (await db.select(db.groupMembers).get())
          .firstWhere((m) => m.groupId == gid && m.userId == mate.id);
      expect(tombstone.revokedAt, isNotNull);
      expect(await db.joinGroupByCode(code, userId: mate.id), isNull);
      expect(await db.watchGroupMembers(gid).first, hasLength(1));
    });
  });

  group('共享与标注联动', () {
    test('成员即可共享与写组内标注；非成员被拒且看不到组标注', () async {
      final gid = await db.createGroup('精读组');
      final member = await db.createUser('组员');
      final outsider = await db.createUser('路人');
      final code = (await (db.select(db.readingGroups)
              ..where((t) => t.id.equals(gid)))
          .getSingle())
          .inviteCode;
      await db.joinGroupByCode(code, userId: member.id);

      // 成员（editor）即可共享；非成员不行。
      expect(await db.shareItemToGroup(gid, itemId, userId: outsider.id), isFalse);
      expect(await db.shareItemToGroup(gid, itemId, userId: member.id), isTrue);
      // 幂等重复共享。
      expect(await db.shareItemToGroup(gid, itemId, userId: member.id), isTrue);

      final items = await db.watchGroupItems(gid).first;
      expect(items.single.id, itemId);

      final rects = [
        [1.0, 2.0, 3.0, 4.0]
      ];
      // 成员可写组内标注；非成员直接写同组标注被触发器拒绝。
      final memberAnn = await db.createAnnotation(
          attachmentId: attId,
          page: 2,
          quote: 'shared anchor',
          rects: rects,
          groupId: gid,
          userId: member.id);
      expect(memberAnn, greaterThan(0));
      await db.createAnnotation(
          attachmentId: attId,
          page: 3,
          quote: 'owner anchor',
          rects: rects,
          groupId: gid);
      expect(
          () => db.createAnnotation(
              attachmentId: attId,
              page: 2,
              quote: 'x',
              rects: [
                [5.0, 6.0, 7.0, 8.0]
              ],
              groupId: gid,
              userId: outsider.id),
          throwsA(isA<Exception>()));

      // 组员能看到彼此的组内标注；非成员看不到。
      final visible = await db.watchAnnotations(attId, userId: member.id).first;
      expect(visible.map((a) => a.quote),
          containsAll(['shared anchor', 'owner anchor']));
      final outsiderVisible =
          await db.watchAnnotations(attId, userId: outsider.id).first;
      expect(outsiderVisible.map((a) => a.quote), isNot(contains('shared anchor')));
    });

    test('可写组列表 = 我有效成员的小组；非成员/被移出后不再出现', () async {
      final gid = await db.createGroup('A组');
      await db.shareItemToGroup(gid, itemId);
      var writable = await db.loadWritableGroupsForAttachment(attId);
      expect(writable.map((g) => g.id), [gid]);

      // 另一个组 B：论文共享过来了，但我不是成员 → 不出现在可写组里。
      final otherOwner = await db.createUser('B组主');
      final gid2 = await db.createGroup('B组', userId: otherOwner.id);
      await db.shareItemToGroup(gid2, itemId, userId: otherOwner.id);
      writable = await db.loadWritableGroupsForAttachment(attId);
      expect(writable.map((g) => g.id), [gid]);

      // 加入 B 后即可写；被移出后再次消失。
      final code2 = (await (db.select(db.readingGroups)
              ..where((t) => t.id.equals(gid2)))
          .getSingle())
          .inviteCode;
      await db.joinGroupByCode(code2);
      writable = await db.loadWritableGroupsForAttachment(attId);
      expect(writable.map((g) => g.id), containsAll([gid, gid2]));
      expect(await db.revokeMember(gid2, kLocalUserId, otherOwner.id), isTrue);
      writable = await db.loadWritableGroupsForAttachment(attId);
      expect(writable.map((g) => g.id), [gid]);
    });

    test('解散后共享关系不再出现在条目的组列表里', () async {
      final gid = await db.createGroup('A组');
      await db.shareItemToGroup(gid, itemId);
      expect((await db.loadGroupsSharingItem(itemId)).map((g) => g.id), [gid]);

      await db.archiveGroup(gid, kLocalUserId);
      expect(await db.loadGroupsSharingItem(itemId), isEmpty,
          reason: '归档组不能继续出现在"共享到"面板');
    });
  });

  group('活动流', () {
    test('建组 / 加入 / 共享 / 标注各留下记录，标注含页码 payload', () async {
      final gid = await db.createGroup('精读组');
      await db.shareItemToGroup(gid, itemId);
      await db.createAnnotation(
          attachmentId: attId,
          page: 7,
          quote: 'activity trail',
          rects: [
            [1.0, 1.0, 2.0, 2.0]
          ],
          groupId: gid);
      final ann = (await db.watchAnnotations(attId).first).single;
      await db.addAnnotationComment(annotationId: ann.id, body: '有道理');

      final feed = await db.watchGroupActivity(gid).first;
      final kinds = feed.map((a) => a.kind).toSet();
      expect(kinds, containsAll(<String>['group', 'share', 'annotation', 'reply']));

      final global = await db.watchActivityFeed().first;
      expect(global.length, greaterThanOrEqualTo(4));
      // 最新在前。
      expect(
          global.first.createdAt.isAfter(global.last.createdAt) ||
              global.first.createdAt == global.last.createdAt,
          isTrue);
    });

    test('非组员看不到组内活动', () async {
      final gid = await db.createGroup('私组');
      await db.shareItemToGroup(gid, itemId);
      final stranger = await db.createUser('局外人');
      final feed = await db.watchActivityFeed(userId: stranger.id).first;
      // 只有自己的 user 事件，看不到建组/共享。
      expect(feed.every((a) => a.groupId == null), isTrue);
    });
  });

  group('按用户的进度可见性', () {
    test('个人书架显示自己的进度，而不是组内最深的进度', () async {
      final other = await db.createUser('同伴');
      await db.saveReadingProgress(attId, 3);
      await db.saveReadingProgress(attId, 12, userId: other.id);

      final mine = (await db.watchItemSummaries(const ItemQuery()).first).single;
      expect(mine.lastPage, 3, reason: '切身份后不能看到别人的页码');
      final theirs = (await db
              .watchItemSummaries(const ItemQuery(), userId: other.id)
              .first)
          .single;
      expect(theirs.lastPage, 12);

      // 小组横条保持跨用户口径（"组内读到的最深处"）。
      final gid = await db.createGroup('精读组');
      await db.shareItemToGroup(gid, itemId);
      final inGroup = (await db.watchGroupItems(gid).first).single;
      expect(inGroup.lastPage, 12);
    });

    test('共读者面板不跨组泄露', () async {
      final a = await db.createUser('甲');
      final b = await db.createUser('乙');
      // 组 A：我 + 甲；组 B：乙（我不在 B 里）。
      final ga = await db.createGroup('A组');
      await db.into(db.groupMembers).insert(GroupMembersCompanion.insert(
          groupId: ga, userId: a.id, role: 'editor'));
      await db.shareItemToGroup(ga, itemId);
      final gb = await db.into(db.readingGroups).insert(
          ReadingGroupsCompanion.insert(
              name: 'B组', inviteCode: 'INV-B', ownerId: b.id));
      await db.into(db.groupMembers).insert(GroupMembersCompanion.insert(
          groupId: gb, userId: b.id, role: 'owner'));
      await db.into(db.groupItems).insert(GroupItemsCompanion.insert(
          groupId: gb, itemId: itemId, sharedBy: b.id));

      await db.saveReadingProgress(attId, 5, userId: a.id);
      await db.saveReadingProgress(attId, 9, userId: b.id);

      final rows = await db.loadCoReaders(itemId, userId: kLocalUserId);
      expect(rows.map((r) => r.displayName), contains('甲'));
      expect(rows.map((r) => r.displayName), isNot(contains('乙')),
          reason: '只在别的组里的人不该出现在我的共读者面板里');
    });
  });
}
