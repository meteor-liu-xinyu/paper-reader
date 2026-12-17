import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/annotation_anchor.dart';
import '../core/text_util.dart';
import 'local_identity.dart';
import 'tables.dart';

part 'database.g.dart';

/// 列表页聚合视图：消除 N+1。
const String kItemSummaryView = 'CREATE VIEW IF NOT EXISTS v_item_summary AS '
    'SELECT i.id AS id, i.title AS title, i.year AS year, i.venue AS venue, '
    'i.reading_status AS reading_status, i.metadata_status AS metadata_status, '
    'i.doi AS doi, i.arxiv_id AS arxiv_id, i.added_at AS added_at, '
    '(SELECT COUNT(*) FROM attachments a '
    '  WHERE a.item_id = i.id AND a.deleted_at IS NULL) AS attachment_count, '
    '(SELECT COALESCE(MAX(rp.last_page), 0) FROM attachments a '
    '  JOIN reading_progress rp ON rp.attachment_id = a.id '
    '  WHERE a.item_id = i.id AND a.deleted_at IS NULL) AS last_page, '
    '(SELECT COALESCE(MAX(a.page_count), 0) FROM attachments a '
    '  WHERE a.item_id = i.id AND a.deleted_at IS NULL) AS total_pages, '
    '(SELECT group_concat(name, \', \') FROM ('
    '  SELECT au.name AS name FROM item_authors ia '
    '  JOIN authors au ON au.id = ia.author_id '
    '  WHERE ia.item_id = i.id ORDER BY ia.position)) AS authors_text, '
    '(SELECT group_concat(name, \', \') FROM ('
    '  SELECT t.name AS name FROM item_tags it '
    '  JOIN tags t ON t.id = it.tag_id '
    '  WHERE it.item_id = i.id ORDER BY t.name)) AS tags_text '
    'FROM items i WHERE i.deleted_at IS NULL';

/// v2 新增的协作对象：索引、视图与权限触发器。
///
/// 与基础 DDL 分开登记，v1 → v2 迁移时只执行这一组。
const List<String> kCollabStatements = [
  // 同一用户、同一小组、同一页、同一锚点只允许一条有效标注。
  // group_id 可空，NULL 互不冲突，必须 COALESCE —— 与 collections 根级重名同一坑。
  'CREATE UNIQUE INDEX IF NOT EXISTS ux_annotation_anchor ON annotations '
      '(attachment_id, user_id, COALESCE(group_id, 0), page, anchor_hash) '
      'WHERE deleted_at IS NULL',
  'CREATE INDEX IF NOT EXISTS idx_annotations_attachment_page '
      'ON annotations (attachment_id, page) WHERE deleted_at IS NULL',
  'CREATE INDEX IF NOT EXISTS idx_annotations_group_created '
      'ON annotations (group_id, created_at DESC) WHERE deleted_at IS NULL',
  'CREATE INDEX IF NOT EXISTS idx_annotations_user_created '
      'ON annotations (user_id, created_at DESC) WHERE deleted_at IS NULL',
  'CREATE INDEX IF NOT EXISTS idx_annotation_comments_annotation '
      'ON annotation_comments (annotation_id, created_at)',
  'CREATE INDEX IF NOT EXISTS idx_group_members_user ON group_members (user_id)',
  'CREATE INDEX IF NOT EXISTS idx_group_items_item ON group_items (item_id)',

  // 标注线程：作者 + 回复数，阅读器侧栏一次查完。
  'CREATE VIEW IF NOT EXISTS v_annotation_thread AS '
      'SELECT a.id AS id, a.attachment_id AS attachment_id, '
      'a.user_id AS user_id, a.group_id AS group_id, a.page AS page, '
      'a.color AS color, a.quote AS quote, a.comment AS comment, '
      'a.version AS version, a.created_at AS created_at, '
      'a.updated_at AS updated_at, u.display_name AS author_name, '
      '(SELECT COUNT(*) FROM annotation_comments c '
      ' WHERE c.annotation_id = a.id AND c.deleted_at IS NULL) AS reply_count '
      'FROM annotations a JOIN users u ON u.id = a.user_id '
      'WHERE a.deleted_at IS NULL',

  ...kAnnotationTriggerStatements,
];

