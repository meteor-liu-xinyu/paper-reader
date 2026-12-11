import 'package:drift/drift.dart';

import 'database.dart';
import 'local_identity.dart';
import 'models.dart';

/// 协作查询层：小组、成员、共享、活动流、按用户进度。
///
/// 当前用户由参数传入并带默认值——"当前用户"只是界面态，
/// 数据层保持无状态，桌面双实例（不同 userId）演示时无需任何开关。
extension CollabQueries on AppDatabase {
  Stream<List<GroupSummary>> watchMyGroups({int userId = kLocalUserId}) {
    return customSelect(
      'SELECT g.id, g.name, g.invite_code, g.owner_id, g.created_at, '
      '  gm.role AS my_role, '
      '  (SELECT COUNT(*) FROM group_members m '
      '     WHERE m.group_id = g.id AND m.revoked_at IS NULL) AS member_count, '
      '  (SELECT COUNT(*) FROM group_items gi '
      '     WHERE gi.group_id = g.id) AS item_count '
      'FROM reading_groups g '
      'LEFT JOIN group_members gm '
      '  ON gm.group_id = g.id AND gm.user_id = ? AND gm.revoked_at IS NULL '
      'WHERE g.archived_at IS NULL '
      '  AND (gm.user_id IS NOT NULL OR g.owner_id = ?) '
      'ORDER BY g.created_at DESC',
      variables: [Variable<int>(userId), Variable<int>(userId)],
      readsFrom: {readingGroups, groupMembers, groupItems},
    ).watch().map((rows) => rows.map((r) => GroupSummary.fromRow(r.data)).toList());
  }

  Stream<List<GroupMemberView>> watchGroupMembers(int groupId) {
    return customSelect(
      'SELECT gm.user_id, u.display_name, u.avatar_color, gm.role, gm.joined_at '
      'FROM group_members gm JOIN users u ON u.id = gm.user_id '
      'WHERE gm.group_id = ? AND gm.revoked_at IS NULL '
      "ORDER BY CASE gm.role WHEN 'owner' THEN 0 WHEN 'editor' THEN 1 ELSE 2 END, "
      'gm.joined_at',
      variables: [Variable<int>(groupId)],
      readsFrom: {groupMembers, users},
    ).watch().map((rows) => rows.map((r) => GroupMemberView.fromRow(r.data)).toList());
  }

  /// 小组共享的论文。last_page 沿用视图的跨用户 MAX 口径（单人等价，
  /// 多人时是"组内读到的最深处"）；每人自己的页码由阅读器按 userId 取。
  Stream<List<ItemSummary>> watchGroupItems(int groupId) {
    return customSelect(
      'SELECT v.* FROM group_items gi '
      'JOIN v_item_summary v ON v.id = gi.item_id '
      'WHERE gi.group_id = ? '
      'ORDER BY gi.shared_at DESC',
      variables: [Variable<int>(groupId)],
      readsFrom: {groupItems, items, attachments, authors, itemAuthors, tags,
        itemTags, collections, itemCollections, readingProgress},
    ).watch().map((rows) => rows.map((r) => ItemSummary.fromRow(r.data)).toList());
  }

  /// 当前用户可见的活动流。
  /// 可见性规则与标注一致：无组事件（私人标注/身份创建）只有本人可见；
  /// 组事件要求本人是该组有效成员。
  Stream<List<ActivityView>> watchActivityFeed({int limit = 50, int userId = kLocalUserId}) {
    return customSelect(
      'SELECT a.*, u.display_name AS actor_name FROM activities a '
      'JOIN users u ON u.id = a.actor_id '
      'WHERE (a.group_id IS NULL AND a.actor_id = ?) '
      '   OR (a.group_id IS NOT NULL AND EXISTS ('
      '        SELECT 1 FROM group_members gm '
      '        WHERE gm.group_id = a.group_id AND gm.user_id = ? '
      '          AND gm.revoked_at IS NULL)) '
      'ORDER BY a.created_at DESC, a.id DESC LIMIT ?',
      variables: [
        Variable<int>(userId),
        Variable<int>(userId),
        Variable<int>(limit),
      ],
      readsFrom: {activities, users, groupMembers},
    ).watch().map((rows) => rows.map((r) => ActivityView.fromRow(r.data)).toList());
  }

  Stream<List<ActivityView>> watchGroupActivity(int groupId, {int limit = 100}) {
    return customSelect(
      'SELECT a.*, u.display_name AS actor_name FROM activities a '
      'JOIN users u ON u.id = a.actor_id '
      'WHERE a.group_id = ? ORDER BY a.created_at DESC, a.id DESC LIMIT ?',
      variables: [Variable<int>(groupId), Variable<int>(limit)],
      readsFrom: {activities, users},
    ).watch().map((rows) => rows.map((r) => ActivityView.fromRow(r.data)).toList());
  }

