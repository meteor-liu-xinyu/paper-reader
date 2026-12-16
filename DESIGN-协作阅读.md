# 多人协作阅读 · 设计与实施规划

> v1 · 2026-11-16
> 对象：Paper Reader（Flutter + Drift/SQLite）课程项目
> 目标：把"单人本地论文管理器"扩展为"多人一起读同一批论文"的协作库，并让新增的数据库设计成为主要得分点。

---

## 0. 先回答：标注功能做了吗

**没有。**

| 位置 | 事实 |
|---|---|
| `DESIGN.md` §8 P2 | "PDF 高亮 / 批注 / 手写" 被列为明确不做 |
| `DESIGN.md` §13.2 | 逐项落地表里写"高亮 / 批注：不做（设计已列入 P2）" |
| `lib/data/tables.dart` | 12 张表没有 annotation；`notes` 只有 `item_id + content`，无作者、无页码、无坐标 |
| ~~`lib/import/zotero_adapter.dart:108`~~ | 导入时把 Zotero 的 `annotation` 类型记录直接丢弃（v1.6 已移除 Zotero 导入，问题随之消失） |
| `archive/第一次汇报/讲稿-5min.md` P3 | 汇报口径把"PDF 批注与高亮"列为范围外 |

`notes` 不能当标注用：它挂在条目上而不是页/句子上，也没有作者与共享范围。所以协作功能的第一步不是"共享标注"，而是**先把标注做出来**，并且一开始就带上 `user_id` 与 `group_id`。

---

## 1. 目标与范围

### 1.1 三个必须能演示的场景

1. **共享共读**：A 把一篇论文共享到小组；B、C 打开同一份 PDF，在阅读器里看到彼此的高亮与批注。
2. **同句并存**：同一句话被两人标注时，两条标注按用户着色、并存不覆盖；B 能在 A 的批注下回复。
3. **进度可见**：小组面板显示每人读到第几页、标注了几条；标注列表可切"全部 / 只看我的"。

### 1.2 功能分级

**P0（协作成立的最小集）**

- 用户身份与本机当前用户
- 小组、成员、角色（owner / editor；v8 起取消 reader，协作能力两者相同）
- 论文共享到小组（`group_items`）
- 标注：页 + PDF 坐标矩形 + 引文 + 评论 + 颜色 + 作者
- 按用户维度的阅读进度（`reading_progress` 改主键）
- 标注列表、按页跳转、"只看我的"
- 小组活动流
- 权限校验（应用层 + 数据库触发器兜底）
- schema v1 → v2 迁移与迁移测试

**P1**

- 回复线程、标注修订历史、@ 提及
- 局域网同步（两台设备）
- 冲突合并界面
- 标注全文检索（FTS5，复用现有 bigram 方案）

**P2 / 明确不做**

- 实时协同光标、OT/CRDT 文本协同
- 手写、图形标注、自由绘制
- PDF 文件同步（按 `sha256` 认定同一份文件，各自本地导入即可）
- 云端账号、公网访问

---

## 2. 架构决策：多人怎么落地

| 方案 | 做法 | 数据库价值 | 成本 | 主要风险 |
|---|---|---|---|---|
| **A 单机多用户** | 一个 SQLite、多个 user，切换当前用户 | 多用户建模、权限、审计、真实并发写（双实例共用库） | 低 | 不是"多台设备"字面意义 |
| **B 局域网主机** | 一台设备/PC 跑 HTTP + SQLite，其余设备连主机 | 事务集中、会话、增量同步、冲突处理 | 高 | 服务进程、网络、工期 |
| C 云 BaaS | Supabase / Postgres | RLS、触发器 | 中 | 换库、违背本地优先、课堂网络 |

**推荐 A 作为数据模型基线，B 作为可裁剪的第二阶段。**

理由：

- 课程评分看的是模型、约束、事务、查询与迁移。A 已能交付 20 张表、三组新 N:M、权限矩阵、乐观锁、审计触发器与 v2 迁移，物证齐全。
- A 可以用"**桌面端开两个实例、指向同一个库文件**"制造真实并发写（WAL + `busy_timeout`），现场演示锁等待、唯一冲突与版本冲突，不需要网络。
- B 只在 A 之上加会话与同步层，不推翻表结构；时间不足时砍掉 B，"多人共享一个库"的语义仍然成立。

同时明确一条边界：**不做"每端一份副本 + 双向复制"**，冲突面太大。若做 B，采用"主机持有权威库、客户端连主机"的薄客户端模式；离线优先只保留给个人库。

> 若老师明确要求"两台设备同时在线"，把 B 提前到 M1，其余顺序不变。

---

## 3. 数据模型

### 3.1 新增表（P0 8 张）

