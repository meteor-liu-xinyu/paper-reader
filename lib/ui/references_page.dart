import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../import/import_record.dart';
import '../import/pdf_download.dart';
import '../import/pipeline.dart';
import '../import/reference_library.dart';
import '../import/reference_models.dart';
import '../import/reference_scan.dart';
import '../import/reference_service.dart';
import '../data/library_queries.dart';
import '../providers.dart';
import 'reader_attachment_ref.dart';
import 'split_reader_page.dart';

/// 本文参考文献：聚合 OpenAlex / Crossref / PDF 文本识别，勾选后批量导入。
///
/// 每条候选都核对本地文献库：已在库的显示徽章，宽度允许时可直接
/// 「在分屏中打开」（当前论文放左栏，参考文献放右栏）。
class ReferencesPage extends ConsumerStatefulWidget {
  const ReferencesPage({super.key, required this.current});

  /// 当前正在读的论文（分屏时作为左栏，页码取进入本页时的阅读位置）。
  final ReaderAttachmentRef current;

  @override
  ConsumerState<ReferencesPage> createState() => _ReferencesPageState();
}

class _ReferencesPageState extends ConsumerState<ReferencesPage> {
  late final ReferenceService _service =
      ReferenceService(mailto: ref.read(settingsProvider).value?.mailto);

  bool _loading = true;
  String? _step;
  String? _fatalError;
  List<ReferenceCandidate> _candidates = const [];
  List<ReferenceLibraryHit?> _hits = const [];
  List<bool> _selected = const [];
  List<String> _errors = const [];
  bool _importing = false;
  ImportProgress? _progress;
  bool _collection = true;
  String _paperTitle = '';
  String? _paperDoi;
  String? _paperArxivId;

