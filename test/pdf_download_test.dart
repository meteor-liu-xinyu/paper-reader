import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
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

/// 按脚本返回响应（或抛网络异常）的适配器：用于精确构造 Content-Length
/// 不符、截断、5xx/连接重置等确定性场景，不依赖真实 HTTP 实现的细节。
class _StubAdapter implements HttpClientAdapter {
  _StubAdapter(this._respond);

  final Future<ResponseBody> Function(RequestOptions options) _respond;
  int calls = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    calls++;
    return _respond(options);
  }

  @override
  void close({bool force = false}) {}
}

/// 最小但完整的 PDF：`%PDF-` 开头、`%%EOF` 结尾（尾部校验要求）。
List<int> pdfBytes({String version = '1.4', int padding = 512}) => [
      ...'%PDF-$version\n'.codeUnits,
      ...List.filled(padding, 0x20),
      ...'\n%%EOF\n'.codeUnits,
    ];

List<File> tempLeftovers(Directory root) {
  final tmp = Directory('${root.path}/tmp');
  if (!tmp.existsSync()) return const [];
  return tmp.listSync().whereType<File>().toList();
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

  PdfDownloader stubDownloader(_StubAdapter adapter, {int maxRetries = 0}) {
    final dio = Dio(BaseOptions(
      validateStatus: (status) => status != null && status >= 200 && status < 300,
    ));
    dio.httpClientAdapter = adapter;
    final stub = PdfDownloader(
      store: store,
      inspector: const _FakeInspector(),
      dio: dio,
      maxRetries: maxRetries,
      retryBaseDelay: const Duration(milliseconds: 1),
    );
    addTearDown(stub.close);
    return stub;
  }

  test('下载合法 PDF：落盘、去重命名、带回页数', () async {
    final bytes = pdfBytes();
    serve('/paper.pdf', bytes, type: 'application/pdf');

    final result = await downloader.fetch(url('/paper.pdf'), name: 'Paper E');

    expect(result.error, isNull);
    final seed = result.seed!;
    expect(seed.byteSize, bytes.length);
    expect(seed.pageCount, 3);
    expect(seed.originalName, 'Paper E.pdf');
    expect(await store.exists(seed.relPath), isTrue);

    // 临时文件不应残留
    expect(tempLeftovers(root), isEmpty);
  });

  test('返回 HTML 落地页时拒绝入库', () async {
    serve('/landing.pdf', '<!DOCTYPE html><html></html>'.codeUnits,
        type: 'text/html');

    final result = await downloader.fetch(url('/landing.pdf'));

    expect(result.ok, isFalse);
    expect(result.error, contains('不是 PDF'));
    expect(await store.findOrphans(const {}), isEmpty);
    expect(tempLeftovers(root), isEmpty);
  });

  test('404 时给出可读原因', () async {
    serve('/gone.pdf', const [], status: 404);

    final result = await downloader.fetch(url('/gone.pdf'));

    expect(result.ok, isFalse);
    expect(result.error, contains('404'));
  });

  test('文件名会清掉路径分隔符等危险字符', () async {
    final bytes = pdfBytes(version: '1.5', padding: 1);
    serve('/x.pdf', bytes);

    final result = await downloader.fetch(url('/x.pdf'), name: 'a/b:c*d');
    expect(result.seed!.originalName, 'a_b_c_d.pdf');
  });

  test('%%EOF 尾部识别', () {
    expect(containsPdfEof('%PDF-1.7\n...\n%%EOF\n'.codeUnits), isTrue);
    expect(containsPdfEof('%PDF-1.7\n...'.codeUnits), isFalse);
    expect(containsPdfEof(const []), isFalse);
  });

  group('完整性校验与瞬时失败重试', () {
    test('Content-Length 与实际写入不一致：判失败并清理临时文件', () async {
      final bytes = pdfBytes();
      final adapter = _StubAdapter((_) async => ResponseBody.fromBytes(
            bytes,
            200,
            headers: {
              Headers.contentLengthHeader: ['${bytes.length + 64}'],
            },
          ));
      final dl = stubDownloader(adapter);

      final result = await dl.fetch('https://example.org/half.pdf');

      expect(result.ok, isFalse);
      expect(result.error, contains('不完整'));
      expect(adapter.calls, 1);
      expect(await store.findOrphans(const {}), isEmpty);
      expect(tempLeftovers(root), isEmpty);
    });

    test('缺少 %%EOF 的文件尾：按截断拒绝，不入库', () async {
      final truncated = [
        ...'%PDF-1.7\n'.codeUnits,
        ...List.filled(512, 0x20),
      ];
      final adapter = _StubAdapter((_) async => ResponseBody.fromBytes(
            truncated,
            200,
            headers: {
              Headers.contentLengthHeader: ['${truncated.length}'],
            },
          ));
      final dl = stubDownloader(adapter);

      final result = await dl.fetch('https://example.org/truncated.pdf');

      expect(result.ok, isFalse);
      expect(result.error, contains('%%EOF'));
      expect(adapter.calls, 1);
      expect(await store.findOrphans(const {}), isEmpty);
      expect(tempLeftovers(root), isEmpty);
    });

    test('5xx：退避后重试，第二次成功', () async {
      final bytes = pdfBytes();
      late final _StubAdapter adapter;
      adapter = _StubAdapter((_) async {
        if (adapter.calls == 1) {
          return ResponseBody.fromBytes('upstream error'.codeUnits, 503);
        }
        return ResponseBody.fromBytes(bytes, 200);
      });
      final dl = stubDownloader(adapter, maxRetries: 1);

      final result = await dl.fetch('https://example.org/flaky.pdf');

      expect(result.ok, isTrue, reason: result.error);
      expect(adapter.calls, 2);
      expect(result.seed!.byteSize, bytes.length);
    });

    test('连接重置：退避后重试一次', () async {
      final bytes = pdfBytes();
      late final _StubAdapter adapter;
      adapter = _StubAdapter((_) async {
        if (adapter.calls == 1) {
          throw const SocketException('connection reset by peer');
        }
        return ResponseBody.fromBytes(bytes, 200);
      });
      final dl = stubDownloader(adapter, maxRetries: 1);

      final result = await dl.fetch('https://example.org/reset.pdf');

      expect(result.ok, isTrue, reason: result.error);
      expect(adapter.calls, 2);
    });

    test('4xx 是确定性失败：不重试', () async {
      final adapter = _StubAdapter(
        (_) async => ResponseBody.fromBytes('<html>'.codeUnits, 403),
      );
      final dl = stubDownloader(adapter, maxRetries: 2);

      final result = await dl.fetch('https://example.org/denied.pdf');

      expect(result.ok, isFalse);
      expect(result.error, contains('无权限'));
      expect(adapter.calls, 1);
    });
  });
}