| 表 | 作用 | 关键约束 |
|---|---|---|
| `users` | 用户身份 | `name_norm` UNIQUE；软删 `deleted_at` |
| `reading_groups` | 协作小组 | `invite_code` UNIQUE；`owner_id` FK；软删 `archived_at` |
| `group_members` | 用户—小组 M:N（带角色属性） | PK(`group_id`,`user_id`)；`role` CHECK 两态（v8 取消 reader）；`revoked_at` 撤销 |
| `group_items` | 论文—小组 M:N | PK(`group_id`,`item_id`)；`shared_by` FK |
| `annotations` | 标注（核心） | 唯一锚点索引；`page`/`color`/`quote` CHECK；`version` 乐观锁；`client_uuid` UNIQUE |
| `annotation_comments` | 批注回复 | FK 级联；`body` CHECK；软删 |
| `annotation_revisions` | 标注修订历史（审计） | UNIQUE(`annotation_id`,`version`) |
| `activity_events` | 小组活动流 | `verb` CHECK；`subject_type`/`subject_id` |

**P1（局域网同步，4 张）**：`sync_changes`、`sync_cursors`、`sync_conflicts`、`sessions`。
合计 12 + 12 = **24 张表**；砍掉同步层则 **20 张**。

### 3.2 改造两张已有表

| 表 | 变更 | 理由 |
|---|---|---|
| `reading_progress` | 主键由 `attachment_id` 改为 (`attachment_id`, `user_id`) | 原设计隐含单用户；多人共读必须每人一行 |
| `notes` | 增加 `user_id`，查询按当前用户过滤 | 笔记是私人对象，与共享标注区分开 |

`items` / `attachments` 不加 `user_id`：它们是共享库中的公共实体，归属关系由 `group_items` 与审计表表达。

### 3.3 关键 DDL（节选）

```sql
CREATE TABLE users (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  display_name TEXT    NOT NULL,
  name_norm    TEXT    NOT NULL UNIQUE,
  avatar_color TEXT    NOT NULL DEFAULT '#1E4FA8',
  created_at   INTEGER NOT NULL,
  deleted_at   INTEGER
);

CREATE TABLE group_members (
  group_id   INTEGER NOT NULL REFERENCES reading_groups(id) ON DELETE CASCADE,
  user_id    INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  role       TEXT    NOT NULL CHECK (role IN ('owner','editor')),  -- v8 起取消 reader
  joined_at  INTEGER NOT NULL,
  revoked_at INTEGER,
  PRIMARY KEY (group_id, user_id)
);

CREATE TABLE group_items (
  group_id  INTEGER NOT NULL REFERENCES reading_groups(id) ON DELETE CASCADE,
  item_id   INTEGER NOT NULL REFERENCES items(id) ON DELETE CASCADE,
  shared_by INTEGER NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  shared_at INTEGER NOT NULL,
  PRIMARY KEY (group_id, item_id)
);

CREATE TABLE annotations (
  id            INTEGER PRIMARY KEY AUTOINCREMENT,
  client_uuid   TEXT    NOT NULL UNIQUE,
  attachment_id INTEGER NOT NULL REFERENCES attachments(id) ON DELETE CASCADE,
  user_id       INTEGER NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  group_id      INTEGER REFERENCES reading_groups(id) ON DELETE CASCADE,
  page          INTEGER NOT NULL CHECK (page >= 1),
  color         TEXT    NOT NULL CHECK (color IN ('yellow','green','blue','pink')),
  quote         TEXT    NOT NULL CHECK (length(quote) BETWEEN 1 AND 2000),
  comment       TEXT,
  anchor_hash   TEXT    NOT NULL,
  rects_json    TEXT    NOT NULL CHECK (json_valid(rects_json)),
  version       INTEGER NOT NULL DEFAULT 1,
  created_at    INTEGER NOT NULL,
  updated_at    INTEGER NOT NULL,
  deleted_at    INTEGER
);

-- 同一用户、同一小组、同一页、同一引文只允许一条有效标注。
-- group_id 可空，NULL 互不冲突，所以必须 COALESCE —— 与 collections 根级重名同一坑。
CREATE UNIQUE INDEX ux_annotation_anchor
  ON annotations (attachment_id, user_id, COALESCE(group_id, 0), page, anchor_hash)
  WHERE deleted_at IS NULL;

CREATE TABLE reading_progress_v2 (
  attachment_id INTEGER NOT NULL REFERENCES attachments(id) ON DELETE CASCADE,
  user_id       INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  last_page     INTEGER NOT NULL DEFAULT 1,
  updated_at    INTEGER NOT NULL,
  PRIMARY KEY (attachment_id, user_id)
);
```

时间列沿用 Drift 的 `INTEGER`（Unix 秒），与现有表一致。

### 3.4 两条数据库级约束（触发器兜底）

应用层会校验权限，但数据库不能只靠应用自觉。以下两条触发器把"谁能写"和"写哪篇"钉在库里：

