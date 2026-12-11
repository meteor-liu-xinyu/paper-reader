import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/join_qr.dart';
import '../data/collab_mutations.dart';
import '../data/library_queries.dart';
import '../data/models.dart';
import '../providers.dart';
import '../sync/collab_link.dart';
import '../sync/group_peer.dart';
import 'item_detail_page.dart';
import 'scan_join_page.dart';
import 'widgets/join_qr_sheet.dart';

/// 小组页：我的小组列表 + 建组 / 扫码或邀请码加入。
class GroupsPage extends ConsumerWidget {
  const GroupsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final groups = ref.watch(myGroupsProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('共读小组')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _showGroupActions(context, ref),
        icon: const Icon(Icons.add),
        label: const Text('小组'),
      ),
      body: groups.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('加载失败：$e')),
        data: (list) {
          if (list.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.groups_outlined,
                        size: 56,
                        color: Theme.of(context).colorScheme.outline),
                    const SizedBox(height: 12),
                    Text('还没有小组。\n创建一个，或扫码加入同学的组。',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodyMedium),
                  ],
                ),
              ),
            );
          }
          return ListView.builder(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
            itemCount: list.length,
            itemBuilder: (context, i) {
              final g = list[i];
              return Card(
                margin: const EdgeInsets.only(bottom: 10),
                child: ListTile(
                  leading: CircleAvatar(
                    child: Text(g.name.characters.take(1).toString()),
                  ),
                  title: Text(g.name),
                  subtitle: Text([
                    if (g.myRole != 'none') _roleLabel(g.myRole) else '未加入',
                    '${g.memberCount} 人',
                    '${g.itemCount} 篇',
                    if (ref.watch(collabLinkProvider)?.groupId == g.id)
                      '局域网协作中'
                    // 邀请码只属于组主：成员的本地行是同步占位符（SYNC-x），
                    // 显示出来会让人以为拿这个码能拉人进来。
                    else if (g.iAmOwner)
                      '邀请码 ${g.inviteCode}',
                  ].join(' · ')),
                  isThreeLine: false,
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => GroupDetailPage(groupId: g.id),
                  )),
                ),
              );
            },
          );
        },
      ),
    );
  }

  static String _roleLabel(String role) => switch (role) {
        'owner' => '组主',
        'editor' => '编辑',
        'reader' => '只读',
        _ => '未加入',
      };

  Future<void> _showGroupActions(BuildContext context, WidgetRef ref) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.add_circle_outline),
              title: const Text('创建小组'),
              onTap: () => Navigator.pop(sheetContext, 'create'),
            ),
            ListTile(
              leading: const Icon(Icons.qr_code_scanner),
              title: const Text('加入局域网小组'),
              subtitle: const Text('扫组主屏幕上的二维码，或手动输入地址与邀请码'),
              onTap: () => Navigator.pop(sheetContext, 'join'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !context.mounted) return;
    if (action == 'create') {
      final name = await _promptText(
          context, title: '创建小组', hint: '组名，如「多模态论文精读」');
      if (name == null || name.trim().isEmpty || !context.mounted) return;
      try {
        final id = await ref.read(databaseProvider).createGroup(name.trim(),
            userId: ref.read(currentUserIdProvider));
        ref.read(dbRevisionProvider.notifier).bump();
        if (!context.mounted) return;
        await Navigator.of(context).push(MaterialPageRoute(
            builder: (_) => GroupDetailPage(groupId: id)));
      } catch (e) {
        if (!context.mounted) return;
        _snack(context, '创建失败：$e');
      }
    } else if (action == 'join') {
      await _startJoinFlow(context, ref);
    }
  }

  /// 加入流程入口：默认扫码，手动输入作为兜底。
  ///
  /// 桌面端（Windows）没有摄像头扫码实现，直接进手动输入对话框，避免点了
  /// 扫码才发现用不了。
  static Future<void> _startJoinFlow(BuildContext context, WidgetRef ref) async {
    final existing = ref.read(collabLinkProvider);
    if (existing != null) {
      _snack(context, '已参与一个局域网小组，请先在组页面退出再加入新的');
      return;
    }
    if (!ScanJoinPage.supported) {
      await _joinOverLan(context, ref);
      return;
    }
    final mode = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.qr_code_scanner),
              title: const Text('扫码加入'),
              subtitle: const Text('推荐：对准组主屏幕上的二维码'),
              onTap: () => Navigator.pop(sheetContext, 'scan'),
            ),
            ListTile(
              leading: const Icon(Icons.keyboard_outlined),
              title: const Text('手动输入地址与邀请码'),
              subtitle: const Text('扫码失败或没有摄像头时使用'),
              onTap: () => Navigator.pop(sheetContext, 'manual'),
            ),
          ],
        ),
      ),
    );
    if (mode == null || !context.mounted) return;
    if (mode == 'manual') {
      await _joinOverLan(context, ref);
      return;
    }
    final payload = await Navigator.of(context).push<JoinQrPayload>(
      MaterialPageRoute(builder: (_) => const ScanJoinPage()),
    );
    if (payload == null || !context.mounted) return;
    await _joinOverLan(context, ref, scanned: payload);
  }

  /// 加入局域网小组：报到、载入组内容、记住绑定关系。
  ///
  /// [scanned] 非空表示来自二维码：地址/邀请码已确定，对话框预填并自动提交，
  /// 用户只需要确认（失败时仍可改地址重试）。
  /// 没有"同步"这一步——加入即拥有组里的共享内容，之后由组页面自动保持
  /// 一致。这里只负责把身份和地址落到设置里。
  static Future<void> _joinOverLan(BuildContext context, WidgetRef ref,
      {JoinQrPayload? scanned}) async {
    final existing = ref.read(collabLinkProvider);
    if (existing != null) {
      _snack(context, '已参与一个局域网小组，请先在组页面退出再加入新的');
      return;
    }
    final current = await ref
        .read(collabPeerProvider.future)
        .then((peer) => peer.localDisplayName());
    if (!context.mounted) return;

    final result = await showDialog<({JoinResult join, Uri base, String code})>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _JoinCollabDialog(
        initialName: current ?? '我',
        initialAddress: scanned?.baseUrl,
        initialCode: scanned?.code,
        scannedGroupName: scanned?.groupName,
        autoSubmit: scanned != null,
      ),
    );
    if (result == null || !context.mounted) return;

    final settings = await ref.read(settingsProvider.future);
    await ref.read(settingsProvider.notifier).save(settings.copyWith(
          localUserId: result.join.userId,
          collab: CollabLink(
            groupId: result.join.groupId,
            hostUrl: result.base.toString(),
            code: result.code,
            displayName: result.join.displayName,
            idBase: result.join.idBase,
          ),
        ));
    ref.read(dbRevisionProvider.notifier).bump();
    if (!context.mounted) return;
    // 部分行没落库时不再静默：少一个成员、少一条标注，用户看到的都是
    // "组里内容不全"，却没有任何线索。
    if (result.join.warnings.isNotEmpty) {
      _snack(context, '已加入，但有内容未载入：${result.join.warnings.first}');
    }
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => GroupDetailPage(groupId: result.join.groupId)));
  }

  static void _snack(BuildContext context, String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
}