/// 标注权限触发器。抽成独立常量，因为 v4 迁移需要按名 drop 后重建。
///
/// UPDATE 侧的门槛不是"任何 UPDATE"，而是"锚点归属发生变化"——
/// 软删除（只写 deleted_at）、改批注、改颜色都不该重新验一遍成员资格，
/// 否则成员被移出 / 论文取消共享之后，作者连自己已有的标注都删不掉。
///
/// 比较必须用 `IS NOT` 而不是 `<>`：group_id 可空，`NULL <> 5` 求值为 NULL
/// （既非真也非假），WHEN 不成立 —— 那样"先建私人标注、再改 group_id 挂到组里"
/// 就绕过了权限校验。`IS NOT` 是 NULL 安全的，NULL → 某组 会正确触发。
const List<String> kAnnotationTriggerStatements = [
  // 权限兜底：只有有效的组内成员（owner/editor）能写组内标注；私人标注（group_id IS NULL）放行。
  'CREATE TRIGGER IF NOT EXISTS trg_annotation_require_writer '
      'BEFORE INSERT ON annotations WHEN NEW.group_id IS NOT NULL BEGIN '
      'SELECT CASE WHEN NOT EXISTS ('
      '  SELECT 1 FROM group_members '
      '  WHERE group_id = NEW.group_id AND user_id = NEW.user_id '
      '    AND revoked_at IS NULL AND role IN (\'owner\',\'editor\')'
      ') THEN RAISE(ABORT, \'not a writable member\') END; END',
  // 与 INSERT 同构：否则"先建私人标注再改 group_id"可以绕过检查。
  // 只在 group_id / user_id 变化时触发——见上方注释。
  'CREATE TRIGGER IF NOT EXISTS trg_annotation_require_writer_u '
      'BEFORE UPDATE ON annotations '
      'WHEN NEW.group_id IS NOT NULL '
      '  AND (NEW.user_id <> OLD.user_id OR NEW.group_id IS NOT OLD.group_id) BEGIN '
      'SELECT CASE WHEN NOT EXISTS ('
      '  SELECT 1 FROM group_members '
      '  WHERE group_id = NEW.group_id AND user_id = NEW.user_id '
      '    AND revoked_at IS NULL AND role IN (\'owner\',\'editor\')'
      ') THEN RAISE(ABORT, \'not a writable member\') END; END',
  // 标注挂的论文必须已共享到该组。
  'CREATE TRIGGER IF NOT EXISTS trg_annotation_require_shared '
      'BEFORE INSERT ON annotations WHEN NEW.group_id IS NOT NULL BEGIN '
      'SELECT CASE WHEN NOT EXISTS ('
      '  SELECT 1 FROM attachments a '
      '  JOIN group_items gi ON gi.item_id = a.item_id '
      '    AND gi.group_id = NEW.group_id '
      '  WHERE a.id = NEW.attachment_id'
      ') THEN RAISE(ABORT, \'paper not shared to group\') END; END',
  'CREATE TRIGGER IF NOT EXISTS trg_annotation_require_shared_u '
      'BEFORE UPDATE ON annotations '
      'WHEN NEW.group_id IS NOT NULL '
      '  AND (NEW.user_id <> OLD.user_id OR NEW.group_id IS NOT OLD.group_id) BEGIN '
      'SELECT CASE WHEN NOT EXISTS ('
      '  SELECT 1 FROM attachments a '
      '  JOIN group_items gi ON gi.item_id = a.item_id '
      '    AND gi.group_id = NEW.group_id '
      '  WHERE a.id = NEW.attachment_id'
      ') THEN RAISE(ABORT, \'paper not shared to group\') END; END',
];

/// v4 需要重建的触发器名（顺序与 [kAnnotationTriggerStatements] 一致）。
const List<String> kAnnotationTriggerNames = [
  'trg_annotation_require_writer',
  'trg_annotation_require_writer_u',
  'trg_annotation_require_shared',
  'trg_annotation_require_shared_u',
];

