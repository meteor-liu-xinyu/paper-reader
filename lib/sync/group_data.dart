/// 局域网协作的数据契约：**以小组为单位**，不是整库。
///
/// 一台设备加入某个小组后，看到的只是这个组的共享空间：组、成员、组内
/// 共享的论文与 PDF、组内标注与回复、组内阅读进度、组活动。私人文献、
/// 私人标注、未共享的 PDF、集合与笔记永远不出本机——它们不在任何一条
/// 查询的返回结果里，而不是"在别处被过滤掉"。
///
/// 三个方向各有不同的规则：
/// - [dumpGroupData]：主机侧的完整组视图；
/// - [dumpMineData]：成员侧只导出"自己的写"，避免把收到的行推回去覆盖别人；
/// - [applyGroupData]：接收端按提交者身份与角色逐个校验，挡住伪造与越权写入。
library;

import 'dart:convert';

import 'package:drift/drift.dart' show TableUpdate, Variable;

import '../core/text_util.dart';
import '../data/database.dart';

/// 组协作涉及的表，顺序即应用顺序（父表先落，子表后落）。
///
/// 不含 `collections` / `notes` / `item_sources` / `item_collections`：
/// 它们属于私人书库结构，与共读无关。
const List<String> kGroupTables = [
  'users',
  'authors',
  'tags',
  'items',
  'attachments',
  'item_authors',
  'item_tags',
  'reading_groups',
  'group_members',
  'group_items',
  'annotations',
  'annotation_comments',
  'reading_progress',
  'activities',
  'group_posts',
];

/// 每表冲突目标。必须与 schema 主键一致，否则 upsert 会退化成插入。
const Map<String, List<String>> kGroupPrimaryKeys = {
  'users': ['id'],
  'authors': ['id'],
  'tags': ['id'],
  'items': ['id'],
  'attachments': ['id'],
  'item_authors': ['item_id', 'author_id'],
  'item_tags': ['item_id', 'tag_id'],
  'reading_groups': ['id'],
  'group_members': ['group_id', 'user_id'],
  'group_items': ['group_id', 'item_id'],
  'annotations': ['id'],
  'annotation_comments': ['id'],
  'reading_progress': ['attachment_id', 'user_id'],
  'activities': ['id'],
  'group_posts': ['id'],
};

/// 只插入、不覆盖的表。
///
/// `group_items` 的主键是 (group_id, item_id)，但语义上有 `shared_by`。
/// 若允许覆盖，后加入的成员重推同一篇论文会把共享者改成自己，活动流与
/// 权限判断都跟着错。共享只增不减，重复插入直接忽略。
const Set<String> kInsertOnlyTables = {'group_items'};

/// 应用结果：成功行数、跳过行数、失败摘要。
class GroupApplyResult {
  GroupApplyResult({
    required this.applied,
    required this.skipped,
    required this.errors,
  });

  final int applied;
  final int skipped;
  final List<String> errors;

  static GroupApplyResult empty() =>
      GroupApplyResult(applied: 0, skipped: 0, errors: const []);
}

/// 组内共享的条目 id。
Future<Set<int>> groupItemIds(AppDatabase db, int groupId) async {
  final rows = await db.customSelect(
    'SELECT item_id FROM group_items WHERE group_id = ?',
    variables: [Variable<int>(groupId)],
  ).get();
  return {for (final r in rows) r.data['item_id'] as int};
}

/// 组内共享条目的 PDF 相对路径。
Future<Set<String>> groupPdfPaths(AppDatabase db, int groupId) async {
  final rows = await db.customSelect(
    'SELECT a.rel_path FROM attachments a '
    'JOIN group_items gi ON gi.item_id = a.item_id '
    'WHERE gi.group_id = ? AND a.deleted_at IS NULL',
    variables: [Variable<int>(groupId)],
  ).get();
  return {
    for (final r in rows)
      if (r.data['rel_path'] is String) r.data['rel_path'] as String,
  };
}

