import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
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
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

enum KapiPeerTabKind { myDevices, shared, recent, favorites, lan }

enum KapiPeerCardAction {
  connect,
  fileTransfer,
  shareDevice,
  toggleFavorite,
  addToMyDevices,
  rename,
  forgetPassword,
  unbindDevice,
  remove,
}

@immutable
class KapiPeerEntry {
  final Peer peer;
  final PeerTabIndex sourceTab;
  final String tag;
  final bool? _onlineOverride;
  final bool isSelf;
  final bool isFavorite;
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
    this.isSelf = false,
    this.isFavorite = false,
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

  String get displayTitle {
    if (peer.alias.trim().isNotEmpty) return peer.alias.trim();
    if (peer.hostname.trim().isNotEmpty) return peer.hostname.trim();
    if (peer.username.trim().isNotEmpty) return peer.username.trim();
    return formatID(peer.id);
  }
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
/// device panel.
///
/// - Logged-in users see a compact 3-tab structure (`我的设备`, `共享设备`,
///   `最近`), where favorites pin to the top of each list and `最近` merges
///   local favorites, recent sessions, and LAN discovery.
/// - Unlogged users see `最近` (with favorites pinned first) and `局域网`
///   (when discovery is enabled).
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
    tabs.add(KapiPeerTabKind.recent);
    if (tabs.length == 1 && discoveryEnabled) {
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
    case KapiPeerTabKind.favorites:
      return isZh ? '收藏' : 'Favorites';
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
    case KapiPeerTabKind.favorites:
      return isZh ? '暂无收藏设备' : 'No favorite devices';
    case KapiPeerTabKind.lan:
      return isZh ? '未发现局域网设备' : 'No LAN devices found';
  }
}

/// Live macOS device panel that binds to RustDesk's `recentPeersModel`,
/// `favoritePeersModel`, `lanPeersModel`, `abModel`, and `groupModel`.
class KapiDesktopPeersPanel extends StatefulWidget {
  final String myId;

