import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart';

import '../core/annotation_anchor.dart';
import '../core/text_util.dart';
import 'collab_queries.dart';
import 'database.dart';
import 'local_identity.dart';

/// 协作写入层：用户、小组、成员、共享与活动流。
///
/// 角色规则在这一层收敛（数据库触发器负责标注侧兜底）：
/// - owner  可改成员角色、移出成员、归档小组（小组管理权限）；
/// - editor 协作角色，与 owner 在共享论文、写组内标注、讨论、进度上报等
///   协作行为上完全一致；
/// - 没有只读角色：加入小组即可参与协作。
extension CollabMutations on AppDatabase {
  static const _codeAlphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  static final _rng = Random.secure();

  /// 新建用户（同机多身份的演示入口）。显示名重复时复用既有用户。
  Future<User> createUser(String displayName) async {
    final name = displayName.trim();
    if (name.isEmpty) throw ArgumentError('显示名不能为空');
    // 与作者名同一套规范化：折叠空白、大小写与全角不敏感。
    final norm = personNameKey(name);
    final existing =
        await (select(users)..where((t) => t.nameNorm.equals(norm))).getSingleOrNull();
    if (existing != null) return existing;
    final count = await (selectOnly(users)..addColumns([users.id.count()]))
        .getSingle();
    final color = kIdentityColors[(count.read(users.id.count()) ?? 1) % kIdentityColors.length];
    final id = await into(users).insert(
        UsersCompanion.insert(
            displayName: name,
            nameNorm: norm,
            avatarColor: Value(color),
            clientUuid: Value(newClientUuid())));
    await recordLog(
        kind: 'user', actorId: id, summary: '「$name」加入本机');
    return (select(users)..where((t) => t.id.equals(id))).getSingle();
  }

  String _generateInviteCode() {
    return List.generate(6, (_) => _codeAlphabet[_rng.nextInt(_codeAlphabet.length)]).join();
  }