/// 导出某组在主机侧的完整视图。值保持 SQLite 原始类型（整数时间戳、
/// 字符串、NULL），由 JSON 层负责编码，避免时区与精度损耗。
Future<Map<String, List<Map<String, Object?>>>> dumpGroupData(
    AppDatabase db, int groupId) async {
  final itemIds =
      'SELECT item_id FROM group_items WHERE group_id = ?';

  final queries = <String, (String, int)>{
    // 成员、标注作者、活动发起人、共享者、讨论发言人都可能是"已退出但留有
    // 痕迹"的人，少了他们的行，界面上的名字会变成空白。
    //
    // 列白名单：**不下发 `client_uuid`**。它是设备身份凭据，主机端
    // `_authenticate` 只凭这一列认定"请求来自哪台设备"；一旦随快照泄露，
    // 任一成员都能用它冒充别人提交写操作。成员端只需要显示名、头像与
    // 时间戳，`id` 才是跨端引用用的键。
    'users': (
      'SELECT id, display_name, name_norm, avatar_color, created_at, deleted_at '
          'FROM users WHERE id IN ('
          'SELECT user_id FROM group_members WHERE group_id = ? '
          'UNION SELECT user_id FROM annotations WHERE group_id = ? '
          'UNION SELECT actor_id FROM activities WHERE group_id = ? '
          'UNION SELECT shared_by FROM group_items WHERE group_id = ? '
          'UNION SELECT user_id FROM group_posts WHERE group_id = ?)',
      5
    ),
    'authors': (
      'SELECT * FROM authors WHERE id IN ('
          'SELECT author_id FROM item_authors WHERE item_id IN ($itemIds))',
      1
    ),
    'tags': (
      'SELECT * FROM tags WHERE id IN ('
          'SELECT tag_id FROM item_tags WHERE item_id IN ($itemIds))',
      1
    ),
    'items': ('SELECT * FROM items WHERE id IN ($itemIds)', 1),
    'attachments': (
      'SELECT * FROM attachments WHERE item_id IN ($itemIds)',
      1
    ),
    'item_authors': (
      'SELECT * FROM item_authors WHERE item_id IN ($itemIds)',
      1
    ),
    'item_tags': ('SELECT * FROM item_tags WHERE item_id IN ($itemIds)', 1),
    // 列白名单：**不下发 `invite_code`**。邀请码即准入凭证，成员加入时
    // 已经用过，之后没有任何场景需要它；下发只会让"一个成员"变成"一条
    // 新的邀请入口"。成员端首次落库时这一列由 apply 侧补占位值
    // （见 [_insertDefaults]），已有行原样保留。
    'reading_groups': (
      'SELECT id, name, owner_id, created_at, archived_at '
          'FROM reading_groups WHERE id = ?',
      1
    ),
    'group_members': ('SELECT * FROM group_members WHERE group_id = ?', 1),
    'group_items': ('SELECT * FROM group_items WHERE group_id = ?', 1),
    'annotations': ('SELECT * FROM annotations WHERE group_id = ?', 1),
    'annotation_comments': (
      'SELECT * FROM annotation_comments WHERE annotation_id IN ('
          'SELECT id FROM annotations WHERE group_id = ?)',
      1
    ),
    'reading_progress': (
      'SELECT * FROM reading_progress WHERE attachment_id IN ('
          'SELECT id FROM attachments WHERE item_id IN ($itemIds))',
      1
    ),
    'activities': ('SELECT * FROM activities WHERE group_id = ?', 1),
    'group_posts': ('SELECT * FROM group_posts WHERE group_id = ?', 1),
  };

  final snapshot = <String, List<Map<String, Object?>>>{};
  for (final entry in queries.entries) {
    final (sql, params) = entry.value;
    final rows = await db.customSelect(
      sql,
      variables: [for (var i = 0; i < params; i++) Variable<int>(groupId)],
    ).get();
    snapshot[entry.key] = [
      for (final row in rows) Map<String, Object?>.from(row.data),
    ];
  }
  return snapshot;
}

