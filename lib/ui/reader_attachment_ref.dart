/// 一个可被阅读器（单篇或分屏）打开的附件引用。
///
/// 独立成文件：阅读器、分屏页、选论文页三方都要用，放在任一 UI 文件里都会
/// 造成 import 环（reader ↔ split ↔ picker）。
class ReaderAttachmentRef {
  const ReaderAttachmentRef({
    required this.itemId,
    required this.attachmentId,
    required this.filePath,
    required this.title,
    required this.initialPage,
  });

  final int itemId;
  final int attachmentId;
  final String filePath;
  final String title;
  final int initialPage;
}
