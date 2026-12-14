import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/collab_mutations.dart';
import '../data/collab_queries.dart';
import '../data/database.dart';
import '../data/library_queries.dart';
import '../data/models.dart';
import '../data/mutations.dart';
import '../providers.dart';
import 'collection_pickers.dart';
import 'item_edit_page.dart';
import 'reader_page.dart';
import 'widgets/item_tile.dart';

class ItemDetailPage extends ConsumerWidget {
  const ItemDetailPage({super.key, required this.itemId});

  final int itemId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final detailAsync = ref.watch(itemDetailProvider(itemId));
    final coReaders = ref.watch(coReadersProvider(itemId)).value ?? const [];
    final myGroups = ref.watch(myGroupsProvider).value ?? const [];
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('条目详情'),
        actions: [
          detailAsync.maybeWhen(
            data: (detail) => detail == null
                ? const SizedBox.shrink()
                : Row(
                    children: [
                      IconButton(
                        tooltip: '共享到小组',
                        icon: const Icon(Icons.share_outlined),
                        onPressed: () =>
                            _shareToGroup(context, ref, detail, myGroups),
                      ),
                      IconButton(
                        tooltip: '编辑',
                        icon: const Icon(Icons.edit_outlined),
                        onPressed: () => _openEdit(context, ref, detail),
                      ),
                      PopupMenuButton<String>(
                        onSelected: (value) async {
                          if (value == 'pdf') {
                            await _addPdf(context, ref);
                          } else if (value == 'fetch') {
                            await _fetchFullText(context, ref, detail.item);
                          } else if (value == 'delete') {
                            await _delete(context, ref);
                          }
                        },
                        itemBuilder: (_) => [
                          if (detail.attachments.isEmpty &&
                              (detail.item.doi != null ||
                                  detail.item.arxivId != null))
                            const PopupMenuItem(
                                value: 'fetch', child: Text('获取开放获取全文')),
                          if (detail.attachments.isNotEmpty)
                            const PopupMenuItem(
                                value: 'pdf', child: Text('添加 PDF 附件')),
                          const PopupMenuItem(
                              value: 'delete', child: Text('移入回收站')),
                        ],
                      ),
                    ],
                  ),
            orElse: () => const SizedBox.shrink(),
          ),
        ],
      ),
      body: detailAsync.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('加载失败：$e')),
        data: (detail) {
          if (detail == null) {
            return const Center(child: Text('条目不存在'));
          }
          final item = detail.item;
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
            children: [
              Text(
                item.title,
                style: Theme.of(context)
                    .textTheme
                    .headlineSmall
                    ?.copyWith(fontWeight: FontWeight.w500, height: 1.3),
              ),
              const SizedBox(height: 10),
              if (detail.authors.isNotEmpty)
                Text(
                  detail.authorsLine,
                  style: Theme.of(context)
                      .textTheme
                      .bodyMedium
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              const SizedBox(height: 16),
              _MetaRow(
                icon: Icons.event_outlined,
                label: [
                  if (item.year != null) '${item.year}',
                  if (item.venue != null && item.venue!.isNotEmpty) item.venue!,
                ].join(' · '),
              ),
              if (item.doi != null)
                _MetaRow(icon: Icons.tag, label: item.doi!, selectable: true),
              if (item.arxivId != null)
                _MetaRow(
                    icon: Icons.science_outlined, label: 'arXiv:${item.arxivId}'),
              _MetaRow(
                icon: Icons.star_border,
                label: metadataStatusLabel(item.metadataStatus),
              ),
              const SizedBox(height: 20),
              _SectionTitle('阅读状态'),
              const SizedBox(height: 8),
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'unread', label: Text('未读')),
                  ButtonSegment(value: 'reading', label: Text('在读')),
                  ButtonSegment(value: 'read', label: Text('已读')),
                ],
                selected: {item.readingStatus},
                onSelectionChanged: (selection) async {
                  await ref
                      .read(databaseProvider)
                      .setReadingStatus(item.id, selection.first);
                  ref.read(dbRevisionProvider.notifier).bump();
                },
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(child: _SectionTitle('所属集合')),
                  TextButton.icon(
                    onPressed: () => _manageCollections(context, ref, detail),
                    icon: const Icon(Icons.folder_open, size: 18),
                    label: Text(detail.collections.isEmpty ? '加入集合' : '管理'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              if (detail.collections.isEmpty)
                Text('还没有加入集合；点击右上角「加入集合」可多选归属。',
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant))
              else
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: detail.collections
                      .map((c) => ActionChip(
                            label: Text(c.name),
                            visualDensity: VisualDensity.compact,
                            onPressed: () {
                              ref
                                  .read(itemQueryProvider.notifier)
                                  .selectCollection(c.id);
                              ref.read(homeTabProvider.notifier).select(0);
                              Navigator.of(context)
                                  .popUntil((route) => route.isFirst);
                            },
                          ))
                      .toList(),
                ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(child: _SectionTitle('标签')),
                  TextButton.icon(
                    onPressed: () => _addTags(context, ref, item),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('添加'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              if (detail.tags.isEmpty)
                Text('暂无标签；导入时 OpenAlex 关键词 / arXiv 分类会自动成为标签，也可手动添加。',
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant))
              else
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: detail.tags
                      .map((t) => InputChip(
                            label: Text(t.name),
                            visualDensity: VisualDensity.compact,
                            onDeleted: () async {
                              await ref
                                  .read(databaseProvider)
                                  .removeTagFromItem(item.id, t.id);
                              ref.read(dbRevisionProvider.notifier).bump();
                            },
                          ))
                      .toList(),
                ),
              if (item.abstractText != null &&
                  item.abstractText!.trim().isNotEmpty) ...[
                const SizedBox(height: 24),
                _SectionTitle('摘要'),
                const SizedBox(height: 8),
                Text(item.abstractText!,
                    style: Theme.of(context).textTheme.bodyMedium),
              ],
              const SizedBox(height: 24),
              Row(
                children: [
                  Expanded(child: _SectionTitle('PDF 附件')),
                  TextButton.icon(
                    onPressed: () => _addPdf(context, ref),
                    icon: const Icon(Icons.attach_file, size: 18),
                    label: const Text('添加'),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              if (detail.attachments.isEmpty)
                _HintCard(
                  text: '还没有 PDF。添加后可直接在应用内阅读并记录进度。',
                  actionLabel: '选择文件',
                  onAction: () => _addPdf(context, ref),
                  secondaryLabel: (item.doi != null || item.arxivId != null)
                      ? '在线获取'
                      : null,
                  secondaryAction: (item.doi != null || item.arxivId != null)
                      ? () => _fetchFullText(context, ref, item)
                      : null,
                )
              else
                ...detail.attachments.map((att) => _AttachmentTile(
                      attachment: att,
                      lastPage: detail.progress[att.id] ?? 0,
                      onOpen: () => _openReader(context, ref, att, detail),
                      onReplace: () => _replacePdf(context, ref, att),
                      onDelete: () => _deletePdf(context, ref, att),
                    )),
              const SizedBox(height: 24),
              Row(
                children: [
                  Expanded(child: _SectionTitle('笔记')),
                  TextButton.icon(
                    onPressed: () => _addNote(context, ref, item.id),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('新建'),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              if (detail.notes.isEmpty)
                Text('暂无笔记',
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant))
              else
                ...detail.notes.map((note) => Card(
                      child: ListTile(
                        title: Text(note.content),
                        subtitle: Text(_formatDate(note.updatedAt)),
                        trailing: IconButton(
                          icon: const Icon(Icons.delete_outline, size: 20),
                          onPressed: () async {
                            await ref.read(databaseProvider).deleteNote(
                                note.id,
                                userId: ref.read(currentUserIdProvider));
                            ref.read(dbRevisionProvider.notifier).bump();
                          },
                        ),
                      ),
                    )),
              if (coReaders.isNotEmpty) ...[
                const SizedBox(height: 24),
                _SectionTitle('共读者进度'),
                const SizedBox(height: 8),
                Card(
                  child: Column(
                    children: [
                      for (final r in coReaders)
                        ListTile(
                          dense: true,
                          leading: CircleAvatar(
                            radius: 14,
                            backgroundColor: _parseUserColor(r.avatarColor),
                            child: Text(
                                r.displayName.characters.take(1).toString(),
                                style: const TextStyle(
                                    color: Colors.white, fontSize: 12)),
                          ),
                          title: Text(r.displayName,
                              style: Theme.of(context).textTheme.bodyMedium),
                          subtitle: r.totalPages > 0
                              ? LinearProgressIndicator(
                                  value: r.fraction, minHeight: 4)
                              : null,
                          trailing: Text('p${r.lastPage}',
                              style: Theme.of(context).textTheme.labelMedium),
                        ),
                    ],
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  /// 管理该条目的集合归属（多选）。
  Future<void> _manageCollections(
      BuildContext context, WidgetRef ref, ItemDetail detail) async {
    final changed = await showItemCollectionsSheet(
      context,
      ref,
      itemId: detail.item.id,
      selectedCollectionIds: [for (final c in detail.collections) c.id],
    );
    if (changed && context.mounted) {
      ref.read(dbRevisionProvider.notifier).bump();
    }
  }

  /// 手动给条目加标签（逗号分隔，多个一次加；已有标签复用）。
  Future<void> _addTags(BuildContext context, WidgetRef ref, Item item) async {
    final controller = TextEditingController();
    final value = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('添加标签'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 2,
          decoration: const InputDecoration(
            hintText: '例如 transformer, NLP',
            helperText: '多个标签用逗号分隔；已存在的标签会自动复用',
            helperMaxLines: 2,
          ),
          onSubmitted: (v) => Navigator.pop(dialogContext, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: const Text('添加'),
          ),
        ],
      ),
    );
    controller.dispose();
    final text = value?.trim() ?? '';
    if (text.isEmpty || !context.mounted) return;
    final names = text
        .split(RegExp(r'[,;，；]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (names.isEmpty) return;
    try {
      final db = ref.read(databaseProvider);
      for (final name in names) {
        await db.addTagToItem(item.id, name);
      }
      ref.read(dbRevisionProvider.notifier).bump();
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('添加标签失败：$e')));
      }
    }
  }

  String _formatDate(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// 共享到小组：只列我有效成员的小组（owner/editor 协作权限相同）。
  Future<void> _shareToGroup(BuildContext context, WidgetRef ref,
      ItemDetail detail, List<GroupSummary> myGroups) async {
    final writable = myGroups
        .where((g) => g.myRole == 'owner' || g.myRole == 'editor')
        .toList();
    if (writable.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('还没有加入任何小组，先去「小组」页加入或创建')));
      return;
    }
    final shared =
        await ref.read(databaseProvider).loadGroupsSharingItem(detail.item.id);
    final sharedIds = shared.map((g) => g.id).toSet();
    if (!context.mounted) return;
    final picked = await showDialog<GroupSummary>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('共享到小组'),
        children: [
          for (final g in writable)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialogContext, g),
              child: Row(
                children: [
                  Icon(sharedIds.contains(g.id)
                      ? Icons.check_circle_outline
                      : Icons.radio_button_unchecked),
                  const SizedBox(width: 12),
                  Expanded(child: Text('${g.name}（已有 ${g.itemCount} 篇）')),
                ],
              ),
            ),
        ],
      ),
    );
    if (picked == null) return;
    final ok = await ref
        .read(databaseProvider)
        .shareItemToGroup(picked.id, detail.item.id,
            userId: ref.read(currentUserIdProvider));
    ref.read(dbRevisionProvider.notifier).bump();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(ok ? '已共享到「${picked.name}」' : '共享失败（需为组内有效成员）')));
    }
  }

  Future<void> _openEdit(BuildContext context, WidgetRef ref, ItemDetail detail) async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ItemEditPage(
        itemId: detail.item.id,
        item: detail.item,
        authorsLine: detail.authors.map((a) => a.name).join(', '),
        tagsLine: detail.tags.map((t) => t.name).join(', '),
      ),
    ));
    ref.read(dbRevisionProvider.notifier).bump();
  }

  Future<void> _delete(BuildContext context, WidgetRef ref) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('移入回收站？'),
        content: const Text('条目会保留在回收站，PDF 文件不会被立即删除。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('移入')),
        ],
      ),
    );
    if (ok != true) return;
    await ref.read(databaseProvider).softDeleteItem(itemId);
    ref.read(dbRevisionProvider.notifier).bump();
    if (context.mounted) Navigator.pop(context);
  }

  Future<void> _addPdf(BuildContext context, WidgetRef ref) async {
    final picked = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const ['pdf'],
    );
    final path = picked?.path;
    if (path == null) return;
    try {
      final service = await ref.read(pdfImportServiceProvider.future);
      await service.attachToItem(File(path), itemId);
      ref.read(dbRevisionProvider.notifier).bump();
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('PDF 已添加')));
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('添加 PDF 失败：$e')));
      }
    }
  }

  /// 条目没有 PDF 时，按 DOI / arXiv ID 找一份开放获取全文。
  ///
  /// 只走公开接口，不做网页抓取：订阅期刊拿不到就明确告诉用户，
  /// 而不是失败得不明不白。
  Future<void> _fetchFullText(
      BuildContext context, WidgetRef ref, Item item) async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(const SnackBar(
      content: Text('正在查找开放获取全文…'),
      duration: Duration(minutes: 2),
    ));

    ({bool ok, String? error}) result;
    try {
      final service = await ref.read(pdfImportServiceProvider.future);
      final mailto = ref.read(settingsProvider).value?.mailto;
      result = await service.fetchFullTextForItem(item, mailto: mailto);
    } catch (e) {
      result = (ok: false, error: '获取失败：$e');
    }

    messenger.hideCurrentSnackBar();
    if (!context.mounted) return;
    if (result.ok) ref.read(dbRevisionProvider.notifier).bump();
    messenger.showSnackBar(SnackBar(
      content: Text(result.ok ? '已获取全文，可直接阅读' : (result.error ?? '未取到全文')),
      duration: const Duration(seconds: 4),
    ));
  }

  Future<void> _replacePdf(
      BuildContext context, WidgetRef ref, Attachment att) async {
    final picked = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const ['pdf'],
    );
    final path = picked?.path;
    if (path == null) return;
    try {
      final service = await ref.read(pdfImportServiceProvider.future);
      final result = await service.replaceAttachment(att.id, File(path));
      if (!context.mounted) return;
      ref.read(dbRevisionProvider.notifier).bump();
      if (!result.ok) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(result.error ?? '替换失败')));
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('替换失败：$e')));
      }
    }
  }

  Future<void> _deletePdf(
      BuildContext context, WidgetRef ref, Attachment att) async {
    final db = ref.read(databaseProvider);
    final annotationCount =
        await db.countAnnotationsForAttachment(att.id);
    if (!context.mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除附件？'),
        content: Text(
          '「${att.originalName}」及其阅读进度会被删除。'
          '${annotationCount > 0 ? '该附件上的 $annotationCount 条标注/批注也会一并删除（无法恢复）。' : ''}'
          '若没有其他条目引用同一文件，磁盘上的 PDF 也会被清理。',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final service = await ref.read(pdfImportServiceProvider.future);
      await service.deleteAttachment(att.id);
      if (!context.mounted) return;
      ref.read(dbRevisionProvider.notifier).bump();
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('删除失败：$e')));
      }
    }
  }

  Future<void> _openReader(
      BuildContext context, WidgetRef ref, Attachment att, ItemDetail detail) async {
    final store = await ref.read(fileStoreProvider.future);
    final path = store.absolutePath(att.relPath);
    if (!context.mounted) return;
    if (!File(path).existsSync()) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('PDF 文件已不存在，请用「替换文件」重新添加')));
      return;
    }
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ReaderPage(
        itemId: detail.item.id,
        attachmentId: att.id,
        filePath: path,
        title: detail.item.title,
        initialPage: detail.progress[att.id] ?? 1,
      ),
    ));
    if (!context.mounted) return;
    ref.read(dbRevisionProvider.notifier).bump();
  }

  Future<void> _addNote(BuildContext context, WidgetRef ref, int itemId) async {
    final controller = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('新建笔记'),
        content: TextField(
          controller: controller,
          maxLines: 6,
          autofocus: true,
          decoration: const InputDecoration(hintText: '纯文本笔记'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (text == null || text.trim().isEmpty) return;
    // 必须带上当前身份：加入小组后本机 id 不再是 1，用默认值会把笔记
    // 记到别人名下，详情页按当前用户过滤时刚写的笔记会"消失"。
    await ref
        .read(databaseProvider)
        .addNote(itemId, text.trim(), userId: ref.read(currentUserIdProvider));
    ref.read(dbRevisionProvider.notifier).bump();
  }
}

Color _parseUserColor(String hex) {
  final v = int.tryParse(hex.replaceFirst('#', ''), radix: 16);
  return v == null ? const Color(0xFF1E4FA8) : Color(0xFF000000 | v);
}

class _AttachmentTile extends StatelessWidget {
  const _AttachmentTile({
    required this.attachment,
    required this.lastPage,
    required this.onOpen,
    required this.onReplace,
    required this.onDelete,
  });

  final Attachment attachment;
  final int lastPage;
  final VoidCallback onOpen;
  final VoidCallback onReplace;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final total = attachment.pageCount ?? 0;
    final progress = total > 0 ? (lastPage / total).clamp(0.0, 1.0) : 0.0;
    return Card(
      child: ListTile(
        onTap: onOpen,
        leading: const Icon(Icons.picture_as_pdf_outlined),
        title: Text(attachment.originalName, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(total > 0
                ? '$total 页 · ${(progress * 100).toStringAsFixed(0)}% 已读'
                : '页数未知'),
            if (total > 0) ...[
              const SizedBox(height: 6),
              ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(value: progress, minHeight: 3),
              ),
            ],
          ],
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.chevron_right),
            PopupMenuButton<String>(
              tooltip: '附件操作',
              icon: const Icon(Icons.more_vert, size: 20),
              onSelected: (value) {
                if (value == 'replace') {
                  onReplace();
                } else if (value == 'delete') {
                  onDelete();
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'replace', child: Text('替换文件')),
                PopupMenuItem(value: 'delete', child: Text('删除附件')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _MetaRow extends StatelessWidget {
  const _MetaRow({required this.icon, required this.label, this.selectable = false});

  final IconData icon;
  final String label;
  final bool selectable;

  @override
  Widget build(BuildContext context) {
    if (label.trim().isEmpty) return const SizedBox.shrink();
    final style = Theme.of(context)
        .textTheme
        .bodySmall
        ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 15, color: Theme.of(context).colorScheme.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: selectable
                ? SelectableText(label, style: style)
                : Text(label, style: style),
          ),
        ],
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: Theme.of(context)
          .textTheme
          .titleSmall
          ?.copyWith(fontWeight: FontWeight.w500),
    );
  }
}

class _HintCard extends StatelessWidget {
  const _HintCard({
    required this.text,
    required this.actionLabel,
    required this.onAction,
    this.secondaryLabel,
    this.secondaryAction,
  });

  final String text;
  final String actionLabel;
  final VoidCallback onAction;
  final String? secondaryLabel;
  final VoidCallback? secondaryAction;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
            color: Theme.of(context).colorScheme.outlineVariant, width: 0.6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text, style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton(onPressed: onAction, child: Text(actionLabel)),
              if (secondaryLabel != null && secondaryAction != null)
                FilledButton.tonal(
                  onPressed: secondaryAction,
                  child: Text(secondaryLabel!),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
