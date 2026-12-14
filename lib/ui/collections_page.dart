import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';


import '../data/library_queries.dart';
import '../data/models.dart';
import '../data/mutations.dart';
import '../providers.dart';
import 'collection_pickers.dart';
import 'widgets/prompt_dialog.dart';

class CollectionsPage extends ConsumerWidget {
  const CollectionsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tree = ref.watch(collectionTreeProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('集合')),
      body: tree.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('加载失败：$e')),
        data: (roots) {
          if (roots.isEmpty) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.folder_open,
                      size: 40, color: Theme.of(context).colorScheme.outline),
                  const SizedBox(height: 12),
                  const Text('还没有集合'),
                  const SizedBox(height: 6),
                  Text('集合可以嵌套，用于按主题归类文献',
                      style: Theme.of(context).textTheme.bodySmall),
                ],
              ),
            );
          }
          return ListView(
            children: [
              for (final root in roots) _CollectionTile(node: root, depth: 0),
              const SizedBox(height: 80),
            ],
          );
        },
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _create(context, ref, null),
        icon: const Icon(Icons.create_new_folder_outlined),
        label: const Text('新建集合'),
      ),
    );
  }

  Future<void> _create(BuildContext context, WidgetRef ref, int? parentId) async {
    final name = await promptForName(context, title: '新建集合', confirmLabel: '创建');
    if (name == null) return;
    await ref.read(databaseProvider).createCollection(name, parentId: parentId);
    ref.read(dbRevisionProvider.notifier).bump();
  }
}

class _CollectionTile extends ConsumerWidget {
  const _CollectionTile({required this.node, required this.depth});

  final CollectionNode node;
  final int depth;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final children = node.children;
    final title = Row(
      children: [
        Icon(
          children.isEmpty ? Icons.folder_outlined : Icons.folder,
          size: 18,
          color: scheme.onSurfaceVariant,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(node.name,
              maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        Text('${node.itemCount}',
            style: Theme.of(context)
                .textTheme
                .labelSmall
                ?.copyWith(color: scheme.onSurfaceVariant)),
      ],
    );

    return Padding(
      padding: EdgeInsets.only(left: depth * 16.0),
      child: children.isEmpty
          ? ListTile(
              contentPadding: const EdgeInsets.only(left: 16, right: 8),
              title: title,
              onTap: () => _filterByCollection(context, ref),
              trailing: _menu(context, ref, node),
            )
          : ExpansionTile(
              tilePadding: const EdgeInsets.only(left: 16, right: 8),
              childrenPadding: EdgeInsets.zero,
              title: title,
              trailing: _menu(context, ref, node),
              children: [
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.only(left: 16.0 + 16, right: 8),
                  title: Text('查看此集合的文献',
                      style: Theme.of(context).textTheme.bodySmall),
                  onTap: () => _filterByCollection(context, ref),
                ),
                for (final child in children)
                  _CollectionTile(node: child, depth: depth + 1),
              ],
            ),
    );
  }

  void _filterByCollection(BuildContext context, WidgetRef ref) {
    ref.read(itemQueryProvider.notifier).selectCollection(node.id);
    ref.read(homeTabProvider.notifier).select(0);
  }

  Widget _menu(BuildContext context, WidgetRef ref, CollectionNode node) {
    return PopupMenuButton<String>(
      icon: const Icon(Icons.more_horiz, size: 20),
      onSelected: (value) async {
        final db = ref.read(databaseProvider);
        switch (value) {
          case 'items':
            if (context.mounted) {
              await Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => CollectionItemsPage(
                  collectionId: node.id,
                  collectionName: node.name,
                ),
              ));
            }
          case 'child':
            final name = await promptForName(context,
                title: '新建子集合');
            if (name != null) await db.createCollection(name, parentId: node.id);
          case 'rename':
            final name = await promptForName(context,
                title: '重命名', initial: node.name);
            if (name != null) await db.renameCollection(node.id, name);
          case 'move':
            await _moveDialog(context, ref, node);
          case 'delete':
            final ok = await _confirmDelete(context, node);
            if (ok) await db.deleteCollection(node.id);
        }
        ref.read(dbRevisionProvider.notifier).bump();
      },
      itemBuilder: (_) => const [
        PopupMenuItem(value: 'items', child: Text('批量添加 / 管理文献…')),
        PopupMenuItem(value: 'child', child: Text('新建子集合')),
        PopupMenuItem(value: 'rename', child: Text('重命名')),
        PopupMenuItem(value: 'move', child: Text('移动到…')),
        PopupMenuItem(value: 'delete', child: Text('删除集合')),
      ],
    );
  }

  Future<bool> _confirmDelete(BuildContext context, CollectionNode node) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text('删除「${node.name}」？'),
        content: const Text('子集合会一并删除，文献本身保留（变为未归类）。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true), child: const Text('删除')),
        ],
      ),
    );
    return ok ?? false;
  }

  Future<void> _moveDialog(
      BuildContext context, WidgetRef ref, CollectionNode node) async {
    final db = ref.read(databaseProvider);
    final blocked = await db.collectionSubtreeIds(node.id);
    final all = await db.allCollections();
    if (!context.mounted) return;
    final candidates = all.where((c) => !blocked.contains(c.id)).toList();
    final target = await showModalBottomSheet<int?>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => ListView(
        padding: const EdgeInsets.only(bottom: 24),
        shrinkWrap: true,
        children: [
          ListTile(
            leading: const Icon(Icons.vertical_align_top),
            title: const Text('移到根目录'),
            onTap: () => Navigator.pop(sheetContext, -1),
          ),
          const Divider(height: 1),
          for (final c in candidates)
            ListTile(
              leading: const Icon(Icons.folder_outlined),
              title: Text(c.name),
              onTap: () => Navigator.pop(sheetContext, c.id),
            ),
        ],
      ),
    );
    if (target == null) return;
    final ok = await db.moveCollection(node.id, target == -1 ? null : target);
    if (!ok && context.mounted) {
      // 递归 CTE 检出循环后拒绝移动，这里给用户明确反馈。
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('不能把集合移动到它自己的子集合下')),
      );
    }
  }
}
