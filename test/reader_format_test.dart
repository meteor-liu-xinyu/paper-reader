import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/core/annotation_export.dart';
import 'package:paper_reader/core/citation.dart';

void main() {
  group('复制引用格式', () {
    test('完整元数据：作者、年份、标题、期刊、DOI、页码', () {
      final text = formatCitation(
        title: 'Attention Is All You Need',
        year: 2017,
        venue: 'NeurIPS',
        doi: '10.5555/3295222.3295349',
        authors: ['Ashish Vaswani', 'Noam Shazeer'],
        page: 3,
      );
      expect(
        text,
        'Ashish Vaswani, Noam Shazeer. (2017). Attention Is All You Need. '
        'NeurIPS. DOI: 10.5555/3295222.3295349. 第 3 页.',
      );
    });

    test('缺失字段不产生空段或双空格', () {
      final text = formatCitation(title: '  A Survey  ', page: 12);
      expect(text, 'A Survey. 第 12 页.');
      expect(text.contains('  '), isFalse);
    });

    test('空白作者被过滤', () {
      final text = formatCitation(
        title: 'T',
        authors: ['', '  ', 'Real Author'],
        page: 1,
      );
      expect(text, 'Real Author. T. 第 1 页.');
    });
  });

  group('标注导出 Markdown', () {
    test('按页输出引文、批注与回复', () {
      final markdown = buildAnnotationMarkdown(
        title: 'Graph Neural Networks',
        annotations: [
          (
            page: 1,
            quote: 'first quote',
            comment: null,
            replies: const <AnnotationExportReply>[],
          ),
          (
            page: 4,
            quote: 'second quote',
            comment: '值得引用',
            replies: const [
              (author: '张三', body: '同意'),
              (author: '李四', body: '补充一句'),
            ],
          ),
        ],
      );
      expect(markdown, startsWith('# Graph Neural Networks\n'));
      expect(markdown, contains('- **p.1**「first quote」'));
      expect(markdown, contains('- **p.4**「second quote」'));
      expect(markdown, contains('  - 批注：值得引用'));
      expect(markdown, contains('    - 张三：同意'));
      expect(markdown, contains('    - 李四：补充一句'));
      // 无批注的标注不应凭空多出一行"批注："
      expect('批注：'.allMatches(markdown).length, 1);
    });

    test('空白标题与无标注时也产出合法 Markdown', () {
      final markdown =
          buildAnnotationMarkdown(title: ' ', annotations: const []);
      expect(markdown.trim(), '#');
    });
  });
}