/// 组内讨论的 DDL：索引 + 成员资格兜底。
///
/// 讨论与论文无关，门槛是**任意有效成员**（owner/editor 均可）。
const List<String> kGroupPostStatements = [
  'CREATE INDEX IF NOT EXISTS idx_group_posts_group_created '
      'ON group_posts (group_id, created_at) WHERE deleted_at IS NULL',
  'CREATE TRIGGER IF NOT EXISTS trg_group_post_require_member '
      'BEFORE INSERT ON group_posts BEGIN '
      'SELECT CASE WHEN NOT EXISTS ('
      '  SELECT 1 FROM group_members '
      '  WHERE group_id = NEW.group_id AND user_id = NEW.user_id '
      '    AND revoked_at IS NULL'
      ') THEN RAISE(ABORT, \'not a group member\') END; END',
  // 只在归属发生变化时校验：软删除、改正文都不该重新验一遍资格，
  // 否则被移出的人连自己发过的讨论都删不掉。
  'CREATE TRIGGER IF NOT EXISTS trg_group_post_require_member_u '
      'BEFORE UPDATE ON group_posts '
      'WHEN NEW.user_id <> OLD.user_id OR NEW.group_id IS NOT OLD.group_id BEGIN '
      'SELECT CASE WHEN NOT EXISTS ('
      '  SELECT 1 FROM group_members '
      '  WHERE group_id = NEW.group_id AND user_id = NEW.user_id '
      '    AND revoked_at IS NULL'
      ') THEN RAISE(ABORT, \'not a group member\') END; END',
];

/// 讨论权限触发器名；身份 id 迁移（本机先有讨论、再加入局域网小组）期间
/// 需要临时摘掉后重建，否则迁移中的 group_posts 更新会被成员校验挡住。
const List<String> kGroupPostTriggerNames = [
  'trg_group_post_require_member',
  'trg_group_post_require_member_u',
];

/// v3 新增：活动流索引（表本身由 Drift createAll/createTable 建）。
///
/// 用 IF NOT EXISTS：v4 重建 activities（改 CHECK）会连带丢掉索引，
/// 迁移里直接重跑这一组即可恢复。
const List<String> kActivityStatements = [
  'CREATE INDEX IF NOT EXISTS idx_activities_group_created '
      'ON activities (group_id, created_at DESC) WHERE group_id IS NOT NULL',
  'CREATE INDEX IF NOT EXISTS idx_activities_item_created '
      'ON activities (item_id, created_at DESC) WHERE item_id IS NOT NULL',
  'CREATE INDEX IF NOT EXISTS idx_activities_actor_created '
      'ON activities (actor_id, created_at DESC)',
];

