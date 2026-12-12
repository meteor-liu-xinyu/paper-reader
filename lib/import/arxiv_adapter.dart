import 'package:dio/dio.dart';
import 'package:xml/xml.dart';

import '../core/text_util.dart';
import 'http_client.dart';
import 'import_record.dart';
import 'rate_limiter.dart';
import 'search_query.dart';
import 'source_adapter.dart';

/// arXiv 适配器：支持"按标识取数"和"按检索式发现"两种用法。
///
/// 硬约束：官方要求每 3 秒最多一次请求且单连接；返回 Atom XML。
class ArxivAdapter extends SourceAdapter {
  ArxivAdapter(
    this.query, {
    this.maxResults = 25,
    SourceHttpClient? client,
  }) : _client = client ??
            SourceHttpClient(
              baseUrl: 'https://export.arxiv.org',
              policy: RateLimitPolicy.arxiv,
            );

  final String query;
  final int maxResults;
  final SourceHttpClient _client;

  @override
  String get sourceType => 'arxiv';

  @override
  RateLimitPolicy get rateLimit => RateLimitPolicy.arxiv;

  @override
  Stream<ImportRecord> fetch() async* {
    final q = query.trim();
    if (q.isEmpty) return;

    final response = await _client.get(
      '/api/query',
      query: {
        'search_query': 'all:$q',
        'start': 0,
        'max_results': maxResults,
        'sortBy': 'relevance',
      },
      responseType: ResponseType.plain,
    );

    final body = response.data;
    if (body is! String || body.isEmpty) {
      throw SourceHttpException('arXiv 返回内容为空');
    }

    final document = XmlDocument.parse(body);
    for (final entry in document.findAllElements('entry')) {
      final record = parseArxivEntry(entry);
      if (record != null) yield record;
    }
  }

  @override
  Future<void> dispose() async => _client.close();
}

/// Atom `<entry>` → 管道记录。拆成公开函数，在线检索与导入共用同一套解析。
ImportRecord? parseArxivEntry(XmlElement entry) {
  final rawId = _childText(entry, 'id');
  if (rawId == null) return null;
  final arxivId = normalizeArxivId(rawId);
  if (arxivId == null) return null;

  final title = _childText(entry, 'title')?.replaceAll(RegExp(r'\s+'), ' ').trim();
  final summary =
      _childText(entry, 'summary')?.replaceAll(RegExp(r'\s+'), ' ').trim();
  final published = _childText(entry, 'published');
  final doi = normalizeDoi(_childText(entry, 'doi'));
  final journalRef = _childText(entry, 'journal_ref');

  final authors = <String>[];
  for (final a in entry.childElements.where((e) => e.name.local == 'author')) {
    final name = _childText(a, 'name');
    if (name != null && name.trim().isNotEmpty) authors.add(name.trim());
  }

  // arXiv 的作者是完整姓名字符串，不做拆分；类别作为标签保留。
  final tags = <String>[
    for (final c in entry.childElements.where((e) => e.name.local == 'category'))
      if ((c.getAttribute('term') ?? '').isNotEmpty) c.getAttribute('term')!,
  ];

  return ImportRecord(
    sourceType: 'arxiv',
    sourceKey: arxivId,
    title: title == null || title.isEmpty ? arxivId : title,
    abstractText: summary,
    doi: doi,
    arxivId: arxivId,
    venue: journalRef?.replaceAll(RegExp(r'\s+'), ' ').trim(),
    year: parseYear(published),
    itemType: 'preprint',
    authors: authors,
    tags: tags,
    // arXiv 的全文永远公开，直接用官方 PDF 地址。
    pdfUrl: 'https://arxiv.org/pdf/$arxivId',
    pdfName: title,
    metadataStatus: title == null || title.isEmpty ? 'partial' : 'complete',
  );
}

/// 把检索式翻译成 arXiv 的 `search_query`。
///
/// 修复了旧实现直接拼 `all:<整串>` 的问题：多词会被服务端按 OR 解释，
/// 搜出大量不相关结果。这里每个词/短语显式 AND，并支持 ti:/au:/年份/排除。
String buildArxivQuery(ParsedSearchQuery parsed) {
  final parts = <String>[];
  for (final term in parsed.titleTerms) {
    parts.add('ti:${_quoteTerm(term, allowQuote: true)}');
  }
  for (final term in parsed.authorTerms) {
    parts.add('au:${_quoteTerm(term, allowQuote: true)}');
  }
  for (final term in parsed.freeTerms) {
    parts.add('all:${_quoteTerm(term, allowQuote: true)}');
  }
  if (parsed.yearFrom != null || parsed.yearTo != null) {
    final from = parsed.yearFrom ?? 1900;
    final to = parsed.yearTo ?? DateTime.now().year;
    parts.add('submittedDate:[$from' '0101 TO $to' '1231]');
  }
  if (parts.isEmpty) return '';
  var query = parts.join(' AND ');
  for (final term in parsed.excludedTerms) {
    query += ' ANDNOT all:${_quoteTerm(term, allowQuote: true)}';
  }
  return query;
}

/// 检索请求 → arXiv `/api/query` 参数。纯函数，方便单测。
Map<String, dynamic> buildArxivParams(SearchRequest request) {
  final parsed = parseSearchQuery(request.query);
  final merged = ParsedSearchQuery(
    freeTerms: parsed.freeTerms,
    titleTerms: parsed.titleTerms,
    authorTerms: parsed.authorTerms,
    excludedTerms: parsed.excludedTerms,
    yearFrom: request.filters.yearFrom ?? parsed.yearFrom,
    yearTo: request.filters.yearTo ?? parsed.yearTo,
  );
  final query = buildArxivQuery(merged);
  final params = <String, dynamic>{
    if (query.isNotEmpty) 'search_query': query,
    'start': request.page * request.pageSize,
    'max_results': request.pageSize,
  };
  switch (request.sort) {
    case SearchSort.relevance:
    case SearchSort.cited:
      // arXiv 没有引用数，按相关度返回；UI 里点击"被引最多"会退回相关度。
      params['sortBy'] = 'relevance';
      break;
    case SearchSort.newest:
      params['sortBy'] = 'submittedDate';
      params['sortOrder'] = 'descending';
      break;
  }
  return params;
}

int? parseArxivTotalResults(XmlDocument document) {
  for (final element in document.descendants.whereType<XmlElement>()) {
    if (element.name.local == 'totalResults') {
      return int.tryParse(element.innerText.trim());
    }
  }
  return null;
}

String _quoteTerm(String term, {required bool allowQuote}) {
  final value = term.trim();
  if (value.isEmpty) return '';
  final needsQuote = allowQuote &&
      (value.contains(' ') ||
          value.contains(':') ||
          value.contains('"') ||
          value.contains('(') ||
          value.contains(')'));
  return needsQuote ? '"${value.replaceAll('"', '')}"' : value;
}

String? _childText(XmlElement parent, String localName) {
  for (final child in parent.childElements) {
    if (child.name.local == localName) {
      final text = child.innerText.trim();
      if (text.isNotEmpty) return text;
    }
  }
  return null;
}
