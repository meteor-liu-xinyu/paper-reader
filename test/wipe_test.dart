import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/core/annotation_anchor.dart';
import 'package:paper_reader/core/text_util.dart';
import 'package:paper_reader/data/collab_mutations.dart';
import 'package:paper_reader/data/database.dart';
import 'package:paper_reader/data/file_store.dart';
import 'package:paper_reader/data/library_queries.dart';
import 'package:paper_reader/data/local_identity.dart';
import 'package:paper_reader/data/mutations.dart';

/// 出厂称呼与清库。
///
/// 两件事绑在一起：清库后身份要按设备名重建——否则用户刚清完，组里又多出
/// 一个叫「我」的成员，和清库前一样分不清。
void main() {
  late AppDatabase db;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    // 建库并落本机身份（出厂称呼「我」）。
    await db.customSelect('SELECT 1').get();
  });

  tearDown(() async {
    await db.close();
  });

  Future<String> nameOf(int id) async =>
      (await db.displayNameOfUser(id)) ?? '';

  test('首次启动把出厂称呼换成设备名', () async {
    expect(await nameOf(kLocalUserId), kLocalUserName);

    expect(await db.adoptDeviceDisplayName('  Pixel 7  '), isTrue);
    expect(await nameOf(kLocalUserId), 'Pixel 7');
  });

  test('改过名的身份不会被设备名覆盖', () async {
    await (db.update(db.users)..where((t) => t.id.equals(kLocalUserId))).write(
      const UsersCompanion(displayName: Value('小柯')),
    );

    expect(await db.adoptDeviceDisplayName('Pixel 7'), isFalse);
    expect(await nameOf(kLocalUserId), '小柯');
  });

  test('设备名与组内已有成员重名时加序号', () async {
    // 另一台设备先占了「Pixel 7」这个名字（name_norm 有唯一索引）。
    await db.into(db.users).insert(UsersCompanion.insert(
          id: const Value(1000001),
          displayName: 'Pixel 7',
          nameNorm: personNameKey('Pixel 7'),
          clientUuid: Value(newClientUuid()),
        ));

    expect(await db.adoptDeviceDisplayName('Pixel 7'), isTrue);
    expect(await nameOf(kLocalUserId), 'Pixel 7 2');
  });

  test('清除全部数据后只剩一个本机身份，且按设备名重建', () async {
    final itemId = await db.insertItem(title: '被清掉的论文');
    final attachmentId = await db.insertAttachment(
      relPath: 'pdf/aa/aa.pdf',
      sha256: 'aa',
      originalName: 'aa.pdf',
      byteSize: 8,
      itemId: itemId,
    );
    await db.createAnnotation(
      attachmentId: attachmentId,
      page: 1,
      quote: 'quote',
      rects: const [
        [0.1, 0.2, 0.3, 0.4],
      ],
    );
    await db.createGroup('多模态精读');

    await db.wipeAllData(displayName: 'Pixel 7');

    expect(await db.countAll(), 0);
    expect(await db.select(db.annotations).get(), isEmpty);
    expect(await db.select(db.readingGroups).get(), isEmpty);

    final users = await db.select(db.users).get();
    expect(users, hasLength(1));
    expect(users.single.id, kLocalUserId);
    expect(users.single.displayName, 'Pixel 7');
    expect(users.single.clientUuid, isNotNull);
  });

  test('清库后自增 id 从 1 重新开始', () async {
    for (var i = 0; i < 3; i++) {
      await db.insertItem(title: '论文 $i');
    }
    await db.wipeAllData(displayName: 'Pixel 7');

    final id = await db.insertItem(title: '清库后的第一篇');
    expect(id, 1);
  });

  test('清库不指定设备名时退回出厂称呼', () async {
    await db.insertItem(title: '论文');
    await db.wipeAllData();

    expect(await db.countAll(), 0);
    expect(await nameOf(kLocalUserId), kLocalUserName);
  });

  test('PDF 目录被整棵删掉', () async {
    final root = await Directory.systemTemp.createTemp('wipe_files');
    addTearDown(() => root.delete(recursive: true));
    final store = FileStore(root);

    final pdf = File('${root.path}/pdf/aa/aa.pdf');
    pdf.createSync(recursive: true);
    pdf.writeAsBytesSync('%PDF-1.7'.codeUnits);
    expect(await store.exists('pdf/aa/aa.pdf'), isTrue);

    await store.wipe();
    expect(await store.exists('pdf/aa/aa.pdf'), isFalse);
    expect(await root.exists(), isTrue);
  });
}
