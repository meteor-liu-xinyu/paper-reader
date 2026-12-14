import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/collab_mutations.dart';
import 'package:paper_reader/data/database.dart';
import 'package:paper_reader/data/library_queries.dart';
import 'package:paper_reader/data/local_identity.dart';
import 'package:paper_reader/data/mutations.dart';

/// 标注子系统测试：去重、乐观锁、软删除、权限触发器、按用户进度。
void main() {
  late AppDatabase db;
  late int attId;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db.customSelect('SELECT 1').get();
    final itemId = await db.insertItem(title: 'GNN survey');
    attId = await db.insertAttachment(
      relPath: 'pdf/aa/a.pdf',
      sha256: 'aa',
      originalName: 'a.pdf',
      byteSize: 10,
      pageCount: 20,
      itemId: itemId,
    );
  });

  tearDown(() async => db.close());

  Future<int> seedGroup({String role = 'editor', int userId = kLocalUserId}) async {
    final groupId = await db.into(db.readingGroups).insert(
        ReadingGroupsCompanion.insert(
            name: '组', inviteCode: 'INV-1', ownerId: userId));
    await db.into(db.groupMembers).insert(GroupMembersCompanion.insert(
        groupId: groupId, userId: userId, role: role));
    return groupId;
  }

  group('私人标注', () {
    test('创建后能在标注流中读回，矩形完整', () async {
      final id = await db.createAnnotation(
        attachmentId: attId,
        page: 3,
        quote: 'graph neural networks',
        rects: [
          [10.0, 100.0, 200.0, 85.0],
          [10.0, 80.0, 180.0, 65.0],
        ],
        comment: '综述部分',
      );
      expect(id, greaterThan(0));

      final list = await db.watchAnnotations(attId).first;
      expect(list, hasLength(1));
      final a = list.single;
      expect(a.page, 3);
      expect(a.quote, 'graph neural networks');
      expect(a.comment, '综述部分');
      expect(a.authorName, '我');
      expect(a.rects, hasLength(2));
      expect(a.rects.first[0], 10);
    });

    test('同锚点重复提交被去重，返回既有 id', () async {
      final rects = [
        [10.0, 100.0, 200.0, 85.0]
      ];
      final a = await db.createAnnotation(
          attachmentId: attId, page: 1, quote: 'hello world', rects: rects);
      // 空白差异不应破坏去重（锚点做空白归一化）。
      final b = await db.createAnnotation(
          attachmentId: attId, page: 1, quote: 'hello  world', rects: rects);
      expect(a, b);
      expect(await db.watchAnnotations(attId).first, hasLength(1));
    });

    test('重复划选同一句时，新输入的批注合并进既有标注', () async {
      final rects = [
        [10.0, 100.0, 200.0, 85.0]
      ];
      final a = await db.createAnnotation(
        attachmentId: attId,
        page: 1,
        quote: 'important claim',
        rects: rects,
        comment: '第一版批注',
      );
      final b = await db.createAnnotation(
        attachmentId: attId,
        page: 1,
        quote: 'important claim',
        rects: rects,
        comment: '补充的新想法',
      );
      expect(b, a);
      final list = await db.watchAnnotations(attId).first;
      expect(list, hasLength(1));
      // 之前这里直接返回旧 id，用户新写的批注被静默丢弃。
      expect(list.single.comment, '补充的新想法');
      expect(list.single.version, greaterThan(1));
    });

    test('软删除后从流中消失，同锚点可重新创建', () async {
      final rects = [
        [0.0, 10.0, 5.0, 5.0]
      ];
      final id = await db.createAnnotation(
          attachmentId: attId, page: 2, quote: 'q', rects: rects);
      await db.deleteAnnotation(id);
      expect(await db.watchAnnotations(attId).first, isEmpty);

      final again = await db.createAnnotation(
          attachmentId: attId, page: 2, quote: 'q', rects: rects);
      expect(again, isNot(id));
      // tombstone 保留给同步层。
      final row = await db.customSelect('SELECT deleted_at FROM annotations WHERE id = ?', variables: [Variable<int>(id)])
        .getSingle();
      expect(row.data['deleted_at'], isNotNull);
    });

    test('乐观锁：旧版本号更新抛冲突且不覆盖', () async {
      final id = await db.createAnnotation(
        attachmentId: attId,
        page: 1,
        quote: 'q',
        rects: [
          [0.0, 1.0, 2.0, 3.0]
        ],
      );
      await db.updateAnnotation(id: id, expectedVersion: 1, comment: 'v2');
      expect(
        () => db.updateAnnotation(id: id, expectedVersion: 1, comment: 'stale'),
        throwsA(isA<AnnotationConflictException>()),
      );
      final record = await db.findAnnotationById(id);
      expect(record!.comment, 'v2');
      expect(record.version, 2);
    });

    test('归属校验：他人不能改/删私人标注', () async {
      final other = await db
          .into(db.users)
          .insert(UsersCompanion.insert(displayName: 'D', nameNorm: 'd'));
      final id = await db.createAnnotation(
          attachmentId: attId,
          page: 1,
          quote: 'mine',
          rects: [
            [0.0, 1.0, 2.0, 3.0]
          ]);
      expect(
        () => db.updateAnnotation(
            id: id, expectedVersion: 1, comment: 'hacked', actorId: other),
        throwsA(isA<AnnotationPermissionException>()),
      );
      expect(
        () => db.deleteAnnotation(id, actorId: other),
        throwsA(isA<AnnotationPermissionException>()),
      );
      // 未被篡改。
      expect((await db.findAnnotationById(id))!.comment, isNull);
      expect(await db.watchAnnotations(attId).first, hasLength(1));
    });

    test('组内标注：成员可代删，非成员不可', () async {
      final groupId = await seedGroup(role: 'editor');
      final itemId = (await db.findAttachmentById(attId))!.itemId!;
      await db.into(db.groupItems).insert(GroupItemsCompanion.insert(
          groupId: groupId, itemId: itemId, sharedBy: kLocalUserId));
      final other = await db
          .into(db.users)
          .insert(UsersCompanion.insert(displayName: 'E', nameNorm: 'e'));

      final id = await db.createAnnotation(
          attachmentId: attId,
          page: 1,
          quote: 'group note',
          rects: [
            [0.0, 1.0, 2.0, 3.0]
          ],
          groupId: groupId);

      // 非成员看不到组内标注，也不能代删。
      expect(await db.watchAnnotations(attId, userId: other).first, isEmpty);
      await expectLater(
        db.deleteAnnotation(id, actorId: other),
        throwsA(isA<AnnotationPermissionException>()),
      );
      // 另一个成员（editor）同样可代为清理。
      await db.into(db.groupMembers).insert(GroupMembersCompanion.insert(
          groupId: groupId, userId: other, role: 'editor'));
      await db.deleteAnnotation(id, actorId: other);
      expect(await db.watchAnnotations(attId).first, isEmpty);
    });

    test('页码与颜色的 CHECK 约束直接生效', () async {
      expect(
        () => db.createAnnotation(
            attachmentId: attId,
            page: 0,
            quote: 'q',
            rects: [
              [0.0, 1.0, 2.0, 3.0]
            ]),
        throwsA(isA<Exception>()),
      );
      expect(
        () => db.createAnnotation(
            attachmentId: attId,
            page: 1,
            quote: 'q',
            rects: [
              [0.0, 1.0, 2.0, 3.0]
            ],
            color: 'red'),
        throwsA(isA<Exception>()),
      );
      expect(
        () => db.customStatement(
            "INSERT INTO annotations (client_uuid, attachment_id, user_id, page, color, quote, anchor_hash, rects_json) "
            "VALUES ('u1', ?, ?, 1, 'red', 'q', 'h', '[]')",
            [attId, kLocalUserId]),
        throwsA(isA<Exception>()),
      );
    });
  });

  group('回复', () {
    test('回复计数进入线程视图', () async {
      final id = await db.createAnnotation(
          attachmentId: attId,
          page: 1,
          quote: 'q',
          rects: [
            [0.0, 1.0, 2.0, 3.0]
          ]);
      await db.addAnnotationComment(annotationId: id, body: '同意');
      await db.addAnnotationComment(annotationId: id, body: '+1');

      final list = await db.watchAnnotations(attId).first;
      expect(list.single.replyCount, 2);
      final replies = await db.loadAnnotationComments(id);
      expect(replies.map((r) => r.body), ['同意', '+1']);
    });
  });

  group('小组权限（触发器兜底）', () {
    test('成员可写组内标注；非成员与被移出成员被拒绝', () async {
      final groupId = await db.createGroup('精读组');
      final itemId = (await db.findAttachmentById(attId))!.itemId!;
      await db.shareItemToGroup(groupId, itemId);

      final rects = [
        [0.0, 1.0, 2.0, 3.0]
      ];
      // 组主可写。
      await db.createAnnotation(
          attachmentId: attId,
          page: 1,
          quote: 'owner note',
          rects: rects,
          groupId: groupId);

      // 非成员不可写。
      final other = await db.into(db.users)
          .insert(UsersCompanion.insert(displayName: 'B', nameNorm: 'b'));
      expect(
        () => db.createAnnotation(
            attachmentId: attId,
            page: 1,
            quote: 'not a member',
            rects: rects,
            groupId: groupId,
            userId: other),
        throwsA(isA<Exception>()),
      );

      // 加入后（editor）即可写，并能看到彼此的组内标注。
      final code = (await (db.select(db.readingGroups)
              ..where((t) => t.id.equals(groupId)))
          .getSingle())
          .inviteCode;
      await db.joinGroupByCode(code, userId: other);
      await db.createAnnotation(
          attachmentId: attId,
          page: 1,
          quote: 'member note',
          rects: [
            [9.0, 9.0, 9.0, 9.0]
          ],
          groupId: groupId,
          userId: other);
      final visible = await db.watchAnnotations(attId, userId: other).first;
      expect(visible.map((a) => a.quote), containsAll(['owner note', 'member note']));

      // 被移出后不能再写组内标注。
      expect(await db.revokeMember(groupId, other, kLocalUserId), isTrue);
      expect(
        () => db.createAnnotation(
            attachmentId: attId,
            page: 2,
            quote: 'after revoke',
            rects: rects,
            groupId: groupId,
            userId: other),
        throwsA(isA<Exception>()),
      );
    });

    test('未共享到组的论文不能建组内标注', () async {
      final groupId = await seedGroup(role: 'editor');
      expect(
        () => db.createAnnotation(
            attachmentId: attId,
            page: 1,
            quote: 'x',
            rects: [
              [0.0, 1.0, 2.0, 3.0]
            ],
            groupId: groupId),
        throwsA(isA<Exception>()),
      );
    });

    test('UPDATE 改 group_id 不能绕过权限', () async {
      final id = await db.createAnnotation(
          attachmentId: attId,
          page: 1,
          quote: 'personal',
          rects: [
            [0.0, 1.0, 2.0, 3.0]
          ]);
      // 造一个本人不是成员的组。
      final groupId = await db
          .into(db.readingGroups)
          .insert(ReadingGroupsCompanion.insert(name: '别人的组', inviteCode: 'INV-2', ownerId: kLocalUserId));
      expect(
        db.customStatement(
            'UPDATE annotations SET group_id = ? WHERE id = ?', [groupId, id]),
        throwsA(isA<Exception>()),
      );
    });

    test('组内标注对成员可见', () async {
      final groupId = await seedGroup(role: 'editor');
      final itemId = (await db.findAttachmentById(attId))!.itemId!;
      await db.into(db.groupItems).insert(GroupItemsCompanion.insert(
          groupId: groupId, itemId: itemId, sharedBy: kLocalUserId));
      await db.createAnnotation(
          attachmentId: attId,
          page: 4,
          quote: 'group highlight',
          rects: [
            [1.0, 2.0, 3.0, 4.0]
          ],
          groupId: groupId);
      final visible = await db.watchAnnotations(attId).first;
      expect(visible.map((a) => a.quote), contains('group highlight'));
    });

    test('成员被移出后，作者仍能删掉自己的组内标注', () async {
      final groupId = await seedGroup(role: 'editor');
      final itemId = (await db.findAttachmentById(attId))!.itemId!;
      await db.into(db.groupItems).insert(GroupItemsCompanion.insert(
          groupId: groupId, itemId: itemId, sharedBy: kLocalUserId));
      final id = await db.createAnnotation(
          attachmentId: attId,
          page: 2,
          quote: 'written before leaving',
          rects: [
            [0.0, 1.0, 2.0, 3.0]
          ],
          groupId: groupId);

      // 先有标注、后被移出：软删除只是写 deleted_at，不该重新验成员资格。
      await db.customStatement(
          'UPDATE group_members SET revoked_at = 1700000000 '
          'WHERE group_id = ? AND user_id = ?',
          [groupId, kLocalUserId]);
      await db.deleteAnnotation(id);
      expect(await db.watchAnnotations(attId).first, isEmpty);
    });

    test('论文取消共享后，既有组内标注仍可编辑', () async {
      final groupId = await seedGroup(role: 'editor');
      final itemId = (await db.findAttachmentById(attId))!.itemId!;
      await db.into(db.groupItems).insert(GroupItemsCompanion.insert(
          groupId: groupId, itemId: itemId, sharedBy: kLocalUserId));
      final id = await db.createAnnotation(
          attachmentId: attId,
          page: 2,
          quote: 'shared then unshared',
          rects: [
            [0.0, 1.0, 2.0, 3.0]
          ],
          groupId: groupId);

      await db.customStatement(
          'DELETE FROM group_items WHERE group_id = ? AND item_id = ?',
          [groupId, itemId]);
      await db.updateAnnotation(id: id, expectedVersion: 1, comment: '补充说明');
      expect((await db.findAnnotationById(id))!.comment, '补充说明');
    });
  });

  group('按用户的阅读进度', () {
    test('同一附件两人各记各的页码', () async {
      final other = await db
          .into(db.users)
          .insert(UsersCompanion.insert(displayName: 'C', nameNorm: 'c'));
      await db.saveReadingProgress(attId, 7);
      await db.saveReadingProgress(attId, 3, userId: other);

      expect(await db.lastReadPage(attId), 7);
      expect(await db.lastReadPage(attId, userId: other), 3);

      // 本机重置不影响对方。
      await db.resetReadingProgress(attId);
      expect(await db.lastReadPage(attId), isNull);
      expect(await db.lastReadPage(attId, userId: other), 3);
    });

    test('笔记按作者隔离', () async {
      final itemId = (await db.findAttachmentById(attId))!.itemId!;
      await db.addNote(itemId, 'mine');
      final detail = await db.loadItemDetail(itemId);
      expect(detail!.notes, hasLength(1));
      expect(detail.notes.single.content, 'mine');
    });
  });
}

Future<int> seedGroupFor(
    AppDatabase db, int groupId, int userId, String role) async {
  await db.into(db.groupMembers).insert(GroupMembersCompanion.insert(
      groupId: groupId, userId: userId, role: role));
  return groupId;
}