/// 建表之后必须追加的 DDL：索引、视图、FTS5 虚表与同步触发器。
///
/// 这些对象无法用 Drift 的列定义表达，因此集中在创库时执行；
/// 版本升级时按版本号追加对应语句（见 [AppDatabase.migration]）。
const List<String> kPostCreateStatements = [
  // ---- 索引：全部由查询模式反推，见 DESIGN.md §7.1 ----
  // 集合同层重名唯一：UNIQUE(parent_id, name_norm) 对根级(NULL)无效，
  // 必须用 COALESCE 做表达式唯一索引。
  'CREATE UNIQUE INDEX IF NOT EXISTS idx_collections_parent_name '
      'ON collections (COALESCE(parent_id, 0), name_norm)',
  // 同步身份标识：NULL 表示老库尚未回填，不参与唯一性。
  'CREATE UNIQUE INDEX IF NOT EXISTS idx_users_client_uuid '
      'ON users (client_uuid) WHERE client_uuid IS NOT NULL',
  'CREATE INDEX IF NOT EXISTS idx_items_status_added ON items (reading_status, added_at DESC)',
  'CREATE INDEX IF NOT EXISTS idx_items_year_status ON items (year, reading_status)',
  'CREATE INDEX IF NOT EXISTS idx_items_metadata_status ON items (metadata_status) WHERE deleted_at IS NULL',
  'CREATE INDEX IF NOT EXISTS idx_items_venue ON items (venue)',
  'CREATE INDEX IF NOT EXISTS idx_item_collections_collection '
      'ON item_collections (collection_id, item_id)',
  'CREATE INDEX IF NOT EXISTS idx_item_tags_tag ON item_tags (tag_id, item_id)',
  'CREATE INDEX IF NOT EXISTS idx_item_authors_author ON item_authors (author_id)',
  'CREATE INDEX IF NOT EXISTS idx_attachments_item ON attachments (item_id)',
  'CREATE INDEX IF NOT EXISTS idx_attachments_pending ON attachments (item_id) WHERE item_id IS NULL',
  'CREATE INDEX IF NOT EXISTS idx_reading_progress_updated ON reading_progress (updated_at DESC)',
  // 同一用户对同一页只保留一个书签；重复点星标不会造出多行。
  'CREATE UNIQUE INDEX IF NOT EXISTS ux_bookmarks_page '
      'ON bookmarks (attachment_id, user_id, page)',
  'CREATE INDEX IF NOT EXISTS idx_import_runs_source ON import_runs (source_type, started_at DESC)',

  // ---- 列表页聚合视图：消除 N+1 ----
  kItemSummaryView,

  // ---- FTS5 全文检索：外部内容表，内容取自 items.search_text ----
  'CREATE VIRTUAL TABLE IF NOT EXISTS item_fts USING fts5('
      'search_text, content=\'items\', content_rowid=\'id\', '
      'tokenize=\'unicode61 remove_diacritics 2\')',

  'CREATE TRIGGER IF NOT EXISTS items_fts_ai AFTER INSERT ON items BEGIN '
      'INSERT INTO item_fts(rowid, search_text) VALUES (new.id, new.search_text); '
      'END',
  'CREATE TRIGGER IF NOT EXISTS items_fts_ad AFTER DELETE ON items BEGIN '
      'INSERT INTO item_fts(item_fts, rowid, search_text) '
      'VALUES (\'delete\', old.id, old.search_text); '
      'END',
  'CREATE TRIGGER IF NOT EXISTS items_fts_au AFTER UPDATE OF search_text ON items BEGIN '
      'INSERT INTO item_fts(item_fts, rowid, search_text) '
      'VALUES (\'delete\', old.id, old.search_text); '
      'INSERT INTO item_fts(rowid, search_text) VALUES (new.id, new.search_text); '
      'END',
];

/// 版本迁移步骤登记表：key = 起始版本，value = 升级到 key+1 的动作。
///
/// 新增 schema 版本时在此登记，保持"每一步都可独立测试"。
final Map<int, Future<void> Function(Migrator m, AppDatabase db)> migrationSteps = {
  1: _migrateV1ToV2,
  2: _migrateV2ToV3,
  3: _migrateV3ToV4,
  4: _migrateV4ToV5,
  5: _migrateV5ToV6,
  6: _migrateV6ToV7,
  7: _migrateV7ToV8,
};

@DriftDatabase(tables: [
  Items,
  Authors,
  ItemAuthors,
  Tags,
  ItemTags,
  Collections,
  ItemCollections,
  Notes,
  ItemSources,
  Attachments,
  ReadingProgress,
  ImportRuns,
  Users,
  ReadingGroups,
  GroupMembers,
  GroupItems,
  Annotations,
  AnnotationComments,
  GroupPosts,
  Activities,
  Bookmarks,
])
class AppDatabase extends _$AppDatabase {
  AppDatabase() : super(_openConnection());

  /// 测试入口：传入内存数据库或自建执行器。
  AppDatabase.forTesting(super.executor);

  @override
  int get schemaVersion => 8;

  /// 本机用户：单机阶段固定 id = 1，协作接入后由会话决定当前用户。
  ///
  /// [displayName] 传设备名（`Pixel 7`）。建库那一刻拿不到就先用默认值，
  /// 启动后由 [adoptDeviceDisplayName] 补上——迁移回调里不能等平台通道。
  Future<void> ensureLocalUser({String? displayName}) async {
    final wanted = (displayName ?? '').trim();
    final name = wanted.isEmpty ? kLocalUserName : wanted;
    await into(users).insert(
      UsersCompanion.insert(
        id: const Value(kLocalUserId),
        displayName: name,
        nameNorm: personNameKey(name),
        avatarColor: const Value(kLocalUserColor),
        clientUuid: Value(newClientUuid()),
      ),
      mode: InsertMode.insertOrIgnore,
    );
  }

