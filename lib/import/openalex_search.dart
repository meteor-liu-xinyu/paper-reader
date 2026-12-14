import '../core/text_util.dart';
import 'http_client.dart';
import 'import_record.dart';
import 'rate_limiter.dart';
import 'search_query.dart';
import 'source_adapter.dart';

/// OpenAlex 检索源：全学科元数据 + 被引数 + 开放获取直链。
///
/// 官方 API 免 key；带 `mailto` 时进礼貌池。检索/翻页/筛选都在服务端完成，
/// 结果映射成管道统一的 [ImportRecord]，与 DOI / arXiv 导入共用去重与入库。
class OpenAlexSearchSource {
  OpenAlexSearchSource({this.mailto, SourceHttpClient? client})
      : _client = client ??
            SourceHttpClient(
              baseUrl: 'https://api.openalex.org',
              policy: RateLimitPolicy.openAlex,
            );

  final String? mailto;
  final SourceHttpClient _client;

  Future<SearchPageResult> search(SearchRequest request) async {
    final params = buildOpenAlexParams(request, mailto: mailto);
    final response = await _client.get('/works', query: params);
    final data = response.data;
    if (data is! Map) {
      throw SourceHttpException('OpenAlex 返回格式异常');
    }
    final rawResults = data['results'];
    final records = <ImportRecord>[];
    if (rawResults is List) {
      for (final raw in rawResults) {
        if (raw is! Map) continue;
        final record = openAlexWorkToRecord(raw.cast<String, dynamic>());
        if (record != null) records.add(record);
      }
    }
    final meta = data['meta'];
    int? total;
    if (meta is Map && meta['count'] is int) total = meta['count'] as int;
    final loaded = request.page * request.pageSize + records.length;
    // OpenAlex 基于页码的翻页最多到 10000 条，超过会被服务端拒绝。
    const pageCap = 10000;
    final hasMore = records.isNotEmpty &&
        (total != null
            ? loaded < total && loaded < pageCap
            : records.length >= request.pageSize && loaded < pageCap);
    return SearchPageResult(records: records, total: total, hasMore: hasMore);
  }

  /// 解析某篇论文的 OpenAlex work id。
  ///
  /// DOI 直接查；只有 arXiv ID 时用 OpenAlex 为 arXiv 分配的合成 DOI
  /// `10.48550/arxiv.<id>`（实测所有 arXiv 论文都能这样查到）。
  Future<String?> resolveWorkId({String? doi, String? arxivId}) async {
    final queryDoi = (doi?.trim().isNotEmpty ?? false)
        ? doi!.trim()
        : (arxivId != null && arxivId.trim().isNotEmpty
            ? '10.48550/arxiv.${arxivId.trim()}'
            : null);
    if (queryDoi == null) return null;
    final response = await _client.get('/works', query: {
      'filter': 'doi:$queryDoi',
      'select': 'id',
      'per-page': 1,
    });
    final data = response.data;
    if (data is! Map) return null;
    final results = data['results'];
    if (results is! List || results.isEmpty) return null;
    final first = results.first;
    if (first is! Map) return null;
    final raw = first['id']?.toString();
    return raw?.replaceFirst(RegExp(r'^https?://openalex\.org/'), '');
  }