Future<String?> _promptText(BuildContext context,
    {required String title,
    required String hint,
    bool upper = false,
    int? length}) async {
  final controller = TextEditingController();
  final result = await showDialog<String>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: controller,
        autofocus: true,
        maxLength: length,
        inputFormatters: [
          if (upper)
           UpperCaseFormatter()
          else if (length != null)
            LengthLimitingTextInputFormatter(length),
        ],
        decoration: InputDecoration(hintText: hint),
        onSubmitted: (v) => Navigator.pop(dialogContext, v),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消')),
        FilledButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: const Text('确定')),
      ],
    ),
  );
  controller.dispose();
  return result?.trim();
}

class UpperCaseFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(
          TextEditingValue oldValue, TextEditingValue newValue) =>
      TextEditingValue(
        text: newValue.text.toUpperCase(),
        selection: newValue.selection,
        composing: TextRange.empty,
      );
}

/// 小组详情：论文 / 成员 / 活动三页签。
class GroupDetailPage extends ConsumerStatefulWidget {
  const GroupDetailPage({super.key, required this.groupId});

  final int groupId;

  @override
  ConsumerState<GroupDetailPage> createState() => _GroupDetailPageState();
}

class _GroupDetailPageState extends ConsumerState<GroupDetailPage> {
  @override
  Widget build(BuildContext context) {
    final groupsAsync = ref.watch(myGroupsProvider);
    final groups = groupsAsync.value ?? const <GroupSummary>[];
    final group = groups.where((g) => g.id == widget.groupId).firstOrNull;
    if (group == null) {
      // 刚 push 进来时流可能还没吐第一帧，直接说"小组不存在"会闪一下。
      if (groupsAsync.isLoading) {
        return Scaffold(
          appBar: AppBar(),
          body: const Center(child: CircularProgressIndicator()),
        );
      }
      if (groupsAsync.hasError) {
        return Scaffold(
          appBar: AppBar(),
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('加载小组失败：${groupsAsync.error}'),
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: () => ref.invalidate(myGroupsProvider),
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
        );
      }
      return Scaffold(
          appBar: AppBar(), body: const Center(child: Text('小组不存在或已退出')));
    }
    return DefaultTabController(
      length: 4,
      child: Scaffold(
        appBar: AppBar(
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(group.name),
              Text(
                  group.iAmOwner
                      ? '邀请码 ${group.inviteCode}'
                      : '由组主发起 · 邀请码由组主提供',
                  style: Theme.of(context).textTheme.labelSmall),
            ],
          ),
          actions: [
            if (group.iAmOwner)
              IconButton(
                tooltip: '复制邀请码',
                icon: const Icon(Icons.copy_all_outlined),
                onPressed: () async {
                  await Clipboard.setData(
                      ClipboardData(text: group.inviteCode));
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('邀请码已复制')));
                  }
                },
              ),
            PopupMenuButton<String>(
              tooltip: '更多',
              onSelected: (v) =>
                  v == 'disband' ? _disband(group) : _leave(group),
              itemBuilder: (menuContext) => [
                if (group.iAmOwner)
                  PopupMenuItem(
                    value: 'disband',
                    child: Text('解散小组',
                        style: TextStyle(
                            color: Theme.of(menuContext).colorScheme.error)),
                  )
                else
                  const PopupMenuItem(value: 'leave', child: Text('退出小组')),
              ],
            ),
          ],
          bottom: const TabBar(
            tabs: [
              Tab(text: '论文'),
              Tab(text: '讨论'),
              Tab(text: '成员'),
              Tab(text: '活动'),
            ],
          ),
        ),
        body: Column(
          children: [
            _CollabStrip(group: group),
            Expanded(
              child: TabBarView(
                children: [
                  _GroupItemsTab(
                      groupId: widget.groupId,
                      canShare: group.myRole != 'reader'),
                  _DiscussionTab(
                      groupId: widget.groupId,
                      myUserId: ref.watch(currentUserIdProvider)),
                  _MembersTab(
                      groupId: widget.groupId,
                      isOwner: group.iAmOwner,
                      myUserId: ref.watch(currentUserIdProvider)),
                  _ActivityTab(groupId: widget.groupId),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 退出小组：非组主才有此入口。被移出与主动退出在数据层是同一件事
  /// （`revoked_at` 墓碑），区别只在操作者。
  Future<void> _leave(GroupSummary group) async {
    final ok = await _confirm(
      title: '退出小组',
      body: '「${group.name}」将不再出现在你的小组列表里。'
          '你在此组写过的标注仍保留给组内成员。',
      action: '退出',
    );
    if (!ok || !mounted) return;
    final success = await ref
        .read(databaseProvider)
        .leaveGroup(widget.groupId, ref.read(currentUserIdProvider));
    if (!mounted) return;
    if (!success) {
      _snackInPage('退出失败：组主不能直接退出，请先转让或解散');
      return;
    }
    _popThenRefresh();
  }

  /// 解散小组：仅组主。归档是软删除，界面不可逆（不进回收站）。
  Future<void> _disband(GroupSummary group) async {
    final ok = await _confirm(
      title: '解散「${group.name}」',
      body: '邀请码立即失效，小组从所有成员的列表里消失。'
          '共享关系与组内标注会留在本机，但不再有入口访问。此操作不可撤销。',
      action: '解散',
      destructive: true,
    );
    if (!ok || !mounted) return;
    final success = await ref
        .read(databaseProvider)
        .archiveGroup(widget.groupId, ref.read(currentUserIdProvider));
    if (!mounted) return;
    if (!success) {
      _snackInPage('解散失败：仅组主可操作');
      return;
    }
    _popThenRefresh();
  }

  /// 先出栈再刷新列表：本页依赖 myGroupsProvider 定位当前组，
  /// 若先 bump 会瞬间渲染成"小组不存在"再被弹走。
  void _popThenRefresh() {
    final notifier = ref.read(dbRevisionProvider.notifier);
    Navigator.of(context).pop();
    notifier.bump();
  }

  void _snackInPage(String text) => ScaffoldMessenger.of(context)
      .showSnackBar(SnackBar(content: Text(text)));

  Future<bool> _confirm({
    required String title,
    required String body,
    required String action,
    bool destructive = false,
  }) async {
    final theme = Theme.of(context);
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消')),
          FilledButton(
            style: destructive
                ? FilledButton.styleFrom(
                    backgroundColor: theme.colorScheme.error,
                    foregroundColor: theme.colorScheme.onError,
                  )
                : null,
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(action),
          ),
        ],
      ),
    );
    return result ?? false;
  }
}

/// 组内讨论：与论文无关的消息流。
///
/// 空组也能用——这正是它存在的理由：开题、分工、结论不必先有一篇论文
/// 才有地方记录。发言按 `group_posts` 走协作同步，成员在自己设备上写的
/// 内容数秒内出现在其他人那里。
class _DiscussionTab extends ConsumerStatefulWidget {
  const _DiscussionTab({required this.groupId, required this.myUserId});

  final int groupId;
  final int myUserId;

  @override
  ConsumerState<_DiscussionTab> createState() => _DiscussionTabState();
}

class _DiscussionTabState extends ConsumerState<_DiscussionTab> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  bool _sending = false;

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      await ref
          .read(databaseProvider)
          .postGroupMessage(widget.groupId, text, userId: widget.myUserId);
      _input.clear();
    } on StateError catch (e) {
      _toast(e.message);
    } on ArgumentError catch (e) {
      _toast('${e.message}');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _delete(GroupPostView post) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('删除这条发言'),
        content: const Text('删除后组内其他成员也看不到。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok != true) return;
    final done = await ref
        .read(databaseProvider)
        .deleteGroupPost(post.id, userId: widget.myUserId);
    if (!mounted) return;
    if (!done) _toast('只能删除自己的发言');
  }

  /// 新消息到达后滚到底，但只在用户本来就贴着底部时才滚：
  /// 正在翻旧消息时被强行拽回最新一条，是最让人放弃阅读的一种"智能"。
  void _followBottom() {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (position.maxScrollExtent - _scroll.offset > 80) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final posts = ref.watch(groupPostsProvider(widget.groupId));
    return Column(
      children: [
        Expanded(
          child: posts.when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => Center(child: Text('加载失败：$e')),
            data: (list) {
              if (list.isEmpty) {
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 44),
                    child: Text(
                      '还没有讨论。\n这里不依赖论文，开题、分工、结论都可以先记在这里。',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                          height: 1.6),
                    ),
                  ),
                );
              }
              _followBottom();
              return ListView.builder(
                controller: _scroll,
                padding: const EdgeInsets.fromLTRB(12, 14, 12, 10),
                itemCount: list.length,
                itemBuilder: (context, i) => _PostBubble(
                  post: list[i],
                  mine: list[i].userId == widget.myUserId,
                  onLongPress: list[i].userId == widget.myUserId
                      ? () => _delete(list[i])
                      : null,
                ),
              );
            },
          ),
        ),
        _MessageComposer(
          controller: _input,
          sending: _sending,
          onSend: _send,
        ),
      ],
    );
  }
}

