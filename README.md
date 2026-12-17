# Paper Reader

一个**本地优先**的移动端论文管理器：Flutter + Drift(SQLite) + Riverpod，数据与 PDF 全部存放在设备本地。

支持公开数据源（DOI / OpenAlex / arXiv）与本地 PDF 导入，提供应用内 PDF 阅读、高亮批注与局域网共读：一个人开组，同一局域网内的其他设备扫码或凭地址与邀请码加入，看到的是同一个共享空间。不做云服务端。

---

## 功能

| 模块 | 内容 |
|---|---|
| 文献管理 | 条目 CRUD、多级集合、标签、作者、三态阅读状态、纯文本笔记、软删除与回收站；**条目详情 / 文献库长按可多选加入集合**，**集合页可批量添加 / 移出文献**（带搜索，取消勾选即移出集合）；标签可在条目详情手动增删，导入时自动生成 |
| 检索 | 组合筛选（状态 / 年份 / 集合子树 / 标签 / 作者）+ FTS5 全文检索（中文 bigram） |
| 导入 | **在线检索（OpenAlex 全学科 + arXiv）**：标题/关键词/作者、`title:`/`author:`/`year:` 语法、年份与开放全文筛选、相关度/被引/最新排序、分页加载、摘要预览、结果卡片显示被引与全文状态；**结果页直接勾选导入**（自动勾选未在库条目，已在库标徽章），导入完成回到文献库首页；**DOI**（CrossRef + Unpaywall）与**本地 PDF**；**参考文献快捷导入**：点 PDF 引用链接 / 选中含 DOI·arXiv 的文字弹出面板（已入库可**在分屏中打开**、未入库一键导入），或从「本文参考文献」聚合页勾选批量导入（OpenAlex + Crossref + PDF 识别）；**OpenAlex 关键词 / arXiv 分类自动成为标签**，重复导入只补空缺并合并标签；在线来源先查询、挑选后导入，导入时默认连同开放获取 PDF 一起落盘 |
| 阅读 | 全屏沉浸（点按切工具栏）、缩放面板（**50%–400%**，预设 50/100/200%、滑块 5% 步进）、捏合 / 双击缩放、续读、按用户阅读进度、滑块翻页与页码跳转、目录跳转、文档内搜索（命中高亮 + **跳转居中**）、**PDF 内外链接点击**（引用跳页 / DOI 开浏览器 / **参考文献导入**）、**阅读常亮**、**按篇记忆阅读姿态**、**页书签**、夜间反色、**双栏对照阅读**（左右各开一篇论文，需宽度 ≥ 620dp） |
| 标注 | 自由选区高亮（4 色）、批注与回复、PDF 坐标锚点 + SHA-256 去重、点高亮弹出批注、右侧页边常驻批注条（只列有文字的批注、按行高贴排、可关）、有批注处不填色只画行底细线（不遮字）、标注列表按页分组、**选中文字复制 / 复制引用 / 搜词**、**导出 Markdown（含回复）** |
| 协作 | 共读小组（邀请码 / 组主·成员两种角色：协作能力完全相同，差别只在小组管理）、**扫码加入**（组主出示二维码，成员一扫即入；手动输入地址与邀请码保留为兜底）、论文共享、活动流、共读者进度面板；权限由数据库触发器兜底 |
| 讨论 | 组内消息流，**与论文无关**：空库/空组也能用，开题、分工、结论随手记；任意成员可发言，只能删自己的；随小组协作同步。本机先建组讨论、再加入局域网小组时，本地组与消息随身份迁移保留，之后新组讨论照常双向同步 |
| 局域网协作 | 组主一键把小组开放到同一 Wi-Fi，屏幕直接出示加入二维码；成员扫码加入，立即拥有该组的论文、PDF 与标注。只交换本组内容，私人文献不出本机；加入后内容自动双向流传，界面上没有“同步”这个动作。主机地址在多网卡时自动选可达的那块：**Tailscale/组网地址 > Wi-Fi > 有线/移动数据**，Hyper-V/WSL/Docker 虚拟网卡只作兜底（可用手机浏览器打开 `http://<主机地址>:8787/ping` 自检） |
| 附件 | 追加、替换（重置进度并清理旧文件）、删除（无引用才删磁盘文件） |
| 设置 | 本机身份（默认取设备名，如 `Pixel 7`，重名自动加序号）、存储与结构自检、回收站、全局活动流、清除全部数据（整库 + PDF + 设置一并重置） |

