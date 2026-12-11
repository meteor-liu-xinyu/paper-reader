import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../core/join_qr.dart';

/// 扫一扫加入小组。
///
/// 只支持 Android / iOS（mobile_scanner 没有 Windows 实现）；桌面端入口会
/// 直接引导到手动输入。识别成功后把载荷回传给小组页，由它复用原有的
/// 「报到 → 载入组内容 → 记住绑定」流程。
class ScanJoinPage extends StatefulWidget {
  const ScanJoinPage({super.key});

  /// 当前平台是否有摄像头扫码能力。Windows 等桌面平台走手动输入兜底。
  static bool get supported => Platform.isAndroid || Platform.isIOS;

  @override
  State<ScanJoinPage> createState() => _ScanJoinPageState();
}

class _ScanJoinPageState extends State<ScanJoinPage> {
  final MobileScannerController _controller = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
    detectionSpeed: DetectionSpeed.noDuplicates,
  );
  bool _handled = false;
  String? _error;

  @override
  void dispose() {
    unawaited(_controller.dispose());
    super.dispose();
  }

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (_handled) return;
    String? raw;
    for (final barcode in capture.barcodes) {
      final value = barcode.rawValue;
      if (value != null && value.isNotEmpty) {
        raw = value;
        break;
      }
    }
    if (raw == null) return;

    final payload = JoinQrPayload.tryParse(raw);
    if (payload == null) {
      // 扫到别人的二维码/普通网址：提示一次，继续扫。
      if (mounted) {
        setState(() => _error = '这不是 Paper Reader 的加入二维码，请对准组主屏幕上的码');
      }
      return;
    }
    _handled = true;
    // 停止预览失败也要把结果带回去，不能把用户卡在扫码页。
    try {
      await _controller.stop();
    } catch (_) {}
    if (!mounted) return;
    Navigator.of(context).pop(payload);
  }

  Future<void> _retryCamera() async {
    try {
      await _controller.start();
    } catch (_) {
      // 权限被永久拒绝时重试也不会成功；错误界面会继续显示提示。
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: const Text('扫码加入'),
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            tooltip: '手电筒',
            icon: const Icon(Icons.flashlight_on_outlined),
            onPressed: () => unawaited(_controller.toggleTorch()),
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
            errorBuilder: (context, error) => _CameraError(
              message: _cameraMessage(error),
              onRetry: () => unawaited(_retryCamera()),
            ),
          ),
          // 取景框：中间一个白色方框，四周压暗，提示"把码放进去"。
          IgnorePointer(
            child: Center(
              child: Container(
                width: 240,
                height: 240,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: Colors.white, width: 2.5),
                ),
              ),
            ),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 28),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _error ?? '对准组主屏幕上的二维码，识别后自动加入',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: _error == null ? Colors.white : Colors.amber,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '两台设备需要连接同一个 Wi-Fi',
                      style: theme.textTheme.labelSmall
                          ?.copyWith(color: Colors.white70),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _cameraMessage(MobileScannerException error) {
    final details = error.errorDetails?.message;
    if (details != null && details.isNotEmpty) return '无法使用相机：$details';
    return '无法使用相机，请检查相机权限后重试';
  }
}

class _CameraError extends StatelessWidget {
  const _CameraError({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Colors.black,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.no_photography_outlined,
                  color: Colors.white54, size: 56),
              const SizedBox(height: 16),
              Text(
                message,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70, height: 1.5),
              ),
              const SizedBox(height: 20),
              FilledButton.tonal(
                onPressed: onRetry,
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