/// 一条发言。自己的靠右、用主色容器；别人的靠左，带头像与名字。
class _PostBubble extends StatelessWidget {
  const _PostBubble({
    required this.post,
    required this.mine,
    this.onLongPress,
  });

  final GroupPostView post;
  final bool mine;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bg = mine
        ? theme.colorScheme.primaryContainer
        : theme.colorScheme.surfaceContainerHighest;
    final fg = mine
        ? theme.colorScheme.onPrimaryContainer
        : theme.colorScheme.onSurface;

    final bubble = Column(
      crossAxisAlignment:
          mine ? CrossAxisAlignment.end : CrossAxisAlignment.start,
      children: [
        GestureDetector(
          onLongPress: onLongPress,
          child: Container(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              post.body,
              style: theme.textTheme.bodyMedium
                  ?.copyWith(color: fg, height: 1.45),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 3, left: 2, right: 2),
          child: Text(
            _hhmm(post.createdAt),
            style: theme.textTheme.labelSmall?.copyWith(
                fontSize: 10, color: theme.colorScheme.onSurfaceVariant),
          ),
        ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        mainAxisAlignment:
            mine ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!mine) ...[
            CircleAvatar(
              radius: 13,
              backgroundColor: _identityColor(post.avatarColor),
              child: Text(
                post.authorName.characters.take(1).toString(),
                style: const TextStyle(fontSize: 11, color: Colors.white),
              ),
            ),
            const SizedBox(width: 8),
          ],
          Flexible(
            child: Column(
              crossAxisAlignment:
                  mine ? CrossAxisAlignment.end : CrossAxisAlignment.start,
              children: [
                if (!mine)
                  Padding(
                    padding: const EdgeInsets.only(left: 2, bottom: 3),
                    child: Text(
                      post.authorName,
                      style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ),
                bubble,
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 底部输入条。回车即发送，多行用 Shift 换行（桌面端）或直接换行后点发送。
class _MessageComposer extends StatelessWidget {
  const _MessageComposer({
    required this.controller,
    required this.sending,
    required this.onSend,
  });

  final TextEditingController controller;
  final bool sending;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        border: Border(
          top: BorderSide(
              color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5)),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: TextField(
                  controller: controller,
                  minLines: 1,
                  maxLines: 4,
                  maxLength: 4000,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => onSend(),
                  decoration: InputDecoration(
                    hintText: '说点什么…',
                    counterText: '',
                    isDense: true,
                    filled: true,
                    fillColor: theme.colorScheme.surfaceContainerHighest,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(20),
                      borderSide: BorderSide.none,
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 10),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filled(
                tooltip: '发送',
                onPressed: sending ? null : onSend,
                icon: sending
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.send_rounded, size: 20),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _hhmm(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

/// 身份色解析。成员列表与讨论气泡共用，避免两处各写一份而出现色差。
Color _identityColor(String hex) {
  final v = int.tryParse(hex.replaceFirst('#', ''), radix: 16);
  return v == null ? const Color(0xFF1E4FA8) : Color(0xFF000000 | v);
}

class _GroupItemsTab extends ConsumerWidget {
  const _GroupItemsTab({required this.groupId, required this.canShare});

  final int groupId;
  final bool canShare;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items = ref.watch(groupItemsProvider(groupId));
    return items.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => Center(child: Text('加载失败：$e')),
      data: (list) {
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
          children: [
            for (final s in list)
              Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: ListTile(
                  title: Text(s.title,
                      maxLines: 2, overflow: TextOverflow.ellipsis),
                  subtitle: Text([
                    if (s.authorsText != null && s.authorsText!.isNotEmpty)
                      s.authorsText!,
                    if (s.year != null) '${s.year}',
                    if (s.lastPage > 0) '读到 p${s.lastPage}',
                  ].join(' · ')),
                  trailing: canShare
                      ? IconButton(
                          tooltip: '移出共享',
                          icon: const Icon(Icons.link_off),
                          onPressed: () async {
                            final db = ref.read(databaseProvider);
                            await db.unshareItemFromGroup(groupId, s.id,
                                userId: ref.read(currentUserIdProvider));
                            ref.read(dbRevisionProvider.notifier).bump();
                          },
                        )
                      : null,
                  onTap: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => ItemDetailPage(itemId: s.id))),
                ),
              ),
            if (list.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 40),
                child: Center(
                  child: Text(canShare ? '还没有共享论文，去条目详情页点"共享到小组"' : '还没有共享论文',
                      style: Theme.of(context).textTheme.bodySmall),
                ),
              ),
            if (canShare) ...[
              const SizedBox(height: 8),
              OutlinedButton.icon(
                icon: const Icon(Icons.library_add_outlined),
                label: const Text('从文献库添加'),
                onPressed: () => _pickItem(context, ref),
              ),
            ],
          ],
        );
      },
    );
  }

  Future<void> _pickItem(BuildContext context, WidgetRef ref) async {
    final summaries = await ref
        .read(databaseProvider)
        .watchItemSummaries(const ItemQuery(),
            userId: ref.read(currentUserIdProvider))
        .first;
    if (!context.mounted) return;
    if (summaries.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('文献库为空')));
      return;
    }
    final picked = await showModalBottomSheet<ItemSummary>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => SizedBox(
        height: MediaQuery.of(sheetContext).size.height * 0.6,
        child: ListView(
          children: [
            for (final s in summaries)
              ListTile(
                dense: true,
                title: Text(s.title,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                onTap: () => Navigator.pop(sheetContext, s),
              ),
          ],
        ),
      ),
    );
    if (picked == null) return;
    final ok = await ref
        .read(databaseProvider)
        .shareItemToGroup(groupId, picked.id,
            userId: ref.read(currentUserIdProvider));
    ref.read(dbRevisionProvider.notifier).bump();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(ok ? '已共享《${picked.title}》' : '没有权限（需 editor 及以上）')));
    }
  }
}

