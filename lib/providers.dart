import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'data/collab_queries.dart';
import 'data/database.dart';
import 'data/file_store.dart';
import 'data/library_queries.dart';
import 'data/local_identity.dart';
import 'data/models.dart';
import 'data/mutations.dart';
import 'data/settings_store.dart';
import 'import/pdf_import_service.dart';
import 'sync/collab_link.dart';
import 'sync/group_host.dart';
import 'sync/group_peer.dart';

final databaseProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase();
  ref.onDispose(db.close);
  return db;
});

final fileStoreProvider = FutureProvider<FileStore>((ref) => FileStore.open());

final pdfImportServiceProvider = FutureProvider<PdfImportService>((ref) async {
  final db = ref.watch(databaseProvider);
  final store = await ref.watch(fileStoreProvider.future);
  return PdfImportService(db: db, store: store);
});

final settingsStoreProvider = Provider<SettingsStore>((ref) => SettingsStore());

final settingsProvider =
    AsyncNotifierProvider<SettingsNotifier, AppSettings>(SettingsNotifier.new);

class SettingsNotifier extends AsyncNotifier<AppSettings> {
  @override
  Future<AppSettings> build() async {
    ref.keepAlive();
    return ref.watch(settingsStoreProvider).load();
  }

  Future<void> save(AppSettings settings) async {
    await ref.read(settingsStoreProvider).save(settings);
    state = AsyncData(settings);
  }
}

/// 写操作后自增，用于让 FutureProvider 重新取数。
final dbRevisionProvider =
    NotifierProvider<RevisionNotifier, int>(RevisionNotifier.new);

class RevisionNotifier extends Notifier<int> {
  @override
  int build() {
    ref.keepAlive();
    return 0;
  }

  void bump() => state = state + 1;
}

/// 底部导航当前页。
final homeTabProvider = NotifierProvider<HomeTabNotifier, int>(HomeTabNotifier.new);

class HomeTabNotifier extends Notifier<int> {
  @override
  int build() {
    ref.keepAlive();
    return 0;
  }

  void select(int index) => state = index;
}

final itemQueryProvider =
    NotifierProvider<ItemQueryNotifier, ItemQuery>(ItemQueryNotifier.new);

class ItemQueryNotifier extends Notifier<ItemQuery> {
  @override
  ItemQuery build() {
    ref.keepAlive();
    return const ItemQuery();
  }

  void setQuery(ItemQuery q) => state = q;

  void search(String text) => state = state.copyWith(search: text);

  void setStatus(String? status) {
    state = status == null
        ? state.copyWith(clearReadingStatus: true, search: state.search)
        : state.copyWith(readingStatus: status);
  }

  void setMetadataStatus(String? status) {
    state = status == null
        ? state.copyWith(clearMetadataStatus: true)
        : state.copyWith(metadataStatus: status);
  }

  void selectCollection(int? id) {
    state = id == null
        ? state.copyWith(clearCollection: true)
        : state.copyWith(collectionId: id);
  }

  void selectTag(int? id) {
    state = id == null ? state.copyWith(clearTag: true) : state.copyWith(tagId: id);
  }

  void selectAuthor(int? id) {
    state =
        id == null ? state.copyWith(clearAuthor: true) : state.copyWith(authorId: id);
  }

  void setSort(ItemSort sort) => state = state.copyWith(sort: sort);

  void clearFacets() {
    state = ItemQuery(search: state.search, sort: state.sort);
  }
}

final itemListProvider = StreamProvider<List<ItemSummary>>((ref) {
  final db = ref.watch(databaseProvider);
  final query = ref.watch(itemQueryProvider);
  return db.watchItemSummaries(query, userId: ref.watch(currentUserIdProvider));
});

final trashProvider = StreamProvider<List<ItemSummary>>((ref) {
  ref.watch(dbRevisionProvider);
  return ref.watch(databaseProvider).watchTrash();
});

final recentReadingProvider = StreamProvider<List<ItemSummary>>((ref) {
  ref.watch(dbRevisionProvider);
  return ref
      .watch(databaseProvider)
      .watchRecentReading(userId: ref.watch(currentUserIdProvider));
});

final collectionTreeProvider = StreamProvider<List<CollectionNode>>((ref) {
  ref.watch(dbRevisionProvider);
  return ref.watch(databaseProvider).watchCollectionTree();
});

final tagsProvider = StreamProvider<List<TagWithCount>>((ref) {
  ref.watch(dbRevisionProvider);
  return ref.watch(databaseProvider).watchTagsWithCount();
});

final authorsProvider = StreamProvider<List<AuthorWithCount>>((ref) {
  ref.watch(dbRevisionProvider);
  return ref.watch(databaseProvider).watchAuthorsWithCount();
});

final storageBytesProvider = StreamProvider<int>((ref) {
  ref.watch(dbRevisionProvider);
  return ref.watch(databaseProvider).watchStorageBytes();
});