```sql
-- 非成员不能写组内标注；私人标注（group_id IS NULL）放行
-- （v8 前写的是 role IN ('owner','editor')，取消 reader 后与"有效成员"等价）
CREATE TRIGGER trg_annotation_require_writer
BEFORE INSERT ON annotations
WHEN NEW.group_id IS NOT NULL
BEGIN
  SELECT CASE WHEN NOT EXISTS (
    SELECT 1 FROM group_members
    WHERE group_id = NEW.group_id AND user_id = NEW.user_id
      AND revoked_at IS NULL AND role IN ('owner','editor')
  ) THEN RAISE(ABORT, 'not a writable member') END;
END;

-- 标注挂的论文必须已共享到该组，避免"组外论文被拉进组内讨论"
CREATE TRIGGER trg_annotation_require_shared
BEFORE INSERT ON annotations
WHEN NEW.group_id IS NOT NULL
BEGIN
  SELECT CASE WHEN NOT EXISTS (
    SELECT 1 FROM attachments a
    JOIN group_items gi ON gi.item_id = a.item_id AND gi.group_id = NEW.group_id
    WHERE a.id = NEW.attachment_id
  ) THEN RAISE(ABORT, 'paper not shared to group') END;
END;
```

`UPDATE` 走同构触发器（`trg_annotation_require_writer_u`，条件同样绑定 `NEW.group_id`），否则"先建私人标注再改 `group_id`"可以绕过检查。

触发器的边界要讲清楚：单机模式信任 `NEW.user_id`（本机用户可伪造），服务端模式由会话绑定用户。这是"应用层 + 数据库层"的分工，不是数据库能独立解决的身份问题。

### 3.5 关系与删除语义

新增关系：

- `users 1:N annotations / comments / revisions`
- `reading_groups 1:N group_members / group_items / activity_events`
- `users M:N reading_groups`，关联表带 `role` 属性——不是纯连接表
- `items M:N reading_groups`，经 `group_items`
- `attachments 1:N annotations`；`annotations 1:N comments / revisions`
- `users M:N attachments`，经 `reading_progress`（由 1:1 演进）

删除语义沿用现有三层思路：

| 对象 | 行为 | 理由 |
|---|---|---|
| 用户 | 软删，标注保留并显示"已注销用户" | 标注是他人讨论上下文，不能随人消失 |
| 小组 | `archived_at` 软删；成员 `revoked_at` 撤销 | 归档即解散：从所有列表消失、邀请码失效；库里保留共享与标注，界面无恢复入口 |
| 标注 | 软删墓碑，30 天后物理清理 | 同步与撤销都需要墓碑；硬删会让他端"复活" |
| 回复/修订 | 跟随标注级联物理删 | 无独立生命周期 |

### 3.6 权限矩阵

> v8 起取消只读角色：小组里只有 owner 与 editor（界面显示「组主 / 成员」），
> 两者在协作行为上完全一致；差别只在小组管理动作。旧库的 reader 行在迁移时归一为 editor。

| 动作 | owner | editor（成员） |
|---|---|---|
| 查看组内标注 | ✓ | ✓ |
| 创建/编辑/删除自己的组内标注 | ✓ | ✓ |
| 创建私人标注（`group_id IS NULL`） | ✓ | ✓ |
| 回复批注 | ✓ | ✓ |
| 参与组内讨论（`group_posts`） | ✓ | ✓ |
| 共享/取消共享论文 | ✓ | ✓ |
| 邀请/移除成员、改角色 | ✓ | ✗ |
| 删除他人标注（管理） | ✓ | ✗ |
| 归档小组（解散） | ✓ | ✗ |
| 退出小组 | ✗（须先转让或解散） | ✓ |

所有加入小组的成员都默认为 editor（本地邀请码加入与局域网扫码加入一致），
不需要"先提权再协作"。讨论触发器 `trg_group_post_require_member`
只校验"有效成员"，与角色无关。

---

## 4. 并发与一致性

多人写同一个库，必须把"冲突"当成常态而不是异常。

1. **唯一锚点**：同一用户重复标注同一句，由 `ux_annotation_anchor` 拒绝；应用捕获 UNIQUE 冲突后降级为"追加评论到已有标注"，不让用户看到报错。
2. **乐观锁**：`annotations.version` 每次更新 +1；更新语句带 `WHERE id = ? AND version = ?`，影响行数为 0 即冲突，返回当前行给界面选择"保留我的 / 采用对方 / 另存为新标注"。
3. **幂等**：客户端生成 `client_uuid`（UNIQUE），网络重试或重复导入不会产生重复行；同步层再以变更 UUID 去重。
4. **事务边界**：标注 + 修订 + 活动事件在同一事务内提交；回复 + 活动事件同事务。任一失败整体回滚，避免"有标注没事件"的半截状态。
5. **墓碑**：删除只写 `deleted_at`，同步只传墓碑；物理清理是独立的维护任务。
6. **SQLite 并发设置**：现有 WAL 保留；新增 `busy_timeout = 5000`；写事务优先 `BEGIN IMMEDIATE`，拿不到锁则退避重试（Drift 未直接暴露事务模式时，用 `customStatement` 包一层或统一走重试封装）。
7. **启动自检**：在现有 `selfCheck()` 上增加 `PRAGMA foreign_key_check`、`PRAGMA integrity_check` 与"重复锚点计数 = 0"三项断言。