  /// 把出厂称呼「我」换成设备名。
  ///
  /// 只在本机身份行还叫默认值时才动手：用户自己改过名、或从主机同步到了
  /// 组里的称呼，都保留现状——每次启动都覆盖会把协作中的名字改回去。
  /// 返回是否真的改了。
  Future<bool> adoptDeviceDisplayName(String deviceName) async {
    final wanted = deviceName.trim();
    if (wanted.isEmpty || wanted == kLocalUserName) return false;
    final row = await (select(users)..where((t) => t.id.equals(kLocalUserId)))
        .getSingleOrNull();
    if (row == null || row.displayName != kLocalUserName) return false;
    final name = await _freeUserName(wanted, row.id);
    await (update(users)..where((t) => t.id.equals(row.id))).write(
      UsersCompanion(
        displayName: Value(name),
        nameNorm: Value(personNameKey(name)),
      ),
    );
    return true;
  }

  /// 指定身份当前的显示名。
  Future<String?> displayNameOfUser(int userId) async {
    final row = await (select(users)..where((t) => t.id.equals(userId)))
        .getSingleOrNull();
    return row?.displayName;
  }

  /// 清空本机全部数据：所有表 + 身份，然后重建一个本机身份。
  ///
  /// 外键在事务外关掉再关回来——`PRAGMA foreign_keys` 在事务内是空操作，
  /// 否则按表逐个 DELETE 必然在中途违约。PDF 文件由调用方一并清掉。
  Future<void> wipeAllData({String? displayName}) async {
    await customStatement('PRAGMA foreign_keys = OFF');
    try {
      await transaction(() async {
        for (final table in allTables) {
          await customStatement('DELETE FROM ${table.actualTableName}');
        }
        final hasSequence = await customSelect(
          "SELECT name FROM sqlite_master WHERE type = 'table' "
          "AND name = 'sqlite_sequence'",
        ).get();
        if (hasSequence.isNotEmpty) {
          await customStatement('DELETE FROM sqlite_sequence');
        }
      });
    } finally {
      await customStatement('PRAGMA foreign_keys = ON');
    }
    await ensureLocalUser(displayName: displayName);
    // 流查询不会因为 customStatement 自己刷新。
    notifyUpdates({for (final table in allTables) TableUpdate(table.actualTableName)});
  }

  /// 在 `name_norm` 唯一索引下取一个可用名字，重名就加序号。
  Future<String> _freeUserName(String desired, int selfId) async {
    final rows = await customSelect(
      'SELECT id, name_norm FROM users WHERE id <> ?',
      variables: [Variable<int>(selfId)],
    ).get();
    final used = {
      for (final r in rows)
        if (r.data['name_norm'] is String) r.data['name_norm'] as String,
    };
    var candidate = desired;
    var suffix = 2;
    while (used.contains(personNameKey(candidate))) {
      candidate = '$desired $suffix';
      suffix++;
    }
    return candidate;
  }

