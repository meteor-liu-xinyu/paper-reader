import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/database.dart';
import 'package:paper_reader/data/library_queries.dart';
import 'package:paper_reader/data/mutations.dart';
import 'package:paper_reader/import/import_record.dart';
import 'package:paper_reader/providers.dart';
import 'package:paper_reader/ui/import_preview_page.dart';

ImportRecord record({
  required String key,
  String? title,
  String? pdfUrl,
  String? doi,
  String? failReason,
}) =>
    ImportRecord(
      sourceType: 'arxiv',
      sourceKey: key,
      title: title ?? 'Paper $key',
      doi: doi,
      arxivId: key,
      year: 2024,
      authors: const ['Alice', 'Bob'],
      metadataStatus: 'complete',
      pdfUrl: pdfUrl,
      failReason: failReason,
    );

void main() {
  late AppDatabase db;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db.customSelect('SELECT 1').get();
  });

  tearDown(() async => db.close());

  Future<void> open(WidgetTester tester, List<ImportRecord> records,
      {void Function(ImportReport? report)? onResult}) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [databaseProvider.overrideWithValue(db)],
      child: MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  final report = await Navigator.of(context).push<ImportReport>(
                    MaterialPageRoute(
                      builder: (_) => ImportPreviewPage(
                        sourceType: 'arxiv',
                        records: records,
                        fetchPdf: false,
                      ),
                    ),
                  );
                  onResult?.call(report);
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
  }

  testWidgets('默认全选可导入的记录，解析失败的记录不可选', (tester) async {
    await open(tester, [
      record(key: '1706.03762', pdfUrl: 'https://arxiv.org/pdf/1706.03762'),
      record(key: '1706.03763'),
    ]);

    expect(find.text('待导入 2 条'), findsOneWidget);
    expect(find.text('导入选中 2 条'), findsOneWidget);
    expect(find.text('有全文'), findsOneWidget);
    expect(find.text('仅元数据'), findsOneWidget);

    // 取消第一条
    await tester.tap(find.text('Paper 1706.03762'));
    await tester.pumpAndSettle();
    expect(find.text('导入选中 1 条'), findsOneWidget);

    // 部分选中时按钮是"全选"
    expect(find.text('全选'), findsOneWidget);
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    expect(find.text('导入选中 2 条'), findsOneWidget);

    // 全选后按钮变"清空"，清空后导入按钮禁用
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    expect(find.text('请至少选择一条'), findsOneWidget);
    final button = tester.widget<FilledButton>(find.byType(FilledButton));
    expect(button.onPressed, isNull);
  });

  testWidgets('解析失败的记录带着原因展示且不可勾选', (tester) async {
    await open(tester, [
      record(key: 'ok'),
      record(
        key: 'bad-doi',
        title: 'bad',
        failReason: 'DOI 格式非法（需形如 10.xxxx/xxxxx）',
      ),
    ]);

    expect(find.text('待导入 2 条'), findsOneWidget);
    expect(find.text('DOI 格式非法（需形如 10.xxxx/xxxxx）'), findsOneWidget);
    // 只有正常记录被默认勾上
    expect(find.text('导入选中 1 条'), findsOneWidget);
  });

  testWidgets('已在库中的条目单独标注', (tester) async {
    await db.insertItem(
      title: 'Paper 1706.03762',
      arxivId: '1706.03762',
      metadataStatus: 'complete',
    );

    await open(tester, [record(key: '1706.03762')]);
    await tester.pumpAndSettle();

    expect(find.text('已在库 · 合并'), findsOneWidget);
  });

  testWidgets('回收站里的条目提示"导入即恢复"，不再谎报已在库', (tester) async {
    final id = await db.insertItem(
      title: 'Paper 1706.03762',
      arxivId: '1706.03762',
      metadataStatus: 'complete',
    );
    await db.softDeleteItem(id);

    await open(tester, [record(key: '1706.03762')]);
    await tester.pumpAndSettle();

    expect(find.text('回收站中 · 导入即恢复'), findsOneWidget);
    expect(find.text('已在库 · 合并'), findsNothing);
  });

  testWidgets('只导入勾选的条目，完成后把报告交回上一页', (tester) async {
    ImportReport? result;
    await open(
      tester,
      [record(key: '1706.03762'), record(key: '1706.03763')],
      onResult: (r) => result = r,
    );

    await tester.tap(find.text('Paper 1706.03763'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('导入选中 1 条'));
    await tester.pumpAndSettle();

    expect(await db.countAll(), 1);
    expect(result, isNotNull);
    expect(result!.created, 1);
    expect(result!.sourceType, 'arxiv');
    // 回到上一页
    expect(find.text('打开'), findsOneWidget);
  });
}
