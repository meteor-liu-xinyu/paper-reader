import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/core/text_util.dart';

void main() {
  group('DOI 规范化', () {
    test('剥离各类前缀并小写', () {
      for (final input in const [
        '10.1000/ABC',
        'https://doi.org/10.1000/ABC',
        'http://dx.doi.org/10.1000/abc',
        'doi:10.1000/abc',
        '  10.1000/abc  ',
      ]) {
        expect(normalizeDoi(input), '10.1000/abc', reason: input);
      }
    });

    test('非法格式返回 null', () {
      expect(normalizeDoi('not-a-doi'), isNull);
      expect(normalizeDoi(''), isNull);
      expect(normalizeDoi(null), isNull);
      // 前缀位数不足
      expect(normalizeDoi('10.12/abc'), isNull);
    });
  });

  group('arXiv ID 规范化', () {
    test('剥离 URL、前缀与版本号', () {
      for (final input in const [
        '2101.00001',
        '2101.00001v3',
        'arXiv:2101.00001v2',
        'https://arxiv.org/abs/2101.00001v1',
        'https://arxiv.org/pdf/2101.00001.pdf',
      ]) {
        expect(normalizeArxivId(input), '2101.00001', reason: input);
      }
    });

    test('兼容旧式 ID', () {
      expect(normalizeArxivId('math.GT/0309136'), 'math.gt/0309136');
    });

    test('非法格式返回 null', () {
      expect(normalizeArxivId('1234'), isNull);
      expect(normalizeArxivId(null), isNull);
    });
  });

  group('检索分词', () {
    test('中文按 bigram 展开', () {
      expect(buildSearchTokens('扩散模型'), '扩散 散模 模型');
    });

    test('中英混排各自处理', () {
      final tokens = buildSearchTokens('扩散模型 Diffusion').split(' ');
      expect(tokens, containsAll(['扩散', '散模', '模型', 'diffusion']));
    });

    test('单字中文保留原样', () {
      expect(buildSearchTokens('图'), '图');
    });

    test('MATCH 表达式为每个 token 加引号并隐式 AND', () {
      expect(buildMatchQuery('扩散模型'), '"扩散" "散模" "模型"');
      expect(buildMatchQuery('扩散 模型'), '"扩散" "模型"');
    });

    test('空串返回空匹配式', () {
      expect(buildMatchQuery('   '), '');
    });
  });

  group('文本抽取', () {
    test('从首页文本中提取 DOI，并去掉尾随标点', () {
      const text = 'Published in Nature. https://doi.org/10.1038/s41586-020-2649-2.';
      expect(extractDoi(text), '10.1038/s41586-020-2649-2');
    });

    test('从文本中提取 arXiv ID', () {
      expect(extractArxivId('arXiv:2101.00001v2 [cs.CL]'), '2101.00001');
    });

    test('标题清洗去掉结尾句点与多余空白', () {
      expect(normalizeTitle('  Attention  Is All You Need. '), 'Attention Is All You Need');
    });
  });

  group('作者名', () {
    test('只做空白折叠，不拆分姓名', () {
      expect(normalizePersonName('  Zhang   San '), 'Zhang San');
      expect(normalizePersonName('欧阳 修'), '欧阳 修');
    });

    test('规范化键用于去重，大小写与全角不敏感', () {
      expect(personNameKey('Zhang  San'), personNameKey('zhang san'));
      expect(personNameKey('ＺＨＡＮＧ'), personNameKey('zhang'));
    });
  });
}
