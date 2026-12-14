/// 管道内统一的中间模型。
///
/// 管道按【记录形态】抽象，而不是按来源类型：
/// - 元数据记录：只有条目字段；
/// - 文件记录：额外携带一个已落盘的附件种子。
/// 这样新增来源只增加适配器，去重与事务只实现一次。
class ImportRecord {
  const ImportRecord({
    required this.sourceType,
    required this.sourceKey,
    this.title,
    this.abstractText,
    this.doi,
    this.arxivId,
    this.venue,
    this.year,
    this.itemType = 'article',
    this.authors = const [],
    this.tags = const [],
    this.collectionNames = const [],
    this.sourceVersion,
    this.citationCount,
    this.attachment,
    this.pdfUrl,
    this.pdfHeaders,
    this.pdfName,
    this.pdfError,
    this.metadataStatus,
    this.failReason,
  });

  /// 在写库前补上附件或记录下载失败原因。
  ImportRecord copyWith({
    AttachmentSeed? attachment,
    String? pdfError,
    String? pdfUrl,
    Map<String, String>? pdfHeaders,
    String? pdfName,
    List<String>? collectionNames,
  }) =>
      ImportRecord(
        sourceType: sourceType,
        sourceKey: sourceKey,
        title: title,
        abstractText: abstractText,
        doi: doi,
        arxivId: arxivId,
        venue: venue,
        year: year,
        itemType: itemType,
        authors: authors,
        tags: tags,
        collectionNames: collectionNames ?? this.collectionNames,
        sourceVersion: sourceVersion,
        citationCount: citationCount,
        attachment: attachment ?? this.attachment,
        pdfUrl: pdfUrl ?? this.pdfUrl,
        pdfHeaders: pdfHeaders ?? this.pdfHeaders,
        pdfName: pdfName ?? this.pdfName,
        pdfError: pdfError ?? this.pdfError,
        metadataStatus: metadataStatus,
        failReason: failReason,
      );

  /// 适配器内部可恢复的单条失败：管道据此计入"失败"并继续处理后续记录，
  /// 不让一条脏数据中断整批。
  factory ImportRecord.failed({
    required String sourceType,
    required String sourceKey,
    required String reason,
    String? title,
  }) =>
      ImportRecord(
        sourceType: sourceType,
        sourceKey: sourceKey,
        title: title,
        failReason: reason,
      );

  final String sourceType;

  /// 来源内的稳定标识：arXiv ID、规范化 DOI、PDF 内容哈希。
  final String sourceKey;

  final String? title;
  final String? abstractText;
  final String? doi;
  final String? arxivId;
  final String? venue;
  final int? year;
  final String itemType;
  final List<String> authors;
  final List<String> tags;
  final List<String> collectionNames;
  final int? sourceVersion;
  final AttachmentSeed? attachment;

  /// 来源提供的被引次数（Crossref/arXiv 没有时为 null）。
  final int? citationCount;

  /// 可下载的全文地址（arXiv 官方 PDF / Unpaywall 的 OA 链接）。
  /// 为空表示该来源拿不到全文。
  final String? pdfUrl;

  /// 下载全文所需的额外请求头（需要鉴权的来源才用得上）。
  final Map<String, String>? pdfHeaders;

  /// 建议的落盘文件名（不含扩展名处理）。
  final String? pdfName;

  /// 全文下载失败原因。非空时元数据照常入库，只是没有附件。
  final String? pdfError;

  /// 允许来源显式声明元数据完整度；为空时由管道推导。
  final String? metadataStatus;

  /// 非空表示该条记录在取数阶段即失败，管道不再尝试解析。
  final String? failReason;

  bool get hasMetadata => (title?.trim().isNotEmpty ?? false);
  bool get hasIdentifier =>
      (doi?.isNotEmpty ?? false) || (arxivId?.isNotEmpty ?? false);
}

/// 已落盘附件的描述。文件复制由 FileStore 完成，管道只负责登记。
class AttachmentSeed {
  const AttachmentSeed({
    required this.relPath,
    required this.sha256,
    required this.byteSize,
    required this.originalName,
    this.pageCount,
  });

  final String relPath;
  final String sha256;
  final int byteSize;
  final String originalName;
  final int? pageCount;
}

enum ImportOutcome { created, merged, skipped, failed }

class ImportFailure {
  const ImportFailure({required this.key, required this.reason, this.title});

  final String key;
  final String reason;
  final String? title;
}

class ImportReport {
  const ImportReport({
    required this.runId,
    required this.sourceType,
    required this.created,
    required this.merged,
    required this.skipped,
    required this.failed,
    required this.failures,
    required this.elapsed,
    this.withPdf = 0,
    this.pdfFailures = const [],
    this.abortedReason,
  });

  final int runId;
  final String sourceType;
  final int created;
  final int merged;
  final int skipped;
  final int failed;
  final List<ImportFailure> failures;
  final Duration elapsed;
  final String? abortedReason;

  /// 本次成功落盘的 PDF 篇数。
  final int withPdf;

  /// 元数据已入库、但全文没拿到的条目（不计入 failed）。
  final List<ImportFailure> pdfFailures;

  int get total => created + merged + skipped + failed;

  String get summary =>
      '新建 $created · 合并 $merged · 跳过 $skipped · 失败 $failed'
      '${withPdf > 0 ? ' · 附全文 $withPdf' : ''}';
}

class ImportProgress {
  const ImportProgress({required this.processed, this.total, this.current});

  final int processed;
  final int? total;
  final String? current;
}
