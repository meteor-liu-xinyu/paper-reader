import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/native.dart' show SqliteException;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../core/annotation_export.dart';
import '../core/citation.dart';
import '../core/margin_rail_layout.dart';
import '../import/reference_scan.dart';
import '../data/collab_queries.dart';
import '../data/database.dart';
import '../data/library_queries.dart';
import '../data/local_identity.dart';
import '../data/models.dart';
import '../data/mutations.dart';
import '../providers.dart';
import 'reader_attachment_ref.dart';
import 'reference_link_sheet.dart';
import 'references_page.dart';
import 'split_reader_page.dart';

/// 夜间模式的实现方式：对渲染结果整体反色（白底黑字 → 黑底白字）。
/// 只作用于阅读页，不改应用主题，也不改动 PDF 内容。
const _invertMatrix = <double>[
  -1, 0, 0, 0, 255, //
  0, -1, 0, 0, 255, //
  0, 0, -1, 0, 255, //
  0, 0, 0, 1, 0, //
];

/// 标注颜色：键是入库值（CHECK 约束限定），值是显示色。
const Map<String, Color> kAnnotationColors = {
  'yellow': Color(0x80FFD54F),
  'green': Color(0x8081C784),
  'blue': Color(0x8064B5F6),
  'pink': Color(0x80F48FB1),
};

/// 缩放面板的范围，以"页宽适配"为 100%。
///
/// 下限 50%：可以缩小看整页版式/双页对照；放大用于看细节。
const double _kZoomMin = 0.5;
const double _kZoomMax = 4.0;

/// 高亮画在 ColorFiltered 之内，会随页面一起被反色；
/// 夜间模式下先反相一次，最终显示回用户选的颜色。
Color _preColor(Color color, bool inverted) {
  if (!inverted) return color;
  final alpha = (color.a * 255).round().clamp(0, 255);
  final r = (color.r * 255).round().clamp(0, 255);
  final g = (color.g * 255).round().clamp(0, 255);
  final b = (color.b * 255).round().clamp(0, 255);
  return Color.fromARGB(alpha, 255 - r, 255 - g, 255 - b);
}