  /// 某篇 OpenAlex work 引用的参考文献（OpenAlex work id 列表）。
  Future<List<String>> referencedWorkIds(String workId) async {
    final id = workId.replaceFirst(RegExp(r'^https?://openalex\.org/'), '');
    final response = await _client.get('/works', query: {
      'filter': 'ids.openalex:$id',
      'select': 'id,referenced_works',
      'per-page': 1,
    });
    final data = response.data;
    if (data is! Map) return const [];
    final results = data['results'];
    if (results is! List || results.isEmpty) return const [];
    final first = results.first;
    if (first is! Map) return const [];
    final raw = first['referenced_works'];
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item != null)
          item.toString().replaceFirst(RegExp(r'^https?://openalex\.org/'), ''),
    ];
  }

  /// 批量取 OpenAlex works（每批 50 个 id，服务端 OR 过滤）。
  Future<List<ImportRecord>> worksByIds(List<String> ids) async {
    final clean = ids
        .map((e) => e.replaceFirst(RegExp(r'^https?://openalex\.org/'), '').trim())
        .where((e) => e.isNotEmpty)
        .toList();
    final out = <ImportRecord>[];
    for (final chunk in _chunks(clean, 50)) {
      final response = await _client.get('/works', query: {
        'filter': 'ids.openalex:${chunk.join('|')}',
        'per-page': chunk.length,
        'select': _workSelect,
      });
      out.addAll(_recordsFromResponse(response.data));
    }
    return out;
  }

  /// 批量按 DOI 取 OpenAlex works（每批 50 个 DOI，OR 过滤）。
  Future<List<ImportRecord>> worksByDois(List<String> dois) async {
    final clean = dois
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    final out = <ImportRecord>[];
    for (final chunk in _chunks(clean, 50)) {
      final response = await _client.get('/works', query: {
        'filter': 'doi:${chunk.join('|')}',
        'per-page': chunk.length,
        'select': _workSelect,
      });
      out.addAll(_recordsFromResponse(response.data));
    }
    return out;
  }

  void close() => _client.close();

  static const _workSelect =
      'id,doi,title,display_name,publication_year,authorships,primary_location,'
      'best_oa_location,locations,cited_by_count,abstract_inverted_index,type,'
      'keywords,topics,primary_topic,concepts';

  List<ImportRecord> _recordsFromResponse(dynamic data) {
    if (data is! Map) return const [];
    final results = data['results'];
    if (results is! List) return const [];
    final out = <ImportRecord>[];
    for (final raw in results) {
      if (raw is! Map) continue;
      final record = openAlexWorkToRecord(raw.cast<String, dynamic>());
      if (record != null) out.add(record);
    }
    return out;
  }

  Iterable<List<T>> _chunks<T>(List<T> items, int size) sync* {
    for (var i = 0; i < items.length; i += size) {
      yield items.sublist(i, i + size > items.length ? items.length : i + size);
    }
  }
}

/// 把检索式/筛选/排序翻译成 OpenAlex 查询参数。拆成纯函数方便单测。
///
/// 关键词走 `title_and_abstract.search` 过滤器（显式 AND 语义），比不带引号的
/// `search`（全文 OR，动辄几百万条）精确得多；排序仍按 OpenAlex 的
/// "best matches first"。排除词 OpenAlex 没有对应的过滤语法，这里忽略。
Map<String, dynamic> buildOpenAlexParams(
  SearchRequest request, {
  String? mailto,
}) {
  final parsed = parseSearchQuery(request.query);
  final params = <String, dynamic>{
    'per-page': request.pageSize,
    'page': request.page + 1,
  };
  if (mailto != null && mailto.trim().isNotEmpty) {
    params['mailto'] = mailto.trim();
  }

  final filters = <String>[];
  for (final term in parsed.freeTerms) {
    filters.add('title_and_abstract.search:${_openAlexFilterValue(term)}');
  }
  for (final term in parsed.titleTerms) {
    filters.add('title.search:${_openAlexFilterValue(term)}');
  }
  if (parsed.authorTerms.isNotEmpty) {
    filters.add('raw_author_name.search:${parsed.authorTerms.join('|')}');
  }
  final yearFrom = request.filters.yearFrom ?? parsed.yearFrom;
  final yearTo = request.filters.yearTo ?? parsed.yearTo;
  if (yearFrom != null) filters.add('from_publication_date:$yearFrom-01-01');
  if (yearTo != null) filters.add('to_publication_date:$yearTo-12-31');
  if (request.filters.onlyOpenAccess) filters.add('is_oa:true');
  if (filters.isNotEmpty) params['filter'] = filters.join(',');

  switch (request.sort) {
    case SearchSort.relevance:
      break;
    case SearchSort.cited:
      params['sort'] = 'cited_by_count:desc';
      break;
    case SearchSort.newest:
      params['sort'] = 'publication_date:desc';
      break;
  }
  return params;
}

String _openAlexFilterValue(String term) {
  final value = term.trim().replaceAll(',', ' ');
  if (value.contains(' ')) return '"$value"';
  return value;
}

