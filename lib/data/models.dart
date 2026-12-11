import 'dart:convert';

import 'database.dart';

/// 列表行：来自 `v_item_summary` 视图，聚合了作者、标签、附件数与阅读进度。
class ItemSummary {
  const ItemSummary({
    required this.id,
    required this.title,
    required this.readingStatus,
    required this.metadataStatus,
    required this.addedAt,
    this.year,
    this.venue,
    this.doi,
    this.arxivId,
    this.attachmentCount = 0,
    this.lastPage = 0,
    this.totalPages = 0,
    this.authorsText,
    this.tagsText,
  });

  final int id;
  final String title;
  final String readingStatus;
  final String metadataStatus;
  final DateTime addedAt;
  final int? year;
  final String? venue;
  final String? doi;
  final String? arxivId;
  final int attachmentCount;
  final int lastPage;
  final int totalPages;
  final String? authorsText;
  final String? tagsText;

  bool get hasPdf => attachmentCount > 0;

  double get progress {
    if (totalPages <= 0) return 0;
    return (lastPage / totalPages).clamp(0.0, 1.0);
  }

  factory ItemSummary.fromRow(Map<String, dynamic> row) {
    // my_last_page 只在"个人书架"查询里出现；小组横条用的是视图的跨用户 MAX。
    final lastPage = row['my_last_page'] ?? row['last_page'];
    return ItemSummary(
      id: row['id'] as int,
      title: row['title'] as String,
      readingStatus: row['reading_status'] as String,
      metadataStatus: row['metadata_status'] as String,
      addedAt: DateTime.fromMillisecondsSinceEpoch(
          ((row['added_at'] as num).toInt()) * 1000),
      year: row['year'] as int?,
      venue: row['venue'] as String?,
      doi: row['doi'] as String?,
      arxivId: row['arxiv_id'] as String?,
      attachmentCount: (row['attachment_count'] as num?)?.toInt() ?? 0,
      lastPage: (lastPage as num?)?.toInt() ?? 0,
      totalPages: (row['total_pages'] as num?)?.toInt() ?? 0,
      authorsText: row['authors_text'] as String?,
      tagsText: row['tags_text'] as String?,
    );
  }
}

enum ItemSort { addedDesc, addedAsc, yearDesc, titleAsc }

/// 组合筛选条件。所有条件之间是 AND 关系。
class ItemQuery {
  const ItemQuery({
    this.search = '',
    this.readingStatus,
    this.metadataStatus,
    this.yearFrom,
    this.yearTo,
    this.collectionId,
    this.tagId,
    this.authorId,
    this.sort = ItemSort.addedDesc,
  });

  final String search;
  final String? readingStatus;
  final String? metadataStatus;
  final int? yearFrom;
  final int? yearTo;

  /// 集合筛选包含子集合（递归 CTE）。
  final int? collectionId;
  final int? tagId;
  final int? authorId;
  final ItemSort sort;

  bool get hasFilters =>
      search.isNotEmpty ||
      readingStatus != null ||
      metadataStatus != null ||
      yearFrom != null ||
      yearTo != null ||
      collectionId != null ||
      tagId != null ||
      authorId != null;

