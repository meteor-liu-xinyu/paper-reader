import '../core/text_util.dart';
import 'arxiv_search.dart';
import 'doi_adapter.dart';
import 'http_client.dart';
import 'import_record.dart';
import 'openalex_search.dart';
import 'rate_limiter.dart';
import 'reference_models.dart';

/// 参考文献聚合结果：候选 + 各来源的局部失败（部分失败仍可展示其余来源）。
class ReferenceLoadResult {
  const ReferenceLoadResult({required this.candidates, this.errors = const []});

  final List<ReferenceCandidate> candidates;
  final List<String> errors;

  bool get isEmpty => candidates.isEmpty;
}

/// 把 OpenAlex 的 arXiv 合成 DOI（`10.48550/arxiv.xxx`）归一成 arXiv 记录，
/// 避免库里出现"只带合成 DOI"的重复条目，也方便与 arXiv 来源去重。
ImportRecord normalizeOpenAlexRecord(ImportRecord record, {String? arxivId}) {
  final id = arxivId ?? record.arxivId;
  final synthetic = record.doi != null &&
      record.doi!.toLowerCase().startsWith('10.48550/arxiv.');
  if (id == null || id.isEmpty) return record;
  if (!synthetic && record.doi != null) return record;
  return ImportRecord(
    sourceType: 'arxiv',
    sourceKey: id,
    title: record.title,
    abstractText: record.abstractText,
    doi: synthetic ? null : record.doi,
    arxivId: id,
    venue: record.venue,
    year: record.year,
    itemType: 'preprint',
    authors: record.authors,
    tags: record.tags,
    citationCount: record.citationCount,
    pdfUrl: record.pdfUrl ?? 'https://arxiv.org/pdf/$id',
    pdfName: record.pdfName ?? record.title,
    metadataStatus: record.metadataStatus,
  );
}

/// 已解析记录 → 参考文献候选。
ReferenceCandidate referenceCandidateFromRecord(
  ImportRecord record, {
  required String source,
}) {
  final normalized = normalizeOpenAlexRecord(record);
  final key = referenceCandidateKey(
    doi: normalized.doi,
    arxivId: normalized.arxivId,
    openAlexId: normalized.sourceType == 'openalex' &&
            normalized.doi == null &&
            normalized.arxivId == null
        ? normalized.sourceKey
        : null,
    title: normalized.title,
    year: normalized.year,
  );
  return ReferenceCandidate(
    key: key,
    record: normalized,
    doi: normalized.doi,
    arxivId: normalized.arxivId,
    sources: {source},
    citationCount: normalized.citationCount,
  );
}

/// 参考文献的读取与解析。
///
/// 来源优先级：
/// 1. OpenAlex `referenced_works`（覆盖最广，一次批量取 50 条元数据）；
/// 2. CrossRef `reference`（补 DOI；有些出版商比 OpenAlex 收录得早）；
/// 3. PDF 文本扫描（补前两者都没命中的 DOI / arXiv ID）。
/// 合并后对"只有标识"的候选再用 OpenAlex 批量补全；仍补不到的留到导入时
/// 用 DOI/arXiv 适配器兜底。
class ReferenceService {
  ReferenceService({
    String? mailto,
    OpenAlexSearchSource? openAlex,
    ArxivSearchSource? arxiv,
    SourceHttpClient? crossref,
  })  : mailto = mailto,
        _openAlex = openAlex ?? OpenAlexSearchSource(mailto: mailto),
        _arxiv = arxiv ?? ArxivSearchSource(),
        _crossref = crossref ??
            SourceHttpClient(
              baseUrl: 'https://api.crossref.org',
              policy: RateLimitPolicy.doi,
              defaultHeaders: const {'Accept': 'application/json'},
            );

  final String? mailto;
  final OpenAlexSearchSource _openAlex;
  final ArxivSearchSource _arxiv;
  final SourceHttpClient _crossref;

  void close() {
    _openAlex.close();
    _arxiv.close();
    _crossref.close();
  }