/// 导出"我在这个组里写下的一切"。
///
/// 只推自己的写，是为了避免回声：若把从主机收到别人的标注再推回去，
/// 一旦本机副本稍旧就会把别人刚改的内容覆盖回旧值。每个人只对自己的
/// 行负责，冲突面自然收敛为零。
Future<Map<String, List<Map<String, Object?>>>> dumpMineData(
  AppDatabase db,
  int groupId,
  int me,
) async {
  Future<List<Map<String, Object?>>> rows(String sql, List<Object?> args) async {
    final result = await db.customSelect(
      sql,
      variables: [
        for (final arg in args)
          arg is int ? Variable<int>(arg) : Variable<String>('$arg'),
      ],
    ).get();
    return [
      for (final row in result) Map<String, Object?>.from(row.data),
    ];
  }

  const myItems =
      'SELECT item_id FROM group_items WHERE group_id = ? AND shared_by = ?';
  // 进度看的是"我读到哪儿"，与论文是谁共享的无关：我在别人共享的论文上
  // 读到的页码同样要推给组里，否则共读者进度面板永远只有共享者自己。
  const groupAttachments = 'SELECT id FROM attachments WHERE item_id IN '
      '(SELECT item_id FROM group_items WHERE group_id = ?)';

  final data = <String, List<Map<String, Object?>>>{
    // 自己的身份行也不带 client_uuid：主机在报到时已经存下这个凭据，
    // 之后同步不需要它；带上则等于让成员能改写主机侧的设备标识
    // （唯一索引只挡住撞车，挡不住"先占坑再自认"）。
    'users': await rows(
      'SELECT id, display_name, name_norm, avatar_color, created_at, deleted_at '
      'FROM users WHERE id = ?',
      [me],
    ),
    'authors': await rows(
      'SELECT * FROM authors WHERE id IN ('
      'SELECT author_id FROM item_authors WHERE item_id IN ($myItems))',
      [groupId, me],
    ),
    'tags': await rows(
      'SELECT * FROM tags WHERE id IN ('
      'SELECT tag_id FROM item_tags WHERE item_id IN ($myItems))',
      [groupId, me],
    ),
    'items': await rows(
      'SELECT * FROM items WHERE id IN ($myItems)',
      [groupId, me],
    ),
    'attachments': await rows(
      'SELECT * FROM attachments WHERE item_id IN ($myItems)',
      [groupId, me],
    ),
    'item_authors': await rows(
      'SELECT * FROM item_authors WHERE item_id IN ($myItems)',
      [groupId, me],
    ),
    'item_tags': await rows(
      'SELECT * FROM item_tags WHERE item_id IN ($myItems)',
      [groupId, me],
    ),
    // 组与成员关系由主机维护，成员不回写。
    'reading_groups': const [],
    'group_members': const [],
    'group_items': await rows(
      'SELECT * FROM group_items WHERE group_id = ? AND shared_by = ?',
      [groupId, me],
    ),
    'annotations': await rows(
      'SELECT * FROM annotations WHERE group_id = ? AND user_id = ?',
      [groupId, me],
    ),
    // 回复可以挂在他人的标注下，因此按"我写的"过滤而不是按标注归属。
    'annotation_comments': await rows(
      'SELECT * FROM annotation_comments WHERE user_id = ? AND annotation_id IN ('
      'SELECT id FROM annotations WHERE group_id = ?)',
      [me, groupId],
    ),
    'reading_progress': await rows(
      'SELECT * FROM reading_progress WHERE user_id = ? AND attachment_id IN ('
      '$groupAttachments)',
      [me, groupId],
    ),
    'activities': await rows(
      'SELECT * FROM activities WHERE group_id = ? AND actor_id = ?',
      [groupId, me],
    ),
    // 自己发起的讨论。别人的发言由主机快照带下来，不回推。
    'group_posts': await rows(
      'SELECT * FROM group_posts WHERE group_id = ? AND user_id = ?',
      [groupId, me],
    ),
  };
  return data;
}