  const KapiDesktopPeersPanel({
    Key? key,
    required this.myId,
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
  bool _windowActive = true;
  Set<String> _favoriteIds = const <String>{};
  final Map<String, bool> _onlineOverrides = <String, bool>{};
  Set<String> _lastQueriedIds = const <String>{};
  String _myPeerId = '';

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    gFFI.recentPeersModel.addListener(_onPeersModelChanged);
    gFFI.favoritePeersModel.addListener(_onPeersModelChanged);
    gFFI.lanPeersModel.addListener(_onPeersModelChanged);
    gFFI.abModel.peersModel.addListener(_onPeersModelChanged);
    gFFI.groupModel.peersModel.addListener(_onPeersModelChanged);
    gFFI.abModel.addPeerUpdateListener(_abListenerKey, _onCloudPeersUpdated);
    gFFI.groupModel
        .addPeerUpdateListener(_groupListenerKey, _onCloudPeersUpdated);
    KapiActiveSessionStore.instance.addListener(_onActiveSessionsChanged);
    KapiActiveSessionStore.instance.acquirePolling();
    _myPeerId = trimID(widget.myId.trim());
    unawaited(bind.mainGetMyId().then((id) {
      final clean = trimID(id.trim());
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
      _loadFavoritesCache();
      _loadTabData(_activeTab, forceCloud: false);
      bind.mainLoadRecentPeers();
      bind.mainLoadFavPeers();
      _queryVisibleOnlines(force: true);
    });

    _onlineTimer = Timer.periodic(const Duration(seconds: 6), (_) {
      if (!_windowActive || !mounted) return;
      _queryVisibleOnlines(force: true);
    });
  }

  @override
  void didUpdateWidget(covariant KapiDesktopPeersPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final updatedId = trimID(widget.myId.trim());
    if (updatedId.isNotEmpty && updatedId != _myPeerId) {
      _myPeerId = updatedId;
    }
  }

  @override
  void dispose() {
    _onlineTimer?.cancel();
    _loginWorker?.dispose();
    windowManager.removeListener(this);
    gFFI.recentPeersModel.removeListener(_onPeersModelChanged);
    gFFI.favoritePeersModel.removeListener(_onPeersModelChanged);
    gFFI.lanPeersModel.removeListener(_onPeersModelChanged);
    gFFI.abModel.peersModel.removeListener(_onPeersModelChanged);
    gFFI.groupModel.peersModel.removeListener(_onPeersModelChanged);
    gFFI.abModel.removePeerUpdateListener(_abListenerKey);
    gFFI.groupModel.removePeerUpdateListener(_groupListenerKey);
    KapiActiveSessionStore.instance.removeListener(_onActiveSessionsChanged);
    KapiActiveSessionStore.instance.releasePolling();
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
    _queryVisibleOnlines(force: true);
  }

  @override
  void onWindowBlur() {
    _windowActive = false;
    KapiActiveSessionStore.instance.setBackgrounded(true);
  }

  void _onActiveSessionsChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _handleOnlineEvent(Map<String, dynamic> evt) {
    if (applyKapiOnlineEvent(evt, _onlineOverrides) && mounted) {
      setState(() {});
    }
  }

  void _onPeersModelChanged() {
    if (!mounted) return;
    // Refresh from persistent mainGetFav() instead of overwriting _favoriteIds
    // with favoritePeersModel.peers, which omits cloud-only favorites.
    unawaited(_loadFavoritesCache());
    setState(() {});
    _queryVisibleOnlines();
  }

  void _onCloudPeersUpdated() {
    if (!mounted) return;
    setState(() {});
    _queryVisibleOnlines();
  }

  Future<void> _loadFavoritesCache() async {
    try {
      final favs = await bind.mainGetFav();
      if (!mounted) return;
      setState(() => _favoriteIds = favs.toSet());
    } catch (_) {}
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
        bind.mainLoadFavPeers();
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
      case KapiPeerTabKind.favorites:
        bind.mainLoadFavPeers();
        break;
      case KapiPeerTabKind.lan:
        bind.mainLoadLanPeers();
        bind.mainDiscover();
        break;
      case KapiPeerTabKind.myDevices:
        if (gFFI.userModel.isLogin) {
          unawaited(_pullMyDevices(force: forceCloud));
        }
        break;
      case KapiPeerTabKind.shared:
        if (gFFI.userModel.isLogin) {
          unawaited(_pullSharedSources(force: forceCloud));
        }
        break;
    }
    _queryVisibleOnlines(force: true);
    Future.delayed(const Duration(milliseconds: 250), () {
      if (mounted) _queryVisibleOnlines(force: true);
    });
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

  void _queryVisibleOnlines({bool force = false}) {
    final tabs = _visibleTabs(gFFI.userModel.isLogin);
    final activeTab = tabs.contains(_activeTab) ? _activeTab : tabs.first;
    final entries =
        _collectEntries(activeTab, _isZhUi, stateGlobal.svcStatus.value);
    final ids = <String>{
      for (final e in entries)
        if (e.peer.id.trim().isNotEmpty) e.peer.id.trim(),
    };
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
    final myCleanId = trimID(widget.myId);
    final isLoggedIn = gFFI.userModel.isLogin;
    final personalAb = _findPersonalAb();
    final personalIds =
        personalAb?.peers.map((p) => p.id).toSet() ?? const <String>{};

    bool isOnlineFor(Peer peer, bool isSelf) => resolveKapiPeerOnline(
          peer: peer,
          isSelf: isSelf,
          serviceStatus: svcStatus,
          onlineOverrides: _onlineOverrides,
        );

    switch (tab) {
      case KapiPeerTabKind.myDevices:
        if (personalAb == null) return const [];
        final sortedPeers = stablePinKapiPeers<Peer>(personalAb.peers, (peer) {
          final isSelf = myCleanId.isNotEmpty && trimID(peer.id) == myCleanId;
          if (isSelf) return 0;
          final isFav = _favoriteIds.contains(peer.id);
          if (isFav && peer.ownedByMe) return 1;
          if (isFav) return 2;
          if (peer.ownedByMe) return 3;
          return 4;
        });
        return sortedPeers.map((peer) {
          final isSelf = myCleanId.isNotEmpty && trimID(peer.id) == myCleanId;
          final tag = isSelf
              ? (isZh ? '本机' : 'This Mac')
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
            isSelf: isSelf,
            isFavorite: _favoriteIds.contains(peer.id),
            canAddToMyDevices: false,
            canShare: isLoggedIn && peer.ownedByMe,
            canUnbind: isLoggedIn && peer.ownedByMe,
            canRename: personalAb.canWrite(),
            canRemove: personalAb.canWrite(),
            hasSavedPassword: peer.hash.isNotEmpty,
          );
        }).toList(growable: false);

      case KapiPeerTabKind.shared:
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
            if (!seen.add(peer.id)) continue;
            final isSelf = myCleanId.isNotEmpty && trimID(peer.id) == myCleanId;
            final tag = peer.passwordlessScope == 'shared'
                ? (isZh ? '$baseTag · 免密' : '$baseTag · Direct')
                : baseTag;
            result.add(KapiPeerEntry(
              peer: peer,
              sourceTab: PeerTabIndex.ab,
              tag: tag,
              online: isOnlineFor(peer, isSelf),
              isSelf: isSelf,
              isFavorite: _favoriteIds.contains(peer.id),
              canAddToMyDevices: isLoggedIn &&
                  personalAb != null &&
                  personalAb.canWrite() &&
                  !personalIds.contains(peer.id),
              canRename: ab.canWrite(),
              canRemove: ab.canWrite(),
              sharedAbName: ab.name(),
              sharedDefaultPassword: defaultPw,
            ));
          }
        }
        for (final peer in gFFI.groupModel.peers) {
          if (!seen.add(peer.id)) continue;
          final isSelf = myCleanId.isNotEmpty && trimID(peer.id) == myCleanId;
          final tag = peer.device_group_name.trim().isNotEmpty
              ? peer.device_group_name.trim()
              : (peer.loginName.trim().isNotEmpty
                  ? peer.loginName.trim()
                  : (isZh ? '团队设备' : 'Team'));
          result.add(KapiPeerEntry(
            peer: peer,
            sourceTab: PeerTabIndex.group,
            tag: tag,
            online: isOnlineFor(peer, isSelf),
            isSelf: isSelf,
            isFavorite: _favoriteIds.contains(peer.id),
            canAddToMyDevices: isLoggedIn &&
                personalAb != null &&
                personalAb.canWrite() &&
                !personalIds.contains(peer.id),
          ));
        }
        return stablePinKapiPeers<KapiPeerEntry>(
          result,
          (entry) => entry.isFavorite ? 0 : 1,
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
        for (final peer in gFFI.favoritePeersModel.peers) {
          if (!seen.add(peer.id)) continue;
          final isSelf = myCleanId.isNotEmpty && trimID(peer.id) == myCleanId;
          merged.add(KapiPeerEntry(
            peer: peer,
            sourceTab: PeerTabIndex.fav,
            tag: isZh ? '收藏' : 'Favorite',
            online: isOnlineFor(peer, isSelf),
            isSelf: isSelf,
            isFavorite: true,
            canAddToMyDevices: isLoggedIn &&
                personalAb != null &&
                personalAb.canWrite() &&
                !personalIds.contains(peer.id),
            canRename: true,
            canRemove: true,
          ));
        }
        for (final peer in gFFI.recentPeersModel.peers) {
          if (!seen.add(peer.id)) continue;
          final isSelf = myCleanId.isNotEmpty && trimID(peer.id) == myCleanId;
          final isFav = _favoriteIds.contains(peer.id);
          merged.add(KapiPeerEntry(
            peer: peer,
            sourceTab: PeerTabIndex.recent,
            tag: isFav ? (isZh ? '收藏' : 'Favorite') : '',
            online: isOnlineFor(peer, isSelf),
            isSelf: isSelf,
            isFavorite: isFav,
            canAddToMyDevices: isLoggedIn &&
                personalAb != null &&
                personalAb.canWrite() &&
                !personalIds.contains(peer.id),
            canRename: true,
            canRemove: true,
          ));
        }
        if (mergeLan) {
          for (final peer in gFFI.lanPeersModel.peers) {
            if (!seen.add(peer.id)) continue;
            final isSelf = myCleanId.isNotEmpty && trimID(peer.id) == myCleanId;
            merged.add(KapiPeerEntry(
              peer: peer,
              sourceTab: PeerTabIndex.lan,
              tag: isZh ? '局域网' : 'LAN',
              online: isOnlineFor(peer, isSelf),
              isSelf: isSelf,
              isFavorite: _favoriteIds.contains(peer.id),
              canAddToMyDevices: personalAb != null &&
                  personalAb.canWrite() &&
                  !personalIds.contains(peer.id),
              canRemove: true,
            ));
          }
        }
        return merged;

      case KapiPeerTabKind.favorites:
        return gFFI.favoritePeersModel.peers.map((peer) {
          final isSelf = myCleanId.isNotEmpty && trimID(peer.id) == myCleanId;
          return KapiPeerEntry(
            peer: peer,
            sourceTab: PeerTabIndex.fav,
            tag: isZh ? '收藏' : 'Favorite',
            online: isOnlineFor(peer, isSelf),
            isSelf: isSelf,
            isFavorite: true,
            canAddToMyDevices: isLoggedIn &&
                personalAb != null &&
                personalAb.canWrite() &&
                !personalIds.contains(peer.id),
            canRename: true,
            canRemove: true,
          );
        }).toList(growable: false);

      case KapiPeerTabKind.lan:
        return gFFI.lanPeersModel.peers.map((peer) {
          final isSelf = myCleanId.isNotEmpty && trimID(peer.id) == myCleanId;
          return KapiPeerEntry(
            peer: peer,
            sourceTab: PeerTabIndex.lan,
            tag: isZh ? '局域网' : 'LAN',
            online: isOnlineFor(peer, isSelf),
            isSelf: isSelf,
            isFavorite: _favoriteIds.contains(peer.id),
            canAddToMyDevices: isLoggedIn &&
                personalAb != null &&
                personalAb.canWrite() &&
                !personalIds.contains(peer.id),
            canRemove: true,
          );
        }).toList(growable: false);
    }
  }