  /// 指定身份的设备级标识，缺失时补生成。
  ///
  /// 协作层靠它区分"自己"与"对方"。加入局域网小组后本机 id 会移到自己的
  /// 区段，因此必须显式传 id——按常量 1 查会查到主机那一行。
  Future<String> ensureLocalUserUuid({int? userId}) async {
    final id = userId ?? kLocalUserId;
    final row =
        await (select(users)..where((t) => t.id.equals(id))).getSingleOrNull();
    if (row == null) return '';
    final existing = row.clientUuid;
    if (existing != null && existing.isNotEmpty) return existing;
    final uuid = newClientUuid();
    await (update(users)..where((t) => t.id.equals(id)))
        .write(UsersCompanion(clientUuid: Value(uuid)));
    return uuid;
  }

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          // 建库/迁移都必须整体在一个事务里：中途被杀时要么全有、要么全无。
          // 之前不包事务，第二步建索引失败后重开应用会撞"索引已存在"，
          // 而 drift 会缓存迁移错误 → 应用打不开，连清库都执行不了。
          await transaction(() async {
            await m.createAll();
            await _ensureInfrastructure();
            await ensureLocalUser();
          });
        },
        onUpgrade: (m, from, to) async {
          // 用户装回旧版本 App 时不允许静默把 user_version 改小，
          // 否则以后再升级会从错误起点跑迁移。明确拒绝，让启动页给出提示。
          if (from > to) {
            throw StateError(
                '数据库版本 v$from 高于当前 App 支持的 v$to，请升级 App 后再打开');
          }
          await transaction(() async {
            for (var v = from; v < to; v++) {
              final step = migrationSteps[v];
              if (step == null) {
                throw StateError('缺少 v$v → v${v + 1} 的迁移脚本');
              }
              await step(m, this);
            }
            // 老库（早期构建 / 手工改过）可能缺 FTS、视图或索引：
            // 全部按 IF NOT EXISTS 补齐，避免搜索时 "no such table: item_fts"。
            await _ensureInfrastructure(rebuildFtsIfMissing: true);
          });
        },
        beforeOpen: (details) async {
          // 真实文件连接已由 NativeDatabase.setup 在迁移前设好；测试用
          // AppDatabase.forTesting(自定义 executor) 不会走 setup，这里再设一次
          // （PRAGMA 幂等），并兜住外键断言。
          await customStatement('PRAGMA foreign_keys = ON');
          await customStatement('PRAGMA synchronous = NORMAL');
          await customStatement('PRAGMA journal_mode = WAL');
          await customStatement('PRAGMA busy_timeout = 5000');
          final row = await customSelect('PRAGMA foreign_keys').getSingle();
          if (row.data.values.first != 1) {
            throw StateError('PRAGMA foreign_keys 未生效：外键约束将全部失效');
          }
        },
      );

  /// 补齐数据库对象（索引 / 视图 / FTS 虚表与触发器）。
  ///
  /// 这些对象无法用 Drift 的列定义表达，全部以 `IF NOT EXISTS` 登记，
  /// 因此重复执行是安全的。老库升级时如果发现 `item_fts` 原本不存在，
  /// 顺手用 items.search_text 重建一次索引。
  Future<void> _ensureInfrastructure({bool rebuildFtsIfMissing = false}) async {
    var ftsExisted = true;
    if (rebuildFtsIfMissing) {
      ftsExisted = await customSelect(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'item_fts'",
      ).getSingleOrNull() !=
          null;
    }
    for (final statement in [
      ...kPostCreateStatements,
      ...kCollabStatements,
      ...kActivityStatements,
      ...kGroupPostStatements,
    ]) {
      await customStatement(statement);
    }
    if (rebuildFtsIfMissing && !ftsExisted) {
      // 外部内容表是空的，从 items 现有内容重建。
      await customStatement("INSERT INTO item_fts(item_fts) VALUES('rebuild')");
    }
  }

  /// 启动自检：返回结构完整性摘要，供设置页展示与测试断言。
  Future<DatabaseSelfCheck> selfCheck() async {
    final tables = await customSelect(
      "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name",
    ).get();
    final indexes = await customSelect(
      "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%'",
    ).get();
    final triggers = await customSelect(
      "SELECT name FROM sqlite_master WHERE type='trigger'",
    ).get();
    final fk = await customSelect('PRAGMA foreign_keys').getSingle();
    final journal = await customSelect('PRAGMA journal_mode').getSingle();
    return DatabaseSelfCheck(
      tables: tables.map((r) => r.data['name'] as String).toList(),
      indexes: indexes.map((r) => r.data['name'] as String).toList(),
      triggers: triggers.map((r) => r.data['name'] as String).toList(),
      foreignKeysEnabled: fk.data.values.first == 1,
      journalMode: journal.data.values.first.toString(),
    );
  }

  /// 查询计划，用于报告中的 EXPLAIN 前后对比。
  Future<List<String>> explain(String sql, [List<Variable> vars = const []]) async {
    final rows = await customSelect('EXPLAIN QUERY PLAN $sql', variables: vars).get();
    return rows.map((r) => r.data['detail'].toString()).toList();
  }

  @override
  Future<void> close() async {
    await super.close();
  }
}