  /// 组内讨论流。正序排列（新的在最后），与聊天的阅读方向一致。
  ///
  /// 不联 `group_items`，也不要求组里有论文——讨论本来就与条目无关。
  Stream<List<GroupPostView>> watchGroupPosts(int groupId) {
    return customSelect(
      'SELECT p.id, p.group_id, p.user_id, p.body, p.created_at, '
      '  u.display_name, u.avatar_color '
      'FROM group_posts p JOIN users u ON u.id = p.user_id '
      'WHERE p.group_id = ? AND p.deleted_at IS NULL '
      // created_at 只到毫秒，同一批写入会并列；补 id 保证顺序稳定。
      'ORDER BY p.created_at, p.id',
      variables: [Variable<int>(groupId)],
      readsFrom: {groupPosts, users},
    ).watch().map((rows) =>
        rows.map((r) => GroupPostView.fromRow(r.data)).toList());
  }

  /// 条目详情页的协作面板：共享到此条目的每个组的成员进度。
  ///
  /// 只看"与我同组"的人：`me` 限制了我必须在该组里，`gm` 再要求进度作者
  /// 也必须是同一组的有效成员。否则只要我加入了任意一个共享了这篇论文的组，
  /// 就会看到另一个组里谁读到哪页——那是跨组泄露。
  Future<List<ReaderProgressView>> loadCoReaders(int itemId,
      {int userId = kLocalUserId}) async {
    final rows = await customSelect(
      'SELECT DISTINCT rp.user_id, u.display_name, u.avatar_color, '
      '  rp.last_page, COALESCE(att.page_count, 0) AS total_pages, rp.updated_at '
      'FROM group_items gi '
      'JOIN group_members me ON me.group_id = gi.group_id AND me.revoked_at IS NULL '
      '  AND me.user_id = ? '
      'JOIN attachments att ON att.item_id = gi.item_id AND att.deleted_at IS NULL '
      'JOIN reading_progress rp ON rp.attachment_id = att.id '
      'JOIN group_members gm ON gm.group_id = gi.group_id AND gm.revoked_at IS NULL '
      '  AND gm.user_id = rp.user_id '
      'JOIN users u ON u.id = rp.user_id '
      'WHERE gi.item_id = ? '
      'ORDER BY rp.last_page DESC',
      variables: [Variable<int>(userId), Variable<int>(itemId)],
      readsFrom: {groupItems, groupMembers, attachments, readingProgress, users},
    ).get();
    return rows.map((r) => ReaderProgressView.fromRow(r.data)).toList();
  }

  /// 某条目共享到了哪些组（附我在每组里的角色）。
  Future<List<GroupSummary>> loadGroupsSharingItem(int itemId,
      {int userId = kLocalUserId}) async {
    final rows = await customSelect(
      'SELECT g.id, g.name, g.invite_code, g.owner_id, g.created_at, '
      '  gm.role AS my_role, 0 AS member_count, 0 AS item_count '
      'FROM group_items gi JOIN reading_groups g ON g.id = gi.group_id '
      'LEFT JOIN group_members gm ON gm.group_id = g.id AND gm.revoked_at IS NULL '
      '  AND gm.user_id = ? '
      'WHERE gi.item_id = ? AND g.archived_at IS NULL',
      variables: [Variable<int>(userId), Variable<int>(itemId)],
      readsFrom: {groupItems, readingGroups, groupMembers},
    ).get();
    return rows.map((r) => GroupSummary.fromRow(r.data)).toList();
  }

  /// 我在指定组里的角色。
  Future<String?> myGroupRole(int groupId, {int userId = kLocalUserId}) async {
    final row = await (select(groupMembers)
          ..where((t) =>
              t.groupId.equals(groupId) &
              t.userId.equals(userId) &
              t.revokedAt.isNull()))
        .getSingleOrNull();
    return row?.role;
  }

  /// 该附件所属论文已共享到、且我有写权限（owner/editor）的组。
  /// 阅读器"共享范围"菜单的数据源；空列表 = 只能存私人标注。
  Future<List<({int id, String name})>> loadWritableGroupsForAttachment(
      int attachmentId,
      {int userId = kLocalUserId}) async {
    final rows = await customSelect(
      'SELECT g.id, g.name FROM attachments att '
      'JOIN group_items gi ON gi.item_id = att.item_id '
      'JOIN reading_groups g ON g.id = gi.group_id AND g.archived_at IS NULL '
      'JOIN group_members gm ON gm.group_id = g.id AND gm.user_id = ? '
      '  AND gm.revoked_at IS NULL AND gm.role IN (\'owner\',\'editor\') '
      'WHERE att.id = ? AND att.deleted_at IS NULL',
      variables: [Variable<int>(userId), Variable<int>(attachmentId)],
      readsFrom: {attachments, groupItems, readingGroups, groupMembers},
    ).get();
    return rows
        .map((r) => (id: r.data['id'] as int, name: r.data['name'] as String))
        .toList();
  }
}