## 快速开始

```bash
flutter pub get
dart run build_runner build        # 生成 Drift 代码
flutter test                       # 226 个用例
flutter run -d <device>
```

### 平台支持

| 平台 | 状态 | 说明 |
|---|---|---|
| Android | **主要目标**，实机使用 | 直接 `flutter build apk --release` 安装 |
| Windows | **可构建、可运行**（本机无 MSVC 时用 GitHub Actions 出包） | 桌面阅读、导入、局域网协作均可用；组主可出示二维码，但 Windows 端没有摄像头扫码实现，加入时走手动输入；见下节 |
| iOS | 配置已补齐，**尚未实机构建/验证** | 需要 macOS + Xcode（本仓库无 macOS 构建环境） |

> iOS 已声明 `NSLocalNetworkUsageDescription`（局域网共读必需）、`NSCameraUsageDescription`
>（扫码加入必需）并提供标准 `Podfile`，但未在真机上跑过；首次 `flutter build ios`
> 仍可能因签名/插件版本需要微调。

### Windows 构建（无需本机 MSVC）

Windows 版由 GitHub Actions 的 `windows-latest`（预装 Visual Studio 2022 + C++ 桌面负载）
编译，工作流见 `.github/workflows/windows-build.yml`：

- 推送到 `main` 或手动触发 `workflow_dispatch` 即构建；
- 产物为 `paper-reader-windows-x64.zip`（`paper_reader.exe` + `pdfium.dll` + `sqlite3.dll`
  等运行库，约 19 MB），可在 Actions 运行页的 Artifacts 下载；
- 本机要自己构建 Windows 版仍需安装 Visual Studio 的「使用 C++ 的桌面开发」负载，
  否则 `flutter build windows` 会在 CMake 阶段报找不到编译器。

使用注意（桌面端）：

- exe 未签名，首次运行 SmartScreen 会提示「未知发布者」，选择「更多信息 → 仍要运行」；
- 组主开启局域网协作时 Windows 防火墙会弹窗，必须选「允许」，否则其他设备连不上；
- 数据目录在 `%APPDATA%` 下（由 `path_provider` 决定），换机不会自动带走。

### 环境注意（重要）

`pdfrx` 依赖 `pdfium_dart`，后者在构建时会从 GitHub Releases 下载 PDFium 二进制。
若网络无法直连 GitHub，构建会停在 `Failed to download PDFium`。

预置脚本会通过镜像把各平台的二进制放进
`.dart_tool/hooks_runner/shared/pdfium_dart/build/chromium_7811/`，钩子检测到文件存在即跳过下载：

```bash
bash tool/seed_pdfium.sh
```

> 该目录属于构建缓存，`flutter clean` 后会消失，需要重新执行。
> 镜像地址可用 `PDFIUM_MIRROR` 环境变量覆盖。

若 `flutter test` 报 `Unable to connect to flutter_tester process`，是系统代理拦截了 localhost 的
WebSocket，临时清空代理即可：

```bash
http_proxy= https_proxy= HTTP_PROXY= HTTPS_PROXY= flutter test
```

### Android release 构建提示

> 已知构建期问题：`StripDebugSymbolsTask` 调用 NDK 的 `llvm-strip` 偶尔会在某个 `.so` 上
> 挂住（进程 CPU 为 0）。此时结束 `llvm-strip.exe` 即可让 Gradle 继续，之后该任务命中缓存不再重跑。
> 也可用 `--target-platform android-arm64` 跳过 32 位 ABI。

---

## 目录结构

