import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/database.dart';
import '../data/library_queries.dart';
import '../data/models.dart';
import '../data/mutations.dart';
import '../providers.dart';
import 'widgets/prompt_dialog.dart';

/// 打开「把条目加入哪些集合」的多选面板；返回是否有改动。
Future<bool> showItemCollectionsSheet(
  BuildContext context,
  WidgetRef ref, {
  required int itemId,
  required List<int> selectedCollectionIds,
}) async {
  final changed = await showModalBottomSheet<bool>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) => _ItemCollectionsSheet(
      itemId: itemId,
      initialSelected: selectedCollectionIds.toSet(),
    ),
  );
  return changed == true;
}

class _ItemCollectionsSheet extends ConsumerStatefulWidget {
  const _ItemCollectionsSheet({
    required this.itemId,
    required this.initialSelected,
  });

  final int itemId;
  final Set<int> initialSelected;

  @override
  ConsumerState<_ItemCollectionsSheet> createState() =>
      _ItemCollectionsSheetState();
}

class _ItemCollectionsSheetState extends ConsumerState<_ItemCollectionsSheet> {
  List<({Collection c, int depth})> _collections = const [];
  late final Set<int> _selected = {...widget.initialSelected};
  bool _loading = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final all = await ref.read(databaseProvider).allCollections();
    if (!mounted) return;
    setState(() {
      _collections = _flattenCollections(all);
      _loading = false;
    });
  }

  Future<void> _create() async {
    final name = await promptForName(
      context,
      title: '新建集合并加入',
      confirmLabel: '创建并加入',
    );
    if (name == null || !mounted) return;
    try {
      final id = await ref.read(databaseProvider).createCollection(name);
      if (!mounted) return;
      setState(() => _selected.add(id));
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('新建集合失败：$e')));
      }
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final db = ref.read(databaseProvider);
      final initial = widget.initialSelected;
      for (final id in _selected.difference(initial)) {
        await db.addItemToCollection(widget.itemId, id);
      }
      for (final id in initial.difference(_selected)) {
        await db.removeItemFromCollection(widget.itemId, id);
      }
      if (!mounted) return;
      Navigator.of(context).pop(_selected.length != initial.length ||
          !_selected.containsAll(initial));
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('保存失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final maxHeight = MediaQuery.sizeOf(context).height * 0.62;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text('加入集合', style: theme.textTheme.titleMedium),
                const Spacer(),
                Text('已选 ${_selected.length} 个',
                    style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant)),
              ],
            ),
            const SizedBox(height: 8),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_collections.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 18),
                child: Text(
                  '还没有集合；点左下角「新建集合」可直接创建一个并加入。',
                  style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant),
                ),
              )
            else
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxHeight),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final entry in _collections)
                      CheckboxListTile(
                        value: _selected.contains(entry.c.id),
                        visualDensity: VisualDensity.compact,
                        contentPadding:
                            EdgeInsets.only(left: entry.depth * 18.0),
                        title: Row(
                          children: [
                            Icon(
                              entry.c.parentId == null
                                  ? Icons.folder_outlined
                                  : Icons.subdirectory_arrow_right,
                              size: 18,
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(entry.c.name,
                                  maxLines: 1, overflow: TextOverflow.ellipsis),
                            ),
                          ],
                        ),
                        onChanged: (v) => setState(() {
                          if (v == true) {
                            _selected.add(entry.c.id);
                          } else {
                            _selected.remove(entry.c.id);
                          }
                        }),
                      ),
                  ],
                ),
              ),
            const SizedBox(height: 8),
            Row(
              children: [
                TextButton.icon(
                  onPressed: _saving ? null : _create,
                  icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                  label: const Text('新建集合'),
                ),
                const Spacer(),
                TextButton(
                  onPressed: _saving ? null : () => Navigator.of(context).pop(false),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 4),
                FilledButton(
                  onPressed: _saving ? null : _save,
                  child: _saving
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('保存'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

List<({Collection c, int depth})> _flattenCollections(List<Collection> all) {
  final ids = all.map((c) => c.id).toSet();
  final byParent = <int?, List<Collection>>{};
  for (final c in all) {
    final key = (c.parentId != null && ids.contains(c.parentId)) ? c.parentId : null;
    byParent.putIfAbsent(key, () => []).add(c);
  }
  final out = <({Collection c, int depth})>[];
  void walk(int? parent, int depth) {
    for (final c in byParent[parent] ?? const <Collection>[]) {
      out.add((c: c, depth: depth));
      walk(c.id, depth + 1);
    }
  }

  walk(null, 0);
  return out;
}

/// 某个集合的文献管理页：勾选批量加入，取消勾选批量移出。
class CollectionItemsPage extends ConsumerStatefulWidget {
  const CollectionItemsPage({
    super.key,
    required this.collectionId,
    required this.collectionName,
  });

  final int collectionId;
  final String collectionName;

  @override
  ConsumerState<CollectionItemsPage> createState() =>
      _CollectionItemsPageState();
}

class _CollectionItemsPageState extends ConsumerState<CollectionItemsPage> {
  final _searchController = TextEditingController();
  List<ItemSummary> _items = const [];
  Set<int> _members = const {};
  late Set<int> _selected = {};
  bool _loading = true;
  bool _saving = false;
  String? _error;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final db = ref.read(databaseProvider);
      final userId = ref.read(currentUserIdProvider);
      final items =
          await db.watchItemSummaries(const ItemQuery(), userId: userId).first;
      final members = await db.itemIdsInCollection(widget.collectionId);
      if (!mounted) return;
      setState(() {
        _items = items;
        _members = members;
        final displayed = items.map((i) => i.id).toSet();
        _selected = members.intersection(displayed);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  List<ItemSummary> get _filtered {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return _items;
    return _items.where((item) {
      return item.title.toLowerCase().contains(q) ||
          (item.authorsText ?? '').toLowerCase().contains(q) ||
          (item.venue ?? '').toLowerCase().contains(q) ||
          (item.tagsText ?? '').toLowerCase().contains(q);
    }).toList();
  }

  void _toggleAll(bool select) {
    final ids = _filtered.map((i) => i.id);
    setState(() {
      if (select) {
        _selected.addAll(ids);
      } else {
        _selected.removeAll(ids);
      }
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final db = ref.read(databaseProvider);
      final displayed = _items.map((i) => i.id).toSet();
      final initialMembers = _members.intersection(displayed);
      final toAdd = _selected.difference(_members);
      final toRemove = initialMembers.difference(_selected);
      for (final id in toAdd) {
        await db.addItemToCollection(id, widget.collectionId);
      }
      for (final id in toRemove) {
        await db.removeItemFromCollection(id, widget.collectionId);
      }
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      Navigator.of(context).pop(true);
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          content: Text(toAdd.isEmpty && toRemove.isEmpty
              ? '集合没有变化'
              : '已更新集合：加入 ${toAdd.length} 篇、移出 ${toRemove.length} 篇'),
        ));
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('保存失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final filtered = _filtered;
    return Scaffold(
      appBar: AppBar(title: const Text('管理集合文献')),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
            color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('集合「${widget.collectionName}」',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall),
                const SizedBox(height: 3),
                Text(
                  '勾选要加入的文献，取消勾选会从本集合移出（不会删除文献）。',
                  style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: TextField(
              controller: _searchController,
              onChanged: (v) => setState(() => _query = v),
              decoration: InputDecoration(
                hintText: '按标题 / 作者 / 期刊 / 标签筛选',
                prefixIcon: const Icon(Icons.search, size: 20),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () {
                          _searchController.clear();
                          setState(() => _query = '');
                        },
                      ),
              ),
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text('加载失败：$_error'),
                        ),
                      )
                    : _items.isEmpty
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(24),
                              child: Text(
                                '文献库还没有条目，先去导入文献再回来加入集合。',
                                textAlign: TextAlign.center,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant),
                              ),
                            ),
                          )
                        : filtered.isEmpty
                            ? Center(
                                child: Text('没有匹配的文献',
                                    style: theme.textTheme.bodyMedium),
                              )
                            : ListView.separated(
                                padding: const EdgeInsets.fromLTRB(4, 4, 4, 12),
                                itemCount: filtered.length,
                                separatorBuilder: (_, _) =>
                                    const Divider(height: 1),
                                itemBuilder: (context, i) {
                                  final item = filtered[i];
                                  final checked = _selected.contains(item.id);
                                  return CheckboxListTile(
                                    value: checked,
                                    controlAffinity:
                                        ListTileControlAffinity.leading,
                                    visualDensity: VisualDensity.compact,
                                    title: Text(
                                      item.title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.bodyMedium
                                          ?.copyWith(height: 1.35),
                                    ),
                                    subtitle: _itemSubtitle(item) == null
                                        ? null
                                        : Text(_itemSubtitle(item)!,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.labelSmall
                                                ?.copyWith(
                                                    color: theme
                                                        .colorScheme
                                                        .onSurfaceVariant)),
                                    onChanged: _saving
                                        ? null
                                        : (v) => setState(() {
                                              if (v == true) {
                                                _selected.add(item.id);
                                              } else {
                                                _selected.remove(item.id);
                                              }
                                            }),
                                  );
                                },
                              ),
          ),
        ],
      ),
      bottomNavigationBar: _loading || _error != null || _items.isEmpty
          ? null
          : SafeArea(
              child: Container(
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  boxShadow: const [
                    BoxShadow(
                        color: Color(0x1A000000),
                        blurRadius: 8,
                        offset: Offset(0, -2)),
                  ],
                ),
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                child: Row(
                  children: [
                    TextButton(
                      onPressed: _saving ? null : () => _toggleAll(true),
                      child: const Text('全选'),
                    ),
                    TextButton(
                      onPressed: _saving ? null : () => _toggleAll(false),
                      child: const Text('清空'),
                    ),
                    const Spacer(),
                    Text('已选 ${_selected.length} / ${_items.length}',
                        style: theme.textTheme.labelSmall),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      onPressed: _saving ? null : _save,
                      icon: const Icon(Icons.check, size: 18),
                      label: Text(_saving ? '保存中…' : '保存'),
                    ),
                  ],
                ),
              ),
            ),
    );
  }

  String? _itemSubtitle(ItemSummary item) {
    final parts = <String>[
      if ((item.authorsText ?? '').trim().isNotEmpty)
        _shortAuthors(item.authorsText!),
      if (item.year != null) '${item.year}',
      if ((item.venue ?? '').trim().isNotEmpty) item.venue!,
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  String _shortAuthors(String raw) {
    final parts = raw
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (parts.length <= 3) return parts.join(', ');
    return '${parts.take(3).join(', ')} 等';
  }
}
