import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/device_name.dart';
import 'providers.dart';
import 'ui/home_shell.dart';

class PaperReaderApp extends ConsumerStatefulWidget {
  const PaperReaderApp({super.key});

  @override
  ConsumerState<PaperReaderApp> createState() => _PaperReaderAppState();
}

class _PaperReaderAppState extends ConsumerState<PaperReaderApp> {
  @override
  void initState() {
    super.initState();
    // 首帧之后再碰库：启动路径上多一次等待，就是一次白屏。
    WidgetsBinding.instance.addPostFrameCallback((_) => _adoptDeviceName());
  }

  /// 首次启动把出厂称呼「我」换成设备名。
  ///
  /// 两台设备都叫「我」时，组里会出现两个「我」，谁也分不清谁。只在本机
  /// 身份行还叫默认值时生效，改过名的不会被覆盖。
  Future<void> _adoptDeviceName() async {
    try {
      final db = ref.read(databaseProvider);
      final name = await resolveDeviceName();
      if (await db.adoptDeviceDisplayName(name) && mounted) {
        ref.read(dbRevisionProvider.notifier).bump();
      }
    } catch (_) {
      // 取名失败不该影响启动，界面继续用默认称呼。
    }
  }

  @override
  Widget build(BuildContext context) {
    // 常驻监听：一旦加入过局域网小组，协作会话就随应用存活，
    // 与用户当前停留在哪个页面无关。
    ref.watch(collabSessionProvider);
    return MaterialApp(
      title: 'Paper Reader',
      debugShowCheckedModeBanner: false,
      theme: _buildTheme(Brightness.light),
      darkTheme: _buildTheme(Brightness.dark),
      themeMode: ThemeMode.system,
      home: const HomeShell(),
    );
  }

  ThemeData _buildTheme(Brightness brightness) {
    final scheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF3E6B89),
      brightness: brightness,
    );
    // 中文字体回退：Flutter 默认 Roboto 没有 CJK 字形，直接落到系统兜底时，
    // Windows 上可能选中楷体/宋体一类非 UI 字体（按钮文字发斜、发细）。
    // 显式指定各平台常用的无衬线中文字体，保证中英文观感一致。
    String? fontFamily;
    var fontFallback = const <String>[];
    switch (defaultTargetPlatform) {
      case TargetPlatform.windows:
        fontFamily = 'Segoe UI';
        fontFallback = const [
          'Microsoft YaHei UI',
          'Microsoft YaHei',
          'Segoe UI',
          'SimHei',
        ];
        break;
      case TargetPlatform.android:
        fontFallback = const [
          'Noto Sans CJK SC',
          'Noto Sans SC',
          'Noto Sans CJK',
        ];
        break;
      case TargetPlatform.iOS:
      case TargetPlatform.macOS:
        fontFallback = const ['PingFang SC', 'Hiragino Sans GB', 'Heiti SC'];
        break;
      case TargetPlatform.linux:
        fontFallback = const [
          'Noto Sans CJK SC',
          'Noto Sans SC',
          'WenQuanYi Micro Hei',
        ];
        break;
      case TargetPlatform.fuchsia:
        break;
    }
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      fontFamily: fontFamily,
      fontFamilyFallback: fontFallback,
      visualDensity: VisualDensity.standard,
      appBarTheme: AppBarTheme(
        centerTitle: false,
        scrolledUnderElevation: 0.5,
        backgroundColor: scheme.surface,
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: scheme.outlineVariant, width: 0.6),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
      ),
      listTileTheme: const ListTileThemeData(
        dense: false,
        contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      ),
    );
  }
}