  ItemQuery copyWith({
    String? search,
    String? readingStatus,
    bool clearReadingStatus = false,
    String? metadataStatus,
    bool clearMetadataStatus = false,
    int? yearFrom,
    int? yearTo,
    int? collectionId,
    bool clearCollection = false,
    int? tagId,
    bool clearTag = false,
    int? authorId,
    bool clearAuthor = false,
    ItemSort? sort,
  }) {
    return ItemQuery(
      search: search ?? this.search,
      readingStatus:
          clearReadingStatus ? null : (readingStatus ?? this.readingStatus),
      metadataStatus:
          clearMetadataStatus ? null : (metadataStatus ?? this.metadataStatus),
      yearFrom: yearFrom ?? this.yearFrom,
      yearTo: yearTo ?? this.yearTo,
      collectionId: clearCollection ? null : (collectionId ?? this.collectionId),
      tagId: clearTag ? null : (tagId ?? this.tagId),
      authorId: clearAuthor ? null : (authorId ?? this.authorId),
      sort: sort ?? this.sort,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ItemQuery &&
      other.search == search &&
      other.readingStatus == readingStatus &&
      other.metadataStatus == metadataStatus &&
      other.yearFrom == yearFrom &&
      other.yearTo == yearTo &&
      other.collectionId == collectionId &&
      other.tagId == tagId &&
      other.authorId == authorId &&
      other.sort == sort;

  @override
  int get hashCode => Object.hash(search, readingStatus, metadataStatus, yearFrom,
      yearTo, collectionId, tagId, authorId, sort);
}

/// 条目详情：主表行 + 各关联集合。关联表已按展示顺序排好。
class ItemDetail {
  const ItemDetail({
    required this.item,
    required this.authors,
    required this.tags,
    required this.collections,
    required this.attachments,
    required this.notes,
    required this.progress,
  });

  final Item item;
  final List<Author> authors;
  final List<Tag> tags;
  final List<Collection> collections;
  final List<Attachment> attachments;
  final List<Note> notes;

  /// attachmentId → 最后阅读页码
  final Map<int, int> progress;

  String get authorsLine => authors.map((a) => a.name).join(', ');
}

/// 集合树节点（邻接表在内存中展开，深度受 CHECK + 循环检测保护）。
class CollectionNode {
  CollectionNode(this.collection, {this.children = const [], this.itemCount = 0});

  final Collection collection;
  final List<CollectionNode> children;
  final int itemCount;

  int get id => collection.id;
  String get name => collection.name;
}

/// 一条标注的读模型：数据库行 + 作者名 + 回复数。
class AnnotationView {
  const AnnotationView({
    required this.id,
    required this.attachmentId,
    required this.userId,
    required this.page,
    required this.color,
    required this.quote,
    required this.version,
    required this.createdAt,
    required this.updatedAt,
    required this.authorName,
    required this.rects,
    this.groupId,
    this.comment,
    this.replyCount = 0,
  });

  final int id;
  final int attachmentId;
  final int userId;
  final int? groupId;
  final int page;
  final String color;
  final String quote;
  final String? comment;
  final int version;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String authorName;

  /// JSON 里的 [left, top, right, bottom]，PDF 坐标（points）。
  final List<List<double>> rects;
  final int replyCount;

  bool get hasComment => (comment?.trim().isNotEmpty ?? false);

  factory AnnotationView.fromRow(Map<String, dynamic> row) {
    return AnnotationView(
      id: row['id'] as int,
      attachmentId: row['attachment_id'] as int,
      userId: row['user_id'] as int,
      groupId: row['group_id'] as int?,
      page: row['page'] as int,
      color: row['color'] as String,
      quote: row['quote'] as String,
      comment: row['comment'] as String?,
      version: row['version'] as int,
      createdAt: _parseDate(row['created_at']),
      updatedAt: _parseDate(row['updated_at']),
      authorName: (row['author_name'] as String?) ?? '未知用户',
      replyCount: (row['reply_count'] as num?)?.toInt() ?? 0,
      rects: _parseRects(row['rects_json'] as String?),
    );
  }
}

/// 批注回复的读模型。
class AnnotationCommentView {
  const AnnotationCommentView({
    required this.id,
    required this.annotationId,
    required this.userId,
    required this.body,
    required this.createdAt,
    required this.authorName,
  });

  final int id;
  final int annotationId;
  final int userId;
  final String body;
  final DateTime createdAt;
  final String authorName;

  factory AnnotationCommentView.fromRow(Map<String, dynamic> row) {
    return AnnotationCommentView(
      id: row['id'] as int,
      annotationId: row['annotation_id'] as int,
      userId: row['user_id'] as int,
      body: row['body'] as String,
      createdAt: _parseDate(row['created_at']),
      authorName: (row['author_name'] as String?) ?? '未知用户',
    );
  }
}

DateTime _parseDate(Object? value) {
  if (value is DateTime) return value;
  return DateTime.fromMillisecondsSinceEpoch((value as num).toInt() * 1000);
}

/// 小组卡片：我的角色 + 规模。
class GroupSummary {
  const GroupSummary({
    required this.id,
    required this.name,
    required this.inviteCode,
    required this.ownerId,
    required this.myRole,
    required this.memberCount,
    required this.itemCount,
    required this.createdAt,
  });

  final int id;
  final String name;
  final String inviteCode;
  final int ownerId;
  final String myRole;
  final int memberCount;
  final int itemCount;
  final DateTime createdAt;

  bool get iAmOwner => myRole == 'owner';

  factory GroupSummary.fromRow(Map<String, dynamic> row) => GroupSummary(
        id: row['id'] as int,
        name: row['name'] as String,
        inviteCode: row['invite_code'] as String,
        ownerId: row['owner_id'] as int,
        myRole: (row['my_role'] as String?) ?? 'none',
        memberCount: (row['member_count'] as num).toInt(),
        itemCount: (row['item_count'] as num).toInt(),
        createdAt: _parseDate(row['created_at']),
      );
}

/// 成员行。
class GroupMemberView {
  const GroupMemberView({
    required this.userId,
    required this.displayName,
    required this.avatarColor,
    required this.role,
    required this.joinedAt,
  });

  final int userId;
  final String displayName;
  final String avatarColor;
  final String role;
  final DateTime joinedAt;

  factory GroupMemberView.fromRow(Map<String, dynamic> row) => GroupMemberView(
        userId: row['user_id'] as int,
        displayName: row['display_name'] as String,
        avatarColor: (row['avatar_color'] as String?) ?? '#1E4FA8',
        role: row['role'] as String,
        joinedAt: _parseDate(row['joined_at']),
      );
}

/// 活动流一行。
class ActivityView {
  const ActivityView({
    required this.id,
    required this.kind,
    required this.summary,
    required this.actorName,
    required this.createdAt,
    this.groupId,
    this.itemId,
    this.attachmentId,
  });

  final int id;
  final String kind;
  final String summary;
  final String actorName;
  final int? groupId;
  final int? itemId;
  final int? attachmentId;
  final DateTime createdAt;

  factory ActivityView.fromRow(Map<String, dynamic> row) => ActivityView(
        id: row['id'] as int,
        kind: row['kind'] as String,
        summary: row['summary'] as String,
        actorName: (row['actor_name'] as String?) ?? '未知用户',
        groupId: row['group_id'] as int?,
        itemId: row['item_id'] as int?,
        attachmentId: row['attachment_id'] as int?,
        createdAt: _parseDate(row['created_at']),
      );
}

/// 组内讨论的一条发言（已联出作者名与头像色）。
///
/// 与论文无关：组里没有任何条目时，讨论区照样可用。
class GroupPostView {
  const GroupPostView({
    required this.id,
    required this.groupId,
    required this.userId,
    required this.authorName,
    required this.avatarColor,
    required this.body,
    required this.createdAt,
  });

  final int id;
  final int groupId;
  final int userId;
  final String authorName;
  final String avatarColor;
  final String body;
  final DateTime createdAt;

  factory GroupPostView.fromRow(Map<String, dynamic> row) => GroupPostView(
        id: row['id'] as int,
        groupId: row['group_id'] as int,
        userId: row['user_id'] as int,
        authorName: row['display_name'] as String,
        avatarColor: (row['avatar_color'] as String?) ?? '#1E4FA8',
        body: row['body'] as String,
        createdAt: _parseDate(row['created_at']),
      );
}

/// 协作者阅读进度（条目详情页"谁在读"）。
class ReaderProgressView {
  const ReaderProgressView({
    required this.userId,
    required this.displayName,
    required this.avatarColor,
    required this.lastPage,
    required this.totalPages,
    required this.updatedAt,
  });

  final int userId;
  final String displayName;
  final String avatarColor;
  final int lastPage;
  final int totalPages;
  final DateTime updatedAt;

  double get fraction =>
      totalPages > 0 ? (lastPage / totalPages).clamp(0.0, 1.0) : 0.0;

  factory ReaderProgressView.fromRow(Map<String, dynamic> row) =>
      ReaderProgressView(
        userId: row['user_id'] as int,
        displayName: row['display_name'] as String,
        avatarColor: (row['avatar_color'] as String?) ?? '#1E4FA8',
        lastPage: (row['last_page'] as num).toInt(),
        totalPages: (row['total_pages'] as num).toInt(),
        updatedAt: _parseDate(row['updated_at']),
      );
}

List<List<double>> _parseRects(String? raw) {
  if (raw == null || raw.isEmpty) return const [];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    return decoded
        .whereType<List<dynamic>>()
        .map((r) => r
            .whereType<num>()
            .map((v) => v.toDouble())
            .toList(growable: false))
        .where((r) => r.length >= 4)
        .toList(growable: false);
  } catch (_) {
    // 单条坏数据不应让整页标注消失。
    return const [];
  }
}
