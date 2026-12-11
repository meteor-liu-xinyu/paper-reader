/// 扫码加入小组的二维码载荷。
///
/// 二维码里放的是「主机地址 + 邀请码 + 组名」，用自定义前缀 + base64url(JSON)
/// 编码：既不会被系统相机识别成网址乱跳，又能容忍组名里的中文、符号与分隔符。
/// 解析失败一律返回 null，由调用方提示"不是 Paper Reader 的加入二维码"。
library;

import 'dart:convert';

/// 前缀带版本号：将来换格式（比如加入一次性 token）时可以按版本解析。
const String kJoinQrPrefix = 'PAPERREADER-JOIN:1:';

/// 主机默认端口（与 GroupPeer.defaultPort 一致；core 层不依赖 sync 层）。
const int kJoinQrDefaultPort = 8787;

/// 邀请码允许的字符集与长度（与服务端生成规则一致：6 位无歧义字母数字）。
final RegExp _codePattern = RegExp(r'^[A-Z0-9]{4,12}$');

class JoinQrPayload {
  const JoinQrPayload({
    required this.baseUrl,
    required this.code,
    this.groupName = '',
  });

  /// `http://192.168.1.5:8787`（带端口，末尾无斜杠）。
  final String baseUrl;

  /// 大写邀请码。
  final String code;

  /// 组名，仅用于加入前的确认提示；空串表示二维码里没带。
  final String groupName;

  /// 编码成二维码文本。
  String encode() {
    final json = jsonEncode(<String, String>{
      'u': baseUrl,
      'c': code,
      'n': groupName,
    });
    final body = base64Url.encode(utf8.encode(json)).replaceAll('=', '');
    return '$kJoinQrPrefix$body';
  }

  /// 解析扫描结果；不是本应用的码、或字段不合法时返回 null。
  static JoinQrPayload? tryParse(String raw) {
    final text = raw.trim();
    // 二维码内容长度上限：正常载荷 ~150 字符，超过说明不是我们的码。
    if (text.length > 1024 || !text.startsWith(kJoinQrPrefix)) return null;
    final encoded = text.substring(kJoinQrPrefix.length);
    if (encoded.isEmpty) return null;
    try {
      final padded = encoded.padRight((encoded.length + 3) ~/ 4 * 4, '=');
      final decoded = utf8.decode(base64Url.decode(padded));
      final value = jsonDecode(decoded);
      if (value is! Map) return null;
      final rawUrl = '${value['u'] ?? ''}'.trim();
      final code = '${value['c'] ?? ''}'.trim().toUpperCase();
      final groupName = '${value['n'] ?? ''}'.trim();
      if (rawUrl.isEmpty || !_codePattern.hasMatch(code)) return null;

      final uri = Uri.tryParse(rawUrl);
      if (uri == null || uri.host.isEmpty) return null;
      if (uri.scheme != 'http' && uri.scheme != 'https') return null;
      if (uri.userInfo.isNotEmpty) return null;
      // 只保留 scheme://host:port：二维码里应该是根地址，路径/查询/锚点都丢弃。
      final port = uri.hasPort ? uri.port : kJoinQrDefaultPort;
      final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
      final base = '${uri.scheme}://$host:$port';
      return JoinQrPayload(
        baseUrl: base,
        code: code,
        groupName: groupName,
      );
    } catch (_) {
      // base64/JSON 非法都按"不是有效二维码"处理。
      return null;
    }
  }
}