/// OpenAlex work JSON → 管道记录。纯函数，缺字段时返回 null 而不是抛异常。
ImportRecord? openAlexWorkToRecord(Map<String, dynamic> work) {
  final title = (work['title'] ?? work['display_name'] ?? '').toString().trim();
  final doi = normalizeDoi(work['doi']?.toString());
  final year = _asInt(work['publication_year']);

  final authors = <String>[];
  final authorships = work['authorships'];
  if (authorships is List) {
    for (final a in authorships) {
      if (a is! Map) continue;
      final author = a['author'];
      final name = author is Map ? author['display_name']?.toString().trim() : null;
      if (name != null && name.isNotEmpty) authors.add(name);
    }
  }

  final locations = work['locations'];
  String? arxivId;
  if (locations is List) {
    for (final loc in locations) {
      if (loc is! Map) continue;
      for (final key in const ['landing_page_url', 'pdf_url']) {
        final id = normalizeArxivId(loc[key]?.toString());
        if (id != null) {
          arxivId = id;
          break;
        }
      }
      if (arxivId != null) break;
    }
  }

  String? venue;
  final primary = work['primary_location'];
  if (primary is Map) {
    final source = primary['source'];
    if (source is Map) venue = source['display_name']?.toString().trim();
  }

  final abstractText = reconstructOpenAlexAbstract(work['abstract_inverted_index']);

  // 优先取可直下的 PDF；只有 landing page（HTML）时不当作全文地址，
  // 否则下载器会把网页存成 .pdf。
  String? pdfUrl;
  for (final key in const ['best_oa_location', 'primary_location']) {
    final loc = work[key];
    if (loc is! Map) continue;
    final candidate = loc['pdf_url']?.toString();
    if (candidate != null && candidate.trim().isNotEmpty) {
      pdfUrl = candidate.trim();
      break;
    }
  }

  final openAlexId = work['id']?.toString();
  final sourceKey = doi ??
      arxivId ??
      openAlexId?.replaceFirst(RegExp(r'^https?://openalex\.org/'), '');

  if (sourceKey == null || sourceKey.isEmpty) return null;

  // OpenAlex 给 arXiv DOI 时不一定带 pdf_url，但 arXiv 全文永远公开：
  // 有 arXiv ID 就直接用官方 PDF 地址，避免结果被标成"仅元数据"。
  final resolvedPdfUrl =
      pdfUrl ?? (arxivId == null ? null : 'https://arxiv.org/pdf/$arxivId');

  return ImportRecord(
    sourceType: 'openalex',
    sourceKey: sourceKey,
    title: title.isEmpty ? null : title,
    abstractText: abstractText,
    doi: doi,
    arxivId: arxivId,
    venue: venue,
    year: year,
    itemType: mapItemType(work['type']?.toString()),
    authors: authors,
    tags: _openAlexTags(work),
    citationCount: _asInt(work['cited_by_count']),
    pdfUrl: resolvedPdfUrl,
    pdfName: title.isEmpty ? null : title,
    metadataStatus: title.isEmpty ? 'partial' : 'complete',
  );
}

/// OpenAlex 关键词 / 主题 → 标签。
///
/// 优先 `keywords`（更具体，如 "attention mechanism"），不足 3 个时用 `topics`，
/// 再退回 `primary_topic` 与高置信度 `concepts`；最多 4 个、去重、保持顺序。
/// 这样导入的条目在「标签」页可直接按主题检索，而不是一片空白。
List<String> _openAlexTags(Map<String, dynamic> work) {
  final out = <String>[];
  final seen = <String>{};
  void add(dynamic raw) {
    final value = raw?.toString().trim() ?? '';
    if (value.isEmpty) return;
    final key = value.toLowerCase();
    if (seen.add(key)) out.add(value);
  }

  final keywords = work['keywords'];
  if (keywords is List) {
    for (final k in keywords) {
      if (out.length >= 4) break;
      if (k is Map) add(k['display_name']);
    }
  }
  if (out.length < 3) {
    final topics = work['topics'];
    if (topics is List) {
      for (final t in topics) {
        if (out.length >= 3) break;
        if (t is Map) add(t['display_name']);
      }
    }
  }
  if (out.isEmpty) {
    final primary = work['primary_topic'];
    if (primary is Map) add(primary['display_name']);
  }
  if (out.isEmpty) {
    final concepts = work['concepts'];
    if (concepts is List) {
      for (final c in concepts) {
        if (out.length >= 3) break;
        if (c is! Map) continue;
        final score = c['score'];
        if (score is num && score < 0.4) continue;
        add(c['display_name']);
      }
    }
  }
  return out.take(4).toList(growable: false);
}

/// OpenAlex 摘要用倒排索引表示，按位置还原成正常文本。
String? reconstructOpenAlexAbstract(dynamic invertedIndex) {
  if (invertedIndex is! Map) return null;
  final positioned = <int, String>{};
  invertedIndex.forEach((word, positions) {
    if (positions is! List) return;
    for (final p in positions) {
      if (p is int) positioned[p] = word.toString();
    }
  });
  if (positioned.isEmpty) return null;
  final keys = positioned.keys.toList()..sort();
  return keys.map((k) => positioned[k]!).join(' ');
}

int? _asInt(dynamic value) {
  if (value is int) return value;
  if (value is double) return value.round();
  if (value is String) return int.tryParse(value);
  return null;
}
