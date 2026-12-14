import 'package:drift/drift.dart';

/// 文献条目。`search_text` 是供 FTS5 使用的 bigram 索引列，属有意冗余。
class Items extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get title => text()();
  TextColumn get abstractText => text().nullable()();

  /// 规范化后的 DOI（小写、无前缀）。SQLite 中多个 NULL 不参与唯一冲突，
  /// 恰好匹配"可空但唯一"的语义。
  TextColumn get doi => text().nullable().unique()();
  TextColumn get arxivId => text().nullable().unique()();

  IntColumn get year => integer()
      .nullable()
      .customConstraint('NULL CHECK (year IS NULL OR (year BETWEEN 1800 AND 2100))')();

  TextColumn get venue => text().nullable()();
  TextColumn get itemType => text().customConstraint("NOT NULL DEFAULT 'article'")();

  TextColumn get readingStatus => text().customConstraint(
      "NOT NULL DEFAULT 'unread' CHECK (reading_status IN ('unread','reading','read'))")();

  TextColumn get metadataStatus => text().customConstraint(
      "NOT NULL DEFAULT 'partial' CHECK (metadata_status IN ('complete','partial','none'))")();

  TextColumn get searchText => text().customConstraint("NOT NULL DEFAULT ''")();

  DateTimeColumn get addedAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get modifiedAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get deletedAt => dateTime().nullable()();

  @override
  List<String> get customConstraints => const [
        'CHECK (deleted_at IS NULL OR deleted_at > 0)',
      ];
}

class Authors extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  TextColumn get nameNorm => text().unique()();
}