class _MembersTab extends ConsumerWidget {
  const _MembersTab({
    required this.groupId,
    required this.isOwner,
    required this.myUserId,
  });

  final int groupId;
  final bool isOwner;
  final int myUserId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final members = ref.watch(groupMembersProvider(groupId));
    return members.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => Center(child: Text('加载失败：$e')),
      data: (list) => ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
        children: [
          for (final m in list)
            ListTile(
              leading: CircleAvatar(
                backgroundColor: _identityColor(m.avatarColor),
                child: Text(m.displayName.characters.take(1).toString(),
                    style: const TextStyle(color: Colors.white)),
              ),
              title: Text(m.displayName),
              subtitle: Text('加入于 ${m.joinedAt.month}/${m.joinedAt.day} · ${GroupsPage._roleLabel(m.role)}'),
              // 自己那一行没有菜单：既不能降级自己，也不能被移出。
              // 别人的 owner 行仍给菜单（老库里可能同时存在两个 owner，
              // 需要能降级/转让来收拾），只是不给"移出"。
              trailing: isOwner && m.userId != myUserId
                  ? PopupMenuButton<String>(
                      onSelected: (v) async {
                        final db = ref.read(databaseProvider);
                        final actor = ref.read(currentUserIdProvider);
                        final ok = v == 'remove'
                            ? await db.revokeMember(groupId, m.userId, actor)
                            : await db.setMemberRole(groupId, m.userId, v, actor);
                        ref.read(dbRevisionProvider.notifier).bump();
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                            content: Text(ok
                                ? switch (v) {
                                    'remove' => '已移出 ${m.displayName}',
                                    'owner' => '已把组主转让给 ${m.displayName}',
                                    'editor' => '${m.displayName} 已设为编辑',
                                    _ => '${m.displayName} 已设为只读',
                                  }
                                : '操作被拒绝（仅组主可操作，且组内须保留一个组主）'),
                          ));
                        }
                      },
                      itemBuilder: (_) => [
                        const PopupMenuItem(
                            value: 'editor', child: Text('设为编辑')),
                        if (m.role != 'owner') ...[
                          const PopupMenuItem(
                              value: 'reader', child: Text('设为只读')),
                          const PopupMenuItem(
                              value: 'owner', child: Text('转让组主')),
                          const PopupMenuItem(
                              value: 'remove', child: Text('移出小组')),
                        ],
                      ],
                    )
                  : null,
            ),
        ],
      ),
    );
  }

}

