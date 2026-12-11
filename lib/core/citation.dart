/// 论文引用的纯文本格式化（复制引用用）。
///
/// 独立成纯函数：Reader 只负责取数据，格式可以单测，也方便以后加 GB/T 7714 等样式。
String formatCitation({
  required String title,
  int? year,
  String? venue,
  String? doi,
  List<String> authors = const [],
  required int page,
}) {
  final cleanAuthors = [
    for (final author in authors)
      if (author.trim().isNotEmpty) author.trim(),
  ];
  final parts = <String>[
    if (cleanAuthors.isNotEmpty) '${cleanAuthors.join(', ')}.',
    if (year != null) '($year).',
    '${title.trim()}.',
    if ((venue ?? '').trim().isNotEmpty) '${venue!.trim()}.',
    if ((doi ?? '').trim().isNotEmpty) 'DOI: ${doi!.trim()}.',
    '第 $page 页.',
  ];
  return parts.join(' ');
}
