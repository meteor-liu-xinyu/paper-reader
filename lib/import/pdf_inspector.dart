import 'package:pdfrx/pdfrx.dart';

import '../core/text_util.dart';

/// PDF 检查结果。
///
/// 注意：pdfrx（pdfium 内核）不暴露内嵌 XMP / DocInfo 元数据，
/// 因此元数据补全只能退到"首页文本 + 文件名"两级，这是实现约束而非设计选择。
class PdfInspection {
  const PdfInspection({
    this.pageCount,
    this.firstPageText,
    this.doi,
    this.arxivId,
    this.error,
  });

  final int? pageCount;
  final String? firstPageText;
  final String? doi;
  final String? arxivId;
  final String? error;

  bool get readable => error == null;
  bool get hasText => (firstPageText?.trim().isNotEmpty ?? false);

  static const unknown = PdfInspection(error: 'unreadable');
}

/// 读取页数与首页文本，并尝试识别 DOI / arXiv ID。
class PdfInspector {
  const PdfInspector();

  Future<PdfInspection> inspect(String absolutePath) async {
    PdfDocument? doc;
    try {
      doc = await PdfDocument.openFile(absolutePath);
      final pageCount = doc.pages.length;
      String text = '';
      if (doc.pages.isNotEmpty) {
        final raw = await doc.pages.first.loadText();
        text = raw?.fullText ?? '';
      }
      final doi = extractDoi(text);
      final arxiv = extractArxivId(text);
      return PdfInspection(
        pageCount: pageCount,
        firstPageText: text,
        doi: doi,
        arxivId: arxiv,
      );
    } catch (e) {
      // 加密、损坏、非 PDF：都归为不可读，由调用方走降级路径。
      return PdfInspection(error: e.toString());
    } finally {
      await doc?.dispose();
    }
  }
}
