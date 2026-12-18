import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' hide Dialog;
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/kapi_device_manage_dialogs.dart';
import 'package:flutter_hbb/common/widgets/kapi_takeover_ui.dart';
import 'package:flutter_hbb/common/widgets/peer_card.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/models/ab_model.dart';
import 'package:flutter_hbb/models/kapi_account_trust.dart';
import 'package:flutter_hbb/models/kapi_active_session_service.dart';
import 'package:flutter_hbb/models/kapi_peer_thumbnail_store.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

enum KapiPeerTabKind { myDevices, shared, recent, lan }

enum KapiPeerCardAction {
  copyId,
  connect,
  fileTransfer,
  shareDevice,
  moveUp,
  moveDown,
  addToMyDevices,
  rename,
  forgetPassword,
  unbindDevice,
  remove,
}

const String kOptionKapiDesktopPeerOrderPrefix = 'kapi-desktop-peer-order-';

/// Returns `true` when a peer from a shared addressbook or team group should be
/// excluded from the desktop "Shared Devices" (`共享设备`) list because it already
/// belongs to the current user (`我的设备`, local self device, `ownedByMe`, or
/// matching `peerLoginName == currentUserName`), preventing duplicate rows across
/// `我的设备` and `共享设备` (matching mobile).
bool shouldExcludeFromKapiSharedTab({
  required String peerId,
  required bool ownedByMe,
  required Set<String> personalCleanIds,
  required String myCleanId,
  String peerLoginName = '',
  String currentUserName = '',
}) {
  final cleanId = trimID(peerId);
  if (cleanId.isEmpty) return true;
  if (ownedByMe) return true;
  if (myCleanId.isNotEmpty && cleanId == myCleanId) return true;
  if (personalCleanIds.contains(cleanId)) return true;
  final normalizedLogin = peerLoginName.trim();
  final normalizedUser = currentUserName.trim();
  if (normalizedLogin.isNotEmpty &&
      normalizedUser.isNotEmpty &&
      normalizedLogin == normalizedUser) {
    return true;
  }
  return false;
}

/// Collects the deduplicated peer IDs whose online status should be queried
/// (combining the active tab with any simultaneously visible sidebar lists).
Set<String> collectKapiVisibleOnlinePeerIds({
  required Iterable<KapiPeerEntry> activeEntries,
  Iterable<KapiPeerEntry> sidebarMyDevices = const <KapiPeerEntry>[],
  Iterable<KapiPeerEntry> sidebarSharedDevices = const <KapiPeerEntry>[],
}) {
  final ids = <String>{};
  void addFrom(Iterable<KapiPeerEntry> list) {
    for (final e in list) {
      final trimmed = e.peer.id.trim();
      if (trimmed.isNotEmpty) ids.add(trimmed);
    }
  }

  addFrom(activeEntries);
  addFrom(sidebarMyDevices);
  addFrom(sidebarSharedDevices);
  return ids;
}

/// Applies a user-saved custom peer ordering within each rank tier (e.g. keeping
/// self first, then regular peers) while preserving original relative order for
/// any newly added peer IDs.
List<T> applyKapiDesktopCustomPeerOrder<T>(
  List<T> items, {
  required String Function(T) idOf,
  required int Function(T) tierOf,
  required List<String> savedOrder,
}) {
  if (items.length <= 1) return List<T>.of(items);
  final orderIndex = <String, int>{};
  for (var i = 0; i < savedOrder.length; i++) {
    final clean = trimID(savedOrder[i]);
    if (clean.isNotEmpty) {
      orderIndex.putIfAbsent(clean, () => i);
    }
  }
  final indexed = items.asMap().entries.toList();
  indexed.sort((a, b) {
    final tierDiff = tierOf(a.value).compareTo(tierOf(b.value));
    if (tierDiff != 0) return tierDiff;
    final idA = trimID(idOf(a.value));
    final idB = trimID(idOf(b.value));
    final posA = orderIndex[idA];
    final posB = orderIndex[idB];
    if (posA != null && posB != null) return posA.compareTo(posB);
    if (posA != null) return -1;
    if (posB != null) return 1;
    return a.key.compareTo(b.key);
  });
  return indexed.map((e) => e.value).toList(growable: false);
}

/// Computes an updated peer ID ordering list after moving [draggedId] onto
/// [targetId] within the currently displayed [currentIds].
List<String> reorderKapiDesktopPeerIds({
  required List<String> currentIds,
  required String draggedId,
  required String targetId,
}) {
  final list = currentIds.map(trimID).where((e) => e.isNotEmpty).toList();
  final cleanDragged = trimID(draggedId);
  final cleanTarget = trimID(targetId);
  final fromIdx = list.indexOf(cleanDragged);
  final toIdx = list.indexOf(cleanTarget);
  if (fromIdx < 0 || toIdx < 0 || fromIdx == toIdx) {
    return list;
  }
  final item = list.removeAt(fromIdx);
  list.insert(toIdx, item);
  return list;
}

@immutable
class KapiPeerEntry {
  final Peer peer;
  final PeerTabIndex sourceTab;
  final String tag;
  final bool? _onlineOverride;
  final bool onlineStatusKnown;
  final bool isSelf;
  final bool canAddToMyDevices;
  final bool canShare;
  final bool canUnbind;
  final bool canRename;
  final bool canRemove;
  final bool hasSavedPassword;
  final String? sharedAbName;
  final String? sharedDefaultPassword;

  const KapiPeerEntry({
    required this.peer,
    required this.sourceTab,
    required this.tag,
    bool? online,
    this.onlineStatusKnown = true,
    this.isSelf = false,
    this.canAddToMyDevices = false,
    this.canShare = false,
    this.canUnbind = false,
    this.canRename = false,
    this.canRemove = false,
    this.hasSavedPassword = false,
    this.sharedAbName,
    this.sharedDefaultPassword,
  }) : _onlineOverride = online;

  bool get online => _onlineOverride ?? peer.online;

  bool get isProbingOnline => !online && !onlineStatusKnown;

  String get displayTitle {
    if (peer.alias.trim().isNotEmpty) return peer.alias.trim();
    if (peer.hostname.trim().isNotEmpty) return peer.hostname.trim();
    if (peer.username.trim().isNotEmpty) return peer.username.trim();
    return formatID(peer.id);
  }
}

/// Process-lifetime cache seeded during `runMainApp()` startup pre-warming so
/// [KapiDesktopPeersPanel] can render live online states on Frame 1 instead of
/// flashing Offline -> Online across the first few seconds after launch.
class KapiStartupOnlineCache {
  static final Map<String, bool> _overrides = <String, bool>{};
  static bool _hasCompletedInitialProbe = false;

  static bool get hasCompletedInitialProbe => _hasCompletedInitialProbe;

  static Map<String, bool> snapshot() => Map<String, bool>.of(_overrides);

  static bool seedFromEvent(Map<String, dynamic> evt) {
    final changed = applyKapiOnlineEvent(evt, _overrides);
    if (_overrides.isNotEmpty) {
      _hasCompletedInitialProbe = true;
    }
    return changed;
  }

  @visibleForTesting
  static void resetForTest() {
    _overrides.clear();
    _hasCompletedInitialProbe = false;
  }
}

/// Returns whether a peer's online/offline state has been resolved yet.
///
/// During the brief cold-start window before the first `callback_query_onlines`
/// response arrives, cached peers default to `peer.online == false`; treating
/// them as "probing" avoids flashing every card and hero panel through
/// "设备当前离线 / 尝试连接" -> "立即远控".
bool resolveKapiPeerOnlineStatusKnown({
  required Peer peer,
  required bool isSelf,
  required SvcStatus serviceStatus,
  required bool initialProbeResolved,
  Map<String, bool> onlineOverrides = const <String, bool>{},
}) {
  if (isSelf && serviceStatus == SvcStatus.ready) {
    return true;
  }
  final cleanId = trimID(peer.id);
  if (cleanId.isNotEmpty && onlineOverrides.containsKey(cleanId)) {
    return true;
  }
  if (onlineOverrides.containsKey(peer.id)) {
    return true;
  }
  if (peer.online) {
    return true;
  }
  return initialProbeResolved;
}

/// Parses a `callback_query_onlines` FFI payload into [onlineOverrides] keyed
/// by trimmed peer ID. Returns `true` if any peer's online state changed.
bool applyKapiOnlineEvent(
  Map<String, dynamic> evt,
  Map<String, bool> onlineOverrides,
) {
  var changed = false;
  final rawOnlines = (evt['onlines'] ?? '').toString();
  if (rawOnlines.isNotEmpty) {
    for (final rawId in rawOnlines.split(',')) {
      final id = trimID(rawId.trim());
      if (id.isNotEmpty && onlineOverrides[id] != true) {
        onlineOverrides[id] = true;
        changed = true;
      }
    }
  }
  final rawOfflines = (evt['offlines'] ?? '').toString();
  if (rawOfflines.isNotEmpty) {
    for (final rawId in rawOfflines.split(',')) {
      final id = trimID(rawId.trim());
      if (id.isNotEmpty && onlineOverrides[id] != false) {
        onlineOverrides[id] = false;
        changed = true;
      }
    }
  }
  return changed;
}

/// Resolves the displayed online state for a macOS KapiDesk peer entry.
///
/// - When [isSelf] is true and [serviceStatus] is [SvcStatus.ready], the local
///   device is immediately considered online.
/// - Otherwise, authoritative `callback_query_onlines` results in
///   [onlineOverrides] take precedence so all tabs (including non-current
///   shared address books) reflect live status regardless of whether the remote
///   peer runs RustDesk or KapiDesk.
/// - Falls back to [peer.online] before an explicit callback arrives.
bool resolveKapiPeerOnline({
  required Peer peer,
  required bool isSelf,
  required SvcStatus serviceStatus,
  Map<String, bool> onlineOverrides = const <String, bool>{},
}) {
  if (isSelf && serviceStatus == SvcStatus.ready) {
    return true;
  }
  final cleanId = trimID(peer.id);
  if (cleanId.isNotEmpty && onlineOverrides.containsKey(cleanId)) {
    return onlineOverrides[cleanId]!;
  }
  if (onlineOverrides.containsKey(peer.id)) {
    return onlineOverrides[peer.id]!;
  }
  return peer.online;
}

/// Computes the ordered list of visible segmented tabs for the KapiDesk desktop
/// device panel (Demo 3 — aligned with mobile `mobile_home_peers.dart`).
///
/// - Logged-in users see a clean 2-tab structure (`我的设备`, `共享设备`) with
///   custom drag-to-reorder persistence (zero extra `最近`/`局域网` clutter).
/// - Unlogged users (or when address books & groups are disabled) fall back to
///   `最近` and `局域网` (when discovery is enabled).
List<KapiPeerTabKind> computeKapiPeerTabs({
  required bool isLoggedIn,
  required bool discoveryEnabled,
  required bool abEnabled,
  required bool groupEnabled,
}) {
  final tabs = <KapiPeerTabKind>[];
  if (isLoggedIn) {
    if (abEnabled) tabs.add(KapiPeerTabKind.myDevices);
    if (abEnabled || groupEnabled) tabs.add(KapiPeerTabKind.shared);
    if (tabs.isNotEmpty) {
      return tabs;
    }
    tabs.add(KapiPeerTabKind.recent);
    if (discoveryEnabled) {
      tabs.add(KapiPeerTabKind.lan);
    }
    return tabs;
  }
  tabs.add(KapiPeerTabKind.recent);
  if (discoveryEnabled) tabs.add(KapiPeerTabKind.lan);
  return tabs;
}

/// Stably partitions [items] into buckets ordered by ascending integer [rank],
/// preserving original relative order within each bucket even for > 32 items.
@visibleForTesting
List<T> stablePinKapiPeers<T>(Iterable<T> items, int Function(T) rank) {
  final buckets = <int, List<T>>{};
  for (final item in items) {
    (buckets[rank(item)] ??= <T>[]).add(item);
  }
  final keys = buckets.keys.toList()..sort();
  return [
    for (final k in keys) ...buckets[k]!,
  ];
}