/// v1 → v2：加入用户、小组与标注，把阅读进度改成按用户存储，笔记补作者。
///
/// 两张表的主键/非空约束变化，SQLite 只能重建：RENAME 旧表 → 建新表 → 回填 → 删旧表。
/// 重建期间不能依赖 `PRAGMA foreign_keys = OFF`——该 PRAGMA 在事务内是空操作，
/// 所以顺序上只重建"没有子表引用"的表（reading_progress、notes 都满足）。
Future<void> _migrateV1ToV2(Migrator m, AppDatabase db) async {
  await m.createTable(db.users);
  await m.createTable(db.readingGroups);
  await m.createTable(db.groupMembers);
  await m.createTable(db.groupItems);
  await m.createTable(db.annotations);
  await m.createTable(db.annotationComments);
  await db.ensureLocalUser();

  // 视图引用了 reading_progress：先拆依赖，回填后再重建。
  await db.customStatement('DROP VIEW IF EXISTS v_item_summary');

  // 若上次迁移中断在同名临时表已建好、尚未改名的一步，重试时必须先清掉，
  // 否则 RENAME 会报 "table already exists" 并把应用永久卡在打不开的状态。
  await db.customStatement('DROP TABLE IF EXISTS reading_progress_v1');
  await db.customStatement(
      'ALTER TABLE reading_progress RENAME TO reading_progress_v1');
  await m.createTable(db.readingProgress);
  await db.customStatement(
    'INSERT INTO reading_progress (attachment_id, user_id, last_page, updated_at) '
    'SELECT attachment_id, ?, last_page, updated_at FROM reading_progress_v1',
    [kLocalUserId],
  );
  await db.customStatement('DROP TABLE reading_progress_v1');

  // notes 增加 user_id（NOT NULL + 外键），旧笔记归本机用户。
  await db.customStatement('DROP TABLE IF EXISTS notes_v1');
  await db.customStatement('ALTER TABLE notes RENAME TO notes_v1');
  await m.createTable(db.notes);
  await db.customStatement(
    'INSERT INTO notes (id, item_id, user_id, content, created_at, updated_at) '
    'SELECT id, item_id, ?, content, created_at, updated_at FROM notes_v1',
    [kLocalUserId],
  );
  await db.customStatement('DROP TABLE notes_v1');

  await db.customStatement(kItemSummaryView);
  // 重建 reading_progress 会把它的索引一并丢掉，必须补回；
  // 否则老库的"最近阅读"排序退化为全表扫描，而新建库有索引 —— 两边行为不一致。
  await db.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_reading_progress_updated '
      'ON reading_progress (updated_at DESC)');
  for (final statement in kCollabStatements) {
    await db.customStatement(statement);
  }
}

/// v2 → v3：活动流。纯加法，不动既有表，视图无需重建。
Future<void> _migrateV2ToV3(Migrator m, AppDatabase db) async {
  await m.createTable(db.activities);
  for (final statement in kActivityStatements) {
    await db.customStatement(statement);
  }
}

/// v3 → v4：修正三处只在老库里才存在的偏差。
///
/// 1. 两个 `_u` 触发器的条件从"任何 UPDATE"收窄到"锚点归属变化"。
///    原条件会让成员被移出、论文取消共享之后的作者连自己的标注都改不了、删不掉
///    （软删除也是 UPDATE，同样被拦）。
/// 2. `activities.kind` 的 CHECK 补 `'group'`；建组事件此前借用 `'user'`，
///    小组时间线里显示成"身份"图标。CHECK 改不动，只能重建表。
/// 3. 补回 v1 → v2 重建 `reading_progress` 时丢掉的索引。
Future<void> _migrateV3ToV4(Migrator m, AppDatabase db) async {
  for (final name in kAnnotationTriggerNames) {
    await db.customStatement('DROP TRIGGER IF EXISTS $name');
  }
  for (final statement in kAnnotationTriggerStatements) {
    await db.customStatement(statement);
  }

  // activities 没有被任何子表引用，可以原地重建。
  await m.alterTable(TableMigration(db.activities));
  for (final statement in kActivityStatements) {
    await db.customStatement(statement);
  }

  await db.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_reading_progress_updated '
      'ON reading_progress (updated_at DESC)');
}

/// v4 → v5：用户表补设备级标识 `client_uuid`，为跨设备同步的身份判别做准备。
///
/// 单列加索引而不是列级 UNIQUE：`ALTER TABLE ADD COLUMN` 不接受 UNIQUE 约束。
/// 老库只有本机用户，回填它的 uuid；其它身份留空，同步时按 id 冲突处理。
Future<void> _migrateV5ToV6(Migrator m, AppDatabase db) async {
  // 讨论是纯新增：独立表，不碰既有数据。
  await m.createTable(db.groupPosts);
  for (final statement in kGroupPostStatements) {
    await db.customStatement(statement);
  }
}