String _formatDay(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

class ReaderPage extends ConsumerStatefulWidget {
  const ReaderPage({
    super.key,
    required this.itemId,
    required this.attachmentId,
    required this.filePath,
    required this.title,
    required this.initialPage,
    this.embedded = false,
    this.onClose,
    this.extraActions = const <Widget>[],
  });

  /// 所属条目：复制引用、导出标注头部、切附件都要用到。
  final int itemId;
  final int attachmentId;
  final String filePath;
  final String title;
  final int initialPage;

  /// 嵌入分屏（对照阅读）时使用：不接管系统栏/常亮，顶栏压缩成一条，
  /// 底栏隐藏、页边批注条不占位，图片缓存也调小。
  final bool embedded;

  /// 嵌入时的关闭回调（由分屏页决定是退出分屏还是清空右栏）。
  final VoidCallback? onClose;

  /// 嵌入时顶栏右侧追加的按钮（左右互换、换一篇等）。
  final List<Widget> extraActions;

  @override
  ConsumerState<ReaderPage> createState() => _ReaderPageState();
}

class _ReaderPageState extends ConsumerState<ReaderPage>
    with WidgetsBindingObserver {
  final PdfViewerController _controller = PdfViewerController();
  final TextEditingController _searchController = TextEditingController();

  late final AppDatabase _db;
  Timer? _saveTimer;
  Timer? _tipTimer;
  Timer? _searchDebounce;
  PdfTextSearcher? _searcher;
  List<PdfOutlineNode> _outline = const [];

  /// 当前用户 id 的缓存。
  ///
  /// 不能在 `dispose()` 里 `ref.read`：widget 卸载后 riverpod 会抛 StateError，
  /// 退出时那次进度落盘会直接失败，并连带跳过系统栏还原与资源释放。
  /// initState 先取一次，build 里跟着设置刷新（加入小组后身份会变）。
  int? _userIdCache;
  int get _userId => _userIdCache ?? kLocalUserId;

  /// PDF 文件在打开前已经不存在（被清理 / 同步中断 / 换机恢复）。
  bool _fileMissing = false;

  /// 显式跳页后允许把新页贴回目标位置；连续滚动换页不触发。
  bool _alignAfterJump = false;

  /// 本附件的书签页（升序），用于顶栏星标状态与书签列表。
  List<int> _bookmarkPages = const [];

  /// 条目元数据（作者/年份/期刊/DOI），复制引用与导出标注时用。
  ItemDetail? _itemDetail;

  int _page = 1;
  int _pageCount = 0;
  bool _searchVisible = false;

  // 移动端阅读：默认全屏沉浸，工具栏浮在页面上、点一下切换。
  bool _chrome = false;
  bool _tipVisible = true;
  // true = 自动贴合页宽模式（打开、旋屏、翻页后回到页宽 100%）。
  // 用户手选过缩放倍率（面板 / 双击 / 捏合）后置 false，不再自动回贴。
  bool _fitWidth = true;
  // 上次构建时的屏幕方向；null = 还没测过。
  bool? _landscape;
  // 上次构建时页边批注条是否占位。用它识别"让出的宽度变了"，补一次适配。
  bool? _railShown;

  Timer? _alignTimer;
  bool _aligning = false;
  // 搜索跳转期间暂停"翻页自动回贴"，避免把命中位置推出屏幕。
  bool _searchJumping = false;
  Timer? _searchJumpTimer;
  // 底栏缩放百分比，取整后缓存，避免捏合时每帧重建。
  int? _zoomPercentShown;
  Timer? _zoomLabelTimer;
  // 搜索器初始化失败时的提示（通常是文本层还没起来）。
  String? _searchError;

  // ---- 标注状态 ----
  // 已入库标注按页分组，供 pagePaintCallbacks 直接查表绘制。
  Map<int, List<AnnotationView>> _annotationsByPage = const {};
  // 绘制回调不依赖 ref（dispose 后仍可能被触发），夜间态在此缓存。
  bool _inverted = false;
  // 当前选区 → 待保存的标注。
  int? _pendingPage;
  String? _pendingQuote;
  List<List<double>> _pendingRects = const [];
  String _pendingColor = 'yellow';
  int _selectionToken = 0;
  // 共享范围：null = 私人；否则写入选定小组（需 editor 及以上）。
  int? _pendingGroupId;
  String? _pendingGroupName;
  List<({int id, String name})> _writableGroups = const [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _db = ref.read(databaseProvider);
    _userIdCache = ref.read(currentUserIdProvider);
    _page = widget.initialPage <= 0 ? 1 : widget.initialPage;
    _fileMissing = !File(widget.filePath).existsSync();
    if (!_fileMissing) {
      _loadWritableGroups();
      unawaited(_loadReaderMeta());
      // 分屏时由 SplitReaderPage 统一管理常亮；两栏各自开关会互相抵消。
      if (!widget.embedded) {
        // 读论文时别让屏幕自动熄灭；退出/切后台时释放。
        unawaited(_setWakelock(true));
      }
    }
    // 首帧再动系统栏：此时 Scaffold 已挂载，避免和页面转场互相打架。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.embedded) return;
      _applySystemUi(false);
    });
    if (!widget.embedded) {
      _tipTimer = Timer(const Duration(seconds: 5), () {
        if (mounted) setState(() => _tipVisible = false);
      });
    }
  }

  /// 进入后台/锁屏时立刻落盘：2 秒防抖还没到就被系统回收时，
  /// 最后翻到的那一页不该丢。同时释放常亮，别让后台一直亮着屏幕。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _persist();
      if (!widget.embedded) unawaited(_setWakelock(false));
    } else if (state == AppLifecycleState.resumed && !_fileMissing) {
      if (!widget.embedded) unawaited(_setWakelock(true));
    }
  }

  /// 常亮开关。个别平台插件可能不可用，失败只影响"防熄屏"，不能影响阅读。
  Future<void> _setWakelock(bool on) async {
    try {
      if (on) {
        await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
    } catch (_) {}
  }

  /// 载入条目元数据与书签（复制引用、导出标注、顶栏星标要用）。
  Future<void> _loadReaderMeta() async {
    try {
      final detail =
          await _db.loadItemDetail(widget.itemId, userId: _userId);
      final pages =
          await _db.bookmarkPages(widget.attachmentId, userId: _userId);
      if (!mounted) return;
      setState(() {
        _itemDetail = detail;
        _bookmarkPages = pages;
      });
    } catch (_) {
      // 元数据加载失败不影响阅读本身。
    }
  }

  Future<void> _loadWritableGroups() async {
    final groups = await _db.loadWritableGroupsForAttachment(widget.attachmentId,
        userId: _userId);
    if (!mounted) return;
    setState(() {
      _writableGroups = groups;
      // 这篇论文只在一个可写小组里共享时，默认就共享给它。共读器里划的高亮
      // 本来就该进组；默认"仅自己"会让人以为同步坏了——那个入口只是一把小锁，
      // 基本没人会主动去点。多组并存时才保持私人，把选择交回用户。
      if (_pendingGroupId == null && groups.length == 1) {
        _pendingGroupId = groups.first.id;
        _pendingGroupName = groups.first.name;
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _saveTimer?.cancel();
    _tipTimer?.cancel();
    _searchDebounce?.cancel();
    _alignTimer?.cancel();
    _searchJumpTimer?.cancel();
    _zoomLabelTimer?.cancel();
    try {
      // 退出时立即落盘，不等防抖。翻页是高频事件，只在此时与静置 2 秒后写。
      // 这里用的 `_userId` 是 initState 缓存的 id，不碰 ref（卸载后 ref 会抛错）。
      _persist();
      if (!widget.embedded) {
        unawaited(_setWakelock(false));
        // 恢复系统栏，否则退回文献库还留着全屏状态。
        unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
            overlays: SystemUiOverlay.values));
      }
      _searcher?.removeListener(_onSearchUpdated);
      _searcher?.dispose();
      _controller.removeListener(_onViewerChanged);
      _searchController.dispose();
    } finally {
      // 任何清理步骤抛错都不能阻止 super.dispose() —— 否则框架会报
      // "dispose failed to call super.dispose" 并泄漏 Element。
      super.dispose();
    }
  }

  /// 系统返回 / 顶栏返回的统一处理：先逐层收起浮层，全部收起后才退出。
  void _handleBack() {
    if (_pendingQuote != null) {
      _clearSelection();
      return;
    }
    if (_searchVisible) {
      _closeSearch();
      return;
    }
    if (_chrome) {
      _setChrome(false);
      return;
    }
    _exitReader();
  }

  /// 顶栏返回：直接退出，不经过 PopScope 的逐层收起（用户明确点了返回）。
  void _exitReader() {
    _persist();
    if (widget.embedded) {
      // 分屏里"关闭"由宿主决定：左栏退出分屏，右栏清空。
      (widget.onClose ?? () => Navigator.of(context).pop()).call();
      return;
    }
    Navigator.of(context).pop();
  }

  /// 打开对照阅读：当前这篇放左栏，右栏去文献库挑。
  Future<void> _openSplit() async {
    final width = MediaQuery.sizeOf(context).width;
    if (width < SplitReaderPage.minWidth) {
      _showSnack('分屏需要横屏或更宽的屏幕（宽度 ≥ ${SplitReaderPage.minWidth.round()}dp）');
      return;
    }
    _persist();
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => SplitReaderPage(
        left: ReaderAttachmentRef(
          itemId: widget.itemId,
          attachmentId: widget.attachmentId,
          filePath: widget.filePath,
          title: widget.title,
          initialPage: _page,
        ),
      ),
    ));
    // 分屏页退出时会关闭常亮，回到单篇阅读要重新打开。
    if (mounted && !widget.embedded) unawaited(_setWakelock(true));
  }

  void _closeSearch() {
    _searchDebounce?.cancel();
    _alignTimer?.cancel();
    _searcher?.resetTextSearch();
    _searchController.clear();
    _controller.invalidate();
    if (mounted) setState(() => _searchVisible = false);
  }

  /// 显式跳页：允许落位后把新页贴回目标位置。
  Future<void> _jumpToPage(int page) async {
    final target = _pageCount > 0 ? page.clamp(1, _pageCount) : page;
    if (target < 1) return;
    if (_page != target) setState(() => _page = target);
    _alignAfterJump = true;
    await _controller.goToPage(pageNumber: target);
    _scheduleSave();
  }

  void _showSnack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 2)));
  }

  // ---------------------------------------------------------------- PDF 链接

  void _openPdfLink(PdfLink link) {
    final url = link.url;
    if (url != null) {
      // 参考文献里的 DOI / arXiv 链接先走"导入 / 分屏打开"面板；
      // 解析不出文献标识的外链仍直接交给系统浏览器。
      final raw = url.toString();
      final ids = extractReferenceIdentifiers(raw);
      if (!ids.isEmpty) {
        unawaited(_showReferenceLinkSheet(ids: ids, url: raw));
        return;
      }
      unawaited(_openExternalUri(url));
      return;
    }
    final dest = link.dest;
    if (dest != null) {
      unawaited(_jumpToPage(dest.pageNumber));
    }
  }

  /// 当前论文作为分屏左栏 / 参考文献页的引用。
  ReaderAttachmentRef get _selfRef => ReaderAttachmentRef(
        itemId: widget.itemId,
        attachmentId: widget.attachmentId,
        filePath: widget.filePath,
        title: widget.title,
        initialPage: _page,
      );

  /// 从参考文献面板 / 链接弹层里把某篇文献与当前论文并排打开。
  Future<void> _openReferenceInSplit(ReaderAttachmentRef right) async {
    _persist();
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => SplitReaderPage(left: _selfRef, right: right),
    ));
    if (!mounted) return;
    _restoreImmersive();
    unawaited(_setWakelock(true));
  }

  /// 从参考文献面板 / 链接弹层里单独打开某篇文献。
  Future<void> _openReferenceInReader(ReaderAttachmentRef ref) async {
    _persist();
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ReaderPage(
        itemId: ref.itemId,
        attachmentId: ref.attachmentId,
        filePath: ref.filePath,
        title: ref.title,
        initialPage: ref.initialPage,
      ),
    ));
    if (!mounted) return;
    _restoreImmersive();
    unawaited(_setWakelock(true));
  }

  /// 打开「本文参考文献」聚合页（OpenAlex + Crossref + PDF 文本）。
  Future<void> _openReferencesPage() async {
    _persist();
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ReferencesPage(current: _selfRef),
    ));
    if (!mounted) return;
    _restoreImmersive();
    unawaited(_setWakelock(true));
  }

  /// 嵌套页面返回后恢复阅读器全屏：单篇走正常系统栏控制，分屏栏直接把
  /// 系统栏藏回去（分屏页本身不接管系统栏）。
  void _restoreImmersive() {
    if (widget.embedded) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky,
          overlays: const []));
    } else {
      _applySystemUi(false);
    }
  }

  /// 链接 / 选区里的文献标识 → 底部面板（已在库可"在分屏中打开"）。
  Future<void> _showReferenceLinkSheet({
    required ReferenceIdentifiers ids,
    String? url,
    String rawText = '',
  }) async {
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => ReferenceLinkSheet(
        identifiers: ids,
        url: url,
        rawText: rawText,
        onOpenLink: (u) => unawaited(_openExternalUri(Uri.parse(u))),
        onOpenSplit: _openReferenceInSplit,
        onOpenReader: _openReferenceInReader,
      ),
    );
  }

  void _importReferenceFromSelection() {
    final text = _pendingQuote ?? '';
    final ids = extractReferenceIdentifiers(text);
    if (ids.isEmpty) return;
    final raw = text;
    _clearSelection();
    unawaited(_showReferenceLinkSheet(ids: ids, rawText: raw));
  }

  Future<void> _openExternalUri(Uri uri) async {
    // 只放行网页与邮件；文件/自定义 scheme 交给系统可能有风险，直接忽略。
    if (!const {'http', 'https', 'mailto'}.contains(uri.scheme)) return;
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok) _showSnack('无法打开链接');
    } catch (_) {
      _showSnack('无法打开链接');
    }
  }

  // ---------------------------------------------------------------- 页书签

  bool get _isBookmarked => _bookmarkPages.contains(_page);

  Future<void> _toggleBookmark() async {
    final page = _page;
    final wasBookmarked = _bookmarkPages.contains(page);
    try {
      if (wasBookmarked) {
        await _db.removeBookmark(
            attachmentId: widget.attachmentId, page: page, userId: _userId);
      } else {
        await _db.addBookmark(
            attachmentId: widget.attachmentId, page: page, userId: _userId);
      }
      final pages =
          await _db.bookmarkPages(widget.attachmentId, userId: _userId);
      if (!mounted) return;
      setState(() => _bookmarkPages = pages);
      _showSnack(wasBookmarked ? '已取消第 $page 页书签' : '已添加第 $page 页书签');
    } catch (e) {
      _showSnack('书签操作失败：$e');
    }
  }

  Future<void> _showBookmarkList() async {
    var pages = List<int>.from(_bookmarkPages);
    if (pages.isEmpty) {
      _showSnack('还没有书签：点顶栏的书签图标即可添加');
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                child: Row(
                  children: [
                    Text('书签', style: Theme.of(context).textTheme.titleMedium),
                    const Spacer(),
                    Text('${pages.length} 个',
                        style: Theme.of(context).textTheme.labelSmall),
                  ],
                ),
              ),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 360),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final page in pages)
                      ListTile(
                        dense: true,
                        leading: const Icon(Icons.bookmark, size: 20),
                        title: Text('第 $page 页'),
                        trailing: IconButton(
                          tooltip: '删除书签',
                          icon: const Icon(Icons.close, size: 18),
                          onPressed: () async {
                            await _db.removeBookmark(
                                attachmentId: widget.attachmentId,
                                page: page,
                                userId: _userId);
                            final fresh = await _db.bookmarkPages(
                                widget.attachmentId,
                                userId: _userId);
                            if (!mounted || !sheetContext.mounted) return;
                            setState(() => _bookmarkPages = fresh);
                            setSheetState(() => pages = List.from(fresh));
                            if (fresh.isEmpty && sheetContext.mounted) {
                              Navigator.pop(sheetContext);
                            }
                          },
                        ),
                        onTap: () {
                          Navigator.pop(sheetContext);
                          unawaited(_jumpToPage(page));
                        },
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 选区动作

  /// 选区工具条右侧「更多」菜单：复制、复制引用、在文档中搜索。
  Widget _buildSelectionMenu(ThemeData theme) {
    final canImportRef =
        !extractReferenceIdentifiers(_pendingQuote ?? '').isEmpty;
    return PopupMenuButton<String>(
      tooltip: '更多',
      icon: const Icon(Icons.more_horiz, size: 20),
      padding: EdgeInsets.zero,
      onSelected: (value) {
        switch (value) {
          case 'copy':
            unawaited(_copySelectedText());
          case 'cite':
            unawaited(_copyCitation());
          case 'search':
            _searchSelected();
          case 'importref':
            _importReferenceFromSelection();
        }
      },
      itemBuilder: (_) => [
        const PopupMenuItem(
          value: 'copy',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.copy, size: 20),
            title: Text('复制文本'),
          ),
        ),
        const PopupMenuItem(
          value: 'cite',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.format_quote, size: 20),
            title: Text('复制引用（作者/年份/页码）'),
          ),
        ),
        const PopupMenuItem(
          value: 'search',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.search, size: 20),
            title: Text('在文档中搜索'),
          ),
        ),
        if (canImportRef)
          const PopupMenuItem(
            value: 'importref',
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.download_outlined, size: 20),
              title: Text('导入这条参考文献'),
            ),
          ),
      ],
    );
  }

  Future<void> _copySelectedText() async {
    final text = _pendingQuote?.trim();
    if (text == null || text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    _showSnack('已复制所选文字');
  }

  /// 复制一段可直接粘进笔记/综述的引用：作者. (年份). 标题. 期刊. DOI. 第 N 页.
  Future<void> _copyCitation() async {
    final detail = _itemDetail;
    final page = _pendingPage ?? _page;
    if (detail == null) {
      _showSnack('条目信息尚未加载，请稍后再试');
      return;
    }
    final item = detail.item;
    final citation = formatCitation(
      title: item.title,
      year: item.year,
      venue: item.venue,
      doi: item.doi,
      authors: [for (final author in detail.authors) author.name],
      page: page,
    );
    await Clipboard.setData(ClipboardData(text: citation));
    _showSnack('已复制引用');
  }

  void _searchSelected() {
    final keyword = _pendingQuote?.trim();
    if (keyword == null || keyword.isEmpty) return;
    _clearSelection();
    setState(() => _searchVisible = true);
    _searchController.text = keyword;
    _runSearch(keyword);
  }

  // ---------------------------------------------------------------- 标注导出

  /// 把本文档的标注导出成 Markdown（引文 + 批注 + 回复），复制到剪贴板。
  Future<void> _exportAnnotations() async {
    final all = _annotationsByPage.values.expand((l) => l).toList()
      ..sort((a, b) => a.page != b.page ? a.page - b.page : 0);
    if (all.isEmpty) {
      _showSnack('还没有标注可导出');
      return;
    }
    final entries = <AnnotationExportEntry>[];
    for (final a in all) {
      var replies = const <AnnotationExportReply>[];
      try {
        final rows = await _db.loadAnnotationComments(a.id);
        replies = [
          for (final reply in rows)
            (author: reply.authorName, body: reply.body),
        ];
      } catch (_) {
        // 单条回复读失败不影响整篇导出。
      }
      entries.add((
        page: a.page,
        quote: a.quote,
        comment: a.hasComment ? a.comment : null,
        replies: replies,
      ));
    }
    final markdown = buildAnnotationMarkdown(
      title: _itemDetail?.item.title ?? widget.title,
      annotations: entries,
    );
    await Clipboard.setData(ClipboardData(text: markdown));
    _showSnack('已复制 ${all.length} 条标注（Markdown）');
  }

  /// 全屏阅读时藏起状态栏/导航栏，把整块屏幕留给页面。
  void _applySystemUi(bool chromeVisible) {
    if (widget.embedded) return;
    unawaited(SystemChrome.setEnabledSystemUIMode(
      chromeVisible ? SystemUiMode.manual : SystemUiMode.immersiveSticky,
      overlays: chromeVisible ? SystemUiOverlay.values : const [],
    ));
  }

  void _setChrome(bool visible) {
    if (widget.embedded) return;
    if (_chrome == visible) {
      if (visible && _tipVisible) setState(() => _tipVisible = false);
      return;
    }
    setState(() {
      _chrome = visible;
      _tipVisible = false;
      // 搜到一半点页面：收起面板，但保留命中的高亮。
      if (!visible) _searchVisible = false;
    });
    _tipTimer?.cancel();
    _applySystemUi(visible);
  }

  void _persist() {
    if (_page < 1) return;
    // 记下这次阅读姿态：下次打开同一附件直接恢复，不用每篇重新调。
    // manual 才存百分比；page 模式由页宽本身决定倍率。
    final mode = _fitWidth ? 'page' : 'manual';
    final percent = mode == 'manual' ? _zoomPercent() : null;
    unawaited(_db.saveReadingProgress(widget.attachmentId, _page,
        userId: _userId,
        zoomMode: mode,
        zoomPercent: percent?.clamp(50.0, 400.0).toDouble()));
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(seconds: 2), _persist);
  }

  /// 输入防抖：每敲一个字就全文档扫描一次会让 200 页的论文卡住，
  /// 300ms 内继续输入就取消上一次。
  void _onSearchInput(String value) {
    _searchDebounce?.cancel();
    _searchDebounce =
        Timer(const Duration(milliseconds: 300), () => _runSearch(value));
  }

  void _onSearchUpdated() {
    if (mounted) setState(() {});
  }

  void _runSearch(String value) {
    final keyword = value.trim();
    if (!_controller.isReady) {
      _searchError = '文档尚未加载完成';
      if (mounted) setState(() {});
      return;
    }
    try {
      _searcher ??= PdfTextSearcher(_controller)..addListener(_onSearchUpdated);
      _searchError = null;
      // searchImmediately 交给 pdfrx 全文档扫描：输入即搜，长文档会有几秒进度。
      _searcher!.startTextSearch(keyword, searchImmediately: true);
    } catch (_) {
      // 文档把文本层交给后台 isolate 期间可能取不到，下一次输入会重试。
      _searchError = '文本层尚未就绪，请稍后再试';
      if (mounted) setState(() {});
    }
  }

  /// 跳到某处命中。搜索期间要压住"翻页后回贴正文左缘"的逻辑，
  /// 否则命中位置会被重新对齐推出屏幕。
  /// 跳到某处命中，并把命中位置放到屏幕中央。
  ///
  /// 先交给 `PdfTextSearcher.goToMatch`（它负责更新"第几个命中"的状态），
  /// 再按命中矩形自己算一次居中矩阵：pdfrx 的 `ensureVisible` 只保证命中
  /// "在视口内"，靠近页顶时会停在边缘、甚至被顶栏挡住，看起来就是
  /// "定位偏上、内容不在屏幕里"。
  Future<void> _goToMatch(PdfPageTextRange match) async {
    _alignTimer?.cancel();
    _searchJumpTimer?.cancel();
    _alignAfterJump = false;
    _searchJumping = true;
    _searchJumpTimer = Timer(const Duration(seconds: 2), () {
      _searchJumping = false;
    });
    try {
      await _searcher?.goToMatch(match);
    } catch (_) {
      // 文本层尚未就绪：下面的居中会失败，保持 pdfrx 的位置即可。
    }
    try {
      if (_controller.isReady) {
        final rect = _controller.calcRectForRectInsidePage(
          pageNumber: match.pageNumber,
          rect: match.bounds,
        );
        final matrix = _controller.makeMatrixInSafeRange(
          _controller.calcMatrixFor(rect.center,
              zoom: _controller.currentZoom),
        );
        // 瞬时贴到位，避免在 pdfrx 的动画之后再播一段动画。
        _controller.value = matrix;
        if (mounted) setState(() => _page = match.pageNumber);
        _scheduleSave();
        _controller.invalidate();
      }
    } catch (_) {}
  }

  void _jumpRelative(int delta) {
    final searcher = _searcher;
    if (searcher == null || searcher.matches.isEmpty) return;
    final count = searcher.matches.length;
    final current = searcher.currentIndex;
    final next = current == null ? 0 : (current + delta + count) % count;
    unawaited(_goToMatch(searcher.matches[next]));
  }

  // ---------------------------------------------------------------- 标注交互

  /// 选区变化。拖动选柄时高频触发，取矩形用 token 防过期回写。
  void _onTextSelectionChange(PdfTextSelection selection) {
    if (!selection.hasSelectedText) {
      if (_pendingQuote != null && mounted) {
        setState(() {
          _pendingPage = null;
          _pendingQuote = null;
          _pendingRects = const [];
        });
      }
      return;
    }
    final token = ++_selectionToken;
    unawaited(() async {
      try {
        final ranges = await selection.getSelectedTextRanges();
        if (!mounted || token != _selectionToken) return;
        int? page;
        final quotes = <String>[];
        final rects = <List<double>>[];
        for (final range in ranges) {
          // 一次选区跨页时只取第一页：锚点与矩形都以单页为单位。
          page ??= range.pageNumber;
          if (range.pageNumber != page) continue;
          quotes.add(range.text);
          for (final fragment in range.enumerateFragmentBoundingRects()) {
            final b = fragment.bounds;
            if (b.isEmpty) continue;
            rects.add([b.left, b.top, b.right, b.bottom]);
          }
        }
        final quote = quotes.join(' ').trim();
        if (quote.isEmpty || rects.isEmpty) return;
        setState(() {
          _pendingPage = page;
          // 与表约束 length(quote) BETWEEN 1 AND 2000 对齐。
          _pendingQuote = quote.length > 2000 ? quote.substring(0, 2000) : quote;
          _pendingRects = rects;
        });
      } catch (_) {
        // 取选区失败不影响阅读。
      }
    }());
  }

  Future<void> _saveAnnotation({String? comment}) async {
    final page = _pendingPage;
    final quote = _pendingQuote;
    final rects = _pendingRects;
    if (page == null || quote == null || rects.isEmpty) return;
    try {
      await _db.createAnnotation(
        attachmentId: widget.attachmentId,
        page: page,
        quote: quote,
        rects: rects,
        color: _pendingColor,
        comment: comment,
        groupId: _pendingGroupId,
        userId: _userId,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('保存标注失败：$e')));
      }
      return;
    }
    // 入库成功后清掉选区；同锚点重复提交已被数据层去重，无需特判。
    try {
      await _controller.textSelectionDelegate.clearTextSelection();
    } catch (_) {}
    _controller.invalidate();
    if (!mounted) return;
    setState(() {
      _pendingPage = null;
      _pendingQuote = null;
      _pendingRects = const [];
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
          content: Text(_pendingGroupId == null ? '已保存高亮' : '已保存到「$_pendingGroupName」'),
          duration: const Duration(seconds: 1)),
    );
  }

  void _clearSelection() {
    try {
      _controller.textSelectionDelegate.clearTextSelection();
    } catch (_) {}
    setState(() {
      _pendingPage = null;
      _pendingQuote = null;
      _pendingRects = const [];
    });
  }

  /// 页面上绘制标注。pdfrx 在每页渲染后调用，坐标换算走 toRectInDocument。
  ///
  /// 两种标注分开画：
  /// - **纯高亮**（只有颜色、没有文字）：填充半透明色块，它是给正文做记号的，
  ///   色块本身就是目的；
  /// - **有批注**（写了文字）：**不填色**，只在行底画一条细线。批注内容写在
  ///   右侧栏里，正文不需要再被一层颜色闷住——填充矩形压在字上，即使 50%
  ///   不透明度也会明显降低可读性。
  ///
  /// 也就是说：页面上看到的色块 = 没写字的划线；带文字的那条反而不遮字。
  void _paintAnnotations(ui.Canvas canvas, Rect pageRect, PdfPage page) {
    final list = _annotationsByPage[page.pageNumber];
    if (list == null || list.isEmpty) return;

    final fill = ui.Paint();
    final underline = ui.Paint()..style = ui.PaintingStyle.stroke;
    // canvas 处在文档坐标系里（绘制前由 pdfrx 施加缩放），线宽要按倍率折算，
    // 否则 100% 页宽下细得看不见、放大后又粗成一条杠。
    var zoom = 1.0;
    try {
      final current = _controller.currentZoom;
      if (current > 0) zoom = current;
    } catch (_) {
      // 控制器尚未就绪时按 1 倍算，下一帧重绘会纠正。
    }
    underline.strokeWidth = (1.6 / zoom).clamp(0.5, 8.0);

    for (final annotation in list) {
      final base =
          kAnnotationColors[annotation.color] ?? kAnnotationColors['yellow']!;
      final rects = <Rect>[];
      for (final r in annotation.rects) {
        if (r.length < 4) continue;
        // 存的就是 PDF 坐标 [left, top, right, bottom]（top > bottom）。
        rects.add(PdfRect(r[0], r[1], r[2], r[3])
            .toRectInDocument(page: page, pageRect: pageRect));
      }
      if (rects.isEmpty) continue;

      if (annotation.hasComment) {
        underline.color = _preColor(base.withValues(alpha: 0.95), _inverted);
        for (final rect in rects) {
          // 贴着底边往下 1pt：落在字的下沿之外，不压任何笔画。
          final y = rect.bottom + underline.strokeWidth * 0.5;
          canvas.drawLine(Offset(rect.left, y), Offset(rect.right, y), underline);
        }
      } else {
        fill.color = _preColor(base, _inverted);
        for (final rect in rects) {
          canvas.drawRect(rect, fill);
        }
      }
    }
  }

  /// 搜索命中高亮。pdfrx 只负责算出命中的文本范围，画不画由调用方决定——
  /// 不接这个回调，搜索就只剩"跳页"、页面上什么也看不到。
  void _paintSearchMatches(ui.Canvas canvas, Rect pageRect, PdfPage page) {
    final searcher = _searcher;
    if (searcher == null) return;
    final range = searcher.getMatchesRangeForPage(page.pageNumber);
    if (range == null) return;
    final matches = searcher.matches;
    final current = searcher.currentIndex;
    final paint = ui.Paint();
    for (var i = range.start; i < range.end && i < matches.length; i++) {
      if (i < 0) continue;
      final rect = matches[i]
          .bounds
          .toRectInDocument(page: page, pageRect: pageRect);
      paint.color = _preColor(
        i == current ? const Color(0x8CFF9800) : const Color(0x66FFEB3B),
        _inverted,
      );
      canvas.drawRect(rect, paint);
    }
  }

  /// 点到了哪条标注。
  ///
  /// `documentPosition` 是 pdfrx 已经算好的文档坐标，不必自己反推变换矩阵；
  /// 标注矩形也用 `toRectInDocument` 落到同一层再比较，缩放、滚动都不影响判断。
  AnnotationView? _annotationAt(
      PdfViewerController controller, Offset documentPosition) {
    if (!controller.isReady) return null;
    final layouts = controller.layout.pageLayouts;
    final pages = controller.pages;
    // 一行字的高亮在缩小后只有几个逻辑像素高，容差要按倍率折算回文档坐标。
    final zoom = controller.currentZoom;
    final tolerance = zoom > 0 ? 5 / zoom : 5.0;
    for (var i = 0; i < layouts.length && i < pages.length; i++) {
      if (!layouts[i].contains(documentPosition)) continue;
      final list = _annotationsByPage[pages[i].pageNumber];
      if (list == null || list.isEmpty) return null;
      // 倒序：绘制时后写的盖在上层，命中也要先给它。
      for (final annotation in list.reversed) {
        for (final r in annotation.rects) {
          if (r.length < 4) continue;
          final rect = PdfRect(r[0], r[1], r[2], r[3])
              .toRectInDocument(page: pages[i], pageRect: layouts[i]);
          if (rect.inflate(tolerance).contains(documentPosition)) {
            return annotation;
          }
        }
      }
      return null;
    }
    return null;
  }

  /// 点中高亮后的就地预览：把批注文字摊在底栏，而不是只有一个色块。
  /// 回复、编辑、删除这些完整操作仍走 `_AnnotationDetailDialog`。
  Future<void> _showAnnotationPeek(AnnotationView annotation) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => _AnnotationPeekSheet(
        annotation: annotation,
        onOpen: () {
          Navigator.pop(sheetContext);
          _showAnnotation(annotation);
        },
      ),
    );
    _controller.invalidate();
  }

  Future<void> _showAnnotation(AnnotationView annotation) async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => _AnnotationDetailDialog(
        annotation: annotation,
        db: _db,
        userId: _userId,
        onJump: () {
          Navigator.pop(dialogContext);
          unawaited(_jumpToPage(annotation.page));
        },
      ),
    );
    _controller.invalidate();
  }

  Future<void> _showAnnotationList() async {
    final all = _annotationsByPage.values.expand((l) => l).toList()
      ..sort((a, b) => a.page != b.page ? a.page - b.page : 0);
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => Consumer(
        // 开关要在面板内即时回显，所以 watch 而不是 read 一次。
        builder: (context, sheetRef, _) {
          final on = sheetRef.watch(settingsProvider).value?.readerMarginRail ??
              true;
          return _AnnotationListSheet(
            annotations: all,
            railEnabled: on,
            onExport: _exportAnnotations,
            onRailChanged: (value) async {
              final current = await sheetRef.read(settingsProvider.future);
              await sheetRef
                  .read(settingsProvider.notifier)
                  .save(current.copyWith(readerMarginRail: value));
            },
            onTapAnnotation: (a) {
              Navigator.pop(sheetContext);
              unawaited(_jumpToPage(a.page));
              _showAnnotation(a);
            },
          );
        },
      ),
    );
  }

  // ---------------------------------------------------------------- 布局

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 身份以打开阅读器时的设置为准；设置稍后变化（加入小组）时同步刷新。
    _userIdCache = ref.read(currentUserIdProvider);
    if (_fileMissing) return _buildMissingFilePage(theme);
    final settings = ref.watch(settingsProvider).value;
    final inverted = settings?.readerInverted ?? false;
    final railEnabled = settings?.readerMarginRail ?? true;
    _inverted = inverted;
    _syncOrientation(MediaQuery.of(context).size);

    // 标注列表走 Drift 表监听：入库/删除后此流自动推新，重绘高亮。
    final annotations = ref
            .watch(annotationsProvider(
                (attachmentId: widget.attachmentId, userId: _userId)))
            .value ??
        const <AnnotationView>[];
    // 每次全量重建分组表——若从旧 map 累加，矩形会在半透明叠画下越来越深。
    final byPage = <int, List<AnnotationView>>{};
    for (final a in annotations) {
      byPage.putIfAbsent(a.page, () => []).add(a);
    }
    _annotationsByPage = byPage;
    final annotationCount = annotations.length;
    // 侧边条只服务"有文字的批注"：纯高亮是给正文做记号，不该占一栏宽度。
    final commentCount = annotations.where((a) => a.hasComment).length;

    // 标注集合变了必须显式重绘：pdfrx 会缓存每页的渲染结果，
    // `pagePaintCallbacks` 只在重绘时被调用，光改字段不会让新矩形出现。
    // 而保存流程里的那次 invalidate 发生在 Drift 推流之前（此时 map 还是旧的），
    // 补这一层才能让"标注完立刻看到高亮"成立，不必等翻页或缩放。
    ref.listen(
      annotationsProvider(
          (attachmentId: widget.attachmentId, userId: _userId)),
      (previous, next) {
        if (!next.hasValue) return;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _controller.invalidate();
        });
      },
    );

    Widget viewer = PdfViewer.file(
      widget.filePath,
      controller: _controller,
      initialPageNumber: _page,
      params: PdfViewerParams(
        // 反色由外层 ColorFiltered 完成，背景取反相后的目标色，避免闪白边。
        backgroundColor: inverted
            ? Colors.white
            : theme.colorScheme.surfaceContainerHighest,
        // 手机上不留 8dp 灰边，正文能多占一点宽度；页与页之间改用阴影分界。
        margin: 3,
        pageDropShadow: inverted
            ? null
            : const BoxShadow(
                color: Color(0x33000000), blurRadius: 3, offset: Offset(0, 1)),
        // Smart 初始化即"适配宽度"，旋转/分屏时保持贴合宽度并把内容居中。
        // 默认的 Legacy 会退成"适配整页"，手机上正文字号小到读不了。
        sizeDelegateProvider: const PdfViewerSizeDelegateProviderSmart(),
        // 分屏时两栏各占一半内存配额，避免两台渲染器一起把中端机吃爆。
        maxImageBytesCachedOnMemory:
            widget.embedded ? 48 * 1024 * 1024 : 100 * 1024 * 1024,
        textSelectionParams: PdfTextSelectionParams(
          enabled: true,
          // 不用 pdfrx 自带右键菜单，选完由底部工具条接管。
          showContextMenuAutomatically: false,
          onTextSelectionChange: _onTextSelectionChange,
        ),
        pagePaintCallbacks: [_paintAnnotations, _paintSearchMatches],
        // PDF 里的引用 / 章节交叉引用 / DOI 链接都可点击：外链交给系统浏览器，
        // 内部跳转直接翻到目标页。之前没传这个参数，pdfrx 根本不会创建命中区。
        linkHandlerParams: PdfLinkHandlerParams(
          linkColor: theme.colorScheme.primary.withValues(alpha: 0.10),
          onLinkTap: _openPdfLink,
        ),
        // 加载/失败用应用自己的中文界面，而不是 pdfrx 默认的蓝屏 + 英文堆栈。
        loadingBannerBuilder: (context, bytesDownloaded, totalBytes) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 28,
                  height: 28,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.4,
                    value: totalBytes != null && totalBytes > 0
                        ? bytesDownloaded / totalBytes
                        : null,
                  ),
                ),
                const SizedBox(height: 12),
                Text('正在打开 PDF…', style: theme.textTheme.bodySmall),
              ],
            ),
          );
        },
        errorBannerBuilder: (context, error, stackTrace, documentRef) {
          final hint = error is PdfPasswordException
              ? '该 PDF 受密码保护，暂不支持打开。'
              : '文件可能已损坏、不完整，或不是标准 PDF。';
          return Align(
            alignment: Alignment.center,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(28, 72, 28, 28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.error_outline,
                      size: 56, color: theme.colorScheme.error),
                  const SizedBox(height: 14),
                  Text('PDF 打开失败', style: theme.textTheme.titleMedium),
                  const SizedBox(height: 8),
                  Text(
                    hint,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                      height: 1.5,
                    ),
                  ),
                  const SizedBox(height: 20),
                  FilledButton(
                    onPressed: _exitReader,
                    child: const Text('返回文献库'),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '可在条目详情页删除该附件后重新添加。',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.outline,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
        onPageChanged: (pageNumber) {
          if (pageNumber == null) return;
          if (pageNumber != _page) setState(() => _page = pageNumber);
          _scheduleSave();
          // 只有显式跳页才回贴目标位置；连续滚动跨越页边界时对齐会
          // 把人从"刚滚到的下半页"拽回页顶，等于每页跳半屏。
          if (_alignAfterJump) {
            _alignAfterJump = false;
            _schedulePageAlign();
          }
        },
        onGeneralTap: (context, controller, details) {
          if (details.type == PdfViewerGeneralTapType.doubleTap) {
            _toggleZoom(details.localPosition);
            return true;
          }
          // 单击切换工具栏；正在选字时交给 pdfrx 自己处理（清选区）。
          if (details.type == PdfViewerGeneralTapType.tap &&
              _pendingQuote == null) {
            // 点在已有高亮上优先弹批注，不抢去开关工具栏——否则用户划完线
            // 写了批注，再点那里只会让工具栏一闪，批注永远看不到。
            final hit = _annotationAt(controller, details.documentPosition);
            if (hit != null) {
              unawaited(_showAnnotationPeek(hit));
              return true;
            }
            // 分屏时工具栏常驻，没有"点一下切工具栏"这层交互。
            if (widget.embedded) return false;
            _setChrome(!_chrome);
            return true;
          }
          return false;
        },
        onViewerReady: (document, controller) async {
          if (mounted) {
            setState(() => _pageCount = document.pages.length);
          }
          // 缩放百分比要跟着手势走；搜索器提前建好，首次输入就不必等初始化。
          controller.addListener(_onViewerChanged);
          try {
            _searcher ??=
                PdfTextSearcher(controller)..addListener(_onSearchUpdated);
          } catch (_) {
            // 文本层尚未就绪时留到首次搜索再建。
          }
          try {
            final outline = await document.loadOutline();
            if (mounted && outline.isNotEmpty) {
              setState(() => _outline = outline);
            }
          } catch (_) {
            // 目录解析失败不影响阅读
          }
          // 打开时按页宽 100% 铺满：先看到整页版式，字嫌小再由用户放大
          // （缩放面板 / 双击 / 捏合），不要替用户决定倍率。
          WidgetsBinding.instance.addPostFrameCallback((_) async {
            if (!mounted) return;
            _landscape = _isLandscape(_controller.viewSize);
            await _applyFit(true);
            // 页宽铺好之后再恢复上次的阅读姿态（铺满正文/手动倍率）。
            if (mounted) await _restoreViewState();
          });
        },
      ),
    );

    if (inverted) {
      viewer = ColorFiltered(
        colorFilter: const ColorFilter.matrix(_invertMatrix),
        child: viewer,
      );
    }

    // 页边批注条：让出右侧一栏，而不是浮在正文上面——浮层会遮住半行字。
    // 只有本文档确实写过批注才让宽度；只有高亮没有文字时不占位。
    // 分屏时每栏本来就窄，不再让出一列（批注仍可点高亮查看）。
    final showRail = !widget.embedded && railEnabled && commentCount > 0;
    if (_railShown != showRail) {
      _railShown = showRail;
      // 可用宽度变了，倍率要按新宽度重算一次。pdfrx 的 Smart 布局自己会重排，
      // 但不改倍率语义，会停在按旧宽度算出来的比例上。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        // 手动缩放过就保持用户视角；否则按新宽度重新贴合页宽。
        if (_fitWidth) {
          unawaited(_applyPageWidth(duration: const Duration(milliseconds: 160)));
        }
      });
    }
    if (showRail) {
      final screenWidth = MediaQuery.of(context).size.width;
      viewer = Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: viewer),
          _MarginRail(
            controller: _controller,
            byPage: _annotationsByPage,
            width: (screenWidth * 0.25).clamp(90.0, 130.0),
            inverted: inverted,
            topInset: _chrome ? 66.0 : 10.0,
            bottomInset: _chrome ? 88.0 : 12.0,
            onTap: (a) => unawaited(_showAnnotationPeek(a)),
          ),
        ],
      );
    }

    return PopScope(
      // 有浮层（搜索 / 选区 / 工具栏）时先收浮层，全部收起后才退出。
      // 分屏里的单栏不拦截返回：系统返回交给分屏页整体处理。
      canPop: widget.embedded || (!_searchVisible && _pendingQuote == null && !_chrome),
      onPopInvokedWithResult: widget.embedded
          ? null
          : (didPop, _) {
              if (didPop) return;
              _handleBack();
            },
      child: Scaffold(
        // 工具栏改成浮层之后，页面本身铺满屏幕，不再被 AppBar 挤掉一截。
        backgroundColor: inverted
            ? Colors.white
            : theme.colorScheme.surfaceContainerHighest,
        body: Stack(
          fit: StackFit.expand,
          children: [
            viewer,
            if (widget.embedded)
              Align(
                alignment: Alignment.topCenter,
                child: _buildEmbeddedTopBar(theme),
              )
            else
              Align(
                alignment: Alignment.topCenter,
                child: IgnorePointer(
                  ignoring: !_chrome,
                  child: AnimatedSlide(
                    offset: _chrome ? Offset.zero : const Offset(0, -0.3),
                    duration: const Duration(milliseconds: 180),
                    curve: Curves.easeOut,
                    child: AnimatedOpacity(
                      opacity: _chrome ? 1 : 0,
                      duration: const Duration(milliseconds: 150),
                      child: _buildTopBar(theme),
                    ),
                  ),
                ),
              ),
            Align(
              alignment: Alignment.bottomCenter,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // 选字工具条与搜索面板都不依赖工具栏显隐，避免选完字还得先叫出工具栏。
                  if (_pendingQuote != null) _buildAnnotationBar(theme),
                  if (_searchVisible) _buildSearchPanel(theme),
                  if (!widget.embedded && _chrome && _pendingQuote == null)
                    _buildBottomBar(theme, annotationCount),
                  if (!widget.embedded && _tipVisible && !_chrome)
                    _buildTip(theme),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 分屏单栏的顶栏：关闭 + 标题 + 页码 + 搜索 + 更多 + 宿主追加按钮。
  ///
  /// 只占一条（约 40dp），不做沉浸式动画；栏宽可能只有 310dp，所以
  /// 图标能少则少，把缩放/夜间/标注/书签收进「更多」菜单。
  Widget _buildEmbeddedTopBar(ThemeData theme) {
    return SafeArea(
      bottom: false,
      child: Container(
        margin: const EdgeInsets.fromLTRB(4, 4, 4, 0),
        decoration: BoxDecoration(
          color: theme.colorScheme.surface.withValues(alpha: 0.94),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            // 只剩一栏时（没有 onClose）不显示关闭按钮：退出对照由顶层返回键负责，
            // 避免"关掉这一栏 = 退出分屏"的歧义。
            if (widget.onClose != null)
              IconButton(
                tooltip: '关闭此栏',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 20),
                onPressed: _exitReader,
              ),
            Expanded(
              child: Text(
                widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelLarge,
              ),
            ),
            TextButton(
              onPressed: _pageCount == 0 ? null : _showPageJump,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                minimumSize: const Size(0, 32),
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              child: Text(
                _pageCount > 0 ? '$_page/$_pageCount' : '$_page',
                style: theme.textTheme.labelSmall,
              ),
            ),
            ...widget.extraActions,
            IconButton(
              tooltip: '搜索',
              visualDensity: VisualDensity.compact,
              icon: Icon(
                _searchVisible ? Icons.search_off : Icons.search,
                size: 20,
              ),
              onPressed: () {
                if (_searchVisible) {
                  _closeSearch();
                } else {
                  setState(() => _searchVisible = true);
                }
              },
            ),
            PopupMenuButton<String>(
              tooltip: '更多',
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.more_vert, size: 20),
              onSelected: (value) {
                switch (value) {
                  case 'zoom':
                    unawaited(_showZoomSheet());
                  case 'night':
                    unawaited(_toggleInvert(_inverted));
                  case 'annotations':
                    unawaited(_showAnnotationList());
                  case 'bookmarks':
                    unawaited(_showBookmarkList());
                  case 'references':
                    unawaited(_openReferencesPage());
                }
              },
              itemBuilder: (_) => [
                const PopupMenuItem(value: 'zoom', child: Text('缩放')),
                PopupMenuItem(
                  value: 'night',
                  child: Text(_inverted ? '日间模式' : '夜间模式'),
                ),
                PopupMenuItem(
                  value: 'annotations',
                  child: Text('标注（${_annotationsByPage.values.fold(0, (n, l) => n + l.length)}）'),
                ),
                const PopupMenuItem(value: 'bookmarks', child: Text('书签')),
                const PopupMenuItem(
                    value: 'references', child: Text('本文参考文献')),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 文件不在了（被清理 / 同步中断 / 换机恢复）时的兜底页。
  ///
  /// 之前这里会直接交给 pdfrx，用户看到的是整屏蓝色 + 英文堆栈，
  /// 而且工具栏默认隐藏，连返回都要先猜一下点屏幕。
  Widget _buildMissingFilePage(ThemeData theme) {
    final content = Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.picture_as_pdf_outlined,
                size: 56, color: theme.colorScheme.outline),
            const SizedBox(height: 16),
            Text('PDF 文件已不存在', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              '文件可能已被清理或同步中断。请返回条目详情页重新添加 PDF。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 24),
            FilledButton(
              onPressed: widget.embedded
                  ? _exitReader
                  : () => Navigator.of(context).pop(),
              child: Text(widget.embedded ? '关闭' : '返回文献库'),
            ),
          ],
        ),
      ),
    );
    if (widget.embedded) {
      return ColoredBox(
        color: theme.colorScheme.surface,
        child: content,
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: content,
    );
  }

  /// 顶栏：返回 + 标题 + 页码（点页码可直接跳页）。
  Widget _buildTopBar(ThemeData theme) {
    return SafeArea(
      bottom: false,
      child: Container(
        margin: const EdgeInsets.fromLTRB(8, 8, 8, 0),
        decoration: BoxDecoration(
          color: theme.colorScheme.surface.withValues(alpha: 0.95),
          borderRadius: BorderRadius.circular(16),
          boxShadow: const [
            BoxShadow(
                color: Color(0x26000000),
                blurRadius: 8,
                offset: Offset(0, 2)),
          ],
        ),
        child: Row(
          children: [
            IconButton(
              tooltip: '返回',
              icon: const Icon(Icons.arrow_back),
              onPressed: _exitReader,
            ),
            Expanded(
              child: Text(
                widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall,
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: IconButton(
                tooltip: '本文参考文献',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.format_list_bulleted, size: 20),
                onPressed: _openReferencesPage,
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: IconButton(
                tooltip: '对照阅读（分屏）',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.vertical_split, size: 20),
                onPressed: _openSplit,
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: GestureDetector(
                onLongPress: _showBookmarkList,
                child: IconButton(
                  tooltip: _isBookmarked
                      ? '取消书签（长按查看全部书签）'
                      : '添加书签（长按查看全部书签）',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    _isBookmarked ? Icons.bookmark : Icons.bookmark_border,
                    size: 22,
                  ),
                  onPressed: _toggleBookmark,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: TextButton(
                onPressed: _pageCount == 0 ? null : _showPageJump,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  minimumSize: const Size(0, 36),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
                child: Text(
                  _pageCount > 0 ? '$_page / $_pageCount' : '$_page',
                  style: theme.textTheme.labelMedium,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 底栏：滑块翻页 + 五个拇指可达的操作。
  Widget _buildBottomBar(ThemeData theme, int annotationCount) {
    final maxPage = (_pageCount > 1 ? _pageCount : 2).toDouble();
    final sliderValue = _page.toDouble().clamp(1.0, maxPage);
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 0, 8, 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.95),
        borderRadius: BorderRadius.circular(16),
        boxShadow: const [
          BoxShadow(
              color: Color(0x26000000), blurRadius: 8, offset: Offset(0, 2)),
        ],
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                IconButton(
                  tooltip: '上一页',
                  icon: const Icon(Icons.chevron_left),
                  onPressed: _page > 1 ? () => _goToPage(_page - 1) : null,
                ),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 2,
                      overlayShape:
                          const RoundSliderOverlayShape(overlayRadius: 14),
                      thumbShape:
                          const RoundSliderThumbShape(enabledThumbRadius: 7),
                    ),
                    child: Slider(
                      value: sliderValue,
                      min: 1,
                      max: maxPage,
                      // 拖动时只更新页码文字，松手才真正跳转，避免长文档连续重排。
                      onChanged: _pageCount == 0
                          ? null
                          : (v) => setState(() => _page = v.round()),
                      onChangeEnd: (v) {
                        if (_pageCount > 0) _goToPage(v.round());
                      },
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '下一页',
                  icon: const Icon(Icons.chevron_right),
                  onPressed: _pageCount > 0 && _page < _pageCount
                      ? () => _goToPage(_page + 1)
                      : null,
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(2, 0, 2, 2),
              child: Row(
                children: [
                  _barAction(
                    context: context,
                    icon: Icons.highlight_outlined,
                    label: '标注',
                    badge: annotationCount,
                    onTap: annotationCount == 0 ? null : _showAnnotationList,
                  ),
                  _barAction(
                    context: context,
                    icon: Icons.search,
                    label: '搜索',
                    onTap: () =>
                        setState(() => _searchVisible = !_searchVisible),
                  ),
                  _barAction(
                    context: context,
                    icon: Icons.list_alt,
                    label: '目录',
                    onTap: _outline.isEmpty ? null : _showOutline,
                  ),
                  _barAction(
                    context: context,
                    icon: _inverted
                        ? Icons.light_mode_outlined
                        : Icons.dark_mode_outlined,
                    label: '夜间',
                    onTap: () => _toggleInvert(_inverted),
                  ),
                  _barAction(
                    context: context,
                    icon: Icons.zoom_in,
                    label: _zoomPercentShown == null
                        ? '缩放'
                        : '$_zoomPercentShown%',
                    onTap: _showZoomSheet,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 图标在上、文字在下的拇指按钮。禁用时整体降透明度，保留占位。
  Widget _barAction({
    required BuildContext context,
    required IconData icon,
    required String label,
    VoidCallback? onTap,
    int badge = 0,
  }) {
    final theme = Theme.of(context);
    final color = onTap == null
        ? theme.colorScheme.onSurface.withValues(alpha: 0.3)
        : theme.colorScheme.onSurface;
    Widget glyph = Icon(icon, size: 22, color: color);
    if (badge > 0) {
      glyph = Badge(
        label: Text('$badge'),
        child: glyph,
      );
    }
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              glyph,
              const SizedBox(height: 2),
              Text(label,
                  maxLines: 1,
                  style: theme.textTheme.labelSmall?.copyWith(color: color)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTip(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 28),
      child: IgnorePointer(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.72),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Text(
            '轻点页面显示工具栏 · 双击放大 · 左右拖动看整栏',
            style: theme.textTheme.labelSmall?.copyWith(color: Colors.white),
          ),
        ),
      ),
    );
  }

  Future<void> _goToPage(int target) => _jumpToPage(target);

  bool _isLandscape(Size size) => size.width > size.height;

  /// 横竖屏切换时重新把正文列贴到新视口。
  ///
  /// 不再因为横屏就退回"整页"：缩放下限已是 100%，退回更小的倍率
  /// 与面板里的取值自相矛盾。手选过倍率的用户旋转后保持原倍率。
  void _syncOrientation(Size size) {
    final landscape = _isLandscape(size);
    if (_landscape == null) {
      _landscape = landscape;
      return;
    }
    if (_landscape == landscape) return;
    _landscape = landscape;
    if (!_fitWidth) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_applyFit(true));
    });
  }

  // ------------------------------------------------------------ 缩放手势/面板

  /// 当前页"页宽适配"的缩放值，也是缩放百分比的分母（页宽 = 100%）。
  double? _fitWidthZoom() {
    try {
      if (!_controller.isReady) return null;
      final pageLayouts = _controller.layout.pageLayouts;
      if (_page < 1 || _page > pageLayouts.length) return null;
      final pageRect = pageLayouts[_page - 1];
      final view = _controller.viewSize;
      if (pageRect.width <= 0 || view.width <= 0) return null;
      final zoom =
          (view.width - _controller.params.margin * 2) / pageRect.width;
      return zoom > 0 ? zoom : null;
    } catch (_) {
      return null;
    }
  }

  double? _zoomPercent() {
    final base = _fitWidthZoom();
    if (base == null) return null;
    return _controller.currentZoom / base * 100;
  }

  /// 缩放变化时刷新底栏百分比。节流 250 ms：捏合过程中不重建页面，
  /// 手指停下后再更新一次文字，避免每帧 setState 造成卡顿。
  void _onViewerChanged() {
    _zoomLabelTimer?.cancel();
    _zoomLabelTimer = Timer(const Duration(milliseconds: 250), _refreshZoomLabel);
  }

  void _refreshZoomLabel() {
    if (!mounted) return;
    final percent = _zoomPercent();
    if (percent == null) return;
    final rounded = percent.round();
    if (rounded == _zoomPercentShown) return;
    setState(() => _zoomPercentShown = rounded);
  }

  void _applyZoomScale(double scale) {
    final base = _fitWidthZoom();
    if (base == null) return;
    final clampedScale = scale.clamp(_kZoomMin, _kZoomMax);
    final target =
        (base * clampedScale).clamp(_controller.minScale, _controller.maxScale);
    // 手选倍率后不再自动回贴页宽，翻页保持用户选的倍率。
    if (_fitWidth) setState(() => _fitWidth = false);
    unawaited(_controller.setZoom(_controller.centerPosition, target));
  }

  Future<void> _showZoomSheet() async {
    final base = _fitWidthZoom();
    if (base == null) return;
    final theme = Theme.of(context);
    var value = (_controller.currentZoom / base).clamp(_kZoomMin, _kZoomMax);

    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Text('缩放', style: theme.textTheme.titleMedium),
                    const Spacer(),
                    Text(
                      '${(value * 100).round()}%',
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ],
                ),
                Slider(
                  value: value,
                  min: _kZoomMin,
                  max: _kZoomMax,
                  // 50%–400%，每格 5%
                  divisions: ((_kZoomMax - _kZoomMin) * 20).round(),
                  label: '${(value * 100).round()}%',
                  onChanged: (v) => setSheetState(() => value = v),
                  onChangeEnd: _applyZoomScale,
                ),
                Row(
                  children: [
                    _zoomPreset(theme, '50%', () {
                      setSheetState(() => value = 0.5);
                      _applyZoomScale(0.5);
                    }),
                    const SizedBox(width: 8),
                    _zoomPreset(theme, '100%', () {
                      setSheetState(() => value = 1.0);
                      _applyZoomScale(1.0);
                    }),
                    const SizedBox(width: 8),
                    _zoomPreset(theme, '200%', () {
                      setSheetState(() => value = 2.0);
                      _applyZoomScale(2.0);
                    }),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '100% = 页宽正好铺满屏幕 · 50% 可看整页版式，双指放大看细节',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelSmall
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _zoomPreset(ThemeData theme, String label, VoidCallback onTap) =>
      Expanded(
        child: OutlinedButton(
          onPressed: onTap,
          style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(vertical: 10),
            visualDensity: VisualDensity.compact,
          ),
          child: Text(label),
        ),
      );

  /// 回到自动贴合模式（打开、旋屏时用）。
  Future<void> _applyFit(bool useWidth) async {
    if (!useWidth) return;
    await _applyPageWidth(duration: const Duration(milliseconds: 180));
  }

  /// 打开时恢复上次的阅读姿态（仅手动倍率；页宽是默认起点不用重放）。
  ///
  /// 旧版本可能存过 `column`（已移除的「铺满正文」），这里按默认页宽处理。
  Future<void> _restoreViewState({int attempt = 0}) async {
    try {
      final record = await _db.loadReadingProgress(widget.attachmentId,
          userId: _userId);
      if (!mounted || record == null) return;
      if (record.zoomMode != 'manual') return;
      final percent = record.zoomPercent;
      if (percent == null || percent < 50 || percent > 400) return;
      if (_fitWidthZoom() == null) {
        // 首次布局可能还没完成，稍后补一次（与 fit 的重试同节奏）。
        if (attempt < 3) {
          await Future<void>.delayed(const Duration(milliseconds: 120));
          if (mounted) await _restoreViewState(attempt: attempt + 1);
        }
        return;
      }
      _applyZoomScale(percent / 100);
    } catch (_) {
      // 恢复失败就停在默认页宽，不影响阅读。
    }
  }

  // ------------------------------------------------------------ 页宽适配

  /// 打开、旋屏后的默认摆放：整页按页宽铺满，即缩放 100%。
  ///
  /// 字嫌小由用户自己决定：缩放面板（50%–400%）、双击、捏合都可用。
  Future<void> _applyPageWidth(
      {Duration duration = Duration.zero, int attempt = 0}) async {
    final applied = _applyPageWidthOnce(duration: duration);
    // 首次布局可能还没完成，稍后补一次，否则会停在默认倍率上。
    if (!applied && attempt < 3 && mounted) {
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (mounted) {
        await _applyPageWidth(duration: duration, attempt: attempt + 1);
      }
    }
  }

  /// 把当前页按页宽铺到屏幕上；[zoom] 为空时用页宽适配倍率，翻页对齐时
  /// 传入当前缩放只挪位置不改倍率。返回是否真的应用了。
  bool _applyPageWidthOnce({Duration duration = Duration.zero, double? zoom}) {
    try {
      if (!_controller.isReady) return false;
      final pageLayouts = _controller.layout.pageLayouts;
      if (_page < 1 || _page > pageLayouts.length) return false;
      final pageRect = pageLayouts[_page - 1];
      final view = _controller.viewSize;
      if (view.width <= 0 || view.height <= 0 || pageRect.width <= 0) {
        return false;
      }

      final margin = _controller.params.margin;
      final fitWidthZoom = (view.width - margin * 2) / pageRect.width;
      final target = zoom ?? fitWidthZoom;
      if (target <= 0) return false;

      // 页面上边贴视口上边、横向居中：翻页后看到的是新页的顶部。
      final position = Offset(
        pageRect.left + pageRect.width / 2,
        pageRect.top + view.height / (2 * target),
      );
      final matrix = _controller.makeMatrixInSafeRange(
          _controller.calcMatrixFor(position, zoom: target));

      if (duration == Duration.zero) {
        _controller.value = matrix;
      } else {
        unawaited(_controller
            .goTo(matrix, duration: duration)
            .whenComplete(() => _aligning = false));
        _aligning = true;
      }
      return true;
    } catch (_) {
      // 文档尚未完成首次布局时没有 pageLayouts，交给调用方重试。
      return false;
    }
  }

  /// 显式跳页后重新贴合页宽摆放。
  ///
  /// 不重算缩放：只把新页挪回目标位置，避免跳页后停在页中间或页底。
  void _schedulePageAlign() {
    if (!_fitWidth) return;
    _alignTimer?.cancel();
    _alignTimer = Timer(const Duration(milliseconds: 280), () {
      if (!mounted || !_fitWidth || _aligning) return;
      // 搜索跳转是"去命中位置"，不能再把人拽回页顶。
      if (_searchJumping) return;
      _applyPageWidthOnce(
          duration: const Duration(milliseconds: 140),
          zoom: _controller.currentZoom);
    });
  }

  /// 选中文本后浮出的工具条：选色即存，或带批注保存。
  /// 有可写小组时左侧提供"共享范围"切换（私人 / 组名）。
  /// 手机上竖排两行：引文一行，颜色与操作一行，避免横排挤爆。
  Widget _buildAnnotationBar(ThemeData theme) {
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 0, 8, 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.97),
        borderRadius: BorderRadius.circular(16),
        boxShadow: const [
          BoxShadow(
              color: Color(0x33000000), blurRadius: 10, offset: Offset(0, -2)),
        ],
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 4, 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      _pendingQuote!.replaceAll(RegExp(r'\s+'), ' '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                  ),
                  _buildSelectionMenu(theme),
                  IconButton(
                    tooltip: '取消',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: _clearSelection,
                  ),
                ],
              ),
              Row(
                children: [
                  // 分屏栏太窄：不显示共享范围选择器（默认范围仍生效），
                  // 颜色间距也收紧，保证工具条不溢出。
                  if (!widget.embedded && _writableGroups.isNotEmpty)
                    PopupMenuButton<int?>(
                      tooltip: '共享范围',
                      padding: EdgeInsets.zero,
                      icon: Icon(
                        _pendingGroupId == null
                            ? Icons.lock_outline
                            : Icons.groups_outlined,
                        size: 20,
                      ),
                      onSelected: (v) => setState(() {
                        _pendingGroupId = v;
                        _pendingGroupName = v == null
                            ? null
                            : _writableGroups.firstWhere((g) => g.id == v).name;
                      }),
                      itemBuilder: (_) => [
                        CheckedPopupMenuItem<int?>(
                            value: null,
                            checked: _pendingGroupId == null,
                            child: const Text('仅自己')),
                        for (final g in _writableGroups)
                          CheckedPopupMenuItem<int?>(
                              value: g.id,
                              checked: _pendingGroupId == g.id,
                              child: Text('「${g.name}」')),
                      ],
                    ),
                  const SizedBox(width: 4),
                  // 直径 34dp，拇指点得中；间距收紧后一行仍放得下。
                  for (final entry in kAnnotationColors.entries)
                    Padding(
                      padding: EdgeInsets.symmetric(
                          horizontal: widget.embedded ? 2 : 4),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(20),
                        onTap: () => _saveWithColor(entry.key),
                        child: Container(
                          width: 34,
                          height: 34,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: entry.value.withValues(alpha: 1),
                            border: Border.all(
                              color: entry.key == _pendingColor
                                  ? theme.colorScheme.primary
                                  : Colors.transparent,
                              width: 2,
                            ),
                          ),
                        ),
                      ),
                    ),
                  const Spacer(),
                  IconButton(
                    tooltip: '高亮并写批注',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.note_add_outlined),
                    onPressed: () => _saveWithComment(),
                  ),
                  const SizedBox(width: 4),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _saveWithColor(String color) {
    setState(() => _pendingColor = color);
    _saveAnnotation();
  }

  Future<void> _saveWithComment() async {
    final controller = TextEditingController();
    final comment = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('写批注'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 4,
          maxLength: 400,
          decoration: const InputDecoration(hintText: '想法、疑问、要引用的点……'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(
                dialogContext, controller.text.trim().isEmpty ? ' ' : controller.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    final text = comment?.trim();
    controller.dispose();
    if (text == null || text.isEmpty) return;
    await _saveAnnotation(comment: text);
  }

  /// 双击缩放：100% → 200% → 300% → 回 100%，与缩放面板同一套百分比。
  ///
  /// 倍率一律以"页宽适配 = 100%"为基准，不再拿控制器 minScale 做乘数——
  /// 那是布局算出来的"三页同屏"，乘出来的值没有可读性含义。
  void _toggleZoom(Offset localPosition) {
    try {
      if (!_controller.isReady) return;
      final pageNumber = _page;
      final pageLayouts = _controller.layout.pageLayouts;
      if (pageNumber < 1 || pageNumber > pageLayouts.length) return;
      final pageRect = pageLayouts[pageNumber - 1];
      final view = _controller.viewSize;
      if (view.width <= 0 || pageRect.width <= 0) return;

      final margin = _controller.params.margin;
      final fitWidthZoom = (view.width - margin * 2) / pageRect.width;
      final ratio = _controller.currentZoom / fitWidthZoom;

      final double scale;
      if (ratio < 1.5) {
        scale = 2.0;
      } else if (ratio < 2.5) {
        scale = 3.0;
      } else {
        scale = 1.0;
      }
      // 双击视为手选倍率：之后翻页不再自动回贴页宽。
      if (_fitWidth) setState(() => _fitWidth = false);

      // setZoom 的 position 是文档坐标；把点击处从屏幕坐标反算回去，
      // 否则缩放中心会跑偏，点哪放大哪的直觉就没了。
      final inverse = Matrix4.tryInvert(_controller.value);
      final documentPoint = inverse == null
          ? _controller.centerPosition
          : MatrixUtils.transformPoint(inverse, localPosition);
      unawaited(_controller.setZoom(
        documentPoint,
        (fitWidthZoom * scale)
            .clamp(_controller.minScale, _controller.maxScale),
      ));
    } catch (_) {
      // 文档尚未完成首次布局时缩放无意义，忽略即可。
    }
  }

  Future<void> _toggleInvert(bool current) async {
    final settings = ref.read(settingsProvider).value;
    if (settings == null) return;
    await ref
        .read(settingsProvider.notifier)
        .save(settings.copyWith(readerInverted: !current));
  }

  Future<void> _showPageJump() async {
    final controller = TextEditingController(text: '$_page');
    final result = await showDialog<int>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('跳转页码'),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            hintText: _pageCount > 0 ? '1 – $_pageCount' : '输入页码',
          ),
          onSubmitted: (value) =>
              Navigator.pop(dialogContext, int.tryParse(value.trim())),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('取消')),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, int.tryParse(controller.text.trim())),
            child: const Text('跳转'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (result == null) return;
    final target = _pageCount > 0 ? result.clamp(1, _pageCount) : result;
    if (target < 1) return;
    await _jumpToPage(target);
  }

  Widget _buildSearchPanel(ThemeData theme) {
    final searcher = _searcher;
    final keyword = _searchController.text.trim();
    final total = searcher?.matches.length ?? 0;
    final current = total == 0 ? 0 : ((searcher?.currentIndex ?? 0) + 1);
    final Widget status;
    Widget statusText(String text) => Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.labelSmall,
        );
    if (_searchError != null) {
      status = statusText(_searchError!);
    } else if (keyword.isEmpty) {
      status = const SizedBox.shrink();
    } else if (searcher != null && searcher.isSearching) {
      final totalPages = searcher.totalPageCount;
      status = statusText(
        totalPages == null ? '搜索中…' : '搜索中 ${searcher.searchingPageNumber}/$totalPages',
      );
    } else if (total == 0) {
      status = statusText('无结果');
    } else {
      status = statusText('$current / $total');
    }

    return Container(
      margin: const EdgeInsets.fromLTRB(8, 0, 8, 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(16),
        boxShadow: const [
          BoxShadow(
              color: Color(0x26000000), blurRadius: 8, offset: Offset(0, 2)),
        ],
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
        child: Row(
          children: [
            Expanded(
              child: TextField(
                controller: _searchController,
                autofocus: true,
                style: theme.textTheme.bodyMedium,
                textInputAction: TextInputAction.search,
                decoration: const InputDecoration(
                  hintText: '在 PDF 内搜索',
                  border: InputBorder.none,
                  isDense: true,
                ),
                onChanged: _onSearchInput,
              ),
            ),
            if (!widget.embedded) Flexible(child: status),
            IconButton(
              icon: const Icon(Icons.keyboard_arrow_up),
              onPressed: total == 0 ? null : () => _jumpRelative(-1),
              iconSize: 20,
            ),
            IconButton(
              icon: const Icon(Icons.keyboard_arrow_down),
              onPressed: total == 0 ? null : () => _jumpRelative(1),
              iconSize: 20,
            ),
            IconButton(
              icon: const Icon(Icons.close),
              iconSize: 20,
              onPressed: _closeSearch,
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showOutline() async {
    final entries = <({int depth, PdfOutlineNode node})>[];
    void walk(List<PdfOutlineNode> nodes, int depth) {
      for (final node in nodes) {
        entries.add((depth: depth, node: node));
        walk(node.children, depth + 1);
      }
    }

    walk(_outline, 0);

    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => SizedBox(
        height: MediaQuery.of(sheetContext).size.height * 0.7,
        child: ListView.builder(
          itemCount: entries.length,
          itemBuilder: (context, i) {
            final entry = entries[i];
            return ListTile(
              dense: true,
              contentPadding: EdgeInsets.only(left: 16.0 + entry.depth * 16, right: 16),
              title: Text(entry.node.title,
                  maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () {
                Navigator.pop(sheetContext);
                final dest = entry.node.dest;
                if (dest != null) {
                  _controller.goToPage(pageNumber: dest.pageNumber);
                }
              },
            );
          },
        ),
      ),
    );
  }
}

/// 右侧常驻批注条。
///
/// 只收**写了文字的批注**——纯高亮在页面上已经有颜色，侧边再列一遍是重复。
/// 每条批注贴着它在页面上的行高排布：视线从正文横移一厘米就能读到对应文字。
/// 位置随滚动与缩放实时重算（监听 controller），放置时先按理想行高落位、
/// 排不下就丢尾部，避免整列上推导致每条都贴错行。
class _MarginRail extends StatelessWidget {
  const _MarginRail({
    required this.controller,
    required this.byPage,
    required this.width,
    required this.inverted,
    required this.topInset,
    required this.bottomInset,
    required this.onTap,
  });

  final PdfViewerController controller;
  final Map<int, List<AnnotationView>> byPage;
  final double width;
  final bool inverted;

  /// 顶栏与底栏都是浮层，批注条上下各让一截，否则首尾两条会被压住点不到。
  final double topInset;
  final double bottomInset;
  final void Function(AnnotationView) onTap;

  // 卡片高度按"两行批注 + 一行作者"定；避让算法据此计算间距。
  static const _cardHeight = 58.0;
  static const _gap = 6.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bg = inverted ? const Color(0xFF141416) : theme.colorScheme.surface;
    final cardBg = inverted
        ? const Color(0xFF1F1F23)
        : theme.colorScheme.surfaceContainerLow;

    return Container(
      width: width,
      decoration: BoxDecoration(
        color: bg,
        border: Border(
          left: BorderSide(
            color: inverted
                ? Colors.white12
                : theme.colorScheme.outlineVariant.withValues(alpha: 0.6),
          ),
        ),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          return ListenableBuilder(
            listenable: controller,
            builder: (context, _) {
              final placed = _layout(_collect(), constraints.maxHeight);
              return Stack(
                clipBehavior: Clip.hardEdge,
                children: [
                  for (final item in placed)
                    Positioned(
                      top: item.top,
                      left: 5,
                      right: 5,
                      height: _cardHeight,
                      child: _card(theme, item.annotation, cardBg),
                    ),
                ],
              );
            },
          );
        },
      ),
    );
  }

  /// 收当前视口内所有页的批注，附带它们在屏幕上的 y。
  ///
  /// 用文档坐标算一次、再统一乘变换矩阵，比逐条手算缩放可靠：
  /// 标注矩形和页面矩形出自同一坐标系，缩放平移对二者一视同仁。
  List<({AnnotationView annotation, double top})> _collect() {
    if (!controller.isReady) return const [];
    final viewHeight = controller.viewSize.height;
    if (viewHeight <= 0) return const [];
    final pages = controller.pages;
    final layouts = controller.layout.pageLayouts;
    final matrix = controller.value;
    final items = <({AnnotationView annotation, double top})>[];

    for (var i = 0; i < layouts.length && i < pages.length; i++) {
      final pageRect = layouts[i];
      final onScreen = MatrixUtils.transformRect(matrix, pageRect);
      if (onScreen.bottom < 0 || onScreen.top > viewHeight) continue;
      final list = byPage[pages[i].pageNumber];
      if (list == null || list.isEmpty) continue;

      for (final annotation in list) {
        // 只收写了文字的：只划了线的交给页内高亮，不必在边上重复一遍。
        if (!annotation.hasComment) continue;
        double? top;
        var bottom = double.negativeInfinity;
        for (final r in annotation.rects) {
          if (r.length < 4) continue;
          final rect = PdfRect(r[0], r[1], r[2], r[3])
              .toRectInDocument(page: pages[i], pageRect: pageRect);
          final view = MatrixUtils.transformRect(matrix, rect);
          if (top == null || view.top < top) top = view.top;
          if (view.bottom > bottom) bottom = view.bottom;
        }
        // 整条滚出视口的不要，否则批注条会把它们堆在边缘冒充"可见"。
        if (top == null || bottom < 0 || top > viewHeight) continue;
        items.add((annotation: annotation, top: top));
      }
    }
    items.sort((a, b) => a.top.compareTo(b.top));
    return items;
  }

  /// 避让与裁剪交给纯函数，这里只做"理想 y → 批注"的对照。
  List<({AnnotationView annotation, double top})> _layout(
      List<({AnnotationView annotation, double top})> items, double height) {
    if (items.isEmpty) return const [];
    final tops = layoutRailTops(
      [for (final item in items) item.top],
      height: height,
      topInset: topInset,
      bottomInset: bottomInset,
      cardHeight: _cardHeight,
      gap: _gap,
    );
    return [
      for (var i = 0; i < items.length; i++)
        if (tops[i] >= 0) (annotation: items[i].annotation, top: tops[i]),
    ];
  }

  Widget _card(ThemeData theme, AnnotationView annotation, Color cardBg) {
    // 只显示批注文字本身，但保留两样能对上号的信息：
    // 颜色竖条与页面下划线同色，作者名说明这话是谁说的。
    final comment = annotation.comment?.trim() ?? '';
    final accent =
        kAnnotationColors[annotation.color] ?? kAnnotationColors['yellow']!;
    final bodyColor = inverted ? Colors.white : theme.colorScheme.onSurface;
    final mutedColor =
        inverted ? Colors.white60 : theme.colorScheme.onSurfaceVariant;

    return Material(
      color: cardBg,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => onTap(annotation),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 3dp 色条：与页面上那条下划线同色，扫一眼就能对上是哪一句。
            Container(width: 3, color: Color.alphaBlend(accent, cardBg)),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(7, 5, 6, 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Text(
                        comment,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontSize: 10.5,
                          height: 1.3,
                          color: bodyColor,
                        ),
                      ),
                    ),
                    Text(
                      annotation.authorName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontSize: 9,
                        height: 1.1,
                        color: mutedColor,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 点中高亮后的预览条：引文 + 批注正文。
///
/// 这是「批注要在页面上看得见」的落点——高亮只是一段坐标，真正有信息量的
/// 是这里的两段文字。回复与编辑交给详情对话框，避免这一层做得太重。
class _AnnotationPeekSheet extends StatelessWidget {
  const _AnnotationPeekSheet({required this.annotation, required this.onOpen});

  final AnnotationView annotation;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = kAnnotationColors[annotation.color] ??
        kAnnotationColors['yellow']!;
    final quote = annotation.quote.trim();
    final comment = annotation.comment?.trim() ?? '';
    final meta = <String>[
      annotation.authorName,
      '第 ${annotation.page} 页',
      if (annotation.groupId != null) '小组',
      if (annotation.replyCount > 0) '${annotation.replyCount} 条回复',
    ].join(' · ');

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 4,
                  height: 14,
                  decoration: BoxDecoration(
                    color: Color.alphaBlend(color, theme.colorScheme.surface),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    meta,
                    style: theme.textTheme.labelMedium
                        ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 240),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (quote.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.only(left: 10),
                        decoration: BoxDecoration(
                          border: Border(
                            left: BorderSide(
                                color: theme.colorScheme.outlineVariant, width: 2),
                          ),
                        ),
                        child: Text(
                          quote,
                          maxLines: 4,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                            height: 1.45,
                          ),
                        ),
                      ),
                    if (quote.isNotEmpty) const SizedBox(height: 10),
                    Text(
                      comment.isEmpty ? '这条高亮还没有批注' : comment,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        height: 1.5,
                        color: comment.isEmpty
                            ? theme.colorScheme.onSurfaceVariant
                            : null,
                        fontStyle: comment.isEmpty ? FontStyle.italic : null,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                FilledButton.tonal(
                  onPressed: onOpen,
                  child: Text(comment.isEmpty ? '添加批注' : '查看与回复'),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('关闭'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 标注列表：按页排序，点击进入详情。
class _AnnotationListSheet extends StatelessWidget {
  const _AnnotationListSheet({
    required this.annotations,
    required this.onTapAnnotation,
    required this.railEnabled,
    required this.onRailChanged,
    required this.onExport,
  });

  final List<AnnotationView> annotations;
  final void Function(AnnotationView) onTapAnnotation;
  final bool railEnabled;
  final ValueChanged<bool> onRailChanged;
  final VoidCallback onExport;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SizedBox(
      height: MediaQuery.of(context).size.height * 0.65,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 8, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text('标注（${annotations.length}）',
                      style: theme.textTheme.titleMedium),
                ),
                TextButton.icon(
                  onPressed: annotations.isEmpty ? null : onExport,
                  icon: const Icon(Icons.ios_share, size: 18),
                  label: const Text('导出'),
                ),
              ],
            ),
          ),
          SwitchListTile(
            dense: true,
            value: railEnabled,
            onChanged: onRailChanged,
            title: const Text('页边常驻批注条'),
            subtitle: Text(
              railEnabled ? '正文右侧贴着行高显示批注文字' : '只保留色块，点高亮才弹出批注',
              style: theme.textTheme.labelSmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: ListView.builder(
              itemCount: annotations.length,
              itemBuilder: (context, i) {
                final a = annotations[i];
                final showPage = i == 0 || annotations[i - 1].page != a.page;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (showPage)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 10, 20, 2),
                        child: Text('第 ${a.page} 页',
                            style: theme.textTheme.labelSmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant)),
                      ),
                    ListTile(
                      dense: true,
                      leading: Container(
                        width: 14,
                        height: 14,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: (kAnnotationColors[a.color] ??
                                  kAnnotationColors['yellow']!)
                              .withValues(alpha: 1),
                        ),
                      ),
                      title: Text(a.quote,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium),
                      subtitle: Text(
                        [
                          a.authorName,
                          _formatDay(a.createdAt),
                          if (a.hasComment) '有批注',
                          if (a.replyCount > 0) '${a.replyCount} 条回复',
                        ].join(' · '),
                        style: theme.textTheme.labelSmall,
                      ),
                      onTap: () => onTapAnnotation(a),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// 标注详情：引文、批注、回复列表，支持编辑批注 / 回复 / 删除。
class _AnnotationDetailDialog extends ConsumerStatefulWidget {
  const _AnnotationDetailDialog({
    required this.annotation,
    required this.db,
    required this.userId,
    required this.onJump,
  });

  final AnnotationView annotation;
  final AppDatabase db;
  final int userId;
  final VoidCallback onJump;

  @override
  ConsumerState<_AnnotationDetailDialog> createState() =>
      _AnnotationDetailDialogState();
}

class _AnnotationDetailDialogState
    extends ConsumerState<_AnnotationDetailDialog> {
  late AnnotationView _a = widget.annotation;
  List<AnnotationCommentView> _replies = const [];
  bool _loading = true;
  // 批注只允许作者改；删除允许作者，或组内标注的本组 owner/editor。
  bool _canEdit = false;
  bool _canDelete = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final replies = await widget.db.loadAnnotationComments(_a.id);
    final record = await widget.db.findAnnotationById(_a.id);
    if (!mounted) return;
    if (record == null || record.deletedAt != null) {
      // 已被删除
      Navigator.pop(context);
      return;
    }
    // 批注只允许作者改；删除允许作者，或组内标注的本组 owner/editor。
    final canEdit = record.userId == widget.userId;
    var canDelete = canEdit;
    final groupId = record.groupId;
    if (!canDelete && groupId != null) {
      final role =
          await widget.db.myGroupRole(groupId, userId: widget.userId);
      canDelete = role == 'owner' || role == 'editor';
    }
    if (!mounted) return;
    setState(() {
      _replies = replies;
      _loading = false;
      _canEdit = canEdit;
      _canDelete = canDelete;
      // 同步最新批注与版本号，编辑后的乐观锁要用新值。
      _a = AnnotationView(
        id: record.id,
        attachmentId: record.attachmentId,
        userId: record.userId,
        groupId: record.groupId,
        page: record.page,
        color: record.color,
        quote: record.quote,
        comment: record.comment,
        version: record.version,
        createdAt: record.createdAt,
        updatedAt: record.updatedAt,
        authorName: _a.authorName,
        rects: _a.rects,
        replyCount: replies.length,
      );
    });
  }

  Future<void> _editComment() async {
    final controller = TextEditingController(text: _a.comment ?? '');
    final text = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('编辑批注'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 5,
          maxLength: 400,
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(dialogContext, controller.text),
              child: const Text('保存')),
        ],
      ),
    );
    controller.dispose();
    if (text == null) return;
    try {
      // 乐观锁：expectedVersion 取内存中的版本，冲突即提示刷新。
      await widget.db.updateAnnotation(
          id: _a.id,
          expectedVersion: _a.version,
          comment: text.trim(),
          actorId: widget.userId);
      await _reload();
    } on AnnotationConflictException {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('该标注已被修改，请关闭后重开')));
      }
    } on AnnotationPermissionException {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('只能编辑自己的批注')));
      }
    } on SqliteException {
      // 权限触发器兜底（例如论文已从小组移出）。异常不能冒到框架层，
      // 否则界面上是红屏或静默失败，用户不知道发生了什么。
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('当前身份无权修改这条标注')));
      }
    }
  }

  Future<void> _reply() async {
    final controller = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('回复'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 3,
          maxLength: 400,
          decoration: const InputDecoration(hintText: '回复这条标注……'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('取消')),
          FilledButton(
              onPressed: () {
                final v = controller.text.trim();
                if (v.isNotEmpty) Navigator.pop(dialogContext, v);
              },
              child: const Text('发送')),
        ],
      ),
    );
    controller.dispose();
    if (text == null) return;
    await widget.db
        .addAnnotationComment(annotationId: _a.id, body: text, userId: widget.userId);
    await _reload();
  }

  Future<void> _delete() async {
    try {
      await widget.db.deleteAnnotation(_a.id, actorId: widget.userId);
    } on AnnotationPermissionException {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('只能删除自己的标注')));
      }
      return;
    } on SqliteException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('当前身份无权删除这条标注')));
      }
      return;
    }
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      titlePadding: EdgeInsets.zero,
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: (kAnnotationColors[_a.color] ??
                        kAnnotationColors['yellow']!)
                    .withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(_a.quote, style: theme.textTheme.bodyMedium),
            ),
            const SizedBox(height: 8),
            Text(
              '${_a.authorName} · 第 ${_a.page} 页 · ${_formatDay(_a.createdAt)}',
              style: theme.textTheme.labelSmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            if (_a.hasComment) ...[
              const SizedBox(height: 12),
              SelectableText(_a.comment!, style: theme.textTheme.bodyMedium),
            ],
            if (_replies.isNotEmpty) ...[
              const SizedBox(height: 12),
              for (final r in _replies)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text('${r.authorName}: ${r.body}',
                      style: theme.textTheme.bodySmall),
                ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton.icon(
          icon: const Icon(Icons.skip_next_outlined),
          label: const Text('定位'),
          onPressed: widget.onJump,
        ),
        TextButton.icon(
          icon: const Icon(Icons.mode_edit_outline),
          label: const Text('批注'),
          // 只有作者能改批注；他人只读，按钮不显示误导性的可点状态。
          onPressed: _canEdit ? _editComment : null,
        ),
        TextButton.icon(
          icon: const Icon(Icons.reply_outlined),
          label: const Text('回复'),
          onPressed: _loading ? null : _reply,
        ),
        // 删除按权限显隐：作者本人，或组内标注的本组 owner/editor 才可见。
        if (_canDelete)
          TextButton.icon(
            icon: const Icon(Icons.delete_outline),
            style:
                TextButton.styleFrom(foregroundColor: theme.colorScheme.error),
            label: const Text('删除'),
            onPressed: _delete,
          ),
      ],
    );
  }
}