```
assets/fonts/                  随包 UI 字体：Noto Sans SC 子集（Regular/Bold，GB2312+常用符号）+ OFL 许可
lib/
  core/
    text_util.dart             规范化（DOI / arXiv / 作者 / 标签）与中文 bigram 分词
    annotation_anchor.dart     标注锚点 SHA-256（0.1pt 网格量化）与客户端 UUID
  data/
    tables.dart                21 张表定义（约束写在列上）
    database.dart              建库、索引、视图、FTS5、触发器（含权限触发器）、PRAGMA、迁移链 v1→v8
    local_identity.dart        本机用户常量与身份色板
    library_queries.dart       只读查询（视图聚合、递归 CTE、筛选构造、标注线程）
    collab_queries.dart        协作查询（小组、成员、共享、活动流、按用户进度）
    mutations.dart             写入（事务、去重、软删、集合循环检测、标注 CRUD + 乐观锁）
    collab_mutations.dart      协作写入（建组/邀请/角色/共享，活动流同事务追加）
    file_store.dart            PDF 落盘、哈希去重、孤儿扫描
    models.dart                ItemSummary / ItemQuery / ItemDetail / AnnotationView / GroupSummary …
    settings_store.dart        阅读偏好与联系邮箱（系统安全存储）
  import/
    source_adapter.dart        适配器契约与解析工具
    search_query.dart          在线检索式解析（title:/author:/year:/短语/排除）
    openalex_search.dart       OpenAlex 检索（全学科、被引数、OA 全文直链、分页）
    arxiv_search.dart          arXiv 检索（AND 语义、ti:/au:/年份、分页）
    doi_adapter.dart           CrossRef 为主、doi.org 内容协商兜底
    arxiv_adapter.dart         Atom XML 解析（在线检索与导入共用）
    reference_scan.dart        PDF 文本 / 链接 / 选区里的 DOI·arXiv 识别
    reference_models.dart      参考文献候选模型、去重合并
    reference_service.dart     参考文献聚合（OpenAlex + Crossref + PDF）与补全
    reference_library.dart     参考文献在本地库的落点（已在库 / 分屏打开）
    pdf_source.dart            从 Unpaywall / CrossRef 响应里提取全文地址
    pdf_download.dart          在线全文下载（%PDF- 校验、体积上限、按域名节流）
    pdf_import_service.dart    PDF 元数据补全降级链
    pipeline.dart              统一管道：取全文 → 解析归并 → 分块事务 → 四态摘要
    rate_limiter.dart          串行节流 + Retry-After + 指数退避
  ui/                        页面与组件（含阅读器标注、小组页、身份/活动卡）
test/                        数据库、迁移、标注、协作、局域网协作、管道、导入预览、在线检索、参考文献、限流、附件测试（226 例）
tool/seed_pdfium.sh          PDFium 二进制预置
tool/make_icons.py           应用图标生成（Android mipmap + 自适应图标前景 + iOS 全套）
tool/app_icon_1024.png       图标母版预览
.github/workflows/           CI：analyze + test（ubuntu）、Windows release 构建（windows）
```

---

## 数据库设计要点

**21 张表**：`items` `authors` `item_authors` `tags` `item_tags` `collections`
`item_collections` `notes` `item_sources` `attachments` `reading_progress` `import_runs`
`users` `reading_groups` `group_members` `group_items` `annotations` `annotation_comments` `activities` `group_posts` `bookmarks`

几个刻意的设计：

1. **`item_sources` 独立成表**。一条文献可能先按 DOI 导入、之后又搜到 arXiv 版本；把 DOI / arXiv ID
   直接挂在 `items` 上无法表达"多个来源身份"，跨源去重也没有落点。
   `UNIQUE(source_type, source_key)` 是幂等导入的最终防线。
2. **`attachments.item_id` 允许为空**。PDF 常拿不到任何元数据（扫描版、无 DOI），
   强制非空会让用户卡在"必须先建条目"。孤儿 PDF 是合法状态。
3. **`reading_progress` 与附件行分离**。附件行导入后基本不可变，进度行每次翻页都可能写，
   冷热分离避免高频更新造成行变长与页分裂；多人共读后主键为 `(attachment_id, user_id)`，每人一行。
   该行还记着上次的阅读姿态（`zoom_mode` / `zoom_percent`），下次打开同一篇直接恢复；
   `bookmarks` 只存"附件 + 页"，不依赖文本层，扫描件也能用，且不参与局域网同步（私人数据）。
4. **三层删除语义**。条目软删（`deleted_at`）、附件行软删但文件保留、删除集合只解除关联。
   物理文件统一在"彻底删除"时清理 —— 先删行、再删文件，反序会产生悬空引用。
   标注与成员关系同样只打墓碑不物理删，给局域网同步层留追删依据。
5. **根级集合重名**。SQLite 的 `UNIQUE(parent_id, name_norm)` 对 `parent_id IS NULL` 不生效，
   必须用 `UNIQUE(COALESCE(parent_id, 0), name_norm)` 表达式索引。同一个坑在标注锚点
   唯一索引（`group_id` 可空）上再现，用同一手法解决。
