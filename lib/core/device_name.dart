import 'dart:io';

import 'package:flutter/services.dart';

/// 本机设备名。
///
/// 用途只有一个：给"我"起一个能对得上的默认称呼。两台手机都叫「我」时，
/// 组里出现两个「我」，谁也分不清谁；叫「Pixel 7」「SM-G991B」就没有这个
/// 问题。它是显示名，不是设备标识——重名由主机侧加序号（「Pixel 7 2」），
/// 认设备靠 `users.client_uuid`。
///
/// 没有引入插件：Android 侧走一个只有几行的 MethodChannel（`Build.MODEL`），
/// 桌面/测试环境退回主机名。
Future<String> resolveDeviceName() async {
  try {
    final name = await const MethodChannel('paper_reader/device')
        .invokeMethod<String>('name');
    final cleaned = (name ?? '').trim();
    if (cleaned.isNotEmpty) return cleaned;
  } on MissingPluginException {
    // 桌面、单元测试没有原生实现：正常降级，不是错误。
  } on PlatformException {
    // 原生侧取不到型号（极少见）时同样降级。
  }

  try {
    final host = Platform.localHostname.trim();
    // Android 上 gethostname() 经常就是 localhost，拿它当名字毫无信息量。
    if (host.isNotEmpty && host.toLowerCase() != 'localhost') return host;
  } catch (_) {
    // 某些沙箱不允许取主机名。
  }
  return '本机';
}
