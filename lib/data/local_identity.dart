/// 本机身份。
///
/// 单机阶段只有一个用户（id = 1），所有标注、进度、笔记都归他。
/// 局域网协作接入后，"当前用户"由会话决定；在此之前用常量避免把 1 散落到各处。
library;

const int kLocalUserId = 1;
const String kLocalUserName = '我';
const String kLocalUserColor = '#1E4FA8';

/// 演示用的候选身份色（新用户的 avatarColor 轮询取色）。
const List<String> kIdentityColors = [
  '#1E4FA8', // 蓝
  '#2E7D32', // 绿
  '#C2185B', // 玫红
  '#EF6C00', // 橙
  '#6A1B9A', // 紫
  '#00838F', // 青
];
