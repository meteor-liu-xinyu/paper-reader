import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../import/arxiv_search.dart';
import '../import/import_record.dart';
import '../import/openalex_search.dart';
import '../import/pdf_download.dart';
import '../import/pipeline.dart';
import '../import/reference_library.dart';
import '../import/search_query.dart';
import '../providers.dart';

/// 在线检索结果页：OpenAlex / arXiv 二选一，支持筛选、排序、分页与摘要预览。
///
/// 结果只放在内存里；点「导入」后交给 [ImportPreviewPage] 做去重、勾选和入库，
/// 与 DOI / 本地 PDF 导入共用同一条写入管道。
class OnlineSearchPage extends ConsumerStatefulWidget {
  const OnlineSearchPage({
    super.key,
    required this.initialQuery,
    this.initialSource = SearchSourceKind.openAlex,
  });

  final String initialQuery;
  final SearchSourceKind initialSource;

  @override
  ConsumerState<OnlineSearchPage> createState() => _OnlineSearchPageState();
}

class _OnlineSearchPageState extends ConsumerState<OnlineSearchPage> {
  late final TextEditingController _queryController =
      TextEditingController(text: widget.initialQuery);

  late SearchSourceKind _source = widget.initialSource;
  SearchFilters _filters = const SearchFilters();
  SearchSort _sort = SearchSort.relevance;
  int _pageSize = 20;

  final List<ImportRecord> _records = [];
  final Set<int> _expanded = {};
  final Set<int> _selected = {};
  final Map<int, ReferenceLibraryHit?> _hits = {};
  int _generation = 0;
  int _page = 0;
  int? _total;
  bool _hasMore = false;
  bool _loading = false;
  bool _searched = false;
  bool _importing = false;
  ImportProgress? _importProgress;
  String? _error;

  OpenAlexSearchSource? _openAlex;
  ArxivSearchSource? _arxiv;