class _ActivityTab extends ConsumerWidget {
  const _ActivityTab({required this.groupId});

  final int groupId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final feed = ref.watch(groupActivityProvider(groupId));
    return feed.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => Center(child: Text('加载失败：$e')),
      data: (list) => list.isEmpty
          ? Center(
              child: Text('暂无活动',
                  style: Theme.of(context).textTheme.bodySmall))
          : ListView.separated(
              padding: const EdgeInsets.all(16),
              itemCount: list.length,
              separatorBuilder: (_, _) => const Divider(height: 18),
              itemBuilder: (context, i) {
                final a = list[i];
                return _activityTile(context, a);
              },
            ),
    );
  }
}

Widget _activityTile(BuildContext context, ActivityView a) {
  final theme = Theme.of(context);
  final icon = switch (a.kind) {
    'annotation' => Icons.highlight_outlined,
    'reply' || 'comment' => Icons.mode_comment_outlined,
    'share' => Icons.share_outlined,
    'join' => Icons.person_add_alt_outlined,
    'role' => Icons.admin_panel_settings_outlined,
    'group' => Icons.groups_outlined,
    _ => Icons.badge_outlined,
  };
  return Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Icon(icon, size: 16, color: theme.colorScheme.onSurfaceVariant),
      const SizedBox(width: 8),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${a.actorName} ${a.summary}', style: theme.textTheme.bodySmall),
            Text(
              '${a.createdAt.month}/${a.createdAt.day} '
              '${a.createdAt.hour.toString().padLeft(2, '0')}:${a.createdAt.minute.toString().padLeft(2, '0')}',
              style: theme.textTheme.labelSmall
                  ?.copyWith(color: theme.colorScheme.outline),
            ),
          ],
        ),
      ),
    ],
  );
}


