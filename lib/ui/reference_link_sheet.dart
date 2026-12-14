import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../import/import_record.dart';
import '../import/pdf_download.dart';
import '../import/pipeline.dart';
import '../import/reference_library.dart';
import '../import/reference_scan.dart';
import '../import/reference_service.dart';
import '../providers.dart';
import 'reader_attachment_ref.dart';
import 'split_reader_page.dart';

/// 阅读器里点开引用链接 / 选中引用文字后的底部弹出。
///
/// 已入库：可直接「在分屏中打开」（宽度 ≥ 620dp）或单独打开阅读；
/// 未入库：解析元数据后一键导入（顺带按设置下载 OA 全文）；
/// 无论哪种情况，都保留「打开原链接」。
class ReferenceLinkSheet extends ConsumerStatefulWidget {
  const ReferenceLinkSheet({
    super.key,
    required this.identifiers,
    this.url,
    this.rawText = '',
    this.onOpenLink,
    this.onOpenSplit,
    this.onOpenReader,
  });

  final ReferenceIdentifiers identifiers;
  final String? url;
  final String rawText;
  final ValueChanged<String>? onOpenLink;
  final Future<void> Function(ReaderAttachmentRef ref)? onOpenSplit;
  final Future<void> Function(ReaderAttachmentRef ref)? onOpenReader;

  @override
  ConsumerState<ReferenceLinkSheet> createState() => _ReferenceLinkSheetState();
}

class _ReferenceLinkSheetState extends ConsumerState<ReferenceLinkSheet> {
  late final ReferenceService _service =
      ReferenceService(mailto: ref.read(settingsProvider).value?.mailto);

