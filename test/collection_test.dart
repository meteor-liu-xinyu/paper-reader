import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/database.dart';
import 'package:paper_reader/data/library_queries.dart';
import 'package:paper_reader/data/models.dart';
import 'package:paper_reader/data/mutations.dart';
import 'package:paper_reader/import/import_record.dart';
import 'package:paper_reader/import/pipeline.dart';

/// 集合归属（条目 ↔ 集合）与导入归集合、合并补标签。
void main() {
  late AppDatabase db;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db.customSelect('SELECT 1').get();
  });

  tearDown(() async => db.close());

  ImportRecord record({
    required String doi,
    String title = 'Paper',
    List<String> tags = const [],
    List<String> collections = const [],
  }) =>
      ImportRecord(
        sourceType: 'doi',
        sourceKey: doi,
        title: title,
        doi: doi,
        tags: tags,
        collectionNames: collections,
      );

  group('条目加入集合', () {
    test('add / remove 幂等，itemIdsInCollection 与条目详情同步', () async {
      final c1 = await db.createCollection('Transformer');
      final c2 = await db.createCollection('NLP', parentId: c1);
      final itemId = await db.insertItem(title: 'Attention Is All You Need');

      await db.addItemToCollection(itemId, c1);
      await db.addItemToCollection(itemId, c1); // 重复加入幂等
      await db.addItemToCollection(itemId, c2);

      expect(await db.itemIdsInCollection(c1), {itemId});
      expect(await db.itemIdsInCollection(c2), {itemId});

      var detail = await db.loadItemDetail(itemId);
      expect(detail!.collections.map((c) => c.name), containsAll(['Transformer', 'NLP']));

      await db.removeItemFromCollection(itemId, c2);
      expect(await db.itemIdsInCollection(c2), isEmpty);
      detail = await db.loadItemDetail(itemId);
      expect(detail!.collections.map((c) => c.id), [c1]);
    });
  });

  group('导入归集合', () {
    test('新建条目时按 collectionNames 创建集合并归入', () async {
      final report = await ImportPipeline(db)
          .runRecords('doi', [record(doi: '10.1000/a', collections: ['Transformer'])]);
      expect(report.created, 1);

      final itemId = (await db.watchItemSummaries(const ItemQuery()).first).single.id;
      final collections = await db.allCollections();
      expect(collections.map((c) => c.name), ['Transformer']);
      expect(await db.itemIdsInCollection(collections.single.id), {itemId});
    });

    test('重复导入同一 DOI：合并时补标签并加入新集合（回归）', () async {
      await ImportPipeline(db).runRecords('doi', [
        record(doi: '10.1000/b', tags: ['transformer'], collections: ['Transformer']),
      ]);
      // 同 DOI 的另一来源记录：只多一个标签、多一个集合，其余元数据不变。
      final second = await ImportPipeline(db).runRecords('openalex', [
        record(
          doi: '10.1000/B',
          title: 'Attention Is All You Need',
          tags: ['attention mechanism', 'transformer'],
          collections: ['NLP'],
        ),
      ]);
      expect(second.created, 0);
      expect(second.merged, 1);

      final itemId = (await db.watchItemSummaries(const ItemQuery()).first).single.id;
      final detail = await db.loadItemDetail(itemId);
      expect(detail!.item.title, 'Paper', reason: '合并只补空缺，不覆盖已有标题');
      expect(detail.tags.map((t) => t.name),
          containsAll(['transformer', 'attention mechanism']));
      expect(detail.collections.map((c) => c.name),
          containsAll(['Transformer', 'NLP']));

      final all = await db.allCollections();
      for (final c in all) {
        expect(await db.itemIdsInCollection(c.id), {itemId});
      }
    });
  });
}
