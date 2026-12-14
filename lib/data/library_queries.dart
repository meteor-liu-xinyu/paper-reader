import 'package:drift/drift.dart';

import '../core/text_util.dart';
import 'database.dart';
import 'local_identity.dart';
import 'models.dart';

/// 只读查询层。所有列表查询都走 `v_item_summary` 视图，避免 N+1。
extension LibraryQueries on AppDatabase {
  Set<ResultSetImplementation> get _summaryReads => {
        items,
        authors,
        itemAuthors,
        tags,
        itemTags,
        collections,
        itemCollections,
        attachments,
        readingProgress,
      };

  /// 列表查询。
  ///
  /// 视图里的 `last_page` 是"所有用户读得最深到哪页"（小组横条需要这个口径），
  /// 个人书架要的是"我读到哪页"，因此在同一行上追加 `my_last_page` 覆盖它。
  /// 两个口径都留着：切账号后列表不会显示别人的进度，组内横条仍能反映集体进度。
  Stream<List<ItemSummary>> watchItemSummaries(ItemQuery q,
      {int userId = kLocalUserId}) {
    final where = <String>[];
    final vars = <Variable>[];

    if (q.readingStatus != null) {
      where.add('v.reading_status = ?');
      vars.add(Variable<String>(q.readingStatus!));
    }
    if (q.metadataStatus != null) {
      where.add('v.metadata_status = ?');
      vars.add(Variable<String>(q.metadataStatus!));
    }
    if (q.yearFrom != null) {
      where.add('v.year IS NOT NULL AND v.year >= ?');
      vars.add(Variable<int>(q.yearFrom!));
    }
    if (q.yearTo != null) {
      where.add('v.year IS NOT NULL AND v.year <= ?');
      vars.add(Variable<int>(q.yearTo!));
    }
    if (q.collectionId != null) {
      // 集合筛选包含子集合：递归 CTE 求子树，再取该子树下的条目。
      where.add('v.id IN ('
          'WITH RECURSIVE sub(id) AS ('
          '  SELECT ? '
          '  UNION ALL '
          '  SELECT c.id FROM collections c JOIN sub ON c.parent_id = sub.id'
          ') '
          'SELECT ic.item_id FROM item_collections ic '
          'JOIN sub ON sub.id = ic.collection_id)');
      vars.add(Variable<int>(q.collectionId!));
    }
    if (q.tagId != null) {
      where.add('v.id IN (SELECT it.item_id FROM item_tags it WHERE it.tag_id = ?)');
      vars.add(Variable<int>(q.tagId!));
    }
    if (q.authorId != null) {
      where.add('v.id IN (SELECT ia.item_id FROM item_authors ia WHERE ia.author_id = ?)');
      vars.add(Variable<int>(q.authorId!));
    }
    if (q.search.trim().isNotEmpty) {
      final match = buildMatchQuery(q.search);
      if (match.isNotEmpty) {
        where.add('v.id IN (SELECT rowid FROM item_fts WHERE item_fts MATCH ?)');
        vars.add(Variable<String>(match));
      }
    }

    final whereSql = where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}';
    // 参数顺序必须与 SQL 中占位符出现的顺序一致：my_last_page 在 WHERE 之前。
    final sql = 'SELECT v.*, ('
        'SELECT rp.last_page FROM attachments a '
        'JOIN reading_progress rp ON rp.attachment_id = a.id '
        'WHERE a.item_id = v.id AND a.deleted_at IS NULL AND rp.user_id = ? '
        'ORDER BY rp.updated_at DESC LIMIT 1'
        ') AS my_last_page '
        'FROM v_item_summary v $whereSql '
        'ORDER BY ${_orderBy(q.sort)}';
    return customSelect(sql,
            variables: [Variable<int>(userId), ...vars],
            readsFrom: _summaryReads)
        .watch()
        .map((rows) => rows.map((r) => ItemSummary.fromRow(r.data)).toList());
  }

  String _orderBy(ItemSort sort) => switch (sort) {
        ItemSort.addedDesc => 'v.added_at DESC',
        ItemSort.addedAsc => 'v.added_at ASC',
        ItemSort.yearDesc => 'v.year IS NULL, v.year DESC, v.added_at DESC',
        ItemSort.titleAsc => 'v.title COLLATE NOCASE ASC',
      };

  Stream<List<ItemSummary>> watchTrash() {
    return customSelect(
      'SELECT i.id, i.title, i.reading_status, i.metadata_status, i.added_at, '
      'i.year, i.venue, i.doi, i.arxiv_id, 0 AS attachment_count, '
      '0 AS last_page, 0 AS total_pages, NULL AS authors_text, NULL AS tags_text '
      'FROM items i WHERE i.deleted_at IS NOT NULL ORDER BY i.deleted_at DESC',
      readsFrom: {items},
    ).watch().map((rows) => rows.map((r) => ItemSummary.fromRow(r.data)).toList());
  }

  Stream<List<ItemSummary>> watchRecentReading(
      {int limit = 20, int userId = kLocalUserId}) {
    return customSelect(
      'SELECT v.*, ('
      'SELECT rp.last_page FROM attachments a '
      'JOIN reading_progress rp ON rp.attachment_id = a.id '
      'WHERE a.item_id = v.id AND a.deleted_at IS NULL AND rp.user_id = ? '
      'ORDER BY rp.updated_at DESC LIMIT 1'
      ') AS my_last_page FROM v_item_summary v '
      'JOIN (SELECT a.item_id AS iid, MAX(rp.updated_at) AS ts '
      '      FROM attachments a JOIN reading_progress rp ON rp.attachment_id = a.id '
      '      WHERE a.deleted_at IS NULL AND rp.user_id = ? GROUP BY a.item_id) r '
      '  ON r.iid = v.id '
      'ORDER BY r.ts DESC LIMIT ?',
      variables: [
        Variable<int>(userId),
        Variable<int>(userId),
        Variable<int>(limit),
      ],
      readsFrom: _summaryReads,
    ).watch().map((rows) => rows.map((r) => ItemSummary.fromRow(r.data)).toList());
  }

  /// 集合树：一次取全部节点与直属条目数，内存中按 parent_id 建树。
  Stream<List<CollectionNode>> watchCollectionTree() {
    return customSelect(
      'SELECT c.id, c.name, c.name_norm, c.parent_id, c.created_at, '
      '(SELECT COUNT(*) FROM item_collections ic JOIN items i ON i.id = ic.item_id '
      ' WHERE ic.collection_id = c.id AND i.deleted_at IS NULL) AS item_count '
      'FROM collections c ORDER BY c.name_norm ASC',
      readsFrom: {collections, itemCollections, items},
    ).watch().map((rows) {
      final raw = <Collection>[];
      final counts = <int, int>{};
      for (final row in rows) {
        final c = Collection(
          id: row.data['id'] as int,
          name: row.data['name'] as String,
          nameNorm: row.data['name_norm'] as String,
          parentId: row.data['parent_id'] as int?,
          createdAt: DateTime.fromMillisecondsSinceEpoch(
              (row.data['created_at'] as num).toInt() * 1000),
        );
        raw.add(c);
        counts[c.id] = (row.data['item_count'] as num).toInt();
      }
      final ids = raw.map((c) => c.id).toSet();
      final byParent = <int, List<Collection>>{};
      final roots = <Collection>[];
      for (final c in raw) {
        final parentId = c.parentId;
        if (parentId == null || !ids.contains(parentId)) {
          // 父节点缺失的孤儿也提升为根，避免整枝在界面上消失
          roots.add(c);
        } else {
          byParent.putIfAbsent(parentId, () => []).add(c);
        }
      }

      CollectionNode build(Collection c) => CollectionNode(
            c,
            itemCount: counts[c.id] ?? 0,
            children: (byParent[c.id] ?? const <Collection>[])
                .map(build)
                .toList(growable: false),
          );

      return roots.map(build).toList(growable: false);
    });
  }

  Future<List<Collection>> allCollections() =>
      (select(collections)..orderBy([(t) => OrderingTerm.asc(t.nameNorm)])).get();

  /// 直接挂在该集合下的条目 id（不含子集合）；集合管理页用它做初始勾选。
  Future<Set<int>> itemIdsInCollection(int collectionId) async {
    final rows = await (select(itemCollections)
          ..where((t) => t.collectionId.equals(collectionId)))
        .get();
    return rows.map((r) => r.itemId).toSet();
  }

  /// 集合子树 ID（含自身），用于移动集合时的循环检测。
  Future<Set<int>> collectionSubtreeIds(int rootId) async {
    final rows = await customSelect(
      'WITH RECURSIVE sub(id) AS ('
      '  SELECT ? UNION ALL '
      '  SELECT c.id FROM collections c JOIN sub ON c.parent_id = sub.id) '
      'SELECT id FROM sub',
      variables: [Variable<int>(rootId)],
      readsFrom: {collections},
    ).get();
    return rows.map((r) => r.data['id'] as int).toSet();
  }

  Stream<List<TagWithCount>> watchTagsWithCount() {
    return customSelect(
      'SELECT t.id, t.name, '
      '(SELECT COUNT(*) FROM item_tags it JOIN items i ON i.id = it.item_id '
      ' WHERE it.tag_id = t.id AND i.deleted_at IS NULL) AS cnt '
      'FROM tags t ORDER BY cnt DESC, t.name_norm ASC',
      readsFrom: {tags, itemTags, items},
    ).watch().map((rows) => rows
        .map((r) => TagWithCount(
              id: r.data['id'] as int,
              name: r.data['name'] as String,
              count: (r.data['cnt'] as num).toInt(),
            ))
        .toList());
  }

  Stream<List<AuthorWithCount>> watchAuthorsWithCount() {
    return customSelect(
      'SELECT a.id, a.name, '
      '(SELECT COUNT(*) FROM item_authors ia JOIN items i ON i.id = ia.item_id '
      ' WHERE ia.author_id = a.id AND i.deleted_at IS NULL) AS cnt '
      'FROM authors a ORDER BY cnt DESC, a.name_norm ASC',
      readsFrom: {authors, itemAuthors, items},
    ).watch().map((rows) => rows
        .map((r) => AuthorWithCount(
              id: r.data['id'] as int,
              name: r.data['name'] as String,
              count: (r.data['cnt'] as num).toInt(),
            ))
        .toList());
  }

  /// 标签自动补全：前缀匹配 + 使用频次排序。
  Future<List<Tag>> suggestTags(String prefix, {int limit = 10}) {
    final q = normalizeText(prefix);
    if (q.isEmpty) return Future.value(const []);

    return (select(tags)
          ..where((t) => t.nameNorm.like('$q%'))
          ..limit(limit))
        .get();
  }

  /// 附件总占用（字节）
  Stream<int> watchStorageBytes() {
    return customSelect(
      'SELECT COALESCE(SUM(byte_size), 0) AS total FROM attachments '
      'WHERE deleted_at IS NULL',
      readsFrom: {attachments},
    ).watchSingle().map((r) => (r.data['total'] as num).toInt());
  }

  /// 孤儿 PDF 数（有文件但未挂到条目）
  Stream<int> watchOrphanAttachmentCount() {
    return customSelect(
      'SELECT COUNT(*) AS cnt FROM attachments '
      'WHERE item_id IS NULL AND deleted_at IS NULL',
      readsFrom: {attachments},
    ).watchSingle().map((r) => (r.data['cnt'] as num).toInt());
  }

  Future<ItemDetail?> loadItemDetail(int id, {int userId = kLocalUserId}) async {
    final item = await (select(items)..where((t) => t.id.equals(id))).getSingleOrNull();
    if (item == null) return null;

    final authorRows = await (select(itemAuthors)
          ..where((t) => t.itemId.equals(id))
          ..orderBy([(t) => OrderingTerm.asc(t.position)]))
        .join([innerJoin(authors, authors.id.equalsExp(itemAuthors.authorId))])
        .get()
        .then((rows) => rows.map((r) => r.readTable(authors)).toList());

    final tagRows = await (select(itemTags)..where((t) => t.itemId.equals(id)))
        .join([innerJoin(tags, tags.id.equalsExp(itemTags.tagId))])
        .get()
        .then((rows) => rows.map((r) => r.readTable(tags)).toList());

    final collectionRows = await (select(itemCollections)
          ..where((t) => t.itemId.equals(id)))
        .join([
      innerJoin(collections, collections.id.equalsExp(itemCollections.collectionId))
    ]).get().then((rows) => rows.map((r) => r.readTable(collections)).toList());

    final attachmentRows = await (select(attachments)
          ..where((t) => t.itemId.equals(id) & t.deletedAt.isNull())
          ..orderBy([(t) => OrderingTerm.asc(t.importedAt)]))
        .get();

    final noteRows = await (select(notes)
          ..where((t) => t.itemId.equals(id) & t.userId.equals(userId))
          ..orderBy([(t) => OrderingTerm.desc(t.updatedAt)]))
        .get();

    final attachmentIds = attachmentRows.map((a) => a.id).toList();
    final progressRows = attachmentIds.isEmpty
        ? const <ReadingProgressRecord>[]
        : await (select(readingProgress)
              ..where((t) =>
                  t.attachmentId.isIn(attachmentIds) & t.userId.equals(userId)))
            .get();
    final progress = {
      for (final p in progressRows) p.attachmentId: p.lastPage,
    };

    return ItemDetail(
      item: item,
      authors: authorRows,
      tags: tagRows,
      collections: collectionRows,
      attachments: attachmentRows,
      notes: noteRows,
      progress: progress,
    );
  }

  Future<int> countAll() async {
    final row = await customSelect(
      'SELECT COUNT(*) AS c FROM items WHERE deleted_at IS NULL',
      readsFrom: {items},
    ).getSingle();
    return (row.data['c'] as num).toInt();
  }
}

