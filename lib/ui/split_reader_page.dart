import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'attachment_picker_page.dart';
import 'reader_attachment_ref.dart';
import 'reader_page.dart';

/// 对照阅读：左右两栏各打开一篇论文。
///
/// 交互约定（与常见分屏/标签页一致）：
/// - 每栏顶栏的关闭按钮只关闭**这一栏**；关掉一栏后另一栏自动占满全宽；
/// - 只剩一栏时不再显示关闭按钮，退出对照阅读统一用顶部的返回箭头，
///   避免"关掉左栏 = 退出分屏"这种不直观的行为；
/// - 顶部工具条提供「添加对照」「左右互换」。
///
/// 两栏都是完整的阅读器（`ReaderPage(embedded: true)`），标注、搜索、缩放、
/// 链接跳转、书签都能用；图片缓存降到 48MB/栏，避免两台渲染器吃光内存。
/// 分屏需要足够宽：窗口宽度 < 620dp 时提示横屏/换设备，不做上下分屏——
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

  void _closeLeft() {
    final right = _right;
    if (right == null) return;
    setState(() {
      _left = right;
      _right = null;
    });
  }

  void _closeRight() {
    if (_right == null) return;
    setState(() => _right = null);
  }

  void _exitSplit() => Navigator.of(context).pop();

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
                  onPressed: _exitSplit,
                  child: const Text('返回单篇阅读'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final right = _right;
    return Scaffold(
      backgroundColor: theme.colorScheme.surfaceContainerHighest,
      body: Column(
        children: [
          _buildToolbar(theme, hasRight: right != null),
          Expanded(
            child: right == null
                ? _pane(
                    ref: _left,
                    side: _PaneSide.single,
                  )
                : Row(
                    children: [
                      Expanded(
                        child: _pane(
                          ref: _left,
                          side: _PaneSide.left,
                        ),
                      ),
                      Container(width: 1, color: theme.colorScheme.outlineVariant),
                      Expanded(
                        child: _pane(
                          ref: right,
                          side: _PaneSide.right,
                        ),
                      ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildToolbar(ThemeData theme, {required bool hasRight}) {
    return SafeArea(
      bottom: false,
      child: Container(
        color: theme.colorScheme.surface,
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Row(
          children: [
            IconButton(
              tooltip: '退出对照阅读',
              icon: const Icon(Icons.arrow_back, size: 20),
              onPressed: _exitSplit,
            ),
            Text('对照阅读', style: theme.textTheme.labelLarge),
            const Spacer(),
            if (hasRight)
              IconButton(
                tooltip: '左右互换',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.swap_horiz, size: 20),
                onPressed: _swap,
              ),
            if (!hasRight)
              TextButton.icon(
                onPressed: _pickRight,
                icon: const Icon(Icons.add, size: 18),
                label: const Text('添加对照'),
              ),
          ],
        ),
      ),
    );
  }

  Widget _pane({required ReaderAttachmentRef ref, required _PaneSide side}) {
    final key = ValueKey('split-${side.name}-${ref.attachmentId}');
    return ReaderPage(
      key: key,
      itemId: ref.itemId,
      attachmentId: ref.attachmentId,
      filePath: ref.filePath,
      title: ref.title,
      initialPage: ref.initialPage,
      embedded: true,
      // 只剩一栏时不显示关闭按钮：退出对照走顶部返回箭头。
      onClose: switch (side) {
        _PaneSide.left => _closeLeft,
        _PaneSide.right => _closeRight,
        _PaneSide.single => null,
      },
      extraActions: [
        if (side == _PaneSide.right)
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

enum _PaneSide { left, right, single }
