import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/database.dart';
import 'package:paper_reader/data/library_queries.dart';
import 'package:paper_reader/data/models.dart';
import 'package:paper_reader/data/mutations.dart';
import 'package:sqlite3/sqlite3.dart';

/// v1 → v2 迁移测试：手工搭一个最小 v1 库（user_version = 1），
/// 用 AppDatabase 打开触发 onUpgrade，断言旧数据完好、新结构就位。
void main() {
  late AppDatabase db;

  void v1Setup(Database sqlite) {
    void ddl(String s) => sqlite.execute(s);
    ddl('PRAGMA user_version = 1');
    ddl('CREATE TABLE items ('
        'id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
        'title TEXT NOT NULL, abstract_text TEXT, doi TEXT UNIQUE, arxiv_id TEXT UNIQUE, '
        'year INTEGER, venue TEXT, '
        "item_type TEXT NOT NULL DEFAULT 'article', "
        "reading_status TEXT NOT NULL DEFAULT 'unread', "
        "metadata_status TEXT NOT NULL DEFAULT 'partial', "
        'search_text TEXT NOT NULL DEFAULT \'\', '
        'added_at INTEGER NOT NULL, modified_at INTEGER NOT NULL, deleted_at INTEGER, '
        'CHECK (deleted_at IS NULL OR deleted_at > 0))');
    ddl('CREATE TABLE authors (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
        'name TEXT NOT NULL, name_norm TEXT NOT NULL UNIQUE)');
    ddl('CREATE TABLE item_authors (item_id INTEGER NOT NULL, author_id INTEGER NOT NULL, '
        'position INTEGER NOT NULL, PRIMARY KEY (item_id, author_id), UNIQUE (item_id, position))');
    ddl('CREATE TABLE tags (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
        'name TEXT NOT NULL, name_norm TEXT NOT NULL UNIQUE)');
    ddl('CREATE TABLE item_tags (item_id INTEGER NOT NULL, tag_id INTEGER NOT NULL, '
        'PRIMARY KEY (item_id, tag_id))');
    ddl('CREATE TABLE collections (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
        'name TEXT NOT NULL, name_norm TEXT NOT NULL, parent_id INTEGER, created_at INTEGER NOT NULL)');
    ddl('CREATE TABLE item_collections (item_id INTEGER NOT NULL, '
        'collection_id INTEGER NOT NULL, PRIMARY KEY (item_id, collection_id))');
    ddl('CREATE TABLE notes (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
        'item_id INTEGER NOT NULL, content TEXT NOT NULL, '
        'created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)');
    ddl('CREATE TABLE item_sources (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
        'item_id INTEGER NOT NULL, source_type TEXT NOT NULL, source_key TEXT NOT NULL, '
        'source_version INTEGER, last_synced_at INTEGER NOT NULL, UNIQUE (source_type, source_key))');
    ddl('CREATE TABLE attachments (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
        'item_id INTEGER, rel_path TEXT NOT NULL UNIQUE, sha256 TEXT NOT NULL UNIQUE, '
        'original_name TEXT NOT NULL, byte_size INTEGER NOT NULL, page_count INTEGER, '
        'imported_at INTEGER NOT NULL, deleted_at INTEGER)');
    ddl('CREATE TABLE reading_progress (attachment_id INTEGER NOT NULL PRIMARY KEY, '
        'last_page INTEGER NOT NULL DEFAULT 1, updated_at INTEGER NOT NULL)');
    ddl('CREATE TABLE import_runs (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
        'source_type TEXT NOT NULL, started_at INTEGER NOT NULL, finished_at INTEGER, '
        'status TEXT NOT NULL, created_count INTEGER NOT NULL, merged_count INTEGER NOT NULL, '
        'skipped_count INTEGER NOT NULL, failed_count INTEGER NOT NULL, message TEXT)');
    // v1 的聚合视图：迁移必须先拆掉它才能重建 reading_progress。
    ddl(kItemSummaryView);

    // 旧数据：1 条目 + 1 附件 + 1 笔记 + 进度到第 5 页。
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    ddl('INSERT INTO items (id, title, search_text, added_at, modified_at) '
        "VALUES (1, 'Old paper', '', $now, $now)");
    ddl('INSERT INTO attachments (id, item_id, rel_path, sha256, original_name, '
        'byte_size, page_count, imported_at) '
        "VALUES (1, 1, 'pdf/old.pdf', 'hash1', 'old.pdf', 100, 20, $now)");
    ddl('INSERT INTO notes (id, item_id, content, created_at, updated_at) '
        "VALUES (1, 1, '旧笔记', $now, $now)");
    ddl('INSERT INTO reading_progress (attachment_id, last_page, updated_at) '
        'VALUES (1, 5, $now)');
  }

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory(setup: v1Setup));
    // 第一次查询触发 open → onUpgrade。
    await db.customSelect('SELECT 1').get();
  });

  tearDown(() async => db.close());

  test('user_version 升到当前版本', () async {
    final row = await db.customSelect('PRAGMA user_version').getSingle();
    expect(row.data.values.first, db.schemaVersion);
  });

  test('v4 → v5 补上 client_uuid 并回填本机用户', () async {
    final columns = await db.customSelect("PRAGMA table_info('users')").get();
    expect(columns.map((r) => r.data['name']), contains('client_uuid'),
        reason: '同步层靠它区分"我"与"对方"');
    final row = await db
        .customSelect('SELECT client_uuid FROM users WHERE id = 1')
        .getSingle();
    expect(row.data['client_uuid'], isNotEmpty,
        reason: '老库的本机用户必须补一个 uuid，否则同步时会被当成同一行');
  });

  test('v1 → v2 丢失的进度索引在升级中被补回', () async {
    final check = await db.selfCheck();
    expect(check.indexes, contains('idx_reading_progress_updated'),
        reason: '重建 reading_progress 会丢索引，迁移必须补回');
    // "最近阅读"的排序要用到它，确认真的被规划器用上。
    final plan = await db.explain(
        'SELECT attachment_id FROM reading_progress ORDER BY updated_at DESC LIMIT 20');
    expect(plan.join(' '), contains('idx_reading_progress_updated'));
  });

  test('触发器升级为"仅锚点归属变化时校验"', () async {
    final row = await db
        .customSelect("SELECT sql FROM sqlite_master "
            "WHERE type = 'trigger' AND name = 'trg_annotation_require_writer_u'")
        .getSingle();
    final sql = (row.data['sql'] as String).replaceAll(RegExp(r'\s+'), ' ');
    expect(sql, contains('NEW.group_id IS NOT OLD.group_id'),
        reason: '必须用 NULL 安全的 IS NOT：NULL → 某组 也要触发校验');
    expect(sql, contains('NEW.user_id <> OLD.user_id'));
  });

  test('旧阅读进度迁到本机用户名下', () async {
    final rows = await db
        .customSelect('SELECT attachment_id, user_id, last_page FROM reading_progress')
        .get();
    expect(rows, hasLength(1));
    expect(rows.single.data['user_id'], 1);
    expect(rows.single.data['last_page'], 5);
  });

  test('旧笔记保留并归本机用户', () async {
    final row = await db
        .customSelect('SELECT item_id, user_id, content FROM notes')
        .getSingle();
    expect(row.data['user_id'], 1);
    expect(row.data['content'], '旧笔记');
  });

  test('v_item_summary 重建且旧数据可见', () async {
    final summaries = await db.watchItemSummaries(const ItemQuery()).first;
    expect(summaries.single.title, 'Old paper');
    expect(summaries.single.lastPage, 5);
    expect(summaries.single.totalPages, 20);

    final detail = await db.loadItemDetail(1);
    expect(detail!.notes.single.content, '旧笔记');
    expect(detail.progress[1], 5);
  });

  test('新表、索引与触发器就位，可直接写标注', () async {
    final check = await db.selfCheck();
    expect(check.tables, containsAll(<String>['users', 'annotations', 'annotation_comments']));
    expect(check.indexes, contains('ux_annotation_anchor'));
    expect(check.triggers, containsAll(<String>[
      'trg_annotation_require_writer',
      'trg_annotation_require_writer_u',
      'trg_annotation_require_shared',
    ]));

    final id = await db.createAnnotation(
        attachmentId: 1,
        page: 2,
        quote: 'migrated ok',
        rects: [
          [1, 2, 3, 4]
        ]);
    expect(id, greaterThan(0));
    expect(await db.watchAnnotations(1).first, hasLength(1));
  });

  test('迁移后外键完整性无破损', () async {
    final rows = await db.customSelect('PRAGMA foreign_key_check').get();
    expect(rows, isEmpty);
  });
}
