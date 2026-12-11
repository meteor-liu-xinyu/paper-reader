import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/import/rate_limiter.dart';

void main() {
  group('RateLimiter', () {
    test('请求按提交顺序串行执行', () async {
      final limiter = RateLimiter(const Duration(milliseconds: 5));
      final order = <int>[];
      await Future.wait([
        for (var i = 0; i < 5; i++)
          limiter.run(() async {
            order.add(i);
            return i;
          }),
      ]);
      expect(order, [0, 1, 2, 3, 4]);
    });

    test('相邻请求之间满足最小间隔', () async {
      final limiter = RateLimiter(const Duration(milliseconds: 40));
      final stopwatch = Stopwatch()..start();
      for (var i = 0; i < 3; i++) {
        await limiter.run(() async => i);
      }
      stopwatch.stop();
      // 首次不等待，其后两次各等 40ms
      expect(stopwatch.elapsedMilliseconds, greaterThanOrEqualTo(70));
    });

    test('单次失败不会阻塞后续请求', () async {
      final limiter = RateLimiter(const Duration(milliseconds: 1));
      await expectLater(
        limiter.run(() async => throw StateError('boom')),
        throwsA(isA<StateError>()),
      );
      expect(await limiter.run(() async => 42), 42);
    });

    test('penalize 会对下一次请求追加等待', () async {
      final limiter = RateLimiter(Duration.zero);
      await limiter.run(() async => 0);
      limiter.penalize(const Duration(milliseconds: 60));
      final stopwatch = Stopwatch()..start();
      await limiter.run(() async => 1);
      stopwatch.stop();
      expect(stopwatch.elapsedMilliseconds, greaterThanOrEqualTo(50));
    });
  });

  group('Retry-After 与退避', () {
    test('解析秒数', () {
      expect(parseRetryAfter('7'), const Duration(seconds: 7));
    });

    test('异常输入回落到默认值', () {
      expect(parseRetryAfter(null), const Duration(seconds: 5));
      expect(parseRetryAfter('not-a-number'), const Duration(seconds: 5));
    });

    test('上限被夹住，避免服务端返回超长等待', () {
      expect(parseRetryAfter('99999'), const Duration(seconds: 600));
    });

    test('指数退避随重试次数增大', () {
      final d0 = backoffDelay(0);
      final d2 = backoffDelay(2);
      final d5 = backoffDelay(5);
      expect(d2, greaterThan(d0));
      expect(d5, greaterThan(d2));
    });
  });
}
