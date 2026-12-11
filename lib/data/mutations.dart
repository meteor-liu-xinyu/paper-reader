import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:drift/native.dart' show SqliteException;
import '../core/annotation_anchor.dart';
import '../core/text_util.dart';
import 'collab_mutations.dart';
import 'collab_queries.dart';
import 'database.dart';
import 'library_queries.dart';
import 'local_identity.dart';

/// 写入层。所有跨表写入都包在事务里；单条失败由调用方决定回滚粒度。
extension LibraryMutations on AppDatabase {
  // ---------------------------------------------------------------- 条目

  Future<int> insertItem({
    required String title,
    String? abstractText,
    String? doi,
    String? arxivId,
    int? year,
    String? venue,
    String itemType = 'article',
    String readingStatus = 'unread',
    String metadataStatus = 'partial',
    List<String> authors = const [],
    List<String> tags = const [],
    List<int> collectionIds = const [],
    List<ItemSourceSeed> sources = const [],
  }) {
    return transaction(() async {
      final normalizedTitle = normalizeTitle(title);
      final id = await into(items).insert(ItemsCompanion.insert(
        title: normalizedTitle.isEmpty ? '(无标题)' : normalizedTitle,
        abstractText: Value(abstractText),
        doi: Value(normalizeDoi(doi)),
        arxivId: Value(normalizeArxivId(arxivId)),
        year: Value(year),
        venue: Value(venue),
        itemType: Value(itemType),
        readingStatus: Value(readingStatus),
        metadataStatus: Value(metadataStatus),
        searchText: Value(buildSearchTokens('$normalizedTitle ${abstractText ?? ''}')),
      ));
      await _replaceAuthors(id, authors);
      await _replaceTags(id, tags);
      await _replaceCollections(id, collectionIds);
      for (final s in sources) {
        await into(itemSources).insert(
          ItemSourcesCompanion.insert(
            itemId: id,
            sourceType: s.type,
            sourceKey: s.key,
            sourceVersion: Value(s.version),
          ),
          mode: InsertMode.insertOrIgnore,
        );
      }
      return id;
    });
  }

  Future<void> updateItemMetadata(
    int id, {
    required String title,
    String? abstractText,
    String? doi,
    String? arxivId,
    int? year,
    String? venue,
    String? itemType,
    String? readingStatus,
    String? metadataStatus,
  }) async {
    final normalizedTitle = normalizeTitle(title);
    await (update(items)..where((t) => t.id.equals(id))).write(
      ItemsCompanion(
        title: Value(normalizedTitle.isEmpty ? '(无标题)' : normalizedTitle),
        abstractText: Value(abstractText),
        doi: Value(normalizeDoi(doi)),
        arxivId: Value(normalizeArxivId(arxivId)),
        year: Value(year),
        venue: Value(venue),
        itemType: itemType == null ? const Value.absent() : Value(itemType),
        readingStatus:
            readingStatus == null ? const Value.absent() : Value(readingStatus),
        metadataStatus:
            metadataStatus == null ? const Value.absent() : Value(metadataStatus),
        searchText:
            Value(buildSearchTokens('$normalizedTitle ${abstractText ?? ''}')),
        modifiedAt: Value(DateTime.now()),
      ),
    );
  }

  Future<void> setReadingStatus(int id, String status) async {
    assert(const {'unread', 'reading', 'read'}.contains(status));
    await (update(items)..where((t) => t.id.equals(id))).write(
      ItemsCompanion(
        readingStatus: Value(status),
        modifiedAt: Value(DateTime.now()),
      ),
    );
  }

  /// 软删除：条目仍在库中，默认查询不返回。
  Future<void> softDeleteItem(int id) async {
    await (update(items)..where((t) => t.id.equals(id))).write(
      ItemsCompanion(deletedAt: Value(DateTime.now())),
    );
  }

  Future<void> restoreItem(int id) async {
    await (update(items)..where((t) => t.id.equals(id))).write(
      const ItemsCompanion(deletedAt: Value(null)),
    );
  }