/// 组内协作状态条。
///
/// 组主看到的是"是否已把小组开放到局域网"，成员看到的是"是否连着"。
/// 界面上没有"同步"这个动作：内容一致是加入之后的常态，不是一次操作。
class _CollabStrip extends ConsumerWidget {
  const _CollabStrip({required this.group});

  final GroupSummary group;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final link = ref.watch(collabLinkProvider);
    final host = ref.watch(groupHostProvider);
    final session = ref.watch(collabSessionProvider);
    final mine = link != null && link.groupId == group.id ? link : null;

    if (mine != null) {
      return Material(
        color: theme.colorScheme.surfaceContainerHighest,
        child: _strip(
          theme: theme,
          icon: session.connected
              ? Icons.people_alt_outlined
              : Icons.wifi_tethering_error,
          title: session.connected
              ? '协作中'
              : (session.lastOkAt == null ? '正在连接…' : '连接中断，重试中'),
          detail: session.connected
              ? '${mine.hostUrl} · 组内改动自动可见'
              : (session.error ?? '主机 ${mine.hostUrl}'),
          action: IconButton(
            tooltip: '退出协作',
            visualDensity: VisualDensity.compact,
            onPressed: () => _leave(context, ref),
            icon: const Icon(Icons.logout, size: 18),
          ),
        ),
      );
    }

