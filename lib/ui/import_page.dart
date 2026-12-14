import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/database.dart';
import '../import/doi_adapter.dart';
import '../import/import_record.dart';
import '../import/search_query.dart';
import '../import/source_adapter.dart';
import '../providers.dart';
import 'import_preview_page.dart';
import 'online_search_page.dart';
import 'settings_page.dart' show SettingsPage;

class ImportPage extends ConsumerStatefulWidget {
  const ImportPage({super.key});

  @override
  ConsumerState<ImportPage> createState() => _ImportPageState();
}

class _ImportPageState extends ConsumerState<ImportPage> {
  final _doiController = TextEditingController();
  final _onlineController = TextEditingController();
  SearchSourceKind _onlineSource = SearchSourceKind.openAlex;
  bool _running = false;
  // 查询阶段：只取数不写库，结果交给预览页挑选。
  bool _querying = false;
  int _fetched = 0;
  ImportReport? _report;
  ImportProgress? _progress;
  String? _error;

  @override
  void dispose() {
    _doiController.dispose();
    _onlineController.dispose();
    super.dispose();
  }

  Future<void> _run(Future<ImportReport> Function() action) async {
    if (_running) return;
    setState(() {
      _running = true;
      _error = null;
      _report = null;
      _progress = null;
    });
    try {
      final report = await action();
      if (mounted) setState(() => _report = report);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _running = false);
      ref.read(dbRevisionProvider.notifier).bump();
    }
  }

  bool get _fetchPdf => ref.read(settingsProvider).value?.importFetchPdf ?? true;

  /// 进度文案：查询阶段报已取到条数；导入阶段有 total 时显示
  /// 「正在导入 3/20：xxx.pdf」，没有 total（在线导入按流消费）时退回计数。
  String get _progressLabel {
    if (_querying) return '正在查询…已取到 $_fetched 条';
    final progress = _progress;
    if (progress == null) return '正在导入…';
    final total = progress.total;
    final name = progress.current ?? '';
    if (total == null || total <= 0) {
      return '已处理 ${progress.processed} 条${name.isEmpty ? '' : '：$name'}';
    }
    final current = (progress.processed + 1).clamp(1, total).toInt();
    return '正在导入 $current/$total${name.isEmpty ? '' : '：$name'}';
  }

  /// 查询：只调用适配器取数，不写库。取完把结果抖到预览页挑选。
  Future<void> _query(SourceAdapter adapter) async {
    if (_running || _querying) return;
    final sourceType = adapter.sourceType;
    setState(() {
      _querying = true;
      _fetched = 0;
      _error = null;
      _report = null;
    });
    final collected = <ImportRecord>[];
    var failed = false;
    try {
      await for (final record in adapter.fetch()) {
        collected.add(record);
        if (mounted) setState(() => _fetched = collected.length);
      }
    } catch (e) {
      failed = true;
      if (mounted) setState(() => _error = '$e');
    } finally {
      // 取完就关连接：预览页只看内存里的记录，不再需要网络。
      await adapter.dispose();
      if (mounted) setState(() => _querying = false);
    }
    if (!mounted || failed) return;
    if (collected.isEmpty) {
      setState(() => _error = '查询没有结果，换个检索词或检查网络');
      return;
    }

    final report = await Navigator.of(context).push<ImportReport>(
      MaterialPageRoute(
        builder: (_) => ImportPreviewPage(
          sourceType: sourceType,
          records: collected,
          fetchPdf: _fetchPdf,
        ),
      ),
    );
    if (!mounted || report == null) return;
    setState(() => _report = report);
    ref.read(dbRevisionProvider.notifier).bump();
  }

  /// Unpaywall 强制要求 email 参数，CrossRef 也据此进礼貌池。
  /// 入口放在 DOI 卡片内，不再占用设置页。
  Future<void> _editMailto() async {
    final settings = ref.read(settingsProvider).value;
    if (settings == null) return;
    final controller = TextEditingController(text: settings.mailto);
    final value = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('联系邮箱'),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.emailAddress,
          decoration: const InputDecoration(
            hintText: 'you@example.com',
            helperText: '用于 Unpaywall 与 CrossRef 礼貌池；留空则不查开放获取全文',
            helperMaxLines: 2,
          ),
          onSubmitted: (v) => Navigator.pop(dialogContext, v),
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
    final text = value?.trim();
    controller.dispose();
    if (text == null || !mounted) return;
    await ref
        .read(settingsProvider.notifier)
        .save(settings.copyWith(mailto: text));
    if (mounted) setState(() {});
  }

  Future<void> _importDoi() async {
    final dois = _doiController.text
        .split(RegExp(r'[\s,;，；]+'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (dois.isEmpty) {
      setState(() => _error = '请输入至少一个 DOI');
      return;
    }
    final settings = ref.read(settingsProvider).value;
    await _query(DoiAdapter(
      dois,
      mailto: settings?.mailto,
      fetchPdf: _fetchPdf,
    ));
  }

  Future<void> _openOnlineSearch() async {
    final query = _onlineController.text.trim();
    if (query.isEmpty) {
      setState(() => _error = '请输入标题、关键词或作者');
      return;
    }
    final report = await Navigator.of(context).push<ImportReport>(
      MaterialPageRoute(
        builder: (_) => OnlineSearchPage(
          initialQuery: query,
          initialSource: _onlineSource,
        ),
      ),
    );
    if (report == null || !mounted) return;
    setState(() => _report = report);
    ref.read(dbRevisionProvider.notifier).bump();
  }

  Future<void> _importPdf() async {
    final picked = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['pdf'],
    );
    final paths = picked
        .map((f) => f.path)
        .whereType<String>()
        .map(File.new)
        .toList();
    if (paths.isEmpty) return;
    final settings = ref.read(settingsProvider).value;
    await _run(() async {
      final service = await ref.read(pdfImportServiceProvider.future);
      return service.importFiles(
        paths,
        mailto: settings?.mailto,
        onProgress: (done, total, fileName) {
          if (!mounted) return;
          setState(() => _progress = ImportProgress(
                processed: done,
                total: total,
                current: fileName,
              ));
        },
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider).value;
    final runs = ref.watch(importRunsProvider);

    return Scaffold(
      appBar: AppBar(title: const Text('导入')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
        children: [
          if (_running || _querying) ...[
            const LinearProgressIndicator(),
            const SizedBox(height: 8),
            Text(
              _progressLabel,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 16),
          ],
          if (_error != null) ...[
            _Banner(
              color: Theme.of(context).colorScheme.errorContainer,
              textColor: Theme.of(context).colorScheme.onErrorContainer,
              text: _error!,
            ),
            const SizedBox(height: 12),
          ],
          if (_report != null) ...[
            _ReportCard(report: _report!),
            const SizedBox(height: 16),
          ],
          Card(
            child: SwitchListTile.adaptive(
              value: settings?.importFetchPdf ?? true,
              onChanged: (value) async {
                final current = ref.read(settingsProvider).value;
                if (current == null) return;
                await ref
                    .read(settingsProvider.notifier)
                    .save(current.copyWith(importFetchPdf: value));
                if (mounted) setState(() {});
              },
              title: const Text('同时下载 PDF 全文'),
              subtitle: const Text(
                'arXiv 与开放获取（Unpaywall）文献会连同 PDF 一起存到本地；'
                '订阅期刊通常只能拿到元数据。只在导入选中的条目时下载。',
                style: TextStyle(height: 1.4),
              ),
              secondary: const Icon(Icons.download_outlined),
              contentPadding: const EdgeInsets.symmetric(horizontal: 8),
            ),
          ),
          const SizedBox(height: 12),
          _SourceCard(
            icon: Icons.tag,
            title: 'DOI 导入',
            subtitle: '先解析出条目，确认后再挑选导入；配置邮箱后可查 Unpaywall 开放获取全文。',
            child: Column(
              children: [
                TextField(
                  controller: _doiController,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(
                    hintText: '10.1145/3292500.3330701\n每行一个，或用逗号分隔',
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Flexible(
                      child: TextButton.icon(
                        onPressed: _editMailto,
                        style: TextButton.styleFrom(
                          padding: EdgeInsets.zero,
                          visualDensity: VisualDensity.compact,
                        ),
                        icon: Icon(
                          (settings?.mailto.isNotEmpty ?? false)
                              ? Icons.mark_email_read_outlined
                              : Icons.alternate_email,
                          size: 16,
                        ),
                        label: Text(
                          (settings?.mailto.isNotEmpty ?? false)
                              ? '邮箱已配置'
                              : '配置邮箱以取全文',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                      ),
                    ),
                    const Spacer(),
                    FilledButton.tonal(
                      onPressed: _running || _querying ? null : _importDoi,
                      child: const Text('查询'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _SourceCard(
            icon: Icons.travel_explore,
            title: '在线检索',
            subtitle:
                'OpenAlex 覆盖全学科（含被引数、开放全文直链）；arXiv 适合预印本。'
                '结果支持筛选、排序与分页，选中后再导入。',
            child: Column(
              children: [
                TextField(
                  controller: _onlineController,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _openOnlineSearch(),
                  decoration: const InputDecoration(
                    hintText: '标题 / 关键词 / 作者，如 attention is all you need',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    DropdownButton<SearchSourceKind>(
                      value: _onlineSource,
                      isDense: true,
                      underline: const SizedBox.shrink(),
                      items: [
                        for (final source in SearchSourceKind.values)
                          DropdownMenuItem(
                            value: source,
                            child: Text(source.label),
                          ),
                      ],
                      onChanged: (v) {
                        if (v != null) setState(() => _onlineSource = v);
                      },
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        _onlineSource.hint,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                            ),
                      ),
                    ),
                    FilledButton.tonal(
                      onPressed: _running ? null : _openOnlineSearch,
                      child: const Text('检索'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _SourceCard(
            icon: Icons.picture_as_pdf_outlined,
            title: '本地 PDF',
            subtitle: '按内容哈希去重；能识别 DOI 时自动补全元数据，否则以文件名入库。',
            child: Align(
              alignment: Alignment.centerRight,
              child: FilledButton.tonal(
                onPressed: _running ? null : _importPdf,
                child: const Text('选择文件'),
              ),
            ),
          ),
          const SizedBox(height: 24),
          Text('导入历史',
              style: Theme.of(context)
                  .textTheme
                  .titleSmall
                  ?.copyWith(fontWeight: FontWeight.w500)),
          const SizedBox(height: 8),
          runs.when(
            loading: () => const SizedBox.shrink(),
            error: (e, _) => Text('$e'),
            data: (list) => list.isEmpty
                ? Text('暂无导入记录',
                    style: Theme.of(context).textTheme.bodySmall)
                : Column(
                    children: list
                        .map((run) => _RunTile(run: run))
                        .toList(),
                  ),
          ),
          const SizedBox(height: 16),
          TextButton.icon(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const SettingsPage()),
            ),
            icon: const Icon(Icons.settings_outlined, size: 18),
            label: const Text('前往设置'),
          ),
        ],
      ),
    );
  }
}

class _SourceCard extends StatelessWidget {
  const _SourceCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 18),
                const SizedBox(width: 8),
                Text(title,
                    style: Theme.of(context)
                        .textTheme
                        .titleSmall
                        ?.copyWith(fontWeight: FontWeight.w500)),
              ],
            ),
            const SizedBox(height: 4),
            Text(subtitle,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    )),
            const SizedBox(height: 12),
            child,
          ],
        ),
      ),
    );
  }
}

class _ReportCard extends StatelessWidget {
  const _ReportCard({required this.report});

  final ImportReport report;

  /// 明细最多列这么多条，其余折成"另有 N 条"。
  static const int _maxDetail = 5;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final failed = report.failed > 0;
    final pdfGap = report.pdfFailures.isNotEmpty;
    // 取消与"出错中止"共用 abortedReason；前缀是管道约定（见 ImportPipeline）。
    final cancelled = report.abortedReason?.startsWith('导入已取消') ?? false;

    final Color background;
    final Color foreground;
    if (failed) {
      background = scheme.errorContainer;
      foreground = scheme.onErrorContainer;
    } else if (cancelled) {
      background = scheme.secondaryContainer;
      foreground = scheme.onSecondaryContainer;
    } else if (pdfGap) {
      background = scheme.tertiaryContainer;
      foreground = scheme.onTertiaryContainer;
    } else {
      background = scheme.secondaryContainer;
      foreground = scheme.onSecondaryContainer;
    }

    return _Banner(
      color: background,
      textColor: foreground,
      text: [
        cancelled
            ? '导入已取消（${report.elapsed.inMilliseconds} ms）'
            : '导入完成（${report.elapsed.inMilliseconds} ms）',
        report.summary,
        if (report.abortedReason != null && !cancelled)
          '批次中断：${report.abortedReason}',
        if (cancelled && report.abortedReason != null) report.abortedReason!,
        if (report.failures.isNotEmpty) '以下条目导入失败：',
        for (final f in report.failures.take(_maxDetail))
          '· ${f.title ?? f.key}：${f.reason}',
        if (report.failures.length > _maxDetail)
          '· 另有 ${report.failures.length - _maxDetail} 条失败',
        if (pdfGap) '以下条目只导入了元数据（全文未获取）：',
        for (final f in report.pdfFailures.take(_maxDetail))
          '· ${f.title ?? f.key}：${f.reason}',
        if (report.pdfFailures.length > _maxDetail)
          '· 另有 ${report.pdfFailures.length - _maxDetail} 篇未取到全文',
      ].join('\n'),
    );
  }
}

class _Banner extends StatelessWidget {
  const _Banner({
    required this.color,
    required this.textColor,
    required this.text,
  });

  final Color color;
  final Color textColor;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(text, style: TextStyle(color: textColor, height: 1.5)),
    );
  }
}

class _RunTile extends StatelessWidget {
  const _RunTile({required this.run});

  final ImportRun run;

  static String _sourceLabel(String type) => switch (type) {
        'openalex' => 'OpenAlex',
        'arxiv' => 'arXiv',
        'doi' => 'DOI',
        'pdf' => '本地 PDF',
        'references' => '参考文献',
        _ => type,
      };

  @override
  Widget build(BuildContext context) {
    final time = run.startedAt;
    final title = '${_sourceLabel(run.sourceType)} · ${run.createdCount} 新建 / '
        '${run.mergedCount} 合并 / ${run.skippedCount} 跳过 / '
        '${run.failedCount} 失败';
    final subtitle = '${time.year}-${time.month.toString().padLeft(2, '0')}-'
        '${time.day.toString().padLeft(2, '0')} '
        '${time.hour.toString().padLeft(2, '0')}:'
        '${time.minute.toString().padLeft(2, '0')} · ${run.status}';
    final message = run.message?.trim();

    // 失败明细以前只存在于内存报告里；批次的 message 已落库（失败原因摘要），
    // 在历史里展开就能回看，无需新增表。
    if (message == null || message.isEmpty) {
      return ListTile(
        contentPadding: EdgeInsets.zero,
        dense: true,
        title: Text(title, style: Theme.of(context).textTheme.bodySmall),
        subtitle:
            Text(subtitle, style: Theme.of(context).textTheme.labelSmall),
        trailing: Icon(_statusIcon(run.status), size: 16),
      );
    }

    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      title: Row(
        children: [
          Expanded(
            child: Text(title,
                style: Theme.of(context).textTheme.bodySmall),
          ),
          Icon(_statusIcon(run.status), size: 16),
        ],
      ),
      subtitle: Text(subtitle, style: Theme.of(context).textTheme.labelSmall),
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: Text(
            message,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(height: 1.5),
          ),
        ),
      ],
    );
  }

  static IconData _statusIcon(String status) => switch (status) {
        'completed' => Icons.check_circle_outline,
        'cancelled' => Icons.pause_circle_outline,
        _ => Icons.error_outline,
      };
}
