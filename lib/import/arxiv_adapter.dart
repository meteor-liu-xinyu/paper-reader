import 'package:xml/xml.dart';

import '../core/text_util.dart';
import 'import_record.dart';
import 'search_query.dart';
import 'source_adapter.dart';

/// arXiv Atom `<entry>` 解析与检索式构造。
///
/// 在线检索（[ArxivSearchSource]）、按 ID 补全与 DOI 导入共用这一套映射；
/// 具体 HTTP 请求由各调用方负责（各自遵守 arXiv 3 秒/次、单连接的限流）。

/// Atom `<entry>` → 管道记录。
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