  /// 物理删除，返回其下附件的相对路径，交由文件层清理。
  Future<List<String>> purgeItem(int id) async {
    return transaction(() async {
      final paths = await (select(attachments)..where((t) => t.itemId.equals(id)))
          .get()
          .then((rows) => rows.map((a) => a.relPath).toList());
      await (delete(items)..where((t) => t.id.equals(id))).go();
      return paths;
    });
  }

  // ---------------------------------------------------------------- 作者

  /// 追加作者到条目末尾（合并导入时使用，不重建整个作者列表）。
  Future<void> addAuthorToItem(int itemId, String rawName) async {
    final name = normalizePersonName(rawName);
    if (name.isEmpty) return;
    final authorId = await _ensureAuthor(name);
    final existing = await (select(itemAuthors)
          ..where((t) => t.itemId.equals(itemId) & t.authorId.equals(authorId)))
        .getSingleOrNull();
    if (existing != null) return;
    final row = await customSelect(
      'SELECT COALESCE(MAX(position), -1) AS m FROM item_authors WHERE item_id = ?',
      variables: [Variable<int>(itemId)],
      readsFrom: {itemAuthors},
    ).getSingle();
    final next = ((row.data['m'] as num).toInt()) + 1;
    await into(itemAuthors).insert(ItemAuthorsCompanion.insert(
      itemId: itemId,
      authorId: authorId,
      position: next,
    ));
  }

  /// 登记来源凭据。同一 (type, key) 只保留一条，重复导入即幂等。
  Future<void> addSourceLink(
    int itemId,
    String sourceType,
    String sourceKey, {
    int? version,
  }) async {
    await into(itemSources).insert(
      ItemSourcesCompanion.insert(
        itemId: itemId,
        sourceType: sourceType,
        sourceKey: sourceKey,
        sourceVersion: Value(version),
      ),
      mode: InsertMode.insertOrIgnore,
    );
  }

  Future<void> _replaceAuthors(int itemId, List<String> names) async {
    // 整表替换必须在一个事务里：先 DELETE 再逐条插入，中途并发写/进程被杀
    // 会让条目丢掉全部作者。
    await transaction(() async {
      await (delete(itemAuthors)..where((t) => t.itemId.equals(itemId))).go();
      var position = 0;
      final seen = <int>{};
      for (final raw in names) {
        final name = normalizePersonName(raw);
        if (name.isEmpty) continue;
        final authorId = await _ensureAuthor(name);
        if (!seen.add(authorId)) continue;
        await into(itemAuthors).insert(ItemAuthorsCompanion.insert(
          itemId: itemId,
          authorId: authorId,
          position: position++,
        ));
      }
    });
  }

  Future<int> _ensureAuthor(String name) async {
    final key = personNameKey(name);
    final existing = await (select(authors)..where((t) => t.nameNorm.equals(key)))
        .getSingleOrNull();
    if (existing != null) return existing.id;
    await into(authors).insert(
      AuthorsCompanion.insert(name: name, nameNorm: key),
      mode: InsertMode.insertOrIgnore,
    );
    // INSERT OR IGNORE 命中冲突时不更新 last_insert_rowid，返回值可能属于
    // 上一条语句；这里回查一次拿到真正的主键（并发导入时会走到这个分支）。
    final row = await (select(authors)..where((t) => t.nameNorm.equals(key)))
        .getSingleOrNull();
    return row!.id;
  }

  // ---------------------------------------------------------------- 整表替换

  /// 编辑页保存作者：整表替换，位置按输入顺序重排。
  Future<void> setAuthors(int itemId, List<String> names) =>
      _replaceAuthors(itemId, names);

  /// 编辑页保存标签：整表替换。
  Future<void> setTags(int itemId, List<String> names) =>
      _replaceTags(itemId, names);

  // ---------------------------------------------------------------- 标签