/// 标注查询层。
///
/// 可见性规则：本人标注 + 本人所在小组的标注。单机阶段只有前者。
extension AnnotationQueries on AppDatabase {
  Stream<List<AnnotationView>> watchAnnotations(int attachmentId,
      {int userId = kLocalUserId}) {
    return customSelect(
      'SELECT v.*, a.rects_json AS rects_json FROM v_annotation_thread v '
      'JOIN annotations a ON a.id = v.id '
      'WHERE v.attachment_id = ? '
      '  AND (v.user_id = ? OR (v.group_id IS NOT NULL AND EXISTS ('
      '        SELECT 1 FROM group_members gm '
      '        WHERE gm.group_id = v.group_id AND gm.user_id = ? '
      '          AND gm.revoked_at IS NULL))) '
      'ORDER BY v.page, v.created_at',
      variables: [
        Variable<int>(attachmentId),
        Variable<int>(userId),
        Variable<int>(userId),
      ],
      readsFrom: {annotations, annotationComments, groupMembers, users},
    ).watch().map((rows) =>
        rows.map((r) => AnnotationView.fromRow(r.data)).toList());
  }

  Future<List<AnnotationCommentView>> loadAnnotationComments(
      int annotationId) async {
    final rows = await customSelect(
      'SELECT c.*, u.display_name AS author_name FROM annotation_comments c '
      'JOIN users u ON u.id = c.user_id '
      'WHERE c.annotation_id = ? AND c.deleted_at IS NULL '
      'ORDER BY c.created_at',
      variables: [Variable<int>(annotationId)],
      readsFrom: {annotationComments, users},
    ).get();
    return rows.map((r) => AnnotationCommentView.fromRow(r.data)).toList();
  }