final orphanCountProvider = StreamProvider<int>((ref) {
  ref.watch(dbRevisionProvider);
  return ref.watch(databaseProvider).watchOrphanAttachmentCount();
});

final importRunsProvider = StreamProvider((ref) {
  ref.watch(dbRevisionProvider);
  return ref.watch(databaseProvider).watchImportRuns();
});

final itemDetailProvider =
    FutureProvider.family<ItemDetail?, int>((ref, id) async {
  ref.watch(dbRevisionProvider);
  return ref
      .watch(databaseProvider)
      .loadItemDetail(id, userId: ref.watch(currentUserIdProvider));
});

/// 条目详情页协作面板：与我在同组共读此论文的人的进度。
final coReadersProvider =
    FutureProvider.family<List<ReaderProgressView>, int>((ref, itemId) {
  ref.watch(dbRevisionProvider);
  return ref
      .watch(databaseProvider)
      .loadCoReaders(itemId, userId: ref.watch(currentUserIdProvider));
});

final itemCountProvider = FutureProvider<int>((ref) async {
  ref.watch(dbRevisionProvider);
  return ref.watch(databaseProvider).countAll();
});

final selfCheckProvider = FutureProvider<DatabaseSelfCheck>((ref) async {
  return ref.watch(databaseProvider).selfCheck();
});

/// 某附件的标注线程流。写作后 Drift 的表监听自动推新，无需手动 bump。
/// key 为 (attachmentId, userId)——可见性判定与"我的"标记都取决于当前身份。
final annotationsProvider = StreamProvider.family<List<AnnotationView>,
    ({int attachmentId, int userId})>((ref, key) {
  return ref
      .watch(databaseProvider)
      .watchAnnotations(key.attachmentId, userId: key.userId);
});

/// 当前用户身份：设置页持久化，所有协作查询以此为轴。
/// 本机身份 id。单机恒为 1；首次跨设备同步发生身份冲突时会被迁移，
/// 由 `SyncClient` 写回设置。数据层仍按 userId 参数化。
final currentUserIdProvider = Provider<int>((ref) {
  return ref.watch(settingsProvider).value?.localUserId ?? kLocalUserId;
});

/// 本机身份的显示名（默认就是设备名，如「Pixel 7」）。
///
/// 从库里读而不是从常量取：加入小组后本机称呼以主机登记的那份为准，
/// 改名、清库也得跟着变。`dbRevision` 变化时重新取。
final localIdentityNameProvider = FutureProvider<String>((ref) async {
  ref.watch(dbRevisionProvider);
  final id = ref.watch(currentUserIdProvider);
  final name = await ref.watch(databaseProvider).displayNameOfUser(id);
  return (name == null || name.isEmpty) ? kLocalUserName : name;
});

/// 当前参与的局域网小组。为空表示只在单机使用。
final collabLinkProvider = Provider<CollabLink?>((ref) {
  return ref.watch(settingsProvider).value?.collab;
});

final collabPeerProvider = FutureProvider<GroupPeer>((ref) async {
  return GroupPeer(
    db: ref.watch(databaseProvider),
    store: await ref.watch(fileStoreProvider.future),
    localUserId: ref.watch(currentUserIdProvider),
  );
});

/// 成员侧的协作会话状态。
///
/// 同样放在应用级：加入小组之后，"我写的东西会出现在别人那里"应当和
/// 打开哪个页面无关。若只在小组页轮询，用户进阅读器写的标注要等回到
/// 小组页才推出去——那还是同步，不是协作。
class CollabSessionState {
  const CollabSessionState({
    this.busy = false,
    this.lastOkAt,
    this.failures = 0,
    this.error,
  });

  final bool busy;
  final DateTime? lastOkAt;
  final int failures;
  final String? error;

  bool get connected => failures == 0 && lastOkAt != null;
}

final collabSessionProvider =
    NotifierProvider<CollabSessionNotifier, CollabSessionState>(
        CollabSessionNotifier.new);

class CollabSessionNotifier extends Notifier<CollabSessionState> {
  Timer? _timer;
  bool _busy = false;
  bool _background = false;