  Future<void> _replaceTags(int itemId, List<String> names) async {
    // 与作者同理：删除 + 重建必须原子，否则失败后标签全丢。
    await transaction(() async {
      await (delete(itemTags)..where((t) => t.itemId.equals(itemId))).go();
      final seen = <String>{};
      for (final raw in names) {
        final norm = normalizeText(raw);
        if (norm.isEmpty || !seen.add(norm)) continue;
        final tagId = await ensureTag(raw);
        await into(itemTags).insert(
          ItemTagsCompanion.insert(itemId: itemId, tagId: tagId),
          mode: InsertMode.insertOrIgnore,
        );
      }
    });
  }

  Future<int> ensureTag(String rawName) async {
    final norm = normalizeText(rawName);
    final existing = await (select(tags)..where((t) => t.nameNorm.equals(norm)))
        .getSingleOrNull();
    if (existing != null) return existing.id;
    await into(tags).insert(
      TagsCompanion.insert(name: rawName.trim(), nameNorm: norm),
      mode: InsertMode.insertOrIgnore,
    );
    // 同 _ensureAuthor：IGNORE 命中时回查主键，避免拿到上一条语句的 rowid。
    final row = await (select(tags)..where((t) => t.nameNorm.equals(norm)))
        .getSingleOrNull();
    return row!.id;
  }

  Future<void> addTagToItem(int itemId, String name) async {
    final tagId = await ensureTag(name);
    await into(itemTags).insert(
      ItemTagsCompanion.insert(itemId: itemId, tagId: tagId),
      mode: InsertMode.insertOrIgnore,
    );
  }

  Future<void> removeTagFromItem(int itemId, int tagId) async {
    await (delete(itemTags)
          ..where((t) => t.itemId.equals(itemId) & t.tagId.equals(tagId)))
        .go();
  }

  Future<void> renameTag(int tagId, String newName) async {
    await (update(tags)..where((t) => t.id.equals(tagId))).write(
      TagsCompanion(
        name: Value(newName.trim()),
        nameNorm: Value(normalizeText(newName)),
      ),
    );
  }

  /// 删除标签：级联清空 item_tags，条目本身不受影响。
  Future<void> deleteTag(int tagId) async {
    await (delete(tags)..where((t) => t.id.equals(tagId))).go();
  }

  // ---------------------------------------------------------------- 集合

  Future<void> _replaceCollections(int itemId, List<int> collectionIds) async {
    await (delete(itemCollections)..where((t) => t.itemId.equals(itemId))).go();
    for (final cid in collectionIds.toSet()) {
      await into(itemCollections).insert(
        ItemCollectionsCompanion.insert(itemId: itemId, collectionId: cid),
        mode: InsertMode.insertOrIgnore,
      );
    }
  }

  Future<int> createCollection(String name, {int? parentId}) async {
    return into(collections).insert(CollectionsCompanion.insert(
      name: name.trim(),
      nameNorm: normalizeText(name),
      parentId: Value(parentId),
    ));
  }

  Future<void> renameCollection(int id, String name) async {
    await (update(collections)..where((t) => t.id.equals(id))).write(
      CollectionsCompanion(
        name: Value(name.trim()),
        nameNorm: Value(normalizeText(name)),
      ),
    );
  }

  /// 移动集合。先做循环检测：新父节点不得落在自身子树内。
  Future<bool> moveCollection(int id, int? newParentId) async {
    if (newParentId == null) {
      await (update(collections)..where((t) => t.id.equals(id)))
          .write(const CollectionsCompanion(parentId: Value(null)));
      return true;
    }
    if (newParentId == id) return false;
    final subtree = await collectionSubtreeIds(id);
    if (subtree.contains(newParentId)) return false;
    await (update(collections)..where((t) => t.id.equals(id)))
        .write(CollectionsCompanion(parentId: Value(newParentId)));
    return true;
  }

  Future<void> deleteCollection(int id) async {
    await (delete(collections)..where((t) => t.id.equals(id))).go();
  }

  Future<void> addItemToCollection(int itemId, int collectionId) async {
    await into(itemCollections).insert(
      ItemCollectionsCompanion.insert(itemId: itemId, collectionId: collectionId),
      mode: InsertMode.insertOrIgnore,
    );
  }

