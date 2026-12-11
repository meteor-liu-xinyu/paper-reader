import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/data/file_store.dart';
import 'package:paper_reader/import/pdf_download.dart';
import 'package:paper_reader/import/pdf_inspector.dart';

/// 测试里不开 pdfium：只验证页数透传，不真的解析 PDF。
class _FakeInspector extends PdfInspector {
  const _FakeInspector();

  @override
  Future<PdfInspection> inspect(String absolutePath) async =>
      const PdfInspection(pageCount: 3);
}

void main() {
  late HttpServer server;
  late Directory root;
  late FileStore store;
  late PdfDownloader downloader;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    root = await Directory.systemTemp.createTemp('pdfdl_test_');
    store = FileStore(root);
    downloader = PdfDownloader(store: store, inspector: const _FakeInspector());
  });

  tearDown(() async {
    downloader.close();
    await server.close(force: true);
    if (await root.exists()) await root.delete(recursive: true);
  });

  String url(String path) => 'http://127.0.0.1:${server.port}$path';

  void serve(String path, List<int> body, {int status = 200, String? type}) {
    server.listen((request) async {
      if (request.uri.path != path) {
        request.response.statusCode = 404;
        await request.response.close();
        return;
      }
      request.response.statusCode = status;
      if (type != null) request.response.headers.contentType = ContentType.parse(type);
      request.response.add(body);
      await request.response.close();
    });
  }

  test('下载合法 PDF：落盘、去重命名、带回页数', () async {
    final bytes = <int>[...'%PDF-1.4\n'.codeUnits, ...List.filled(512, 0x20)];
    serve('/paper.pdf', bytes, type: 'application/pdf');

    final result = await downloader.fetch(url('/paper.pdf'), name: 'Paper E');

    expect(result.error, isNull);
    final seed = result.seed!;
    expect(seed.byteSize, bytes.length);
    expect(seed.pageCount, 3);
    expect(seed.originalName, 'Paper E.pdf');
    expect(await store.exists(seed.relPath), isTrue);

    // 临时文件不应残留
    final tmp = Directory('${root.path}/tmp');
    final leftovers = tmp.existsSync()
        ? tmp.listSync().whereType<File>().toList()
        : const <File>[];
    expect(leftovers, isEmpty);
  });

  test('返回 HTML 落地页时拒绝入库', () async {
    serve('/landing.pdf', '<!DOCTYPE html><html></html>'.codeUnits,
        type: 'text/html');

    final result = await downloader.fetch(url('/landing.pdf'));

    expect(result.ok, isFalse);
    expect(result.error, contains('不是 PDF'));
    expect(await store.findOrphans(const {}), isEmpty);
  });

  test('404 时给出可读原因', () async {
    serve('/gone.pdf', const [], status: 404);

    final result = await downloader.fetch(url('/gone.pdf'));

    expect(result.ok, isFalse);
    expect(result.error, contains('404'));
  });

  test('文件名会清掉路径分隔符等危险字符', () async {
    final bytes = <int>[...'%PDF-1.5\n'.codeUnits, 0x20];
    serve('/x.pdf', bytes);

    final result = await downloader.fetch(url('/x.pdf'), name: 'a/b:c*d');
    expect(result.seed!.originalName, 'a_b_c_d.pdf');
  });
}
