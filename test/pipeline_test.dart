import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/database.dart';
import 'package:paper_reader/data/file_store.dart';
import 'package:paper_reader/data/library_queries.dart';
import 'package:paper_reader/data/models.dart';
import 'package:paper_reader/data/mutations.dart';
import 'package:paper_reader/import/import_record.dart';
import 'package:paper_reader/import/pdf_download.dart';
import 'package:paper_reader/import/pdf_import_service.dart';
import 'package:paper_reader/import/pdf_inspector.dart';
import 'package:paper_reader/import/pipeline.dart';

/// 假的全文下载器：只验证管道的编排（下不下、下失败怎么办），不碰网络。
class _FakeFetcher implements PdfFetcher {
  _FakeFetcher(this.result);

  final PdfDownloadResult result;
  int calls = 0;
  Map<String, String>? lastHeaders;
  String? lastName;

  @override
  Future<PdfDownloadResult> fetch(
    String url, {
    Map<String, String>? headers,
    String? name,
  }) async {
    calls++;
    lastHeaders = headers;
    lastName = name;
    return result;
  }
}

/// 第 N 次解析抛错，用来验证本地 PDF 批量导入的逐文件容错。
class _FlakyInspector extends PdfInspector {
  _FlakyInspector({required this.throwOnCall});

  final int throwOnCall;
  int calls = 0;

  @override
  Future<PdfInspection> inspect(String absolutePath) async {
    calls++;
    if (calls == throwOnCall) {
      throw const FormatException('该 PDF 无法解析');
    }
    return const PdfInspection(pageCount: 4);
  }
}