/// Returns whether LAN peers should be merged into the converged `最近` tab.
/// Only merges when logged in, LAN discovery is enabled, and no dedicated LAN
/// tab is already present (avoiding duplicate LAN entries).
@visibleForTesting
bool shouldMergeLanIntoRecent({
  required bool isLoggedIn,
  required bool discoveryEnabled,
  required List<KapiPeerTabKind> visibleTabs,
}) {
  return isLoggedIn &&
      discoveryEnabled &&
      !visibleTabs.contains(KapiPeerTabKind.lan);
}

/// Returns whether the toolbar refresh button should be shown for [activeTab].
@visibleForTesting
bool shouldShowKapiPeersRefresh({
  required KapiPeerTabKind activeTab,
  required bool isLoggedIn,
  required bool discoveryEnabled,
  required List<KapiPeerTabKind> visibleTabs,
}) {
  if (activeTab == KapiPeerTabKind.myDevices ||
      activeTab == KapiPeerTabKind.shared ||
      activeTab == KapiPeerTabKind.lan) {
    return true;
  }
  return activeTab == KapiPeerTabKind.recent &&
      shouldMergeLanIntoRecent(
        isLoggedIn: isLoggedIn,
        discoveryEnabled: discoveryEnabled,
        visibleTabs: visibleTabs,
      );
}

/// Filters [entries] case-insensitively by device ID (ignoring spaces),
/// alias, hostname, username, and tag.
List<KapiPeerEntry> filterKapiPeerEntries(
  List<KapiPeerEntry> entries,
  String rawQuery,
) {
  final q = rawQuery.trim().toLowerCase();
  if (q.isEmpty) return entries;
  final qNoSpaces = q.replaceAll(' ', '');
  return entries.where((entry) {
    final p = entry.peer;
    return p.id.toLowerCase().contains(qNoSpaces) ||
        p.alias.toLowerCase().contains(q) ||
        p.hostname.toLowerCase().contains(q) ||
        p.username.toLowerCase().contains(q) ||
        entry.tag.toLowerCase().contains(q);
  }).toList(growable: false);
}

String kapiPeerTabLabel(KapiPeerTabKind kind, {required bool isZh}) {
  switch (kind) {
    case KapiPeerTabKind.myDevices:
      return isZh ? '我的设备' : 'My Devices';
    case KapiPeerTabKind.shared:
      return isZh ? '共享设备' : 'Shared';
    case KapiPeerTabKind.recent:
      return isZh ? '最近' : 'Recent';
    case KapiPeerTabKind.lan:
      return isZh ? '局域网' : 'LAN';
  }
}

String kapiPeerEmptyLabel(
  KapiPeerTabKind kind, {
  required bool isZh,
  required bool hasSearchQuery,
}) {
  if (hasSearchQuery) {
    return isZh ? '无匹配设备' : 'No matching devices';
  }
  switch (kind) {
    case KapiPeerTabKind.myDevices:
      return isZh ? '暂无云端设备' : 'No cloud devices';
    case KapiPeerTabKind.shared:
      return isZh ? '暂无共享设备' : 'No shared devices';
    case KapiPeerTabKind.recent:
      return isZh ? '暂无会话' : 'No recent sessions';
    case KapiPeerTabKind.lan:
      return isZh ? '未发现局域网设备' : 'No LAN devices found';
  }
}

String kapiFriendlyPlatformLabel(String platform, {required bool isZh}) {
  final lower = platform.toLowerCase();
  if (lower.contains('mac') || lower.contains('darwin')) return 'macOS';
  if (lower.contains('win')) return 'Windows';
  if (lower.contains('linux') || lower.contains('ubuntu')) return 'Linux';
  if (lower.contains('ios')) return 'iOS';
  if (lower.contains('android')) return 'Android';
  return isZh ? '桌面设备' : 'Desktop';
}

IconData kapiPlatformIcon(String platform) {
  final lower = platform.toLowerCase();
  if (lower.contains('mac') || lower.contains('darwin')) {
    return Icons.laptop_mac_rounded;
  }
  if (lower.contains('win')) return Icons.desktop_windows_rounded;
  if (lower.contains('linux') || lower.contains('ubuntu')) {
    return Icons.terminal_rounded;
  }
  if (lower.contains('ios') || lower.contains('android')) {
    return Icons.smartphone_rounded;
  }
  return Icons.computer_rounded;
}

typedef KapiConnectEntryCallback = Future<void> Function(
  KapiPeerEntry entry, {
  bool isFileTransfer,
  KapiJoinMode? joinMode,
  bool forceTakeover,
  bool promptIfBusy,
});

typedef KapiDisconnectSessionCallback = Future<bool> Function(
  String peerId, {
  String? connId,
  bool all,
});

class KapiDesktopPeersWorkspaceData {
  final List<KapiPeerEntry> myDevices;
  final List<KapiPeerEntry> sharedDevices;
  final String myPeerId;
  final List<KapiActiveSessionInfo> Function(String peerId) sessionsFor;
  final KapiPeerThumbnailMeta? Function(String peerId) thumbnailFor;
  final VoidCallback onRefresh;
  final KapiConnectEntryCallback onConnectEntry;
  final Future<void> Function(KapiPeerEntry entry, KapiPeerCardAction action)
      onAction;
  final KapiDisconnectSessionCallback onDisconnectSession;
  final void Function(String draggedPeerId, String targetPeerId)?
      onReorderMyDevices;
  final void Function(String draggedPeerId, String targetPeerId)?
      onReorderSharedDevices;
  final Widget allDevicesPanel;

  const KapiDesktopPeersWorkspaceData({
    required this.myDevices,
    required this.sharedDevices,
    required this.myPeerId,
    required this.sessionsFor,
    required this.thumbnailFor,
    required this.onRefresh,
    required this.onConnectEntry,
    required this.onAction,
    required this.onDisconnectSession,
    this.onReorderMyDevices,
    this.onReorderSharedDevices,
    required this.allDevicesPanel,
  });
}

/// Live desktop device panel that binds to RustDesk's `recentPeersModel`,
/// `lanPeersModel`, `abModel`, and `groupModel`.
/// When [builder] is supplied, exposes live sidebar device lists, multi-session
/// actions, and the full "All Devices" panel for the UU Master-Detail home shell.
class KapiDesktopPeersPanel extends StatefulWidget {
  final String myId;
  final Widget Function(
    BuildContext context,
    KapiDesktopPeersWorkspaceData data,
  )? builder;

  const KapiDesktopPeersPanel({
    Key? key,
    required this.myId,
    this.builder,
  }) : super(key: key);

  @override
  State<KapiDesktopPeersPanel> createState() => _KapiDesktopPeersPanelState();
}