  /// 建组：创建者自动成为 owner。邀请码冲突时重摇（6 位、32 字符空间）。
  Future<int> createGroup(String name, {int userId = kLocalUserId}) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw ArgumentError('组名不能为空');
    late int groupId;
    await transaction(() async {
      String code;
      do {
        code = _generateInviteCode();
      } while (await (select(readingGroups)
              ..where((t) => t.inviteCode.equals(code)))
          .getSingleOrNull() !=
          null);
      groupId = await into(readingGroups).insert(ReadingGroupsCompanion.insert(
          name: trimmed, inviteCode: code, ownerId: userId));
      await into(groupMembers).insert(GroupMembersCompanion.insert(
          groupId: groupId, userId: userId, role: 'owner'));
      await recordLog(
          kind: 'group', groupId: groupId, actorId: userId, summary: '创建了小组「$trimmed」');
    });
    return groupId;
  }

  /// 凭邀请码加入。已是活跃成员时幂等返回组 id。
  ///
  /// **被撤销的成员不会复活**：`revoked_at` 是组主/本人做出的移除决定，
  /// 邀请码只是准入凭证，不能替组主撤回决定。这里返回 null（与"邀请码
  /// 错误"同口径，调用方只需判断"没加入成功"），墓碑与历史归属原样保留。
  /// 重新入组需要组主重新邀请 / 清除墓碑，那是管理动作而非自助动作。
  Future<int?> joinGroupByCode(String inviteCode, {int userId = kLocalUserId}) async {
    final code = inviteCode.trim().toUpperCase();
    final group = await (select(readingGroups)
          ..where((t) => t.inviteCode.equals(code) & t.archivedAt.isNull()))
        .getSingleOrNull();
    if (group == null) return null;
    var joined = false;
    await transaction(() async {
      final existing = await (select(groupMembers)
            ..where((t) => t.groupId.equals(group.id) & t.userId.equals(userId)))
          .getSingleOrNull();
      if (existing == null) {
        // 加入即可协作：没有只读角色，新成员统一为 editor。
        await into(groupMembers).insert(GroupMembersCompanion.insert(
            groupId: group.id, userId: userId, role: 'editor'));
        joined = true;
      } else if (existing.revokedAt != null) {
        // 墓碑即"不允许再进入"。不写 revokedAt = NULL，也不记活动：
        // 静默成功会让邀请码变成绕过移除的后门。
        return;
      } else {
        // 已在组内：幂等，不重复记活动。
        joined = true;
        return;
      }
      await recordLog(
          kind: 'join',
          groupId: group.id,
          actorId: userId,
          summary: '加入了小组「${group.name}」');
    });
    return joined ? group.id : null;
  }

  /// owner 调整成员角色；只有 owner / editor 两种角色。
  ///
  /// - 把别人设为 owner 即"转让组主"：原组主降为 editor，`reading_groups.owner_id` 同步。
  /// - 把（历史多 owner 场景下的）另一个 owner 降为 editor：若 `owner_id` 指向被降级者，
  ///   同步改回操作者，避免"成员表说 editor、组表说 owner"的分裂状态。
  /// - 组内永远至少一个 owner：把唯一 owner 降级会被拒绝。
  ///
  /// `reading_groups.owner_id` 是"组主是谁"的物证（我的组列表、移出保护都以它为准），
  /// 所以任何涉及 owner 归属的变化都必须同时改这一列。
  Future<bool> setMemberRole(
      int groupId, int targetUserId, String role, int actorId) async {
    if (!const {'owner', 'editor'}.contains(role)) {
      throw ArgumentError.value(role, 'role', '非法角色');
    }
    return transaction(() async {
      final actor = await (select(groupMembers)
            ..where((t) =>
                t.groupId.equals(groupId) &
                t.userId.equals(actorId) &
                t.revokedAt.isNull()))
          .getSingleOrNull();
      if (actor?.role != 'owner') return false;
      final target = await (select(groupMembers)
            ..where((t) =>
                t.groupId.equals(groupId) & t.userId.equals(targetUserId)))
          .getSingleOrNull();
      if (target == null || target.revokedAt != null) return false;
      // 保底：组内永远至少一个 owner。把唯一 owner 降级要拒绝。
      if (target.role == 'owner' && role != 'owner') {
        final owners = await (select(groupMembers)
              ..where((t) =>
                  t.groupId.equals(groupId) &
                  t.role.equals('owner') &
                  t.revokedAt.isNull()))
            .get();
        if (owners.length <= 1) return false;
      }
      await (update(groupMembers)
            ..where((t) =>
                t.groupId.equals(groupId) & t.userId.equals(targetUserId)))
          .write(GroupMembersCompanion(role: Value(role)));

      final transferring = role == 'owner' && targetUserId != actorId;
      final demotingOtherOwner =
          role == 'editor' && target.role == 'owner' && targetUserId != actorId;
      if (transferring) {
        await (update(groupMembers)
              ..where((t) =>
                  t.groupId.equals(groupId) & t.userId.equals(actorId)))
            .write(GroupMembersCompanion(role: const Value('editor')));
        await (update(readingGroups)..where((t) => t.id.equals(groupId)))
            .write(ReadingGroupsCompanion(ownerId: Value(targetUserId)));
      } else if (demotingOtherOwner) {
        final group =
            await (select(readingGroups)..where((t) => t.id.equals(groupId)))
                .getSingleOrNull();
        if (group?.ownerId == targetUserId) {
          await (update(readingGroups)..where((t) => t.id.equals(groupId)))
              .write(ReadingGroupsCompanion(ownerId: Value(actorId)));
        }
      }

      final targetUser =
          await (select(users)..where((t) => t.id.equals(targetUserId)))
              .getSingleOrNull();
      await recordLog(
          kind: 'role',
          groupId: groupId,
          actorId: actorId,
          summary: transferring
              ? '把组主转让给了「${targetUser?.displayName ?? targetUserId}」'
              : '将成员「${targetUser?.displayName ?? targetUserId}」设为${role == 'owner' ? '组主' : '成员'}');
      return true;
    });
  }

  /// 移出成员（tombstone，保留历史标注的归属关系）。
  ///
  /// 组主不能被移出——要先转让。判据取成员表的 role，
  /// 它与 `reading_groups.owner_id` 由 [setMemberRole] 保持同步。
  Future<bool> revokeMember(int groupId, int targetUserId, int actorId) async {
    return transaction(() async {
      final actor = await (select(groupMembers)
            ..where((t) =>
                t.groupId.equals(groupId) &
                t.userId.equals(actorId) &
                t.revokedAt.isNull()))
          .getSingleOrNull();
      if (actor?.role != 'owner') return false;
      final target = await (select(groupMembers)
            ..where((t) =>
                t.groupId.equals(groupId) & t.userId.equals(targetUserId)))
          .getSingleOrNull();
      if (target == null || target.revokedAt != null) return false;
      if (target.role == 'owner') return false;
      final group = await (select(readingGroups)..where((t) => t.id.equals(groupId)))
          .getSingleOrNull();
      await (update(groupMembers)
            ..where((t) =>
                t.groupId.equals(groupId) & t.userId.equals(targetUserId)))
          .write(GroupMembersCompanion(revokedAt: Value(DateTime.now())));
      await recordLog(
          kind: 'role',
          groupId: groupId,
          actorId: actorId,
          summary: '移出了成员（${group?.name ?? groupId}）');
      return true;
    });
  }

  /// 退出小组（非组主）。写墓碑而非删行：组内标注的归属关系需要保留。
  ///
  /// 组主不能退出——组不能没有 owner，必须先转让或解散。返回 false 表示
  /// 调用者不是活跃成员，或目标正是组主。
  Future<bool> leaveGroup(int groupId, int userId) async {
    return transaction(() async {
      final me = await (select(groupMembers)
            ..where((t) =>
                t.groupId.equals(groupId) &
                t.userId.equals(userId) &
                t.revokedAt.isNull()))
          .getSingleOrNull();
      if (me == null) return false;
      if (me.role == 'owner') return false;
      final group = await (select(readingGroups)
            ..where((t) => t.id.equals(groupId)))
          .getSingleOrNull();
      // 已归档的组不必再退出——成员关系已随组失效。
      if (group == null || group.archivedAt != null) return false;
      await (update(groupMembers)
            ..where((t) => t.groupId.equals(groupId) & t.userId.equals(userId)))
          .write(GroupMembersCompanion(revokedAt: Value(DateTime.now())));
      await recordLog(
          kind: 'role',
          groupId: groupId,
          actorId: userId,
          summary: '退出了小组「${group.name}」');
      return true;
    });
  }

  /// 解散小组（仅组主）：归档整组，邀请码立即失效，组从所有人的列表消失。
  ///
  /// 归档是软删除——共享关系、组内标注与活动流原样留在库里，只是无法从
  /// 界面进入。没有回收站入口，这是有意为之：组解散属于管理动作，
  /// 不像条目那样需要恢复路径。
  Future<bool> archiveGroup(int groupId, int actorId) async {
    return transaction(() async {
      final group = await (select(readingGroups)
            ..where((t) => t.id.equals(groupId) & t.archivedAt.isNull()))
          .getSingleOrNull();
      if (group == null) return false;
      if (group.ownerId != actorId) return false;
      final actor = await _activeRole(groupId, actorId);
      if (actor != 'owner') return false;
      await (update(readingGroups)..where((t) => t.id.equals(groupId)))
          .write(ReadingGroupsCompanion(archivedAt: Value(DateTime.now())));
      await recordLog(
          kind: 'group',
          groupId: groupId,
          actorId: actorId,
          summary: '解散了小组「${group.name}」');
      return true;
    });
  }

  /// 共享论文到小组（任意有效成员；owner 与 editor 协作权限相同）。重复共享幂等。
  Future<bool> shareItemToGroup(int groupId, int itemId,
      {int userId = kLocalUserId}) async {
    return transaction(() async {
      final role = await _activeRole(groupId, userId);
      if (role == null) return false;
      await into(groupItems).insert(
        GroupItemsCompanion.insert(groupId: groupId, itemId: itemId, sharedBy: userId),
        onConflict: DoNothing(),
      );
      final group = await (select(readingGroups)..where((t) => t.id.equals(groupId)))
          .getSingleOrNull();
      final item =
          await (select(items)..where((t) => t.id.equals(itemId))).getSingleOrNull();
      await recordLog(
          kind: 'share',
          groupId: groupId,
          itemId: itemId,
          actorId: userId,
          summary: '把《${item?.title ?? itemId}》共享到「${group?.name ?? groupId}」');
      return true;
    });
  }

  Future<bool> unshareItemFromGroup(int groupId, int itemId,
      {int userId = kLocalUserId}) async {
    return transaction(() async {
      final role = await _activeRole(groupId, userId);
      if (role == null) return false;
      await (delete(groupItems)
            ..where((t) => t.groupId.equals(groupId) & t.itemId.equals(itemId)))
          .go();
      await recordLog(
          kind: 'share',
          groupId: groupId,
          itemId: itemId,
          actorId: userId,
          summary: '移出了共享论文');
      return true;
    });
  }

  Future<String?> _activeRole(int groupId, int userId) async {
    final row = await (select(groupMembers)
          ..where((t) =>
              t.groupId.equals(groupId) &
              t.userId.equals(userId) &
              t.revokedAt.isNull()))
        .getSingleOrNull();
    return row?.role;
  }

  /// 活动流追加写。业务表与活动表同事务，保证"发生了就一定有记录"。
  ///
  /// summary 是事件发生时的一次性快照——后续改名不回溯，这是活动流的常规语义。
  Future<void> recordLog({
    required String kind,
    required String summary,
    int actorId = kLocalUserId,
    int? groupId,
    int? itemId,
    int? attachmentId,
    Map<String, Object?> payload = const {},
  }) async {
    await into(activities).insert(ActivitiesCompanion.insert(
      clientUuid: newClientUuid(),
      actorId: actorId,
      groupId: Value(groupId),
      itemId: Value(itemId),
      attachmentId: Value(attachmentId),
      kind: kind,
      summary: summary,
      payloadJson: Value(jsonEncode(payload)),
    ));
  }

  // ---------------------------------------------------------------- 讨论

  /// 在小组里发一条讨论。
  ///
  /// 与论文无关，因此门槛是"有效成员"而不是 owner/editor：读者也能发言。
  /// 不写活动流——讨论本身就在讨论区可见，每条发言再记一条活动只会把
  /// 活动流刷成聊天记录。
  Future<int> postGroupMessage(
    int groupId,
    String body, {
    int userId = kLocalUserId,
  }) async {
    final text = body.trim();
    if (text.isEmpty) throw ArgumentError('发言内容不能为空');
    if (text.length > 4000) throw ArgumentError('发言过长');
    final role = await myGroupRole(groupId, userId: userId);
    if (role == null) throw StateError('不在该小组内，无法发言');

    return into(groupPosts).insert(GroupPostsCompanion.insert(
      clientUuid: newClientUuid(),
      groupId: groupId,
      userId: userId,
      body: text,
    ));
  }

  /// 删除自己发的一条讨论。软删，给局域网同步留追删依据。
  ///
  /// 只允许作者本人：`user_id` 写进 WHERE，删别人的发言影响 0 行。
  Future<bool> deleteGroupPost(int postId, {int userId = kLocalUserId}) async {
    final affected = await (update(groupPosts)
          ..where((t) => t.id.equals(postId) & t.userId.equals(userId)))
        .write(GroupPostsCompanion(
      deletedAt: Value(DateTime.now()),
      updatedAt: Value(DateTime.now()),
    ));
    return affected > 0;
  }
}