6. **集合层级**用邻接表 + 递归 CTE，不用闭包表：集合规模在数百以内，递归成本可忽略，
   而闭包表需要触发器维护传递闭包。移动集合时用递归 CTE 做循环检测。
7. **全文检索**用 FTS5 外部内容表 + 触发器同步。中文按 bigram 展开后写入 `items.search_text`，
   否则默认 `unicode61` 分词器会让"扩散"无法命中"扩散模型"。
8. **`PRAGMA foreign_keys = ON` 必须在打开时显式设置**——SQLite 默认关闭，
   不设置时所有外键与级联声明静默失效且不报错。启动时有断言自检。
9. **标注锚点 = SHA-256(页码 + 归一化引文 + 0.1pt 网格矩形)**，配部分唯一索引做同句去重：
   重复选择同一句存在亚像素抖动，不量化就命中不了唯一约束。矩形按 PDF 坐标（points）存
   `rects_json`（带 `json_valid` CHECK），渲染时按缩放换算，任意缩放/反色下对齐。
10. **并发三件套**：`version` 乐观锁（更新带 `WHERE version = ?`，0 行即冲突）、
    `client_uuid` 幂等键（同步重试不重复建行）、软删墓碑。`busy_timeout=5000` + WAL
    支撑桌面双实例共写一个库文件。
11. **权限落在触发器**。组内标注的 INSERT/UPDATE 由 4 个 `RAISE(ABORT)` 触发器双重把关
    （成员资格 + 论文已共享）；应用层检查只是体验，绕过 Dart 直接写 SQL 同样被拒——
    测试里有专门用例断言报错文本。UPDATE 侧只在"锚点归属变化"时触发
    （`NEW.group_id IS NOT OLD.group_id`），否则软删除、改批注都会被误拦；
    比较必须用 NULL 安全的 `IS NOT`，`<>` 遇到 `NULL → 某组` 会求值为 NULL 而放行。
12. **迁移链 v1→v8 每步可测**。v2 改主键/加非空列走"RENAME→建新→回填→删旧"重建，
    不依赖事务内无效的 `PRAGMA foreign_keys = OFF`；v8 取消只读角色，把历史 `reader`
    统一归一为 `editor`。测试手搭 v1 夹具升级后断言 `foreign_key_check` 干净、旧数据完好。

## 导入管道

```
查询：Adapter.fetch ──────────────→ 预览页挑选（不写库）
导入：选中记录 → 补全钩子 → 取全文(可选) → 规范化 → 解析归并 → 分块事务(块内 savepoint) → 四态摘要
```

- **查询与导入分两步**：在线来源只做取数，结果进预览页由用户勾选；勾选后才进管道写库。
  检索词宽泛时一次性入库会污染文献库，而清理垃圾条目比重新检索贵得多。
  预览页会标出"有全文 / 仅元数据""已在库（合并）"，解析失败的条目带原因且不可勾选。

- 管道按**记录形态**抽象：元数据记录（DOI/arXiv）与文件记录（本地 PDF）走同一套阶段。
- 在线记录带 `pdfUrl` 时会先抓全文再写库：抓不到只丢附件，元数据照常入库，
  并在摘要里单列为"未取到全文"（不计入失败）。
- 去重顺序：文件哈希 → 来源键 → DOI / arXiv ID。
- 合并策略：后到者只补空缺，不覆盖已有非空值；作者仅在条目无作者时补齐。
- 事务粒度：每 50 条一块，块内每条一个 savepoint —— 一条脏数据只回滚自身。
- 限流由管道统一执行：arXiv 3 秒/次且单连接，CrossRef 保守间隔并遵守 `Retry-After`。

## 已知限制

- **PDF 内嵌元数据读不到**：pdfrx（pdfium）不暴露 XMP / DocInfo，元数据补全只能依赖
  首页文本与文件名两级。扫描版 PDF 无文本层时会退到"以文件名为标题"。
- **阅读器只有连续滚动模式**：pdfrx 没有单页布局模式，做单页需要另写一条渲染路径，
  会与文本层搜索、目录跳转互斥，因此暂不提供；翻页靠底部滑块与上下页按钮。
- **不裁切页面**：pdfrx 不提供页面级裁切参数，阅读器按页宽适配显示，用 50%–400% 缩放
  解决"看整页版式 / 看细节"两种需求；裁掉页边距需要自绘渲染器（会与文本层搜索互斥），
  暂不做。