class _KapiDesktopPeersPanelState extends State<KapiDesktopPeersPanel>
    with WindowListener {
  static const String _onlineHandlerName = 'kapi_desktop_peers_onlines';
  static const String _abListenerKey = 'kapi_desktop_peers_ab';
  static const String _groupListenerKey = 'kapi_desktop_peers_group';

  KapiPeerTabKind _activeTab = KapiPeerTabKind.recent;
  bool _isGridView = true;
  bool _searchExpanded = false;
  String _searchQuery = '';
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  bool _wasLoggedIn = false;
  Worker? _loginWorker;
  Timer? _onlineTimer;
  Timer? _initialProbeGraceTimer;
  bool _initialOnlineProbeResolved = false;
  bool _pendingSetState = false;
  bool _windowActive = true;
  final Map<String, bool> _onlineOverrides = <String, bool>{};
  final Map<KapiPeerTabKind, List<String>> _customOrders =
      <KapiPeerTabKind, List<String>>{};
  Set<String> _lastQueriedIds = const <String>{};
  String _myPeerId = '';

  static String _normalizePeerId(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == translate('Generating ...')) {
      return '';
    }
    return trimID(trimmed);
  }

  @override
  void initState() {
    super.initState();
    _onlineOverrides.addAll(KapiStartupOnlineCache.snapshot());
    _initialOnlineProbeResolved =
        _onlineOverrides.isNotEmpty || KapiStartupOnlineCache.hasCompletedInitialProbe;
    if (!_initialOnlineProbeResolved) {
      _initialProbeGraceTimer = Timer(const Duration(seconds: 4), () {
        if (!mounted || _initialOnlineProbeResolved) return;
        _initialOnlineProbeResolved = true;
        _scheduleCoalescedSetState();
      });
    }
    windowManager.addListener(this);
    gFFI.recentPeersModel.addListener(_onPeersModelChanged);
    gFFI.lanPeersModel.addListener(_onPeersModelChanged);
    gFFI.abModel.peersModel.addListener(_onPeersModelChanged);
    gFFI.groupModel.peersModel.addListener(_onPeersModelChanged);
    gFFI.abModel.addPeerUpdateListener(_abListenerKey, _onCloudPeersUpdated);
    gFFI.groupModel
        .addPeerUpdateListener(_groupListenerKey, _onCloudPeersUpdated);
    KapiActiveSessionStore.instance.addListener(_onActiveSessionsChanged);
    KapiActiveSessionStore.instance.acquirePolling();
    KapiPeerThumbnailStore.instance.revision.addListener(_onThumbnailsChanged);
    unawaited(KapiPeerThumbnailStore.instance.ensureInitialized());
    _loadCustomOrders();
    _myPeerId = _normalizePeerId(widget.myId);
    unawaited(bind.mainGetMyId().then((id) {
      final clean = _normalizePeerId(id);
      if (mounted && clean.isNotEmpty && clean != _myPeerId) {
        setState(() => _myPeerId = clean);
      }
    }).catchError((_) {}));
    platformFFI.registerEventHandler(
      'callback_query_onlines',
      _onlineHandlerName,
      (evt) async {
        _handleOnlineEvent(evt);
      },
    );

    final uiOpt = bind.getLocalFlutterOption(k: kOptionPeerCardUiType);
    if (uiOpt == '2') {
      _isGridView = false;
    }

    _wasLoggedIn = gFFI.userModel.isLogin;
    final initialTabs = _visibleTabs(_wasLoggedIn);
    _activeTab = _wasLoggedIn && initialTabs.contains(KapiPeerTabKind.myDevices)
        ? KapiPeerTabKind.myDevices
        : initialTabs.first;

    _loginWorker = ever<String>(gFFI.userModel.userName, (name) {
      final nowLoggedIn = name.isNotEmpty;
      if (nowLoggedIn == _wasLoggedIn) return;
      _wasLoggedIn = nowLoggedIn;
      _lastQueriedIds = const <String>{};
      if (!mounted) return;
      final tabs = _visibleTabs(nowLoggedIn);
      setState(() {
        if (nowLoggedIn && tabs.contains(KapiPeerTabKind.myDevices)) {
          _activeTab = KapiPeerTabKind.myDevices;
        } else if (!tabs.contains(_activeTab)) {
          _activeTab = tabs.first;
        }
      });
      _loadTabData(_activeTab, forceCloud: nowLoggedIn);
    });

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _loadTabData(_activeTab, forceCloud: false);
      bind.mainLoadRecentPeers();
    });

    _onlineTimer = Timer.periodic(const Duration(seconds: 6), (_) {
      if (!_windowActive || !mounted) return;
      _queryVisibleOnlines(force: true);
    });
  }

  void _scheduleCoalescedSetState() {
    if (!mounted || _pendingSetState) return;
    _pendingSetState = true;
    scheduleMicrotask(() {
      _pendingSetState = false;
      if (mounted) {
        setState(() {});
      }
    });
  }

  @override
  void didUpdateWidget(covariant KapiDesktopPeersPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final updatedId = _normalizePeerId(widget.myId);
    if (updatedId.isNotEmpty && updatedId != _myPeerId) {
      _myPeerId = updatedId;
    }
  }

  @override
  void dispose() {
    _onlineTimer?.cancel();
    _initialProbeGraceTimer?.cancel();
    _loginWorker?.dispose();
    windowManager.removeListener(this);
    gFFI.recentPeersModel.removeListener(_onPeersModelChanged);
    gFFI.lanPeersModel.removeListener(_onPeersModelChanged);
    gFFI.abModel.peersModel.removeListener(_onPeersModelChanged);
    gFFI.groupModel.peersModel.removeListener(_onPeersModelChanged);
    gFFI.abModel.removePeerUpdateListener(_abListenerKey);
    gFFI.groupModel.removePeerUpdateListener(_groupListenerKey);
    KapiActiveSessionStore.instance.removeListener(_onActiveSessionsChanged);
    KapiActiveSessionStore.instance.releasePolling();
    KapiPeerThumbnailStore.instance.revision
        .removeListener(_onThumbnailsChanged);
    platformFFI.unregisterEventHandler(
      'callback_query_onlines',
      _onlineHandlerName,
    );
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  @override
  void onWindowFocus() {
    _windowActive = true;
    KapiActiveSessionStore.instance.setBackgrounded(false);
    unawaited(KapiPeerThumbnailStore.instance.refreshFromDisk());
    _queryVisibleOnlines(force: true);
  }

  @override
  void onWindowBlur() {
    _windowActive = false;
    KapiActiveSessionStore.instance.setBackgrounded(true);
  }

  void _onActiveSessionsChanged() {
    _scheduleCoalescedSetState();
  }

  void _onThumbnailsChanged() {
    _scheduleCoalescedSetState();
  }

  void _loadCustomOrders() {
    for (final tab in KapiPeerTabKind.values) {
      final raw = bind.getLocalFlutterOption(
          k: '$kOptionKapiDesktopPeerOrderPrefix${tab.name}');
      if (raw.isEmpty) continue;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          _customOrders[tab] =
              decoded.map((e) => e.toString()).where((e) => e.isNotEmpty).toList();
        }
      } catch (_) {}
    }
  }

  void _saveCustomOrder(KapiPeerTabKind tab, List<String> ids) {
    _customOrders[tab] = ids;
    bind.setLocalFlutterOption(
      k: '$kOptionKapiDesktopPeerOrderPrefix${tab.name}',
      v: jsonEncode(ids),
    );
    if (mounted) setState(() {});
  }

  void _handleOnlineEvent(Map<String, dynamic> evt) {
    KapiStartupOnlineCache.seedFromEvent(evt);
    final wasResolved = _initialOnlineProbeResolved;
    final changed = applyKapiOnlineEvent(evt, _onlineOverrides);
    if (!wasResolved) {
      _initialOnlineProbeResolved = true;
      _initialProbeGraceTimer?.cancel();
      _initialProbeGraceTimer = null;
    }
    if ((changed || !wasResolved) && mounted) {
      _scheduleCoalescedSetState();
    }
  }

  void _onPeersModelChanged() {
    if (!mounted) return;
    _scheduleCoalescedSetState();
    _queryVisibleOnlines();
  }

  void _onCloudPeersUpdated() {
    if (!mounted) return;
    _scheduleCoalescedSetState();
    _queryVisibleOnlines();
  }

  List<KapiPeerTabKind> _visibleTabs(bool isLoggedIn) {
    final discoveryEnabled =
        bind.mainGetLocalOption(key: 'disable-discovery-panel') != 'Y';
    final abEnabled = !(bind.isDisableAb() || bind.isDisableAccount());
    final groupEnabled =
        !(bind.isDisableGroupPanel() || bind.isDisableAccount());
    return computeKapiPeerTabs(
      isLoggedIn: isLoggedIn,
      discoveryEnabled: discoveryEnabled,
      abEnabled: abEnabled,
      groupEnabled: groupEnabled,
    );
  }

  void _loadTabData(KapiPeerTabKind tab, {required bool forceCloud}) {
    final isLoggedIn = gFFI.userModel.isLogin;
    final discoveryEnabled =
        bind.mainGetLocalOption(key: 'disable-discovery-panel') != 'Y';
    final visibleTabs = _visibleTabs(isLoggedIn);
    switch (tab) {
      case KapiPeerTabKind.recent:
        bind.mainLoadRecentPeers();
        if (shouldMergeLanIntoRecent(
          isLoggedIn: isLoggedIn,
          discoveryEnabled: discoveryEnabled,
          visibleTabs: visibleTabs,
        )) {
          bind.mainLoadLanPeers();
          bind.mainDiscover();
        }
        break;
      case KapiPeerTabKind.lan:
        bind.mainLoadLanPeers();
        bind.mainDiscover();
        break;
      case KapiPeerTabKind.myDevices:
        if (gFFI.userModel.isLogin) {
          if (widget.builder != null) {
            // Workspace sidebar shows both My Devices and Shared Devices at once;
            // pullAllBooksForCurrentSession covers personal + shared books in one pass.
            unawaited(_pullSharedSources(force: forceCloud));
          } else {
            unawaited(_pullMyDevices(force: forceCloud));
          }
        }
        break;
      case KapiPeerTabKind.shared:
        if (gFFI.userModel.isLogin) {
          unawaited(_pullSharedSources(force: forceCloud));
        }
        break;
    }
    _queryVisibleOnlines(force: true);
  }

  Future<void> _pullMyDevices({required bool force}) async {
    await gFFI.abModel.pullAb(
      force: force ? ForcePullAb.listAndCurrent : null,
      quiet: !force,
    );
    if (mounted) {
      _queryVisibleOnlines(force: true);
    }
  }

  Future<void> _pullSharedSources({required bool force}) async {
    await gFFI.abModel.pullAllBooksForCurrentSession(
      force: force,
      quiet: !force,
    );
    await gFFI.groupModel.pull(force: force, quiet: !force);
    if (mounted) {
      _queryVisibleOnlines(force: true);
    }
  }

  Set<String> _collectVisibleOnlineIds({
    required List<KapiPeerTabKind> tabs,
    required KapiPeerTabKind activeTab,
    required List<KapiPeerEntry> activeEntries,
    required bool isZh,
    required SvcStatus svcStatus,
    List<KapiPeerEntry>? precomputedMyDevices,
    List<KapiPeerEntry>? precomputedSharedDevices,
  }) {
    if (widget.builder == null) {
      return collectKapiVisibleOnlinePeerIds(activeEntries: activeEntries);
    }
    final myDevices = precomputedMyDevices ??
        (tabs.contains(KapiPeerTabKind.myDevices)
            ? (activeTab == KapiPeerTabKind.myDevices
                ? activeEntries
                : _collectEntries(KapiPeerTabKind.myDevices, isZh, svcStatus))
            : const <KapiPeerEntry>[]);
    final sharedDevices = precomputedSharedDevices ??
        (tabs.contains(KapiPeerTabKind.shared)
            ? (activeTab == KapiPeerTabKind.shared
                ? activeEntries
                : _collectEntries(KapiPeerTabKind.shared, isZh, svcStatus))
            : const <KapiPeerEntry>[]);
    return collectKapiVisibleOnlinePeerIds(
      activeEntries: activeEntries,
      sidebarMyDevices: myDevices,
      sidebarSharedDevices: sharedDevices,
    );
  }

  void _queryVisibleOnlines({bool force = false}) {
    final tabs = _visibleTabs(gFFI.userModel.isLogin);
    final activeTab = tabs.contains(_activeTab) ? _activeTab : tabs.first;
    final isZh = _isZhUi;
    final svcStatus = stateGlobal.svcStatus.value;
    final entries = _collectEntries(activeTab, isZh, svcStatus);
    final ids = _collectVisibleOnlineIds(
      tabs: tabs,
      activeTab: activeTab,
      activeEntries: entries,
      isZh: isZh,
      svcStatus: svcStatus,
    );
    if (ids.isEmpty) {
      _lastQueriedIds = const <String>{};
      return;
    }
    if (force || !setEquals(ids, _lastQueriedIds)) {
      _lastQueriedIds = ids;
      bind.queryOnlines(ids: ids.toList(growable: false));
    }
  }

  bool get _isZhUi =>
      kapiTranslate('Configure') == '配置' || kapiTranslate('Login') == '登录';

  String? _extractSharedPassword(BaseAb ab) {
    final profile = ab.sharedProfile();
    if (profile == null) return null;
    if (profile.info is Map) {
      final pw = (profile.info as Map)['password'];
      if (pw is String && pw.isNotEmpty) return pw;
    }
    return null;
  }

  BaseAb? _findPersonalAb() {
    BaseAb? fallback;
    for (final ab in gFFI.abModel.addressbooks.values) {
      if (!ab.isPersonal()) continue;
      if (ab.isLegacy() == gFFI.abModel.legacyMode.value) return ab;
      fallback ??= ab;
    }
    return fallback;
  }

  List<KapiPeerEntry> _collectEntries(
    KapiPeerTabKind tab,
    bool isZh,
    SvcStatus svcStatus,
  ) {
    final myCleanId =
        _myPeerId.isNotEmpty ? _myPeerId : _normalizePeerId(widget.myId);
    final isLoggedIn = gFFI.userModel.isLogin;
    final personalAb = _findPersonalAb();
    final personalCleanIds = personalAb?.peers
            .map((p) => trimID(p.id))
            .where((id) => id.isNotEmpty)
            .toSet() ??
        const <String>{};

    bool isOnlineFor(Peer peer, bool isSelf) => resolveKapiPeerOnline(
          peer: peer,
          isSelf: isSelf,
          serviceStatus: svcStatus,
          onlineOverrides: _onlineOverrides,
        );

    bool isOnlineKnownFor(Peer peer, bool isSelf) =>
        resolveKapiPeerOnlineStatusKnown(
          peer: peer,
          isSelf: isSelf,
          serviceStatus: svcStatus,
          initialProbeResolved: _initialOnlineProbeResolved,
          onlineOverrides: _onlineOverrides,
        );

    switch (tab) {
      case KapiPeerTabKind.myDevices:
        if (personalAb == null) return const [];
        final sortedPeers = applyKapiDesktopCustomPeerOrder<Peer>(
          personalAb.peers.toList(),
          idOf: (peer) => peer.id,
          tierOf: (peer) {
            final isSelf = myCleanId.isNotEmpty && trimID(peer.id) == myCleanId;
            return isSelf ? 0 : 1;
          },
          savedOrder: _customOrders[KapiPeerTabKind.myDevices] ?? const [],
        );
        return sortedPeers.map((peer) {
          final isSelf = myCleanId.isNotEmpty && trimID(peer.id) == myCleanId;
          final tag = isSelf
              ? (isZh ? '本机' : (isMacOS ? 'This Mac' : 'This Device'))
              : (peer.ownedByMe
                  ? (isZh ? '同账号免密' : 'Passwordless')
                  : (peer.passwordlessScope == 'shared'
                      ? (isZh ? '共享免密' : 'Direct')
                      : (peer.tags.isNotEmpty
                          ? peer.tags.first.toString()
                          : (isZh ? '云端同步' : 'Cloud'))));
          return KapiPeerEntry(
            peer: peer,
            sourceTab: PeerTabIndex.ab,
            tag: tag,
            online: isOnlineFor(peer, isSelf),
            onlineStatusKnown: isOnlineKnownFor(peer, isSelf),
            isSelf: isSelf,
            canAddToMyDevices: false,
            canShare: isLoggedIn && peer.ownedByMe,
            canUnbind: isLoggedIn && peer.ownedByMe,
            canRename: personalAb.canWrite(),
            canRemove: personalAb.canWrite(),
            hasSavedPassword: peer.hash.isNotEmpty,
          );
        }).toList(growable: false);

      case KapiPeerTabKind.shared:
        final currentUserName = gFFI.userModel.userName.value.trim();
        final result = <KapiPeerEntry>[];
        final seen = <String>{};
        for (final ab in gFFI.abModel.addressbooks.values) {
          if (ab.isPersonal()) continue;
          final owner = (ab.sharedProfile()?.owner ?? '').trim();
          final baseTag = owner.isNotEmpty
              ? (isZh ? '来自 $owner' : 'From $owner')
              : ab.name();
          final defaultPw = _extractSharedPassword(ab);
          for (final peer in ab.peers) {
            final cleanId = trimID(peer.id);
            if (shouldExcludeFromKapiSharedTab(
              peerId: cleanId,
              ownedByMe: peer.ownedByMe,
              personalCleanIds: personalCleanIds,
              myCleanId: myCleanId,
              peerLoginName: peer.loginName,
              currentUserName: currentUserName,
            )) {
              continue;
            }
            if (!seen.add(cleanId)) continue;
            final tag = peer.passwordlessScope == 'shared'
                ? (isZh ? '$baseTag · 免密' : '$baseTag · Direct')
                : baseTag;
            result.add(KapiPeerEntry(
              peer: peer,
              sourceTab: PeerTabIndex.ab,
              tag: tag,
              online: isOnlineFor(peer, false),
              onlineStatusKnown: isOnlineKnownFor(peer, false),
              isSelf: false,
              canAddToMyDevices: isLoggedIn &&
                  personalAb != null &&
                  personalAb.canWrite() &&
                  !personalCleanIds.contains(cleanId),
              canRename: ab.canWrite(),
              canRemove: ab.canWrite(),
              sharedAbName: ab.name(),
              sharedDefaultPassword: defaultPw,
            ));
          }
        }
        for (final peer in gFFI.groupModel.peers) {
          final cleanId = trimID(peer.id);
          if (shouldExcludeFromKapiSharedTab(
            peerId: cleanId,
            ownedByMe: peer.ownedByMe,
            personalCleanIds: personalCleanIds,
            myCleanId: myCleanId,
            peerLoginName: peer.loginName,
            currentUserName: currentUserName,
          )) {
            continue;
          }
          if (!seen.add(cleanId)) continue;
          final tag = peer.device_group_name.trim().isNotEmpty
              ? peer.device_group_name.trim()
              : (peer.loginName.trim().isNotEmpty
                  ? peer.loginName.trim()
                  : (isZh ? '团队设备' : 'Team'));
          result.add(KapiPeerEntry(
            peer: peer,
            sourceTab: PeerTabIndex.group,
            tag: tag,
            online: isOnlineFor(peer, false),
            onlineStatusKnown: isOnlineKnownFor(peer, false),
            isSelf: false,
            canAddToMyDevices: isLoggedIn &&
                personalAb != null &&
                personalAb.canWrite() &&
                !personalCleanIds.contains(cleanId),
          ));
        }
        return applyKapiDesktopCustomPeerOrder<KapiPeerEntry>(
          result,
          idOf: (entry) => entry.peer.id,
          tierOf: (_) => 0,
          savedOrder: _customOrders[KapiPeerTabKind.shared] ?? const [],
        );

      case KapiPeerTabKind.recent:
        final discoveryEnabled =
            bind.mainGetLocalOption(key: 'disable-discovery-panel') != 'Y';
        final visibleTabs = _visibleTabs(isLoggedIn);
        final mergeLan = shouldMergeLanIntoRecent(
          isLoggedIn: isLoggedIn,
          discoveryEnabled: discoveryEnabled,
          visibleTabs: visibleTabs,
        );
        final merged = <KapiPeerEntry>[];
        final seen = <String>{};
        for (final peer in gFFI.recentPeersModel.peers) {
          final cleanId = trimID(peer.id);
          if (cleanId.isEmpty || !seen.add(cleanId)) continue;
          final isSelf = myCleanId.isNotEmpty && cleanId == myCleanId;
          merged.add(KapiPeerEntry(
            peer: peer,
            sourceTab: PeerTabIndex.recent,
            tag: '',
            online: isOnlineFor(peer, isSelf),
            onlineStatusKnown: isOnlineKnownFor(peer, isSelf),
            isSelf: isSelf,
            canAddToMyDevices: isLoggedIn &&
                personalAb != null &&
                personalAb.canWrite() &&
                !personalCleanIds.contains(cleanId),
            canRename: true,
            canRemove: true,
          ));
        }
        if (mergeLan) {
          for (final peer in gFFI.lanPeersModel.peers) {
            final cleanId = trimID(peer.id);
            if (cleanId.isEmpty || !seen.add(cleanId)) continue;
            final isSelf = myCleanId.isNotEmpty && cleanId == myCleanId;
            merged.add(KapiPeerEntry(
              peer: peer,
              sourceTab: PeerTabIndex.lan,
              tag: isZh ? '局域网' : 'LAN',
              online: isOnlineFor(peer, isSelf),
              onlineStatusKnown: isOnlineKnownFor(peer, isSelf),
              isSelf: isSelf,
              canAddToMyDevices: personalAb != null &&
                  personalAb.canWrite() &&
                  !personalCleanIds.contains(cleanId),
              canRemove: true,
            ));
          }
        }
        return merged;

      case KapiPeerTabKind.lan:
        return gFFI.lanPeersModel.peers.map((peer) {
          final cleanId = trimID(peer.id);
          final isSelf = myCleanId.isNotEmpty && cleanId == myCleanId;
          return KapiPeerEntry(
            peer: peer,
            sourceTab: PeerTabIndex.lan,
            tag: isZh ? '局域网' : 'LAN',
            online: isOnlineFor(peer, isSelf),
            onlineStatusKnown: isOnlineKnownFor(peer, isSelf),
            isSelf: isSelf,
            canAddToMyDevices: isLoggedIn &&
                personalAb != null &&
                personalAb.canWrite() &&
                !personalCleanIds.contains(cleanId),
            canRemove: true,
          );
        }).toList(growable: false);
    }
  }

  bool _busyJoinDialogOpen = false;

  Future<void> _connectEntry(
    KapiPeerEntry entry, {
    bool isFileTransfer = false,
    KapiJoinMode? joinMode,
    bool forceTakeover = false,
    bool promptIfBusy = true,
  }) async {
    final peer = entry.peer;
    var effectiveJoinMode = joinMode;
    var effectiveForceTakeover = forceTakeover;

    if (!isFileTransfer && effectiveJoinMode == null && promptIfBusy) {
      final activeSessions =
          KapiActiveSessionStore.instance.sessionsFor(peer.id);
      final shouldPrompt = canShowKapiMultiSessionChooser(
        activeSessions: activeSessions,
        myPeerId: _myPeerId,
        isSharedPeer: entry.sharedAbName != null,
        ownedByMe: peer.ownedByMe,
      );
      if (shouldPrompt && mounted) {
        if (_busyJoinDialogOpen) return;
        _busyJoinDialogOpen = true;
        KapiJoinMode? chosen;
        try {
          chosen = await showKapiMultiSessionJoinDialog(
            context,
            deviceTitle: entry.displayTitle,
            activeSessions: activeSessions,
            myPeerId: _myPeerId,
            isZh: _isZhUi,
          );
        } finally {
          _busyJoinDialogOpen = false;
        }
        if (chosen == null || !mounted) return;
        effectiveJoinMode = chosen;
        effectiveForceTakeover = chosen == KapiJoinMode.takeover;
      }
    }

    if (entry.sharedAbName != null) {
      if (peer.alias.isNotEmpty &&
          (await bind.mainGetPeerOption(id: peer.id, key: 'alias')).isEmpty) {
        await bind.mainSetPeerAlias(id: peer.id, alias: peer.alias);
      }
      var password = '';
      var isSharedPassword = false;
      if (peer.password.isNotEmpty) {
        password = peer.password;
        isSharedPassword = true;
      } else if (entry.sharedDefaultPassword != null &&
          entry.sharedDefaultPassword!.isNotEmpty) {
        password = entry.sharedDefaultPassword!;
        isSharedPassword = true;
      }
      if (!mounted) return;
      connect(
        context,
        peer.id,
        password: password,
        isSharedPassword: isSharedPassword,
        isFileTransfer: isFileTransfer,
        kapiJoinMode: effectiveJoinMode?.wireValue,
        kapiForceTakeover: effectiveForceTakeover,
      );
      return;
    }

    connectInPeerTab(
      context,
      peer,
      entry.sourceTab,
      isFileTransfer: isFileTransfer,
      kapiJoinMode: effectiveJoinMode?.wireValue,
      kapiForceTakeover: effectiveForceTakeover,
    );
  }

  Future<bool> _disconnectSession(
    String peerId, {
    String? connId,
    bool all = false,
  }) async {
    final ok = await KapiActiveSessionStore.instance.disconnectSession(
      peerId,
      connId: connId,
      all: all,
    );
    if (mounted) {
      showToast(
        ok
            ? (_isZhUi
                ? (all ? '已发送断开所有远控指令' : '已发送断开指令')
                : (all ? 'Disconnect all requested' : 'Disconnect requested'))
            : (_isZhUi ? '断开失败，请稍后重试' : 'Disconnect failed'),
      );
    }
    return ok;
  }

  Future<void> _handleAction(
    KapiPeerEntry entry,
    KapiPeerCardAction action,
  ) async {
    final peer = entry.peer;
    switch (action) {
      case KapiPeerCardAction.copyId:
        final cleaned = trimID(peer.id);
        final toCopy = cleaned.isNotEmpty ? cleaned : peer.id.trim();
        if (toCopy.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: toCopy));
          showToast(_isZhUi ? '已复制设备 ID' : 'Device ID copied');
        }
        break;
      case KapiPeerCardAction.connect:
        await _connectEntry(entry);
        break;
      case KapiPeerCardAction.fileTransfer:
        await _connectEntry(entry, isFileTransfer: true);
        break;
      case KapiPeerCardAction.shareDevice:
        await showKapiShareDeviceDialog(
          context,
          peer: peer,
          isZh: _isZhUi,
        );
        break;
      case KapiPeerCardAction.unbindDevice:
        var isSelfPeer = entry.isSelf;
        if (!isSelfPeer) {
          try {
            final myId = trimID(await bind.mainGetMyId());
            if (myId.isNotEmpty && myId == trimID(peer.id)) {
              isSelfPeer = true;
            }
          } catch (_) {}
        }
        if (!mounted) break;
        final unbound = await showKapiUnbindDeviceDialog(
          context,
          peer: peer,
          isSelf: isSelfPeer,
          isZh: _isZhUi,
          onUnbound: () async {
            if (isSelfPeer) {
              await clearKapiAccountTrust();
            }
            await gFFI.userModel.refreshCurrentUser(refreshOtherModels: false);
            await gFFI.abModel
                .pullAllBooksForCurrentSession(force: true, quiet: true);
            await gFFI.groupModel.pull(force: true, quiet: true);
          },
        );
        if (unbound) {
          showToast(_isZhUi ? '已解绑设备' : 'Device unbound');
        }
        break;
      case KapiPeerCardAction.moveUp:
      case KapiPeerCardAction.moveDown:
        _movePeerByStep(
          entry.peer.id,
          delta: action == KapiPeerCardAction.moveUp ? -1 : 1,
        );
        break;
      case KapiPeerCardAction.addToMyDevices:
        final personalName = gFFI.abModel.personalAddressBookName();
        final err =
            await gFFI.abModel.addPeersTo([peer.toJson()], personalName);
        if (err == null || err.isEmpty) {
          showToast(translate('Successful'));
        } else {
          showToast(err);
        }
        break;
      case KapiPeerCardAction.rename:
        await _showRenameDialog(entry);
        break;
      case KapiPeerCardAction.forgetPassword:
        await bind.mainForgetPassword(id: peer.id);
        if (entry.sourceTab == PeerTabIndex.ab) {
          final personal = _findPersonalAb();
          if (personal != null) {
            await personal.changePersonalHashPassword(peer.id, '');
            await personal.pullAb(quiet: true);
          }
        }
        showToast(translate('Successful'));
        break;
      case KapiPeerCardAction.remove:
        await _removeEntry(entry);
        break;
    }
  }

  Future<void> _showRenameDialog(KapiPeerEntry entry) async {
    final controller = TextEditingController(text: entry.peer.alias);
    final isZh = _isZhUi;
    final newAlias = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final p = KapiDesktopPalette.of(ctx);
        return AlertDialog(
          backgroundColor: p.surface,
          title: Text(
            isZh ? '重命名设备' : translate('Rename'),
            style: TextStyle(fontSize: 15, color: p.textPrimary),
          ),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: InputDecoration(
              hintText: isZh ? '输入设备别名' : translate('Alias'),
            ),
            onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(translate('Cancel')),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
              child: Text(translate('OK')),
            ),
          ],
        );
      },
    );
    controller.dispose();
    if (newAlias == null) return;
    if (entry.sourceTab == PeerTabIndex.ab) {
      final targetAb = entry.sharedAbName != null
          ? gFFI.abModel.addressbooks[entry.sharedAbName!]
          : _findPersonalAb();
      if (targetAb != null) {
        await targetAb.changeAlias(id: entry.peer.id, alias: newAlias);
        await targetAb.pullAb(quiet: true);
      }
    } else {
      await bind.mainSetPeerAlias(id: entry.peer.id, alias: newAlias);
      bind.mainLoadRecentPeers();
    }
  }

  void _movePeerByStep(String peerId, {required int delta}) {
    final cleanId = trimID(peerId);
    if (cleanId.isEmpty) return;
    final candidateTabs = <KapiPeerTabKind>[
      _activeTab,
      if (widget.builder != null) ...[
        if (_activeTab != KapiPeerTabKind.myDevices) KapiPeerTabKind.myDevices,
        if (_activeTab != KapiPeerTabKind.shared) KapiPeerTabKind.shared,
      ],
    ];
    for (final tab in candidateTabs) {
      final entries = _collectEntries(tab, _isZhUi, stateGlobal.svcStatus.value);
      final ids = entries.map((e) => trimID(e.peer.id)).toList();
      final idx = ids.indexOf(cleanId);
      if (idx < 0) continue;
      final targetIdx = idx + delta;
      if (targetIdx < 0 || targetIdx >= entries.length) return;
      if (entries[idx].isSelf || entries[targetIdx].isSelf) return;
      final updated = reorderKapiDesktopPeerIds(
        currentIds: ids,
        draggedId: ids[idx],
        targetId: ids[targetIdx],
      );
      _saveCustomOrder(tab, updated);
      return;
    }
  }

  void _handleDragReorder(
    KapiPeerTabKind tab,
    List<KapiPeerEntry> visibleEntries,
    String draggedId,
    String targetId,
  ) {
    final cleanDragged = trimID(draggedId);
    final cleanTarget = trimID(targetId);
    if (cleanDragged.isEmpty ||
        cleanTarget.isEmpty ||
        cleanDragged == cleanTarget) {
      return;
    }
    final draggedEntry = visibleEntries
        .firstWhereOrNull((e) => trimID(e.peer.id) == cleanDragged);
    final targetEntry = visibleEntries
        .firstWhereOrNull((e) => trimID(e.peer.id) == cleanTarget);
    if (draggedEntry == null || targetEntry == null) return;
    if (draggedEntry.isSelf || targetEntry.isSelf) return;
    final ids = visibleEntries.map((e) => trimID(e.peer.id)).toList();
    final updated = reorderKapiDesktopPeerIds(
      currentIds: ids,
      draggedId: cleanDragged,
      targetId: cleanTarget,
    );
    _saveCustomOrder(tab, updated);
  }

  Future<void> _removeEntry(KapiPeerEntry entry) async {
    final id = entry.peer.id;
    unawaited(KapiPeerThumbnailStore.instance.deleteThumbnail(id));
    switch (entry.sourceTab) {
      case PeerTabIndex.recent:
      case PeerTabIndex.fav:
      case PeerTabIndex.lan:
        // In the converged `最近` tab, a local peer can exist simultaneously in
        // recent history and LAN discovery; remove all matching local records so
        // one "移除" does not make the peer reappear below.
        final cleanId = trimID(id);
        final inRecent = entry.sourceTab == PeerTabIndex.recent ||
            gFFI.recentPeersModel.peers.any((p) => trimID(p.id) == cleanId);
        final inLan = entry.sourceTab == PeerTabIndex.lan ||
            gFFI.lanPeersModel.peers.any((p) => trimID(p.id) == cleanId);
        if (inRecent) {
          await bind.mainRemovePeer(id: id);
          await bind.mainLoadRecentPeers();
        }
        if (inLan) {
          await bind.mainRemoveDiscovered(id: id);
          await bind.mainLoadLanPeers();
        }
        break;
      case PeerTabIndex.ab:
        final targetAb = entry.sharedAbName != null
            ? gFFI.abModel.addressbooks[entry.sharedAbName!]
            : _findPersonalAb();
        if (targetAb != null) {
          await targetAb.deletePeers([id]);
          await targetAb.pullAb(quiet: true);
        }
        break;
      case PeerTabIndex.group:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final isLoggedIn = gFFI.userModel.isLogin;
      final tabs = _visibleTabs(isLoggedIn);
      final activeTab = tabs.contains(_activeTab) ? _activeTab : tabs.first;
      final isZh = _isZhUi;
      final svcStatus = stateGlobal.svcStatus.value;

      // Observe reactive cloud peer lists so Obx rebuilds cleanly on updates.
      for (final ab in gFFI.abModel.addressbooks.values) {
        ab.peers.length;
        ab.abLoading.value;
      }
      gFFI.groupModel.peers.length;
      gFFI.groupModel.groupLoading.value;
      final pendingPreLoginCount = activeTab == KapiPeerTabKind.myDevices
          ? gFFI.abModel.pendingPreLoginSyncPeers.length
          : 0;
      final isSyncingPreLogin = gFFI.abModel.syncingPreLoginPeers.value;

      final entries = _collectEntries(activeTab, isZh, svcStatus);
      final myDevices = widget.builder != null &&
              tabs.contains(KapiPeerTabKind.myDevices)
          ? (activeTab == KapiPeerTabKind.myDevices
              ? entries
              : _collectEntries(KapiPeerTabKind.myDevices, isZh, svcStatus))
          : const <KapiPeerEntry>[];
      final sharedDevices = widget.builder != null &&
              tabs.contains(KapiPeerTabKind.shared)
          ? (activeTab == KapiPeerTabKind.shared
              ? entries
              : _collectEntries(KapiPeerTabKind.shared, isZh, svcStatus))
          : const <KapiPeerEntry>[];
      final visibleIds = _collectVisibleOnlineIds(
        tabs: tabs,
        activeTab: activeTab,
        activeEntries: entries,
        isZh: isZh,
        svcStatus: svcStatus,
        precomputedMyDevices: myDevices,
        precomputedSharedDevices: sharedDevices,
      );
      if (visibleIds.isNotEmpty && !setEquals(visibleIds, _lastQueriedIds)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _queryVisibleOnlines();
        });
      }
      final isCloudTab = activeTab == KapiPeerTabKind.myDevices ||
          activeTab == KapiPeerTabKind.shared;
      final isLoading = isCloudTab &&
          entries.isEmpty &&
          (gFFI.abModel.currentAbLoading.value ||
              gFFI.groupModel.groupLoading.value);
      final errorMessage = isCloudTab && entries.isEmpty
          ? (gFFI.userModel.networkError.value.isNotEmpty
              ? gFFI.userModel.networkError.value
              : (gFFI.abModel.abPullError.value.isNotEmpty
                  ? gFFI.abModel.abPullError.value
                  : null))
          : null;

      final discoveryEnabled =
          bind.mainGetLocalOption(key: 'disable-discovery-panel') != 'Y';
      final tabCounts = <KapiPeerTabKind, int>{
        for (final tab in tabs)
          tab: tab == activeTab
              ? entries.length
              : _collectEntries(tab, isZh, svcStatus).length,
      };
      void refreshAll() {
        unawaited(KapiActiveSessionStore.instance.refresh(force: true));
        unawaited(KapiPeerThumbnailStore.instance.refreshFromDisk());
        _loadTabData(activeTab, forceCloud: true);
        if (widget.builder != null &&
            isLoggedIn &&
            activeTab != KapiPeerTabKind.myDevices &&
            activeTab != KapiPeerTabKind.shared) {
          unawaited(_pullSharedSources(force: true));
        }
        _queryVisibleOnlines(force: true);
      }

      final allDevicesPanel = KapiDesktopPeersPanelContent(
        tabs: tabs,
        activeTab: activeTab,
        tabCounts: tabCounts,
        entries: entries,
        isGridView: _isGridView,
        searchExpanded: _searchExpanded,
        searchQuery: _searchQuery,
        searchController: _searchController,
        searchFocusNode: _searchFocusNode,
        isLoading: isLoading,
        errorMessage: errorMessage,
        showRefresh: shouldShowKapiPeersRefresh(
          activeTab: activeTab,
          isLoggedIn: isLoggedIn,
          discoveryEnabled: discoveryEnabled,
          visibleTabs: tabs,
        ),
        pendingPreLoginCount: pendingPreLoginCount,
        isSyncingPreLogin: isSyncingPreLogin,
        onSyncPreLoginPeers: () =>
            unawaited(gFFI.abModel.syncPendingPreLoginPeersToAccount()),
        onDismissPreLoginPeers: () =>
            unawaited(gFFI.abModel.dismissPendingPreLoginPeers()),
        onSelectTab: (tab) {
          setState(() => _activeTab = tab);
          _loadTabData(tab, forceCloud: false);
        },
        onToggleSearch: () {
          setState(() {
            _searchExpanded = !_searchExpanded;
            if (!_searchExpanded) {
              _searchQuery = '';
              _searchController.clear();
            }
          });
          if (_searchExpanded) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _searchFocusNode.requestFocus();
            });
          }
        },
        onSearchChanged: (value) {
          setState(() => _searchQuery = value);
        },
        onToggleViewMode: () {
          setState(() => _isGridView = !_isGridView);
          final nextUiType = _isGridView ? PeerUiType.grid : PeerUiType.list;
          peerCardUiType.value = nextUiType;
          bind.setLocalFlutterOption(
            k: kOptionPeerCardUiType,
            v: _isGridView ? '0' : '2',
          );
        },
        onRefresh: refreshAll,
        activeSessionLookup: KapiActiveSessionStore.instance.sessionFor,
        activeSessionsLookup: KapiActiveSessionStore.instance.sessionsFor,
        thumbnailLookup: KapiPeerThumbnailStore.instance.thumbnailFor,
        myPeerId: _myPeerId,
        onReorderPeers: (draggedId, targetId) =>
            _handleDragReorder(activeTab, entries, draggedId, targetId),
        onConnect: (entry) => unawaited(_connectEntry(entry)),
        onAction: (entry, action) => unawaited(_handleAction(entry, action)),
      );

      if (widget.builder == null) {
        return allDevicesPanel;
      }

      return widget.builder!(
        context,
        KapiDesktopPeersWorkspaceData(
          myDevices: myDevices,
          sharedDevices: sharedDevices,
          myPeerId: _myPeerId,
          sessionsFor: KapiActiveSessionStore.instance.sessionsFor,
          thumbnailFor: KapiPeerThumbnailStore.instance.thumbnailFor,
          onRefresh: refreshAll,
          onConnectEntry: _connectEntry,
          onAction: _handleAction,
          onDisconnectSession: _disconnectSession,
          onReorderMyDevices: (draggedId, targetId) => _handleDragReorder(
            KapiPeerTabKind.myDevices,
            myDevices,
            draggedId,
            targetId,
          ),
          onReorderSharedDevices: (draggedId, targetId) => _handleDragReorder(
            KapiPeerTabKind.shared,
            sharedDevices,
            draggedId,
            targetId,
          ),
          allDevicesPanel: allDevicesPanel,
        ),
      );
    });
  }
}