  Future<void> removeItemFromCollection(int itemId, int collectionId) async {
    await (delete(itemCollections)
          ..where((t) => t.itemId.equals(itemId) & t.collectionId.equals(collectionId)))
        .go();
  }

  // ---------------------------------------------------------------- 笔记

  Future<int> addNote(int itemId, String content, {int userId = kLocalUserId}) {
    return into(notes).insert(NotesCompanion.insert(
      itemId: itemId,
      userId: Value(userId),
      content: content,
    ));
  }

  /// 笔记归属校验：WHERE 里带 user_id，改不到别人的笔记就是 0 行受影响。
  Future<void> updateNote(int noteId, String content,
      {int userId = kLocalUserId}) async {
    await (update(notes)
          ..where((t) => t.id.equals(noteId) & t.userId.equals(userId)))
        .write(
      NotesCompanion(content: Value(content), updatedAt: Value(DateTime.now())),
    );
  }

  Future<void> deleteNote(int noteId, {int userId = kLocalUserId}) async {
    await (delete(notes)
          ..where((t) => t.id.equals(noteId) & t.userId.equals(userId)))
        .go();
  }

  // ---------------------------------------------------------------- 附件

  Future<int> insertAttachment({
    required String relPath,
    required String sha256,
    required String originalName,
    required int byteSize,
    int? pageCount,
    int? itemId,
  }) {
    return into(attachments).insert(AttachmentsCompanion.insert(
      itemId: Value(itemId),
      relPath: relPath,
      sha256: sha256,
      originalName: originalName,
      byteSize: byteSize,
      pageCount: Value(pageCount),
    ));
  }

  Future<void> attachToItem(int attachmentId, int itemId) async {
    await (update(attachments)..where((t) => t.id.equals(attachmentId)))
        .write(AttachmentsCompanion(itemId: Value(itemId)));
  }

  Future<void> softDeleteAttachment(int attachmentId) async {
    await (update(attachments)..where((t) => t.id.equals(attachmentId)))
        .write(AttachmentsCompanion(deletedAt: Value(DateTime.now())));
  }

  /// 删除附件行，返回其相对路径交由文件层清理。
  ///
  /// 注意：标注/回复通过外键 ON DELETE CASCADE 随附件行一起物理删除，
  /// 因此 UI 必须先把"该附件上的 N 条标注会一起消失"说清楚（见详情页）。
  /// 外键不改 NO ACTION 就留不住墓碑，所以这里不做假的软删。
  Future<String?> deleteAttachment(int attachmentId) async {
    return transaction(() async {
      final row =
          await (select(attachments)..where((t) => t.id.equals(attachmentId)))
              .getSingleOrNull();
      if (row == null) return null;
      await (delete(attachments)..where((t) => t.id.equals(attachmentId))).go();
      return row.relPath;
    });
  }

  /// 换文件（"替换附件"）：只改指向文件的四个字段，保留 attachment id，
  /// 因此阅读进度仍挂在同一行上 —— 替换后被重置是调用方的显式选择。
  Future<void> updateAttachmentFile(
    int attachmentId, {
    required String relPath,
    required String sha256,
    required String originalName,
    required int byteSize,
    int? pageCount,
  }) async {
    await (update(attachments)..where((t) => t.id.equals(attachmentId))).write(
      AttachmentsCompanion(
        relPath: Value(relPath),
        sha256: Value(sha256),
        originalName: Value(originalName),
        byteSize: Value(byteSize),
        pageCount: Value(pageCount),
      ),
    );
  }

  /// 相对路径是否仍被任何附件行引用（同内容多条目共享同一文件）。
  Future<bool> isRelPathReferenced(String relPath) async {
    final row = await customSelect(
      'SELECT 1 AS x FROM attachments WHERE rel_path = ? LIMIT 1',
      variables: [Variable<String>(relPath)],
      readsFrom: {attachments},
    ).getSingleOrNull();
    return row != null;
  }

  Future<void> resetReadingProgress(int attachmentId,
      {int userId = kLocalUserId}) async {
    await (delete(readingProgress)
          ..where((t) =>
              t.attachmentId.equals(attachmentId) & t.userId.equals(userId)))
        .go();
  }

