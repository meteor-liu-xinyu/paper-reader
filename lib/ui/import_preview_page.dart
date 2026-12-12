import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/mutations.dart';
import '../import/import_record.dart';
import '../import/pdf_download.dart';
import '../import/pipeline.dart';
import '../providers.dart';

/// 查询结果预览：先看清楚查到了什么，再决定导哪几条。
///
/// 查询与导入分成两步的原因：检索词宽泛时一次性入库会污染文献库，
/// 而清理垃圾条目比重新检索贵得多。这里只做挑选，不写库；
/// 导入完成后把 [ImportReport] 交回上一页展示。
class ImportPreviewPage extends ConsumerStatefulWidget {
  const ImportPreviewPage({
    super.key,
    required this.sourceType,
    required this.records,
    required this.fetchPdf,
  });

  final String sourceType;
  final List<ImportRecord> records;

  /// 导入时是否顺带下载全文。
  final bool fetchPdf;

  @override
  ConsumerState<ImportPreviewPage> createState() => _ImportPreviewPageState();
}

class _ImportPreviewPageState extends ConsumerState<ImportPreviewPage> {
  late List<ImportRecord> _records;
  late List<bool> _selected;

  /// sourceKey → 是否在正常列表中。值为 false 表示条目在回收站，
  /// 导入时会把它恢复出来（否则合并写进去用户也看不到）。
  Map<String, bool> _existing = const {};
  bool _checking = true;

  bool _importing = false;
  /// 用户已要求停止：管道在"当前这条处理完"后停下，已入库的不回滚。
  bool _cancelRequested = false;
  /// 退出确认框是否开着：导入可能在这期间结束，不能直接 pop（会误关弹窗）。
  bool _confirmOpen = false;
  ImportReport? _finishedReport;
  ImportProgress? _progress;
  String? _error;

  @override
  void initState() {
    super.initState();
    _records = List.of(widget.records);
    _selected = [for (final r in _records) _importable(r)];
    unawaited(_markExisting());
  }

  /// 能入库的记录：解析失败的、既无标题也无文件的都不让勾。
  bool _importable(ImportRecord r) =>
      r.failReason == null && (r.hasMetadata || r.attachment != null);

  int get _pickedCount => _selected.where((s) => s).length;

  int get _inLibraryCount => _existing.values.where((v) => v).length;

  int get _inTrashCount => _existing.values.where((v) => !v).length;

  int get _importableCount => _records.where(_importable).length;

  bool get _allPicked => _importableCount > 0 && _pickedCount == _importableCount;

  List<ImportRecord> get _picked => [
        for (var i = 0; i < _records.length; i++)
          if (_selected[i]) _records[i],
      ];

  Future<void> _markExisting() async {
    final db = ref.read(databaseProvider);
    final found = <String, bool>{};
    for (final r in _records) {
      if (!_importable(r)) continue;
      var item = await db.findItemBySource(r.sourceType, r.sourceKey);
      if (item == null && r.arxivId != null) {
        item = await db.findItemByArxivId(r.arxivId!);
      }
      if (item == null && r.doi != null) item = await db.findItemByDoi(r.doi!);
      if (item != null) found[r.sourceKey] = item.deletedAt == null;
    }
    if (mounted) {
      setState(() {
        _existing = found;
        _checking = false;
      });
    }
  }

  void _toggleAll() {
    final target = !_allPicked;
    setState(() {
      for (var i = 0; i < _records.length; i++) {
        _selected[i] = target && _importable(_records[i]);
      }
    });
  }

  Future<void> _import() async {
    final picked = _picked;
    if (picked.isEmpty || _importing) return;
    setState(() {
      _importing = true;
      _cancelRequested = false;
      _error = null;
      _progress = null;
    });

    PdfDownloader? downloader;
    try {
      // 库/文件仓库也可能初始化失败：放在 try 里，失败时页面能复位重试，
      // 而不是把 importing 卡在 true 上。
      final db = ref.read(databaseProvider);
      final store =
          widget.fetchPdf ? await ref.read(fileStoreProvider.future) : null;
      downloader = store == null ? null : PdfDownloader(store: store);
      final report = await ImportPipeline(
        db,
        downloader: downloader,
        // 取消只停止后续记录：已 flush 的条目留在库里，不回滚。
        isCancelled: () => _cancelRequested,
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
      ).runRecords(widget.sourceType, picked);
      if (!mounted) return;
      if (_confirmOpen) {
        // 确认框还开着：交给 _confirmStopAndExit 在弹窗关闭后收尾退出。
        _finishedReport = report;
        return;
      }
      Navigator.of(context).pop(report);
    } catch (e) {
      if (mounted) {
        setState(() {
          _importing = false;
          _cancelRequested = false;
          _error = '$e';
        });
      }
    } finally {
      downloader?.close();
    }
  }

