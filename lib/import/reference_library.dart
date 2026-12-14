import '../data/database.dart';
import '../data/file_store.dart';
import '../data/library_queries.dart';
import '../data/mutations.dart';

/// 一条参考文献在本地文献库中的落点（用于「已在库 / 分屏打开」）。
class ReferenceLibraryHit {
  const ReferenceLibraryHit({
    required this.itemId,
    required this.title,
    this.attachmentId,
    this.filePath,
    this.initialPage = 1,
  });

  final int itemId;
  final String title;
  final int? attachmentId;
  final String? filePath;
  final int initialPage;

  bool get hasPdf => attachmentId != null && filePath != null;
}

/// 按 DOI / arXiv ID / 来源键在库中找对应条目；返回附件与进度，
/// 供"在分屏中打开"与"已在库"徽章使用。
Future<ReferenceLibraryHit?> findLibraryReference(
  AppDatabase db,
  FileStore store, {
  required int userId,
  String? doi,
  String? arxivId,
  String? sourceType,
  String? sourceKey,
}) async {
  try {
    Item? item;
    if (sourceType != null && sourceKey != null && sourceKey.isNotEmpty) {
      item = await db.findItemBySource(sourceType, sourceKey);
      if (item != null && item.deletedAt != null) item = null;
    }
    if (item == null && arxivId != null && arxivId.isNotEmpty) {
      item = await db.findItemByArxivId(arxivId);
      if (item != null && item.deletedAt != null) item = null;
    }
    if (item == null && doi != null && doi.isNotEmpty) {
      item = await db.findItemByDoi(doi);
      if (item != null && item.deletedAt != null) item = null;
    }
    if (item == null) return null;

    Attachment? attachment;
    final lastId = await db.lastReadAttachmentId(item.id, userId: userId);
    if (lastId != null) {
      attachment = await db.findAttachmentById(lastId);
      if (attachment != null && attachment.deletedAt != null) attachment = null;
    }
    if (attachment == null) {
      final detail = await db.loadItemDetail(item.id, userId: userId);
      final attachments = detail?.attachments ?? const <Attachment>[];
      for (final a in attachments) {
        if (a.deletedAt == null) {
          attachment = a;
          break;
        }
      }
    }

    int initialPage = 1;
    if (attachment != null) {
      initialPage = await db.lastReadPage(attachment.id, userId: userId) ?? 1;
    }
    return ReferenceLibraryHit(
      itemId: item.id,
      title: item.title,
      attachmentId: attachment?.id,
      filePath: attachment == null ? null : store.absolutePath(attachment.relPath),
      initialPage: initialPage,
    );
  } catch (_) {
    // 库内查询失败不应该挡住"打开原文链接"。
    return null;
  }
}
