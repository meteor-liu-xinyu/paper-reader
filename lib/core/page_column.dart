import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:pdfrx/pdfrx.dart';

/// 正文列在页面里的位置与宽度，全部用页宽的比例表示，与缩放无关。
///
/// 手机屏宽度只有 A4 纸宽的三分之一左右，整页铺上去字号必然小到读不了。
/// 真正能放大的做法不是"放大页面"，而是把页边距裁掉、把双栏论文按单栏
/// 铺满屏宽——所以要先从文本层里量出"正文那一列"有多宽、从哪开始。
class TextColumn {
  const TextColumn({required this.widthRatio, required this.leftRatio});

  /// 正文列宽 / 页宽，取值 (0, 1]。
  final double widthRatio;

  /// 正文列左边缘 / 页宽，取值 [0, 1)。
  final double leftRatio;

  /// 按页宽换算的列宽系数；无法检测时退化为一整页。
  static const TextColumn fullPage = TextColumn(widthRatio: 1, leftRatio: 0);

  @override
  String toString() => 'TextColumn(width: ${widthRatio.toStringAsFixed(3)}, '
      'left: ${leftRatio.toStringAsFixed(3)})';
}

/// 从一页的字符矩形推断正文列。
///
/// 步骤：
/// 1. 按基线把字符聚成行——同一基线上横向隔着栏间距的字符要另起一行，
///    否则双栏论文的左右两栏会被拼成一整行，看上去成了单栏；
/// 2. 丢掉字符过少的行（页码、图注编号）；
/// 3. 对行宽做直方图取主峰：单栏论文是整段正文宽，双栏论文是单栏宽，
///    因为两栏的行数加起来仍构成同一个峰，而跨栏标题只有寥寥几行；
/// 4. 列左缘取主峰各行左边缘的低分位，双栏时落在左栏上。
///
/// 返回 null 表示这一页没有可用文本层（扫描件），调用方应退回整页宽度。
TextColumn? detectTextColumn(List<PdfRect> charRects, Size pageSize) {
  final pageWidth = pageSize.width;
  if (pageWidth <= 0 || pageSize.height <= 0) return null;

  // 先按基线、再按横坐标排序，随后顺序扫描即可聚合，避免平方级比较。
  final sorted = charRects
      .where((rect) => rect.isNotEmpty && rect.width > 0 && rect.height > 0)
      .toList()
    ..sort((a, b) {
      final byY = (b.top + b.bottom).compareTo(a.top + a.bottom);
      if (byY != 0) return byY;
      return a.left.compareTo(b.left);
    });
  if (sorted.length < 60) return null;

  final rows = <_TextRow>[];
  for (final rect in sorted) {
    final last = rows.isEmpty ? null : rows.last;
    final centerY = (rect.top + rect.bottom) / 2;
    // 同一行内字距只有几个 pt；栏间距通常是一个半行高以上，据此断行。
    final sameRow = last != null &&
        (centerY - last.centerY).abs() <=
            math.max(last.height, rect.height) * 0.6 &&
        rect.left <= last.right + last.height * 1.2;
    if (sameRow) {
      last.add(rect.left, rect.right, rect.top, rect.bottom);
    } else {
      rows.add(_TextRow(rect.left, rect.right, rect.top, rect.bottom));
    }
  }
  if (rows.length < 3) return null;

  // 正文字号下的行至少有几个字符；太短的行代表不了列宽。
  final lines = rows
      .where((row) => row.chars >= 6 && row.width / pageWidth >= 0.12)
      .toList();
  if (lines.length < 3) return null;

  // 直方图找主峰。桶宽 0.02 页宽，约一个字符的抖动范围。
  const bucket = 0.02;
  final histogram = <int, int>{};
  for (final line in lines) {
    final index = (line.width / pageWidth / bucket).floor();
    histogram[index] = (histogram[index] ?? 0) + 1;
  }
  int? peakIndex;
  var peakScore = 0;
  for (final entry in histogram.entries) {
    // 相邻桶合并计分：同一列的宽度会因标点、缩进抖到相邻桶里。
    final score = (histogram[entry.key - 1] ?? 0) +
        entry.value * 2 +
        (histogram[entry.key + 1] ?? 0);
    // 同分时取更宽的那个：宁可整栏铺满，也不要停在窄栏上放大过头。
    if (score > peakScore ||
        (score == peakScore && peakIndex != null && entry.key > peakIndex)) {
      peakScore = score;
      peakIndex = entry.key;
    }
  }
  if (peakIndex == null) return null;

  final peakStart = peakIndex * bucket;
  final peakLines = lines.where((line) {
    final ratio = line.width / pageWidth;
    return ratio >= peakStart && ratio < peakStart + bucket * 2;
  }).toList();
  if (peakLines.isEmpty) return null;

  final widths = peakLines.map((line) => line.width / pageWidth).toList()
    ..sort();
  final widthRatio = widths[widths.length ~/ 2].clamp(0.28, 1.0);

  final lefts = peakLines.map((line) => line.left / pageWidth).toList()..sort();
  // 低分位：双栏时左栏的行约一半，15% 分位稳落在左栏左边缘上。
  final leftRatio =
      lefts[(lefts.length * 0.15).floor().clamp(0, lefts.length - 1)];

  return TextColumn(
    widthRatio: widthRatio,
    leftRatio: leftRatio.clamp(0.0, 0.6),
  );
}

/// 一行文本的并集矩形。字符逐个合进来，避免依赖 fragment 的切分方式。
class _TextRow {
  _TextRow(this.left, this.right, this.top, this.bottom) : chars = 1;

  double left;
  double right;
  double top;
  double bottom;
  int chars;

  void add(double l, double r, double t, double b) {
    if (l < left) left = l;
    if (r > right) right = r;
    if (t > top) top = t;
    if (b < bottom) bottom = b;
    chars++;
  }

  double get width => right - left;
  double get height => top - bottom;
  double get centerY => (top + bottom) / 2;
}
