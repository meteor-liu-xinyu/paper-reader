import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/join_qr.dart';

/// 组主侧的"扫码邀请"面板：展示二维码 + 地址/邀请码兜底。
Future<void> showJoinQrSheet(
  BuildContext context, {
  required String baseUrl,
  required String code,
  required String groupName,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) => JoinQrSheet(
      baseUrl: baseUrl,
      code: code,
      groupName: groupName,
    ),
  );
}

class JoinQrSheet extends StatelessWidget {
  const JoinQrSheet({
    super.key,
    required this.baseUrl,
    required this.code,
    required this.groupName,
  });

  final String baseUrl;
  final String code;
  final String groupName;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final payload = JoinQrPayload(baseUrl: baseUrl, code: code, groupName: groupName);
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      height: 1.5,
    );
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('扫码加入小组', style: theme.textTheme.titleLarge),
            const SizedBox(height: 4),
            Text(
              '让同学打开 Paper Reader → 小组 → 扫码加入，对准下面的二维码即可。',
              style: muted,
            ),
            const SizedBox(height: 16),
            Center(
              child: Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                  boxShadow: const [
                    BoxShadow(
                        color: Color(0x1F000000),
                        blurRadius: 12,
                        offset: Offset(0, 4)),
                  ],
                ),
                child: QrImageView(
                  data: payload.encode(),
                  version: QrVersions.auto,
                  size: 232,
                  backgroundColor: Colors.white,
                  errorCorrectionLevel: QrErrorCorrectLevel.M,
                  // 黑色模块 + 白底，扫码成功率最高；不做美化。
                  eyeStyle: const QrEyeStyle(
                    eyeShape: QrEyeShape.square,
                    color: Colors.black,
                  ),
                  dataModuleStyle: const QrDataModuleStyle(
                    dataModuleShape: QrDataModuleShape.square,
                    color: Colors.black,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 14),
            if (groupName.trim().isNotEmpty)
              Center(
                child: Text('「${groupName.trim()}」',
                    style: theme.textTheme.titleSmall),
              ),
            const SizedBox(height: 12),
            _kv(context, '主机地址', baseUrl),
            const SizedBox(height: 6),
            _kv(context, '邀请码', code),
            const SizedBox(height: 16),
            FilledButton.tonalIcon(
              onPressed: () async {
                await Clipboard.setData(
                    ClipboardData(text: '$baseUrl\n$code'));
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('地址与邀请码已复制')));
                }
              },
              icon: const Icon(Icons.copy_all_outlined),
              label: const Text('复制地址与邀请码（手动输入备用）'),
            ),
            const SizedBox(height: 12),
            Text(
              '摄像头不可用或扫码失败时，让对方在「加入局域网小组 → 手动输入」里填上面两项即可。'
              '二维码等同于邀请码，请勿发到公开群。',
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.outline,
                height: 1.5,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _kv(BuildContext context, String key, String value) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Text(key,
              style: theme.textTheme.labelMedium
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          const SizedBox(width: 12),
          Expanded(
            child: SelectableText(
              value,
              textAlign: TextAlign.right,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w500,
                letterSpacing: key == '邀请码' ? 2 : null,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
