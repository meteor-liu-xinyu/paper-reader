import 'package:dio/dio.dart';
import 'package:xml/xml.dart';

import 'arxiv_adapter.dart';
import 'http_client.dart';
import 'import_record.dart';
import 'rate_limiter.dart';
import 'search_query.dart';

/// arXiv 在线检索：支持分页、排序与完整检索式（ti:/au:/年份/排除）。
///
/// 与 [ArxivAdapter] 共用同一套 Atom 解析；这里负责"一页一页取"。
class ArxivSearchSource {
  ArxivSearchSource({SourceHttpClient? client})
      : _client = client ??
            SourceHttpClient(
              baseUrl: 'https://export.arxiv.org',
              policy: RateLimitPolicy.arxiv,
            );

  final SourceHttpClient _client;

  Future<SearchPageResult> search(SearchRequest request) async {
    final params = buildArxivParams(request);
    if (!params.containsKey('search_query')) {
      throw SourceHttpException('请输入检索词');
    }
    final response = await _client.get(
      '/api/query',
      query: params,
      responseType: ResponseType.plain,
    );
    final body = response.data;
    if (body is! String || body.isEmpty) {
      throw SourceHttpException('arXiv 返回内容为空');
    }
    final document = XmlDocument.parse(body);
    final records = <ImportRecord>[];
    for (final entry in document.findAllElements('entry')) {
      final record = parseArxivEntry(entry);
      if (record != null) records.add(record);
    }
    final total = parseArxivTotalResults(document);
    final loaded = request.page * request.pageSize + records.length;
    final hasMore = records.isNotEmpty &&
        (total != null ? loaded < total : records.length >= request.pageSize);
    return SearchPageResult(records: records, total: total, hasMore: hasMore);
  }

  void close() => _client.close();
}
