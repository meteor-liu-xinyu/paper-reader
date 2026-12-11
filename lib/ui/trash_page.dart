import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/mutations.dart';
import '../providers.dart';
import 'widgets/item_tile.dart';

class TrashPage extends ConsumerWidget {
  const TrashPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final trash = ref.watch(trashProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('回收站')),
      body: trash.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('加载失败：$e')),
        data: (list) {
          if (list.isEmpty) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.delete_outline,
                      size: 40, color: Theme.of(context).colorScheme.outline),
                  const SizedBox(height: 12),
                  const Text('回收站是空的'),
                ],
              ),
            );
          }
          return ListView.separated(
            itemCount: list.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, i) {
              final item = list[i];
              return ListTile(
                title: Text(item.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                subtitle: Text(item.metadataStatus == 'complete'
                    ? '元数据完整'
                    : metadataStatusLabel(item.metadataStatus)),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: '恢复',
                      icon: const Icon(Icons.restore),
                      onPressed: () async {
                        await ref.read(databaseProvider).restoreItem(item.id);
                        ref.read(dbRevisionProvider.notifier).bump();
                      },
                    ),
                    IconButton(
                      tooltip: '彻底删除',
                      icon: const Icon(Icons.delete_forever),
                      onPressed: () => _purge(context, ref, item.id),
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }

  Future<void> _purge(BuildContext context, WidgetRef ref, int id) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('彻底删除？'),
        content: const Text('条目及其关联记录、PDF 文件都会删除，无法恢复。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('删除')),
        ],
      ),
    );
    if (ok != true) return;

    final db = ref.read(databaseProvider);
    // 先删行、再删文件：反序会产生"有行无文件"的悬空引用。
    final paths = await db.purgeItem(id);
    final store = await ref.read(fileStoreProvider.future);
    for (final rel in paths) {
      await store.delete(rel);
    }
    ref.read(dbRevisionProvider.notifier).bump();
  }
}
