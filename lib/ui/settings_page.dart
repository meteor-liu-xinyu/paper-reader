import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/device_name.dart';
import '../data/local_identity.dart';
import '../data/models.dart';
import '../data/settings_store.dart';
import '../providers.dart';
import 'trash_page.dart';

class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          const _IdentityCard(),
          const SizedBox(height: 16),
          const _StatusCard(),
          const SizedBox(height: 16),
          const _ActivityFeedCard(),
          const SizedBox(height: 8),
          Card(
            child: ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('回收站'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const TrashPage()),
              ),
            ),
          ),
          const SizedBox(height: 16),
          const _DangerCard(),
          const SizedBox(height: 16),
          Text(
            '文献与标注只保存在本机。局域网协作由你在「共读小组」里主动开启，'
            '数据只在同一 Wi-Fi 的成员之间流转。',
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  height: 1.5,
                ),
          ),
        ],
      ),
    );
  }
}

/// 本机身份只读展示：单机阶段只有一个用户，标注、进度与笔记都归他。
///
/// 名字默认取设备名（`Pixel 7`、`SM-G991B`）。两台设备都叫「我」时，组里
/// 会出现两个「我」，看不出谁是谁。
class _IdentityCard extends ConsumerWidget {
  const _IdentityCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final name = ref.watch(localIdentityNameProvider).value ?? kLocalUserName;
    return Card(
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: _hexColor(kLocalUserColor),
          child: Text(
            name.characters.take(1).toString(),
            style: const TextStyle(color: Colors.white),
          ),
        ),
        title: Text(name),
        subtitle: Text(
          '本机身份 · 标注、进度与笔记都记在这里',
          style: theme.textTheme.labelSmall
              ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
      ),
    );
  }
}

/// 全局活动流：跨组聚合，验证 activities 表与可见性过滤。
class _ActivityFeedCard extends ConsumerWidget {
  const _ActivityFeedCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final feed = ref.watch(activityFeedProvider);
    final theme = Theme.of(context);
    final list = feed.value ?? const <ActivityView>[];

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.timeline_outlined, size: 18),
                const SizedBox(width: 8),
                Text('最近活动',
                    style: theme.textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w500)),
              ],
            ),
            const SizedBox(height: 8),
            if (list.isEmpty)
              Text('暂无活动记录',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant))
            else
              for (final a in list.take(8))
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                          '${a.createdAt.month}/${a.createdAt.day} '
                          '${a.createdAt.hour.toString().padLeft(2, '0')}:${a.createdAt.minute.toString().padLeft(2, '0')}',
                          style: theme.textTheme.labelSmall
                              ?.copyWith(color: theme.colorScheme.outline)),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text('${a.actorName} ${a.summary}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall),
                      ),
                    ],
                  ),
                ),
          ],
        ),
      ),
    );
  }
}

/// 危险区：清库。放在页面最下面，和前几项隔开，避免误触。
///
/// 恢复出厂不是"删几个文件"：数据库要整库清空并重建本机身份，PDF 目录要
/// 一起删（留着只会变成查不到的孤儿文件），设置要归零（`localUserId` 必须
/// 回到 1，否则清库后指向一个不存在的身份），正在跑的组主服务要先停掉，
/// 否则它会把请求写进刚清空的新库。
class _DangerCard extends ConsumerWidget {
  const _DangerCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      child: ListTile(
        leading: Icon(Icons.delete_forever_outlined, color: scheme.error),
        title: Text('清除全部数据', style: TextStyle(color: scheme.error)),
        subtitle: const Text('删除本机文献、PDF、标注、小组与设置'),
        onTap: () => _confirmAndWipe(context, ref),
      ),
    );
  }

  Future<void> _confirmAndWipe(BuildContext context, WidgetRef ref) async {
    final scheme = Theme.of(context).colorScheme;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清除全部数据？'),
        content: const Text(
          '本机的文献条目、PDF 文件、标注与笔记、共读小组、回收站和设置都会被'
          '删除，并退出当前的局域网协作。\n\n'
          '此操作无法撤销。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: scheme.error,
              foregroundColor: scheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;

    final nav = Navigator.of(context, rootNavigator: true);
    final messenger = ScaffoldMessenger.of(context);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        content: Row(
          children: [
            SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            SizedBox(width: 16),
            Text('正在清除…'),
          ],
        ),
      ),
    );

    try {
      // 先停服务：主机还在监听时清库，等于把半截请求写进新库。
      await ref.read(groupHostProvider.notifier).stop();
      final store = await ref.read(fileStoreProvider.future);
      await store.wipe();
      await ref.read(databaseProvider).wipeAllData(
            displayName: await resolveDeviceName(),
          );
      await ref.read(settingsProvider.notifier).save(const AppSettings());
      ref.read(dbRevisionProvider.notifier).bump();
      if (context.mounted) nav.pop();
      messenger.showSnackBar(
        const SnackBar(content: Text('已清除全部数据')),
      );
    } catch (e) {
      if (context.mounted) nav.pop();
      messenger.showSnackBar(SnackBar(content: Text('清除失败：$e')));
    }
  }
}

Color _hexColor(String hex) {
  final v = int.tryParse(hex.replaceFirst('#', ''), radix: 16);
  return v == null ? const Color(0xFF1E4FA8) : Color(0xFF000000 | v);
}

/// 存储与数据库自检合并成一张卡：两处都是"看一眼就够"的状态信息，
/// 分成两张卡只会把设置页拉长。
class _StatusCard extends ConsumerWidget {
  const _StatusCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final bytes = ref.watch(storageBytesProvider).value ?? 0;
    final orphans = ref.watch(orphanCountProvider).value ?? 0;
    final check = ref.watch(selfCheckProvider);

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.storage_outlined, size: 18),
                const SizedBox(width: 8),
                Text('存储与状态',
                    style: Theme.of(context)
                        .textTheme
                        .titleSmall
                        ?.copyWith(fontWeight: FontWeight.w500)),
              ],
            ),
            const SizedBox(height: 10),
            check.when(
              loading: () => _kv(context, '数据库', '自检中…'),
              error: (e, _) => _kv(context, '数据库', '自检失败'),
              data: (c) => Column(
                children: [
                  _kv(context, '结构',
                      '${c.tables.length} 表 · ${c.indexes.length} 索引 · ${c.triggers.length} 触发器'),
                  const SizedBox(height: 6),
                  _kv(context, '约束',
                      '${c.foreignKeysEnabled ? '外键已开启' : '外键未开启'} · ${c.journalMode}'),
                ],
              ),
            ),
            const SizedBox(height: 6),
            _kv(context, 'PDF 占用', _formatBytes(bytes)),
            const SizedBox(height: 6),
            _kv(context, '未挂条目的 PDF', '$orphans 个'),
          ],
        ),
      ),
    );
  }
}

Widget _kv(BuildContext context, String key, String value) {
  final label = Theme.of(context).textTheme.labelSmall?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      );
  return Row(
    mainAxisAlignment: MainAxisAlignment.spaceBetween,
    children: [
      Text(key, style: label),
      Text(value,
          style: Theme.of(context)
              .textTheme
              .labelSmall
              ?.copyWith(fontWeight: FontWeight.w500)),
    ],
  );
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}
