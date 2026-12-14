import 'package:dio/dio.dart';
import 'package:xml/xml.dart';

import 'arxiv_adapter.dart';
import 'http_client.dart';
import 'import_record.dart';
import 'rate_limiter.dart';
import 'search_query.dart';

/// arXiv 在线检索：支持分页、排序与完整检索式（ti:/au:/年份/排除）。
///
/// 与 arxiv_adapter.dart 的 Atom 解析函数共用同一套映射；这里负责
/// "一页一页取"与按 arXiv ID 批量补全。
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

  /// 按 arXiv ID 批量取元数据（参考文献补漏用；`id_list` 一次可传多个）。
  Future<List<ImportRecord>> fetchByIds(List<String> arxivIds) async {
    final ids = arxivIds
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (ids.isEmpty) return const [];
    final out = <ImportRecord>[];
    // id_list 建议单次不超过 20 个；小批次串行，遵守 3 秒限流。
    for (var i = 0; i < ids.length; i += 20) {
      final chunk = ids.sublist(i, i + 20 > ids.length ? ids.length : i + 20);
      final response = await _client.get(
        '/api/query',
        query: {
          'id_list': chunk.join(','),
          'max_results': chunk.length,
        },
        responseType: ResponseType.plain,
      );
      final body = response.data;
      if (body is! String || body.isEmpty) continue;
      final document = XmlDocument.parse(body);
      for (final entry in document.findAllElements('entry')) {
        final record = parseArxivEntry(entry);
        if (record != null) out.add(record);
      }
    }
    return out;
  }

  void close() => _client.close();
}
