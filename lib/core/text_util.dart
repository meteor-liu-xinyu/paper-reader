/// 文本规范化与检索分词。
///
/// 中文检索的核心问题：FTS5 默认 unicode61 分词器把中文按"连续字串"处理，
/// 实际上等价于整段中文成为一个 token，检索"扩散"无法命中"扩散模型"。
/// 方案：写入与查询两侧都做 bigram 切分，中文按两字一组展开为独立 token。
library;

const _cjkStart = 0x3400;
const _cjkEnd = 0x9FFF;
const _cjkExtStart = 0x20000;
const _cjkExtEnd = 0x2FA1F;

bool _isCjk(int code) =>
    (code >= _cjkStart && code <= _cjkEnd) ||
    (code >= _cjkExtStart && code <= _cjkExtEnd) ||
    (code >= 0xF900 && code <= 0xFAFF);

/// 全角转半角 + 小写 + 空白折叠。检索与唯一键共用。
String normalizeText(String input) {
  final buf = StringBuffer();
  var lastWasSpace = false;
  for (final rune in input.runes) {
    var code = rune;
    if (code == 0x3000) {
      code = 0x20;
    } else if (code >= 0xFF01 && code <= 0xFF5E) {
      code -= 0xFEE0;
    }
    if (code == 0x20 || code == 0x09 || code == 0x0A || code == 0x0D) {
      if (!lastWasSpace && buf.isNotEmpty) {
        buf.writeCharCode(0x20);
        lastWasSpace = true;
      }
      continue;
    }
    lastWasSpace = false;
    buf.writeCharCode(code >= 0x41 && code <= 0x5A ? code + 0x20 : code);
  }
  return buf.toString().trim();
}

/// 中文 bigram 展开；ASCII 词保持原样。输出以空格分隔的 token 串。
///
/// 例：`"扩散模型 Diffusion"` → `"扩散 散模 模型 diffusion"`
String buildSearchTokens(String input) {
  final normalized = normalizeText(input);
  final tokens = <String>[];
  final buffer = <int>[];
  var lastWasCjk = false;

  void flushCjk() {
    if (buffer.isEmpty) return;
    if (buffer.length == 1) {
      tokens.add(String.fromCharCode(buffer.first));
    } else {
      for (var i = 0; i + 1 < buffer.length; i++) {
        tokens.add(
            '${String.fromCharCode(buffer[i])}${String.fromCharCode(buffer[i + 1])}');
      }
    }
    buffer.clear();
  }

  for (final rune in normalized.runes) {
    if (_isCjk(rune)) {
      if (!lastWasCjk && buffer.isNotEmpty) buffer.clear();
      buffer.add(rune);
      lastWasCjk = true;
    } else {
      if (lastWasCjk) {
        flushCjk();
        lastWasCjk = false;
      }
      if (rune == 0x20) {
        // 分隔符：ASCII 词由后续 split 处理
      }
    }
  }
  if (lastWasCjk) flushCjk();

  for (final word in normalized.split(RegExp(r'[^0-9a-z\u00c0-\u024f]+'))) {
    if (word.isNotEmpty) tokens.add(word);
  }
  return tokens.join(' ');
}

/// 构造 FTS5 MATCH 表达式：每个 token 用双引号包裹，隐式 AND。
String buildMatchQuery(String input) {
  final tokens = buildSearchTokens(input)
      .split(' ')
      .where((t) => t.isNotEmpty)
      .map((t) => '"${t.replaceAll('"', '')}"');
  return tokens.join(' ');
}

/// 归一化 DOI：小写、剥离 URL 前缀与 `doi:` 前缀。
String? normalizeDoi(String? raw) {
  if (raw == null) return null;
  var v = raw.trim().toLowerCase();
  if (v.isEmpty) return null;
  for (final prefix in const [
    'https://doi.org/',
    'http://doi.org/',
    'https://dx.doi.org/',
    'http://dx.doi.org/',
    'doi.org/',
    'doi:',
  ]) {
    if (v.startsWith(prefix)) {
      v = v.substring(prefix.length);
      break;
    }
  }
  v = v.trim();
  if (v.isEmpty) return null;
  // DOI 必须以 10. 开头（所有注册机构的前缀约定）
  if (!RegExp(r'^10\.\d{4,9}/\S+$').hasMatch(v)) return null;
  return v;
}

/// 归一化 arXiv ID：剥离 `arXiv:` 前缀、abs/pdf URL 与版本号后缀。
String? normalizeArxivId(String? raw) {
  if (raw == null) return null;
  var v = raw.trim().toLowerCase();
  if (v.isEmpty) return null;
  v = v.replaceAll(RegExp(r'^https?://(www\.)?arxiv\.org/(abs|pdf)/'), '');
  v = v.replaceAll(RegExp(r'^arxiv:'), '');
  v = v.replaceAll(RegExp(r'\.pdf$'), '');
  v = v.replaceAll(RegExp(r'v\d+$'), '');
  v = v.trim();
  // 新式 ID：2101.00001；旧式 ID：math.GT/0309136
  final modern = RegExp(r'^\d{4}\.\d{4,5}$');
  final legacy = RegExp(r'^[a-z\-]+(\.[a-z]{2})?/\d{7}$');
  if (modern.hasMatch(v) || legacy.hasMatch(v)) return v;
  return null;
}

/// 作者名规范化：去空白、折叠内部空格、去掉姓名间的连接标点。
/// 不做姓名拆分——中文、复姓、东西方顺序差异下任何拆分规则都会误判。
String normalizePersonName(String raw) {
  var v = raw.replaceAll(RegExp(r'[\s\u00a0]+'), ' ').trim();
  v = v.replaceAll(RegExp(r'^[,;]+|[,;]+$'), '');
  return v;
}

String personNameKey(String raw) => normalizeText(normalizePersonName(raw));

/// 条目标题清洗：去首尾空白、去结尾句点。
String normalizeTitle(String raw) {
  var v = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  v = v.replaceAll(RegExp(r'[.\u3002]+$'), '');
  return v;
}

/// 从自由文本中抽取 DOI / arXiv ID，用于 PDF 首页文本与文件名识别。
final _doiPattern = RegExp(r'10\.\d{4,9}/[-._;()/:A-Za-z0-9]+', caseSensitive: false);
final _arxivPattern = RegExp(
    r'(?:arxiv[:/\s]*)(\d{4}\.\d{4,5})(?:v\d+)?',
    caseSensitive: false);

String? extractDoi(String text) {
  for (final m in _doiPattern.allMatches(text)) {
    var candidate = m.group(0)!;
    // 去掉常见的尾随标点
    candidate = candidate.replaceAll(RegExp(r'[.,;:)\]]+$'), '');
    final normalized = normalizeDoi(candidate);
    if (normalized != null) return normalized;
  }
  return null;
}

String? extractArxivId(String text) {
  final m = _arxivPattern.firstMatch(text);
  if (m == null) return null;
  return normalizeArxivId(m.group(1));
}
