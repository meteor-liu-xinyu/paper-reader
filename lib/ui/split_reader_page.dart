import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'attachment_picker_page.dart';
import 'reader_attachment_ref.dart';
import 'reader_page.dart';

/// 对照阅读：左右两栏各打开一篇论文。
///
/// 两栏都是完整的阅读器（`ReaderPage(embedded: true)`），所以标注、搜索、
/// 缩放、链接跳转、书签都能用；区别只是去掉沉浸式工具栏、把顶栏压成一条、
/// 页面缓存降到 48MB/栏，避免两台渲染器吃光内存。
///
/// 分屏需要足够宽：窗口宽度 < 620dp 时直接提示横屏/换设备，不做上下分屏——
/// 论文是双栏排版，上下各半屏后每栏连一列正文都放不下。
class SplitReaderPage extends ConsumerStatefulWidget {
  const SplitReaderPage({super.key, required this.left, this.right});

  final ReaderAttachmentRef left;
  final ReaderAttachmentRef? right;

  /// 低于这个宽度不适合并排读论文（两栏各 <310dp）。
  static const double minWidth = 620;

  @override
  ConsumerState<SplitReaderPage> createState() => _SplitReaderPageState();
}

class _SplitReaderPageState extends ConsumerState<SplitReaderPage> {
  late ReaderAttachmentRef _left = widget.left;
  ReaderAttachmentRef? _right;

  @override
  void initState() {
    super.initState();
    _right = widget.right;
    unawaited(_setWakelock(true));
  }

  @override
  void dispose() {
    unawaited(_setWakelock(false));
    super.dispose();
  }

  Future<void> _setWakelock(bool on) async {
    try {
      if (on) {
        await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
    } catch (_) {}
  }

  Future<void> _pickRight() async {
    final picked = await Navigator.of(context).push<ReaderAttachmentRef>(
      MaterialPageRoute(
        builder: (_) => AttachmentPickerPage(
          excludeAttachmentId: _left.attachmentId,
        ),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => _right = picked);
  }

  void _swap() {
    final right = _right;
    if (right == null) return;
    setState(() {
      _right = _left;
      _left = right;
    });
  }

  void _closeRight() {
    if (_right == null) return;
    setState(() => _right = null);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final width = MediaQuery.sizeOf(context).width;
    if (width < SplitReaderPage.minWidth) {
      return Scaffold(
        appBar: AppBar(title: const Text('对照阅读')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.screen_rotation_outlined,
                    size: 56, color: theme.colorScheme.outline),
                const SizedBox(height: 16),
                Text('屏幕太窄，放不下两栏论文',
                    style: theme.textTheme.titleMedium),
                const SizedBox(height: 8),
                Text(
                  '请横屏使用，或在平板 / 桌面上打开对照阅读。'
                  '论文是双栏排版，上下分屏后每栏连一列正文都放不下。',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 20),
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('返回单篇阅读'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Scaffold(
      backgroundColor: theme.colorScheme.surfaceContainerHighest,
      body: Row(
        children: [
          Expanded(
            child: _pane(
              key: ValueKey('split-left-${_left.attachmentId}'),
              ref: _left,
              isLeft: true,
            ),
          ),
          Container(width: 1, color: theme.colorScheme.outlineVariant),
          Expanded(
            child: _right == null
                ? _EmptyRightPane(onPick: _pickRight)
                : _pane(
                    key: ValueKey('split-right-${_right!.attachmentId}'),
                    ref: _right!,
                    isLeft: false,
                  ),
          ),
        ],
      ),
    );
  }

  Widget _pane({
    required Key key,
    required ReaderAttachmentRef ref,
    required bool isLeft,
  }) {
    return ReaderPage(
      key: key,
      itemId: ref.itemId,
      attachmentId: ref.attachmentId,
      filePath: ref.filePath,
      title: ref.title,
      initialPage: ref.initialPage,
      embedded: true,
      onClose: isLeft ? () => Navigator.of(context).pop() : _closeRight,
      extraActions: [
        if (isLeft && _right != null)
          IconButton(
            tooltip: '左右互换',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.swap_horiz, size: 20),
            onPressed: _swap,
          ),
        if (!isLeft)
          IconButton(
            tooltip: '换一篇',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.find_replace, size: 20),
            onPressed: _pickRight,
          ),
      ],
    );
  }
}

class _EmptyRightPane extends StatelessWidget {
  const _EmptyRightPane({required this.onPick});

  final VoidCallback onPick;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ColoredBox(
      color: theme.colorScheme.surface,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.compare_arrows,
                  size: 48, color: theme.colorScheme.outline),
              const SizedBox(height: 14),
              Text('再看一篇', style: theme.textTheme.titleMedium),
              const SizedBox(height: 6),
              Text(
                '把参考文献放到右栏，边看正文边对照。',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 18),
              FilledButton.tonalIcon(
                onPressed: onPick,
                icon: const Icon(Icons.library_books_outlined, size: 18),
                label: const Text('从文献库选择'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
