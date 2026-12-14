import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/import/arxiv_adapter.dart';
import 'package:paper_reader/import/openalex_search.dart';
import 'package:paper_reader/import/search_query.dart';
import 'package:xml/xml.dart';

void main() {
  group('检索式解析', () {
    test('字段、短语、年份与排除词', () {
      final parsed = parseSearchQuery(
        'attention "deep learning" title:diffusion author:lecun '
        'year:2020-2024 -survey',
      );
      expect(parsed.freeTerms, ['attention', 'deep learning']);
      expect(parsed.titleTerms, ['diffusion']);
      expect(parsed.authorTerms, ['lecun']);
      expect(parsed.excludedTerms, ['survey']);
      expect(parsed.yearFrom, 2020);
      expect(parsed.yearTo, 2024);
      expect(parsed.hasPositiveTerms, isTrue);
    });

    test('带空格的字段值（引号）', () {
      final parsed = parseSearchQuery(
        'title:"attention is all you need" author:"yann lecun"',
      );
      expect(parsed.titleTerms, ['attention is all you need']);
      expect(parsed.authorTerms, ['yann lecun']);
      expect(parsed.freeTerms, isEmpty);
    });

    test('单年份与非法年份', () {
      expect(parseSearchQuery('year:2023').yearFrom, 2023);
      expect(parseSearchQuery('year:2023').yearTo, 2023);
      final bad = parseSearchQuery('year:abc');
      expect(bad.yearFrom, isNull);
      expect(bad.freeTerms, anyOf(equals(['abc']), equals(['year:abc'])));
    });

    test('中文关键词原样保留', () {
      final parsed = parseSearchQuery('扩散模型 "graph neural network"');
      expect(parsed.freeTerms, ['扩散模型', 'graph neural network']);
    });
  });

  group('OpenAlex 查询参数', () {
    test('关键词 + 年份 + OA + 被引排序 + 分页 + mailto', () {
      final params = buildOpenAlexParams(
        const SearchRequest(
          query: 'gaussian splatting',
          filters: SearchFilters(yearFrom: 2021, yearTo: 2024, onlyOpenAccess: true),
          sort: SearchSort.cited,
          page: 1,
          pageSize: 20,
        ),
        mailto: 'me@example.com',
      );
      expect(params['filter'],
          'title_and_abstract.search:gaussian,'
          'title_and_abstract.search:splatting,'
          'from_publication_date:2021-01-01,'
          'to_publication_date:2024-12-31,is_oa:true');
      expect(params.containsKey('search'), isFalse);
      expect(params['sort'], 'cited_by_count:desc');
      expect(params['page'], 2);
      expect(params['per-page'], 20);
      expect(params['mailto'], 'me@example.com');
    });

    test('author: 进入作者过滤器，排除词在 OpenAlex 侧忽略', () {
      final params = buildOpenAlexParams(
        const SearchRequest(
          query: 'author:lecun "deep learning" -survey',
          filters: SearchFilters(),
          sort: SearchSort.relevance,
          page: 0,
        ),
      );
      expect(params['filter'],
          'title_and_abstract.search:"deep learning",raw_author_name.search:lecun');
      expect(params['filter'], isNot(contains('survey')));
      expect(params.containsKey('sort'), isFalse);
    });

    test('标题字段使用 title.search（短语加引号）', () {
      final params = buildOpenAlexParams(
        const SearchRequest(
          query: 'title:"attention is all you need"',
          filters: SearchFilters(),
          sort: SearchSort.newest,
          page: 0,
        ),
      );
      expect(params['filter'], 'title.search:"attention is all you need"');
      expect(params['sort'], 'publication_date:desc');
    });
  });

  group('OpenAlex 记录映射', () {
    test('完整字段：作者、摘要倒排、OA PDF、被引、arXiv ID', () {
      final record = openAlexWorkToRecord({
        'id': 'https://openalex.org/W123',
        'doi': 'https://doi.org/10.1038/nature14539',
        'title': 'Deep learning',
        'publication_year': 2015,
        'type': 'article',
        'cited_by_count': 80358,
        'authorships': [
          {
            'author': {'display_name': 'Yann LeCun'}
          },
          {
            'author': {'display_name': 'Yoshua Bengio'}
          },
        ],
        'primary_location': {
          'source': {'display_name': 'Nature'},
          'pdf_url': null,
        },
        'best_oa_location': {
          'pdf_url': 'https://example.org/paper.pdf',
        },
        'locations': [
          {'landing_page_url': 'https://arxiv.org/abs/1502.00001'},
        ],
        'abstract_inverted_index': {
          'Deep': [0],
          'learning': [1],
          'allows': [2],
        },
      });
      expect(record, isNotNull);
      expect(record!.sourceType, 'openalex');
      expect(record.sourceKey, '10.1038/nature14539');
      expect(record.doi, '10.1038/nature14539');
      expect(record.arxivId, '1502.00001');
      expect(record.title, 'Deep learning');
      expect(record.year, 2015);
      expect(record.venue, 'Nature');
      expect(record.authors, ['Yann LeCun', 'Yoshua Bengio']);
      expect(record.citationCount, 80358);
      expect(record.pdfUrl, 'https://example.org/paper.pdf');
      expect(record.abstractText, 'Deep learning allows');
      expect(record.metadataStatus, 'complete');
    });

    test('没有 DOI 时用 OpenAlex ID 作 sourceKey；有 arXiv ID 时用官方 PDF 兜底', () {
      final record = openAlexWorkToRecord({
        'id': 'https://openalex.org/W456',
        'publication_year': 2020,
        'type': 'preprint',
        'authorships': const [],
        'locations': [
          {'landing_page_url': 'https://arxiv.org/abs/1502.00001'},
        ],
      });
      expect(record, isNotNull);
      // 没 DOI 时优先用 arXiv ID 作为 sourceKey，方便与 arXiv 来源去重合并。
      expect(record!.sourceKey, '1502.00001');
      expect(record.arxivId, '1502.00001');
      expect(record.pdfUrl, 'https://arxiv.org/pdf/1502.00001');
      expect(record.metadataStatus, 'partial');
    });

    test('倒排摘要按位置排序', () {
      expect(
        reconstructOpenAlexAbstract({
          'world': [1],
          'hello': [0],
        }),
        'hello world',
      );
      expect(reconstructOpenAlexAbstract(null), isNull);
    });

    test('关键词 / 主题映射为标签（最多 4 个、去重）', () {
      final record = openAlexWorkToRecord({
        'id': 'https://openalex.org/W1',
        'title': 'Attention Is All You Need',
        'doi': 'https://doi.org/10.48550/arxiv.1706.03762',
        'keywords': [
          {'display_name': 'attention mechanism'},
          {'display_name': 'machine translation'},
          {'display_name': 'Transformer Models'},
          {'display_name': 'transformer models'},
          {'display_name': 'encoder-decoder architecture'},
        ],
        'topics': [
          {'display_name': 'Natural Language Processing Techniques'},
        ],
      });
      expect(record, isNotNull);
      expect(record!.tags, [
        'attention mechanism',
        'machine translation',
        'Transformer Models',
        'encoder-decoder architecture',
      ]);
    });

    test('没有 keywords 时退回 topics；再退回 primary_topic / concepts', () {
      final byTopics = openAlexWorkToRecord({
        'id': 'https://openalex.org/W2',
        'title': 'T2',
        'doi': 'https://doi.org/10.1000/t2',
        'topics': [
          {'display_name': 'Topic A'},
          {'display_name': 'Topic B'},
        ],
      });
      expect(byTopics!.tags, ['Topic A', 'Topic B']);

      final byPrimary = openAlexWorkToRecord({
        'id': 'https://openalex.org/W3',
        'title': 'T3',
        'doi': 'https://doi.org/10.1000/t3',
        'primary_topic': {'display_name': 'Primary Topic'},
      });
      expect(byPrimary!.tags, ['Primary Topic']);

      final byConcepts = openAlexWorkToRecord({
        'id': 'https://openalex.org/W4',
        'title': 'T4',
        'doi': 'https://doi.org/10.1000/t4',
        'concepts': [
          {'display_name': 'Weak', 'score': 0.1},
          {'display_name': 'Strong', 'score': 0.8},
        ],
      });
      expect(byConcepts!.tags, ['Strong']);
    });
  });

  group('arXiv 查询构造', () {
    test('多词按 AND，不再被服务端解释成 OR', () {
      final params = buildArxivParams(
        const SearchRequest(
          query: 'diffusion model',
          filters: SearchFilters(),
          sort: SearchSort.relevance,
          page: 0,
          pageSize: 25,
        ),
      );
      expect(params['search_query'], 'all:diffusion AND all:model');
      expect(params['start'], 0);
      expect(params['max_results'], 25);
    });

    test('短语、title/author、年份、排除词、分页', () {
      final params = buildArxivParams(
        const SearchRequest(
          query: 'title:"deep learning" author:hinton year:2015-2020 -review',
          filters: SearchFilters(),
          sort: SearchSort.newest,
          page: 2,
          pageSize: 10,
        ),
      );
      expect(
        params['search_query'],
        'ti:"deep learning" AND au:hinton AND '
        'submittedDate:[20150101 TO 20201231] ANDNOT all:review',
      );
      expect(params['start'], 20);
      expect(params['sortBy'], 'submittedDate');
    });

    test('被引排序在 arXiv 退回相关度', () {
      final params = buildArxivParams(
        const SearchRequest(
          query: 'graph neural network',
          filters: SearchFilters(),
          sort: SearchSort.cited,
          page: 0,
        ),
      );
      expect(params['sortBy'], 'relevance');
    });
  });

  group('arXiv Atom 解析', () {
    const feed = '''
<feed xmlns="http://www.w3.org/2005/Atom"
      xmlns:opensearch="http://a9.com/-/spec/opensearch/1.1/">
  <opensearch:totalResults>1234</opensearch:totalResults>
  <entry>
    <id>http://arxiv.org/abs/2101.00001v2</id>
    <title>Test  Paper</title>
    <summary>An abstract.</summary>
    <published>2021-01-01T00:00:00Z</published>
    <author><name>Alice</name></author>
    <category term="cs.CL"/>
    <arxiv:doi xmlns:arxiv="http://arxiv.org/schemas/atom">10.1234/test</arxiv:doi>
  </entry>
</feed>
''';

    test('totalResults 与 entry 字段映射', () {
      final document = XmlDocument.parse(feed);
      expect(parseArxivTotalResults(document), 1234);
      final entry = document.findAllElements('entry').first;
      final record = parseArxivEntry(entry);
      expect(record, isNotNull);
      expect(record!.arxivId, '2101.00001');
      expect(record.sourceKey, '2101.00001');
      expect(record.title, 'Test Paper');
      expect(record.year, 2021);
      expect(record.authors, ['Alice']);
      expect(record.pdfUrl, 'https://arxiv.org/pdf/2101.00001');
      expect(record.doi, '10.1234/test');
    });
  });
}
