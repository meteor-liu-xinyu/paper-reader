import 'import_record.dart';

/// 在线检索的来源。
enum SearchSourceKind {
  openAlex('openalex', 'OpenAlex', '全学科，含被引数与开放全文直链'),
  arxiv('arxiv', 'arXiv', '预印本，全文永远公开');

  const SearchSourceKind(this.sourceType, this.label, this.hint);

  /// 写库时记录的来源类型（与历史 import_runs.source_type 保持一致）。
  final String sourceType;
  final String label;
  final String hint;
}

/// 排序方式。arXiv 没有引用数，选 cited 时由来源自己退回相关度。
enum SearchSort {
  relevance('相关度'),
  cited('被引最多'),
  newest('最新发表');

  const SearchSort(this.label);

  final String label;
}

/// 检索过滤条件（两个来源都尽量映射到服务端参数）。
class SearchFilters {
  const SearchFilters({
    this.yearFrom,
    this.yearTo,
    this.onlyOpenAccess = false,
  });

  final int? yearFrom;
  final int? yearTo;
  final bool onlyOpenAccess;

  bool get isEmpty => yearFrom == null && yearTo == null && !onlyOpenAccess;

  SearchFilters copyWith({
    int? yearFrom,
    int? yearTo,
    bool? onlyOpenAccess,
    bool clearYears = false,
  }) =>
      SearchFilters(
        yearFrom: clearYears ? null : (yearFrom ?? this.yearFrom),
        yearTo: clearYears ? null : (yearTo ?? this.yearTo),
        onlyOpenAccess: onlyOpenAccess ?? this.onlyOpenAccess,
      );

  String get label {
    final parts = <String>[];
    if (yearFrom != null || yearTo != null) {
      parts.add('年份 ${yearFrom ?? ''}–${yearTo ?? ''}');
    }
    if (onlyOpenAccess) parts.add('仅开放全文');
    return parts.isEmpty ? '无筛选' : parts.join(' · ');
  }
}

/// 一次检索请求（页码从 0 开始）。
class SearchRequest {
  const SearchRequest({
    required this.query,
    required this.filters,
    required this.sort,
    required this.page,
    this.pageSize = 20,
  });

  final String query;
  final SearchFilters filters;
  final SearchSort sort;
  final int page;
  final int pageSize;
}

/// 一页检索结果。
class SearchPageResult {
  const SearchPageResult({
    required this.records,
    this.total,
    required this.hasMore,
  });

  final List<ImportRecord> records;
  final int? total;
  final bool hasMore;

  static const empty = SearchPageResult(records: [], hasMore: false);
}

/// 解析后的检索式。
///
/// 支持：
/// - `title:"attention is all you need"` / `title:diffusion`
/// - `author:lecun` / `author:"yann lecun"`
/// - `year:2020` / `year:2020-2024`
/// - 引号短语：`"deep learning"`
/// - 排除词：`-survey`
/// 其余词作为自由关键词（多个词之间是"同时出现"的 AND 语义）。
class ParsedSearchQuery {
  const ParsedSearchQuery({
    this.freeTerms = const [],
    this.titleTerms = const [],
    this.authorTerms = const [],
    this.excludedTerms = const [],
    this.yearFrom,
    this.yearTo,
  });

  final List<String> freeTerms;
  final List<String> titleTerms;
  final List<String> authorTerms;
  final List<String> excludedTerms;
  final int? yearFrom;
  final int? yearTo;

  bool get hasPositiveTerms =>
      freeTerms.isNotEmpty || titleTerms.isNotEmpty || authorTerms.isNotEmpty;

  /// 给 OpenAlex 的 `search` 参数：短语加引号，词之间用空格（AND 语义）。
  String get freeText => [for (final t in freeTerms) _quoteIfNeeded(t)].join(' ');

  String get titleText =>
      [for (final t in titleTerms) _quoteIfNeeded(t)].join(' ');

  String get authorText => authorTerms.join(' ');

  int? get resolvedYearFrom => yearFrom;
  int? get resolvedYearTo => yearTo;

  String _quoteIfNeeded(String term) =>
      term.contains(' ') ? '"$term"' : term;
}

/// 解析用户输入的检索式。语法容错：不认识的写法原样当自由词。
ParsedSearchQuery parseSearchQuery(String raw) {
  final free = <String>[];
  final titles = <String>[];
  final authors = <String>[];
  final excluded = <String>[];
  int? yearFrom;
  int? yearTo;

  final tokens = _tokenize(raw);
  for (final token in tokens) {
    final lower = token.toLowerCase();
    String? rest;
    String? field;
    for (final prefix in const ['title:', 'author:', 'year:']) {
      if (lower.startsWith(prefix)) {
        field = prefix.substring(0, prefix.length - 1);
        rest = token.substring(prefix.length).trim();
        break;
      }
    }
    if (field == 'year') {
      final match = RegExp(r'^(\d{4})\s*[-–]\s*(\d{4})$').firstMatch(rest!);
      if (match != null) {
        yearFrom = int.tryParse(match.group(1)!);
        yearTo = int.tryParse(match.group(2)!);
      } else {
        final single = int.tryParse(rest);
        if (single != null && single >= 1800 && single <= 2100) {
          yearFrom = single;
          yearTo = single;
        } else {
          // 不合法就退回自由词，别让用户输入直接消失。
          free.add(rest);
        }
      }
      continue;
    }
    if (field != null && rest != null && rest.isNotEmpty) {
      final value = _unquote(rest);
      if (value.isNotEmpty) {
        if (field == 'title') {
          titles.add(value);
        } else {
          authors.add(value);
        }
      }
      continue;
    }
    // 排除词：单独的 -term。
    if (token.startsWith('-') && token.length > 1) {
      final value = _unquote(token.substring(1));
      if (value.isNotEmpty) excluded.add(value);
      continue;
    }
    final value = _unquote(token);
    if (value.isNotEmpty) free.add(value);
  }

  return ParsedSearchQuery(
    freeTerms: free,
    titleTerms: titles,
    authorTerms: authors,
    excludedTerms: excluded,
    yearFrom: yearFrom,
    yearTo: yearTo,
  );
}

/// 按空白切分，但保留引号内的空格；`title:"..."` 这类字段+引号整体算一个 token。
List<String> _tokenize(String raw) {
  final tokens = <String>[];
  final buffer = StringBuffer();
  var inQuotes = false;
  for (final rune in raw.runes) {
    final ch = String.fromCharCode(rune);
    if (ch == '"') {
      inQuotes = !inQuotes;
      buffer.write(ch);
      continue;
    }
    if (!inQuotes &&
        (ch == ' ' ||
            ch == '\t' ||
            ch == '\n' ||
            ch == '，' ||
            ch == ',' ||
            ch == ';' ||
            ch == '；')) {
      if (buffer.isNotEmpty) {
        tokens.add(buffer.toString());
        buffer.clear();
      }
      continue;
    }
    buffer.write(ch);
  }
  if (buffer.isNotEmpty) tokens.add(buffer.toString());
  return tokens;
}

String _unquote(String value) {
  var v = value.trim();
  if (v.length >= 2 && v.startsWith('"') && v.endsWith('"')) {
    v = v.substring(1, v.length - 1).trim();
  }
  return v;
}
