import 'dart:math' as math;

/// 页边批注条的纵向排布。
///
/// 输入每条批注"理想位置"（= 它在页面上高亮矩形的顶端屏幕 y），输出实际
/// 落位。规则只有一条，但顺序不能反：
///
/// 1. **向下避让**：与上一条重叠时下推到 `上一条底 + gap`，保住"批注贴着
///    自己那段正文"的语义；
/// 2. **排不下就丢弃**：按阅读顺序从顶到底排，一旦越过可用下界，这条及之后
///    的位置记为 `double.negativeInfinity`，由调用方跳过。
///
/// 为什么丢弃的是靠后的而不是回夹整体：阅读从页顶开始，用户先看到的是上面
/// 那几条。为了把最后一条塞进屏幕而把整列上推，会让所有批注都错位，代价更
/// 大。少显示一条批注，好过每一条都贴错行。
///
/// 纯函数，不依赖 Flutter 与 pdfrx，便于单测。
List<double> layoutRailTops(
  List<double> ideals, {
  required double height,
  required double topInset,
  required double bottomInset,
  required double cardHeight,
  double gap = 6,
}) {
  if (ideals.isEmpty) return const [];

  final low = topInset;
  // 卡片顶端的允许上限：再往下，卡片底部就压到底栏上了。
  final high = math.max(height - bottomInset - cardHeight, low);
  final tops = <double>[];
  var cursor = low;
  var overflow = false;

  for (final ideal in ideals) {
    if (overflow || cursor > high + 0.5) {
      overflow = true;
      tops.add(double.negativeInfinity);
      continue;
    }
    final y = math.max(ideal, cursor).clamp(low, high);
    tops.add(y);
    cursor = y + cardHeight + gap;
  }
  return tops;
}
