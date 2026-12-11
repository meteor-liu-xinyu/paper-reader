/// 把一组标注渲染成 Markdown（导出标注用）。
///
/// 纯函数：Reader 负责从数据库取数据，格式在这里，便于单测与以后加模板
/// （例如只导出有批注的、按颜色分组、带 PDF 页码链接等）。
library;

/// 一条回复。
typedef AnnotationExportReply = ({String author, String body});

/// 一条标注。
typedef AnnotationExportEntry = ({
  int page,
  String quote,
  String? comment,
  List<AnnotationExportReply> replies,
});

String buildAnnotationMarkdown({
  required String title,
  required List<AnnotationExportEntry> annotations,
}) {
  final buffer = StringBuffer()
    ..writeln('# ${title.trim()}')
    ..writeln();
  for (final entry in annotations) {
    buffer.writeln('- **p.${entry.page}**「${entry.quote.trim()}」');
    final comment = entry.comment?.trim();
    if (comment != null && comment.isNotEmpty) {
      buffer.writeln('  - 批注：$comment');
    }
    for (final reply in entry.replies) {
      buffer.writeln('    - ${reply.author}：${reply.body}');
    }
  }
  return buffer.toString();
}
