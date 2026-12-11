import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

import 'rate_limiter.dart';

/// 带限流与退避的 HTTP 客户端。每个来源一个实例。
class SourceHttpClient {
  SourceHttpClient({
    required this.baseUrl,
    required this.policy,
    Map<String, String>? defaultHeaders,
    String? userAgent,
  }) {
    _dio = Dio(BaseOptions(
      baseUrl: baseUrl,
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 40),
      sendTimeout: const Duration(seconds: 20),
      responseType: ResponseType.json,
      headers: {
        'User-Agent': userAgent ?? 'PaperReader/1.0 (Flutter; course project)',
        ...?defaultHeaders,
      },
      validateStatus: (status) => status != null && status >= 200 && status < 300,
    ));
    _dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient();
        // 单连接：满足 arXiv 的串行要求，也避免瞬时并发触发限流。
        client.maxConnectionsPerHost = policy.maxConnections;
        client.connectionTimeout = const Duration(seconds: 20);
        client.idleTimeout = const Duration(seconds: 15);
        return client;
      },
    );
    _limiter = RateLimiter(policy.minInterval);
  }

  final String baseUrl;
  final RateLimitPolicy policy;
  late final Dio _dio;
  late final RateLimiter _limiter;

  Dio get raw => _dio;

  void close() => _dio.close(force: true);

  Future<Response<dynamic>> get(
    String path, {
    Map<String, dynamic>? query,
    Map<String, String>? headers,
    ResponseType? responseType,
  }) async {
    for (var attempt = 0; attempt <= policy.maxRetries; attempt++) {
      try {
        return await _limiter.run(
          () => _dio.get<dynamic>(
            path,
            queryParameters: query,
            options: Options(
              headers: headers,
              responseType: responseType,
            ),
          ),
        );
      } on DioException catch (e) {
        final status = e.response?.statusCode;
        final retryable = _isRetryable(e, status);
        if (!retryable || attempt == policy.maxRetries) {
          throw SourceHttpException.fromDio(e);
        }
        if (status == 429) {
          // 429 是唯一能拿到服务端明确等待时间的信号，必须遵守。
          final wait = parseRetryAfter(e.response?.headers.value('retry-after'));
          _limiter.penalize(wait);
          await Future<void>.delayed(wait);
        } else {
          await Future<void>.delayed(backoffDelay(attempt));
        }
      }
    }
    throw SourceHttpException('请求失败：重试次数已用尽');
  }

  bool _isRetryable(DioException e, int? status) {
    if (status != null && (status == 429 || status >= 500)) return true;
    return e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.receiveTimeout ||
        e.type == DioExceptionType.sendTimeout ||
        e.type == DioExceptionType.connectionError;
  }
}

class SourceHttpException implements Exception {
  SourceHttpException(this.message, {this.statusCode, this.uri});

  factory SourceHttpException.fromDio(DioException e) {
    final status = e.response?.statusCode;
    final uri = e.requestOptions.uri.toString();
    final message = switch (status) {
      400 => '请求参数被拒绝',
      401 => '凭证无效或已撤销',
      403 => '无权访问该资源',
      404 => '资源不存在',
      429 => '触发限流，重试后仍失败',
      null => '网络不可达',
      _ when status >= 500 => '服务端错误（$status）',
      _ => '请求失败（$status）',
    };
    return SourceHttpException(message, statusCode: status, uri: uri);
  }

  final String message;
  final int? statusCode;
  final String? uri;

  bool get isAuthError => statusCode == 401 || statusCode == 403;
  bool get isNotFound => statusCode == 404;

  @override
  String toString() => message;
}
