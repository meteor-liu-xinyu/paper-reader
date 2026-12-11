import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/database.dart';
import 'package:paper_reader/data/file_store.dart';
import 'package:paper_reader/data/library_queries.dart';
import 'package:paper_reader/data/models.dart';
import 'package:paper_reader/data/mutations.dart';
import 'package:paper_reader/import/pdf_import_service.dart';
import 'package:paper_reader/import/pdf_inspector.dart';

/// 不碰 pdfium：附件管理的行为与 PDF 解析无关，用固定页数即可。
class _FakeInspector extends PdfInspector {
  const _FakeInspector();

  @override
  Future<PdfInspection> inspect(String absolutePath) async =>
      const PdfInspection(pageCount: 7);
}

void main() {
  late AppDatabase db;
  late Directory tmp;
  late FileStore store;
  late PdfImportService service;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db.customSelect('SELECT 1').get();
    tmp = await Directory.systemTemp.createTemp('paper_reader_att_');
    store = FileStore(tmp);
    service = PdfImportService(
      db: db,
      store: store,
      inspector: const _FakeInspector(),
    );
  });

  tearDown(() async {
    await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('删除附件：行与阅读进度一起消失，并返回待清理的相对路径', () async {
    final itemId = await db.insertItem(title: 'Attention Is All You Need');
    final stored = await store.ingestBytes([1, 2, 3, 4]);
    final attId = await db.insertAttachment(
      relPath: stored.relPath,
      sha256: stored.sha256,
      originalName: 'attention.pdf',
      byteSize: stored.byteSize,
      pageCount: 15,
      itemId: itemId,
    );
    await db.saveReadingProgress(attId, 9);

    final relPath = await db.deleteAttachment(attId);

    expect(relPath, stored.relPath);
    expect(await db.findAttachmentById(attId), isNull);
    final progress = await db
        .customSelect('SELECT COUNT(*) AS c FROM reading_progress',
            readsFrom: {db.readingProgress})
        .getSingle();
    expect((progress.data['c'] as num).toInt(), 0);
    expect(await db.isRelPathReferenced(stored.relPath), isFalse);
  });

  test('删除附件会级联删除标注与回复，删除前必须提示（UI 已统计数量）', () async {
    final itemId = await db.insertItem(title: 'Annotated Paper');
    final stored = await store.ingestBytes([5, 6, 7]);
    final attId = await db.insertAttachment(
      relPath: stored.relPath,
      sha256: stored.sha256,
      originalName: 'annotated.pdf',
      byteSize: stored.byteSize,
      pageCount: 3,
      itemId: itemId,
    );
    final annotationId = await db.createAnnotation(
      attachmentId: attId,
      page: 2,
      quote: 'key sentence',
      rects: [
        [1.0, 2.0, 3.0, 4.0]
      ],
      comment: '值得引用',
    );
    final commentId = await db.addAnnotationComment(
        annotationId: annotationId, body: '同感');
    expect(await db.countAnnotationsForAttachment(attId), 1);

    await db.deleteAttachment(attId);

    // 外键 ON DELETE CASCADE：附件没了，标注与回复一起物理消失。
    // 这条测试固定行为，防止 UI 又在没有提示的情况下悄悄丢批注。
    final ann = await db.customSelect(
      'SELECT COUNT(*) AS c FROM annotations WHERE id = ?',
      variables: [Variable<int>(annotationId)],
    ).getSingle();
    expect((ann.data['c'] as num).toInt(), 0);
    final comment = await db.customSelect(
      'SELECT COUNT(*) AS c FROM annotation_comments WHERE id = ?',
      variables: [Variable<int>(commentId)],
    ).getSingle();
    expect((comment.data['c'] as num).toInt(), 0);
    expect(await db.countAnnotationsForAttachment(attId), 0);
  });

  test('替换文件：保留附件 id，重置进度，删掉不再被引用的旧文件', () async {
    final itemId = await db.insertItem(title: 'Replacement Target');
    final oldFile = File('${tmp.path}/old.pdf')..writeAsBytesSync([1, 2, 3]);
    final oldStored = await store.ingest(oldFile);
    final attId = await db.insertAttachment(
      relPath: oldStored.relPath,
      sha256: oldStored.sha256,
      originalName: 'old.pdf',
      byteSize: oldStored.byteSize,
      pageCount: 3,
      itemId: itemId,
    );
    await db.saveReadingProgress(attId, 2);

    final newFile = File('${tmp.path}/new.pdf')..writeAsBytesSync([9, 9, 9, 9]);
    final result = await service.replaceAttachment(attId, newFile);

    expect(result.ok, isTrue, reason: result.error);

    final row = await db.findAttachmentById(attId);
    expect(row!.id, attId);
    expect(row.originalName, 'new.pdf');
    expect(row.byteSize, 4);
    expect(row.pageCount, 7);
    expect(row.relPath, isNot(oldStored.relPath));

    // 旧文件已被清理，新文件仍在
    expect(await store.exists(oldStored.relPath), isFalse);
    expect(await store.exists(row.relPath), isTrue);

    // 换了文件后原页码没有意义
    final progress = await db
        .customSelect('SELECT COUNT(*) AS c FROM reading_progress',
            readsFrom: {db.readingProgress})
        .getSingle();
    expect((progress.data['c'] as num).toInt(), 0);
  });

  test('替换成同一份文件：不产生新文件、不清空进度', () async {
    final itemId = await db.insertItem(title: 'Same File');
    final file = File('${tmp.path}/same.pdf')..writeAsBytesSync([7, 7, 7]);
    final stored = await store.ingest(file);
    final attId = await db.insertAttachment(
      relPath: stored.relPath,
      sha256: stored.sha256,
      originalName: 'same.pdf',
      byteSize: stored.byteSize,
      pageCount: 5,
      itemId: itemId,
    );
    await db.saveReadingProgress(attId, 4);

    final result = await service.replaceAttachment(attId, file);

    expect(result.ok, isTrue);
    final row = await db.findAttachmentById(attId);
    expect(row!.relPath, stored.relPath);
    final progress = await db
        .customSelect('SELECT last_page FROM reading_progress',
            readsFrom: {db.readingProgress})
        .getSingle();
    expect((progress.data['last_page'] as num).toInt(), 4);
  });

  test('删除最后一个附件后条目仍在，附件计数归零', () async {
    final itemId = await db.insertItem(title: 'Keep Item');
    final stored = await store.ingestBytes([5, 5, 5]);
    final attId = await db.insertAttachment(
      relPath: stored.relPath,
      sha256: stored.sha256,
      originalName: 'no-meta.pdf',
      byteSize: stored.byteSize,
      itemId: itemId,
    );

    await service.deleteAttachment(attId);

    final summary =
        (await db.watchItemSummaries(const ItemQuery()).first).single;
    expect(summary.attachmentCount, 0);
    expect(await store.exists(stored.relPath), isFalse);
  });
}