class ItemAuthors extends Table {
  IntColumn get itemId =>
      integer().references(Items, #id, onDelete: KeyAction.cascade)();
  IntColumn get authorId =>
      integer().references(Authors, #id, onDelete: KeyAction.cascade)();
  IntColumn get position => integer()();

  @override
  Set<Column> get primaryKey => {itemId, authorId};

  @override
  List<Set<Column>> get uniqueKeys => [
        {itemId, position},
      ];
}

class Tags extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  TextColumn get nameNorm => text().unique()();
}

class ItemTags extends Table {
  IntColumn get itemId =>
      integer().references(Items, #id, onDelete: KeyAction.cascade)();
  IntColumn get tagId => integer().references(Tags, #id, onDelete: KeyAction.cascade)();

  @override
  Set<Column> get primaryKey => {itemId, tagId};
}

/// 自引用层级。同层重名用表达式唯一索引约束（见 database.dart），
/// 因为 UNIQUE(parent_id, name_norm) 在 parent_id 为 NULL 时无效。
class Collections extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  TextColumn get nameNorm => text()();
  IntColumn get parentId =>
      integer().nullable().references(Collections, #id, onDelete: KeyAction.cascade)();
  DateTimeColumn get createdAt => dateTime().clientDefault(DateTime.now)();
}

class ItemCollections extends Table {
  IntColumn get itemId =>
      integer().references(Items, #id, onDelete: KeyAction.cascade)();
  IntColumn get collectionId =>
      integer().references(Collections, #id, onDelete: KeyAction.cascade)();

  @override
  Set<Column> get primaryKey => {itemId, collectionId};
}

class Notes extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get itemId => integer().references(Items, #id, onDelete: KeyAction.cascade)();

  /// 笔记作者。单机阶段恒为本机用户，协作后区分记录人。
  IntColumn get userId =>
      integer().references(Users, #id, onDelete: KeyAction.restrict).withDefault(const Constant(1))();
  TextColumn get content => text()();
  DateTimeColumn get createdAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get updatedAt => dateTime().clientDefault(DateTime.now)();
}

/// 来源凭据：一条文献可来自多个来源，去重与幂等的落点。
class ItemSources extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get itemId => integer().references(Items, #id, onDelete: KeyAction.cascade)();
  TextColumn get sourceType => text()();
  TextColumn get sourceKey => text()();
  IntColumn get sourceVersion => integer().nullable()();
  DateTimeColumn get lastSyncedAt => dateTime().clientDefault(DateTime.now)();

  @override
  List<Set<Column>> get uniqueKeys => [
        {sourceType, sourceKey},
      ];
}

/// PDF 文件实体。`item_id` 可空：孤儿 PDF 是合法状态。
class Attachments extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get itemId =>
      integer().nullable().references(Items, #id, onDelete: KeyAction.cascade)();
  TextColumn get relPath => text().unique()();
  TextColumn get sha256 => text().unique()();
  TextColumn get originalName => text()();
  IntColumn get byteSize => integer()();
  IntColumn get pageCount => integer().nullable()();
  DateTimeColumn get importedAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get deletedAt => dateTime().nullable()();
}

/// 与 attachments 1:1 但不合并：进度行是高频写的热数据。
/// 多人共读后主键为 (attachment_id, user_id)——每人记各自的页码。
@DataClassName('ReadingProgressRecord')
class ReadingProgress extends Table {
  IntColumn get attachmentId =>
      integer().references(Attachments, #id, onDelete: KeyAction.cascade)();
  IntColumn get userId =>
      integer().references(Users, #id, onDelete: KeyAction.cascade)();
  IntColumn get lastPage => integer().withDefault(const Constant(1))();

  /// 上次的阅读姿态：`page`（页宽 100%）、`column`（铺满正文列）、
  /// `manual`（用户手选倍率）。下次打开同一附件时恢复，省得每篇都重新调。
  TextColumn get zoomMode =>
      text().withDefault(const Constant('page')).customConstraint(
          "NOT NULL DEFAULT 'page' CHECK (zoom_mode IN ('page','column','manual'))")();

  /// `manual` 模式下的倍率（以页宽为 100%，100–400）。其它模式为 NULL。
  RealColumn get zoomPercent => real().nullable()();

  DateTimeColumn get updatedAt => dateTime().clientDefault(DateTime.now)();

  @override
  Set<Column> get primaryKey => {attachmentId, userId};
}

/// 页书签：只与"附件 + 页"有关，不依赖文本层（扫描件也能用）。
///
/// 私人数据、不参与局域网同步：同一篇论文组内共享时，每个人有自己的书签。
class Bookmarks extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get attachmentId =>
      integer().references(Attachments, #id, onDelete: KeyAction.cascade)();
  IntColumn get userId =>
      integer().references(Users, #id, onDelete: KeyAction.cascade)();
  IntColumn get page => integer().customConstraint('NOT NULL CHECK (page >= 1)')();
  DateTimeColumn get createdAt => dateTime().clientDefault(DateTime.now)();
}

/// 用户。单机阶段只有一行（id = 1），为局域网协作预留身份与归属。
class Users extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get displayName => text()();

  /// 规范化显示名，用于重名检查与未来的成员检索。
  TextColumn get nameNorm => text().unique()();

  /// 成员头像底色（成员列表、共读者进度）。标注本身的高亮色由
  /// `annotations.color` 决定，不按用户派生。
  TextColumn get avatarColor => text().withDefault(const Constant('#1E4FA8'))();

  /// 设备级身份标识：跨设备同步时判断"这一行是不是我自己"。
  ///
  /// 两端默认用户都是 id = 1，仅凭主键无法区分"我"和"对方"，
  /// 合并时会把两个人压成一行。uuid 在设备首次启动时生成，
  /// 唯一性由部分唯一索引保证（见 `kPostCreateStatements`）。
  TextColumn get clientUuid => text().nullable()();

  DateTimeColumn get createdAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get deletedAt => dateTime().nullable()();
}

/// 协作小组。局域网协作的最小共享单位。
class ReadingGroups extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  TextColumn get inviteCode => text().unique()();
  IntColumn get ownerId =>
      integer().references(Users, #id, onDelete: KeyAction.restrict)();
  DateTimeColumn get createdAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get archivedAt => dateTime().nullable()();
}

/// 用户—小组 M:N，关联表带角色属性，不是纯连接表。
///
/// 只有 owner / editor 两种角色：协作能力（共享论文、写组内标注、讨论、
/// 进度）两者完全相同；差别只在小组管理（改角色、移出成员、解散小组）。
class GroupMembers extends Table {
  IntColumn get groupId =>
      integer().references(ReadingGroups, #id, onDelete: KeyAction.cascade)();
  IntColumn get userId =>
      integer().references(Users, #id, onDelete: KeyAction.cascade)();
  TextColumn get role =>
      text().customConstraint("NOT NULL CHECK (role IN ('owner','editor'))")();
  DateTimeColumn get joinedAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get revokedAt => dateTime().nullable()();

  @override
  Set<Column> get primaryKey => {groupId, userId};
}

/// 论文—小组 M:N。标注的可见性由这张表决定。
class GroupItems extends Table {
  IntColumn get groupId =>
      integer().references(ReadingGroups, #id, onDelete: KeyAction.cascade)();
  IntColumn get itemId =>
      integer().references(Items, #id, onDelete: KeyAction.cascade)();
  IntColumn get sharedBy =>
      integer().references(Users, #id, onDelete: KeyAction.restrict)();
  DateTimeColumn get sharedAt => dateTime().clientDefault(DateTime.now)();

  @override
  Set<Column> get primaryKey => {groupId, itemId};
}

/// 标注：PDF 页 + 一组 PDF 坐标矩形 + 引文 + 评论。
///
/// `group_id` 为空表示私人标注；`anchor_hash` 与唯一索引一起做同句去重。
@DataClassName('AnnotationRecord')
class Annotations extends Table {
  IntColumn get id => integer().autoIncrement()();

  /// 客户端生成，协作重试时的幂等键。
  TextColumn get clientUuid => text().unique()();

  IntColumn get attachmentId =>
      integer().references(Attachments, #id, onDelete: KeyAction.cascade)();
  IntColumn get userId =>
      integer().references(Users, #id, onDelete: KeyAction.restrict)();
  IntColumn get groupId => integer()
      .nullable()
      .references(ReadingGroups, #id, onDelete: KeyAction.cascade)();

  IntColumn get page => integer().customConstraint('NOT NULL CHECK (page >= 1)')();
  TextColumn get color => text().customConstraint(
      "NOT NULL DEFAULT 'yellow' CHECK (color IN ('yellow','green','blue','pink'))")();
  TextColumn get quote =>
      text().customConstraint('NOT NULL CHECK (length(quote) BETWEEN 1 AND 2000)')();
  TextColumn get comment => text().nullable()();

  /// `page + 规范化引文 + 四舍五入后的矩形` 的 SHA-256。
  TextColumn get anchorHash => text()();

  /// JSON 数组，每项为 [left, top, right, bottom]，PDF 坐标（points）。
  TextColumn get rectsJson =>
      text().customConstraint('NOT NULL CHECK (json_valid(rects_json))')();

  IntColumn get version => integer().withDefault(const Constant(1))();
  DateTimeColumn get createdAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get updatedAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get deletedAt => dateTime().nullable()();
}

/// 批注回复。与标注一样带 client_uuid，便于同步幂等。
class AnnotationComments extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get clientUuid => text().unique()();
  IntColumn get annotationId =>
      integer().references(Annotations, #id, onDelete: KeyAction.cascade)();
  IntColumn get userId =>
      integer().references(Users, #id, onDelete: KeyAction.restrict)();
  TextColumn get body =>
      text().customConstraint('NOT NULL CHECK (length(body) BETWEEN 1 AND 4000)')();
  DateTimeColumn get createdAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get updatedAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get deletedAt => dateTime().nullable()();
}

/// 组内讨论：与论文无关的自由发言。
///
/// 独立于 `items`，组里一篇论文都没有也能用；按 `group_id` 归属，
/// 随小组协作同步。只做单层消息流（发言按时间排列），不做话题/楼层——
/// 课程小组的讨论量不需要一套嵌套结构，而嵌套会让同步的冲突面变复杂。
class GroupPosts extends Table {
  IntColumn get id => integer().autoIncrement()();

  /// 幂等键：同步重试不会造出重复发言。
  TextColumn get clientUuid => text().unique()();

  IntColumn get groupId =>
      integer().references(ReadingGroups, #id, onDelete: KeyAction.cascade)();
  IntColumn get userId =>
      integer().references(Users, #id, onDelete: KeyAction.restrict)();

  TextColumn get body => text().customConstraint(
      'NOT NULL CHECK (length(body) BETWEEN 1 AND 4000)')();

  DateTimeColumn get createdAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get updatedAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get deletedAt => dateTime().nullable()();
}

/// 活动流：谁在什么时候做了什么。追加写、不更新不删除，
/// 是协作面板与局域网演示的主要物证来源。
class Activities extends Table {
  IntColumn get id => integer().autoIncrement()();

  /// 与标注共用幂等键，同步重试不产生重复活动。
  TextColumn get clientUuid => text().unique()();

  IntColumn get actorId =>
      integer().references(Users, #id, onDelete: KeyAction.cascade)();

  /// 三者按 kind 取其一非空：组事件、库事件、阅读事件。
  IntColumn get groupId => integer()
      .nullable()
      .references(ReadingGroups, #id, onDelete: KeyAction.cascade)();
  IntColumn get itemId =>
      integer().nullable().references(Items, #id, onDelete: KeyAction.cascade)();
  IntColumn get attachmentId => integer()
      .nullable()
      .references(Attachments, #id, onDelete: KeyAction.cascade)();

  TextColumn get kind => text().customConstraint(
      "NOT NULL CHECK (kind IN ('annotation','comment','reply','share','join','role','user','group'))")();

  /// 事件摘要（引文片段、新角色等），渲染时直接读取，避免回查业务表。
  TextColumn get summary => text()();
  TextColumn get payloadJson =>
      text().withDefault(const Constant('{}')).customConstraint('NOT NULL CHECK (json_valid(payload_json))')();
  DateTimeColumn get createdAt => dateTime().clientDefault(DateTime.now)();
}

class ImportRuns extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get sourceType => text()();
  DateTimeColumn get startedAt => dateTime().clientDefault(DateTime.now)();
  DateTimeColumn get finishedAt => dateTime().nullable()();
  TextColumn get status => text().customConstraint(
      "NOT NULL DEFAULT 'running' CHECK (status IN ('running','completed','failed','cancelled'))")();
  IntColumn get createdCount => integer().withDefault(const Constant(0))();
  IntColumn get mergedCount => integer().withDefault(const Constant(0))();
  IntColumn get skippedCount => integer().withDefault(const Constant(0))();
  IntColumn get failedCount => integer().withDefault(const Constant(0))();
  TextColumn get message => text().nullable()();
}