  /// 解析单条标识（阅读器点链接 / 选中文本导入时用）。
  Future<ImportRecord?> resolveIdentifier({String? doi, String? arxivId}) async {
    final cleanDoi = doi?.trim();
    final cleanArxiv = arxivId?.trim();
    if (cleanDoi != null && cleanDoi.isNotEmpty) {
      try {
        final works = await _openAlex.worksByDois([cleanDoi]);
        if (works.isNotEmpty && works.first.hasMetadata) {
          return normalizeOpenAlexRecord(works.first);
        }
      } catch (_) {}
      DoiAdapter? adapter;
      try {
        adapter = DoiAdapter([cleanDoi], mailto: mailto, fetchPdf: true);
        final records = await adapter.fetch().toList();
        final ok = records
            .where((r) => r.failReason == null && r.hasMetadata)
            .toList();
        if (ok.isNotEmpty) return ok.first;
      } catch (_) {
      } finally {
        await adapter?.dispose();
      }
      return null;
    }
    if (cleanArxiv != null && cleanArxiv.isNotEmpty) {
      try {
        final works = await _openAlex.worksByDois(['10.48550/arxiv.$cleanArxiv']);
        if (works.isNotEmpty && works.first.hasMetadata) {
          return normalizeOpenAlexRecord(works.first, arxivId: cleanArxiv);
        }
      } catch (_) {}
      try {
        final records = await _arxiv.fetchByIds([cleanArxiv]);
        if (records.isNotEmpty) return records.first;
      } catch (_) {}
    }
    return null;
  }

  /// 聚合当前论文的参考文献候选。
  Future<ReferenceLoadResult> loadReferences({
    String? doi,
    String? arxivId,
    List<String> pdfDois = const [],
    List<String> pdfArxivIds = const [],
  }) async {
    final raw = <ReferenceCandidate>[];
    final errors = <String>[];

    // 1) OpenAlex referenced_works。
    if ((doi != null && doi.isNotEmpty) ||
        (arxivId != null && arxivId.isNotEmpty)) {
      try {
        final workId = await _openAlex.resolveWorkId(doi: doi, arxivId: arxivId);
        if (workId != null) {
          final ids = await _openAlex.referencedWorkIds(workId);
          if (ids.isNotEmpty) {
            final records = await _openAlex.worksByIds(ids);
            for (final r in records) {
              raw.add(referenceCandidateFromRecord(r, source: 'openalex'));
            }
          }
        }
      } catch (e) {
        errors.add('OpenAlex：$e');
      }
    }

    // 2) CrossRef reference 列表里的 DOI。
    if (doi != null && doi.isNotEmpty) {
      try {
        final refDois = await _crossrefReferenceDois(doi);
        for (final d in refDois) {
          raw.add(ReferenceCandidate(
            key: 'doi:${d.toLowerCase()}',
            doi: d,
            sources: const {'crossref'},
          ));
        }
      } catch (e) {
        errors.add('Crossref：$e');
      }
    }

    // 3) PDF 文本识别。
    for (final d in pdfDois) {
      raw.add(ReferenceCandidate(
        key: 'doi:${d.toLowerCase()}',
        doi: d,
        sources: const {'pdf'},
      ));
    }
    for (final a in pdfArxivIds) {
      raw.add(ReferenceCandidate(
        key: 'arxiv:${a.toLowerCase()}',
        arxivId: a,
        sources: const {'pdf'},
      ));
    }

    var merged = mergeReferenceCandidates(raw);

    // 排除论文自身（PDF 里常出现自己的 DOI / arXiv ID）。
    merged = merged.where((c) {
      if (doi != null &&
          c.doi != null &&
          c.doi!.toLowerCase() == doi.toLowerCase()) {
        return false;
      }
      if (arxivId != null &&
          c.arxivId != null &&
          c.arxivId!.toLowerCase() == arxivId.toLowerCase()) {
        return false;
      }
      if (arxivId != null &&
          c.doi != null &&
          c.doi!.toLowerCase() == '10.48550/arxiv.${arxivId.toLowerCase()}') {
        return false;
      }
      return true;
    }).toList();

    // 既没解析出标题、又没有 DOI/arXiv 能再解析一次的候选（如 OpenAlex
    // 只有 work id 的脏记录）无法导入，直接剔除，避免列表出现一串 work id。
    merged = merged
        .where((c) => c.resolved || c.doi != null || c.arxivId != null)
        .toList();

    // 4) 补全只有标识的候选（OpenAlex 批量按 DOI 查；arXiv 用合成 DOI）。
    final unresolved = merged
        .where((c) => !c.resolved && (c.doi != null || c.arxivId != null))
        .toList();
    if (unresolved.isNotEmpty) {
      try {
        final queryDois = <String>[];
        for (final c in unresolved) {
          if (c.doi != null) {
            queryDois.add(c.doi!);
          } else if (c.arxivId != null) {
            queryDois.add('10.48550/arxiv.${c.arxivId}');
          }
        }
        final works = await _openAlex.worksByDois(queryDois);
        final byDoi = <String, ImportRecord>{};
        for (final w in works) {
          final key = w.doi?.toLowerCase();
          if (key != null) byDoi[key] = w;
        }
        final enriched = <ReferenceCandidate>[];
        for (final c in merged) {
          if (c.resolved) {
            enriched.add(c);
            continue;
          }
          ImportRecord? found;
          String? foundArxiv;
          if (c.doi != null) found = byDoi[c.doi!.toLowerCase()];
          if (found == null && c.arxivId != null) {
            foundArxiv = c.arxivId;
            found = byDoi['10.48550/arxiv.${c.arxivId!.toLowerCase()}'];
          }
          if (found == null) {
            enriched.add(c);
            continue;
          }
          final rec = normalizeOpenAlexRecord(found, arxivId: foundArxiv);
          enriched.add(c.copyWith(
            record: rec,
            doi: rec.doi ?? c.doi,
            arxivId: rec.arxivId ?? c.arxivId,
          ));
        }
        merged = enriched;
      } catch (e) {
        errors.add('补充解析：$e');
      }
    }

    return ReferenceLoadResult(candidates: merged, errors: errors);
  }