  Future<void> _connectEntry(
    KapiPeerEntry entry, {
    bool isFileTransfer = false,
  }) async {
    final peer = entry.peer;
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
      );
      return;
    }

    connectInPeerTab(
      context,
      peer,
      entry.sourceTab,
      isFileTransfer: isFileTransfer,
    );
  }

  Future<void> _handleAction(
    KapiPeerEntry entry,
    KapiPeerCardAction action,
  ) async {
    final peer = entry.peer;
    switch (action) {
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
      case KapiPeerCardAction.toggleFavorite:
        final favs = (await bind.mainGetFav()).toList();
        if (favs.contains(peer.id)) {
          favs.remove(peer.id);
        } else {
          favs.add(peer.id);
        }
        await bind.mainStoreFav(favs: favs);
        await bind.mainLoadFavPeers();
        await _loadFavoritesCache();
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
      bind.mainLoadFavPeers();
    }
  }

  Future<void> _removeEntry(KapiPeerEntry entry) async {
    final id = entry.peer.id;
    switch (entry.sourceTab) {
      case PeerTabIndex.recent:
      case PeerTabIndex.fav:
      case PeerTabIndex.lan:
        // In the converged `最近` tab, a local peer can exist simultaneously in
        // favorites, recent history, and LAN discovery; remove all matching
        // local records so one "移除" does not make the peer reappear below.
        final inFav = entry.sourceTab == PeerTabIndex.fav ||
            _favoriteIds.contains(id) ||
            gFFI.favoritePeersModel.peers.any((p) => p.id == id);
        final inRecent = entry.sourceTab == PeerTabIndex.recent ||
            gFFI.recentPeersModel.peers.any((p) => p.id == id);
        final inLan = entry.sourceTab == PeerTabIndex.lan ||
            gFFI.lanPeersModel.peers.any((p) => p.id == id);
        if (inFav) {
          final favs = (await bind.mainGetFav()).toList()..remove(id);
          await bind.mainStoreFav(favs: favs);
          await bind.mainLoadFavPeers();
          await _loadFavoritesCache();
        }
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
      final visibleIds = <String>{
        for (final e in entries)
          if (e.peer.id.trim().isNotEmpty) e.peer.id.trim(),
      };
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
      return KapiDesktopPeersPanelContent(
        tabs: tabs,
        activeTab: activeTab,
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
        onRefresh: () {
          unawaited(KapiActiveSessionStore.instance.refresh());
          _loadTabData(activeTab, forceCloud: true);
        },
        activeSessionLookup: KapiActiveSessionStore.instance.sessionFor,
        myPeerId: _myPeerId,
        onConnect: (entry) => unawaited(_connectEntry(entry)),
        onAction: (entry, action) => unawaited(_handleAction(entry, action)),
      );
    });
  }
}