- **扫描件（无文本层）字号偏小**：只能靠双击 / 捏合放大；同时无法文本高亮。
- 夜间模式是图层反色，彩色插图同样被反色；标注高亮做了预反相补偿，颜色显示不受影响。
- 标注为文本层选区，扫描版 PDF（无文本层）无法高亮；手写 / 自由图形标注不做。
- 一次选区跨页时只取第一页，锚点与矩形以单页为单位。
- 不做跨库 PDF 全文索引，也不做与外部文献管理软件的双向同步。
- 在线导入的全文只覆盖**开放获取**：arXiv 全覆盖；OpenAlex 优先用 `best_oa_location.pdf_url`，有 arXiv ID 时自动用 arXiv 官方 PDF；DOI 依赖 Unpaywall（需在设置里填邮箱）或 CrossRef 的 TDM 链接；订阅期刊且无 OA 版本时只入库元数据，摘要里会单列"未取到全文"。
- **在线检索的取舍**：OpenAlex 免 key 时与同网络 IP 共享每日免费额度（约 100 次检索），额度耗尽会提示限流；arXiv 官方要求 3 秒/次，翻页会明显变慢。OpenAlex 没有排除词语法（`-survey` 只在 arXiv 生效），arXiv 没有被引数（选「被引最多」会自动退回相关度）。
- **参考文献导入的覆盖边界**：引用关系来自 OpenAlex `referenced_works`（最广）、Crossref `reference`（补 DOI）与 PDF 文本里的 DOI/arXiv（补漏）；三者都没有的旧文献（无 DOI、OpenAlex 未收录）无法自动识别。批量页里的"待解析"条目导入时走 DOI/arXiv 兜底，仍解析失败会跳过并提示。点引用链接单篇导入需要 PDF 里的链接本身含 DOI/arXiv（doi.org / arXiv 直链）；出版商落地页链接不含标识时仍只打开浏览器。分屏打开要求窗口宽度 ≥ 620dp、且该文献在库中有 PDF 附件。
- **界面字体随包携带**：中文使用内置 Noto Sans SC 子集（约 4.8 MB，OFL 许可，见 `assets/fonts/`），保证 Windows / Android 渲染一致，不依赖系统兜底字体；子集覆盖 GB2312 常用字与项目全部界面文案，极生僻字（人名用字等）回退到系统字体。
- **没有备份/导出/恢复入口**：数据只在应用私有目录，换机、重装或误点「清除全部数据」后无法找回。
  升级数据库前也不会自动备份，这是当前最需要补的一块（计划中）。
- **双栏对照阅读需要宽屏**：两栏并排要求窗口宽度 ≥ 620dp（平板、桌面、手机横屏）。
  更窄的屏幕会提示改用单篇——论文是双栏排版，上下分屏后每栏放不下一列正文。
  交互：每栏顶栏的关闭只关掉这一栏，另一栏自动占满全宽；只剩一栏时不再显示关闭，
  退出对照统一用顶部返回箭头。分屏两栏各自独立记进度/标注，但旋转成窄屏时会退回单篇提示。
- 局域网协作是**同一 Wi-Fi 下的点对点共享**，明文 HTTP、邀请码即准入，**只应在可信 Wi-Fi 下使用**；
  不支持跨网段、公网或离线补传。已做的加固：快照不下发 `client_uuid` / `invite_code`、
  服务端按成员资格与署名校验写入、请求体与上传有大小上限、被移出的成员不能用原邀请码重新加入。
  成员设备**同一时间只参与一个小组**——id 区段在加入时确定，同时加入两个主机需要两套空间。
- 共享只增不减：同步层能新增与更新，但不传播「取消共享」与删除，避免把某台设备的误删扩散到全组。
- 列表一次加载全部条目（无分页），文献量到数千条后首屏与筛选会变慢；没有多选/批量操作。
- 无云端账号体系 —— 认证的作用域在公网服务，本地库的访问边界由 OS 沙箱承担。

设计到实现的完整偏差记录见 `DESIGN.md` §13。

---

## 许可

本项目基于 [MIT License](LICENSE) 开源。随包内置的 Noto Sans SC 字体遵循 SIL Open Font License 1.1，见 `assets/fonts/OFL.txt`。