  @override
  void initState() {
    super.initState();
    if (widget.initialQuery.trim().isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_search(reset: true));
      });
    }
  }

  @override
  void dispose() {
    _queryController.dispose();
    _openAlex?.close();
    _arxiv?.close();
    super.dispose();
  }

  OpenAlexSearchSource get _openAlexSource => _openAlex ??=
      OpenAlexSearchSource(mailto: ref.read(settingsProvider).value?.mailto);

  ArxivSearchSource get _arxivSource => _arxiv ??= ArxivSearchSource();

  Future<void> _search({required bool reset}) async {
    if (_loading || _importing) return;
    final query = _queryController.text.trim();
    if (query.isEmpty) {
      setState(() {
        _error = '请输入检索词（标题、关键词或作者）';
        _searched = false;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _searched = true;
      if (reset) {
        _records.clear();
        _page = 0;
        _total = null;
        _hasMore = false;
        _expanded.clear();
        _selected.clear();
        _hits.clear();
        _generation += 1;
      }
    });
    try {
      final request = SearchRequest(
        query: query,
        filters: _filters,
        sort: _sort,
        page: _page,
        pageSize: _pageSize,
      );
      final result = _source == SearchSourceKind.openAlex
          ? await _openAlexSource.search(request)
          : await _arxivSource.search(request);
      if (!mounted) return;
      setState(() {
        _records.addAll(result.records);
        _total = result.total;
        _hasMore = result.hasMore;
        _page += 1;
        _loading = false;
      });
      if (reset && result.records.isEmpty && mounted) {
        setState(() => _error = '没有找到匹配的论文，换个关键词或放宽筛选条件');
      } else {
        unawaited(_checkLibraryAndSelect());
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  /// 给新加载的结果核对"是否已在库"，并默认勾选未在库的条目。
  Future<void> _checkLibraryAndSelect() async {
    final gen = _generation;
    final db = ref.read(databaseProvider);
    final store = await ref.read(fileStoreProvider.future);
    final userId = ref.read(currentUserIdProvider);
    final pending = [
      for (var i = 0; i < _records.length; i++)
        if (!_hits.containsKey(i)) i,
    ];
    if (pending.isEmpty) return;
    final autoSelect = <int>[];
    for (final i in pending) {
      final r = _records[i];
      final hit = await findLibraryReference(
        db,
        store,
        userId: userId,
        doi: r.doi,
        arxivId: r.arxivId,
        sourceType: r.sourceType,
        sourceKey: r.sourceKey,
      );
      if (!mounted || gen != _generation) return;
      _hits[i] = hit;
      if (hit == null) autoSelect.add(i);
    }
    if (!mounted || gen != _generation) return;
    setState(() => _selected.addAll(autoSelect));
  }

  Future<void> _loadMore() async {
    if (_loading || _importing || !_hasMore) return;
    await _search(reset: false);
  }

  void _changeSource(SearchSourceKind source) {
    if (source == _source || _importing) return;
    setState(() {
      _source = source;
      // arXiv 没有引用数，切过去时把"被引最多"退回相关度。
      if (source == SearchSourceKind.arxiv && _sort == SearchSort.cited) {
        _sort = SearchSort.relevance;
      }
    });
    if (_searched) unawaited(_search(reset: true));
  }

  Future<void> _showFilters() async {
    final yearFrom = TextEditingController(text: _filters.yearFrom?.toString() ?? '');
    final yearTo = TextEditingController(text: _filters.yearTo?.toString() ?? '');
    var onlyOpenAccess = _filters.onlyOpenAccess;
    var sort = _sort;
    var pageSize = _pageSize;
    final applied = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('筛选与排序',
                    style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: yearFrom,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: '起始年份',
                          hintText: '如 2018',
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        controller: yearTo,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: '结束年份',
                          hintText: '如 2025',
                          isDense: true,
                        ),
                      ),
                    ),
                  ],
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: onlyOpenAccess,
                  onChanged: (v) => setSheetState(() => onlyOpenAccess = v),
                  title: const Text('只看有开放全文'),
                  subtitle: Text(
                    _source == SearchSourceKind.arxiv
                        ? 'arXiv 全文都公开，此项不影响 arXiv 结果'
                        : '只显示可下载 PDF 的开放获取论文',
                  ),
                ),
                const SizedBox(height: 4),
                DropdownButtonFormField<SearchSort>(
                  initialValue: sort,
                  decoration: const InputDecoration(
                    labelText: '排序',
                    isDense: true,
                  ),
                  items: [
                    for (final option in SearchSort.values)
                      DropdownMenuItem(
                        value: option,
                        enabled: !(option == SearchSort.cited &&
                            _source == SearchSourceKind.arxiv),
                        child: Text(
                          option == SearchSort.cited &&
                                  _source == SearchSourceKind.arxiv
                              ? '${option.label}（arXiv 不支持）'
                              : option.label,
                        ),
                      ),
                  ],
                  onChanged: (v) => setSheetState(() => sort = v ?? sort),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<int>(
                  initialValue: pageSize,
                  decoration: const InputDecoration(
                    labelText: '每次加载条数',
                    isDense: true,
                  ),
                  items: const [10, 20, 50]
                      .map((n) =>
                          DropdownMenuItem(value: n, child: Text('$n 条')))
                      .toList(),
                  onChanged: (v) => setSheetState(() => pageSize = v ?? pageSize),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    TextButton(
                      onPressed: () {
                        yearFrom.clear();
                        yearTo.clear();
                        setSheetState(() {
                          onlyOpenAccess = false;
                          sort = SearchSort.relevance;
                        });
                      },
                      child: const Text('重置'),
                    ),
                    const Spacer(),
                    FilledButton(
                      onPressed: () => Navigator.pop(sheetContext, true),
                      child: const Text('应用'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    final from = int.tryParse(yearFrom.text.trim());
    final to = int.tryParse(yearTo.text.trim());
    yearFrom.dispose();
    yearTo.dispose();
    if (applied != true || !mounted) return;
    var nextFrom = from;
    var nextTo = to;
    if (nextFrom != null && nextTo != null && nextFrom > nextTo) {
      final tmp = nextFrom;
      nextFrom = nextTo;
      nextTo = tmp;
    }
    setState(() {
      _filters = SearchFilters(
        yearFrom: nextFrom,
        yearTo: nextTo,
        onlyOpenAccess: onlyOpenAccess,
      );
      _sort = sort;
      _pageSize = pageSize;
    });
    if (_searched) unawaited(_search(reset: true));
  }

  void _toggleSelected(int index) {
    if (_importing) return;
    setState(() {
      if (!_selected.add(index)) _selected.remove(index);
    });
  }

  void _toggleAllSelected() {
    if (_importing) return;
    setState(() {
      if (_selected.length == _records.length) {
        _selected.clear();
      } else {
        _selected.addAll(List.generate(_records.length, (i) => i));
      }
    });
  }

  /// 直接在本页导入选中条目，完成后回到文献库首页。
  Future<void> _importSelected() async {
    if (_importing) return;
    final picked = [
      for (var i = 0; i < _records.length; i++)
        if (_selected.contains(i)) _records[i],
    ];
    if (picked.isEmpty) return;
    setState(() {
      _importing = true;
      _importProgress = null;
    });
    PdfDownloader? downloader;
    try {
      final db = ref.read(databaseProvider);
      final store = await ref.read(fileStoreProvider.future);
      final settings = ref.read(settingsProvider).value;
      final fetchPdf = settings?.importFetchPdf ?? true;
      downloader = fetchPdf ? PdfDownloader(store: store) : null;
      final report = await ImportPipeline(
        db,
        downloader: downloader,
        onProgress: (p) {
          if (mounted) setState(() => _importProgress = p);
        },
      ).runRecords(_source.sourceType, picked);
      ref.read(dbRevisionProvider.notifier).bump();
      if (!mounted) return;
      final imported = report.created + report.merged;
      if (imported == 0) {
        setState(() => _importing = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('没有条目入库：${report.summary}'),
        ));
        return;
      }
      final messenger = ScaffoldMessenger.of(context);
      ref.read(homeTabProvider.notifier).select(0);
      Navigator.of(context).popUntil((route) => route.isFirst);
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          content: Text('导入完成：${report.summary}'
              '${report.pdfFailures.isNotEmpty ? ' · ${report.pdfFailures.length} 篇未取到全文' : ''}'),
        ));
    } catch (e) {
      if (!mounted) return;
      setState(() => _importing = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('导入失败：$e')));
    } finally {
      downloader?.close();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('在线检索'),
        actions: [
          IconButton(
            tooltip: '筛选与排序',
            icon: Badge(
              isLabelVisible: !_filters.isEmpty,
              child: const Icon(Icons.tune),
            ),
            onPressed: _importing ? null : _showFilters,
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _queryController,
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => unawaited(_search(reset: true)),
                    decoration: const InputDecoration(
                      hintText: '标题 / 关键词 / 作者，如 attention is all you need',
                      isDense: true,
                      prefixIcon: Icon(Icons.search, size: 20),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonal(
                  onPressed: (_loading || _importing)
                      ? null
                      : () => _search(reset: true),
                  child: const Text('检索'),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                DropdownButton<SearchSourceKind>(
                  value: _source,
                  isDense: true,
                  underline: const SizedBox.shrink(),
                  items: [
                    for (final source in SearchSourceKind.values)
                      DropdownMenuItem(
                        value: source,
                        child: Text(source.label,
                            style: theme.textTheme.labelLarge),
                      ),
                  ],
                  onChanged: (v) {
                    if (v != null) _changeSource(v);
                  },
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _source.hint,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall
                        ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _filters.isEmpty
                        ? '支持 title: / author: / year:2020-2025 / "短语" / -排除词'
                        : _filters.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                if (_records.isNotEmpty)
                  Text(
                    _total != null
                        ? '共 $_total 条 · 已加载 ${_records.length}'
                        : '已加载 ${_records.length} 条',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _error!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onErrorContainer,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: _loading ? null : () => _search(reset: true),
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
            ),
          Expanded(child: _buildResults(theme)),
        ],
      ),
      bottomNavigationBar: _records.isEmpty
          ? null
          : SafeArea(
              child: Container(
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  boxShadow: const [
                    BoxShadow(
                        color: Color(0x1A000000),
                        blurRadius: 8,
                        offset: Offset(0, -2)),
                  ],
                ),
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_importing) ...[
                      LinearProgressIndicator(
                        value: _importProgress?.total != null &&
                                _importProgress!.total! > 0
                            ? (_importProgress!.processed /
                                    _importProgress!.total!)
                                .clamp(0, 1)
                            : null,
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _importProgress?.current?.isNotEmpty == true
                            ? '正在导入：${_importProgress!.current}'
                            : '正在导入并下载全文…',
                        style: theme.textTheme.labelSmall,
                      ),
                      const SizedBox(height: 6),
                    ],
                    Row(
                      children: [
                        TextButton(
                          onPressed: (_loading || _importing)
                              ? null
                              : _toggleAllSelected,
                          child: Text(
                              _selected.length == _records.length && _records.isNotEmpty
                                  ? '取消全选'
                                  : '全选'),
                        ),
                        const SizedBox(width: 2),
                        Expanded(
                          child: Text(
                            [
                              '已加载 ${_records.length} 条',
                              if (_hits.isNotEmpty)
                                '已在库 ${_hits.values.where((h) => h != null).length} 条',
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        FilledButton.icon(
                          onPressed: (_importing || _selected.isEmpty)
                              ? null
                              : _importSelected,
                          icon: const Icon(Icons.download_outlined, size: 18),
                          label: Text('导入选中（${_selected.length}）'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
    );
  }

  Widget _buildResults(ThemeData theme) {
    if (_loading && _records.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (!_searched) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.travel_explore, size: 48, color: theme.colorScheme.outline),
              const SizedBox(height: 12),
              Text('输入标题、关键词或作者开始检索',
                  style: theme.textTheme.bodyMedium),
              const SizedBox(height: 6),
              Text(
                'OpenAlex 覆盖全学科；arXiv 适合预印本。\n'
                '支持 title: / author: / year: 语法与引号短语。',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  height: 1.5,
                ),
              ),
            ],
          ),
        ),
      );
    }
    if (_records.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Text(
            _loading ? '正在检索…' : '没有结果，换个关键词或放宽筛选',
            style: theme.textTheme.bodyMedium,
          ),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      itemCount: _records.length + 1,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        if (index == _records.length) return _buildFooter(theme);
        final record = _records[index];
        return _SearchResultTile(
          record: record,
          expanded: _expanded.contains(index),
          selected: _selected.contains(index),
          inLibrary: _hits[index] != null,
          enabled: !_importing && !_loading,
          onToggle: () => _toggleSelected(index),
          onToggleAbstract: () => setState(() {
            if (!_expanded.add(index)) _expanded.remove(index);
          }),
        );
      },
    );
  }

  Widget _buildFooter(ThemeData theme) {
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 16),
        child: Center(child: CircularProgressIndicator(strokeWidth: 2.4)),
      );
    }
    if (!_hasMore) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Center(
          child: Text(
            _total != null ? '已全部加载（$_total 条）' : '没有更多了',
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Center(
        child: OutlinedButton(
          onPressed: _importing ? null : _loadMore,
          child: const Text('加载更多'),
        ),
      ),
    );
  }
}

