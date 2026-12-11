import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/database.dart';
import 'package:paper_reader/data/library_queries.dart';
import 'package:paper_reader/data/models.dart';
import 'package:paper_reader/data/mutations.dart';


void main() {

  late AppDatabase db;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    // 触发 beforeOpen（PRAGMA foreign_keys 自检在这里执行）
    await db.customSelect('SELECT 1').get();
  });

  tearDown(() async => db.close());

  group('结构', () {
    test('21 张表、视图、FTS 与权限触发器均已创建', () async {
      final check = await db.selfCheck();
      expect(check.tables, containsAll(<String>[
        'items',
        'authors',
        'item_authors',
        'tags',
        'item_tags',
        'collections',
        'item_collections',
        'notes',
        'item_sources',
        'attachments',
        'reading_progress',
        'import_runs',
        'users',
        'reading_groups',
        'group_members',
        'group_items',
        'annotations',
        'annotation_comments',
        'activities',
        'group_posts',
        'bookmarks',
      ]));
      expect(check.triggers, containsAll(<String>[
        'items_fts_ai',
        'items_fts_ad',
        'items_fts_au',
        'trg_annotation_require_writer',
        'trg_annotation_require_writer_u',
        'trg_annotation_require_shared',
      ]));
      expect(check.foreignKeysEnabled, isTrue);
      expect(check.indexes, contains('idx_collections_parent_name'));
      expect(check.indexes, contains('idx_items_status_added'));
      expect(check.indexes, contains('ux_annotation_anchor'));
      expect(check.indexes, contains('ux_bookmarks_page'));
    });

    test('本机用户在创库时已播种', () async {
      final row = await db
          .customSelect('SELECT id, display_name FROM users WHERE id = 1')
          .getSingle();
      expect(row.data['display_name'], '我');
    });
  });

  group('约束', () {
    test('DOI 唯一，但多个 NULL 允许共存', () async {
      await db.insertItem(title: 'A', doi: '10.1000/abc');
      await db.insertItem(title: 'B', doi: '10.1000/XYZ');
      // 规范化后与第一条冲突
      expect(
        () => db.insertItem(title: 'C', doi: 'https://doi.org/10.1000/ABC'),
        throwsA(isA<Exception>()),
      );
      // 无 DOI 的两条可以共存（NULL 不参与唯一冲突）
      await db.insertItem(title: 'D');
      await db.insertItem(title: 'E');
      expect(await db.countAll(), 4);
    });

    test('reading_status 只接受三态（数据库 CHECK 生效）', () async {
      final id = await db.insertItem(title: 'A');
      await db.setReadingStatus(id, 'reading');
      // 绕过 Dart 侧断言，直接验证数据库层的 CHECK 约束
      expect(
        () => db.customStatement(
            "UPDATE items SET reading_status = 'archived' WHERE id = ?", [id]),
        throwsA(anything),
      );
    });

    test('年份越界被 CHECK 拒绝', () async {
      expect(() => db.insertItem(title: 'A', year: 1500), throwsA(isA<Exception>()));
      await db.insertItem(title: 'B', year: 2020);
    });

    test('同一父集合下重名被拒绝，根级同样生效', () async {
      await db.createCollection('深度学习');
      expect(
        () => db.createCollection('深度学习'),
        throwsA(isA<Exception>()),
        reason: '根级 parent_id 为 NULL，普通 UNIQUE 不会生效，必须用 COALESCE 表达式索引',
      );
      final parent = await db.createCollection('父');
      await db.createCollection('子', parentId: parent);
      expect(() => db.createCollection('子', parentId: parent), throwsA(isA<Exception>()));
    });

    test('删除条目级联清理关联表', () async {
      final id = await db.insertItem(
        title: 'A',
        authors: ['张三', '李四'],
        tags: ['图神经网络'],
      );
      await db.addNote(id, 'note');
      expect((await db.loadItemDetail(id))!.authors.length, 2);
      await db.purgeItem(id);
      expect(await db.loadItemDetail(id), equals(null));
      final rows = await db
          .customSelect('SELECT COUNT(*) AS c FROM item_authors', readsFrom: {db.itemAuthors})
          .getSingle();
      expect((rows.data['c'] as num).toInt(), 0);
    });

    test('item_sources 的 (type,key) 唯一保证幂等', () async {
      final id = await db.insertItem(title: 'A');
      await db.addSourceLink(id, 'zotero', 'KEY1');
      await db.addSourceLink(id, 'zotero', 'KEY1');
      final rows = await db
          .customSelect('SELECT COUNT(*) AS c FROM item_sources', readsFrom: {db.itemSources})
          .getSingle();
      expect((rows.data['c'] as num).toInt(), 1);
    });
  });

  group('集合递归', () {
    test('子树 ID 求解与循环检测', () async {
      final root = await db.createCollection('根');
      final child = await db.createCollection('子', parentId: root);
      final grand = await db.createCollection('孙', parentId: child);

      final subtree = await db.collectionSubtreeIds(root);
      expect(subtree, {root, child, grand});

      // 把根移到孙节点下 → 形成环，必须被拒绝
      expect(await db.moveCollection(root, grand), isFalse);
      expect(await db.moveCollection(grand, null), isTrue);
    });

    test('集合筛选包含子集合（递归 CTE 内联于 IN 子查询）', () async {
      final root = await db.createCollection('根');
      final child = await db.createCollection('子', parentId: root);
      final a = await db.insertItem(title: 'A');
      final b = await db.insertItem(title: 'B');
      await db.addItemToCollection(a, child);
      await db.addItemToCollection(b, root);

      final stream = db.watchItemSummaries(ItemQuery(collectionId: root));
      final first = await stream.first;
      expect(first.length, 2);
    });
  });

  group('视图与全文检索', () {
    test('v_item_summary 聚合作者、标签与阅读进度', () async {
      final id = await db.insertItem(
        title: 'Attention Is All You Need',
        year: 2017,
        doi: '10.5555/3295222.3295349',
        authors: ['Ashish Vaswani', 'Noam Shazeer'],
        tags: ['transformer', '注意力机制'],
      );
      final attId = await db.insertAttachment(
        relPath: 'pdf/ab/abc.pdf',
        sha256: 'abc',
        originalName: 'attention.pdf',
        byteSize: 1024,
        pageCount: 11,
        itemId: id,
      );
      await db.saveReadingProgress(attId, 4);

      final summary = (await db.watchItemSummaries(const ItemQuery()).first).single;
      expect(summary.authorsText, contains('Vaswani'));
      expect(summary.tagsText, contains('transformer'));
      expect(summary.totalPages, 11);
      expect(summary.lastPage, 4);
      expect(summary.progress, closeTo(4 / 11, 1e-9));
    });

    test('中文 bigram 索引可命中两字关键词', () async {
      await db.insertItem(title: '扩散模型在图像生成中的应用');
      await db.insertItem(title: 'Transformer 架构综述');

      Future<int> search(String q) async =>
          (await db.watchItemSummaries(ItemQuery(search: q)).first).length;

      expect(await search('扩散'), 1);
      expect(await search('图像'), 1);
      expect(await search('扩散模型'), 1);
      expect(await search('transformer'), 1);
      expect(await search('不存在的词'), 0);
    });

    test('搜索空串不触发 FTS 过滤', () async {
      await db.insertItem(title: 'A');
      expect((await db.watchItemSummaries(const ItemQuery(search: '')).first).length, 1);
    });
  });

  group('软删除', () {
    test('软删条目不出现在列表，但仍可通过回收站查回', () async {
      final id = await db.insertItem(title: 'A');
      await db.softDeleteItem(id);
      expect((await db.watchItemSummaries(const ItemQuery()).first), isEmpty);
      expect((await db.watchTrash().first).single.id, id);
      await db.restoreItem(id);
      expect((await db.watchItemSummaries(const ItemQuery()).first).length, 1);
    });
  });
}
