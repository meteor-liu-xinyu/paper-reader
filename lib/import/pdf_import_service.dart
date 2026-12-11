import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/text_util.dart';
import '../data/database.dart';
import '../data/file_store.dart';
import '../data/mutations.dart';
import 'doi_adapter.dart';
import 'import_record.dart';
import 'pdf_download.dart';
import 'pdf_inspector.dart';
import 'pipeline.dart';

/// 本地 PDF 导入。
///
/// 元数据补全的降级链（pdfrx 不暴露内嵌 XMP，因此比设计稿少一级）：
///   1. 首页文本中的 DOI  → 回调 DOI 适配器补全
///   2. 首页文本中的 arXiv ID
///   3. 文件名中的 DOI / arXiv ID
///   4. 文件名作为标题，标记 metadata_status = 'none'
/// 任一环节失败都不阻塞文件入库 —— PDF 仍可阅读，只是缺少元数据。
class PdfImportService {
  PdfImportService({
    required this.db,
    required this.store,
    this.inspector = const PdfInspector(),
  });

  final AppDatabase db;
  final FileStore store;
  final PdfInspector inspector;

  Future<ImportReport> importFiles(List<File> files, {String? mailto}) async {
    final records = <ImportRecord>[];
    for (final file in files) {
      records.add(await buildRecord(file, mailto: mailto));
    }
    return ImportPipeline(db).runRecords('local_pdf', records);
  }

  /// 单个 PDF → 一条导入记录（文件已落盘）。
  Future<ImportRecord> buildRecord(File file, {String? mailto}) async {
    final stored = await store.ingest(file);
    final inspection =
        await inspector.inspect(store.absolutePath(stored.relPath));
    final fileName = p.basenameWithoutExtension(file.path);

    final doi = inspection.doi ?? extractDoi(fileName);
    final arxivId = inspection.arxivId ?? extractArxivId(fileName);

    ImportRecord? enriched;
    if (doi != null) {
      enriched = await _resolveDoi(doi, mailto: mailto);
    }

    final title = enriched?.title?.trim().isNotEmpty == true
        ? enriched!.title
        : fileName.replaceAll(RegExp(r'[_-]+'), ' ').trim();

    final seed = AttachmentSeed(
      relPath: stored.relPath,
      sha256: stored.sha256,
      byteSize: stored.byteSize,
      originalName: p.basename(file.path),
      pageCount: inspection.pageCount,
    );

    final metadataStatus = enriched != null
        ? (enriched.hasIdentifier ? 'complete' : 'partial')
        : (doi != null || arxivId != null ? 'partial' : 'none');

    return ImportRecord(
      sourceType: 'local_pdf',
      sourceKey: stored.sha256,
      title: title,
      abstractText: enriched?.abstractText,
      doi: enriched?.doi ?? doi,
      arxivId: enriched?.arxivId ?? arxivId,
      venue: enriched?.venue,
      year: enriched?.year,
      itemType: enriched?.itemType ?? 'article',
      authors: enriched?.authors ?? const [],
      tags: const [],
      metadataStatus: metadataStatus,
      attachment: seed,
    );
  }

  /// 把 PDF 直接挂到指定条目（用户从条目详情页"添加附件"）。
  Future<int?> attachToItem(File file, int itemId) async {
    final stored = await store.ingest(file);
    final existing = await db.findAttachmentByHash(stored.sha256);
    if (existing != null) {
      if (existing.itemId == null) {
        await db.attachToItem(existing.id, itemId);
        return existing.id;
      }
      return existing.id;
    }
    final inspection =
        await inspector.inspect(store.absolutePath(stored.relPath));
    return db.insertAttachment(
      relPath: stored.relPath,
      sha256: stored.sha256,
      originalName: p.basename(file.path),
      byteSize: stored.byteSize,
      pageCount: inspection.pageCount,
      itemId: itemId,
    );
  }

