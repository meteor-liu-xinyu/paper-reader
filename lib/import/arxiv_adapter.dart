import 'package:dio/dio.dart';
import 'package:xml/xml.dart';

import '../core/text_util.dart';
import 'http_client.dart';
import 'import_record.dart';
import 'rate_limiter.dart';
import 'source_adapter.dart';

/// arXiv 适配器：唯一支持"App 内主动发现"的来源。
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
      final record = _parseEntry(entry);
      if (record != null) yield record;
    }
  }

  ImportRecord? _parseEntry(XmlElement entry) {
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
      sourceType: sourceType,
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

  String? _childText(XmlElement parent, String localName) {
    for (final child in parent.childElements) {
      if (child.name.local == localName) {
        final text = child.innerText.trim();
        if (text.isNotEmpty) return text;
      }
    }
    return null;
  }

  @override
  Future<void> dispose() async => _client.close();
}
