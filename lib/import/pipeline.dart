import 'package:drift/drift.dart';

import '../core/text_util.dart';
import '../data/database.dart';
import '../data/library_queries.dart';
import '../data/mutations.dart';
import 'http_client.dart';
import 'import_record.dart';
import 'pdf_download.dart';
import 'source_adapter.dart';

/// 统一导入管道：规范化 → 解析归并 → 分块事务 → 摘要。
///
/// 事务粒度的取舍：整批一个事务会让一条脏数据回滚全部；每条一个事务则
/// 每条一次 fsync。[chunkSize] 决定"攒多少条再提交一次"，块内仍保持
/// 每条一个 savepoint：单条失败只回滚自身，不连累同批。
///
/// 默认 `chunkSize = 1`（每条提交）：论文导入的瓶颈在下载与解析而不是
/// fsync，把窗口压到最小后，进程被杀最多丢"正在处理的那一条"，已完成
/// 的条目一定已入库。调大能减少事务次数，但中断时的丢失面随之变大。
class ImportPipeline {
  ImportPipeline(
    this.db, {
    this.chunkSize = 1,
    this.onProgress,
    this.downloader,
    this.isCancelled,
  });

  final AppDatabase db;

  /// 每完成多少条 flush 一次（见类注释）。默认 1。
  final int chunkSize;

  final void Function(ImportProgress progress)? onProgress;

  /// 可选取消检查：每条记录开始处理前询问一次。
  ///
  /// 返回 true 时停止消费后续记录，已 flush 的条目保留（不回滚），
  /// 报告以 `abortedReason` 非空 + 批次状态 `cancelled` 表达。
  final bool Function()? isCancelled;

  /// 非空时，凡带 [ImportRecord.pdfUrl] 的记录都会先把全文抓下来再入库。
  ///
  /// 放在管道而不是适配器里：下载失败只是"没有附件"，不该让元数据也丢掉，
  /// 而"失败继续"正是管道已经在做的事。
  final PdfFetcher? downloader;

  Future<ImportReport> run(SourceAdapter adapter) {
    return _execute(
      adapter.sourceType,
      adapter.fetch(),
      onFinish: adapter.dispose,
    );
  }

  /// 已在上游完成取数的记录（本地 PDF 走这条路径）。
  Future<ImportReport> runRecords(String sourceType, List<ImportRecord> records) {
    return runStream(sourceType, Stream.fromIterable(records));
  }

  /// 直接消费记录流：适配器之外的调用方（自定义取数、测试注入中断流）。
  Future<ImportReport> runStream(
    String sourceType,
    Stream<ImportRecord> records,
  ) {
    return _execute(sourceType, records);
  }

