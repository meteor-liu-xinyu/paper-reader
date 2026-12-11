import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../data/file_store.dart';
import 'import_record.dart';
import 'pdf_inspector.dart';
import 'rate_limiter.dart';

/// 一次全文下载的结果：要么拿到可登记的附件种子，要么拿到人话的失败原因。
class PdfDownloadResult {
  const PdfDownloadResult.attached(AttachmentSeed this.seed) : error = null;
  const PdfDownloadResult.failed(String this.error) : seed = null;

  final AttachmentSeed? seed;
  final String? error;

  bool get ok => seed != null;
}

/// 管道依赖的最小下载能力。抽成接口是为了在测试里注入假实现，
/// 不把网络和文件系统拖进单测。
abstract class PdfFetcher {
  Future<PdfDownloadResult> fetch(
    String url, {
    Map<String, String>? headers,
    String? name,
  });
}

/// 把在线全文下载到本地仓库。
///
/// 三条硬约束：
/// - 只接受以 `%PDF-` 开头的响应。出版商常把失效链接 302 到 HTML 落地页，
///   200 + text/html 若不拦就会存进去一个打不开的"PDF"。
/// - 有体积上限，防止被重定向到大文件把手机存储写满。
/// - 按域名节流：arXiv 官方要求 3 秒一次，其余 0.6 秒。
class PdfDownloader implements PdfFetcher {
  PdfDownloader({
    required this.store,
    this.inspector = const PdfInspector(),
    Dio? dio,
  }) : _dio = dio ?? _createDio();

  final FileStore store;
  final PdfInspector inspector;
  final Dio _dio;

  /// 单篇上限。arXiv 上的综述 PDF 通常 < 30 MB，120 MB 足够宽松。
  static const int maxBytes = 120 * 1024 * 1024;

  final Map<String, RateLimiter> _limiters = {};

  static Dio _createDio() {
    return Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 90),
      // 不预设 responseType：这里按字节流读，避免把大文件整个读进内存。
      headers: {
        'User-Agent': 'PaperReader/1.0 (Flutter; course project)',
      },
      followRedirects: true,
      maxRedirects: 6,
      validateStatus: (status) => status != null && status >= 200 && status < 300,
    ));
  }

  RateLimiter _limiterFor(String host) {
    return _limiters.putIfAbsent(
      host,
      () => RateLimiter(
        host.endsWith('arxiv.org')
            ? const Duration(seconds: 3)
            : const Duration(milliseconds: 600),
      ),
    );
  }

  void close() => _dio.close(force: true);

  @override
  Future<PdfDownloadResult> fetch(
    String url, {
    Map<String, String>? headers,
    String? name,
  }) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
      return const PdfDownloadResult.failed('全文地址非法');
    }

    File? temp;
    try {
      final response = await _limiterFor(uri.host).run(
        () => _dio.get<ResponseBody>(
          url,
          options: Options(
            responseType: ResponseType.stream,
            headers: headers,
            receiveTimeout: const Duration(seconds: 90),
          ),
        ),
      );

      final body = response.data;
      if (body == null) return const PdfDownloadResult.failed('响应为空');

      final declared = int.tryParse(
          response.headers.value(Headers.contentLengthHeader) ?? '');
      if (declared != null && declared > maxBytes) {
        return PdfDownloadResult.failed('文件过大（${_mb(declared)}）');
      }

      temp = File(p.join(store.root.path, 'tmp',
          'dl-${DateTime.now().microsecondsSinceEpoch}-$pid.pdf'));
      await temp.parent.create(recursive: true);

      final head = <int>[];
      var written = 0;
      final sink = temp.openWrite();
      try {
        await for (final chunk in body.stream) {
          written += chunk.length;
          if (written > maxBytes) {
            throw const _TooLarge();
          }
          if (head.length < 5) {
            head.addAll(chunk.take(5 - head.length));
          }
          sink.add(chunk);
        }
        await sink.flush();
        await sink.close();
      } catch (_) {
        await sink.close().catchError((_) {});
        rethrow;
      }

      if (!looksLikePdf(head)) {
        return const PdfDownloadResult.failed(
            '返回的不是 PDF（多为订阅期刊，或链接已失效）');
      }
      if (written == 0) {
        return const PdfDownloadResult.failed('下载到的文件为空');
      }

      final stored = await store.ingest(temp);

      int? pageCount;
      try {
        final inspection = await inspector.inspect(store.absolutePath(stored.relPath));
        pageCount = inspection.pageCount;
      } catch (_) {
        // 页数只用于列表展示，取不到不影响文件可用。
      }

      return PdfDownloadResult.attached(AttachmentSeed(
        relPath: stored.relPath,
        sha256: stored.sha256,
        byteSize: stored.byteSize,
        originalName: _safeName(name, uri),
        pageCount: pageCount,
      ));
    } on _TooLarge {
      return PdfDownloadResult.failed('文件过大（超过 ${_mb(maxBytes)}）');
    } on DioException catch (e) {
      return PdfDownloadResult.failed(_message(e));
    } catch (e) {
      return PdfDownloadResult.failed('下载失败：$e');
    } finally {
      if (temp != null && await temp.exists()) {
        try {
          await temp.delete();
        } catch (_) {
          // 临时文件清理失败不影响结果，孤儿清理会兜住。
        }
      }
    }
  }

  static String _mb(int bytes) =>
      '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  static String _message(DioException e) {
    final status = e.response?.statusCode;
    if (status == 401 || status == 403) return '无权限下载（需要机构订阅或有效凭证）';
    if (status == 404) return '全文链接已失效（404）';
    if (status == 429) return '被来源限流，请稍后重试';
    if (status != null) return '下载失败（HTTP $status）';
    return switch (e.type) {
      DioExceptionType.connectionTimeout => '连接超时',
      DioExceptionType.receiveTimeout => '接收超时',
      DioExceptionType.connectionError => '网络不可达',
      _ => '下载失败：${e.message ?? e.type.name}',
    };
  }

  static String _safeName(String? name, Uri uri) {
    var base = (name?.trim().isNotEmpty ?? false)
        ? name!.trim()
        : (uri.pathSegments.isEmpty ? 'paper' : uri.pathSegments.last);
    base = base.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), '_');
    if (base.toLowerCase().endsWith('.pdf')) {
      base = base.substring(0, base.length - 4);
    }
    if (base.isEmpty) base = 'paper';
    if (base.length > 80) base = base.substring(0, 80);
    return '$base.pdf';
  }
}

class _TooLarge implements Exception {
  const _TooLarge();
}

/// 只认 `%PDF-` 魔数（PDF 规范要求文件从此处开始）。
bool looksLikePdf(List<int> head) {
  const magic = [0x25, 0x50, 0x44, 0x46, 0x2D]; // %PDF-
  if (head.length < magic.length) return false;
  for (var i = 0; i < magic.length; i++) {
    if (head[i] != magic[i]) return false;
  }
  return true;
}

/// 供测试与诊断：把前若干字节转成可读前缀。
String pdfHeadPreview(Uint8List head) =>
    String.fromCharCodes(head.take(16).map((b) => b >= 32 && b < 127 ? b : 46));