  /// 当前用户对某附件最近一次浏览到的页码。
  Future<int?> lastReadPage(int attachmentId,
      {int userId = kLocalUserId}) async {
    final row = await (select(readingProgress)
          ..where((t) =>
              t.attachmentId.equals(attachmentId) & t.userId.equals(userId))
          ..limit(1))
        .getSingleOrNull();
    return row?.lastPage;
  }

  /// 某附件下仍有效的标注数量（删除附件前提示用户用）。
  Future<int> countAnnotationsForAttachment(int attachmentId) async {
    final row = await customSelect(
      'SELECT COUNT(*) AS c FROM annotations '
      'WHERE attachment_id = ? AND deleted_at IS NULL',
      variables: [Variable<int>(attachmentId)],
      readsFrom: {annotations},
    ).getSingle();
    return (row.data['c'] as num).toInt();
  }

  /// 某条目下"我最近读过的附件"。列表续读要按这个附件打开，
  /// 否则条目挂了正文 + 补充材料两份 PDF 时永远打开第一份。
  Future<int?> lastReadAttachmentId(int itemId,
      {int userId = kLocalUserId}) async {
    final row = await customSelect(
      'SELECT a.id AS id FROM attachments a '
      'JOIN reading_progress rp ON rp.attachment_id = a.id '
      'WHERE a.item_id = ? AND a.deleted_at IS NULL AND rp.user_id = ? '
      'ORDER BY rp.updated_at DESC LIMIT 1',
      variables: [Variable<int>(itemId), Variable<int>(userId)],
      readsFrom: {attachments, readingProgress},
    ).getSingleOrNull();
    return row?.data['id'] as int?;
  }
}