  // ---------------------------------------------------------------- 书签

  /// 给某一页加书签。同一用户同一页重复添加是幂等的（唯一索引兜底）。
  Future<void> addBookmark({
    required int attachmentId,
    required int page,
    int userId = kLocalUserId,
  }) async {
    await into(bookmarks).insert(
      BookmarksCompanion.insert(
        attachmentId: attachmentId,
        userId: userId,
        page: page,
      ),
      mode: InsertMode.insertOrIgnore,
    );
  }

  Future<void> removeBookmark({
    required int attachmentId,
    required int page,
    int userId = kLocalUserId,
  }) async {
    await (delete(bookmarks)
          ..where((t) =>
              t.attachmentId.equals(attachmentId) &
              t.userId.equals(userId) &
              t.page.equals(page)))
        .go();
  }

  /// 阅读进度写入。翻页是高频事件，调用方需防抖（见阅读器实现）。
  /// 多人共读时同一附件每人一行，主键为 (attachment_id, user_id)。
  ///
  /// [zoomMode] / [zoomPercent] 记录"上次读到什么姿态"，下次打开恢复；
  /// 传 null 表示不改（其它调用方只关心页码时不会被覆盖）。
  Future<void> saveReadingProgress(int attachmentId, int page,
      {int userId = kLocalUserId,
      String? zoomMode,
      double? zoomPercent}) async {
    await into(readingProgress).insert(
      ReadingProgressCompanion.insert(
        attachmentId: attachmentId,
        userId: userId,
        lastPage: Value(page),
        zoomMode: Value(zoomMode ?? 'page'),
        zoomPercent: Value(zoomPercent),
      ),
      onConflict: DoUpdate(
        (old) => ReadingProgressCompanion(
          lastPage: Value(page),
          zoomMode:
              zoomMode == null ? const Value.absent() : Value(zoomMode),
          zoomPercent: zoomPercent == null
              ? const Value.absent()
              : Value(zoomPercent),
          updatedAt: Value(DateTime.now()),
        ),
        target: [readingProgress.attachmentId, readingProgress.userId],
      ),
    );
  }

  // ---------------------------------------------------------------- 导入批次

  Future<int> startImportRun(String sourceType) {
    return into(importRuns).insert(ImportRunsCompanion.insert(
      sourceType: sourceType,
      status: const Value('running'),
    ));
  }

  Future<void> finishImportRun(
    int id, {
    required String status,
    int created = 0,
    int merged = 0,
    int skipped = 0,
    int failed = 0,
    String? message,
  }) async {
    await (update(importRuns)..where((t) => t.id.equals(id))).write(
      ImportRunsCompanion(
        finishedAt: Value(DateTime.now()),
        status: Value(status),
        createdCount: Value(created),
        mergedCount: Value(merged),
        skippedCount: Value(skipped),
        failedCount: Value(failed),
        message: Value(message),
      ),
    );
  }

  Stream<List<ImportRun>> watchImportRuns({int limit = 20}) {
    return (select(importRuns)
          ..orderBy([(t) => OrderingTerm.desc(t.startedAt)])
          ..limit(limit))
        .watch();
  }

  Future<Attachment?> findAttachmentByHash(String sha256) {
    return (select(attachments)..where((t) => t.sha256.equals(sha256)))
        .getSingleOrNull();
  }

  Future<Attachment?> findAttachmentById(int id) {
    return (select(attachments)..where((t) => t.id.equals(id))).getSingleOrNull();
  }

  /// 条目下是否有可用附件（软删除的不算）。导入前用它决定要不要重新抓全文。
  Future<bool> itemHasPdf(int itemId) async {
    final row = await (select(attachments)
          ..where((t) => t.itemId.equals(itemId) & t.deletedAt.isNull())
          ..limit(1))
        .getSingleOrNull();
    return row != null;
  }

  Future<Item?> findItemByDoi(String doi) {
    final normalized = normalizeDoi(doi);
    if (normalized == null) return Future.value(null);
    return (select(items)..where((t) => t.doi.equals(normalized))).getSingleOrNull();
  }