---

## 5. 查询、视图与索引

### 5.1 三个视图

| 视图 | 内容 | 解决的问题 |
|---|---|---|
| `v_annotation_thread` | 标注 + 作者 + 回复数 + 最后回复时间 | 阅读器侧栏一次查完，避免逐条数回复 |
| `v_group_reader_board` | 小组 × 附件 × 成员 × 进度 × 标注数 | 成员进度面板；长表便于按人/按论文两种聚合 |
| `v_group_activity` | 活动流 + 操作者 + 论文标题 | 动态页免 N+1 |

注意：**视图不绑定当前用户**。`v_item_summary` 现有的 `last_page` 取的是所有进度的最大值，多人后会失真；v2 把该列从视图移除，改由列表查询用参数注入"我的进度"：

```sql
SELECT v.*,
       (SELECT COALESCE(MAX(rp.last_page), 0)
          FROM attachments a
          JOIN reading_progress rp ON rp.attachment_id = a.id
         WHERE a.item_id = v.id AND a.deleted_at IS NULL
           AND rp.user_id = :me) AS my_last_page
FROM v_item_summary v
```

视图保持无会话上下文，是本项目刻意遵守的边界——否则视图会随"当前用户"漂移，无法测试。

### 5.2 索引（由查询反推）

| 查询 | 索引 |
|---|---|
| 某 PDF 某页的标注 | `annotations(attachment_id, page) WHERE deleted_at IS NULL` |
| 组内时间线 | `annotations(group_id, created_at DESC) WHERE deleted_at IS NULL` |
| 我的标注 | `annotations(user_id, created_at DESC) WHERE deleted_at IS NULL` |
| 锚点去重 | `ux_annotation_anchor`（表达式 + 部分索引） |
| 批注回复 | `annotation_comments(annotation_id, created_at)` |
| 用户反查小组 | `group_members(user_id)` |
| 论文反查小组 | `group_items(item_id)` |
| 我的最近阅读 | `reading_progress(user_id, updated_at DESC)` |
| 活动流 | `activity_events(group_id, created_at DESC)` |
| 修订历史 | `annotation_revisions(annotation_id, version)` |

报告中给 `EXPLAIN QUERY PLAN` 前后对比：至少"按组时间线"与"某页标注"两条，证明表达式唯一索引与部分索引都被用上。

---

## 6. 迁移 v1 → v2

`schemaVersion` 从 1 升到 2，登记 `migrationSteps[1]`，并补一条"旧库升级"测试。步骤：

1. 建 `users`，插入本机用户（`id = 1`，显示名如"我"）。
2. 建小组、成员、共享、标注、回复、修订、活动七张表及索引。
3. `DROP VIEW v_item_summary`（它引用了 `reading_progress`，先拆依赖）。
4. **重建 `reading_progress`**：`RENAME` 旧表 → 建新表 → `INSERT ... SELECT attachment_id, 1, last_page, updated_at` → 删旧表。
5. **重建 `notes`**：增加 `user_id NOT NULL DEFAULT 1` 与外键，旧笔记归本机用户。
6. 按新结构重建 `v_item_summary`（去掉 `last_page`），再建三个新视图与触发器。
7. 补索引，跑 `foreign_key_check` 与 `json_valid('[]')` 探测（JSON1 不可用则降级为应用层校验）。

必须注意的坑：

- **`PRAGMA foreign_keys` 在事务内是空操作**。Drift 的迁移在事务中执行，不能靠"临时关外键"来做重建。因此重建顺序要设计成"没有子表引用被重建表"：`reading_progress` 没有子表，`notes` 也没有，先删视图再重建即可。
- `ALTER TABLE ... RENAME` 在 `legacy_alter_table = OFF`（默认）时会改写其他表对它的引用；本项目这两张表都没有被引用，安全。
- 迁移测试要覆盖：旧数据仍在、每附件恰好一行进度、笔记归属、锚点唯一索引生效、触发器拒绝越权、`v_item_summary` 可查。

---

## 7. 局域网协作（已实现）

协作不是"同步"。同步是用户触发的一次数据搬运；协作是**加入之后，组的边界
之内始终是同一份内容**。因此界面上没有同步按钮、没有进度条、没有"同步完成"，
只有"协作中 / 未开启"。

