import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/mutations.dart';
import '../providers.dart';
import 'widgets/prompt_dialog.dart';

class TagsPage extends ConsumerWidget {
  const TagsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tags = ref.watch(tagsProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('标签')),
      body: tags.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('加载失败：$e')),
        data: (list) {
          if (list.isEmpty) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.label_outline,
                      size: 40, color: Theme.of(context).colorScheme.outline),
                  const SizedBox(height: 12),
                  const Text('还没有标签'),
                  const SizedBox(height: 6),
                  Text('导入时会自动创建，也可以在条目详情中添加',
                      style: Theme.of(context).textTheme.bodySmall),
                ],
              ),
            );
          }
          return ListView.separated(
            itemCount: list.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, i) {
              final tag = list[i];
              return ListTile(
                leading: const Icon(Icons.label_outline, size: 20),
                title: Text(tag.name),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('${tag.count}',
                        style: Theme.of(context).textTheme.labelMedium),
                    const SizedBox(width: 8),
                    PopupMenuButton<String>(
                      icon: const Icon(Icons.more_horiz, size: 20),
                      onSelected: (value) async {
                        final db = ref.read(databaseProvider);
                        if (value == 'rename') {
                          final name = await promptForName(
                            context,
                            title: '重命名标签',
                            initial: tag.name,
                          );
                          if (name != null) await db.renameTag(tag.id, name);
                        } else if (value == 'delete') {
                          await db.deleteTag(tag.id);
                        }
                        ref.read(dbRevisionProvider.notifier).bump();
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'rename', child: Text('重命名')),
                        PopupMenuItem(value: 'delete', child: Text('删除标签')),
                      ],
                    ),
                  ],
                ),
                onTap: () {
                  ref.read(itemQueryProvider.notifier).selectTag(tag.id);
                  ref.read(homeTabProvider.notifier).select(0);
                },
              );
            },
          );
        },
      ),
    );
  }
}