  Future<Item?> findItemByArxivId(String arxivId) {
    final normalized = normalizeArxivId(arxivId);
    if (normalized == null) return Future.value(null);
    return (select(items)..where((t) => t.arxivId.equals(normalized)))
        .getSingleOrNull();
  }

  Future<Item?> findItemBySource(String sourceType, String sourceKey) async {
    final row = await customSelect(
      'SELECT i.* FROM item_sources s JOIN items i ON i.id = s.item_id '
      'WHERE s.source_type = ? AND s.source_key = ? LIMIT 1',
      variables: [Variable<String>(sourceType), Variable<String>(sourceKey)],
      readsFrom: {itemSources, items},
    ).getSingleOrNull();
    if (row == null) return null;
    return (select(items)..where((t) => t.id.equals(row.data['id'] as int)))
        .getSingle();
  }
}

class ItemSourceSeed {
  const ItemSourceSeed({required this.type, required this.key, this.version});
  final String type;
  final String key;
  final int? version;
}

/// 乐观锁冲突：提交时的 version 已被其他写者推进。
class AnnotationConflictException implements Exception {
  const AnnotationConflictException(this.id);
  final int id;

  @override
  String toString() => '标注 $id 版本冲突，请刷新后重试';
}

/// 操作者无权修改/删除该标注（非本人且非组的 owner/editor）。
class AnnotationPermissionException implements Exception {
  const AnnotationPermissionException(this.id);
  final int id;

  @override
  String toString() => '没有权限操作标注 $id';
}

/// 标注写入层。
///
/// 三条并发纪律：
/// 1. 锚点唯一索引兜底重复高亮——冲突即去重，返回既有行而不是报错；
/// 2. 更新走 `WHERE id = ? AND version = ?`，0 行受影响即冲突；
/// 3. 删除只打 tombstone（`deleted_at`），给未来同步层留追删依据。
extension AnnotationMutations on AppDatabase {
  /// 新建标注。同一用户对同一句的重复提交会被去重，返回既有 id。
  ///
  /// [rects] 为 PDF 坐标下的 [left, top, right, bottom] 列表。
  Future<int> createAnnotation({
    required int attachmentId,
    required int page,
    required String quote,
    required List<List<double>> rects,
    String color = 'yellow',
    String? comment,
    int? groupId,
    int userId = kLocalUserId,
  }) async {
    final anchor = annotationAnchorHash(page: page, quote: quote, rects: rects);
    final companion = AnnotationsCompanion.insert(
      clientUuid: newClientUuid(),
      attachmentId: attachmentId,
      userId: userId,
      groupId: Value(groupId),
      page: page,
      color: Value(color),
      quote: quote,
      comment: Value(_blankToNull(comment)),
      anchorHash: anchor,
      rectsJson: jsonEncode(rects),
    );
    try {
      // 业务行与活动流必须同事务：否则可能出现"标注在、活动不在"的半截状态。
      return await transaction(() async {
        final id = await into(annotations).insert(companion);
        final att = await findAttachmentById(attachmentId);
        await recordLog(
          kind: 'annotation',
          actorId: userId,
          groupId: groupId,
          itemId: att?.itemId,
          attachmentId: attachmentId,
          summary: '标注：${quote.length > 40 ? '${quote.substring(0, 40)}…' : quote}',
          payload: {'page': page, 'color': color},
        );
        return id;
      });
    } on SqliteException catch (e) {
      // SQLITE_CONSTRAINT_UNIQUE（2067）：同锚点已存在，视为去重成功。
      // 注意 resultCode 是主码（CONSTRAINT = 19），判唯一必须用扩展码。
      if (e.extendedResultCode != 2067) rethrow;
      // 回查必须带上 group 维度（NULL 单独判）：同一锚点在"私人"与"某组"
      // 是可以各存一条的，不限定就会查出多行。
      final existing = await (select(annotations)
            ..where((t) =>
                t.attachmentId.equals(attachmentId) &
                t.userId.equals(userId) &
                t.page.equals(page) &
                t.anchorHash.equals(anchor) &
                t.deletedAt.isNull() &
                (groupId == null ? t.groupId.isNull() : t.groupId.equals(groupId))))
          .getSingleOrNull();
      if (existing != null) {
        // 同一句被重复划选：返回既有标注，但把本次输入的批注/颜色合并进去。
        // 之前这里直接 return，用户重新划同一句写的批注会静默丢失。
        final wantedComment = _blankToNull(comment);
        final patch = AnnotationsCompanion(
          comment:
              wantedComment == null ? const Value.absent() : Value(wantedComment),
          color: color == existing.color ? const Value.absent() : Value(color),
          version: Value(existing.version + 1),
          updatedAt: Value(DateTime.now()),
        );
        if (wantedComment != null || color != existing.color) {
          await (update(annotations)..where((t) => t.id.equals(existing.id)))
              .write(patch);
        }
        return existing.id;
      }
      rethrow;
    }
  }

