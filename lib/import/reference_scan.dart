/// 参考文献识别：从 PDF 文本与链接/选区里抽取 DOI / arXiv ID。
///
/// 纯函数，便于单测；真正的翻页取文本与网络解析在 UI / service 层。
library;

import '../core/text_util.dart';

/// 一次从论文正文里扫描出的参考文献标识。
class ReferenceScanResult {
  const ReferenceScanResult({
    this.dois = const [],
    this.arxivIds = const [],
    this.headingPageIndex,
  });

  final List<String> dois;
  final List<String> arxivIds;

  /// 检测到 "References / 参考文献" 标题的页下标（相对于传入的页列表）。
  final int? headingPageIndex;
}

/// 扫描 PDF 页面文本，找出参考文献里的 DOI 与 arXiv ID。
///
/// 策略：先从后往前找 "References / Bibliography / 参考文献" 标题；
/// 找到就只扫标题所在页及之后，找不到则退回扫描最后约 40% 的页。
/// 这样正文里的 DOI（数据可用性声明、作者邮箱等）大多不会被误收。
ReferenceScanResult scanReferenceTexts(List<String> pageTexts) {
  if (pageTexts.isEmpty) return const ReferenceScanResult();

  final heading = RegExp(
    r'^\s*(?:\d+(?:\.\d+)*\.?\s*)?(references|bibliography|参考文献|參考文獻)\s*[:：]?\s*$',
    caseSensitive: false,
    multiLine: true,
  );
  int? headingIndex;
  for (var i = pageTexts.length - 1; i >= 0; i--) {
    if (heading.hasMatch(pageTexts[i])) {
      headingIndex = i;
      break;
    }
  }
  final fallbackStart = (pageTexts.length * 0.58).floor();
  final start = (headingIndex ?? fallbackStart).clamp(0, pageTexts.length - 1);
  // 最多回看 40 页，避免超长综述一次读太多文本。
  final from = start < pageTexts.length - 40 ? pageTexts.length - 40 : start;

  final dois = <String>[];
  final seenDoi = <String>{};
  final arxivIds = <String>[];
  final seenArxiv = <String>{};

  final doiPattern = RegExp(r'10\.\d{4,9}/[-._;()/:A-Za-z0-9]+', caseSensitive: false);
  final arxivPatterns = <RegExp>[
    RegExp(r'arxiv\.org/(?:abs|pdf)/([^\s?#]+)', caseSensitive: false),
    RegExp(r'arxiv\s*[:：]\s*(\d{4}\.\d{4,5})', caseSensitive: false),
    RegExp(r'arXiv:(\d{4}\.\d{4,5})', caseSensitive: false),
  ];

  for (var i = from; i < pageTexts.length; i++) {
    final text = pageTexts[i];
    if (text.trim().isEmpty) continue;

    for (final match in doiPattern.allMatches(text)) {
      var candidate = match.group(0)!;
      candidate = candidate.replaceAll(RegExp(r'[.,;:)\]]+$'), '');
      final doi = normalizeDoi(candidate);
      if (doi != null && seenDoi.add(doi)) dois.add(doi);
    }

    for (final pattern in arxivPatterns) {
      for (final match in pattern.allMatches(text)) {
        final id = normalizeArxivId(match.group(1));
        if (id != null && seenArxiv.add(id)) arxivIds.add(id);
      }
    }
  }

  return ReferenceScanResult(
    dois: dois,
    arxivIds: arxivIds,
    headingPageIndex: headingIndex,
  );
}

/// 从一段文本 / URL / 选区里识别文献标识。
class ReferenceIdentifiers {
  const ReferenceIdentifiers({this.doi, this.arxivId});

  final String? doi;
  final String? arxivId;

  bool get isEmpty => doi == null && arxivId == null;

  @override
  String toString() => 'ReferenceIdentifiers(doi: $doi, arxiv: $arxivId)';
}

/// 支持 DOI URL、arXiv abs/pdf URL、`arXiv:xxxx` 以及纯 DOI/arXiv 文本。
ReferenceIdentifiers extractReferenceIdentifiers(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return const ReferenceIdentifiers();

  final doi = extractDoi(trimmed);

  String? arxiv;
  arxiv = normalizeArxivId(trimmed);
  if (arxiv == null) {
    final urlMatch = RegExp(r'arxiv\.org/(?:abs|pdf)/([^\s?#]+)', caseSensitive: false)
        .firstMatch(trimmed);
    if (urlMatch != null) arxiv = normalizeArxivId(urlMatch.group(1));
  }
  if (arxiv == null) {
    final prefixed = RegExp(r'arxiv\s*[:：]\s*(\d{4}\.\d{4,5})', caseSensitive: false)
        .firstMatch(trimmed);
    if (prefixed != null) arxiv = normalizeArxivId(prefixed.group(1));
  }
  if (arxiv == null) {
    // 选区里常见只写 "2401.05779" 的情况；这个形状足够特异，误判率低。
    final bare = RegExp(r'\b(\d{4}\.\d{4,5})\b').firstMatch(trimmed);
    if (bare != null) arxiv = normalizeArxivId(bare.group(1));
  }

  return ReferenceIdentifiers(doi: doi, arxivId: arxiv);
}