    if (!group.iAmOwner) return const SizedBox.shrink();

    return Material(
      color: theme.colorScheme.surfaceContainerHighest,
      child: _strip(
        theme: theme,
        icon: host.running ? Icons.wifi_tethering : Icons.wifi_tethering_off,
        title: host.starting
            ? '正在开放协作…'
            : host.running
                ? '小组已开放协作'
                : '局域网协作未开启',
        detail: host.error ??
            (host.running
                ? '${host.url} · 点此出示二维码邀请同学'
                    '${host.natOnly ? '\n模拟器 NAT 地址，仅本机可达；对外演示请用真机' : ''}'
                : '开启后，同一 Wi-Fi 的同学扫二维码即可加入'),
        onTap: host.running && host.url != null
            ? () => showJoinQrSheet(
                  context,
                  baseUrl: host.url!,
                  code: group.inviteCode,
                  groupName: group.name,
                )
            : null,
        action: host.running && host.url != null
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton.icon(
                    onPressed: () => showJoinQrSheet(
                      context,
                      baseUrl: host.url!,
                      code: group.inviteCode,
                      groupName: group.name,
                    ),
                    icon: const Icon(Icons.qr_code_2, size: 18),
                    label: const Text('邀请'),
                  ),
                  IconButton(
                    tooltip: '关闭协作',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => ref.read(groupHostProvider.notifier).stop(),
                    icon: const Icon(Icons.stop_circle_outlined, size: 18),
                  ),
                ],
              )
            : TextButton(
                onPressed: host.starting
                    ? null
                    : () async {
                        await ref.read(groupHostProvider.notifier).start();
                        final state = ref.read(groupHostProvider);
                        if (!context.mounted) return;
                        if (state.running && state.url != null) {
                          // 开完就把二维码亮出来——组主的下一个动作一定是邀请人。
                          await showJoinQrSheet(
                            context,
                            baseUrl: state.url!,
                            code: group.inviteCode,
                            groupName: group.name,
                          );
                        }
                      },
                child: const Text('开启'),
              ),
      ),
    );
  }

  Future<void> _leave(BuildContext context, WidgetRef ref) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('退出协作'),
        content: const Text('退出后不再收到这个组的更新。已下载的论文和标注留在本机，'
            '可以继续浏览，但不会再有新内容。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('退出')),
        ],
      ),
    );
    if (ok != true) return;
    final settings = await ref.read(settingsProvider.future);
    await ref.read(settingsProvider.notifier).save(settings.copyWith(clearCollab: true));
  }

  Widget _strip({
    required ThemeData theme,
    required IconData icon,
    required String title,
    required String detail,
    Widget? action,
    VoidCallback? onTap,
  }) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: [
            Icon(icon, size: 18, color: theme.colorScheme.primary),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: theme.textTheme.labelMedium
                          ?.copyWith(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 1),
                  Text(detail,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant)),
                ],
              ),
            ),
            ?action,
          ],
        ),
      ),
    );
  }
}