### 7.1 角色与流程

1. **组主开放小组**：进入小组页 → 点「开启」→ 本机 `HttpServer` 监听 8787，
   页面显示 `http://192.168.x.x:8787` 与组邀请码。服务跑在应用级 provider 上，
   离开小组页不会断。
2. **成员加入**：小组页 → 「加入局域网小组」→ 填地址、邀请码、称呼。
   主机校验邀请码，在 `users` 建行（或复用同 `client_uuid` 的行），在
   `group_members` 插 `editor`，然后把该组现有内容整体下发。
3. **加入之后**：组页面每 3 秒做一次往返（推自己的写 → 拉全组 → 补双向 PDF），
   成员不需要做任何操作。主机侧不需要轮询：成员的写一落库，Drift 的流查询
   就会刷新主机界面。

### 7.2 共享边界（这是与"整库同步"的本质区别）

`lib/sync/group_data.dart` 里每张表都有明确的归属条件：

| 表 | 组内可见范围 |
|---|---|
| `items` / `attachments` | 只含 `group_items` 里本组的条目与其 PDF |
| `item_authors` / `authors` / `item_tags` / `tags` | 只含上述条目的作者与标签 |
| `annotations` | `group_id = ?`（私人标注 `group_id IS NULL`，永不外发） |
| `annotation_comments` | 上述标注下的回复 |
| `reading_progress` | 本组附件上的进度（共读面板用） |
| `activities` | `group_id = ?` |
| `reading_groups` / `group_members` / `group_items` | 本组 |
| `users` | 组员 + 组内标注与活动的作者 |

`collections` / `notes` / `item_sources` / `item_collections` 不在契约里，
它们属于私人书库结构。

### 7.3 双向写入的过滤

每个人只推**自己的写**（`dumpMineData`）：自己的标注、自己的回复、自己的进度、
自己共享的条目、自己发起的活动。这样不会把从主机收到的别人的行再推回去，
冲突面自然收敛为零。

主机侧 `applyGroupData(actorId: ...)` 再校验一次：标注必须
`group_id = 提交者的组` 且 `user_id = 提交者`；组与成员关系一律拒绝
（主机权威）；`group_items` 只插入不覆盖（共享只增不减）。伪造署名的行
会计入 `skipped`，不落库。

### 7.4 身份与 id 区段

一台设备一个身份。加入小组时主机按 `users.client_uuid` 判断新旧：

- 已存在 → 复用该行与其 id，不重复迁移；
- 新设备 → 分配一个 id 段（`1,000,000 × n`），在该段建 user 行。

客户端拿到 `idBase` 后做一次整体迁移：所有自增 id 平移、引用列同步改写
（`PRAGMA defer_foreign_keys`）、`sqlite_sequence` 同步抬升，标注 UPDATE
触发器临时拆除后重建。**三步缺一不可**——只改行不改序列，下一行新数据就会
从旧序列取号，正好落进主机的 id 空间。

每次应用完快照还要把序列抬到至少 `idBase`：主机的行 id 都小，显式写入会让
SQLite 把 `sqlite_sequence` 按 `max(seq, rowid)` 收敛，刚加入时 `items`
的序列会被拉回 1。

### 7.5 协议

| 方法 | 路径 | 作用 |
|---|---|---|
| GET | `/ping` | 探活，返回 `{app, schema}` |
| POST | `/join` | 邀请码报到：建/复用身份、入组、返回组快照与 `idBase` |
| GET | `/group/data` | 拉取该组完整快照 + 本机缺失的 PDF 清单 |
| POST | `/group/data` | 提交自己的写；返回应用结果、最新快照与缺失文件清单 |
| GET | `/files` | （调试用）组内已持有的 PDF 清单 |
| GET/POST | `/file?rel=` | 单个 PDF 字节，只允许该组附件 |

鉴权：`X-Collab-Code`（组邀请码）+ `X-Collab-Device`（`client_uuid`），
两者都要能对上某个未归档组的活跃成员。明文 HTTP，邀请码即准入——
防的是同网段误连，不是有备而来的攻击。

### 7.6 明确未做

增量游标（每轮全组往返，千行量级可接受）、冲突人工裁决（每人只写自己的行，
不需要）、TLS、Android 前台服务、跨网段、离线补传、删除传播（取消共享与删除
不扩散）、一台设备同时参与多个小组。

## 8. 界面与交互改动

| 位置 | 改动 |
|---|---|
| 阅读器 `reader_page.dart` | 开启 `textSelectionParams`；长按选词 → 选区 → 工具条（4 色高亮 / 加评论）；用 `pagePaintCallbacks` 按用户色画半透明矩形；点标注弹底部卡片 |
| 阅读器侧栏 | 本篇标注列表（全部 / 只看我的），按页分组，点击跳页并居中 |
| 条目详情 | "共享到小组"入口；协作者头像条（谁在读、读到第几页）；活动摘要 |
| 小组页（新） | 成员列表与角色、邀请码、共享论文列表、进度面板、活动流 |
| 全局 | 顶部当前用户切换（单机模式）；未登录/未加入组时的引导 |
| 冲突提示 | 保存失败且版本冲突时，弹"已被他人修改"的三选一对话框 |