  @override
  void initState() {
    super.initState();
    unawaited(_setWakelock(true));
    // 本页是普通 AppBar 页面：先把系统栏叫回来；返回阅读器时由父页重新全屏。
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
        overlays: SystemUiOverlay.values));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  @override
  void dispose() {
    _service.close();
    unawaited(_setWakelock(false));
    // 返回阅读器（或分屏）时恢复沉浸全屏；父页在返回后也会再应用一次。
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky,
        overlays: const []));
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

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _fatalError = null;
      _step = '读取条目信息…';
    });
    try {
      final db = ref.read(databaseProvider);
      final store = await ref.read(fileStoreProvider.future);
      final userId = ref.read(currentUserIdProvider);
      final detail =
          await db.loadItemDetail(widget.current.itemId, userId: userId);
      final doi = detail?.item.doi;
      final arxivId = detail?.item.arxivId;
      final title = detail?.item.title ?? widget.current.title;

      if (mounted) setState(() => _step = '扫描 PDF 里的参考文献…');
      final scan = await _scanPdf(widget.current.filePath);

      if (mounted) setState(() => _step = '查询 OpenAlex / Crossref…');
      final result = await _service.loadReferences(
        doi: doi,
        arxivId: arxivId,
        pdfDois: scan.dois,
        pdfArxivIds: scan.arxivIds,
      );

      if (mounted) setState(() => _step = '核对文献库…');
      final hits = <ReferenceLibraryHit?>[];
      for (final c in result.candidates) {
        hits.add(await findLibraryReference(
          db,
          store,
          userId: userId,
          doi: c.doi,
          arxivId: c.arxivId,
          sourceType: c.record?.sourceType,
          sourceKey: c.record?.sourceKey,
        ));
      }
      if (!mounted) return;
      setState(() {
        _paperTitle = title;
        _paperDoi = doi;
        _paperArxivId = arxivId;
        _candidates = result.candidates;
        _hits = hits;
        _selected = List.filled(result.candidates.length, false);
        _errors = result.errors;
        _loading = false;
        _step = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _step = null;
        _fatalError = '$e';
      });
    }
  }

  Future<ReferenceScanResult> _scanPdf(String filePath) async {
    PdfDocument? doc;
    try {
      doc = await PdfDocument.openFile(filePath);
      final pages = doc.pages;
      if (pages.isEmpty) return const ReferenceScanResult();
      final start = (pages.length * 0.35).floor().clamp(0, pages.length - 1);
      final from = start < pages.length - 60 ? pages.length - 60 : start;
      final texts = <String>[];
      for (var i = from; i < pages.length; i++) {
        try {
          final text = await pages[i].loadText();
          texts.add(text?.fullText ?? '');
        } catch (_) {
          texts.add('');
        }
      }
      return scanReferenceTexts(texts);
    } catch (_) {
      return const ReferenceScanResult();
    } finally {
      await doc?.dispose();
    }
  }

  Future<void> _recheckLibrary() async {
    final db = ref.read(databaseProvider);
    final store = await ref.read(fileStoreProvider.future);
    final userId = ref.read(currentUserIdProvider);
    final hits = <ReferenceLibraryHit?>[];
    for (final c in _candidates) {
      hits.add(await findLibraryReference(
        db,
        store,
        userId: userId,
        doi: c.doi,
        arxivId: c.arxivId,
        sourceType: c.record?.sourceType,
        sourceKey: c.record?.sourceKey,
      ));
    }
    if (!mounted) return;
    setState(() => _hits = hits);
  }

  void _selectNotInLibrary() {
    setState(() {
      for (var i = 0; i < _candidates.length; i++) {
        _selected[i] = _hits[i] == null;
      }
    });
  }

  void _toggleAll(bool value) {
    setState(() {
      for (var i = 0; i < _candidates.length; i++) {
        _selected[i] = value;
      }
    });
  }

  int get _selectedCount => _selected.where((s) => s).length;

  int get _inLibraryCount => _hits.where((h) => h != null).length;

  String get _collectionName {
    var t = _paperTitle.trim();
    if (t.length > 26) t = '${t.substring(0, 26)}…';
    return '${t.isEmpty ? '论文' : t} · 参考文献';
  }

  Future<void> _openSplit(ReferenceLibraryHit hit) async {
    final attId = hit.attachmentId;
    final path = hit.filePath;
    if (attId == null || path == null) return;
    final right = ReaderAttachmentRef(
      itemId: hit.itemId,
      attachmentId: attId,
      filePath: path,
      title: hit.title,
      initialPage: hit.initialPage,
    );
    final nav = Navigator.of(context);
    await nav.push(MaterialPageRoute(
      builder: (_) => SplitReaderPage(left: widget.current, right: right),
    ));
    // 分屏退出时会关掉常亮；回到本页重新打开。
    if (mounted) unawaited(_setWakelock(true));
  }

  Future<void> _importSelected() async {
    if (_importing) return;
    final picked = <ReferenceCandidate>[];
    for (var i = 0; i < _candidates.length; i++) {
      if (_selected[i]) picked.add(_candidates[i]);
    }
    if (picked.isEmpty) return;

    setState(() {
      _importing = true;
      _progress = null;
    });
    PdfDownloader? downloader;
    try {
      final records0 = await _service.resolveForImport(picked);
      if (records0.isEmpty) {
        if (mounted) {
          setState(() => _importing = false);
          _snack('选中的文献都没能解析出来，换个来源或稍后重试');
        }
        return;
      }
      final collection = _collection ? _collectionName : null;
      final records = collection == null
          ? records0
          : [
              for (final r in records0)
                r.copyWith(collectionNames: [collection]),
            ];
      final db = ref.read(databaseProvider);
      final store = await ref.read(fileStoreProvider.future);
      final settings = ref.read(settingsProvider).value;
      final fetchPdf = settings?.importFetchPdf ?? true;
      downloader = fetchPdf ? PdfDownloader(store: store) : null;
      final report = await ImportPipeline(
        db,
        downloader: downloader,
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
      ).runRecords('references', records);
      ref.read(dbRevisionProvider.notifier).bump();
      await _recheckLibrary();
      if (!mounted) return;
      setState(() {
        _importing = false;
        _selected = List.filled(_candidates.length, false);
      });
      final skip = picked.length - records0.length;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('导入完成'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(report.summary),
                if (report.withPdf > 0) ...[
                  const SizedBox(height: 6),
                  Text('其中 ${report.withPdf} 篇已下载全文。'),
                ],
                if (collection != null) ...[
                  const SizedBox(height: 6),
                  Text('已归入集合「$collection」。'),
                ],
                if (skip > 0) ...[
                  const SizedBox(height: 6),
                  Text('$skip 条未能解析，未导入。',
                      style: TextStyle(color: Theme.of(dialogContext).colorScheme.error)),
                ],
                for (final f in report.failures.take(5)) ...[
                  const SizedBox(height: 4),
                  Text('· ${f.title ?? f.key}：${f.reason}',
                      style: Theme.of(dialogContext).textTheme.labelSmall),
                ],
                for (final f in report.pdfFailures.take(5)) ...[
                  const SizedBox(height: 4),
                  Text('· ${f.title ?? f.key}：全文未取到（${f.reason}）',
                      style: Theme.of(dialogContext).textTheme.labelSmall),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('好的'),
            ),
          ],
        ),
      );
    } catch (e) {
      if (mounted) {
        setState(() => _importing = false);
        _snack('导入失败：$e');
      }
    } finally {
      downloader?.close();
    }
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final allowSplit = width >= SplitReaderPage.minWidth;
    final notInLibrary =
        _hits.where((h) => h == null).length;
    return Scaffold(
      appBar: AppBar(
        title: const Text('本文参考文献'),
        actions: [
          IconButton(
            tooltip: '重新加载',
            icon: const Icon(Icons.refresh),
            onPressed: _loading || _importing ? null : () => unawaited(_load()),
          ),
        ],
      ),
      body: _buildBody(theme, allowSplit, notInLibrary),
      bottomNavigationBar: (_loading || _fatalError != null || _candidates.isEmpty)
          ? null
          : _buildBottomBar(theme, notInLibrary),
    );
  }

  Widget _buildBody(ThemeData theme, bool allowSplit, int notInLibrary) {
    if (_loading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 14),
            Text(_step ?? '正在加载…', style: theme.textTheme.bodySmall),
            const SizedBox(height: 6),
            Text(
              'OpenAlex / Crossref 需要联网，PDF 文本识别在本机完成',
              style: theme.textTheme.labelSmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      );
    }
    if (_fatalError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline, size: 48, color: theme.colorScheme.error),
              const SizedBox(height: 12),
              Text('加载参考文献失败', style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              Text(_fatalError!, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton(onPressed: () => unawaited(_load()), child: const Text('重试')),
            ],
          ),
        ),
      );
    }
    if (_candidates.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.format_quote, size: 48, color: theme.colorScheme.outline),
              const SizedBox(height: 12),
              Text('没有识别到参考文献', style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              Text(
                _paperDoi == null && _paperArxivId == null
                    ? '这篇没有 DOI / arXiv ID，无法从 OpenAlex 拉取引用列表；PDF 文本里也没识别到 DOI / arXiv。'
                    : 'OpenAlex / Crossref 没有返回引用列表，PDF 文本里也没识别到 DOI / arXiv。\n可以在 PDF 中点参考文献链接或选中引用文字导入。',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  height: 1.5,
                ),
              ),
              if (_errors.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  _errors.join('\n'),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelSmall
                      ?.copyWith(color: theme.colorScheme.error),
                ),
              ],
            ],
          ),
        ),
      );
    }
    return Column(
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
          color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '《$_paperTitle》',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall,
              ),
              const SizedBox(height: 4),
              Text(
                '识别到 ${_candidates.length} 条 · 已在库 $_inLibraryCount 条 · 未在库 $notInLibrary 条',
                style: theme.textTheme.labelSmall
                    ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
              if (_errors.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  '部分来源失败：${_errors.join('；')}',
                  style: theme.textTheme.labelSmall
                      ?.copyWith(color: theme.colorScheme.error),
                ),
              ],
            ],
          ),
        ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 12),
            itemCount: _candidates.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, i) {
              final c = _candidates[i];
              final hit = _hits[i];
              return _ReferenceTile(
                candidate: c,
                hit: hit,
                selected: _selected[i],
                enabled: !_importing,
                allowSplit: allowSplit,
                onToggle: () => setState(() => _selected[i] = !_selected[i]),
                onOpenSplit: hit == null ? null : () => unawaited(_openSplit(hit)),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildBottomBar(ThemeData theme, int notInLibrary) {
    final allSelected =
        _candidates.isNotEmpty && _selectedCount == _candidates.length;
    final selectLabel = allSelected
        ? '取消全选'
        : (notInLibrary > 0 ? '选择未在库（$notInLibrary）' : '全选');
    return SafeArea(
      child: Container(
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          boxShadow: const [
            BoxShadow(color: Color(0x1A000000), blurRadius: 8, offset: Offset(0, -2)),
          ],
        ),
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_importing) ...[
              LinearProgressIndicator(
                value: _progress?.total != null && _progress!.total! > 0
                    ? (_progress!.processed / _progress!.total!).clamp(0, 1)
                    : null,
              ),
              const SizedBox(height: 6),
              Text(
                _progress?.current?.isNotEmpty == true
                    ? '正在导入：${_progress!.current}'
                    : '正在导入并下载全文…',
                style: theme.textTheme.labelSmall,
              ),
              const SizedBox(height: 6),
            ],
            Row(
              children: [
                TextButton(
                  onPressed: _importing
                      ? null
                      : () {
                          if (allSelected) {
                            _toggleAll(false);
                          } else if (notInLibrary > 0) {
                            _selectNotInLibrary();
                          } else {
                            _toggleAll(true);
                          }
                        },
                  child: Text(selectLabel),
                ),
                const Spacer(),
                Text('已选 $_selectedCount 条',
                    style: theme.textTheme.labelSmall),
              ],
            ),
            Row(
              children: [
                Switch(
                  value: _collection,
                  onChanged: _importing
                      ? null
                      : (v) => setState(() => _collection = v),
                ),
                Expanded(
                  child: Text(
                    '导入后归入集合「$_collectionName」',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall,
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed:
                      (_importing || _selectedCount == 0) ? null : _importSelected,
                  icon: const Icon(Icons.download_outlined, size: 18),
                  label: Text('导入选中（$_selectedCount）'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ReferenceTile extends StatelessWidget {
  const _ReferenceTile({
    required this.candidate,
    required this.hit,
    required this.selected,
    required this.enabled,
    required this.allowSplit,
    required this.onToggle,
    this.onOpenSplit,
  });

  final ReferenceCandidate candidate;
  final ReferenceLibraryHit? hit;
  final bool selected;
  final bool enabled;
  final bool allowSplit;
  final VoidCallback onToggle;
  final VoidCallback? onOpenSplit;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final record = candidate.record;
    final authors = record?.authors ?? const <String>[];
    final authorText = authors.isEmpty
        ? ''
        : authors.take(3).join(', ') + (authors.length > 3 ? ' 等' : '');
    final meta = [
      if (authorText.isNotEmpty) authorText,
      if (record?.year != null) '${record!.year}',
      if (record?.venue?.isNotEmpty ?? false) record!.venue!,
    ].join(' · ');
    final sourceLabel = candidate.sources
        .map((s) => switch (s) {
              'openalex' => 'OpenAlex',
              'crossref' => 'Crossref',
              'pdf' => 'PDF 识别',
              'arxiv' => 'arXiv',
              _ => s,
            })
        .join(' + ');

    return InkWell(
      onTap: enabled ? onToggle : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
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
                    candidate.displayTitle,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(height: 1.35),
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
                      if (hit != null)
                        _badge(context, '已在库',
                            scheme.tertiaryContainer, scheme.onTertiaryContainer),
                      if (record?.citationCount != null)
                        _badge(context, '被引 ${record!.citationCount}',
                            scheme.secondaryContainer, scheme.onSecondaryContainer),
                      _badge(
                        context,
                        record == null
                            ? '待解析'
                            : record.pdfUrl == null
                                ? '仅元数据'
                                : '有全文',
                        record?.pdfUrl == null
                            ? scheme.surfaceContainerHighest
                            : scheme.primaryContainer,
                        record?.pdfUrl == null
                            ? scheme.onSurfaceVariant
                            : scheme.onPrimaryContainer,
                      ),
                      if (sourceLabel.isNotEmpty)
                        _badge(context, sourceLabel, scheme.surfaceContainerHighest,
                            scheme.onSurfaceVariant),
                    ],
                  ),
                ],
              ),
            ),
            if (hit != null && allowSplit && hit!.hasPdf)
              IconButton(
                tooltip: '在分屏中打开',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.vertical_split, size: 20),
                onPressed: onOpenSplit,
              ),
          ],
        ),
      ),
    );
  }

  Widget _badge(BuildContext context, String text, Color bg, Color fg) {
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
