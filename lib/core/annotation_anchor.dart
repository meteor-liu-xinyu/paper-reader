import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// 标注锚点的稳定指纹。
///
/// 组成：页码 + 空白折叠后的引文 + 四舍五入到 0.1pt 的矩形。
/// 矩形保留 0.1pt 精度：用户重复选择同一句时坐标会有亚像素差异，
/// 但同一句话的两次选择仍应落在同一网格上。
String annotationAnchorHash({
  required int page,
  required String quote,
  required List<List<double>> rects,
}) {
  final normalizedQuote = quote.replaceAll(RegExp(r'\s+'), ' ').trim();
  final rectKey = rects
      .map((r) => r.map((v) => (v * 10).round() / 10).join(','))
      .join(';');
  final payload = '$page|$normalizedQuote|$rectKey';
  return sha256.convert(utf8.encode(payload)).toString();
}

final _random = Random.secure();

/// 客户端生成的幂等键。同步层重试同一条变更时会带同一个值。
String newClientUuid() {
  final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
  // RFC 4122 v4 形态，便于日志里一眼认出来。
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}