/// 把一份组快照写入本地库。
///
/// `actorId` 非空时进入"成员提交"模式：只有属于该组、且署名是提交者本人的行
/// 才会落库。主机的组信息与成员关系一律拒绝——那是主机的权威，成员只能读。
/// 单行失败只跳过该行，不中断整批：一条约束冲突不该让整轮协作白跑。
///
/// [actorRole] 是提交者在组里的角色（由主机鉴权时查出）。归属校验之外还要
/// 过角色校验：`reader` 只允许写"自己的行"（身份、进度、讨论、回复），
/// 共享内容（论文、附件、标注、活动、组结构）一律拒绝。传 null 表示
/// "主机应用自己的快照"或调用方不掌握角色，保持历史行为——**只有主机应用
/// 成员提交时才有必要传角色**，成员应用主机快照走的是非校验路径。
Future<GroupApplyResult> applyGroupData(
  AppDatabase db,
  Map<String, dynamic> payload, {
  required int groupId,
  int? actorId,
  String? actorRole,
}) async {
  final verifying = actorId != null;
  final readOnlyActor = actorRole == 'reader';

  final allowedItems = <int>{};
  final allowedAnnotations = <int>{};
  final allowedAttachments = <int>{};
  if (verifying) {
    allowedItems.addAll(await groupItemIds(db, groupId));
    final items = payload['group_items'];
    if (items is List) {
      for (final raw in items) {
        if (raw is! Map) continue;
        if (raw['shared_by'] != actorId) continue;
        final id = raw['item_id'];
        if (id is int) allowedItems.add(id);
      }
    }

    final annotations = await db.customSelect(
      'SELECT id FROM annotations WHERE group_id = ?',
      variables: [Variable<int>(groupId)],
    ).get();
    for (final row in annotations) {
      final id = row.data['id'];
      if (id is int) allowedAnnotations.add(id);
    }
    if (payload['annotations'] is List) {
      for (final raw in payload['annotations'] as List) {
        if (raw is! Map) continue;
        if (raw['group_id'] != groupId || raw['user_id'] != actorId) continue;
        // reader 的标注行会被下面的角色校验拒掉，不能让它们顺手把
        // "可回复范围"扩到本组之外（回复本身仍有外键兜底，但少一条
        // 通往别人的标注的路径总归更好）。
        if (readOnlyActor) continue;
        final id = raw['id'];
        if (id is int) allowedAnnotations.add(id);
      }
    }

    if (allowedItems.isNotEmpty) {
      final attachments = await db.customSelect(
        'SELECT id FROM attachments WHERE item_id IN '
        '(${List.filled(allowedItems.length, '?').join(', ')})',
        variables: [for (final id in allowedItems) Variable<int>(id)],
      ).get();
      for (final row in attachments) {
        final id = row.data['id'];
        if (id is int) allowedAttachments.add(id);
      }
    }
    if (payload['attachments'] is List) {
      for (final raw in payload['attachments'] as List) {
        if (raw is! Map) continue;
        final itemId = raw['item_id'];
        final id = raw['id'];
        if (itemId is int && id is int && allowedItems.contains(itemId)) {
          allowedAttachments.add(id);
        }
      }
    }
  }

  bool allowRow(String table, Map<String, Object?> row) {
    if (!verifying) return true;
    // reader 只读（共享内容）。例外只有四类"自己的行"：身份、进度、
    // 讨论、回复——讨论区对读者开放是产品语义（见 postGroupMessage）。
    // 其余表落回 false，不必逐个列举：漏写一项就是越权写入。
    if (readOnlyActor) {
      switch (table) {
        case 'users':
          return row['id'] == actorId;
        case 'reading_progress':
          return row['user_id'] == actorId &&
              allowedAttachments.contains(row['attachment_id']);
        case 'group_posts':
          return row['group_id'] == groupId && row['user_id'] == actorId;
        case 'annotation_comments':
          return row['user_id'] == actorId &&
              allowedAnnotations.contains(row['annotation_id']);
        default:
          return false;
      }
    }
    switch (table) {
      case 'users':
        return row['id'] == actorId;
      // 组与成员关系由主机决定，成员推上来的一律忽略。
      case 'reading_groups':
      case 'group_members':
        return false;
      case 'group_items':
        return row['group_id'] == groupId && row['shared_by'] == actorId;
      case 'items':
        return allowedItems.contains(row['id']);
      case 'attachments':
      case 'item_authors':
      case 'item_tags':
        return allowedItems.contains(row['item_id']);
      case 'authors':
      case 'tags':
        return true;
      case 'annotations':
        return row['group_id'] == groupId && row['user_id'] == actorId;
      case 'annotation_comments':
        return row['user_id'] == actorId &&
            allowedAnnotations.contains(row['annotation_id']);
      case 'reading_progress':
        return row['user_id'] == actorId &&
            allowedAttachments.contains(row['attachment_id']);
      case 'activities':
        return row['group_id'] == groupId && row['actor_id'] == actorId;
      // 讨论：成员只能以自己名义发言，且必须属于本组。
      case 'group_posts':
        return row['group_id'] == groupId && row['user_id'] == actorId;
      default:
        return false;
    }
  }

  var applied = 0;
  var skipped = 0;
  final errors = <String>[];
  final touched = <String>{};

  for (final table in kGroupTables) {
    final rows = payload[table];
    if (rows is! List || rows.isEmpty) continue;

    final columns = await _columnsOf(db, table);
    final pk = kGroupPrimaryKeys[table]!;
    if (!pk.every(columns.contains)) {
      skipped += rows.length;
      errors.add('$table: 主键列缺失，整表跳过');
      continue;
    }

    for (final raw in rows) {
      if (raw is! Map) continue;
      // 只保留本地真实存在的列：对端 schema 更新时忽略多出来的列。
      //
      // 反向规则同样重要：**快照里没有的列一律不写**。`_upsert` 的
      // `DO UPDATE` 只覆盖 payload 里出现的列，所以被 [dumpGroupData]
      // 白名单排除的 `users.client_uuid` / `reading_groups.invite_code`
      // 不会被"缺列更新"清成 NULL——那正是本机身份与邀请码的来源。
      // 只有新行插入时缺列才需要兜底：NOT NULL 的 `invite_code` 由
      // [_insertDefaults] 补一个占位值。
      final row = <String, Object?>{};
      for (final entry in raw.entries) {
        final key = entry.key.toString();
        if (columns.contains(key)) row[key] = entry.value;
      }
      if (row.isEmpty || !pk.every(row.containsKey)) {
        skipped++;
        continue;
      }
      if (!allowRow(table, row)) {
        skipped++;
        continue;
      }

      try {
        await _upsert(db, table, pk, row);
        applied++;
        touched.add(table);
      } catch (e) {
        // 用户行撞唯一索引时改名重试：见 _renamedUserName。
        var retried = false;
        if (table == 'users') {
          final renamed = await _renamedUserName(db, row);
          if (renamed != null) {
            try {
              await _upsert(db, table, pk, {...row, ...renamed});
              applied++;
              touched.add(table);
              retried = true;
            } catch (_) {
              // 改名也救不回来，按原错误计一次跳过。
            }
          }
        }
        if (!retried) {
          skipped++;
          if (errors.length < 5) errors.add('$table: ${_shortError(e)}');
        }
      }
    }
  }

  // customStatement 不会自动通知 Drift 的流查询。少了这一步，主机端
  // 列表要等重新进页面才变——成员那边已经看到新标注了，主机这边像没收到。
  if (touched.isNotEmpty) {
    db.notifyUpdates({for (final table in touched) TableUpdate(table)});
  }

  return GroupApplyResult(applied: applied, skipped: skipped, errors: errors);
}