  Future<ImportReport> _execute(
    String sourceType,
    Stream<ImportRecord> stream, {
    Future<void> Function()? onFinish,
  }) async {
    final startedAt = DateTime.now();
    final runId = await db.startImportRun(sourceType);

    var created = 0;
    var merged = 0;
    var skipped = 0;
    var failed = 0;
    var withPdf = 0;
    var processed = 0;
    var cancelled = false;
    final failures = <ImportFailure>[];
    final pdfFailures = <ImportFailure>[];
    String? aborted;
    var buffer = <ImportRecord>[];

    Future<void> flush() async {
      if (buffer.isEmpty) return;
      final batch = buffer;
      buffer = <ImportRecord>[];
      await db.transaction(() async {
        for (final record in batch) {
          if (record.failReason != null) {
            failed++;
            failures.add(ImportFailure(
              key: record.sourceKey,
              reason: record.failReason!,
              title: record.title,
            ));
            continue;
          }
          try {
            // 每条一个 savepoint：单条失败只回滚自身，不连累同批。
            final outcome = await db.transaction(() => _writeOne(record));
            switch (outcome) {
              case ImportOutcome.created:
                created++;
              case ImportOutcome.merged:
                merged++;
              case ImportOutcome.skipped:
                skipped++;
              case ImportOutcome.failed:
                failed++;
            }
          } on _RecordFailure catch (e) {
            failed++;
            failures.add(ImportFailure(
              key: record.sourceKey,
              reason: e.reason,
              title: record.title,
            ));
          } catch (e) {
            failed++;
            failures.add(ImportFailure(
              key: record.sourceKey,
              reason: '写入失败：$e',
              title: record.title,
            ));
          }
        }
      });
    }

    try {
      await for (final raw in stream) {
        // 取消只在这里拦：正在处理的这条要么整体成功、要么整体回滚，
        // 不会留下半条数据；已 flush 的条目一律保留。
        if (isCancelled?.call() ?? false) {
          cancelled = true;
          break;
        }
        final record = await _maybeFetchPdf(raw);
        if (raw.attachment == null && record.attachment != null) withPdf++;
        if (record.pdfError != null) {
          pdfFailures.add(ImportFailure(
            key: record.sourceKey,
            reason: record.pdfError!,
            title: record.title,
          ));
        }
        buffer.add(record);
        processed++;
        onProgress?.call(ImportProgress(
          processed: processed,
          current: record.title ?? record.sourceKey,
        ));
        if (buffer.length >= chunkSize) await flush();
      }
      // 取消或正常结束时，把已处理完但还没提交的最后一块补上。
      await flush();
    } on SourceHttpException catch (e) {
      // 认证失败与不可恢复的网络错误：终止批次，保留已完成部分。
      aborted = e.message;
      await flush();
    } catch (e) {
      aborted = e.toString();
      await flush();
    } finally {
      await onFinish?.call();
    }

    final elapsed = DateTime.now().difference(startedAt);
    final String? abortMessage;
    final String status;
    if (cancelled) {
      // 与"出错中止"共用 abortedReason 通道：ImportReport 没有单独的取消字段，
      // 前缀「导入已取消」是 UI 区分两者（提示语、历史状态）的约定。
      status = 'cancelled';
      abortMessage = '导入已取消（已完成 $processed 条，已保留在库中）';
    } else if (aborted != null) {
      status = 'failed';
      abortMessage = aborted;
    } else {
      status = 'completed';
      abortMessage = null;
    }
    final message = abortMessage ??
        (failures.isEmpty
            ? null
            : failures.take(5).map((f) => '${f.title ?? f.key}: ${f.reason}').join(' | '));

    await db.finishImportRun(
      runId,
      status: status,
      created: created,
      merged: merged,
      skipped: skipped,
      failed: failed,
      message: message,
    );

    return ImportReport(
      runId: runId,
      sourceType: sourceType,
      created: created,
      merged: merged,
      skipped: skipped,
      failed: failed,
      failures: failures,
      elapsed: elapsed,
      withPdf: withPdf,
      pdfFailures: pdfFailures,
      abortedReason: abortMessage,
    );
  }

  /// 抓全文。任何失败都只降级为"没有附件"，绝不抛给上层。
  Future<ImportRecord> _maybeFetchPdf(ImportRecord record) async {
    final fetcher = downloader;
    final url = record.pdfUrl;
    if (fetcher == null || url == null || record.attachment != null) {
      return record;
    }
    if (record.failReason != null) return record;
    if (await _alreadyHasPdf(record)) return record;

    final result = await fetcher.fetch(
      url,
      headers: record.pdfHeaders,
      name: record.pdfName ?? record.title,
    );
    if (result.seed != null) {
      return record.copyWith(attachment: result.seed);
    }
    return record.copyWith(pdfError: result.error ?? '全文下载失败');
  }

  /// 库里已有这篇的 PDF 就不重复下载（重复导入同一 DOI / arXiv）。
  Future<bool> _alreadyHasPdf(ImportRecord record) async {
    Item? item = await db.findItemBySource(record.sourceType, record.sourceKey);
    if (item == null && record.arxivId != null) {
      item = await db.findItemByArxivId(record.arxivId!);
    }
    if (item == null && record.doi != null) {
      item = await db.findItemByDoi(record.doi!);
    }
    if (item == null) return false;
    return db.itemHasPdf(item.id);
  }

