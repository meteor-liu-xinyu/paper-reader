import 'package:dio/dio.dart';

import '../core/text_util.dart';
import 'http_client.dart';
import 'import_record.dart';
import 'pdf_source.dart';
import 'rate_limiter.dart';
import 'source_adapter.dart';

/// DOI 适配器。
///
/// 主路径走 CrossRef REST：错误语义清晰（404 可直接判别）、可挂 `mailto`
/// 进入 polite pool、返回结构化 JSON。失败时回退到 doi.org 的内容协商
/// （`application/vnd.citationstyles.csl+json`），两者数据结构接近。
///
/// 配了邮箱时会再问一次 Unpaywall 拿开放获取全文地址（它有 `mailto`
/// 才能识别调用方，不给邮箱就跳过）；没配邮箱则只看 CrossRef 的 TDM 链接。
class DoiAdapter extends SourceAdapter {
  DoiAdapter(
    this.rawDois, {
    this.mailto,
    this.fetchPdf = true,
    SourceHttpClient? crossrefClient,
    SourceHttpClient? doiClient,
  })  : _crossref = crossrefClient ??
            SourceHttpClient(
              baseUrl: 'https://api.crossref.org',
              policy: RateLimitPolicy.doi,
              defaultHeaders: const {'Accept': 'application/json'},
            ),
        _doiResolver = doiClient ??
            SourceHttpClient(
              baseUrl: 'https://doi.org',
              policy: RateLimitPolicy.doi,
              defaultHeaders: const {
                'Accept': 'application/vnd.citationstyles.csl+json',
              },
            );

  final List<String> rawDois;
  final String? mailto;

  /// 关闭后不再为 Unpaywall 多发一次请求，只保留 CrossRef 自带链接。
  final bool fetchPdf;

  final SourceHttpClient _crossref;
  final SourceHttpClient _doiResolver;

  /// 懒创建：没配邮箱时不产生任何额外连接。
  DoiPdfLocator? _pdfLocator;

  @override
  String get sourceType => 'doi';

  @override
  RateLimitPolicy get rateLimit => RateLimitPolicy.doi;

  @override
  Stream<ImportRecord> fetch() async* {
    for (final raw in rawDois) {
      final doi = normalizeDoi(raw);
      if (doi == null) {
        yield ImportRecord.failed(
          sourceType: sourceType,
          sourceKey: raw,
          reason: 'DOI 格式非法（需形如 10.xxxx/xxxxx）',
          title: raw,
        );
        continue;
      }
      try {
        yield await _resolve(doi);
      } on SourceHttpException catch (e) {
        yield ImportRecord.failed(
          sourceType: sourceType,
          sourceKey: doi,
          reason: e.isNotFound ? '该 DOI 在 CrossRef 与 doi.org 均未找到' : e.message,
          title: doi,
        );
      } catch (e) {
        yield ImportRecord.failed(
          sourceType: sourceType,
          sourceKey: doi,
          reason: '解析失败：$e',
          title: doi,
        );
      }
    }
  }

  Future<ImportRecord> _resolve(String doi) async {
    try {
      return await _fromCrossref(doi);
    } on SourceHttpException catch (e) {
      if (!e.isNotFound) rethrow;
    }
    return await _fromContentNegotiation(doi);
  }

  /// 全文地址：先问 Unpaywall（唯一给出"真的能下"的 OA 地址的来源），
  /// 拿不到再退回 CrossRef 的 TDM 链接。
  Future<String?> _locatePdf(String doi, Object? crossrefMessage) async {
    if (!fetchPdf) return null;
    if (mailto?.trim().isNotEmpty ?? false) {
      final locator = _pdfLocator ??= DoiPdfLocator(mailto: mailto);
      final oa = await locator.fromUnpaywall(doi);
      if (oa != null) return oa;
    }
    return pdfUrlFromCrossref(crossrefMessage);
  }

  Future<ImportRecord> _fromCrossref(String doi) async {
    final response = await _crossref.get(
      '/works/${Uri.encodeComponent(doi)}',
      query: {if (mailto != null && mailto!.isNotEmpty) 'mailto': mailto},
    );
    final body = response.data;
    if (body is! Map || body['message'] is! Map) {
      throw SourceHttpException('CrossRef 返回结构异常');
    }
    final msg = body['message'] as Map;
    final title = firstNonEmpty(
      [if (msg['title'] is List) ...(msg['title'] as List).cast<String>()],
    );
    return ImportRecord(
      sourceType: sourceType,
      sourceKey: doi,
      title: title ?? doi,
      abstractText: stripMarkup(msg['abstract'] as String?),
      doi: normalizeDoi(msg['DOI'] as String?) ?? doi,
      venue: firstNonEmpty([
        if (msg['container-title'] is List)
          ...(msg['container-title'] as List).cast<String>(),
        msg['publisher'] as String?,
      ]),
      year: parseYear(msg['issued'] ?? msg['published'] ?? msg['created']),
      itemType: mapItemType(msg['type'] as String?),
      authors: parseAuthorList(msg['author']),
      tags: const [],
      pdfUrl: await _locatePdf(doi, msg),
      pdfName: title,
      metadataStatus: title == null ? 'partial' : 'complete',
    );
  }

  Future<ImportRecord> _fromContentNegotiation(String doi) async {
    final response = await _doiResolver.get(
      '/${Uri.encodeComponent(doi)}',
      responseType: ResponseType.json,
    );
    final body = response.data;
    if (body is! Map) {
      throw SourceHttpException('doi.org 未返回 CSL-JSON');
    }
    final title = body['title'];
    final titleText = title is List ? (title.isEmpty ? null : title.first.toString()) : title?.toString();
    return ImportRecord(
      sourceType: sourceType,
      sourceKey: doi,
      title: titleText ?? doi,
      abstractText: stripMarkup(body['abstract']?.toString()),
      doi: normalizeDoi(body['DOI']?.toString()) ?? doi,
      venue: firstNonEmpty([
        body['container-title']?.toString(),
        body['publisher']?.toString(),
      ]),
      year: parseYear(body['issued'] ?? body['published-print']),
      itemType: mapItemType(body['type']?.toString()),
      authors: parseAuthorList(body['author']),
      pdfUrl: await _locatePdf(doi, null),
      pdfName: titleText,
      metadataStatus: titleText == null ? 'partial' : 'complete',
    );
  }

  @override
  Future<void> dispose() async {
    _crossref.close();
    _doiResolver.close();
    _pdfLocator?.close();
  }
}
