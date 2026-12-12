import 'dart:async';

/// 每个来源的限流参数。适配器只声明参数，节流由管道统一执行。
class RateLimitPolicy {
  const RateLimitPolicy({
    required this.minInterval,
    this.maxRetries = 3,
    this.maxConnections = 1,
  });

  final Duration minInterval;
  final int maxRetries;

  /// arXiv 官方要求单连接；其余来源也保持串行，成本可接受且行为可预测。
  final int maxConnections;

  /// arXiv API 用户手册：每 3 秒不超过 1 次请求，且使用单连接。
  static const arxiv =
      RateLimitPolicy(minInterval: Duration(seconds: 3), maxRetries: 2);

  /// CrossRef / DOI 无硬限流，但连续请求应节流。
  static const doi =
      RateLimitPolicy(minInterval: Duration(milliseconds: 350), maxRetries: 3);

  /// OpenAlex 官方建议礼貌池（带 mailto）可到 10 次/秒；这里保守到 5 次/秒，
  /// 翻页/连续检索也不会触发限流。
  static const openAlex =
      RateLimitPolicy(minInterval: Duration(milliseconds: 200), maxRetries: 3, maxConnections: 2);
}

/// 串行化的最小间隔节流器。
///
/// 所有请求排队执行，保证任意两次请求之间至少间隔 [minInterval]。
class RateLimiter {
  RateLimiter(this.minInterval);

  final Duration minInterval;
  Future<void> _tail = Future.value();
  DateTime? _last;
  Duration _penalty = Duration.zero;

  /// 收到 429 / Retry-After 后追加的额外等待，只影响下一次请求。
  void penalize(Duration extra) {
    if (extra > _penalty) _penalty = extra;
  }

  Future<T> run<T>(Future<T> Function() action) {
    final completer = Completer<void>();
    final previous = _tail;
    _tail = completer.future;

    return previous.then((_) async {
      try {
        final extra = _penalty;
        _penalty = Duration.zero;
        final wait = _remainingDelay() + extra;
        if (wait > Duration.zero) {
          await Future<void>.delayed(wait);
        }
        return await action();
      } finally {
        _last = DateTime.now();
        if (!completer.isCompleted) completer.complete();
      }
    });
  }

  Duration _remainingDelay() {
    final last = _last;
    if (last == null) return Duration.zero;
    final elapsed = DateTime.now().difference(last);
    final remaining = minInterval - elapsed;
    return remaining.isNegative ? Duration.zero : remaining;
  }
}

/// 解析 `Retry-After`：支持秒数与 HTTP 日期两种格式。
Duration parseRetryAfter(String? header, {Duration fallback = const Duration(seconds: 5)}) {
  if (header == null || header.trim().isEmpty) return fallback;
  final seconds = int.tryParse(header.trim());
  if (seconds != null) return Duration(seconds: seconds.clamp(0, 600));
  try {
    final date = DateTime.parse(header);
    final delta = date.difference(DateTime.now());
    return delta.isNegative ? Duration.zero : delta;
  } catch (_) {
    return fallback;
  }
}

/// 指数退避 + 抖动，避免多客户端同时重试形成尖峰。
Duration backoffDelay(int attempt, {Duration base = const Duration(seconds: 1)}) {
  final exponential = base * (1 << attempt.clamp(0, 6));
  final jitterMs = (exponential.inMilliseconds * 0.2).round();
  return exponential + Duration(milliseconds: jitterMs);
}
