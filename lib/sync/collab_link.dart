/// 本机与某台协作主机之间的绑定关系。
///
/// 一台设备同一时间只参与一个局域网小组：身份 id 段在加入时确定，
/// 同时加入两个主机就需要两套 id 空间，那是另一个量级的复杂度。
/// 演示场景里没有这个需求，明确限制反而更好解释。
library;

import 'dart:convert';

class CollabLink {
  const CollabLink({
    required this.groupId,
    required this.hostUrl,
    required this.code,
    required this.displayName,
    required this.idBase,
    this.lastSeenAt,
  });

  /// 主机侧的组 id。本机也用它定位同一个组。
  final int groupId;

  /// 主机基地址，形如 `http://192.168.1.5:8787`。
  final String hostUrl;

  /// 组邀请码，兼作协作口令。
  final String code;

  /// 我在这个组里显示的称呼。
  final String displayName;

  /// 本机 id 段起点（0 表示主机自己或未偏移）。
  final int idBase;

  /// 最近一次成功通信的时间，用于界面上「刚刚活跃」的提示。
  final DateTime? lastSeenAt;

  CollabLink copyWith({
    String? displayName,
    int? idBase,
    DateTime? lastSeenAt,
  }) {
    return CollabLink(
      groupId: groupId,
      hostUrl: hostUrl,
      code: code,
      displayName: displayName ?? this.displayName,
      idBase: idBase ?? this.idBase,
      lastSeenAt: lastSeenAt ?? this.lastSeenAt,
    );
  }

  Map<String, Object?> toJson() => {
        'groupId': groupId,
        'hostUrl': hostUrl,
        'code': code,
        'displayName': displayName,
        'idBase': idBase,
        'lastSeenAt': lastSeenAt?.toIso8601String(),
      };

  static CollabLink? fromJson(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final map = _decode(raw);
      final groupId = map['groupId'];
      final hostUrl = map['hostUrl'];
      final code = map['code'];
      if (groupId is! int || hostUrl is! String || code is! String) {
        return null;
      }
      return CollabLink(
        groupId: groupId,
        hostUrl: hostUrl,
        code: code,
        displayName: (map['displayName'] as String?) ?? '我',
        idBase: (map['idBase'] as num?)?.toInt() ?? 0,
        lastSeenAt: DateTime.tryParse('${map['lastSeenAt'] ?? ''}'),
      );
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic> _decode(String raw) {
    // 独立函数便于在 catch 里退回 null，而不把解析逻辑塞进 fromJson。
    return Map<String, dynamic>.from(jsonDecode(raw) as Map);
  }
}