交互实现要点：

- 选区的坐标必须存 **PDF 坐标（points）**，不能存屏幕像素；`pagePaintCallbacks` 里再用 `pageRect` 换算，才能在任意缩放/夜间反色下对齐。
- 现有"双击缩放"与文本选择手势会冲突，需要在 spike 阶段确认优先级：建议双击仅在空白处生效，选区内交给 pdfrx。
- 颜色按用户区分（`users.avatar_color` 派生），避免"两人标注同一句看不出是谁"。

---

## 9. 实施计划

| 阶段 | 内容 | 估时 | 验收物证 | 状态 |
|---|---|---|---|---|
| **M0** | 表定义、v2 迁移、种子本机用户、迁移与约束测试 | 2–3 天 | 迁移测试通过；ER 图；`sqlite_master` 清单 | ✅ 完成（§13/§14） |
| **M1** | 单人标注：选区→锚点→着色→列表→编辑/删除 | 3–5 天 | 真机录屏；锚点唯一约束测试；坐标跨缩放对齐 | ✅ 完成（§13） |
| **M2** | 用户/小组/成员/角色/共享/回复/活动/按用户进度；权限触发器；桌面双实例并发演示 | 3–4 天 | 权限矩阵测试；并发冲突日志；双实例同时标注截图 | ✅ 代码与测试完成；双实例演示脚本待录 |
| **M3** | 局域网小组协作 | 4–6 天 | 两台设备同读；组内共享空间；加入即见 | ✅ 已实现：按组交换内容 + 自动双向流传 + 身份 id 区段（§7）；增量游标与删除传播未做 |
| **M4** | 种子数据、演示脚本、PPT 增页、README/DESIGN 更新 | 2 天 | 5 分钟可复现演示路径；文档口径一致 | 🔶 文档口径与种子已完成；PPT/录屏待做 |

关键路径：M0 → M1 → M2。M1 之前先做半天 spike（pdfrx 选区回调 + 矩形绘制 + 双击冲突），失败则退回"页级高亮 + 关联评论"，这是设计里预留的最小可行形态。

---

## 10. 风险

| # | 风险 | 应对 |
|---|---|---|
| R1 | pdfrx 选区 API 与现有双击缩放/长按菜单冲突 | M1 前 spike；双击只在空白处生效；不行则降级页级高亮 |
| R2 | PDF 坐标换算错误，缩放后高亮偏移 | 只存 PDF 坐标；做 1x/2x/夜间三组对齐测试 |
| R3 | 迁移重建表出错 | 迁移测试 + 升级前自动备份；避免在事务内切 `PRAGMA foreign_keys` |
| R4 | 权限只做在界面 | 触发器兜底 + 测试直接执行非法 SQL 断言被拒 |
| R5 | 同步范围失控 | 协作以组为单位，只交换组内数据；私人文献不进任何查询结果 |
| R6 | 老师不认"同机多用户"为多人 | 已交付局域网小组，两台设备可实机演示 |
| R7 | 表数从 12 涨到 20+，文档与 PPT 不同步 | M4 集中改口径；DESIGN.md 增 §14，PPT 增一页协作模型 |

---

## 11. 汇报口径调整（必须先改）

当前项目多处写着"无服务端""无账号/无多用户""不做多端同步"：

- `DESIGN.md` §1.1 定位、§11 架构简化论证最后一行、§8 P2、§13.2
- `README.md` 功能表与"已知限制"最后两条
- `archive/第一次汇报/讲稿-5min.md` P3

新口径建议：

> **本地优先的协作阅读库**：单机数据完整可用；多人共读通过共享库（同机多用户）或局域网主机（可选）实现；不做云端账号。

这样"无服务端"从绝对命题变成"无云服务端"，与新增的局域网主机不冲突；同时保留原有离线叙事。

新增物证页（对应老师"体现数据库项目"）：

1. 协作 ER 图：三组新关系 + 角色属性 + 1:N/1:N:M 各一例
2. 权限矩阵 + 触发器拒绝越权的实际报错
3. 并发演示：双实例同时改同一条标注 → 版本冲突 → 冲突记录
4. 迁移：v1 旧库升级到 v2 的测试输出
5. 查询计划：组内时间线、某页标注两条 `EXPLAIN QUERY PLAN`
6. 活动流视图与按用户进度的聚合查询

---

## 12. 待确认（已部分回答）

