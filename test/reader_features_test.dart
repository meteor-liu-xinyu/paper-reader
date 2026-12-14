import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/database.dart';
import 'package:paper_reader/data/library_queries.dart';
import 'package:paper_reader/data/mutations.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

/// 阅读器 A 档功能的数据层：页书签、阅读姿态、v6→v7 迁移。
void main() {
  late AppDatabase db;
  late int itemId;
  late int attId;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db.customSelect('SELECT 1').get();
    itemId = await db.insertItem(title: 'Reader Features');
    attId = await db.insertAttachment(
      relPath: 'pdf/ab/ab.pdf',
      sha256: 'ab',
      originalName: 'ab.pdf',
      byteSize: 10,
      pageCount: 30,
      itemId: itemId,
    );
  });

  tearDown(() async => db.close());

  group('页书签', () {
    test('添加幂等、按页升序、可删除', () async {
      await db.addBookmark(attachmentId: attId, page: 5);
      // 重复添加同一页是幂等的（唯一索引 + insertOrIgnore）
      await db.addBookmark(attachmentId: attId, page: 5);
      await db.addBookmark(attachmentId: attId, page: 2);

      expect(await db.bookmarkPages(attId), [2, 5]);
      expect(await db.isPageBookmarked(attId, 5), isTrue);
      expect(await db.isPageBookmarked(attId, 3), isFalse);

      await db.removeBookmark(attachmentId: attId, page: 5);
      expect(await db.bookmarkPages(attId), [2]);
      expect(await db.isPageBookmarked(attId, 5), isFalse);
    });

    test('删除附件时书签随外键级联清理', () async {
      await db.addBookmark(attachmentId: attId, page: 3);
      await db.deleteAttachment(attId);
      final row = await db
          .customSelect('SELECT COUNT(*) AS c FROM bookmarks')
          .getSingle();
      expect((row.data['c'] as num).toInt(), 0);
    });
  });

  group('阅读姿态', () {
    test('保存后读回；只更新页码不会清掉已保存的姿态', () async {
      expect(await db.loadReadingProgress(attId), isNull);

      await db.saveReadingProgress(attId, 7,
          zoomMode: 'manual', zoomPercent: 220);
      var record = await db.loadReadingProgress(attId);
      expect(record!.lastPage, 7);
      expect(record.zoomMode, 'manual');
      expect(record.zoomPercent, 220);

      // 其它调用方（只关心页码）不应把姿态覆盖回默认值。
      await db.saveReadingProgress(attId, 9);
      record = await db.loadReadingProgress(attId);
      expect(record!.lastPage, 9);
      expect(record.zoomMode, 'manual');
      expect(record.zoomPercent, 220);
    });

    test('旧版 column 姿态仍可落库（兼容历史数据）', () async {
      await db.saveReadingProgress(attId, 3, zoomMode: 'column');
      final record = await db.loadReadingProgress(attId);
      expect(record!.zoomMode, 'column');
      expect(record.zoomPercent, isNull);
    });
  });

  group('迁移 v6 → v7', () {
    test('已含新列的库把 user_version 拨回 6 后仍可无损升级', () async {
      final dir = await Directory.systemTemp.createTemp('paper_reader_mig7_');
      final file = File('${dir.path}/db.sqlite');
      try {
        final first = AppDatabase.forTesting(NativeDatabase(file));
        await first.customSelect('SELECT 1').get();
        await first.close();

        // 模拟"当前 schema 但版本号还是 6"（等价于 v1 夹具升上来的路径）：
        // 迁移必须探测列/表是否已存在，而不是盲目 addColumn/createTable。
        final raw = sqlite.sqlite3.open(file.path);
        raw.execute('PRAGMA user_version = 6');
        raw.close();

        final second = AppDatabase.forTesting(NativeDatabase(file));
        await second.customSelect('SELECT 1').get();

        final version =
            await second.customSelect('PRAGMA user_version').getSingle();
        expect(version.data.values.first, second.schemaVersion);

        final columns = await second
            .customSelect("PRAGMA table_info('reading_progress')")
            .get();
        expect(
          columns.map((r) => r.data['name']),
          containsAll(<String>['zoom_mode', 'zoom_percent']),
        );
        final bookmarks = await second.customSelect(
          "SELECT name FROM sqlite_master WHERE type='table' AND name='bookmarks'",
        ).get();
        expect(bookmarks, hasLength(1));
        await second.close();
      } finally {
        if (await dir.exists()) await dir.delete(recursive: true);
      }
    });
  });
}