  @override
  CollabSessionState build() {
    final link = ref.watch(collabLinkProvider);
    _timer?.cancel();
    _timer = null;
    if (link == null) return const CollabSessionState();
    // 切到后台就停止轮询：手机在锁屏/后台还每 3 秒拉一次全量快照，
    // 电量和流量都不划算，回到前台立刻补一轮。
    final lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        final background = state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden ||
            state == AppLifecycleState.inactive;
        if (background == _background) return;
        _background = background;
        if (!background) scheduleMicrotask(_tick);
      },
    );
    ref.onDispose(lifecycle.dispose);
    // 进入协作先跑一轮，之后按固定节奏保持；没有"同步"这个用户动作。
    scheduleMicrotask(_tick);
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => _tick());
    ref.onDispose(() => _timer?.cancel());
    return const CollabSessionState();
  }

  Future<void> refresh() => _tick();

  Future<void> _tick() async {
    final link = ref.read(collabLinkProvider);
    if (link == null || _busy || _background) return;
    _busy = true;
    final before = state;
    state = CollabSessionState(
      busy: true,
      lastOkAt: before.lastOkAt,
      failures: before.failures,
      error: before.error,
    );
    try {
      final peer = await ref.read(collabPeerProvider.future);
      await peer.roundTrip(link);
      state = CollabSessionState(lastOkAt: DateTime.now());
    } on CollabException catch (e) {
      // 401 不是网络抖动：组已解散，或我被移出了。继续重试没有意义，
      // 清掉绑定让组回到"离线可见"的状态。
      if (e.statusCode == 401) {
        await _end();
        return;
      }
      state = CollabSessionState(
        lastOkAt: state.lastOkAt,
        failures: state.failures + 1,
        error: e.message,
      );
    } catch (e) {
      state = CollabSessionState(
        lastOkAt: state.lastOkAt,
        failures: state.failures + 1,
        error: '$e',
      );
    } finally {
      _busy = false;
    }
  }

  Future<void> _end() async {
    final settings = ref.read(settingsProvider).value;
    if (settings?.collab == null) return;
    await ref
        .read(settingsProvider.notifier)
        .save(settings!.copyWith(clearCollab: true));
  }
}

/// 协作主机状态。放在应用级而不是页面级：组主切到阅读页时，
/// 其他人的协作不该跟着断。
class GroupHostState {
  const GroupHostState({
    this.starting = false,
    this.running = false,
    this.ip,
    this.error,
  });

  final bool starting;
  final bool running;
  final String? ip;
  final String? error;

  String? get url => running && ip != null ? 'http://$ip:8787' : null;

  /// AVD 的 NAT 地址段（10.0.2.x）。这个地址只在模拟器内部有意义，
  /// 宿主机和同一 Wi-Fi 的其他设备都到不了，界面上要说清楚。
  bool get natOnly => ip != null && ip!.startsWith('10.0.2.');
}

final groupHostProvider =
    NotifierProvider<GroupHostNotifier, GroupHostState>(GroupHostNotifier.new);

class GroupHostNotifier extends Notifier<GroupHostState> {
  GroupHost? _host;

  @override
  GroupHostState build() {
    ref.keepAlive();
    ref.onDispose(() => _host?.stop());
    return const GroupHostState();
  }

  Future<void> start() async {
    if (state.running || state.starting) return;
    state = const GroupHostState(starting: true);
    try {
      final host = GroupHost(
        db: ref.read(databaseProvider),
        store: await ref.read(fileStoreProvider.future),
      );
      await host.start();
      _host = host;
      state = GroupHostState(
        running: true,
        ip: await GroupHost.localIpv4(),
      );
    } catch (e) {
      await _host?.stop();
      _host = null;
      state = GroupHostState(error: _hostError(e));
    }
  }

  Future<void> stop() async {
    await _host?.stop();
    _host = null;
    state = const GroupHostState();
  }

  static String _hostError(Object e) {
    final text = '$e';
    if (text.contains('SocketException') || text.contains('bind')) {
      return '端口 8787 被占用，或系统不允许监听';
    }
    return text;
  }
}

final myGroupsProvider = StreamProvider<List<GroupSummary>>((ref) {
  ref.watch(dbRevisionProvider);
  return ref
      .watch(databaseProvider)
      .watchMyGroups(userId: ref.watch(currentUserIdProvider));
});

final groupMembersProvider =
    StreamProvider.family<List<GroupMemberView>, int>((ref, groupId) {
  return ref.watch(databaseProvider).watchGroupMembers(groupId);
});

final groupItemsProvider =
    StreamProvider.family<List<ItemSummary>, int>((ref, groupId) {
  ref.watch(dbRevisionProvider);
  return ref.watch(databaseProvider).watchGroupItems(groupId);
});

final groupActivityProvider =
    StreamProvider.family<List<ActivityView>, int>((ref, groupId) {
  return ref.watch(databaseProvider).watchGroupActivity(groupId);
});

/// 组内讨论流。与论文无关，组里没有条目也有内容。
final groupPostsProvider =
    StreamProvider.family<List<GroupPostView>, int>((ref, groupId) {
  ref.watch(dbRevisionProvider);
  return ref.watch(databaseProvider).watchGroupPosts(groupId);
});

final activityFeedProvider = StreamProvider<List<ActivityView>>((ref) {
  ref.watch(dbRevisionProvider);
  return ref
      .watch(databaseProvider)
      .watchActivityFeed(userId: ref.watch(currentUserIdProvider));
});
