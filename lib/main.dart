import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pdfrx/pdfrx.dart';

import 'app.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // 在 widget 树之外直接使用 PdfDocument API 时需要显式初始化引擎。
  pdfrxFlutterInitialize();
  runApp(const ProviderScope(child: PaperReaderApp()));
}
