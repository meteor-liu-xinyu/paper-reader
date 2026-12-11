import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../sync/collab_link.dart';

/// 应用设置。只放"需要跨启动保留"的少量偏好；
/// 敏感信息不入库、不落明文（系统安全存储：Android Keystore / iOS Keychain）。
class AppSettings {
  const AppSettings({
    this.mailto = '',
    this.readerInverted = false,
    this.readerMarginRail = true,
    this.importFetchPdf = true,
    this.localUserId = 1,
    this.collab,
  });

  /// CrossRef polite pool 标识，建议填真实邮箱；也是 Unpaywall 查开放获取全文的前提。
  final String mailto;

  /// 阅读器夜间模式：对渲染结果做反色，只影响阅读页，不改变应用主题。
  final bool readerInverted;

  /// 阅读器右侧常驻页边批注条。
  ///
  /// 开：当前文档有批注时，右侧让出一条窄栏，批注按正文行高贴着排；
  /// 关：整页铺满屏幕，批注仍可点高亮弹出。默认开——批注写了看不见，
  /// 等于没写。
  final bool readerMarginRail;

  /// 在线导入时顺带下载开放获取全文。关掉则只入库元数据。
  final bool importFetchPdf;

  /// 本机身份在 `users` 表里的 id。
  ///
  /// 单机时恒为 1；首次与另一台设备同步、且双方都占用 id = 1 时，
  /// 本机会被迁移到新的 id，这里随之更新。没有多身份切换 UI——
  /// 它只记录"我是谁"，不是"我想以谁的身份操作"。
  final int localUserId;

  /// 当前参与的局域网小组。为空表示只在单机使用。
  final CollabLink? collab;

  AppSettings copyWith({
    String? mailto,
    bool? readerInverted,
    bool? readerMarginRail,
    bool? importFetchPdf,
    int? localUserId,
    CollabLink? collab,
    bool clearCollab = false,
  }) {
    return AppSettings(
      mailto: mailto ?? this.mailto,
      readerInverted: readerInverted ?? this.readerInverted,
      readerMarginRail: readerMarginRail ?? this.readerMarginRail,
      importFetchPdf: importFetchPdf ?? this.importFetchPdf,
      localUserId: localUserId ?? this.localUserId,
      collab: clearCollab ? null : (collab ?? this.collab),
    );
  }
}

class SettingsStore {
  SettingsStore([FlutterSecureStorage? storage])
      : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  static const _kMailto = 'crossref_mailto';
  static const _kReaderInverted = 'reader_inverted';
  static const _kReaderMarginRail = 'reader_margin_rail';
  static const _kImportFetchPdf = 'import_fetch_pdf';
  static const _kLocalUserId = 'local_user_id';
  static const _kCollab = 'collab_link';

  Future<AppSettings> load() async {
    try {
      return AppSettings(
        mailto: await _storage.read(key: _kMailto) ?? '',
        readerInverted: await _storage.read(key: _kReaderInverted) == 'true',
        // 新键默认 true：页边批注条默认就开，否则批注等于只有色块。
        readerMarginRail:
            (await _storage.read(key: _kReaderMarginRail) ?? 'true') == 'true',
        // 新键默认 true：在线导入默认连全文一起抓。
        importFetchPdf:
            (await _storage.read(key: _kImportFetchPdf) ?? 'true') == 'true',
        localUserId:
            int.tryParse(await _storage.read(key: _kLocalUserId) ?? '') ?? 1,
        collab: CollabLink.fromJson(await _storage.read(key: _kCollab)),
      );
    } catch (_) {
      // 安全存储在个别桌面环境不可用；降级为默认值，不阻塞启动。
      return const AppSettings();
    }
  }

  Future<void> save(AppSettings settings) async {
    await _storage.write(key: _kMailto, value: settings.mailto);
    await _storage.write(
        key: _kReaderInverted, value: settings.readerInverted.toString());
    await _storage.write(
        key: _kReaderMarginRail, value: settings.readerMarginRail.toString());
    await _storage.write(
        key: _kImportFetchPdf, value: settings.importFetchPdf.toString());
    await _storage.write(
        key: _kLocalUserId, value: settings.localUserId.toString());
    final collab = settings.collab;
    if (collab == null) {
      await _storage.delete(key: _kCollab);
    } else {
      await _storage.write(key: _kCollab, value: jsonEncode(collab.toJson()));
    }
  }
}