/// Pure presentation widget for the macOS KapiDesk segmented device list panel.
/// Matches the approved `compare.html` lower device panel 1:1.
class KapiDesktopPeersPanelContent extends StatelessWidget {
  final List<KapiPeerTabKind> tabs;
  final KapiPeerTabKind activeTab;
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
  final String myPeerId;
  final ValueChanged<KapiPeerEntry> onConnect;
  final void Function(KapiPeerEntry entry, KapiPeerCardAction action) onAction;

  const KapiDesktopPeersPanelContent({
    Key? key,
    required this.tabs,
    required this.activeTab,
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
    this.myPeerId = '',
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
                  : Icons.view_list_rounded,
              tooltip: isZh ? '切换视图' : 'Toggle view',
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
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: Key('kapi_peers_tab_${tab.name}'),
        borderRadius: BorderRadius.circular(6),
        onTap: () => onSelectTab(tab),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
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
          child: Text(
            kapiPeerTabLabel(tab, isZh: isZh),
            style: TextStyle(
              fontSize: 12,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: selected ? p.textPrimary : p.textSecondary,
            ),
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

    if (!isGridView) {
      return ListView.separated(
        key: const Key('kapi_peers_list_view'),
        itemCount: filtered.length,
        separatorBuilder: (_, __) => const SizedBox(height: 8),
        itemBuilder: (_, idx) =>
            _buildDeviceCard(p, filtered[idx], isZh, isDark),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final crossAxisCount = constraints.maxWidth >= 460 ? 2 : 1;
        return GridView.builder(
          key: const Key('kapi_peers_grid_view'),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: crossAxisCount,
            crossAxisSpacing: 10,
            mainAxisSpacing: 10,
            mainAxisExtent: 64,
          ),
          itemCount: filtered.length,
          itemBuilder: (_, idx) =>
              _buildDeviceCard(p, filtered[idx], isZh, isDark),
        );
      },
    );
  }

  Widget _buildDeviceCard(
    KapiDesktopPalette p,
    KapiPeerEntry entry,
    bool isZh,
    bool isDark,
  ) {
    final peer = entry.peer;
    final activeSession = activeSessionLookup?.call(peer.id);
    final isLocalControlled =
        activeSession?.isControlledByLocalPeer(myPeerId) ?? false;
    final isSelfOtherDevice =
        activeSession != null && activeSession.isSelfAccount && !isLocalControlled;
    final onlineColor =
        isDark ? const Color(0xFF22C55E) : const Color(0xFF16A34A);
    return Container(
      key: Key('kapi_peer_card_${peer.id}'),
      decoration: BoxDecoration(
        color: p.windowBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.border),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      child: Row(
        children: [
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onDoubleTap: () => onConnect(entry),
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
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: p.textPrimary,
                          ),
                        ),
                      ),
                      if (entry.tag.isNotEmpty) ...[
                        const SizedBox(width: 5),
                        Flexible(
                          flex: 0,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 112),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1,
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
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 4),
                  Row(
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
                      const SizedBox(width: 5),
                      Text(
                        entry.online
                            ? (isZh ? '在线' : 'Online')
                            : (isZh ? '离线' : 'Offline'),
                        key: Key('kapi_peer_status_label_${peer.id}'),
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight:
                              entry.online ? FontWeight.w600 : FontWeight.w500,
                          color: entry.online ? onlineColor : p.textMuted,
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (activeSession != null)
                        Flexible(
                          child: KapiActiveSessionBadge(
                            key: Key('kapi_peer_active_badge_${peer.id}'),
                            session: activeSession,
                            myPeerId: myPeerId,
                            isZh: isZh,
                            compact: true,
                          ),
                        )
                      else
                        Flexible(
                          child: Text(
                            formatID(peer.id),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: p.textMuted,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            height: 27,
            child: ElevatedButton(
              key: Key('kapi_peer_connect_${peer.id}'),
              onPressed: () => onConnect(entry),
              style: ElevatedButton.styleFrom(
                backgroundColor: isSelfOtherDevice
                    ? const Color(0xFF2563EB)
                    : (isLocalControlled
                        ? const Color(0xFF0F766E)
                        : p.accent),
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
          ),
          const SizedBox(width: 4),
          PopupMenuButton<KapiPeerCardAction>(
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
            itemBuilder: (_) => _buildPeerMenuItems(p, entry, isZh),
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
          ),
        ],
      ),
    );
  }

  List<PopupMenuEntry<KapiPeerCardAction>> _buildPeerMenuItems(
    KapiDesktopPalette p,
    KapiPeerEntry entry,
    bool isZh,
  ) {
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

    return [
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
      item(
        KapiPeerCardAction.toggleFavorite,
        entry.isFavorite
            ? (isZh ? '取消收藏' : 'Remove favorite')
            : (isZh ? '收藏' : 'Favorite'),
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