Future<Set<String>> _columnsOf(AppDatabase db, String table) async {
  final rows = await db.customSelect("PRAGMA table_info('$table')").get();
  return {for (final r in rows) r.data['name'] as String};
}

/// 按主键 upsert 一行。[kInsertOnlyTables] 里的表退化为 `DO NOTHING`。
///
/// 插入列 = payload 里出现的列 + [_insertDefaults] 补的 NOT NULL 占位列。
/// 占位列**不参与** `DO UPDATE SET`：它们只解决"新行插不进去"，绝不覆盖
/// 本机已有值（否则每轮同步都会把本机邀请码改写成占位码）。
Future<void> _upsert(
  AppDatabase db,
  String table,
  List<String> pk,
  Map<String, Object?> row,
) async {
  final fillers = _insertDefaults(table, row);
  final values = <String, Object?>{...fillers, ...row};
  final names = values.keys.toList();
  final insertOnly = kInsertOnlyTables.contains(table);
  final updates = insertOnly
      ? ''
      : names
          .where((c) => !pk.contains(c) && !fillers.containsKey(c))
          .map((c) => '$c = excluded.$c')
          .join(', ');
  final placeholders = List.filled(names.length, '?').join(', ');
  final conflict = pk.join(', ');
  final sql = updates.isEmpty
      ? 'INSERT INTO $table (${names.join(', ')}) VALUES ($placeholders) '
          'ON CONFLICT($conflict) DO NOTHING'
      : 'INSERT INTO $table (${names.join(', ')}) VALUES ($placeholders) '
          'ON CONFLICT($conflict) DO UPDATE SET $updates';
  await db.customStatement(sql, [
    for (final name in names) _toSqlValue(values[name]),
  ]);
}