  /// 「停止导入」：只置取消标记，等当前这条处理完自然收尾（不硬中断事务）。
  void _requestCancel() {
    if (!_importing || _cancelRequested) return;
    setState(() => _cancelRequested = true);
  }

  /// 导入中按返回：先确认。确认后走取消流程，管道返回报告再退出。
  Future<void> _confirmStopAndExit() async {
    if (!_importing || _cancelRequested || _confirmOpen) return;
    _confirmOpen = true;
    bool? stop;
    try {
      stop = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('停止导入？'),
          content: const Text('已完成的条目会保留在库中；未处理的条目不会写入。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('继续导入'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('停止并退出'),
            ),
          ],
        ),
      );
    } finally {
      _confirmOpen = false;
    }
    if (stop == true) _requestCancel();

    // 弹窗期间导入可能已经结束：把结果补上退出，别把页面卡在"导入中"。
    final finished = _finishedReport;
    _finishedReport = null;
    if (finished != null && mounted) Navigator.of(context).pop(finished);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      // 导入中不直接放行返回：先弹确认，确认后走取消流程（不再死锁在
      // canPop=false 而没有任何出口）。
      canPop: !_importing,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop || !_importing) return;
        unawaited(_confirmStopAndExit());
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text('待导入 ${_records.length} 条'),
          actions: [
            TextButton(
              onPressed:
                  _importing || _importableCount == 0 ? null : _toggleAll,
              child: Text(_allPicked ? '清空' : '全选'),
            ),
          ],
        ),
        body: Column(
          children: [
            if (_importing)
              _ProgressBar(progress: _progress, total: _picked.length),
            _SummaryBar(
              checked: _pickedCount,
              total: _records.length,
              inLibrary: _inLibraryCount,
              inTrash: _inTrashCount,
              checking: _checking,
            ),
            if (_error != null)
              Container(
                width: double.infinity,
                color: theme.colorScheme.errorContainer,
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                child: Text(_error!,
                    style: TextStyle(color: theme.colorScheme.onErrorContainer)),
              ),
            Expanded(
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 16),
                itemCount: _records.length,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (context, index) {
                  final record = _records[index];
                  return _PreviewTile(
                    record: record,
                    selected: _selected[index],
                    importable: _importable(record),
                    existing: _existing[record.sourceKey],
                    enabled: !_importing,
                    onChanged: _importing || !_importable(record)
                        ? null
                        : (v) => setState(() => _selected[index] = v ?? false),
                  );
                },
              ),
            ),
          ],
        ),
        bottomNavigationBar: SafeArea(
          minimum: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: SizedBox(
            height: 46,
            child: _importing
                ? Row(
                    children: [
                      Expanded(
                        child: FilledButton(
                          onPressed: null,
                          child: Text(
                              _cancelRequested ? '正在停止…' : '正在导入…'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      OutlinedButton(
                        onPressed:
                            _cancelRequested ? null : _requestCancel,
                        child: const Text('停止导入'),
                      ),
                    ],
                  )
                : FilledButton(
                    onPressed: _pickedCount == 0 ? null : _import,
                    child: Text(_pickedCount == 0
                        ? '请至少选择一条'
                        : '导入选中 $_pickedCount 条'),
                  ),
          ),
        ),
      ),
    );
  }
}

class _SummaryBar extends StatelessWidget {
  const _SummaryBar({
    required this.checked,
    required this.total,
    required this.inLibrary,
    required this.inTrash,
    required this.checking,
  });

  final int checked;
  final int total;
  final int inLibrary;
  final int inTrash;
  final bool checking;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
      child: Text(
        [
          '已选 $checked / $total',
          if (checking)
            '正在核对库内重复…'
          else ...[
            if (inLibrary > 0) '在库 $inLibrary 条（合并）',
            if (inTrash > 0) '回收站 $inTrash 条（导入即恢复）',
            if (inLibrary == 0 && inTrash == 0) '全部为新条目',
          ],
        ].join(' · '),
        style: theme.textTheme.labelMedium,
      ),
    );
  }
}