/// Pure presentation widget for the KapiDesk desktop segmented device list panel
/// (Demo 3: UU thumbnail grid + mobile-aligned compact horizontal cards).
class KapiDesktopPeersPanelContent extends StatelessWidget {
  final List<KapiPeerTabKind> tabs;
  final KapiPeerTabKind activeTab;
  final Map<KapiPeerTabKind, int> tabCounts;
  final List<KapiPeerEntry> entries;
  final bool isGridView;
  final bool searchExpanded;
  final String searchQuery;
  final TextEditingController? searchController;
  final FocusNode? searchFocusNode;
  final bool isLoading;
  final String? errorMessage;
  final bool showRefresh;
  final int pendingPreLoginCount;
  final bool isSyncingPreLogin;
  final VoidCallback? onSyncPreLoginPeers;
  final VoidCallback? onDismissPreLoginPeers;
  final ValueChanged<KapiPeerTabKind> onSelectTab;
  final VoidCallback onToggleSearch;
  final ValueChanged<String> onSearchChanged;
  final VoidCallback onToggleViewMode;
  final VoidCallback? onRefresh;
  final KapiActiveSessionInfo? Function(String peerId)? activeSessionLookup;
  final List<KapiActiveSessionInfo> Function(String peerId)?
      activeSessionsLookup;
  final KapiPeerThumbnailMeta? Function(String peerId)? thumbnailLookup;
  final String myPeerId;
  final void Function(String draggedPeerId, String targetPeerId)?
      onReorderPeers;
  final ValueChanged<KapiPeerEntry> onConnect;
  final void Function(KapiPeerEntry entry, KapiPeerCardAction action) onAction;

