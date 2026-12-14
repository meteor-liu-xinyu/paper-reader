import '../core/text_util.dart';
import 'import_record.dart';

/// 参考文献候选：可能已解析出完整元数据，也可能只有一个 DOI / arXiv ID。
class ReferenceCandidate {
  const ReferenceCandidate({
    required this.key,
    this.record,
    this.doi,
    this.arxivId,
    this.rawText = '',
    this.sources = const {},
    this.citationCount,
  });

  /// 去重键：`doi:...` / `arxiv:...` / `openalex:...` / `title:...|year`。
  final String key;

  /// 已解析的元数据；为空表示只有标识，导入前还需解析。
  final ImportRecord? record;

  final String? doi;
  final String? arxivId;

  /// 原始引用文本（PDF 识别出的片段等），仅展示用。
  final String rawText;

  /// 来源标签集合：`openalex` / `crossref` / `pdf` / `arxiv`。
  final Set<String> sources;

  final int? citationCount;

  bool get resolved =>
      record != null && (record!.title?.trim().isNotEmpty ?? false);

  String get displayTitle {
    final t = record?.title?.trim();
    if (t != null && t.isNotEmpty) return t;
    if (rawText.trim().isNotEmpty) return rawText.trim();
    if (doi != null) return 'DOI: $doi';
    if (arxivId != null) return 'arXiv:$arxivId';
    return key;
  }

  ReferenceCandidate copyWith({
    ImportRecord? record,
    String? doi,
    String? arxivId,
    String? rawText,
    Set<String>? sources,
    int? citationCount,
  }) =>
      ReferenceCandidate(
        key: key,
        record: record ?? this.record,
        doi: doi ?? this.doi,
        arxivId: arxivId ?? this.arxivId,
        rawText: rawText ?? this.rawText,
        sources: sources ?? this.sources,
        citationCount: citationCount ?? this.citationCount,
      );
}

/// 生成去重键。优先 DOI，其次 arXiv，再 OpenAlex ID，最后标题+年份。
String referenceCandidateKey({
  String? doi,
  String? arxivId,
  String? openAlexId,
  String? title,
  int? year,
}) {
  if (doi != null && doi.trim().isNotEmpty) {
    return 'doi:${doi.trim().toLowerCase()}';
  }
  if (arxivId != null && arxivId.trim().isNotEmpty) {
    return 'arxiv:${arxivId.trim().toLowerCase()}';
  }
  if (openAlexId != null && openAlexId.trim().isNotEmpty) {
    return 'openalex:${openAlexId.trim().toLowerCase()}';
  }
  final norm = normalizeText(normalizeTitle(title ?? ''));
  return 'title:$norm|${year ?? ''}';
}

/// 合并多来源候选：同 DOI 或同 arXiv ID 视为同一条，优先保留已解析记录。
List<ReferenceCandidate> mergeReferenceCandidates(
    Iterable<ReferenceCandidate> input) {
  final result = <ReferenceCandidate>[];
  for (final candidate in input) {
    final index = result.indexWhere((existing) {
      if (existing.key == candidate.key) return true;
      if (candidate.doi != null &&
          existing.doi != null &&
          candidate.doi!.toLowerCase() == existing.doi!.toLowerCase()) {
        return true;
      }
      if (candidate.arxivId != null &&
          existing.arxivId != null &&
          candidate.arxivId!.toLowerCase() == existing.arxivId!.toLowerCase()) {
        return true;
      }
      return false;
    });
    if (index < 0) {
      result.add(candidate);
      continue;
    }
    final existing = result[index];
    final preferredRecord = existing.resolved ? existing.record : candidate.record;
    final merged = ReferenceCandidate(
      key: existing.key,
      record: preferredRecord ?? existing.record ?? candidate.record,
      doi: existing.doi ?? candidate.doi,
      arxivId: existing.arxivId ?? candidate.arxivId,
      rawText: existing.rawText.isNotEmpty ? existing.rawText : candidate.rawText,
      sources: {...existing.sources, ...candidate.sources},
      citationCount: existing.citationCount ?? candidate.citationCount,
    );
    result[index] = merged;
  }
  return result;
}