  /// 导入前把选中的候选全部解析成可入库记录；解析失败的会被跳过。
  Future<List<ImportRecord>> resolveForImport(
      List<ReferenceCandidate> selected) async {
    final out = <ImportRecord>[];
    final unresolvedDois = <String>[];
    final unresolvedArxiv = <String>[];
    for (final c in selected) {
      if (c.resolved) {
        out.add(c.record!);
        continue;
      }
      if (c.doi != null) {
        unresolvedDois.add(c.doi!);
      } else if (c.arxivId != null) {
        unresolvedArxiv.add(c.arxivId!);
      }
    }
    if (unresolvedDois.isNotEmpty) {
      DoiAdapter? adapter;
      try {
        adapter = DoiAdapter(unresolvedDois, mailto: mailto, fetchPdf: false);
        final records = await adapter.fetch().toList();
        for (final r in records) {
          if (r.failReason == null && r.hasMetadata) out.add(r);
        }
      } catch (_) {
      } finally {
        await adapter?.dispose();
      }
    }
    if (unresolvedArxiv.isNotEmpty) {
      try {
        out.addAll(await _arxiv.fetchByIds(unresolvedArxiv));
      } catch (_) {}
    }
    return out;
  }

  Future<List<String>> _crossrefReferenceDois(String doi) async {
    final response = await _crossref.get('/works/${Uri.encodeComponent(doi)}');
    final data = response.data;
    final message = data is Map ? data['message'] : null;
    final refs = message is Map ? message['reference'] : null;
    final out = <String>[];
    final seen = <String>{};
    if (refs is List) {
      for (final raw in refs) {
        if (raw is! Map) continue;
        final d = normalizeDoi(raw['DOI']?.toString());
        if (d != null && seen.add(d)) out.add(d);
      }
    }
    return out;
  }
}
