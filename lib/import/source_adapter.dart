import 'import_record.dart';
import 'rate_limiter.dart';

/// 来源适配器契约。
///
/// 适配器只做两件事：取数、字段映射。去重、事务、统计、规范化
/// 全部在 [ImportPipeline] 内实现一次 —— 这是"新增来源 = 一个适配器"的前提。
abstract class SourceAdapter {
  String get sourceType;

  RateLimitPolicy get rateLimit;

  Stream<ImportRecord> fetch();

  Future<void> dispose() async {}
}

/// 条目标识类型归一：把各来源的细分类型收敛到界面上可展示的少数几种。
String mapItemType(String? raw) {
  final v = (raw ?? '').toLowerCase();
  if (v.contains('journal') || v == 'article') return 'article';
  if (v.contains('book') && !v.contains('section')) return 'book';
  if (v.contains('proceed') || v.contains('conference')) return 'proceedings';
  if (v.contains('thesis') || v.contains('dissertation')) return 'thesis';
  if (v.contains('preprint') || v.contains('posted-content')) return 'preprint';
  if (v.contains('report')) return 'report';
  return 'other';
}

/// 去掉 JATS/HTML 标签并还原常见实体。CrossRef 的 abstract 是 JATS XML。
String stripMarkup(String? raw) {
  if (raw == null || raw.isEmpty) return '';
  var v = raw.replaceAll(RegExp(r'<[^>]*>'), ' ');
  v = v
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&nbsp;', ' ');
  return v.replaceAll(RegExp(r'\s+'), ' ').trim();
}

/// 从各种日期形态里取四位年份。
int? parseYear(dynamic value) {
  if (value == null) return null;
  if (value is int) return value >= 1800 && value <= 2100 ? value : null;
  if (value is List) {
    for (final item in value) {
      final y = parseYear(item);
      if (y != null) return y;
    }
    return null;
  }
  if (value is Map) {
    for (final key in const ['date-parts', 'date_parts', 'timestamp']) {
      if (value.containsKey(key)) {
        final y = parseYear(value[key]);
        if (y != null) return y;
      }
    }
    return null;
  }
  final text = value.toString();
  final match = RegExp(r'(1[89]\d{2}|20\d{2}|21\d{2})').firstMatch(text);
  if (match == null) return null;
  final year = int.tryParse(match.group(1)!);
  if (year == null || year < 1800 || year > 2100) return null;
  return year;
}

String? firstNonEmpty(Iterable<String?> values) {
  for (final v in values) {
    if (v != null && v.trim().isNotEmpty) return v.trim();
  }
  return null;
}

/// CrossRef / CSL-JSON 的 author 数组 → 作者全名列表（保留原始形态，不拆分）。
List<String> parseAuthorList(dynamic authors) {
  if (authors is! List) return const [];
  final names = <String>[];
  for (final a in authors) {
    if (a is! Map) continue;
    final literal = a['literal'] ?? a['name'];
    if (literal is String && literal.trim().isNotEmpty) {
      names.add(literal.trim());
      continue;
    }
    final given = (a['given'] ?? a['firstName'] ?? '').toString().trim();
    final family = (a['family'] ?? a['lastName'] ?? '').toString().trim();
    final full = [given, family].where((s) => s.isNotEmpty).join(' ').trim();
    if (full.isNotEmpty) names.add(full);
  }
  return names;
}
