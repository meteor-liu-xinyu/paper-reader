import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/database.dart';
import '../data/mutations.dart';
import '../providers.dart';

class ItemEditPage extends ConsumerStatefulWidget {
  const ItemEditPage({
    super.key,
    required this.itemId,
    required this.item,
    required this.authorsLine,
    required this.tagsLine,
  });

  final int itemId;
  final Item item;
  final String authorsLine;
  final String tagsLine;

  @override
  ConsumerState<ItemEditPage> createState() => _ItemEditPageState();
}

class _ItemEditPageState extends ConsumerState<ItemEditPage> {
  late final TextEditingController _title;
  late final TextEditingController _authors;
  late final TextEditingController _tags;
  late final TextEditingController _year;
  late final TextEditingController _venue;
  late final TextEditingController _doi;
  late final TextEditingController _arxiv;
  late final TextEditingController _abstract;
  final _formKey = GlobalKey<FormState>();
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final item = widget.item;
    _title = TextEditingController(text: item.title);
    _authors = TextEditingController(text: widget.authorsLine);
    _tags = TextEditingController(text: widget.tagsLine);
    _year = TextEditingController(text: item.year?.toString() ?? '');
    _venue = TextEditingController(text: item.venue ?? '');
    _doi = TextEditingController(text: item.doi ?? '');
    _arxiv = TextEditingController(text: item.arxivId ?? '');
    _abstract = TextEditingController(text: item.abstractText ?? '');
  }

  @override
  void dispose() {
    for (final c in [_title, _authors, _tags, _year, _venue, _doi, _arxiv, _abstract]) {
      c.dispose();
    }
    super.dispose();
  }

  List<String> _split(String raw) => raw
      .split(RegExp(r'[,;，；]'))
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList();

  Future<void> _save() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final db = ref.read(databaseProvider);
      final yearText = _year.text.trim();
      final year = yearText.isEmpty ? null : int.tryParse(yearText);
      if (yearText.isNotEmpty && year == null) {
        setState(() => _error = '年份必须是数字');
        return;
      }
      await db.updateItemMetadata(
        widget.itemId,
        title: _title.text,
        abstractText: _abstract.text.trim().isEmpty ? null : _abstract.text.trim(),
        doi: _doi.text.trim().isEmpty ? null : _doi.text.trim(),
        arxivId: _arxiv.text.trim().isEmpty ? null : _arxiv.text.trim(),
        year: year,
        venue: _venue.text.trim().isEmpty ? null : _venue.text.trim(),
      );
      await db.setAuthors(widget.itemId, _split(_authors.text));
      await db.setTags(widget.itemId, _split(_tags.text));
      ref.read(dbRevisionProvider.notifier).bump();
      if (mounted) Navigator.pop(context);
    } catch (e) {
      setState(() => _error = '保存失败：$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('编辑条目'),
        actions: [
          TextButton(
            onPressed: _saving ? null : _save,
            child: _saving
                ? const SizedBox(
                    width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Text('保存'),
          ),
        ],
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 40),
          children: [
            TextFormField(
              controller: _title,
              decoration: const InputDecoration(labelText: '标题'),
              maxLines: 2,
              validator: (v) =>
                  (v == null || v.trim().isEmpty) ? '标题不能为空' : null,
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _authors,
              decoration: const InputDecoration(
                labelText: '作者',
                helperText: '用逗号分隔，顺序即署名顺序',
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                SizedBox(
                  width: 110,
                  child: TextFormField(
                    controller: _year,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: '年份'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextFormField(
                    controller: _venue,
                    decoration: const InputDecoration(labelText: '期刊 / 会议'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _doi,
              decoration: const InputDecoration(
                labelText: 'DOI',
                helperText: '保存时自动规范化为小写、去前缀',
              ),
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _arxiv,
              decoration: const InputDecoration(labelText: 'arXiv ID'),
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _tags,
              decoration: const InputDecoration(
                labelText: '标签',
                helperText: '用逗号分隔，会自动去重与规范化',
              ),
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _abstract,
              decoration: const InputDecoration(labelText: '摘要'),
              maxLines: 8,
            ),
            if (_error != null) ...[
              const SizedBox(height: 16),
              Text(_error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ],
            const SizedBox(height: 20),
            Text(
              '元数据完整度由标题与标识符自动推导；无标识符的条目会落在「待补全」筛选中。',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
          ],
        ),
      ),
    );
  }
}