  /// 给已有条目补一份全文（条目详情页"获取全文"）。
  ///
  /// 只走开放获取：arXiv ID 直连官方 PDF，DOI 先问 Unpaywall 再退回
  /// CrossRef 的 TDM 链接。拿不到就如实返回原因，不做网页抓取或绕过登录。
  Future<({bool ok, String? error})> fetchFullTextForItem(
    Item item, {
    String? mailto,
  }) async {
    if (await db.itemHasPdf(item.id)) {
      return (ok: false, error: '该条目已有 PDF 附件');
    }

    String? url;
    final arxivId = item.arxivId;
    if (arxivId != null && arxivId.isNotEmpty) {
      url = 'https://arxiv.org/pdf/$arxivId';
    }
    final doi = item.doi;
    if (url == null && doi != null && doi.isNotEmpty) {
      // 复用 DOI 适配器：它已经内含 Unpaywall → CrossRef 的先后顺序。
      final record = await _resolveDoi(doi, mailto: mailto);
      url = record?.pdfUrl;
    }
    if (url == null) {
      return (ok: false, error: '未找到开放获取全文（可先补 DOI，或在设置里填邮箱）');
    }

    final downloader = PdfDownloader(store: store);
    try {
      final result = await downloader.fetch(url, name: item.title);
      final seed = result.seed;
      if (seed == null) return (ok: false, error: result.error ?? '下载失败');

      final existing = await db.findAttachmentByHash(seed.sha256);
      if (existing != null) {
        if (existing.itemId == item.id) return (ok: true, error: null);
        if (existing.itemId == null) {
          await db.attachToItem(existing.id, item.id);
          return (ok: true, error: null);
        }
        // 一份文件只登记一行：同内容已挂在别的条目上，不能重复绑定。
        return (ok: false, error: '这份 PDF 已在库中（挂在另一条文献上）');
      }
      await db.insertAttachment(
        relPath: seed.relPath,
        sha256: seed.sha256,
        originalName: seed.originalName,
        byteSize: seed.byteSize,
        pageCount: seed.pageCount,
        itemId: item.id,
      );
      return (ok: true, error: null);
    } finally {
      downloader.close();
    }
  }

  Future<ImportRecord?> _resolveDoi(String doi, {String? mailto}) async {
    final adapter = DoiAdapter([doi], mailto: mailto);
    try {
      final records = await adapter.fetch().toList();
      if (records.isEmpty) return null;
      final record = records.first;
      if (record.failReason != null) return null;
      return record;
    } catch (_) {
      return null;
    } finally {
      await adapter.dispose();
    }
  }

  /// 换掉一个附件背后的文件。
  ///
  /// 保留 attachment id（阅读进度行不悬空），但进度会被重置为第一页 ——
  /// 换了文件后原页码没有意义。
  Future<({bool ok, String? error})> replaceAttachment(
      int attachmentId, File file) async {
    final old = await db.findAttachmentById(attachmentId);
    if (old == null) return (ok: false, error: '附件不存在');

    final stored = await store.ingest(file);
    if (stored.sha256 == old.sha256) return (ok: true, error: null);

    final clash = await db.findAttachmentByHash(stored.sha256);
    if (clash != null && clash.id != attachmentId) {
      // 同一份文件已经在库里（很可能已挂在别的条目上），不重复绑定。
      if (!stored.existed) await store.delete(stored.relPath);
      return (ok: false, error: '这个 PDF 已在库中，不能重复绑定到同一附件');
    }

    final inspection =
        await inspector.inspect(store.absolutePath(stored.relPath));
    await db.updateAttachmentFile(
      attachmentId,
      relPath: stored.relPath,
      sha256: stored.sha256,
      originalName: p.basename(file.path),
      byteSize: stored.byteSize,
      pageCount: inspection.pageCount,
    );
    await db.resetReadingProgress(attachmentId);

    if (!await db.isRelPathReferenced(old.relPath)) {
      await store.delete(old.relPath);
    }
    return (ok: true, error: null);
  }

  /// 删除附件行；文件只有在没有任何行引用时才真正删除。
  Future<void> deleteAttachment(int attachmentId) async {
    final relPath = await db.deleteAttachment(attachmentId);
    if (relPath == null) return;
    if (!await db.isRelPathReferenced(relPath)) {
      await store.delete(relPath);
    }
  }

  /// 孤儿 PDF 清理：返回磁盘上存在但数据库未登记的文件。
  Future<List<String>> findOrphans() async {
    final rows = await db.customSelect(
      'SELECT rel_path FROM attachments',
      readsFrom: {db.attachments},
    ).get();
    final known = rows.map((r) => r.data['rel_path'] as String).toSet();
    return store.findOrphans(known);
  }
}
