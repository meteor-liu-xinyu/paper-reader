import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/database.dart';
import 'package:paper_reader/data/file_store.dart';
import 'package:paper_reader/data/local_identity.dart';
import 'package:paper_reader/data/mutations.dart';
import 'package:paper_reader/import/reference_library.dart';

/// 参考文献"已在库 / 分屏打开"依赖的库内落点查询。
void main() {
  late AppDatabase db;
  late Directory root;
  late FileStore store;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db.customSelect('SELECT 1').get();
    root = await Directory.systemTemp.createTemp('ref_library_');
    store = FileStore(root);
  });

  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
  });

  test('按 DOI / arXiv 找到条目、附件与上次阅读页码', () async {
    final itemId = await db.insertItem(
      title: 'Attention Is All You Need',
      doi: '10.48550/arxiv.1706.03762',
      arxivId: '1706.03762',
    );
    final attId = await db.insertAttachment(
      relPath: 'pdf/aa/aa.pdf',
      sha256: 'aa',
      originalName: 'aa.pdf',
      byteSize: 8,
      pageCount: 12,
      itemId: itemId,
    );
    await db.saveReadingProgress(attId, 7, userId: kLocalUserId);

    final byDoi = await findLibraryReference(db, store,
        userId: kLocalUserId, doi: '10.48550/arxiv.1706.03762');
    expect(byDoi, isNotNull);
    expect(byDoi!.itemId, itemId);
    expect(byDoi.attachmentId, attId);
    expect(byDoi.initialPage, 7);
    expect(byDoi.hasPdf, isTrue);
    expect(byDoi.title, 'Attention Is All You Need');
    expect(byDoi.filePath, store.absolutePath('pdf/aa/aa.pdf'));

    final byArxiv = await findLibraryReference(db, store,
        userId: kLocalUserId, arxivId: '1706.03762');
    expect(byArxiv?.itemId, itemId);
  });

  test('不在库返回 null；已在库但无 PDF 时 hasPdf=false', () async {
    expect(
      await findLibraryReference(db, store,
          userId: kLocalUserId, doi: '10.9999/not-in-library'),
      isNull,
    );

    final itemId = await db.insertItem(title: '只有元数据', doi: '10.9999/meta-only');
    final hit = await findLibraryReference(db, store,
        userId: kLocalUserId, doi: '10.9999/meta-only');
    expect(hit, isNotNull);
    expect(hit!.itemId, itemId);
    expect(hit.hasPdf, isFalse);
    expect(hit.filePath, isNull);
  });

  test('回收站里的条目不当作已在库', () async {
    final itemId = await db.insertItem(title: '已删除', doi: '10.9999/deleted');
    await db.softDeleteItem(itemId);
    final hit = await findLibraryReference(db, store,
        userId: kLocalUserId, doi: '10.9999/deleted');
    expect(hit, isNull);
  });

  test('按来源键也能命中（OpenAlex 无 DOI 记录）', () async {
    final itemId = await db.insertItem(title: 'OpenAlex-only');
    await db.addSourceLink(itemId, 'openalex', 'W123456');
    final hit = await findLibraryReference(db, store,
        userId: kLocalUserId, sourceType: 'openalex', sourceKey: 'W123456');
    expect(hit?.itemId, itemId);
  });
}
