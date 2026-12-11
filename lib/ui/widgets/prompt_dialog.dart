import 'package:flutter/material.dart';

/// 通用命名对话框。集合与标签共用，避免各自实现一份。
Future<String?> promptForName(
  BuildContext context, {
  String title = '重命名',
  String initial = '',
  String label = '名称',
  String confirmLabel = '确定',
}) async {
  final controller = TextEditingController(text: initial);
  final result = await showDialog<String>(
    context: context,
    builder: (_) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: controller,
        autofocus: true,
        decoration: InputDecoration(labelText: label),
        onSubmitted: (v) => Navigator.pop(context, v.trim()),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
          onPressed: () => Navigator.pop(context, controller.text.trim()),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  if (result == null || result.trim().isEmpty) return null;
  return result.trim();
}