1. 老师要求的是"两台设备同时在线"，还是"多人共用一个库"即可？—— **已确认需要局域网协作**，M3 从"可选"升级为"承诺交付的第三阶段"，P0 的同机多用户作为其底座。
2. 演示时是否有第二台手机/电脑可用？—— 未确认；桌面双实例可完全替代。
3. 本轮的时间预算（决定 M2 之后是否继续）。—— M0–M2 已完成，M3 排期待定。
4. 标注粒度：自由选区（推荐，带引文）还是页级高亮（实现最简）？—— **已按自由选区实现**，pdfrx spike 通过，无需降级。
5. 是否接受把"无服务端"改为"本地优先 + 局域网协作"的叙事。—— **已采纳**，DESIGN.md v4 与 README 均已改写。

---

## 13. 实现状态（M0 + M1 已落地，2026-11-18）

与原设计的偏差与决策记录：

| 项 | 设计 | 实际实现 | 原因 |
|---|---|---|---|
| v2 表子集 | 8 张 P0 表 + 4 张同步表 | 6 张：`users` / `reading_groups` / `group_members` / `group_items` / `annotations` / `annotation_comments`；`reading_progress` 主键改 `(attachment_id, user_id)`；`notes` 增 `user_id` | 修订流水（revisions）、活动流（activities）推 M2；同步表推 M3。标注功能不依赖它们 |
| 种子用户 | id=1 "我" | 同；常量集中在 `lib/data/local_identity.dart`（`kLocalUserId`），创库与 v1→v2 迁移都会播种 | 避免魔法数散落 |
| 锚点 | sha256(page+归一化引文+矩形) | `lib/core/annotation_anchor.dart`：矩形四舍五入到 0.1pt；引文折叠空白；跨页选区只取第一页 | 重复选择同一句有亚像素抖动，0.1pt 网格能吸收 |
| 去重 | UNIQUE 锚点索引报错 | 数据层捕获 `SQLITE_CONSTRAINT_UNIQUE`(2067)，回查既有行返回其 id——UI 层重复高亮无感 | 用 `extendedResultCode` 判断（`resultCode` 只到 19=CONSTRAINT） |
| 权限触发器 | INSERT + UPDATE 两个 | 四个：writer/writer_u + shared/shared_u。UPDATE 侧同构兜底，堵"私人标注改 group_id 绕过" | scratch 验证发现的绕过路径 |
| v_item_summary.last_page | 按用户过滤 | 仍为 MAX（跨用户） | M2 接入"当前用户"后再收紧；单人下等价 |
| 并发控制 | version 乐观锁 | `updateAnnotation` 带 `expectedVersion`，0 行 → `AnnotationConflictException`；删除只打 tombstone | 冲突 UI（三选一对话框）留 M2/M3，先返回错误 |
| 阅读器 | 选区→工具条→着色→列表→编辑/删除 | 全部落地：`showContextMenuAutomatically: false` + 底部 4 色工具条 + "高亮并写批注"；`pagePaintCallbacks` 按 PDF 坐标绘制，缩放/翻页自动对齐；夜间模式下颜色预反相补偿；标注列表按页分组；详情对话框支持批注编辑（乐观锁）、回复、删除、定位 | 双击缩放与选择实测不冲突（拖选走 pdfrx 手势，双击仍空白放大） |
| busy_timeout | 5000ms | `beforeOpen` 中已加 | 桌面双实例（M2 演示）共用库文件时写锁排队 |

测试覆盖（`flutter test` 65 全绿）：

- `annotation_test.dart`：创建/读回矩形完整性；锚点去重（含空白归一）；软删除后同锚点重建 + tombstone 保留；乐观锁冲突不覆盖；page/color CHECK；回复计数进线程视图；成员可写 / 非成员与被移出成员被拒 / 未共享论文拒绝 / UPDATE 改 group_id 拒绝；组内标注成员可见；双人进度互不干扰；笔记按作者隔离。
- `migration_test.dart`：手工 v1 夹具（`NativeDatabase.memory(setup:)`，`user_version=1`）→ 打开触发升级；断言 user_version=2、进度归用户 1、笔记保留、视图重建且旧数据可见、新表/索引/触发器就位、可直接写标注、`foreign_key_check` 干净。
- `database_test.dart`：结构清单扩到 18 表 + 权限触发器 + `ux_annotation_anchor`；播种用户断言。

下一步（M2）：小组管理 UI（建组/邀请码/成员角色/共享论文）、"当前用户"切换、活动流表与条目详情页协作面板、桌面双实例并发演示脚本。

---

## 14. 实现状态（M2 已落地，2026-11-18）

**Schema v3**：新增 `activities` 活动流表（纯加法迁移，v2→v3 不动既有表，保留 v1→v2→v3 完整迁移链作为物证）。三个写者索引：组时间线 / 条目时间线 / 用户时间线。