  bool _loading = true;
  bool _importing = false;
  ReferenceLibraryHit? _hit;
  ImportRecord? _record;
  String? _error;
  String? _importError;
  ImportReport? _report;
  ImportProgress? _progress;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _service.close();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final db = ref.read(databaseProvider);
      final store = await ref.read(fileStoreProvider.future);
      final userId = ref.read(currentUserIdProvider);
      var hit = await findLibraryReference(
        db,
        store,
        userId: userId,
        doi: widget.identifiers.doi,
        arxivId: widget.identifiers.arxivId,
      );
      ImportRecord? record;
      if (hit == null) {
        try {
          record = await _service.resolveIdentifier(
            doi: widget.identifiers.doi,
            arxivId: widget.identifiers.arxivId,
          );
        } catch (e) {
          if (mounted) setState(() => _error = '$e');
        }
      }
      if (!mounted) return;
      setState(() {
        _hit = hit;
        _record = record;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  ReaderAttachmentRef? _refFromHit(ReferenceLibraryHit hit) {
    final attId = hit.attachmentId;
    final path = hit.filePath;
    if (attId == null || path == null) return null;
    return ReaderAttachmentRef(
      itemId: hit.itemId,
      attachmentId: attId,
      filePath: path,
      title: hit.title,
      initialPage: hit.initialPage,
    );
  }

  Future<void> _import() async {
    final record = _record;
    if (record == null || _importing) return;
    setState(() {
      _importing = true;
      _importError = null;
      _progress = null;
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
          if (mounted) setState(() => _progress = p);
        },
      ).runRecords(record.sourceType, [record]);
      final hit = await findLibraryReference(
        db,
        store,
        userId: ref.read(currentUserIdProvider),
        doi: record.doi,
        arxivId: record.arxivId,
        sourceType: record.sourceType,
        sourceKey: record.sourceKey,
      );
      if (!mounted) return;
      setState(() {
        _importing = false;
        _report = report;
        _hit = hit;
      });
      ref.read(dbRevisionProvider.notifier).bump();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _importing = false;
        _importError = '$e';
      });
    } finally {
      downloader?.close();
    }
  }

  void _openSplit(ReferenceLibraryHit hit) {
    final target = _refFromHit(hit);
    if (target == null) return;
    Navigator.of(context).pop();
    final callback = widget.onOpenSplit;
    if (callback != null) unawaited(callback(target));
  }

  void _openReader(ReferenceLibraryHit hit) {
    final target = _refFromHit(hit);
    if (target == null) return;
    Navigator.of(context).pop();
    final callback = widget.onOpenReader;
    if (callback != null) unawaited(callback(target));
  }

  void _openLink() {
    final url = widget.url;
    if (url == null || url.isEmpty) return;
    Navigator.of(context).pop();
    widget.onOpenLink?.call(url);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final width = MediaQuery.sizeOf(context).width;
    final allowSplit = width >= SplitReaderPage.minWidth;
    final hit = _hit;
    final record = _record;
    final ids = widget.identifiers;
    final title = hit?.title ??
        record?.title ??
        (ids.doi != null
            ? 'DOI: ${ids.doi}'
            : ids.arxivId != null
                ? 'arXiv:${ids.arxivId}'
                : widget.rawText.trim().isNotEmpty
                    ? widget.rawText.trim()
                    : widget.url ??
                        '参考文献');
    final authors = record?.authors ?? const <String>[];
    final authorText = authors.isEmpty
        ? ''
        : authors.take(3).join(', ') + (authors.length > 3 ? ' 等' : '');
    final meta = [
      if (authorText.isNotEmpty) authorText,
      if (record?.year != null) '${record!.year}',
      if (record?.venue?.isNotEmpty ?? false) record!.venue!,
    ].join(' · ');
    final identifierText = [
      if (ids.doi != null) 'DOI ${ids.doi}',
      if (ids.arxivId != null) 'arXiv:${ids.arxivId}',
    ].join(' · ');

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(20, 0, 20, 12 + MediaQuery.viewInsetsOf(context).bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.format_quote, size: 22, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '参考文献',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                if (hit != null || record?.citationCount != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Wrap(
                      spacing: 6,
                      children: [
                        if (hit != null)
                          _pill(theme, '已在库', scheme.tertiaryContainer,
                              scheme.onTertiaryContainer),
                        if (record?.citationCount != null)
                          _pill(theme, '被引 ${record!.citationCount}',
                              scheme.secondaryContainer,
                              scheme.onSecondaryContainer),
                      ],
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              title,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyLarge?.copyWith(
                height: 1.35,
                fontWeight: FontWeight.w500,
              ),
            ),
            if (meta.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                meta,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
            if (identifierText.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                identifierText,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontFamily: 'monospace',
                ),
              ),
            ],
            if (!_loading && (hit != null || record != null)) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                children: [
                  if (hit != null)
                    _pill(
                      theme,
                      hit.hasPdf ? '有全文' : '无 PDF',
                      hit.hasPdf
                          ? scheme.primaryContainer
                          : scheme.surfaceContainerHighest,
                      hit.hasPdf
                          ? scheme.onPrimaryContainer
                          : scheme.onSurfaceVariant,
                    )
                  else if (record != null)
                    _pill(
                      theme,
                      record.pdfUrl == null ? '仅元数据' : '有全文',
                      record.pdfUrl == null
                          ? scheme.surfaceContainerHighest
                          : scheme.primaryContainer,
                      record.pdfUrl == null
                          ? scheme.onSurfaceVariant
                          : scheme.onPrimaryContainer,
                    ),
                ],
              ),
            ],
            const SizedBox(height: 14),
            if (_loading)
              Row(
                children: [
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2.2),
                  ),
                  const SizedBox(width: 10),
                  Text('正在解析这篇参考文献…', style: theme.textTheme.bodySmall),
                ],
              )
            else ...[
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    '解析失败：$_error',
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
                  ),
                ),
              if (_importing) ...[
                LinearProgressIndicator(
                  value: _progress?.total != null && _progress!.total! > 0
                      ? ((_progress!.processed) / _progress!.total!).clamp(0, 1)
                      : null,
                ),
                const SizedBox(height: 8),
                Text(
                  _progress?.current?.isNotEmpty == true
                      ? '正在导入：${_progress!.current}'
                      : '正在导入并下载全文…',
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 10),
              ],
              if (_importError != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    '导入失败：$_importError',
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
                  ),
                ),
              if (_report != null && hit != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    '导入完成：${_report!.summary}',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: scheme.primary),
                  ),
                ),
              if (hit != null) ...[
                if (hit.hasPdf) ...[
                  if (allowSplit)
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: () => _openSplit(hit),
                            icon: const Icon(Icons.vertical_split, size: 18),
                            label: const Text('在分屏中打开'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () => _openReader(hit),
                            icon: const Icon(Icons.menu_book_outlined, size: 18),
                            label: const Text('打开阅读'),
                          ),
                        ),
                      ],
                    )
                  else
                    FilledButton.icon(
                      onPressed: () => _openReader(hit),
                      icon: const Icon(Icons.menu_book_outlined, size: 18),
                      label: const Text('打开阅读'),
                    ),
                ] else
                  Text(
                    '已在文献库，但这篇还没有 PDF 附件，无法打开阅读。',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
              ] else if (record != null) ...[
                FilledButton.icon(
                  onPressed: _importing ? null : _import,
                  icon: const Icon(Icons.download_outlined, size: 18),
                  label: const Text('导入这篇文献'),
                ),
              ] else
                Text(
                  '未能解析出文献信息，可以直接打开原链接。',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              if (widget.url != null && widget.url!.isNotEmpty) ...[
                const SizedBox(height: 6),
                Center(
                  child: TextButton(
                    onPressed: _openLink,
                    child: const Text('打开原链接'),
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _pill(ThemeData theme, String text, Color bg, Color fg) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        text,
        style: theme.textTheme.labelSmall?.copyWith(color: fg),
      ),
    );
  }
}