/// 快照白名单省略掉的 NOT NULL 列，插入新行时的占位值。
///
/// 目前只有 `reading_groups.invite_code`：真正邀请码是主机的准入凭证，
/// 不下发给成员；但列上有 NOT NULL + UNIQUE，成员端首次落库必须给值。
/// 占位码以 `SYNC-` 开头，与真实的 6 位邀请码（无歧义字母表）一眼可分，
/// 也不参与任何认证——`_authenticate` 只读主机本地 `reading_groups`。
Map<String, Object?> _insertDefaults(String table, Map<String, Object?> row) {
  if (table == 'reading_groups' && !row.containsKey('invite_code')) {
    return {'invite_code': 'SYNC-${row['id']}'};
  }
  return const {};
}

/// 给撞了唯一索引的用户行找一个可用名字。
///
/// `users.name_norm` 是唯一索引，而两台设备出厂都叫「我」。对方那行如果沿用
/// 本机已有的名字，整行会被约束挡掉——成员列表是 `JOIN users`，人就从名单里
/// 消失了，看起来像"组里只剩一个成员"。宁可显示「我 2」，也不能少一个人。
Future<Map<String, Object?>?> _renamedUserName(
  AppDatabase db,
  Map<String, Object?> row,
) async {
  final desired = row['display_name'];
  if (desired is! String || desired.trim().isEmpty) return null;
  final id = row['id'];
  final taken = await db.customSelect(
    'SELECT name_norm FROM users WHERE id <> ?',
    variables: [Variable<int>(id is int ? id : -1)],
  ).get();
  final used = {
    for (final r in taken)
      if (r.data['name_norm'] is String) r.data['name_norm'] as String,
  };
  var candidate = desired.trim();
  var suffix = 2;
  while (used.contains(personNameKey(candidate))) {
    if (suffix > 50) return null;
    candidate = '$desired $suffix';
    suffix++;
  }
  return {
    'display_name': candidate,
    'name_norm': personNameKey(candidate),
  };
}

Object? _toSqlValue(Object? value) {
  if (value == null || value is num || value is String) return value;
  if (value is bool) return value ? 1 : 0;
  return jsonEncode(value);
}

String _shortError(Object e) {
  final text = e.toString().replaceAll('\n', ' ');
  return text.length <= 120 ? text : '${text.substring(0, 120)}…';
}
