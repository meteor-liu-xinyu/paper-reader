import 'http_client.dart';
import 'rate_limiter.dart';

/// 全文地址的提取规则。
///
/// 三类来源返回的结构各不相同，但都只是"从 JSON 里挑一个 URL"，
/// 因此抽成纯函数，便于单测；网络请求留在适配器与下载器里。

/// Unpaywall：优先 `best_oa_location.url_for_pdf`，
/// 其次按顺序取 `oa_locations` 中第一个带 `url_for_pdf` 的位置。
///
/// 只认 `url_for_pdf`：`url` 常常是落地页（HTML），下回来会得到 403 或整页 HTML。
String? pdfUrlFromUnpaywall(Object? body) {
  if (body is! Map) return null;
  final best = _pdfUrlFromLocation(body['best_oa_location']);
  if (best != null) return best;
  final locations = body['oa_locations'];
  if (locations is List) {
    for (final location in locations) {
      final url = _pdfUrlFromLocation(location);
      if (url != null) return url;
    }
  }
  return null;
}

String? _pdfUrlFromLocation(Object? raw) {
  if (raw is! Map) return null;
  final url = raw['url_for_pdf']?.toString().trim();
  if (url == null || url.isEmpty) return null;
  if (!url.startsWith('http://') && !url.startsWith('https://')) return null;
  return url;
}

/// CrossRef `message.link[]`：只挑声明为 `application/pdf` 的那条。
///
/// CrossRef 的 TDM 链接常常需要机构订阅，命中率低于 Unpaywall，
/// 但它是无邮箱配置时唯一不额外依赖的线索。
String? pdfUrlFromCrossref(Object? message) {
  if (message is! Map) return null;
  final links = message['link'];
  if (links is! List) return null;
  for (final link in links) {
    if (link is! Map) continue;
    final url = link['URL']?.toString().trim();
    if (url == null || url.isEmpty) continue;
    final contentType = link['content-type']?.toString().toLowerCase() ?? '';
    final declaredPdf = contentType.contains('pdf');
    final looksPdf = Uri.tryParse(url)?.path.toLowerCase().endsWith('.pdf') ?? false;
    if (declaredPdf || looksPdf) return url;
  }
  return null;
}

/// DOI → 开放获取全文地址。
///
/// Unpaywall 强制要求 `email` 参数，未配置邮箱时直接返回 null，
/// 不伪造身份去蹭别人的配额。
class DoiPdfLocator {
  DoiPdfLocator({this.mailto, SourceHttpClient? client})
      : _client = client ??
            SourceHttpClient(
              baseUrl: 'https://api.unpaywall.org',
              policy: RateLimitPolicy.doi,
            );

  final String? mailto;
  final SourceHttpClient _client;

  bool get configured => (mailto?.trim().isNotEmpty ?? false);

  Future<String?> fromUnpaywall(String doi) async {
    final email = mailto?.trim();
    if (email == null || email.isEmpty) return null;
    try {
      final response = await _client.get(
        '/v2/${Uri.encodeComponent(doi)}',
        query: {'email': email},
      );
      return pdfUrlFromUnpaywall(response.data);
    } on SourceHttpException {
      // 404 = 完全没有 OA 版本，属于正常结果，不当作错误向上抛。
      return null;
    } catch (_) {
      return null;
    }
  }

  void close() => _client.close();
}