**身份轴**：
- 界面固定为 `kLocalUserId = 1`（"我"）；`currentUserIdProvider` 是常量 Provider，所有"我的"查询仍以它为参数。数据层保持无状态（每个方法带 `userId` 默认参），将来接入会话时只换 Provider 一处。
- 多身份切换卡与"填充演示数据"入口已移除。代价是界面上无法自造"两人共读"场景；需要多人数据时可走测试夹具或直接写库，桌面双实例仍可用同一个 SQLite 文件演示并发。
- "最近活动"卡：跨组聚合流，非组员按 `group_members` 过滤不可见。

**小组页**（`groups_page.dart`，底部导航第 3 位）：
- 列表 / 创建 / 邀请码加入（6 位，32 字符无歧义字母表，`Random.secure()`，冲突重摇）。
- 详情三页签：论文（共享/移出，成员均可操作）、成员（角色矩阵：owner 转让/降级、移出；唯一 owner 不可降级，tombstone 保留历史归属）、活动（组时间线）。
- 条目详情页：AppBar"共享到小组"+ "共读者进度"卡（同组成员的 last_page 聚合）。

**阅读器协作化**：
- 进度、笔记、标注可见性全部走当前身份。
- 选区工具条新增"共享范围"菜单（仅当该论文已共享到我是有效成员的组时出现）：私人 / 组名二选一；组内标注由数据库触发器二次把关（应用层下拉只是快捷方式，不是安全边界）。

**权限实现分层**（答辩口径）：

| 层 | 机制 | 覆盖 |
|---|---|---|
| 数据库 | 4 个 RAISE(ABORT) 触发器 | 组内标注写入、以及"锚点归属变化"时的改属，必须是有效成员 + 论文已共享 |

| 应用数据层 | `shareItemToGroup`/`setMemberRole`/`revokeMember` 内查成员资格/角色 | 共享（成员即可）；角色与移人（仅 owner） |
| 界面 | 下拉只列可共享组、管理按钮按 owner 显隐 | 体验 |

**测试**：`flutter test` 全绿。协作相关：`collab_test.dart` 覆盖身份规范化去重、建组即 owner、邀请码加入即 editor 且幂等/错码、管理权限矩阵（普通成员不能改角色/移人，owner 可，唯一 owner 保底，tombstone 移出）、成员可共享与写组内标注 + 非成员被拒、可写组列表随成员资格变化、活动流四类事件齐全、非组员不可见；`group_collab_test.dart` 覆盖成员共享/讨论/进度端到端同步与伪造他人署名/组结构被拒。

**已完成**：局域网小组协作（§7）；双实例并发可验证；README/DESIGN 已改为"本地优先 + 局域网协作"口径。
**待办**：删除传播、跨网段、前台服务常驻。

### 14.1 M2 复盘：schema v4 修掉的 5 个实测缺陷

上一轮交付后做了一次针对性评审，用临时探针测试（跑完即删）验证了 5 个问题，schema 随之升到 v4：

| # | 缺陷 | 根因 | 修法 |
|---|---|---|---|
| 1 | 转让组主只生效一半 | 只写 `group_members.role`，`reading_groups.owner_id` 未同步；`revokeMember` 的保护判据取的是 `owner_id` | 转让时同步 `owner_id` 并把原组主降为 `editor`；移出保护改为"目标角色是 owner 则拒绝"；UI 菜单按本人/owner 判断 |
| 2 | 被移出成员的标注、取消共享后的标注都成了只读 | `_u` 触发器对所有 UPDATE 生效，软删除也算 UPDATE，于是重新校验成员资格 → `SqliteException(1811)` | 条件收窄为 `(NEW.user_id <> OLD.user_id OR NEW.group_id IS NOT OLD.group_id)`；README §11 记了为什么必须用 `IS NOT` |
| 3 | v1→v2 迁移丢 `idx_reading_progress_updated` | 重建 `reading_progress` 时旧索引随旧表一起被删 | 迁移里补 `CREATE INDEX IF NOT EXISTS`，并在测试中断言查询计划命中 |
| 4 | 共读者面板跨组泄露 | 只校验"我在某个共享组"，没限制对方也在同组 | `loadCoReaders` 加 `gm.user_id = rp.user_id` 的同组约束 |
| 5 | 个人书架显示别人的页码 | 视图 `last_page` 是跨用户 `MAX`，列表查询不带 user | 列表 SQL 追加 `my_last_page`（按当前用户）；小组横条保留跨用户口径 |

顺带：`createAnnotation`/`addAnnotationComment` 补事务；`deleteNote`/`updateNote` 的 WHERE 带 `user_id`；建组事件 kind 改 `'group'`（`activities.kind` 的 CHECK 扩容，v4 用 `TableMigration` 重建该表并恢复索引）；`users.avatar_color` 注释改为"头像底色"。测试从 76 增至 84 例，新增用例直接对应上表 1–5。