class _SearchResultTile extends StatelessWidget {
  const _SearchResultTile({
    required this.record,
    required this.expanded,
    required this.selected,
    required this.inLibrary,
    required this.enabled,
    required this.onToggle,
    required this.onToggleAbstract,
  });

  final ImportRecord record;
  final bool expanded;
  final bool selected;
  final bool inLibrary;
  final bool enabled;
  final VoidCallback onToggle;
  final VoidCallback onToggleAbstract;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final authors = record.authors;
    final authorText = authors.isEmpty
        ? ''
        : authors.take(3).join(', ') + (authors.length > 3 ? ' 等' : '');
    final meta = [
      if (authorText.isNotEmpty) authorText,
      if (record.year != null) '${record.year}',
      if (record.venue?.isNotEmpty ?? false) record.venue!,
    ].join(' · ');
    final abstractText = record.abstractText?.trim() ?? '';

    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: enabled ? onToggle : null,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(4, 10, 12, 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Checkbox(
                value: selected,
                onChanged: enabled ? (_) => onToggle() : null,
                visualDensity: VisualDensity.compact,
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      record.title?.trim().isNotEmpty ?? false
                          ? record.title!
                          : record.sourceKey,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        height: 1.35,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    if (meta.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        meta,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        if (inLibrary)
                          _Badge(
                            text: '已在库',
                            bg: scheme.tertiaryContainer,
                            fg: scheme.onTertiaryContainer,
                          ),
                        if (record.citationCount != null)
                          _Badge(
                            text: '被引 ${record.citationCount}',
                            bg: scheme.secondaryContainer,
                            fg: scheme.onSecondaryContainer,
                          ),
                        _Badge(
                          text: record.pdfUrl == null ? '仅元数据' : '有全文',
                          bg: record.pdfUrl == null
                              ? scheme.surfaceContainerHighest
                              : scheme.primaryContainer,
                          fg: record.pdfUrl == null
                              ? scheme.onSurfaceVariant
                              : scheme.onPrimaryContainer,
                        ),
                        _Badge(
                          text: record.sourceType == 'openalex'
                              ? 'OpenAlex'
                              : 'arXiv',
                          bg: scheme.surfaceContainerHighest,
                          fg: scheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                    if (abstractText.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        abstractText,
                        maxLines: expanded ? null : 2,
                        overflow: expanded ? null : TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          height: 1.45,
                        ),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          onPressed: onToggleAbstract,
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            minimumSize: const Size(0, 30),
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                          ),
                          child: Text(expanded ? '收起摘要' : '展开摘要'),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.text, required this.bg, required this.fg});

  final String text;
  final Color bg;
  final Color fg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: fg),
      ),
    );
  }
}