class TagWithCount {
  const TagWithCount({required this.id, required this.name, required this.count});
  final int id;
  final String name;
  final int count;
}

/// 阅读器专用查询：阅读姿态与页书签。
extension ReaderQueries on AppDatabase {
  /// 读取某附件上"我"的阅读进度（含上次的姿态）。
  Future<ReadingProgressRecord?> loadReadingProgress(int attachmentId,
      {int userId = kLocalUserId}) {
    return (select(readingProgress)
          ..where((t) =>
              t.attachmentId.equals(attachmentId) & t.userId.equals(userId)))
        .getSingleOrNull();
  }

  /// 某附件上"我"的书签页，按页码升序。
  Future<List<int>> bookmarkPages(int attachmentId,
      {int userId = kLocalUserId}) async {
    final rows = await (select(bookmarks)
          ..where((t) =>
              t.attachmentId.equals(attachmentId) & t.userId.equals(userId))
          ..orderBy([(t) => OrderingTerm.asc(t.page)]))
        .get();
    return rows.map((r) => r.page).toList(growable: false);
  }

  /// 该页是否已加书签。
  Future<bool> isPageBookmarked(int attachmentId, int page,
      {int userId = kLocalUserId}) async {
    final row = await (select(bookmarks)
          ..where((t) =>
              t.attachmentId.equals(attachmentId) &
              t.userId.equals(userId) &
              t.page.equals(page))
          ..limit(1))
        .getSingleOrNull();
    return row != null;
  }
}

class AuthorWithCount {
  const AuthorWithCount({required this.id, required this.name, required this.count});
  final int id;
  final String name;
  final int count;
}
