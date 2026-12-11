import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/database.dart';
import '../data/library_queries.dart';
import '../data/models.dart';
import '../providers.dart';
import 'reader_attachment_ref.dart';

/// 从文献库里挑一篇带 PDF 的论文作为「另一栏」。
class AttachmentPickerPage extends ConsumerStatefulWidget {
  const AttachmentPickerPage({super.key, this.excludeAttachmentId});

  /// 当前已在另一栏打开的附件，避免两边打开同一份。
  final int? excludeAttachmentId;

  @override
  ConsumerState<AttachmentPickerPage> createState() =>
      _AttachmentPickerPageState();
}

class _AttachmentPickerPageState extends ConsumerState<AttachmentPickerPage> {
  final _search = TextEditingController();
  String _query = '';
  bool _busy = false;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _choose(ItemSummary item) async {
    if (_busy) return;
    _busy = true;
    try {
      final db = ref.read(databaseProvider);
      final userId = ref.read(currentUserIdProvider);
      final detail = await db.loadItemDetail(item.id, userId: userId);
      final store = await ref.read(fileStoreProvider.future);
      if (!mounted || detail == null) return;
      final attachments = detail.attachments
          .where((a) => a.id != widget.excludeAttachmentId)
          .toList(growable: false);
      if (attachments.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('这篇没有可用的 PDF 附件')));
        }
        return;
      }
      if (attachments.length == 1) {
        final att = attachments.first;
        Navigator.of(context).pop(ReaderAttachmentRef(
          itemId: detail.item.id,
          attachmentId: att.id,
          filePath: store.absolutePath(att.relPath),
          title: detail.item.title,
          initialPage: detail.progress[att.id] ?? 1,
        ));
        return;
      }
      // 一份论文可能挂了正文 + 补充材料：让用户选具体附件。
      final chosen = await showModalBottomSheet<Attachment>(
        context: context,
        showDragHandle: true,
        builder: (sheetContext) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text('选择 PDF',
                      style: Theme.of(context).textTheme.titleMedium),
                ),
              ),
              for (final att in attachments)
                ListTile(
                  leading: const Icon(Icons.picture_as_pdf_outlined),
                  title: Text(att.originalName,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(att.pageCount == null
                      ? '页数未知'
                      : '${att.pageCount} 页'),
                  onTap: () => Navigator.pop(sheetContext, att),
                ),
            ],
          ),
        ),
      );
      if (chosen == null || !mounted) return;
      Navigator.of(context).pop(ReaderAttachmentRef(
        itemId: detail.item.id,
        attachmentId: chosen.id,
        filePath: store.absolutePath(chosen.relPath),
        title: detail.item.title,
        initialPage: detail.progress[chosen.id] ?? 1,
      ));
    } finally {
      _busy = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = ref.watch(itemListProvider).value ?? const <ItemSummary>[];
    final query = _query.trim().toLowerCase();
    final filtered = items
        .where((item) => item.hasPdf)
        .where((item) =>
            query.isEmpty || item.title.toLowerCase().contains(query))
        .toList(growable: false);
    return Scaffold(
      appBar: AppBar(title: const Text('选择另一篇论文')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              controller: _search,
              decoration: const InputDecoration(
                hintText: '按标题搜索',
                prefixIcon: Icon(Icons.search, size: 20),
                isDense: true,
              ),
              onChanged: (v) => setState(() => _query = v),
            ),
          ),
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(28),
                      child: Text(
                        items.any((i) => i.hasPdf)
                            ? '没有匹配的论文'
                            : '文献库里还没有带 PDF 的论文',
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              color: Theme.of(context).colorScheme.onSurfaceVariant,
                            ),
                      ),
                    ),
                  )
                : ListView.builder(
                    itemCount: filtered.length,
                    itemBuilder: (context, i) {
                      final item = filtered[i];
                      final subtitle = [
                        if ((item.authorsText ?? '').trim().isNotEmpty)
                          item.authorsText!.trim(),
                        if (item.year != null) '${item.year}',
                        '${item.attachmentCount} 份 PDF',
                      ].join(' · ');
                      return ListTile(
                        leading: const Icon(Icons.menu_book_outlined),
                        title: Text(item.title,
                            maxLines: 2, overflow: TextOverflow.ellipsis),
                        subtitle: Text(subtitle,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        onTap: () => _choose(item),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
