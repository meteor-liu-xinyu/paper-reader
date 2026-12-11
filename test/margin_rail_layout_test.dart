import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/core/margin_rail_layout.dart';

void main() {
  // 一批固定的版面参数：屏幕 800 高、顶栏让 60、底栏让 80、卡片 54、间距 6。
  const height = 800.0;
  const top = 60.0;
  const bottom = 80.0;
  const card = 54.0;
  // 可用区间的卡片顶端上限。
  const high = height - bottom - card; // 666

  List<double> layout(List<double> ideals) => layoutRailTops(
        ideals,
        height: height,
        topInset: top,
        bottomInset: bottom,
        cardHeight: card,
      );

  test('不重叠时保持理想位置', () {
    expect(layout([100, 300, 500]), [100, 300, 500]);
  });

  test('相邻太近时下推，间距等于卡片高 + gap', () {
    final tops = layout([100, 110, 120]);
    expect(tops[0], 100);
    expect(tops[1], 100 + card + 6);
    expect(tops[2], 100 + (card + 6) * 2);
  });

  test('低于顶栏的批注被抬到顶栏之下', () {
    final tops = layout([10, 12]);
    expect(tops[0], top);
    expect(tops[1], top + card + 6);
  });

  test('靠下的批注被夹到可用范围内，不压到底栏', () {
    final tops = layout([100, 200, 500, 660, 780]);
    // 660 本身在上限内，原样保留；780 越界，且已排不下，被丢弃。
    expect(tops[3], 660);
    expect(tops[3], lessThanOrEqualTo(high));
    expect(tops[4].isNegative, isTrue);
  });

  test('一屏装不下时按阅读顺序保留靠上的，尾部丢弃', () {
    final ideals = [for (var i = 0; i < 14; i++) 100.0 + i * 40];
    final tops = layout(ideals);
    expect(tops.length, ideals.length);
    final kept = tops.where((t) => !t.isNegative).toList();
    expect(kept.length, lessThan(ideals.length));
    // 保留的必须是前面连续的一段，不能中间挖空。
    expect(tops.take(kept.length).every((t) => !t.isNegative), isTrue);
    expect(tops.skip(kept.length).every((t) => t.isNegative), isTrue);
    // 且最后一条保留的没有越界。
    expect(kept.last, lessThanOrEqualTo(high));
  });

  test('间距永远不小于卡片高 + gap', () {
    final tops = layout([100, 101, 102, 103, 104, 105]);
    for (var i = 1; i < tops.length; i++) {
      if (tops[i].isNegative) break;
      expect(tops[i] - tops[i - 1], greaterThanOrEqualTo(card + 6 - 0.001));
    }
  });

  test('空列表返回空', () {
    expect(layout(const []), isEmpty);
  });

  test('可用高度比一张卡片还小时，第一条仍落在顶栏之下，其余丢弃', () {
    final tops = layoutRailTops(
      [100, 200],
      height: 100,
      topInset: 10,
      bottomInset: 10,
      cardHeight: 54,
    );
    expect(tops[0], inInclusiveRange(10, 36));
    expect(tops[1].isNegative, isTrue);
  });

  test('理想位置完全相同也不重叠', () {
    final tops = layout([300, 300, 300]);
    expect(tops[1] - tops[0], greaterThanOrEqualTo(card + 6 - 0.001));
    expect(tops[2] - tops[1], greaterThanOrEqualTo(card + 6 - 0.001));
  });
}