/// 加入局域网小组的对话框。三个字段：对方地址、邀请码、我的称呼。
///
/// 扫码进入时地址/邀请码已预填并自动提交；手动进入时保持原有交互。
class _JoinCollabDialog extends ConsumerStatefulWidget {
  const _JoinCollabDialog({
    required this.initialName,
    this.initialAddress,
    this.initialCode,
    this.scannedGroupName,
    this.autoSubmit = false,
  });

  final String initialName;
  final String? initialAddress;
  final String? initialCode;

  /// 二维码里的组名，只用于确认提示。
  final String? scannedGroupName;
  final bool autoSubmit;

  @override
  ConsumerState<_JoinCollabDialog> createState() => _JoinCollabDialogState();
}

class _JoinCollabDialogState extends ConsumerState<_JoinCollabDialog> {
  final _addr = TextEditingController();
  final _code = TextEditingController();
  late final _name = TextEditingController(text: widget.initialName);
  bool _busy = false;
  String? _step;
  String? _error;

  @override
  void initState() {
    super.initState();
    _addr.text = widget.initialAddress ?? '';
    _code.text = widget.initialCode ?? '';
    if (widget.autoSubmit) {
      // 扫码即加入：等第一帧把对话框渲染出来再自动发起，用户能看到进度。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _submit();
      });
    }
  }

  @override
  void dispose() {
    _addr.dispose();
    _code.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _step = '连接主机';
    });
    try {
      final base = GroupPeer.parseAddress(_addr.text);
      final peer = await ref.read(collabPeerProvider.future);
      final join = await peer.join(
        base,
        code: _code.text.trim(),
        displayName: _name.text.trim(),
        onStep: (step) {
          if (mounted) setState(() => _step = step);
        },
      );
      if (!mounted) return;
      Navigator.of(context).pop((
        join: join,
        base: base,
        code: _code.text.trim().toUpperCase(),
      ));
    } on CollabException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _step = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: Text(
            widget.initialAddress == null ? '加入局域网小组' : '扫码加入小组'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.initialAddress != null)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primaryContainer.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '已从二维码识别'
                    '${(widget.scannedGroupName ?? '').trim().isEmpty ? '' : '：组名「${widget.scannedGroupName!.trim()}」'}',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              Text(
                widget.initialAddress == null
                    ? '组主在自己的小组页开启协作后，会显示二维码（也可手动填地址与邀请码）。'
                        '两台设备需要连同一个 Wi-Fi。'
                    : '正在加入，若失败请确认两台设备连了同一个 Wi-Fi，或修改下面的地址重试。',
                style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant, height: 1.5),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: _addr,
                keyboardType: TextInputType.url,
                enabled: !_busy,
                decoration: const InputDecoration(
                  labelText: '主机地址',
                  hintText: '192.168.1.5:8787',
                  helperText: '可省略 http:// 与端口（默认 8787）',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _code,
                enabled: !_busy,
                maxLength: 6,
                textCapitalization: TextCapitalization.characters,
                inputFormatters: [
                  UpperCaseFormatter(),
                  LengthLimitingTextInputFormatter(6),
                ],
                decoration: const InputDecoration(
                  labelText: '邀请码',
                  hintText: 'ABCD23',
                  counterText: '',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _name,
                enabled: !_busy,
                maxLength: 20,
                decoration: const InputDecoration(
                  labelText: '我在组里的称呼',
                  hintText: '小明',
                  helperText: '组内标注与进度按这个称呼归属',
                  counterText: '',
                ),
              ),
              if (_step != null) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2)),
                    const SizedBox(width: 8),
                    Text(_step!, style: theme.textTheme.labelSmall),
                  ],
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(_error!,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.error)),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _busy ? null : _submit,
            child: Text(_busy ? '加入中…' : '加入'),
          ),
        ],
      ),
    );
  }
}
