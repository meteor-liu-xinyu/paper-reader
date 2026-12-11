import 'dart:ui' show Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/core/page_column.dart';
import 'package:pdfrx/pdfrx.dart';

/// 用字符矩形拼出若干行文本，行宽与行数可控。
List<PdfRect> buildLines(
  List<({double left, double right})> lines, {
  double charsPerLine = 40,
  double lineHeight = 12,
}) {
  final rects = <PdfRect>[];
  // PDF 坐标 y 轴向上：越往下 top 越小。
  var top = 800.0;
  for (final line in lines) {
    final charWidth = (line.right - line.left) / charsPerLine;
    for (var i = 0; i < charsPerLine; i++) {
      final left = line.left + i * charWidth;
      rects.add(PdfRect(left, top, left + charWidth, top - lineHeight));
    }
    top -= lineHeight * 1.6;
  }
  return rects;
}

/// 一行里可以有多段（左右两栏同一基线），段间留出栏间距。
List<PdfRect> buildSegmentRow(
  List<({double left, double right})> segments,
  double top, {
  double charsPerLine = 40,
  double lineHeight = 12,
}) {
  final rects = <PdfRect>[];
  for (final seg in segments) {
    final charWidth = (seg.right - seg.left) / charsPerLine;
    for (var i = 0; i < charsPerLine; i++) {
      final left = seg.left + i * charWidth;
      rects.add(PdfRect(left, top, left + charWidth, top - lineHeight));
    }
  }
  return rects;
}

void main() {
  // A4：595 x 842 pt
  const pageSize = Size(595, 842);

  test('单栏论文：取正文区宽度，忽略页边距', () {
    final rects = buildLines(
      List.generate(20, (_) => (left: 85.0, right: 510.0)),
    );
    final column = detectTextColumn(rects, pageSize);
    expect(column, isNotNull);
    expect(column!.widthRatio, closeTo(425 / 595, 0.02));
    expect(column.leftRatio, closeTo(85 / 595, 0.02));
  });

  test('双栏论文：主峰落在单栏宽度上，列左缘对齐左栏', () {
    final rects = buildLines([
      for (var i = 0; i < 16; i++) (left: 85.0, right: 285.0),
      for (var i = 0; i < 16; i++) (left: 310.0, right: 510.0),
    ]);
    final column = detectTextColumn(rects, pageSize);
    expect(column, isNotNull);
    // 一栏 200pt，约 0.34 页宽
    expect(column!.widthRatio, closeTo(200 / 595, 0.03));
    expect(column.leftRatio, closeTo(85 / 595, 0.03));
  });

  test('同一基线上的左右两栏不会被拼成一整行', () {
    // 真实双栏排版里两栏共用基线，行宽统计必须先把它们断开。
    final rects = <PdfRect>[];
    var top = 800.0;
    for (var i = 0; i < 16; i++) {
      rects.addAll(buildSegmentRow(
        [(left: 85.0, right: 285.0), (left: 310.0, right: 510.0)],
        top,
      ));
      top -= 19.2;
    }
    final column = detectTextColumn(rects, pageSize);
    expect(column, isNotNull);
    expect(column!.widthRatio, closeTo(200 / 595, 0.03));
    expect(column.leftRatio, closeTo(85 / 595, 0.03));
  });

  test('跨栏标题只有几行，不改变双栏主峰', () {
    final rects = buildSegmentRow([(left: 85.0, right: 510.0)], 800);
    var top = 780.8;
    for (var i = 0; i < 16; i++) {
      rects.addAll(buildSegmentRow(
        [(left: 85.0, right: 285.0), (left: 310.0, right: 510.0)],
        top,
      ));
      top -= 19.2;
    }
    final column = detectTextColumn(rects, pageSize);
    expect(column, isNotNull);
    expect(column!.widthRatio, closeTo(200 / 595, 0.03));
  });

  test('段落末行短于正文宽度，不改变主峰', () {
    final rects = buildLines([
      for (var i = 0; i < 10; i++) (left: 85.0, right: 510.0),
      for (var i = 0; i < 3; i++) (left: 85.0, right: 300.0),
    ]);
    final column = detectTextColumn(rects, pageSize);
    expect(column, isNotNull);
    expect(column!.widthRatio, closeTo(425 / 595, 0.03));
  });

  test('页码等超短行被忽略', () {
    final rects = buildLines([
      for (var i = 0; i < 12; i++) (left: 85.0, right: 510.0),
      (left: 290.0, right: 305.0),
      (left: 290.0, right: 305.0),
    ]);
    final column = detectTextColumn(rects, pageSize);
    expect(column, isNotNull);
    expect(column!.widthRatio, closeTo(425 / 595, 0.02));
  });

  test('扫描件没有文本层时返回 null', () {
    expect(detectTextColumn(const [], pageSize), isNull);
    expect(
      detectTextColumn(
        buildLines(List.generate(2, (_) => (left: 85.0, right: 510.0))),
        pageSize,
      ),
      isNull,
    );
  });

  test('列宽被限制在可用范围内，不会因为窄栏放大过度', () {
    // 0.15 页宽（约 90pt）的窄栏：能通过"够长"的过滤，但不应把倍率顶到天上。
    final rects = buildLines([
      for (var i = 0; i < 20; i++) (left: 100.0, right: 190.0),
    ]);
    final column = detectTextColumn(rects, pageSize);
    expect(column, isNotNull);
    expect(column!.widthRatio, 0.28);
    expect(column.leftRatio, closeTo(100 / 595, 0.02));
  });
}