  /// 更新评论/颜色。归属规则：仅作者本人；乐观锁失败抛 [AnnotationConflictException]，
  /// 越权抛 [AnnotationPermissionException]（先取行判定，再带版本条件写回）。
  Future<void> updateAnnotation({
    required int id,
    required int expectedVersion,
    String? comment,
    String? color,
    int actorId = kLocalUserId,
  }) async {
    final row = await findAnnotationById(id);
    if (row == null || row.deletedAt != null) throw AnnotationConflictException(id);
    if (row.userId != actorId) throw AnnotationPermissionException(id);
    final affected = await (update(annotations)
          ..where((t) => t.id.equals(id) & t.version.equals(expectedVersion)))
        .write(AnnotationsCompanion(
      comment: comment == null
          ? const Value.absent()
          : Value(_blankToNull(comment)),
      color: color == null ? const Value.absent() : Value(color),
      version: Value(expectedVersion + 1),
      updatedAt: Value(DateTime.now()),
    ));
    if (affected == 0) throw AnnotationConflictException(id);
  }

  /// 软删除。归属规则：作者本人可删；组内标注额外允许该组 owner/editor 清理
  /// （与创建时的"可写成员"语义对称）。私人标注任何人不得代删。
  Future<void> deleteAnnotation(int id, {int actorId = kLocalUserId}) async {
    final row = await findAnnotationById(id);
    if (row == null || row.deletedAt != null) return;
    if (row.userId != actorId) {
      final groupId = row.groupId;
      if (groupId == null) throw AnnotationPermissionException(id);
      final role = await myGroupRole(groupId, userId: actorId);
      if (role != 'owner' && role != 'editor') {
        throw AnnotationPermissionException(id);
      }
    }
    final now = DateTime.now();
    await (update(annotations)..where((t) => t.id.equals(id))).write(
      AnnotationsCompanion(
        deletedAt: Value(now),
        updatedAt: Value(now),
      ),
    );
  }

  Future<int> addAnnotationComment({
    required int annotationId,
    required String body,
    int userId = kLocalUserId,
  }) {
    // 与 createAnnotation 一致：回复与活动流同事务。
    return transaction(() async {
      final id = await into(annotationComments).insert(
          AnnotationCommentsCompanion.insert(
        clientUuid: newClientUuid(),
        annotationId: annotationId,
        userId: userId,
        body: body,
      ));
      final annotation = await findAnnotationById(annotationId);
      if (annotation != null) {
        final att = await findAttachmentById(annotation.attachmentId);
        await recordLog(
          kind: 'reply',
          actorId: userId,
          groupId: annotation.groupId,
          itemId: att?.itemId,
          attachmentId: annotation.attachmentId,
          summary: '回复了标注：${body.length > 40 ? '${body.substring(0, 40)}…' : body}',
        );
      }
      return id;
    });
  }

  Future<AnnotationRecord?> findAnnotationById(int id) {
    return (select(annotations)..where((t) => t.id.equals(id)))
        .getSingleOrNull();
  }
}

String? _blankToNull(String? value) {
  final trimmed = value?.trim();
  return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
}