void main() {
  late AppDatabase db;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db.customSelect('SELECT 1').get();
  });

  tearDown(() async => db.close());

  ImportRecord meta({
    required String key,
    required String title,
    String? doi,
    String? arxiv,
    List<String> authors = const [],
    List<String> tags = const [],
  }) =>
      ImportRecord(
        sourceType: 'doi',
        sourceKey: key,
        title: title,
        doi: doi,
        arxivId: arxiv,
        year: 2024,
        authors: authors,
        tags: tags,
        metadataStatus: doi != null || arxiv != null ? 'complete' : 'partial',
      );

  test('四态计数：新建、合并、跳过、失败', () async {
    final report = await ImportPipeline(db).runRecords('doi', [
      meta(key: '10.1000/a', title: 'Paper A', doi: '10.1000/a'),
      // 同一 DOI 的另一来源记录 → 合并而非重复建条目
      meta(key: '10.1000/a', title: 'Paper A (dup)', doi: '10.1000/A'),
      ImportRecord.failed(
        sourceType: 'doi',
        sourceKey: 'bad-doi',
        reason: 'DOI 格式非法',
        title: 'bad-doi',
      ),
    ]);

    expect(report.created, 1);
    expect(report.merged, 1);
    expect(report.failed, 1);
    expect(report.abortedReason, isNull);
    expect(report.failures.single.reason, contains('非法'));
    expect(await db.countAll(), 1);
  });

  test('同一来源键重复导入幂等：第二次不再新建', () async {
    final records = [meta(key: 'KEY-1', title: 'Paper', doi: '10.1000/b')];

    final first = await ImportPipeline(db).runRecords('zotero', records);
    expect(first.created, 1);

    final second = await ImportPipeline(db).runRecords('zotero', records);
    expect(second.created, 0);
    expect(second.merged, 1);
    expect(await db.countAll(), 1);
  });

  test('跨源去重：DOI 相同即视为同一文献', () async {
    await ImportPipeline(db).runRecords(
      'doi',
      [meta(key: '10.1000/c', title: 'Shared', doi: '10.1000/c')],
    );
    final report = await ImportPipeline(db).runRecords(
      'zotero',
      [
        const ImportRecord(
          sourceType: 'zotero',
          sourceKey: 'ZKEY',
          title: 'Shared from Zotero',
          doi: '10.1000/c',
        ),
      ],
    );
    expect(report.merged, 1);
    expect(await db.countAll(), 1);

    // 一条文献挂两个来源凭据
    final rows = await db
        .customSelect('SELECT COUNT(*) AS c FROM item_sources',
            readsFrom: {db.itemSources})
        .getSingle();
    expect((rows.data['c'] as num).toInt(), 2);
  });

  test('文件记录：同哈希重复导入被跳过', () async {
    const seed = AttachmentSeed(
      relPath: 'pdf/aa/hash1.pdf',
      sha256: 'hash1',
      byteSize: 1024,
      originalName: 'paper.pdf',
      pageCount: 12,
    );
    final record = ImportRecord(
      sourceType: 'local_pdf',
      sourceKey: 'hash1',
      title: '从文件名推断的标题',
      metadataStatus: 'none',
      attachment: seed,
    );

    final first = await ImportPipeline(db).runRecords('local_pdf', [record]);
    expect(first.created, 1);

    final second = await ImportPipeline(db).runRecords('local_pdf', [record]);
    expect(second.skipped, 1);

    final summary = (await db.watchItemSummaries(const ItemQuery()).first).single;
    expect(summary.attachmentCount, 1);
    expect(summary.totalPages, 12);
  });

  test('无元数据的 PDF 形成孤儿附件，不阻塞导入', () async {
    const seed = AttachmentSeed(
      relPath: 'pdf/bb/hash2.pdf',
      sha256: 'hash2',
      byteSize: 2048,
      originalName: 'scan.pdf',
    );
    final report = await ImportPipeline(db).runRecords('local_pdf', [
      const ImportRecord(
        sourceType: 'local_pdf',
        sourceKey: 'hash2',
        attachment: seed,
      ),
    ]);
    expect(report.created, 1);
    expect(await db.countAll(), 0);

    final orphan = await db
        .customSelect('SELECT item_id FROM attachments WHERE sha256 = ?',
            variables: [Variable.withString('hash2')], readsFrom: {db.attachments})
        .getSingle();
    expect(orphan.data['item_id'], isNull);
  });

  test('合并时只在作者为空时补作者，标签取并集', () async {
    await ImportPipeline(db).runRecords('doi', [
      meta(
        key: '10.1000/d',
        title: 'Paper D',
        doi: '10.1000/d',
        authors: ['Alice', 'Bob'],
        tags: ['ml'],
      ),
    ]);
    await ImportPipeline(db).runRecords('zotero', [
      const ImportRecord(
        sourceType: 'zotero',
        sourceKey: 'Z-2',
        title: 'Paper D',
        doi: '10.1000/d',
        authors: ['Carol'],
        tags: ['nlp'],
      ),
    ]);

    final item = await db.findItemByDoi('10.1000/d');
    final detail = await db.loadItemDetail(item!.id);
    expect(detail!.authors.map((a) => a.name), ['Alice', 'Bob']);
    expect(detail.tags.map((t) => t.name).toSet(), {'ml', 'nlp'});
  });

  test('重新导入回收站里的条目：恢复它，而不是写进一个看不到的条目', () async {
    final id = await db.insertItem(
      title: 'Paper R',
      doi: '10.1000/r',
      metadataStatus: 'complete',
    );
    await db.softDeleteItem(id);
    expect(await db.countAll(), 0);

    final report = await ImportPipeline(db).runRecords('doi', [
      meta(key: '10.1000/r', title: 'Paper R', doi: '10.1000/r'),
    ]);

    expect(report.merged, 1);
    expect(report.created, 0);
    // 恢复后才能出现在正常列表里
    final list = await db.watchItemSummaries(const ItemQuery()).first;
    expect(list.single.id, id);
  });

  group('在线导入顺带取全文', () {
    const seed = AttachmentSeed(
      relPath: 'pdf/cc/dl1.pdf',
      sha256: 'dl1',
      byteSize: 4096,
      originalName: 'Paper E.pdf',
      pageCount: 9,
    );

    ImportRecord online({String key = '10.1000/e', String? pdfUrl}) =>
        ImportRecord(
          sourceType: 'doi',
          sourceKey: key,
          title: 'Paper E',
          doi: key,
          metadataStatus: 'complete',
          pdfUrl: pdfUrl ?? 'https://example.org/e.pdf',
        );

    test('下载成功：元数据与附件一起入库', () async {
      final fetcher = _FakeFetcher(const PdfDownloadResult.attached(seed));
      final report = await ImportPipeline(db, downloader: fetcher)
          .runRecords('doi', [online()]);

      expect(report.created, 1);
      expect(report.withPdf, 1);
      expect(report.pdfFailures, isEmpty);
      expect(fetcher.calls, 1);
      expect(fetcher.lastName, 'Paper E');

      final summary =
          (await db.watchItemSummaries(const ItemQuery()).first).single;
      expect(summary.attachmentCount, 1);
      expect(summary.totalPages, 9);
    });

    test('下载失败：元数据照常入库，失败单独计数且不计入 failed', () async {
      final fetcher =
          _FakeFetcher(const PdfDownloadResult.failed('无权限下载'));
      final report = await ImportPipeline(db, downloader: fetcher)
          .runRecords('doi', [online()]);

      expect(report.created, 1);
      expect(report.failed, 0);
      expect(report.withPdf, 0);
      expect(report.pdfFailures.single.reason, '无权限下载');
      expect(await db.countAll(), 1);

      final summary =
          (await db.watchItemSummaries(const ItemQuery()).first).single;
      expect(summary.attachmentCount, 0);
    });

    test('条目已有 PDF 时不重复下载', () async {
      final fetcher = _FakeFetcher(const PdfDownloadResult.attached(seed));
      final pipeline = ImportPipeline(db, downloader: fetcher);

      await pipeline.runRecords('doi', [online()]);
      expect(fetcher.calls, 1);

      final again = await pipeline.runRecords('doi', [online()]);
      expect(again.withPdf, 0);
      expect(fetcher.calls, 1);
      expect(
        (await db.watchItemSummaries(const ItemQuery()).first).single
            .attachmentCount,
        1,
      );
    });

    test('没有下载器时只入库元数据', () async {
      final report = await ImportPipeline(db).runRecords('doi', [online()]);
      expect(report.created, 1);
      expect(report.withPdf, 0);
      expect(
        (await db.watchItemSummaries(const ItemQuery()).first).single
            .attachmentCount,
        0,
      );
    });
  });

  group('增量落库与取消', () {
    test('逐条 flush：流中断时已完成条目已入库，报告计数正确', () async {
      final savedAt = <int>[];
      Stream<ImportRecord> interrupted() async* {
        yield meta(key: '10.1000/i1', title: 'I1', doi: '10.1000/i1');
        // 生成器恢复时上一条的 flush 已经完成：此时库里应能看到它。
        savedAt.add(await db.countAll());
        yield meta(key: '10.1000/i2', title: 'I2', doi: '10.1000/i2');
        savedAt.add(await db.countAll());
        throw StateError('模拟取数流中断');
      }

      final report = await ImportPipeline(db).runStream('doi', interrupted());

      expect(savedAt, [1, 2]);
      expect(report.created, 2);
      expect(report.abortedReason, isA<String>());
      expect(await db.countAll(), 2);

      final run = (await db.watchImportRuns().first).single;
      expect(run.status, 'failed');
      expect(run.createdCount, 2);
    });

    test('取消：停止后续记录，已 flush 的条目保留且不回滚', () async {
      var cancel = false;
      final records = [
        for (var i = 0; i < 5; i++)
          meta(key: '10.1000/x$i', title: 'X$i', doi: '10.1000/x$i'),
      ];

      final report = await ImportPipeline(
        db,
        isCancelled: () => cancel,
        onProgress: (progress) {
          if (progress.processed >= 2) cancel = true;
        },
      ).runRecords('doi', records);

      expect(report.created, 2);
      expect(report.abortedReason, contains('取消'));
      expect(await db.countAll(), 2);
      expect(
        (await db.watchItemSummaries(const ItemQuery()).first).length,
        2,
      );

      final run = (await db.watchImportRuns().first).single;
      expect(run.status, 'cancelled');
      expect(run.createdCount, 2);
    });
  });

  group('本地 PDF 批量导入：逐文件容错', () {
    late Directory tmp;
    late FileStore store;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('pipeline_pdf_');
      store = FileStore(tmp);
    });

    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    File pdfFile(String name, List<int> bytes) =>
        File('${tmp.path}/$name')..writeAsBytesSync(bytes);

    test('单个文件解析失败不影响其余文件，失败文件的字节被清理', () async {
      final alpha = pdfFile('alpha.pdf', [0x25, 0x50, 0x44, 0x46, 1]);
      final broken = pdfFile('broken.pdf', [0x25, 0x50, 0x44, 0x46, 2]);
      final gamma = pdfFile('gamma.pdf', [0x25, 0x50, 0x44, 0x46, 3]);
      // 第 2 次 inspect 抛错：模拟单个 PDF 损坏/解析崩溃。
      final service = PdfImportService(
        db: db,
        store: store,
        inspector: _FlakyInspector(throwOnCall: 2),
      );

      final progress = <(int, int, String)>[];
      final report = await service.importFiles(
        [alpha, broken, gamma],
        onProgress: (done, total, fileName) =>
            progress.add((done, total, fileName)),
      );

      // 另外两个照常入库（只有文件、没有元数据 → 孤儿附件），失败只记一条。
      expect(report.created, 2);
      expect(report.failed, 1);
      expect(report.failures.single.title, 'broken.pdf');
      expect(report.failures.single.reason, contains('文件导入失败'));

      // 进度：每个文件开始前回调一次，收尾再回调一次。
      expect(progress.map((p) => p.$1), [0, 1, 2, 3]);
      expect(progress[1].$3, 'broken.pdf');
      expect(progress.last.$2, 3);

      // 解析失败的文件不会产生附件行，其字节也不该留在磁盘上变成隐形孤儿。
      expect(await service.findOrphans(), isEmpty);
    });
  });
}