  Future<ImportOutcome> _writeOne(ImportRecord record) async {
    final seed = record.attachment;

    // 1) 同一份文件重复导入：文件层即可判定
    if (seed != null) {
      final existingFile = await db.findAttachmentByHash(seed.sha256);
      if (existingFile != null && existingFile.deletedAt == null) {
        if (existingFile.itemId != null) return ImportOutcome.skipped;
      }
    }

    // 2) 来源键优先（幂等），再退回 DOI / arXiv 跨源去重
    Item? item = await db.findItemBySource(record.sourceType, record.sourceKey);
    if (item == null && record.arxivId != null) {
      item = await db.findItemByArxivId(record.arxivId!);
    }
    if (item == null && record.doi != null) {
      item = await db.findItemByDoi(record.doi!);
    }

    if (item != null) {
      // 命中回收站里的条目：重新导入就是"我还要这篇"，先把它取回来。
      // 不恢复的话合并会写进一个列表查不到的条目，用户看不到任何结果。
      if (item.deletedAt != null) await db.restoreItem(item.id);
      await _merge(item, record);
      await db.addSourceLink(
        item.id,
        record.sourceType,
        record.sourceKey,
        version: record.sourceVersion,
      );
      await _applyCollections(item.id, record.collectionNames);
      if (seed != null) await _attach(item.id, seed);
      return ImportOutcome.merged;
    }

    // 3) 无元数据但有文件：孤儿附件是合法状态，不阻塞导入
    if (!record.hasMetadata) {
      if (seed != null) {
        await _attach(null, seed);
        return ImportOutcome.created;
      }
      throw const _RecordFailure('既无标题也无文件，无法建立条目');
    }

    final id = await db.insertItem(
      title: record.title!,
      abstractText: record.abstractText,
      doi: record.doi,
      arxivId: record.arxivId,
      year: record.year,
      venue: record.venue,
      itemType: record.itemType,
      metadataStatus: record.metadataStatus ?? _deriveMetadataStatus(record),
      authors: record.authors,
      tags: record.tags,
    );

    await _applyCollections(id, record.collectionNames);

    await db.addSourceLink(
      id,
      record.sourceType,
      record.sourceKey,
      version: record.sourceVersion,
    );
    if (seed != null) await _attach(id, seed);
    return ImportOutcome.created;
  }

  /// 把条目加入记录里指定的集合（按根级集合名，不存在则创建）。
  /// 新建与合并两条路径都要走：重新导入到集合时旧条目也应被归入。
  Future<void> _applyCollections(int itemId, List<String> names) async {
    for (final name in names) {
      final cid = await _ensureCollection(name);
      await db.addItemToCollection(itemId, cid);
    }
  }

  String _deriveMetadataStatus(ImportRecord record) {
    if (record.hasIdentifier && record.hasMetadata) return 'complete';
    if (record.hasMetadata) return 'partial';
    return 'none';
  }

  /// 合并策略：后到者只补空缺，不覆盖已有非空值（单向桥接的边界）。
  Future<void> _merge(Item item, ImportRecord record) async {
    final title = item.title.trim().isEmpty ? (record.title ?? item.title) : item.title;
    final doi = item.doi ?? normalizeDoi(record.doi);
    final arxivId = item.arxivId ?? normalizeArxivId(record.arxivId);
    final abstractText = (item.abstractText?.trim().isNotEmpty ?? false)
        ? item.abstractText
        : record.abstractText;
    final year = item.year ?? record.year;
    final venue = item.venue ?? record.venue;

    await db.updateItemMetadata(
      item.id,
      title: title,
      abstractText: abstractText,
      doi: doi,
      arxivId: arxivId,
      year: year,
      venue: venue,
      metadataStatus:
          (doi != null || arxivId != null) && title.trim().isNotEmpty
              ? 'complete'
              : item.metadataStatus,
    );

    // 只在条目尚无作者时补作者，避免跨源合并把署名表拆乱。
    final authorCount = await _countAuthors(item.id);
    if (authorCount == 0) {
      for (final name in record.authors) {
        await db.addAuthorToItem(item.id, name);
      }
    }
    for (final tag in record.tags) {
      await db.addTagToItem(item.id, tag);
    }
  }

  Future<int> _countAuthors(int itemId) async {
    final row = await db.customSelect(
      'SELECT COUNT(*) AS c FROM item_authors WHERE item_id = ?',
      variables: [Variable<int>(itemId)],
      readsFrom: {db.itemAuthors},
    ).getSingle();
    return (row.data['c'] as num).toInt();
  }

  Future<void> _attach(int? itemId, AttachmentSeed seed) async {
    final existing = await db.findAttachmentByHash(seed.sha256);
    if (existing != null) {
      if (existing.deletedAt != null) return;
      if (existing.itemId == null && itemId != null) {
        await db.attachToItem(existing.id, itemId);
      }
      return;
    }
    await db.insertAttachment(
      relPath: seed.relPath,
      sha256: seed.sha256,
      originalName: seed.originalName,
      byteSize: seed.byteSize,
      pageCount: seed.pageCount,
      itemId: itemId,
    );
  }

  Future<int> _ensureCollection(String name) async {
    final norm = normalizeText(name);
    final all = await db.allCollections();
    for (final c in all) {
      if (c.nameNorm == norm && c.parentId == null) return c.id;
    }
    return db.createCollection(name);
  }
}

class _RecordFailure implements Exception {
  const _RecordFailure(this.reason);
  final String reason;
}
