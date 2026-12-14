import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/import/import_record.dart';
import 'package:paper_reader/import/reference_models.dart';
import 'package:paper_reader/import/reference_scan.dart';
import 'package:paper_reader/import/reference_service.dart';

void main() {
  group('PDF 参考文献扫描', () {
    test('找到 References 标题后只扫标题页及之后，正文 DOI 不误收', () {
      final pages = [
        'Some body text. Data available at doi:10.9999/body-only. arXiv:2401.00001',
        'References\n[1] Vaswani et al. Attention is all you need. arXiv:1706.03762\n'
            '[2] He et al. Deep residual learning. doi:10.1109/CVPR.2016.90.\n'
            '[3] Some paper. https://doi.org/10.1038/nature14539',
        '[4] Another paper. DOI: 10.1145/3292500.3330701',
      ];
      final result = scanReferenceTexts(pages);
      expect(result.headingPageIndex, 1);
      expect(result.dois, [
        '10.1109/cvpr.2016.90',
        '10.1038/nature14539',
        '10.1145/3292500.3330701',
      ]);
      expect(result.arxivIds, ['1706.03762']);
      expect(result.dois, isNot(contains('10.9999/body-only')));
      expect(result.arxivIds, isNot(contains('2401.00001')));
    });

    test('没有标题时退回扫描最后部分页面', () {
      final pages = [
        'doi:10.1000/early',
        'middle',
        'late page reference doi:10.1000/late-one',
        'last page arXiv:2401.05779',
      ];
      final result = scanReferenceTexts(pages);
      expect(result.headingPageIndex, isNull);
      expect(result.dois, ['10.1000/late-one']);
      expect(result.arxivIds, ['2401.05779']);
    });

    test('中文标题与重复 DOI 去重', () {
      final pages = [
        '参考文献',
        '10.1000/abc 10.1000/abc 10.1000/ABC',
      ];
      final result = scanReferenceTexts(pages);
      expect(result.headingPageIndex, 0);
      expect(result.dois, ['10.1000/abc']);
    });
  });

  group('链接 / 选区标识识别', () {
    test('DOI URL', () {
      final ids = extractReferenceIdentifiers('https://doi.org/10.1038/nature14539');
      expect(ids.doi, '10.1038/nature14539');
      expect(ids.arxivId, isNull);
    });

    test('arXiv abs / pdf URL 与 arXiv 文本', () {
      expect(
        extractReferenceIdentifiers('https://arxiv.org/abs/2401.05779v2').arxivId,
        '2401.05779',
      );
      expect(
        extractReferenceIdentifiers('https://arxiv.org/pdf/1706.03762.pdf').arxivId,
        '1706.03762',
      );
      expect(extractReferenceIdentifiers('arXiv:2101.00001').arxivId, '2101.00001');
    });

    test('选区里只写了编号也能识别；普通文本返回空', () {
      expect(extractReferenceIdentifiers('见 2401.05779 第 3 节').arxivId, '2401.05779');
      final none = extractReferenceIdentifiers('just some words, no identifier');
      expect(none.isEmpty, isTrue);
    });
  });

  group('候选去重与归一', () {
    ImportRecord record({String? doi, String? arxivId, String title = 'T'}) =>
        ImportRecord(
          sourceType: 'openalex',
          sourceKey: doi ?? arxivId ?? 'x',
          title: title,
          doi: doi,
          arxivId: arxivId,
        );

    test('同 DOI / 同 arXiv 合并，来源合并并优先保留已解析记录', () {
      final candidates = [
        ReferenceCandidate(
          key: 'doi:10.1000/a',
          doi: '10.1000/a',
          sources: const {'crossref'},
        ),
        ReferenceCandidate(
          key: 'arxiv:2401.00001',
          arxivId: '2401.00001',
          sources: const {'pdf'},
        ),
        ReferenceCandidate(
          key: 'doi:10.1000/a',
          record: record(doi: '10.1000/a', title: 'Paper A'),
          doi: '10.1000/a',
          sources: const {'openalex'},
        ),
        ReferenceCandidate(
          key: 'arxiv:2401.00001',
          record: record(arxivId: '2401.00001', title: 'Paper B'),
          arxivId: '2401.00001',
          sources: const {'openalex'},
        ),
      ];
      final merged = mergeReferenceCandidates(candidates);
      expect(merged, hasLength(2));
      final a = merged.firstWhere((c) => c.doi == '10.1000/a');
      expect(a.resolved, isTrue);
      expect(a.sources, containsAll(['crossref', 'openalex']));
      final b = merged.firstWhere((c) => c.arxivId == '2401.00001');
      expect(b.resolved, isTrue);
      expect(b.record!.title, 'Paper B');
      expect(b.sources, containsAll(['pdf', 'openalex']));
    });

    test('合并时 DOI 候选与 arXiv 候选按标识交叉去重', () {
      final merged = mergeReferenceCandidates([
        ReferenceCandidate(
          key: 'doi:10.48550/arxiv.1706.03762',
          record: record(
              doi: '10.48550/arxiv.1706.03762', arxivId: '1706.03762'),
          doi: '10.48550/arxiv.1706.03762',
          arxivId: '1706.03762',
        ),
        ReferenceCandidate(
          key: 'arxiv:1706.03762',
          arxivId: '1706.03762',
          sources: const {'pdf'},
        ),
      ]);
      expect(merged, hasLength(1));
      expect(merged.single.sources, contains('pdf'));
    });

    test('OpenAlex arXiv 合成 DOI 归一为 arXiv 记录', () {
      final normalized = normalizeOpenAlexRecord(ImportRecord(
        sourceType: 'openalex',
        sourceKey: '10.48550/arxiv.1706.03762',
        title: 'Attention Is All You Need',
        doi: '10.48550/arxiv.1706.03762',
        arxivId: '1706.03762',
        pdfUrl: 'https://arxiv.org/pdf/1706.03762',
      ));
      expect(normalized.sourceType, 'arxiv');
      expect(normalized.sourceKey, '1706.03762');
      expect(normalized.doi, isNull);
      expect(normalized.arxivId, '1706.03762');
      expect(normalized.pdfUrl, 'https://arxiv.org/pdf/1706.03762');
    });

    test('正式 DOI 的 OpenAlex 记录保持原样', () {
      final original = ImportRecord(
        sourceType: 'openalex',
        sourceKey: '10.1038/nature14539',
        title: 'Deep learning',
        doi: '10.1038/nature14539',
        arxivId: '1502.00001',
        pdfUrl: 'https://example.org/paper.pdf',
      );
      final normalized = normalizeOpenAlexRecord(original);
      expect(normalized.sourceType, 'openalex');
      expect(normalized.doi, '10.1038/nature14539');
      expect(normalized.pdfUrl, 'https://example.org/paper.pdf');
    });

    test('去重键优先级：DOI > arXiv > OpenAlex > 标题', () {
      expect(referenceCandidateKey(doi: '10.1/a', arxivId: '2401.00001'), 'doi:10.1/a');
      expect(referenceCandidateKey(arxivId: '2401.00001', openAlexId: 'W1'), 'arxiv:2401.00001');
      expect(referenceCandidateKey(openAlexId: 'W1', title: 'T'), 'openalex:w1');
      expect(referenceCandidateKey(title: 'Some  Title', year: 2020), 'title:some title|2020');
    });
  });
}
