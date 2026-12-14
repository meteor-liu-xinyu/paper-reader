import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';


import '../data/library_queries.dart';
import '../data/models.dart';
import '../data/mutations.dart';
import '../providers.dart';
import 'collection_pickers.dart';
import 'import_page.dart';
import 'item_detail_page.dart';
import 'reader_page.dart';
import 'widgets/item_tile.dart';

class LibraryPage extends ConsumerStatefulWidget {
  const LibraryPage({super.key});

  @override
  ConsumerState<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends ConsumerState<LibraryPage> {
  final _searchController = TextEditingController();
  Timer? _debounce;

  @override
  void dispose() {
    _debounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _onSearchChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 280), () {
      ref.read(itemQueryProvider.notifier).search(value);
    });
  }

  @override
  Widget build(BuildContext context) {
    final query = ref.watch(itemQueryProvider);
    final items = ref.watch(itemListProvider);
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: Text('文献库${items.value == null ? '' : '  ${items.value!.length}'}'),
        actions: [
          if (query.collectionId != null)
            IconButton(
              icon: const Icon(Icons.playlist_add),
              tooltip: '管理此集合文献（批量加入/移出）',
              onPressed: () => _openCollectionItems(context, ref),
            ),
          PopupMenuButton<ItemSort>(
            icon: const Icon(Icons.sort),
            initialValue: query.sort,
            tooltip: '排序',
            onSelected: (s) => ref.read(itemQueryProvider.notifier).setSort(s),
            itemBuilder: (_) => const [
              PopupMenuItem(value: ItemSort.addedDesc, child: Text('最近添加')),
              PopupMenuItem(value: ItemSort.addedAsc, child: Text('最早添加')),
              PopupMenuItem(value: ItemSort.yearDesc, child: Text('年份倒序')),
              PopupMenuItem(value: ItemSort.titleAsc, child: Text('标题字母序')),
            ],
          ),
          IconButton(
            icon: const Icon(Icons.filter_list),
            tooltip: '筛选',
            onPressed: () => _openFilters(context, ref),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: TextField(
              controller: _searchController,
              onChanged: _onSearchChanged,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: '搜索标题或摘要',
                prefixIcon: const Icon(Icons.search, size: 20),
                suffixIcon: _searchController.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () {
                          _searchController.clear();
                          ref.read(itemQueryProvider.notifier).search('');
                        },
                      ),
              ),
            ),
          ),
          if (_activeFilterChips(context, ref, query).isNotEmpty)
            SizedBox(
              height: 40,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                children: _activeFilterChips(context, ref, query),
              ),
            ),
          Expanded(
            child: items.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (e, _) => _ErrorPane(message: '$e'),
              data: (list) {
                // 无筛选时给"继续阅读"留一个入口：续读必须零操作才能算续读。
                final recent = query.hasFilters
                    ? const <ItemSummary>[]
                    : (ref.watch(recentReadingProvider).value ?? const <ItemSummary>[]);
                final showResume = recent.isNotEmpty;

                if (list.isEmpty) {
                  return _EmptyPane(
                    hasFilters: query.hasFilters,
                    onClear: () {
                      _searchController.clear();
                      ref.read(itemQueryProvider.notifier).setQuery(const ItemQuery());
                    },
                  );
                }
                final rowCount = list.length + (showResume ? 1 : 0);
                return ListView.builder(
                  itemCount: rowCount,
                  itemBuilder: (context, i) {
                    if (showResume && i == 0) {
                      return _ResumeStrip(
                        items: recent,
                        onOpen: (item) => _resume(context, ref, item),
                      );
                    }
                    final item = list[showResume ? i - 1 : i];
                    return Column(
                      children: [
                        ItemTile(
                          item: item,
                          onTap: () => _openDetail(context, ref, item.id),
                          onLongPress: () => _openActions(context, ref, item),
                        ),
                        if (i < rowCount - 1)
                          Divider(
                            height: 0.6,
                            thickness: 0.6,
                            color: theme.colorScheme.outlineVariant,
                          ),
                      ],
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const ImportPage()),
        ),
        icon: const Icon(Icons.add),
        label: const Text('导入'),
      ),
    );
  }

  List<Widget> _activeFilterChips(
      BuildContext context, WidgetRef ref, ItemQuery query) {
    final chips = <Widget>[];
    final notifier = ref.read(itemQueryProvider.notifier);

    if (query.collectionId != null) {
      chips.add(_chip('集合筛选', () => notifier.selectCollection(null)));
    }
    if (query.tagId != null) {
      chips.add(_chip('标签筛选', () => notifier.selectTag(null)));
    }
    if (query.authorId != null) {
      chips.add(_chip('作者筛选', () => notifier.selectAuthor(null)));
    }
    if (query.readingStatus != null) {
      chips.add(_chip(readingStatusLabel(query.readingStatus!),
          () => notifier.setStatus(null)));
    }
    if (query.metadataStatus != null) {
      chips.add(_chip(metadataStatusLabel(query.metadataStatus!),
          () => notifier.setMetadataStatus(null)));
    }
    if (chips.isEmpty) return const [];
    chips.add(Padding(
      padding: const EdgeInsets.only(left: 4),
      child: TextButton(
        onPressed: notifier.clearFacets,
        child: const Text('全部清除'),
      ),
    ));
    return chips;
  }

  Widget _chip(String label, VoidCallback onDeleted) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: InputChip(
        label: Text(label),
        onDeleted: onDeleted,
        visualDensity: VisualDensity.compact,
      ),
    );
  }

  Future<void> _openDetail(BuildContext context, WidgetRef ref, int id) async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => ItemDetailPage(itemId: id)),
    );
    ref.read(dbRevisionProvider.notifier).bump();
  }

  /// 直接从列表续读：打开"我最近读过的附件"，跳到上次页码。
  Future<void> _resume(BuildContext context, WidgetRef ref, ItemSummary item) async {
    final db = ref.read(databaseProvider);
    final userId = ref.read(currentUserIdProvider);
    final detail = await db.loadItemDetail(item.id, userId: userId);
    if (detail == null || detail.attachments.isEmpty) {
      if (context.mounted) await _openDetail(context, ref, item.id);
      return;
    }
    // 条目可能挂了正文 + 补充材料两份 PDF，要回到真正在读的那一份。
    // 之前固定取 first，用户读第二份时点续读会打开第一份并显示第 1 页。
    final lastAttachmentId =
        await db.lastReadAttachmentId(item.id, userId: userId);
    final att = detail.attachments.firstWhere(
      (a) => a.id == lastAttachmentId,
      orElse: () => detail.attachments.first,
    );
    final store = await ref.read(fileStoreProvider.future);
    if (!context.mounted) return;
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ReaderPage(
        itemId: detail.item.id,
        attachmentId: att.id,
        filePath: store.absolutePath(att.relPath),
        title: detail.item.title,
        initialPage: detail.progress[att.id] ?? 1,
      ),
    ));
    ref.read(dbRevisionProvider.notifier).bump();
  }

  Future<void> _openFilters(BuildContext context, WidgetRef ref) async {
    final query = ref.read(itemQueryProvider);
    final notifier = ref.read(itemQueryProvider.notifier);
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setState) => ListView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          shrinkWrap: true,
          children: [
            Text('阅读状态', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final entry in const {
                  'unread': '未读',
                  'reading': '在读',
                  'read': '已读',
                }.entries)
                  FilterChip(
                    label: Text(entry.value),
                    selected: query.readingStatus == entry.key,
                    onSelected: (v) {
                      notifier.setStatus(v ? entry.key : null);
                      setState(() {});
                    },
                  ),
              ],
            ),
            const SizedBox(height: 20),
            Text('元数据', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final entry in const {
                  'complete': '完整',
                  'partial': '待补全',
                  'none': '未识别',
                }.entries)
                  FilterChip(
                    label: Text(entry.value),
                    selected: query.metadataStatus == entry.key,
                    onSelected: (v) {
                      notifier.setMetadataStatus(v ? entry.key : null);
                      setState(() {});
                    },
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 从「集合筛选」状态进入批量管理页：勾选批量加入，取消勾选批量移出。
  Future<void> _openCollectionItems(BuildContext context, WidgetRef ref) async {
    final cid = ref.read(itemQueryProvider).collectionId;
    if (cid == null) return;
    final all = await ref.read(databaseProvider).allCollections();
    var name = '集合';
    for (final c in all) {
      if (c.id == cid) {
        name = c.name;
        break;
      }
    }
    if (!context.mounted) return;
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => CollectionItemsPage(
        collectionId: cid,
        collectionName: name,
      ),
    ));
    if (context.mounted) ref.read(dbRevisionProvider.notifier).bump();
  }

  Future<void> _openActions(BuildContext context, WidgetRef ref, ItemSummary item) async {
    final db = ref.read(databaseProvider);
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(item.title, maxLines: 2, overflow: TextOverflow.ellipsis),
              subtitle: Text('长按操作 · ID ${item.id}'),
            ),
            const Divider(height: 1),
            for (final entry in const {
              'unread': '标记未读',
              'reading': '标记在读',
              'read': '标记已读',
            }.entries)
              ListTile(
                leading: Icon(entry.key == 'read'
                    ? Icons.check_circle_outline
                    : Icons.circle_outlined),
                title: Text(entry.value),
                onTap: () async {
                  await db.setReadingStatus(item.id, entry.key);
                  if (sheetContext.mounted) Navigator.pop(sheetContext);
                  ref.read(dbRevisionProvider.notifier).bump();
                },
              ),
            ListTile(
              leading: const Icon(Icons.folder_open),
              title: const Text('加入集合…'),
              onTap: () async {
                if (sheetContext.mounted) Navigator.pop(sheetContext);
                await Future<void>.delayed(const Duration(milliseconds: 180));
                if (!context.mounted) return;
                final detail = await db.loadItemDetail(item.id,
                    userId: ref.read(currentUserIdProvider));
                if (!context.mounted) return;
                final changed = await showItemCollectionsSheet(
                  context,
                  ref,
                  itemId: item.id,
                  selectedCollectionIds: [
                    for (final c in detail?.collections ?? const []) c.id,
                  ],
                );
                if (changed) ref.read(dbRevisionProvider.notifier).bump();
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('移入回收站'),
              onTap: () async {
                await db.softDeleteItem(item.id);
                if (sheetContext.mounted) Navigator.pop(sheetContext);
                ref.read(dbRevisionProvider.notifier).bump();
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// 横向"继续阅读"条。只显示最近翻过的 6 条，避免占满首屏。
class _ResumeStrip extends StatelessWidget {
  const _ResumeStrip({required this.items, required this.onOpen});

  final List<ItemSummary> items;
  final void Function(ItemSummary item) onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final shown = items.take(6).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
          child: Row(
            children: [
              Icon(Icons.history, size: 16, color: scheme.onSurfaceVariant),
              const SizedBox(width: 6),
              Text('继续阅读',
                  style: theme.textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w500)),
            ],
          ),
        ),
        SizedBox(
          height: 96,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: shown.length,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (context, i) {
              final item = shown[i];
              return SizedBox(
                width: 232,
                child: Card(
                  margin: EdgeInsets.zero,
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => onOpen(item),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Text(
                              item.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                  fontWeight: FontWeight.w500, height: 1.3),
                            ),
                          ),
                          const SizedBox(height: 6),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(2),
                            child: LinearProgressIndicator(
                              value: item.progress,
                              minHeight: 3,
                              backgroundColor: scheme.surfaceContainerHighest,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            item.totalPages > 0
                                ? '第 ${item.lastPage}/${item.totalPages} 页'
                                : '未开始',
                            style: theme.textTheme.labelSmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        Divider(
          height: 20,
          thickness: 0.6,
          color: scheme.outlineVariant,
        ),
      ],
    );
  }
}

class _EmptyPane extends StatelessWidget {
  const _EmptyPane({required this.hasFilters, required this.onClear});

  final bool hasFilters;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(hasFilters ? Icons.filter_alt_off : Icons.library_books_outlined,
                size: 40, color: scheme.outline),
            const SizedBox(height: 12),
            Text(hasFilters ? '没有符合条件的文献' : '文献库还是空的',
                style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 6),
            Text(
              hasFilters ? '试试放宽筛选条件' : '点右下角「导入」，支持 DOI、arXiv 与本地 PDF',
              textAlign: TextAlign.center,
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
            if (hasFilters) ...[
              const SizedBox(height: 12),
              OutlinedButton(onPressed: onClear, child: const Text('清除筛选')),
            ],
          ],
        ),
      ),
    );
  }
}

class _ErrorPane extends StatelessWidget {
  const _ErrorPane({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Text('查询失败：$message',
            style: TextStyle(color: Theme.of(context).colorScheme.error)),
      ),
    );
  }
}