Future<void> _migrateV4ToV5(Migrator m, AppDatabase db) async {
  // v1→v2 是用"当前 schema"重建 users 表的，老库升到 v4 时可能已经带着这一列。
  final columns = await db.customSelect("PRAGMA table_info('users')").get();
  final hasColumn =
      columns.any((r) => r.data['name'] == 'client_uuid');
  if (!hasColumn) {
    await m.addColumn(db.users, db.users.clientUuid);
  }
  await db.customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_users_client_uuid '
      'ON users (client_uuid) WHERE client_uuid IS NOT NULL');
  await db.customStatement(
      'UPDATE users SET client_uuid = ? WHERE id = ? AND client_uuid IS NULL',
      [newClientUuid(), kLocalUserId]);
  // 其它历史身份也补上，避免同步时被当成"同一行"。
  final others = await db
      .customSelect('SELECT id FROM users WHERE client_uuid IS NULL')
      .get();
  for (final row in others) {
    await db.customStatement(
        'UPDATE users SET client_uuid = ? WHERE id = ?',
        [newClientUuid(), row.data['id']]);
  }
}

/// v6 → v7：阅读姿态（`reading_progress.zoom_mode/zoom_percent`）与页书签。
///
/// 幂等：v1 夹具升级时会用"当前 schema"重建 `reading_progress`（已含新列），
/// 这里必须先探测列/表是否存在，否则老库能升级、测试夹具反而会失败。
Future<void> _migrateV6ToV7(Migrator m, AppDatabase db) async {
  final progressColumns =
      await db.customSelect("PRAGMA table_info('reading_progress')").get();
  final columnNames = {
    for (final row in progressColumns) row.data['name'] as String,
  };
  if (!columnNames.contains('zoom_mode')) {
    await m.addColumn(db.readingProgress, db.readingProgress.zoomMode);
  }
  if (!columnNames.contains('zoom_percent')) {
    await m.addColumn(db.readingProgress, db.readingProgress.zoomPercent);
  }
  final hasBookmarks = (await db.customSelect(
    "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'bookmarks'",
  ).get()).isNotEmpty;
  if (!hasBookmarks) {
    await m.createTable(db.bookmarks);
  }
}

/// v7 → v8：取消只读角色（reader），所有组员统一为可协作的 editor。
///
/// 只做数据归一：老库的 `group_members` CHECK 仍允许 `'reader'`，但应用层
/// 不再写入这个值；新装库的 CHECK 已收紧为 `('owner','editor')`。不重建表，
/// 避免动带外键的成员表带来迁移风险。
Future<void> _migrateV7ToV8(Migrator m, AppDatabase db) async {
  await db.customStatement(
      "UPDATE group_members SET role = 'editor' WHERE role = 'reader'");
}

class DatabaseSelfCheck {  const DatabaseSelfCheck({
    required this.tables,
    required this.indexes,
    required this.triggers,
    required this.foreignKeysEnabled,
    required this.journalMode,
  });

  final List<String> tables;
  final List<String> indexes;
  final List<String> triggers;
  final bool foreignKeysEnabled;
  final String journalMode;

  @override
  String toString() => '表 ${tables.length} · 索引 ${indexes.length} · '
      '触发器 ${triggers.length} · 外键 $foreignKeysEnabled · 日志 $journalMode';
}

LazyDatabase _openConnection() {
  return LazyDatabase(() async {
    final dir = await getApplicationSupportDirectory();
    final file = File(p.join(dir.path, 'paper_reader.sqlite'));
    await file.parent.create(recursive: true);
    return NativeDatabase.createInBackground(
      file,
      // setup 在连接建立后、迁移开始前执行；PRAGMA 放在 beforeOpen 里
      // 已经太晚——迁移期间没有 WAL / busy_timeout，双实例并发打开会直接失败。
      setup: (db) {
        db.execute('PRAGMA foreign_keys = ON');
        db.execute('PRAGMA journal_mode = WAL');
        db.execute('PRAGMA synchronous = NORMAL');
        db.execute('PRAGMA busy_timeout = 5000');
      },
    );
  });
}