class _ProgressBar extends StatelessWidget {
  const _ProgressBar({required this.progress, required this.total});

  final ImportProgress? progress;
  final int total;

  @override
  Widget build(BuildContext context) {
    final done = progress?.processed ?? 0;
    return Column(
      children: [
        LinearProgressIndicator(
          value: total == 0 ? null : (done / total).clamp(0, 1).toDouble(),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  progress?.current == null
                      ? '正在写入…'
                      : '${progress!.current}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ),
              Text('$done / $total',
                  style: Theme.of(context).textTheme.labelSmall),
            ],
          ),
        ),
      ],
    );
  }
}

class _PreviewTile extends StatelessWidget {
  const _PreviewTile({
    required this.record,
    required this.selected,
    required this.importable,
    required this.existing,
    required this.enabled,
    required this.onChanged,
  });

  final ImportRecord record;
  final bool selected;
  final bool importable;
  /// null = 库中没有；true = 正常在库；false = 在回收站。
  final bool? existing;
  final bool enabled;
  final ValueChanged<bool?>? onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final meta = [
      if (record.authors.isNotEmpty) _authorLine(record.authors),
      if (record.year != null) '${record.year}',
      if (record.venue?.isNotEmpty ?? false) record.venue!,
      if (record.citationCount != null) '被引 ${record.citationCount}',
    ].join(' · ');

    return InkWell(
      onTap: onChanged == null ? null : () => onChanged!(!selected),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Checkbox(
              value: selected,
              onChanged: onChanged,
              visualDensity: VisualDensity.compact,
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    record.title ?? record.sourceKey,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      height: 1.35,
                      color: importable ? null : scheme.onSurfaceVariant,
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
                  const SizedBox(height: 5),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      if (record.failReason != null)
                        _Badge(
                          text: record.failReason!,
                          bg: scheme.errorContainer,
                          fg: scheme.onErrorContainer,
                        ) else ...[
                        _Badge(
                          text: record.pdfUrl == null ? '仅元数据' : '有全文',
                          bg: record.pdfUrl == null
                              ? scheme.surfaceContainerHighest
                              : scheme.primaryContainer,
                          fg: record.pdfUrl == null
                              ? scheme.onSurfaceVariant
                              : scheme.onPrimaryContainer,
                        ),
                        if (existing == true)
                          _Badge(
                            text: '已在库 · 合并',
                            bg: scheme.tertiaryContainer,
                            fg: scheme.onTertiaryContainer,
                          )
                        else if (existing == false)
                          _Badge(
                            text: '回收站中 · 导入即恢复',
                            bg: scheme.secondaryContainer,
                            fg: scheme.onSecondaryContainer,
                          ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            if (record.abstractText?.isNotEmpty ?? false)
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: '摘要',
                icon: const Icon(Icons.notes, size: 18),
                onPressed: () => _showAbstract(context, record),
              ),
          ],
        ),
      ),
    );
  }

  static String _authorLine(List<String> authors) {
    if (authors.length <= 3) return authors.join(', ');
    return '${authors.take(3).join(', ')} 等 ${authors.length} 人';
  }

  void _showAbstract(BuildContext context, ImportRecord record) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) {
        final theme = Theme.of(context);
        return ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.72,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(record.title ?? record.sourceKey,
                    style: theme.textTheme.titleMedium),
                const SizedBox(height: 8),
                Text(
                  [
                    if (record.authors.isNotEmpty) record.authors.join(', '),
                    if (record.year != null) '${record.year}',
                    if (record.venue?.isNotEmpty ?? false) record.venue!,
                  ].join(' · '),
                  style: theme.textTheme.labelMedium
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 4),
                Text(
                  [
                    if (record.doi != null) 'DOI ${record.doi}',
                    if (record.arxivId != null) 'arXiv ${record.arxivId}',
                  ].join('   '),
                  style: theme.textTheme.labelSmall
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
                const Divider(height: 24),
                Text(record.abstractText ?? '（无摘要）',
                    style: theme.textTheme.bodyMedium?.copyWith(height: 1.55)),
              ],
            ),
          ),
        );
      },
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
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(text, style: TextStyle(fontSize: 11, color: fg)),
    );
  }
}