  const KapiDesktopPeersPanelContent({
    Key? key,
    required this.tabs,
    required this.activeTab,
    this.tabCounts = const {},
    required this.entries,
    this.isGridView = true,
    this.searchExpanded = false,
    this.searchQuery = '',
    this.searchController,
    this.searchFocusNode,
    this.isLoading = false,
    this.errorMessage,
    this.showRefresh = false,
    this.pendingPreLoginCount = 0,
    this.isSyncingPreLogin = false,
    this.onSyncPreLoginPeers,
    this.onDismissPreLoginPeers,
    required this.onSelectTab,
    required this.onToggleSearch,
    required this.onSearchChanged,
    required this.onToggleViewMode,
    this.onRefresh,
    this.activeSessionLookup,
    this.activeSessionsLookup,
    this.thumbnailLookup,
    this.myPeerId = '',
    this.onReorderPeers,
    required this.onConnect,
    required this.onAction,
  }) : super(key: key);

  bool get _isZhUi =>
      kapiTranslate('Configure') == '配置' || kapiTranslate('Login') == '登录';

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    final isZh = _isZhUi;
    final filtered = filterKapiPeerEntries(entries, searchQuery);

    return Column(
      key: const Key('kapi_peers_panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Container(
                    key: const Key('kapi_peers_segmented_bar'),
                    padding: const EdgeInsets.all(2),
                    decoration: BoxDecoration(
                      color: p.subtle,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: p.border),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final tab in tabs) _buildPill(p, tab, isZh),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            if (searchExpanded) ...[
              SizedBox(
                width: 152,
                height: 28,
                child: TextField(
                  key: const Key('kapi_peers_search_input'),
                  controller: searchController,
                  focusNode: searchFocusNode,
                  onChanged: onSearchChanged,
                  style: TextStyle(fontSize: 12, color: p.textPrimary),
                  decoration: InputDecoration(
                    hintText: isZh ? '搜索设备' : 'Search',
                    hintStyle: TextStyle(fontSize: 11.5, color: p.textMuted),
                    filled: true,
                    fillColor: p.inputBg,
                    isDense: true,
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(7),
                      borderSide: BorderSide(color: p.borderStrong),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(7),
                      borderSide: BorderSide(color: p.accent, width: 1.2),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 5),
            ],
            _PeersToolIconBtn(
              key: const Key('kapi_peers_search_btn'),
              palette: p,
              icon: searchExpanded ? Icons.close_rounded : Icons.search_rounded,
              tooltip: isZh ? '搜索设备' : 'Search',
              active: searchExpanded,
              onPressed: onToggleSearch,
            ),
            if (showRefresh && onRefresh != null) ...[
              const SizedBox(width: 5),
              _PeersToolIconBtn(
                key: const Key('kapi_peers_refresh_btn'),
                palette: p,
                icon: Icons.refresh_rounded,
                tooltip: isZh ? '刷新' : kapiTranslate('Refresh'),
                onPressed: onRefresh!,
              ),
            ],
            const SizedBox(width: 5),
            _PeersToolIconBtn(
              key: const Key('kapi_peers_view_toggle_btn'),
              palette: p,
              icon: isGridView
                  ? Icons.grid_view_rounded
                  : Icons.view_agenda_outlined,
              tooltip: isZh
                  ? (isGridView ? '当前：桌面缩略图网格（点击切换横卡）' : '当前：手机同款横卡（点击切换缩略图）')
                  : (isGridView ? 'Thumbnail grid view' : 'Compact list view'),
              onPressed: onToggleViewMode,
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (activeTab == KapiPeerTabKind.myDevices &&
            pendingPreLoginCount > 0) ...[
          Container(
            key: const Key('kapi_prelogin_sync_banner'),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: p.subtle,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: p.border),
            ),
            child: Row(
              children: [
                Icon(Icons.devices_other_rounded, size: 15, color: p.accent),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    isZh
                        ? '检测到本机有 $pendingPreLoginCount 台登录前连接过的设备'
                        : '$pendingPreLoginCount pre-login local device(s) found',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: p.textPrimary),
                  ),
                ),
                const SizedBox(width: 8),
                TextButton(
                  key: const Key('kapi_prelogin_sync_dismiss_btn'),
                  onPressed: isSyncingPreLogin ? null : onDismissPreLoginPeers,
                  style: TextButton.styleFrom(
                    foregroundColor: p.textSecondary,
                    minimumSize: const Size(0, 26),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  child: Text(
                    isZh ? '仅留本机' : 'Keep Local',
                    style: const TextStyle(fontSize: 11.5),
                  ),
                ),
                const SizedBox(width: 4),
                ElevatedButton(
                  key: const Key('kapi_prelogin_sync_confirm_btn'),
                  onPressed: isSyncingPreLogin ? null : onSyncPreLoginPeers,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: p.accent,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    minimumSize: const Size(0, 26),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  child: Text(
                    isSyncingPreLogin
                        ? (isZh ? '同步中…' : 'Syncing…')
                        : (isZh ? '同步到账号' : 'Sync to Account'),
                    style: const TextStyle(fontSize: 11.5),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
        Expanded(
          child: _buildBody(
            p,
            filtered,
            isZh,
            Theme.of(context).brightness == Brightness.dark,
          ),
        ),
      ],
    );
  }

  Widget _buildPill(KapiDesktopPalette p, KapiPeerTabKind tab, bool isZh) {
    final selected = tab == activeTab;
    final count = tabCounts[tab];
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: Key('kapi_peers_tab_${tab.name}'),
        borderRadius: BorderRadius.circular(6),
        onTap: () => onSelectTab(tab),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
          decoration: selected
              ? BoxDecoration(
                  color: p.surface,
                  borderRadius: BorderRadius.circular(6),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.08),
                      blurRadius: 2,
                      offset: const Offset(0, 1),
                    ),
                  ],
                )
              : null,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                kapiPeerTabLabel(tab, isZh: isZh),
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? p.textPrimary : p.textSecondary,
                ),
              ),
              if (count != null && count > 0) ...[
                const SizedBox(width: 5),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 5.5, vertical: 0.5),
                  decoration: BoxDecoration(
                    color: selected ? p.accentSoft : p.border.withOpacity(0.55),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '$count',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: selected ? p.accentText : p.textSecondary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBody(
    KapiDesktopPalette p,
    List<KapiPeerEntry> filtered,
    bool isZh,
    bool isDark,
  ) {
    if (isLoading) {
      return Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2, color: p.accent),
        ),
      );
    }

    if (errorMessage != null && errorMessage!.trim().isNotEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              errorMessage!,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: p.textSecondary),
            ),
            if (onRefresh != null) ...[
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: onRefresh,
                style: OutlinedButton.styleFrom(
                  foregroundColor: p.accentText,
                  side: BorderSide(color: p.borderStrong),
                  minimumSize: const Size(0, 28),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                child: Text(
                  isZh ? '重试' : kapiTranslate('Retry'),
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ],
          ],
        ),
      );
    }

    if (filtered.isEmpty) {
      return Center(
        key: const Key('kapi_peers_empty_state'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: p.subtle,
                borderRadius: BorderRadius.circular(11),
              ),
              alignment: Alignment.center,
              child: Icon(
                Icons.desktop_mac_outlined,
                size: 20,
                color: p.textMuted,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              kapiPeerEmptyLabel(
                activeTab,
                isZh: isZh,
                hasSearchQuery: searchQuery.trim().isNotEmpty,
              ),
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: p.textMuted,
              ),
            ),
          ],
        ),
      );
    }

    final canReorder = onReorderPeers != null && searchQuery.trim().isEmpty;

    if (!isGridView) {
      return ListView.separated(
        key: const Key('kapi_peers_list_view'),
        itemCount: filtered.length,
        separatorBuilder: (_, __) => const SizedBox(height: 8),
        itemBuilder: (_, idx) => _wrapDraggableCard(
          p: p,
          entry: filtered[idx],
          enabled: canReorder && !filtered[idx].isSelf,
          filtered: filtered,
          idx: idx,
          child: _buildCompactHorizontalCard(
            p,
            filtered[idx],
            isZh,
            isDark,
            filtered: filtered,
            idx: idx,
            canReorder: canReorder,
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final crossAxisCount = constraints.maxWidth >= 820
            ? 3
            : (constraints.maxWidth >= 460 ? 2 : 1);
        return GridView.builder(
          key: const Key('kapi_peers_grid_view'),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: crossAxisCount,
            crossAxisSpacing: 12,
            mainAxisSpacing: 12,
            mainAxisExtent: 176,
          ),
          itemCount: filtered.length,
          itemBuilder: (_, idx) => _wrapDraggableCard(
            p: p,
            entry: filtered[idx],
            enabled: canReorder && !filtered[idx].isSelf,
            filtered: filtered,
            idx: idx,
            child: _buildThumbnailGridCard(
              p,
              filtered[idx],
              isZh,
              isDark,
              filtered: filtered,
              idx: idx,
              canReorder: canReorder,
            ),
          ),
        );
      },
    );
  }

  Widget _wrapDraggableCard({
    required KapiDesktopPalette p,
    required KapiPeerEntry entry,
    required bool enabled,
    required List<KapiPeerEntry> filtered,
    required int idx,
    required Widget child,
  }) {
    if (!enabled) return child;
    final peerId = entry.peer.id;
    return DragTarget<String>(
      onWillAcceptWithDetails: (details) {
        final cleanDragged = trimID(details.data);
        final cleanTarget = trimID(peerId);
        if (cleanDragged.isEmpty || cleanDragged == cleanTarget) return false;
        final dragged =
            filtered.firstWhereOrNull((e) => trimID(e.peer.id) == cleanDragged);
        if (dragged == null || dragged.isSelf || entry.isSelf) return false;
        return true;
      },
      onAcceptWithDetails: (details) {
        onReorderPeers?.call(details.data, peerId);
      },
      builder: (context, candidateData, _) {
        final isHoveredTarget = candidateData.isNotEmpty;
        final highlighted = isHoveredTarget
            ? DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(13),
                  border: Border.all(color: p.accent, width: 2),
                ),
                child: child,
              )
            : child;
        return LongPressDraggable<String>(
          data: peerId,
          delay: const Duration(milliseconds: 220),
          feedback: Material(
            color: Colors.transparent,
            child: Opacity(
              opacity: 0.9,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: p.surface,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: p.accent, width: 1.5),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x33000000),
                      blurRadius: 14,
                      offset: Offset(0, 6),
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.drag_indicator_rounded,
                        size: 16, color: p.accent),
                    const SizedBox(width: 6),
                    Text(
                      entry.displayTitle,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          childWhenDragging: Opacity(opacity: 0.45, child: highlighted),
          child: highlighted,
        );
      },
    );
  }

  bool _canMoveStep(List<KapiPeerEntry> filtered, int idx, int delta) {
    final targetIdx = idx + delta;
    if (targetIdx < 0 || targetIdx >= filtered.length) return false;
    final current = filtered[idx];
    final target = filtered[targetIdx];
    if (current.isSelf || target.isSelf) return false;
    return true;
  }

  /// Demo 3 default desktop view: UU-inspired desktop screen thumbnail preview card
  /// with hover quick actions, star pinning, takeover highlight, and footer controls.
  List<KapiActiveSessionInfo> _sessionsForPeer(String peerId) {
    if (activeSessionsLookup != null) {
      return activeSessionsLookup!(peerId);
    }
    final single = activeSessionLookup?.call(peerId);
    return single != null ? <KapiActiveSessionInfo>[single] : const [];
  }

  Widget _buildThumbnailGridCard(
    KapiDesktopPalette p,
    KapiPeerEntry entry,
    bool isZh,
    bool isDark, {
    required List<KapiPeerEntry> filtered,
    required int idx,
    required bool canReorder,
  }) {
    final peer = entry.peer;
    final activeSessions = _sessionsForPeer(peer.id);
    final activeSession =
        activeSessions.isNotEmpty ? activeSessions.first : null;
    final sessionCount = activeSessions.length;
    final thumbMeta = thumbnailLookup?.call(peer.id);
    final isLocalControlled = sessionCount == 1 &&
        (activeSession?.isControlledByLocalPeer(myPeerId) ?? false);
    final isSelfOtherDevice = activeSession != null &&
        (sessionCount > 1 ||
            (activeSession.isSelfAccount && !isLocalControlled));
    final onlineColor =
        isDark ? const Color(0xFF22C55E) : const Color(0xFF16A34A);

    final borderColor = isSelfOtherDevice
        ? const Color(0xFF2563EB)
        : (isLocalControlled ? const Color(0xFF0F766E) : p.border);
    final borderWidth = (isSelfOtherDevice || isLocalControlled) ? 1.5 : 1.0;

    return _KapiHoverablePeerCard(
      key: Key('kapi_peer_card_${peer.id}'),
      palette: p,
      borderColor: borderColor,
      borderWidth: borderWidth,
      highlightGlow: isSelfOtherDevice
          ? const Color(0xFF2563EB).withOpacity(isDark ? 0.24 : 0.14)
          : null,
      builder: (context, hovered) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Top 92px Desktop Screen Thumbnail Stage
            SizedBox(
              height: 92,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onDoubleTap: () => onConnect(entry),
                    child: KapiPeerThumbnailPreview(
                      key: Key('kapi_peer_thumb_${peer.id}'),
                      platform: peer.platform,
                      meta: thumbMeta,
                      online: entry.online || entry.isProbingOnline,
                      isDark: isDark,
                      compact: false,
                    ),
                  ),
                  // Subtle bottom scrim for legibility
                  const IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Color(0x28000000),
                            Color(0x00000000),
                            Color(0x40000000),
                          ],
                        ),
                      ),
                    ),
                  ),
                  // Top-left status pill (keeps exact dot/label test keys)
                  Positioned(
                    left: 8,
                    top: 7,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 2.5),
                      decoration: BoxDecoration(
                        color: const Color(0xCC0F172A),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            key: Key('kapi_peer_status_dot_${peer.id}'),
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: entry.online ? onlineColor : p.textMuted,
                            ),
                          ),
                          const SizedBox(width: 4.5),
                          Text(
                            entry.online
                                ? (isZh ? '在线' : 'Online')
                                : (entry.isProbingOnline
                                    ? (isZh ? '检测中' : 'Checking')
                                    : (isZh ? '离线' : 'Offline')),
                            key: Key('kapi_peer_status_label_${peer.id}'),
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: entry.online
                                  ? Colors.white
                                  : const Color(0xFFCBD5E1),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  // Hover quick action overlay (UU-style instant connect + file transfer)
                  if (hovered)
                    Positioned.fill(
                      child: Container(
                        color: const Color(0x660F172A),
                        alignment: Alignment.center,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            ElevatedButton.icon(
                              onPressed: () => onConnect(entry),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: isSelfOtherDevice
                                    ? const Color(0xFF2563EB)
                                    : (isLocalControlled
                                        ? const Color(0xFF0F766E)
                                        : p.accent),
                                foregroundColor: Colors.white,
                                elevation: 0,
                                minimumSize: const Size(0, 28),
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 11),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(7),
                                ),
                              ),
                              icon: Icon(
                                isSelfOtherDevice
                                    ? Icons.swap_horiz_rounded
                                    : Icons.play_arrow_rounded,
                                size: 14,
                              ),
                              label: Text(
                                isLocalControlled
                                    ? (isZh ? '切回画面' : 'Resume')
                                    : (isSelfOtherDevice
                                        ? (isZh ? '一键接管' : 'Take over')
                                        : (isZh
                                            ? '远程控制'
                                            : kapiTranslate('Connect'))),
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Tooltip(
                              message:
                                  isZh ? '传输文件' : kapiTranslate('Transfer file'),
                              child: Material(
                                color: Colors.white.withOpacity(0.18),
                                borderRadius: BorderRadius.circular(7),
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(7),
                                  onTap: () => onAction(
                                      entry, KapiPeerCardAction.fileTransfer),
                                  child: const SizedBox(
                                    width: 28,
                                    height: 28,
                                    child: Icon(
                                      Icons.folder_outlined,
                                      size: 14.5,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
            // Bottom Info + Controls Footer
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(11, 8, 10, 8),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            entry.displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: p.textPrimary,
                            ),
                          ),
                        ),
                        if (entry.tag.isNotEmpty) ...[
                          const SizedBox(width: 5),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 96),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: p.accentSoft,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                entry.tag,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: p.accentText,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    Row(
                      children: [
                        Expanded(
                          child: activeSession != null
                              ? KapiActiveSessionBadge(
                                  key: Key('kapi_peer_active_badge_${peer.id}'),
                                  session: activeSession,
                                  myPeerId: myPeerId,
                                  isZh: isZh,
                                  compact: true,
                                  sessionCount: sessionCount,
                                )
                              : Text(
                                  kapiFriendlyPlatformLabel(
                                    peer.platform,
                                    isZh: isZh,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: p.textMuted,
                                  ),
                                ),
                        ),
                        const SizedBox(width: 6),
                        _buildConnectCta(
                          p: p,
                          entry: entry,
                          isZh: isZh,
                          isLocalControlled: isLocalControlled,
                          isSelfOtherDevice: isSelfOtherDevice,
                        ),
                        const SizedBox(width: 4),
                        _buildMoreMenuButton(
                          p: p,
                          entry: entry,
                          isZh: isZh,
                          canMoveUp: canReorder && _canMoveStep(filtered, idx, -1),
                          canMoveDown:
                              canReorder && _canMoveStep(filtered, idx, 1),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// Mobile-aligned compact horizontal device card (`手机同款紧凑横卡`),
  /// mirroring `mobile_home_peers.dart` with mini thumbnail, status, takeover badge & CTA.
  Widget _buildCompactHorizontalCard(
    KapiDesktopPalette p,
    KapiPeerEntry entry,
    bool isZh,
    bool isDark, {
    required List<KapiPeerEntry> filtered,
    required int idx,
    required bool canReorder,
  }) {
    final peer = entry.peer;
    final activeSessions = _sessionsForPeer(peer.id);
    final activeSession =
        activeSessions.isNotEmpty ? activeSessions.first : null;
    final sessionCount = activeSessions.length;
    final thumbMeta = thumbnailLookup?.call(peer.id);
    final isLocalControlled = sessionCount == 1 &&
        (activeSession?.isControlledByLocalPeer(myPeerId) ?? false);
    final isSelfOtherDevice = activeSession != null &&
        (sessionCount > 1 ||
            (activeSession.isSelfAccount && !isLocalControlled));
    final onlineColor =
        isDark ? const Color(0xFF22C55E) : const Color(0xFF16A34A);
    final borderColor = isSelfOtherDevice
        ? const Color(0xFF2563EB)
        : (isLocalControlled ? const Color(0xFF0F766E) : p.border);
    final borderWidth = (isSelfOtherDevice || isLocalControlled) ? 1.5 : 1.0;

    return _KapiHoverablePeerCard(
      key: Key('kapi_peer_card_${peer.id}'),
      palette: p,
      borderColor: borderColor,
      borderWidth: borderWidth,
      highlightGlow: isSelfOtherDevice
          ? const Color(0xFF2563EB).withOpacity(isDark ? 0.24 : 0.14)
          : null,
      builder: (context, _) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
          child: Row(
            children: [
              // Left 80x50 mini desktop thumbnail + info double-tap area
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onDoubleTap: () => onConnect(entry),
                  child: Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(7),
                        child: SizedBox(
                          width: 80,
                          height: 50,
                          child: KapiPeerThumbnailPreview(
                            key: Key('kapi_peer_thumb_${peer.id}'),
                            platform: peer.platform,
                            meta: thumbMeta,
                            online: entry.online || entry.isProbingOnline,
                            isDark: isDark,
                            compact: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    entry.displayTitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: p.textPrimary,
                                    ),
                                  ),
                                ),
                                if (entry.tag.isNotEmpty) ...[
                                  const SizedBox(width: 6),
                                  Flexible(
                                    flex: 0,
                                    child: ConstrainedBox(
                                      constraints:
                                          const BoxConstraints(maxWidth: 112),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 1.5,
                                        ),
                                        decoration: BoxDecoration(
                                          color: p.accentSoft,
                                          borderRadius:
                                              BorderRadius.circular(999),
                                        ),
                                        child: Text(
                                          entry.tag,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 10,
                                            fontWeight: FontWeight.w600,
                                            color: p.accentText,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 5),
                            Row(
                              children: [
                                Container(
                                  key: Key('kapi_peer_status_dot_${peer.id}'),
                                  width: 7,
                                  height: 7,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color:
                                        entry.online ? onlineColor : p.textMuted,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  entry.online
                                      ? (isZh ? '在线' : 'Online')
                                      : (entry.isProbingOnline
                                          ? (isZh ? '检测中' : 'Checking')
                                          : (isZh ? '离线' : 'Offline')),
                                  key: Key('kapi_peer_status_label_${peer.id}'),
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: entry.online
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                    color:
                                        entry.online ? onlineColor : p.textMuted,
                                  ),
                                ),
                                const SizedBox(width: 7),
                                if (activeSession != null)
                                  Flexible(
                                    child: KapiActiveSessionBadge(
                                      key: Key(
                                          'kapi_peer_active_badge_${peer.id}'),
                                      session: activeSession,
                                      myPeerId: myPeerId,
                                      isZh: isZh,
                                      compact: true,
                                      sessionCount: sessionCount,
                                    ),
                                  )
                                else
                                  Flexible(
                                    child: Text(
                                      kapiFriendlyPlatformLabel(
                                        peer.platform,
                                        isZh: isZh,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: p.textMuted,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _buildConnectCta(
                p: p,
                entry: entry,
                isZh: isZh,
                isLocalControlled: isLocalControlled,
                isSelfOtherDevice: isSelfOtherDevice,
              ),
              const SizedBox(width: 4),
              _buildMoreMenuButton(
                p: p,
                entry: entry,
                isZh: isZh,
                canMoveUp: canReorder && _canMoveStep(filtered, idx, -1),
                canMoveDown: canReorder && _canMoveStep(filtered, idx, 1),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildConnectCta({
    required KapiDesktopPalette p,
    required KapiPeerEntry entry,
    required bool isZh,
    required bool isLocalControlled,
    required bool isSelfOtherDevice,
  }) {
    final peer = entry.peer;
    return SizedBox(
      height: 27,
      child: ElevatedButton(
        key: Key('kapi_peer_connect_${peer.id}'),
        onPressed: () => onConnect(entry),
        style: ElevatedButton.styleFrom(
          backgroundColor: isSelfOtherDevice
              ? const Color(0xFF2563EB)
              : (isLocalControlled ? const Color(0xFF0F766E) : p.accent),
          foregroundColor: Colors.white,
          elevation: 0,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          minimumSize: const Size(0, 27),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(7),
          ),
        ),
        child: Text(
          isLocalControlled
              ? (isZh ? '切回画面' : 'Resume')
              : (isSelfOtherDevice
                  ? (isZh ? '一键接管' : 'Take over')
                  : (isZh ? '连接' : kapiTranslate('Connect'))),
          style: const TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  Widget _buildMoreMenuButton({
    required KapiDesktopPalette p,
    required KapiPeerEntry entry,
    required bool isZh,
    required bool canMoveUp,
    required bool canMoveDown,
  }) {
    final peer = entry.peer;
    final items = _buildPeerMenuItems(
      p,
      entry,
      isZh,
      canMoveUp: canMoveUp,
      canMoveDown: canMoveDown,
    );
    if (items.isEmpty) {
      return const SizedBox.shrink();
    }
    return PopupMenuButton<KapiPeerCardAction>(
      key: Key('kapi_peer_menu_${peer.id}'),
      tooltip: isZh ? '更多操作' : 'More',
      color: p.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      padding: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: p.border),
      ),
      onSelected: (action) => onAction(entry, action),
      itemBuilder: (_) => items,
      child: Container(
        width: 26,
        height: 27,
        decoration: BoxDecoration(
          color: p.subtle,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(color: p.border),
        ),
        child: Icon(
          Icons.more_vert_rounded,
          size: 14,
          color: p.textSecondary,
        ),
      ),
    );
  }

  List<PopupMenuEntry<KapiPeerCardAction>> _buildPeerMenuItems(
    KapiDesktopPalette p,
    KapiPeerEntry entry,
    bool isZh, {
    bool canMoveUp = false,
    bool canMoveDown = false,
  }) {
    PopupMenuItem<KapiPeerCardAction> item(
      KapiPeerCardAction value,
      String label, {
      Color? color,
    }) {
      return PopupMenuItem<KapiPeerCardAction>(
        value: value,
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Text(
          label,
          style: TextStyle(fontSize: 12.5, color: color ?? p.textPrimary),
        ),
      );
    }

    final actionItems = <PopupMenuEntry<KapiPeerCardAction>>[
      if (!entry.isSelf)
        item(
          KapiPeerCardAction.fileTransfer,
          isZh ? '传输文件' : kapiTranslate('Transfer file'),
        ),
      if (entry.canShare)
        item(
          KapiPeerCardAction.shareDevice,
          isZh ? '共享给同事' : 'Share with colleague',
        ),
      if (entry.canAddToMyDevices)
        item(
          KapiPeerCardAction.addToMyDevices,
          isZh ? '保存到我的设备' : 'Add to My Devices',
        ),
      if (canMoveUp)
        item(
          KapiPeerCardAction.moveUp,
          isZh ? '上移一位' : 'Move up',
        ),
      if (canMoveDown)
        item(
          KapiPeerCardAction.moveDown,
          isZh ? '下移一位' : 'Move down',
        ),
      if (entry.canRename)
        item(KapiPeerCardAction.rename, isZh ? '重命名' : kapiTranslate('Rename')),
      if (entry.hasSavedPassword)
        item(
          KapiPeerCardAction.forgetPassword,
          isZh ? '忘记密码' : kapiTranslate('Forget Password'),
        ),
      if (entry.canUnbind || entry.canRemove) const PopupMenuDivider(height: 8),
      if (entry.canUnbind)
        item(
          KapiPeerCardAction.unbindDevice,
          isZh ? '解绑设备' : 'Unbind device',
          color: p.danger,
        ),
      if (entry.canRemove)
        item(
          KapiPeerCardAction.remove,
          isZh ? '移除' : kapiTranslate('Remove'),
          color: p.danger,
        ),
    ];

    return [
      ...buildKapiDesktopPeerIdMenuHeaderEntries(
        p,
        entry.peer.id,
        hasFollowingItems: actionItems.isNotEmpty,
        key: const Key('kapi_peer_menu_item_copyId'),
      ),
      ...actionItems,
    ];
  }
}

/// Builds the persistent top `ID  xxx xxx xxx  [copy]` header entry (plus
/// trailing divider when other actions follow) for desktop peer overflow menus,
/// matching mobile `buildMobilePeerPopupMenuEntries` 1:1.
List<PopupMenuEntry<KapiPeerCardAction>> buildKapiDesktopPeerIdMenuHeaderEntries(
  KapiDesktopPalette p,
  String peerId, {
  required bool hasFollowingItems,
  Key? key,
}) {
  final peerIdDisplay = formatID(peerId).trim();
  if (peerIdDisplay.isEmpty) {
    return const <PopupMenuEntry<KapiPeerCardAction>>[];
  }
  return <PopupMenuEntry<KapiPeerCardAction>>[
    PopupMenuItem<KapiPeerCardAction>(
      key: key ?? const Key('kapi_peer_menu_item_copyId'),
      value: KapiPeerCardAction.copyId,
      height: 34,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'ID',
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: p.textMuted,
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              peerIdDisplay,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: p.textPrimary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(width: 10),
          Icon(
            Icons.copy_rounded,
            size: 14,
            color: p.textMuted,
          ),
        ],
      ),
    ),
    if (hasFollowingItems) const PopupMenuDivider(height: 8),
  ];
}

class _KapiHoverablePeerCard extends StatefulWidget {
  final KapiDesktopPalette palette;
  final Color borderColor;
  final double borderWidth;
  final Color? highlightGlow;
  final Widget Function(BuildContext context, bool hovered) builder;

  const _KapiHoverablePeerCard({
    Key? key,
    required this.palette,
    required this.borderColor,
    required this.borderWidth,
    this.highlightGlow,
    required this.builder,
  }) : super(key: key);

  @override
  State<_KapiHoverablePeerCard> createState() => _KapiHoverablePeerCardState();
}

class _KapiHoverablePeerCardState extends State<_KapiHoverablePeerCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        decoration: BoxDecoration(
          color: p.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: _hovered && widget.borderWidth == 1.0
                ? p.accent.withOpacity(0.45)
                : widget.borderColor,
            width: widget.borderWidth,
          ),
          boxShadow: [
            if (widget.highlightGlow != null)
              BoxShadow(
                color: widget.highlightGlow!,
                blurRadius: 12,
                offset: const Offset(0, 3),
              )
            else if (_hovered)
              BoxShadow(
                color: Colors.black.withOpacity(0.08),
                blurRadius: 12,
                offset: const Offset(0, 4),
              ),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: widget.builder(context, _hovered),
      ),
    );
  }
}

/// Renders either the cached local remote-desktop JPEG screenshot from
/// [KapiPeerThumbnailStore] or a clean, OS-tinted desktop mockup placeholder.
class KapiPeerThumbnailPreview extends StatelessWidget {
  final String platform;
  final KapiPeerThumbnailMeta? meta;
  final bool online;
  final bool isDark;
  final bool compact;
  final bool showCenterEmblem;

  const KapiPeerThumbnailPreview({
    Key? key,
    required this.platform,
    required this.meta,
    required this.online,
    required this.isDark,
    required this.compact,
    this.showCenterEmblem = true,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    if (meta != null && meta!.filePath.isNotEmpty) {
      return Image(
        key: ValueKey('thumb_${meta!.peerKey}'),
        image: KapiVersionedFileImage(
          File(meta!.filePath),
          version: meta!.version,
        ),
        fit: BoxFit.cover,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
        frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
          if (wasSynchronouslyLoaded || frame != null) {
            return child;
          }
          return _buildOsFallback();
        },
        errorBuilder: (_, __, ___) => _buildOsFallback(),
      );
    }
    return _buildOsFallback();
  }

  Widget _buildOsFallback() {
    final lower = platform.toLowerCase();
    final List<Color> gradientColors;
    final IconData osIcon;
    final String osLabel;
    if (lower.contains('mac') || lower.contains('darwin')) {
      gradientColors = online
          ? (isDark
              ? const [Color(0xFF1E293B), Color(0xFF312E81)]
              : const [Color(0xFF334155), Color(0xFF3B82F6)])
          : const [Color(0xFF334155), Color(0xFF1E293B)];
      osIcon = Icons.laptop_mac_rounded;
      osLabel = 'macOS';
    } else if (lower.contains('win')) {
      gradientColors = online
          ? (isDark
              ? const [Color(0xFF0F2942), Color(0xFF1D4ED8)]
              : const [Color(0xFF1E3A8A), Color(0xFF0284C7)])
          : const [Color(0xFF334155), Color(0xFF1E293B)];
      osIcon = Icons.desktop_windows_rounded;
      osLabel = 'Windows';
    } else if (lower.contains('linux') || lower.contains('ubuntu')) {
      gradientColors = online
          ? (isDark
              ? const [Color(0xFF132A2E), Color(0xFF0F766E)]
              : const [Color(0xFF1E293B), Color(0xFF0D9488)])
          : const [Color(0xFF334155), Color(0xFF1E293B)];
      osIcon = Icons.terminal_rounded;
      osLabel = 'Linux';
    } else if (lower.contains('android') || lower.contains('ios')) {
      gradientColors = online
          ? const [Color(0xFF1E293B), Color(0xFF2563EB)]
          : const [Color(0xFF334155), Color(0xFF1E293B)];
      osIcon = Icons.smartphone_rounded;
      osLabel = lower.contains('ios') ? 'iOS' : 'Android';
    } else {
      gradientColors = online
          ? const [Color(0xFF1E293B), Color(0xFF3B82F6)]
          : const [Color(0xFF334155), Color(0xFF1E293B)];
      osIcon = Icons.computer_rounded;
      osLabel = 'Desktop';
    }

    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: gradientColors,
        ),
      ),
      child: Stack(
        children: [
          // Subtle desktop wallpaper window accent
          if (!compact)
            Positioned(
              right: -12,
              bottom: -10,
              child: Container(
                width: 82,
                height: 54,
                decoration: BoxDecoration(
                  color: Colors.white.withOpacity(0.08),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.white.withOpacity(0.14)),
                ),
              ),
            ),
          if (showCenterEmblem)
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    osIcon,
                    size: compact ? 20 : 24,
                    color: Colors.white.withOpacity(online ? 0.9 : 0.5),
                  ),
                  if (!compact) ...[
                    const SizedBox(height: 3),
                    Text(
                      osLabel,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 0.4,
                        color: Colors.white.withOpacity(online ? 0.72 : 0.45),
                      ),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _PeersToolIconBtn extends StatelessWidget {
  final KapiDesktopPalette palette;
  final IconData icon;
  final String tooltip;
  final bool active;
  final VoidCallback onPressed;

  const _PeersToolIconBtn({
    Key? key,
    required this.palette,
    required this.icon,
    required this.tooltip,
    this.active = false,
    required this.onPressed,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: active ? palette.accentSoft : palette.subtle,
        borderRadius: BorderRadius.circular(7),
        child: InkWell(
          borderRadius: BorderRadius.circular(7),
          onTap: onPressed,
          child: Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(7),
              border: Border.all(
                color: active ? palette.accent.withOpacity(0.4) : palette.border,
              ),
            ),
            child: Icon(
              icon,
              size: 14.5,
              color: active ? palette.accentText : palette.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}
