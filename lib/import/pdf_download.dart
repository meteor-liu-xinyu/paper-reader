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
/// 硬约束：
/// - 只接受以 `%PDF-` 开头的响应。出版商常把失效链接 302 到 HTML 落地页，
///   200 + text/html 若不拦就会存进去一个打不开的"PDF"。
/// - 有体积上限，防止被重定向到大文件把手机存储写满。
/// - Content-Length 与实际写入不一致、或以 `%%EOF` 结尾的尾部缺失时，
///   按截断处理：删临时文件并判失败，不把半份 PDF 当成功入库。
/// - 连接重置/超时/5xx 退避重试 1–2 次；4xx 是确定性的（无权限/失效），不重试。
/// - 按域名节流：arXiv 官方要求 3 秒一次，其余 0.6 秒。
class PdfDownloader implements PdfFetcher {
  PdfDownloader({
    required this.store,
    this.inspector = const PdfInspector(),
    Dio? dio,
    this.maxRetries = 2,
    this.retryBaseDelay = const Duration(seconds: 1),
  }) : _dio = dio ?? _createDio();

  final FileStore store;
  final PdfInspector inspector;
  final Dio _dio;

  /// 瞬时失败（连接重置/超时/5xx）的最大重试次数，不含首次请求。
  final int maxRetries;

  /// 指数退避的基准间隔；测试里调小以免拖慢用例。
  final Duration retryBaseDelay;

  /// 单篇上限。arXiv 上的综述 PDF 通常 < 30 MB，120 MB 足够宽松。
  static const int maxBytes = 120 * 1024 * 1024;

  /// 尾部校验窗口：PDF 规范要求 `%%EOF` 出现在文件末尾附近，
  /// 读最后 2KB 足够覆盖合法的尾随空白。
  static const int trailerWindow = 2 * 1024;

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

    final limiter = _limiterFor(uri.host);
    String? lastError;
    // 每次尝试都重新进限流槽：限流器按"上一次请求结束"计时，而退避是额外
    // 的等待，两者叠加最多是 max(退避, 来源最小间隔)，不会重复等两轮。
    for (var attempt = 0; attempt <= maxRetries; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(
          backoffDelay(attempt - 1, base: retryBaseDelay),
        );
      }
      try {
        return await limiter.run(
          () => _downloadOnce(uri, url, headers: headers, name: name),
        );
      } on _TransientFailure catch (e) {
        // 连接重置/超时/5xx：换一次重试，仍失败则把最后一次原因交给用户。
        lastError = e.message;
      }
    }
    return PdfDownloadResult.failed(lastError ?? '下载失败');
  }

  /// 单次尝试：下载 → 完整性校验 → 落库。瞬时失败以 [_TransientFailure]
  /// 抛出，由 [fetch] 决定是否重试；确定性失败直接返回带原因的结果。
  Future<PdfDownloadResult> _downloadOnce(
    Uri uri,
    String url, {
    Map<String, String>? headers,
    String? name,
  }) async {
    File? temp;
    try {
      final response = await _dio.get<ResponseBody>(
        url,
        options: Options(
          responseType: ResponseType.stream,
          headers: headers,
          receiveTimeout: const Duration(seconds: 90),
        ),
      );

      final body = response.data;
      if (body == null) return const PdfDownloadResult.failed('响应为空');

      final declared = int.tryParse(
          response.headers.value(Headers.contentLengthHeader) ?? '');
      if (declared != null && declared > maxBytes) {
        return PdfDownloadResult.failed('文件过大（${_mb(declared)}）');
      }
      // 压缩传输时 Content-Length 是压缩后的大小，和落盘字节数不可比。
      final encoding =
          response.headers.value(Headers.contentEncodingHeader);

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

      if (declared != null && declared >= 0 && encoding == null &&
          written != declared) {
        // 连接中途断了也可能"正常"结束：字节数对不上就不算完整。
        return PdfDownloadResult.failed(
            '下载不完整（收到 $written / 声明 $declared 字节）');
      }
      if (written == 0) {
        return const PdfDownloadResult.failed('下载到的文件为空');
      }
      if (!looksLikePdf(head)) {
        return const PdfDownloadResult.failed(
            '返回的不是 PDF（多为订阅期刊，或链接已失效）');
      }
      if (!await _hasPdfTrailer(temp, written)) {
        return const PdfDownloadResult.failed(
            'PDF 不完整（文件尾缺少 %%EOF，下载可能被截断）');
      }

      final stored = await store.ingest(temp);

      int? pageCount;
      try {
        final inspection =
            await inspector.inspect(store.absolutePath(stored.relPath));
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
    } catch (e) {
      final message = e is DioException ? _message(e) : '下载失败：$e';
      if (_isRetryable(e)) throw _TransientFailure(message);
      return PdfDownloadResult.failed(message);
    } finally {
      // 成功时文件已 ingest（复制进仓库），临时文件同样要删。
      await _deleteQuietly(temp);
    }
  }

  /// 读文件最后 2KB 找 `%%EOF`：Content-Length 缺失时（chunked）的兜底。
  Future<bool> _hasPdfTrailer(File file, int size) async {
    final window = size < trailerWindow ? size : trailerWindow;
    if (window <= 0) return false;
    final raf = await file.open();
    try {
      await raf.setPosition(size - window);
      return containsPdfEof(await raf.read(window));
    } finally {
      await raf.close();
    }
  }

  /// 连接重置 / 超时 / 5xx 才值得重试；4xx 是确定性的，重试只会浪费时间。
  static bool _isRetryable(Object error) {
    if (error is _TooLarge) return false;
    if (error is SocketException || error is HttpException) return true;
    if (error is DioException) {
      final status = error.response?.statusCode;
      if (status != null) return status >= 500;
      return switch (error.type) {
        DioExceptionType.connectionTimeout ||
        DioExceptionType.receiveTimeout ||
        DioExceptionType.connectionError =>
          true,
        DioExceptionType.unknown =>
          error.error is SocketException || error.error is HttpException,
        _ => false,
      };
    }
    return false;
  }

  static Future<void> _deleteQuietly(File? file) async {
    if (file == null) return;
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 清理失败不影响结果，孤儿清理会兜住。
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

/// 一次下载因瞬时网络问题（连接重置/超时/5xx）失败，
/// 由 [PdfDownloader.fetch] 决定是否退避重试。
class _TransientFailure implements Exception {
  const _TransientFailure(this.message);
  final String message;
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

/// 尾部窗口里是否出现 `%%EOF`。
///
/// 这是完整性兜底：有的服务器丢 `Content-Length`（chunked）且中途断连时
/// 字节数看起来正常，但文件已经被截断，只有文件尾标记能发现。
bool containsPdfEof(List<int> tail) {
  const marker = [0x25, 0x25, 0x45, 0x4F, 0x46]; // %%EOF
  for (var i = tail.length - marker.length; i >= 0; i--) {
    var matched = true;
    for (var j = 0; j < marker.length; j++) {
      if (tail[i + j] != marker[j]) {
        matched = false;
        break;
      }
    }
    if (matched) return true;
  }
  return false;
}

/// 供测试与诊断：把前若干字节转成可读前缀。
String pdfHeadPreview(Uint8List head) =>
    String.fromCharCodes(head.take(16).map((b) => b >= 32 && b < 127 ? b : 46));
