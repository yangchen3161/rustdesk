import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show lerpDouble;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' hide Dialog;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/kapi_device_manage_dialogs.dart';
import 'package:flutter_hbb/common/widgets/kapi_takeover_ui.dart';
import 'package:flutter_hbb/common/widgets/peer_card.dart';
import 'package:flutter_hbb/mobile/peer_transfer.dart';
import 'package:flutter_hbb/models/ab_model.dart';
import 'package:flutter_hbb/models/kapi_account_trust.dart';
import 'package:flutter_hbb/models/kapi_active_session_service.dart';
import 'package:flutter_hbb/models/kapi_peer_thumbnail_store.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart' show Obx, Worker, ever;

enum MobilePeerTabKind { myDevices, shared }

/// Computes the visible tabs for mobile Home: strictly `我的设备` and
/// `共享设备` (UU-style 2-tab layout; LAN discovery and `最近` tab removed).
List<MobilePeerTabKind> computeMobilePeerTabs({
  required bool isLoggedIn,
  bool abEnabled = true,
  bool groupEnabled = true,
}) {
  final tabs = <MobilePeerTabKind>[
    if (abEnabled || !isLoggedIn) MobilePeerTabKind.myDevices,
    if (abEnabled || groupEnabled || !isLoggedIn) MobilePeerTabKind.shared,
  ];
  if (tabs.isEmpty) {
    return const [MobilePeerTabKind.myDevices];
  }
  return tabs;
}

String mobilePeerTabLabel(MobilePeerTabKind kind, {required bool isZh}) {
  switch (kind) {
    case MobilePeerTabKind.myDevices:
      return isZh ? '我的设备' : 'My Devices';
    case MobilePeerTabKind.shared:
      return isZh ? '共享设备' : 'Shared';
  }
}

/// Computes whether mobile Home should display a loading indicator instead of
/// flashing the empty-device placeholder during cold start, session restore,
/// or initial cloud/local peer hydration.
bool computeMobileHomePeersLoading({
  required bool isLoggedIn,
  required bool hasAccessToken,
  required bool hasSessionError,
  required bool isCloudTab,
  required bool tabEmpty,
  required bool hasSyncedSession,
  required bool accountSyncInFlight,
  required bool accountSyncAttempted,
  required bool modelLoading,
  required bool localPeersLoaded,
  required bool cloudPanelsEnabled,
  required MobilePeerTabKind activeTab,
  bool hasSessionKey = true,
}) {
  if (!tabEmpty || hasSessionError) return false;
  if (!isLoggedIn && hasAccessToken && cloudPanelsEnabled) {
    return true;
  }
  if (isCloudTab) {
    if (!cloudPanelsEnabled) return false;
    if (!hasSessionKey) return modelLoading;
    return accountSyncInFlight ||
        modelLoading ||
        (!hasSyncedSession && !accountSyncAttempted);
  }
  if (!isLoggedIn && activeTab == MobilePeerTabKind.myDevices) {
    return !localPeersLoaded;
  }
  return false;
}

String mobilePeerEmptyLabel(
  MobilePeerTabKind kind, {
  required bool isZh,
  bool hasSearchQuery = false,
  bool isSignedIn = true,
}) {
  if (hasSearchQuery) {
    return isZh ? '无匹配设备' : 'No matching devices';
  }
  switch (kind) {
    case MobilePeerTabKind.myDevices:
      return isSignedIn
          ? (isZh ? '暂无云端设备' : 'No cloud devices')
          : (isZh ? '暂无设备' : 'No devices yet');
    case MobilePeerTabKind.shared:
      return isZh ? '暂无共享设备' : 'No shared devices';
  }
}

/// Filters [entries] case-insensitively by device ID (ignoring spaces),
/// alias, hostname, username, and owner label (aligned with macOS).
List<MobileHomePeerEntry> filterMobilePeerEntries(
  List<MobileHomePeerEntry> entries,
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
        entry.ownerLabel.toLowerCase().contains(q);
  }).toList(growable: false);
}

/// Parses a `callback_query_onlines` FFI payload into [onlineOverrides] keyed
/// by trimmed peer ID (aligned with macOS `applyKapiOnlineEvent`).
bool applyMobileOnlineEvent(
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

/// Matches macOS `filterKapiAutocompletePeers` for the mobile connect input:
/// strips spaces for numeric queries and matches id, username, hostname, alias.
List<Peer> filterMobileAutocompletePeers(
  Iterable<Peer> peers,
  String rawQuery,
) {
  final trimmed = rawQuery.trim();
  if (trimmed.isEmpty) return const <Peer>[];
  final withoutSpaces = trimmed.replaceAll(' ', '');
  final normalized =
      (int.tryParse(withoutSpaces) != null ? withoutSpaces : trimmed)
          .toLowerCase();
  final seen = <String>{};
  final result = <Peer>[];
  for (final peer in peers) {
    final cleanId = trimID(peer.id);
    if (cleanId.isEmpty || !seen.add(cleanId)) continue;
    if (peer.id.toLowerCase().contains(normalized) ||
        peer.username.toLowerCase().contains(normalized) ||
        peer.hostname.toLowerCase().contains(normalized) ||
        peer.alias.toLowerCase().contains(normalized)) {
      result.add(peer);
    }
  }
  return result;
}

class MobileSharedPeerInput {
  final Peer peer;
  final String ownerLabel;
  final String sharedPassword;
  final String sharedAbName;

  const MobileSharedPeerInput({
    required this.peer,
    this.ownerLabel = '',
    this.sharedPassword = '',
    this.sharedAbName = '',
  });
}

enum MobilePeerMenuAction {
  copyId,
  fileTransfer,
  shareDevice,
  toggleFavorite,
  addToMyDevices,
  rename,
  forgetPassword,
  unbindDevice,
  remove,
}

/// Resolves the single display name shown on a mobile Home device card:
/// `alias > hostname > formatted ID` (never duplicating ID or username@host).
String resolveMobilePeerDisplayName(Peer peer) {
  final alias = peer.alias.trim();
  if (alias.isNotEmpty) return alias;
  final hostname = peer.hostname.trim();
  if (hostname.isNotEmpty) return hostname;
  return formatID(peer.id);
}

/// Applies user-defined drag order while strictly preserving the invariant that
/// all favorited devices stay pinned above all non-favorited devices.
///
/// Within each partition (favorites / non-favorites), peers present in
/// [savedOrderIds] follow their saved order, and any unseen peers preserve
/// their original relative order after the ordered ones.
List<MobileHomePeerEntry> applyMobilePeerCustomOrder(
  List<MobileHomePeerEntry> entries,
  List<String> savedOrderIds,
) {
  if (entries.length <= 1) return entries;
  final rankById = <String, int>{};
  for (final raw in savedOrderIds) {
    final norm = normalizePeerId(raw);
    if (norm.isEmpty || rankById.containsKey(norm)) continue;
    rankById[norm] = rankById.length;
  }

  final favs = <(int, MobileHomePeerEntry)>[];
  final others = <(int, MobileHomePeerEntry)>[];
  for (var i = 0; i < entries.length; i++) {
    final entry = entries[i];
    if (entry.isFavorite) {
      favs.add((i, entry));
    } else {
      others.add((i, entry));
    }
  }

  int compareIndexed((int, MobileHomePeerEntry) a, (int, MobileHomePeerEntry) b) {
    if (rankById.isNotEmpty) {
      final ra = rankById[normalizePeerId(a.$2.peer.id)];
      final rb = rankById[normalizePeerId(b.$2.peer.id)];
      if (ra != null && rb != null && ra != rb) return ra.compareTo(rb);
      if (ra != null && rb == null) return -1;
      if (ra == null && rb != null) return 1;
    }
    return a.$1.compareTo(b.$1);
  }

  favs.sort(compareIndexed);
  others.sort(compareIndexed);
  return [
    for (final item in favs) item.$2,
    for (final item in others) item.$2,
  ];
}

@immutable
class MobilePeerReorderOutcome {
  /// Updated ordered normalized peer IDs for the active tab (null if unchanged).
  final List<String>? updatedOrderIds;

  /// True when the user tried to drag a card across the favorite/non-favorite
  /// partition boundary and the drop index had to be clamped to keep favorites
  /// strictly pinned on top.
  final bool clampedByFavoriteBoundary;

  const MobilePeerReorderOutcome({
    required this.updatedOrderIds,
    required this.clampedByFavoriteBoundary,
  });
}

/// Computes a drag-and-drop reorder using Flutter `ReorderableListView`'s
/// `(oldIndex, newIndex)` convention while enforcing that favorited devices
/// always remain strictly above non-favorited devices.
MobilePeerReorderOutcome reorderMobilePeerListWithinFavoritePartition({
  required List<MobileHomePeerEntry> entries,
  required int oldIndex,
  required int newIndex,
  List<String> previousSavedOrderIds = const [],
}) {
  if (entries.length <= 1 || oldIndex < 0 || oldIndex >= entries.length) {
    return const MobilePeerReorderOutcome(
      updatedOrderIds: null,
      clampedByFavoriteBoundary: false,
    );
  }
  var adjustedNew = newIndex;
  if (adjustedNew > oldIndex) {
    adjustedNew -= 1;
  }
  adjustedNew = adjustedNew.clamp(0, entries.length - 1);

  final favCount = entries.where((e) => e.isFavorite).length;
  final draggedIsFavorite = entries[oldIndex].isFavorite;

  final int minIndex;
  final int maxIndex;
  if (draggedIsFavorite) {
    minIndex = 0;
    maxIndex = favCount > 0 ? favCount - 1 : 0;
  } else {
    minIndex = favCount;
    maxIndex = entries.length - 1;
  }

  final clampedNew = adjustedNew.clamp(minIndex, maxIndex);
  final clamped = clampedNew != adjustedNew;

  if (clampedNew == oldIndex) {
    return MobilePeerReorderOutcome(
      updatedOrderIds: null,
      clampedByFavoriteBoundary: clamped,
    );
  }

  final reordered = List<MobileHomePeerEntry>.of(entries);
  final moved = reordered.removeAt(oldIndex);
  reordered.insert(clampedNew, moved);

  final merged = <String>[];
  final seen = <String>{};
  // Always emit favorites first followed by non-favorites so the output
  // upholds the invariant even if a caller passes an unpartitioned list.
  for (final e in [
    for (final item in reordered)
      if (item.isFavorite) item,
    for (final item in reordered)
      if (!item.isFavorite) item,
  ]) {
    final norm = normalizePeerId(e.peer.id);
    if (norm.isNotEmpty && seen.add(norm)) {
      merged.add(norm);
    }
  }
  // Retain unseen previously-ordered peer IDs (up to cap) so transient
  // sync hiccups don't forget custom order for temporarily absent devices.
  for (final raw in previousSavedOrderIds) {
    if (merged.length >= MobilePeerOrderStore.maxIdsPerTab) break;
    final norm = normalizePeerId(raw);
    if (norm.isNotEmpty && seen.add(norm)) {
      merged.add(norm);
    }
  }

  return MobilePeerReorderOutcome(
    updatedOrderIds: merged,
    clampedByFavoriteBoundary: clamped,
  );
}

/// Persistent Dart-side store for mobile Home custom peer order per account
/// scope and per tab (`myDevices` / `shared`), backed by RustDesk's local
/// Flutter options so Frame 1 on cold start reads synchronously with zero jump.
class MobilePeerOrderStore {
  static const int maxScopes = 8;
  static const int maxIdsPerTab = 256;
  static Future<void> _writeQueue = Future<void>.value();
  static Map<String, Map<MobilePeerTabKind, List<String>>>? _memoryCache;

  @visibleForTesting
  static void resetMemoryCacheForTesting() {
    _memoryCache = null;
  }

  static Future<void> _enqueueWrite(Future<void> Function() op) {
    final next = _writeQueue.catchError((_) {}).then((_) => op());
    _writeQueue = next.catchError((_) {});
    return next;
  }

  static Map<String, Map<MobilePeerTabKind, List<String>>> _ensureCache() {
    final existing = _memoryCache;
    if (existing != null) return existing;
    try {
      final raw = bind.getLocalFlutterOption(k: kOptionMobilePeerOrder);
      final loaded = decodeAll(raw);
      _memoryCache = loaded;
      return loaded;
    } catch (_) {
      return {};
    }
  }

  static String scopeKeyForUser(String userName) {
    final trimmed = userName.trim().toLowerCase();
    return trimmed.isEmpty ? 'local' : 'u:$trimmed';
  }

  static Map<String, Map<MobilePeerTabKind, List<String>>> decodeAll(
      String raw) {
    if (raw.trim().isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final scopesRaw = decoded['scopes'];
      if (scopesRaw is! Map) return {};
      final result = <String, Map<MobilePeerTabKind, List<String>>>{};
      for (final entry in scopesRaw.entries) {
        final scopeKey = entry.key.toString();
        final tabsRaw = entry.value;
        if (scopeKey.isEmpty || tabsRaw is! Map) continue;
        final tabMap = <MobilePeerTabKind, List<String>>{};
        for (final tab in MobilePeerTabKind.values) {
          final listRaw = tabsRaw[tab.name];
          if (listRaw is! List) continue;
          final ids = <String>[];
          final seen = <String>{};
          for (final item in listRaw) {
            if (ids.length >= maxIdsPerTab) break;
            if (item is! String) continue;
            final norm = normalizePeerId(item);
            if (norm.isNotEmpty && seen.add(norm)) {
              ids.add(norm);
            }
          }
          if (ids.isNotEmpty) {
            tabMap[tab] = ids;
          }
        }
        if (tabMap.isNotEmpty) {
          result[scopeKey] = tabMap;
        }
      }
      return result;
    } catch (_) {
      return {};
    }
  }

  static String encodeAll(
      Map<String, Map<MobilePeerTabKind, List<String>>> all) {
    final trimmedScopes = <String, Map<String, List<String>>>{};
    final keys = all.keys.toList();
    final start = keys.length > maxScopes ? keys.length - maxScopes : 0;
    for (var i = start; i < keys.length; i++) {
      final k = keys[i];
      final tabMap = all[k];
      if (tabMap == null || tabMap.isEmpty) continue;
      final outTabs = <String, List<String>>{};
      for (final tab in MobilePeerTabKind.values) {
        final ids = tabMap[tab];
        if (ids == null || ids.isEmpty) continue;
        outTabs[tab.name] = ids.take(maxIdsPerTab).toList();
      }
      if (outTabs.isNotEmpty) {
        trimmedScopes[k] = outTabs;
      }
    }
    return jsonEncode({'v': 1, 'scopes': trimmedScopes});
  }

  static Map<MobilePeerTabKind, List<String>> loadForScope(String scopeKey) {
    final all = _ensureCache();
    final tabMap = all[scopeKey];
    if (tabMap == null || tabMap.isEmpty) return {};
    return {
      for (final e in tabMap.entries) e.key: List<String>.of(e.value),
    };
  }

  static Future<void> saveForScopeTab(
    String scopeKey,
    MobilePeerTabKind tab,
    List<String> orderIds,
  ) {
    final all = _ensureCache();
    final existing = Map<MobilePeerTabKind, List<String>>.from(
      all.remove(scopeKey) ?? const {},
    );
    final cleaned = <String>[];
    final seen = <String>{};
    for (final id in orderIds) {
      if (cleaned.length >= maxIdsPerTab) break;
      final norm = normalizePeerId(id);
      if (norm.isNotEmpty && seen.add(norm)) {
        cleaned.add(norm);
      }
    }
    if (cleaned.isEmpty) {
      existing.remove(tab);
    } else {
      existing[tab] = cleaned;
    }
    if (existing.isNotEmpty) {
      all[scopeKey] = existing;
    }
    while (all.length > maxScopes) {
      all.remove(all.keys.first);
    }
    _memoryCache = all;
    final encoded = encodeAll(all);
    return _enqueueWrite(() async {
      try {
        await bind.setLocalFlutterOption(
          k: kOptionMobilePeerOrder,
          v: encoded,
        );
      } catch (_) {
        // Ignore persistence failures on platforms/tests without FFI config.
      }
    });
  }

  static Future<void> removePeerIdFromScope(
    String scopeKey,
    String peerId,
  ) {
    final norm = normalizePeerId(peerId);
    if (norm.isEmpty) return Future<void>.value();
    final all = _ensureCache();
    final existing = all[scopeKey];
    if (existing == null || existing.isEmpty) return Future<void>.value();
    var changed = false;
    final updated = <MobilePeerTabKind, List<String>>{};
    for (final entry in existing.entries) {
      final filtered = entry.value.where((id) => id != norm).toList();
      if (filtered.length != entry.value.length) changed = true;
      if (filtered.isNotEmpty) updated[entry.key] = filtered;
    }
    if (!changed) return Future<void>.value();
    all.remove(scopeKey);
    if (updated.isNotEmpty) {
      all[scopeKey] = updated;
    }
    _memoryCache = all;
    final encoded = encodeAll(all);
    return _enqueueWrite(() async {
      try {
        await bind.setLocalFlutterOption(
          k: kOptionMobilePeerOrder,
          v: encoded,
        );
      } catch (_) {}
    });
  }
}

@immutable
class MobilePeerMenuItemSpec {
  final MobilePeerMenuAction action;
  final String label;
  final bool isDestructive;
  final bool dividerBefore;

  const MobilePeerMenuItemSpec({
    required this.action,
    required this.label,
    this.isDestructive = false,
    this.dividerBefore = false,
  });
}

/// Unified minimal mobile peer card menu aligned 1:1 with macOS KapiDesk.
///
/// Order:
/// 1. 传输文件 (Transfer file)
/// 2. 收藏 / 取消收藏 (or 保存到我的设备 when logged in and not yet in personal AB)
/// 3. 重命名 (Rename)
/// - 忘记密码 (Forget Password) — ONLY right above 移除 when a password is saved
/// 4. 移除 (Remove — destructive red)
List<MobilePeerMenuItemSpec> buildMobilePeerMenuSpecs({
  required MobileHomePeerEntry entry,
  required bool isZh,
  required bool canAddToMyDevices,
  required bool hasSavedPassword,
  bool canShare = false,
  bool canUnbind = false,
  bool canRename = true,
  bool canRemove = true,
}) {
  return [
    MobilePeerMenuItemSpec(
      action: MobilePeerMenuAction.fileTransfer,
      label: isZh ? '传输文件' : 'Transfer file',
    ),
    if (canShare)
      MobilePeerMenuItemSpec(
        action: MobilePeerMenuAction.shareDevice,
        label: isZh ? '共享给同事' : 'Share with colleague',
      ),
    if (canAddToMyDevices)
      MobilePeerMenuItemSpec(
        action: MobilePeerMenuAction.addToMyDevices,
        label: isZh ? '保存到我的设备' : 'Add to My Devices',
      )
    else
      MobilePeerMenuItemSpec(
        action: MobilePeerMenuAction.toggleFavorite,
        label: entry.isFavorite
            ? (isZh ? '取消收藏' : 'Remove favorite')
            : (isZh ? '收藏' : 'Favorite'),
      ),
    if (canRename)
      MobilePeerMenuItemSpec(
        action: MobilePeerMenuAction.rename,
        label: isZh ? '重命名' : 'Rename',
      ),
    if (hasSavedPassword)
      MobilePeerMenuItemSpec(
        action: MobilePeerMenuAction.forgetPassword,
        label: isZh ? '忘记密码' : 'Forget Password',
      ),
    if (canUnbind)
      MobilePeerMenuItemSpec(
        action: MobilePeerMenuAction.unbindDevice,
        label: isZh ? '解绑设备' : 'Unbind device',
        isDestructive: true,
        dividerBefore: true,
      ),
    if (canRemove)
      MobilePeerMenuItemSpec(
        action: MobilePeerMenuAction.remove,
        label: isZh ? '移除' : 'Remove',
        isDestructive: true,
        dividerBefore: !canUnbind,
      ),
  ];
}

List<PopupMenuEntry<MobilePeerMenuAction>> buildMobilePeerPopupMenuEntries({
  required BuildContext context,
  required MobileHomePeerEntry entry,
  required bool isZh,
  required bool canAddToMyDevices,
  required bool hasSavedPassword,
  bool canShare = false,
  bool canUnbind = false,
  bool canRename = true,
  bool canRemove = true,
}) {
  final dangerColor = Theme.of(context).colorScheme.error;
  final specs = buildMobilePeerMenuSpecs(
    entry: entry,
    isZh: isZh,
    canAddToMyDevices: canAddToMyDevices,
    hasSavedPassword: hasSavedPassword,
    canShare: canShare,
    canUnbind: canUnbind,
    canRename: canRename,
    canRemove: canRemove,
  );
  final items = <PopupMenuEntry<MobilePeerMenuAction>>[];
  final peerIdDisplay = formatID(entry.peer.id).trim();
  if (peerIdDisplay.isNotEmpty) {
    final theme = Theme.of(context);
    final mutedColor = theme.colorScheme.onSurface.withOpacity(0.54);
    items.add(PopupMenuItem<MobilePeerMenuAction>(
      key: const Key('mobile_peer_menu_item_copyId'),
      value: MobilePeerMenuAction.copyId,
      height: 40,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'ID',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: mutedColor,
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              peerIdDisplay,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
                color: theme.colorScheme.onSurface.withOpacity(0.86),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Icon(
            Icons.copy_rounded,
            size: 15,
            color: mutedColor,
          ),
        ],
      ),
    ));
    if (specs.isNotEmpty) {
      items.add(const PopupMenuDivider(height: 8));
    }
  }
  for (final spec in specs) {
    if (spec.dividerBefore && items.isNotEmpty && items.last is! PopupMenuDivider) {
      items.add(const PopupMenuDivider(height: 8));
    }
    items.add(PopupMenuItem<MobilePeerMenuAction>(
      key: Key('mobile_peer_menu_item_${spec.action.name}'),
      value: spec.action,
      height: 40,
      child: Text(
        spec.label,
        style: spec.isDestructive
            ? TextStyle(color: dangerColor, fontWeight: FontWeight.w500)
            : null,
      ),
    ));
  }
  return items;
}

/// Executes the confirmed mobile peer `移除` action across favorites, imported
/// store, local recent/LAN caches, and writable cloud address books so removing
/// a favorited peer genuinely deletes the peer rather than merely unfavoriting.
Future<void> removeMobileHomePeer({
  required MobileHomePeerEntry entry,
  required Future<List<String>> Function() getFavs,
  required Future<void> Function(List<String> favs) storeFavs,
  required void Function() loadFavPeers,
  required Future<void> Function(String id, bool fav) setImportedFav,
  required Future<void> Function(String id) removeImportedPeer,
  required Future<void> Function(String id) removeLocalPeer,
  required void Function() loadRecentPeers,
  required Future<void> Function(String id) removeDiscoveredPeer,
  required void Function() loadLanPeers,
  void Function(List<String> updatedFavs)? onFavoritesUpdated,
  Future<void> Function(String id)? deleteFromWritableAb,
  Future<void> Function(String id)? deleteFromPersonalAb,
  Future<void> Function(String id)? removeThumbnail,
}) async {
  final id = entry.peer.id;

  // Always clean up favorite state if present.
  final favs = (await getFavs()).toList();
  final removedFav = favs.remove(id);
  if (removedFav) {
    await storeFavs(favs);
    loadFavPeers();
  }
  await setImportedFav(id, false);
  if (removedFav || entry.isFavorite) {
    onFavoritesUpdated?.call(favs);
  }

  if (entry.isImportedOnly) {
    await removeImportedPeer(id);
  } else if (entry.isAccountOnly) {
    if (deleteFromWritableAb != null) {
      await deleteFromWritableAb(id);
    }
  } else {
    if (entry.sourceTab == PeerTabIndex.lan || entry.isLan) {
      await removeDiscoveredPeer(id);
      loadLanPeers();
    }
    await removeLocalPeer(id);
    await removeImportedPeer(id);
    loadRecentPeers();
    if (entry.isSyncedPersonal && deleteFromPersonalAb != null) {
      await deleteFromPersonalAb(id);
    }
  }
  if (removeThumbnail != null) {
    await removeThumbnail(id);
  }
}

/// A single peer item prepared for rendering in the unified mobile Home list.
class MobileHomePeerEntry {
  final Peer peer;
  final bool isFavorite;
  final bool isLan;
  final bool online;
  final PeerTabIndex sourceTab;
  final bool isImportedOnly;
  final bool isAccountOnly;
  final bool isSyncedPersonal;
  final bool isShared;
  final String ownerLabel;
  final String sharedPassword;
  final String sharedAbName;

  const MobileHomePeerEntry({
    required this.peer,
    required this.isFavorite,
    required this.isLan,
    required this.online,
    required this.sourceTab,
    this.isImportedOnly = false,
    this.isAccountOnly = false,
    this.isSyncedPersonal = false,
    this.isShared = false,
    this.ownerLabel = '',
    this.sharedPassword = '',
    this.sharedAbName = '',
  });
}

/// Deduplicated mobile Home sections in display order.
class MobileHomeSections {
  final List<MobileHomePeerEntry> favorites;
  final List<MobileHomePeerEntry> lanDiscovered;
  final List<MobileHomePeerEntry> syncedPersonal;
  final List<MobileHomePeerEntry> shared;
  final List<MobileHomePeerEntry> recent;

  const MobileHomeSections({
    required this.favorites,
    required this.lanDiscovered,
    this.syncedPersonal = const [],
    this.shared = const [],
    required this.recent,
  });

  bool get isEmpty =>
      favorites.isEmpty &&
      lanDiscovered.isEmpty &&
      syncedPersonal.isEmpty &&
      shared.isEmpty &&
      recent.isEmpty;

  List<String> get allPeerIds => [
        for (final e in favorites) e.peer.id,
        for (final e in lanDiscovered) e.peer.id,
        for (final e in syncedPersonal) e.peer.id,
        for (final e in shared) e.peer.id,
        for (final e in recent) e.peer.id,
      ];
}

/// Pure sectioning & deduplication logic for the mobile Home screen.
///
/// Rules:
/// - LAN discovery is blocked by default on mobile (`allowLanDiscovery: false`)
///   for consistent experience across Android, iOS, and macOS.
/// - Logged-out mode keeps `favorites` and `recent` (with favorites pinned first
///   in the `最近` tab).
/// - Signed-in mode converges into 3 clean groups matching macOS segmented tabs:
///   `syncedPersonal` (我的设备), `shared` (共享设备), and `recent` (最近),
///   pinning favorites stably in-place without duplicating peers across groups.
/// - Imported peers (before first connection) seamlessly fill Favorites or
///   Recent and deduplicate automatically once Rust creates a live PeerConfig.
/// - Online status is merged across all sources and [onlineOverrides] (using
///   normalized trimmed IDs) so pinning/unpinning never flickers offline.
MobileHomeSections buildMobileHomeSections({
  required List<Peer> favPeers,
  List<Peer> lanPeers = const [],
  required List<Peer> recentPeers,
  List<TransferPeer> importedPeers = const [],
  Map<String, bool> onlineOverrides = const {},
  List<Peer> personalAbPeers = const [],
  List<MobileSharedPeerInput> sharedPeers = const [],
  List<Peer> groupPeers = const [],
  String currentUserName = '',
  List<String> accountFavoriteIds = const [],
  bool allowLanDiscovery = false,
}) {
  final effectiveLanPeers = allowLanDiscovery ? lanPeers : const <Peer>[];
  final onlineById = <String, bool>{};
  for (final entry in onlineOverrides.entries) {
    final cleanKey = trimID(entry.key.trim());
    if (cleanKey.isNotEmpty) {
      onlineById[cleanKey] = entry.value;
    }
    if (entry.key.isNotEmpty) {
      onlineById[entry.key] = entry.value;
    }
  }
  for (final list in <Iterable<Peer>>[
    favPeers,
    effectiveLanPeers,
    recentPeers,
    personalAbPeers,
    sharedPeers.map((input) => input.peer),
    groupPeers,
  ]) {
    for (final p in list) {
      if (p.id.isEmpty) continue;
      final cleanId = trimID(p.id);
      if (p.online) {
        onlineById[p.id] = true;
        if (cleanId.isNotEmpty) onlineById[cleanId] = true;
      } else {
        onlineById.putIfAbsent(p.id, () => false);
        if (cleanId.isNotEmpty) onlineById.putIfAbsent(cleanId, () => false);
      }
    }
  }

  bool resolvedOnline(Peer p, {bool fallback = false}) {
    final cleanId = trimID(p.id);
    if (cleanId.isNotEmpty && onlineById.containsKey(cleanId)) {
      return onlineById[cleanId]!;
    }
    if (onlineById.containsKey(p.id)) {
      return onlineById[p.id]!;
    }
    return fallback;
  }

  final importedById = <String, TransferPeer>{
    for (final p in importedPeers)
      if (p.id.isNotEmpty) p.id: p,
  };

  Peer enrichWithImportedFallback(Peer live) {
    final fallback = importedById[live.id];
    if (fallback == null) return live;
    if (live.alias.trim().isNotEmpty) return live;
    if (fallback.alias.trim().isEmpty) return live;
    final copy = Peer.copy(live);
    copy.alias = fallback.alias.trim();
    return copy;
  }

  final lanIds = <String>{
    for (final p in effectiveLanPeers)
      if (p.id.isNotEmpty) p.id,
  };

  final favIds = <String>{};
  final favorites = <MobileHomePeerEntry>[];
  for (final p in favPeers) {
    if (p.id.isEmpty || !favIds.add(p.id)) continue;
    favorites.add(MobileHomePeerEntry(
      peer: enrichWithImportedFallback(p),
      isFavorite: true,
      isLan: lanIds.contains(p.id),
      online: resolvedOnline(p, fallback: p.online),
      sourceTab: PeerTabIndex.fav,
    ));
  }

  // Imported favorited peers that do not yet have a Rust PeerConfig file.
  for (final p in importedPeers) {
    if (!p.fav || p.id.isEmpty || !favIds.add(p.id)) continue;
    final cleanId = trimID(p.id);
    final online = onlineById[cleanId] ?? onlineById[p.id] ?? false;
    favorites.add(MobileHomePeerEntry(
      peer: p.toPeer(online: online),
      isFavorite: true,
      isLan: lanIds.contains(p.id),
      online: online,
      sourceTab: PeerTabIndex.fav,
      isImportedOnly: true,
    ));
  }

  final lanOnlyIds = <String>{};
  final lanDiscovered = <MobileHomePeerEntry>[];
  for (final p in effectiveLanPeers) {
    if (p.id.isEmpty || favIds.contains(p.id) || !lanOnlyIds.add(p.id)) {
      continue;
    }
    lanDiscovered.add(MobileHomePeerEntry(
      peer: enrichWithImportedFallback(p),
      isFavorite: false,
      isLan: true,
      online: resolvedOnline(p, fallback: p.online),
      sourceTab: PeerTabIndex.lan,
    ));
  }

  final recentSeenIds = <String>{};
  final recent = <MobileHomePeerEntry>[];
  for (final p in recentPeers) {
    if (p.id.isEmpty ||
        favIds.contains(p.id) ||
        lanOnlyIds.contains(p.id) ||
        !recentSeenIds.add(p.id)) {
      continue;
    }
    recent.add(MobileHomePeerEntry(
      peer: enrichWithImportedFallback(p),
      isFavorite: false,
      isLan: false,
      online: resolvedOnline(p, fallback: p.online),
      sourceTab: PeerTabIndex.recent,
    ));
  }

  // Imported non-favorited peers not yet present in Rust's recent list.
  for (final p in importedPeers) {
    if (p.id.isEmpty ||
        favIds.contains(p.id) ||
        lanOnlyIds.contains(p.id) ||
        !recentSeenIds.add(p.id)) {
      continue;
    }
    final cleanId = trimID(p.id);
    final online = onlineById[cleanId] ?? onlineById[p.id] ?? false;
    recent.add(MobileHomePeerEntry(
      peer: p.toPeer(online: online),
      isFavorite: false,
      isLan: false,
      online: online,
      sourceTab: PeerTabIndex.recent,
      isImportedOnly: true,
    ));
  }

  if (personalAbPeers.isEmpty && sharedPeers.isEmpty && groupPeers.isEmpty) {
    return MobileHomeSections(
      favorites: favorites,
      lanDiscovered: lanDiscovered,
      recent: recent,
    );
  }

  final personalAbById = <String, Peer>{
    for (final peer in personalAbPeers)
      if (peer.id.isNotEmpty) peer.id: peer,
  };
  final personalById = {...personalAbById};
  final sharedById = <String, MobileSharedPeerInput>{};
  for (final input in sharedPeers) {
    if (input.peer.id.isNotEmpty) {
      final existing = sharedById[input.peer.id];
      if (existing == null ||
          (existing.sharedPassword.isEmpty && input.sharedPassword.isNotEmpty)) {
        sharedById[input.peer.id] = input;
      }
    }
  }
  final sharedAbIds = sharedById.keys.toSet();
  final groupById = <String, Peer>{};
  for (final peer in groupPeers) {
    final login = peer.loginName.trim();
    final owner = login.isEmpty ? peer.device_group_name.trim() : login;
    if (peer.id.isEmpty || owner.isEmpty) continue;
    groupById[peer.id] = peer;
    if (login.isNotEmpty && login == currentUserName) {
      personalById.putIfAbsent(peer.id, () => peer);
    } else {
      sharedById.putIfAbsent(peer.id,
          () => MobileSharedPeerInput(peer: peer, ownerLabel: owner));
    }
  }

  final localById = {
    for (final entry in [...recent, ...lanDiscovered, ...favorites])
      entry.peer.id: entry,
  };

  final liveTabs = {
    for (final peer in recentPeers) peer.id: PeerTabIndex.recent,
    for (final peer in effectiveLanPeers) peer.id: PeerTabIndex.lan,
    for (final peer in favPeers) peer.id: PeerTabIndex.fav,
  };
  final allFavoriteIds = <String>{
    ...favIds,
    for (final id in accountFavoriteIds)
      if (id.isNotEmpty) id,
  };

  MobileHomePeerEntry entryFor(
    Peer accountPeer,
    PeerTabIndex tab, {
    required bool isFav,
  }) {
    final id = accountPeer.id;
    final local = localById[id];
    final peer = local?.peer ?? accountPeer;
    final personal = personalById[id];
    final shared = sharedById[id];
    var display = peer;
    for (final fallback in [personal, shared?.peer, groupById[id]]) {
      if (fallback == null || identical(fallback, peer)) continue;
      if (identical(display, peer)) display = Peer.copy(peer);
      if (display.alias.trim().isEmpty) display.alias = fallback.alias;
      if (display.hostname.trim().isEmpty) display.hostname = fallback.hostname;
      if (display.username.trim().isEmpty) display.username = fallback.username;
      if (display.platform.trim().isEmpty) display.platform = fallback.platform;
      if (fallback.ownedByMe) display.ownedByMe = true;
      if (display.passwordlessScope.isEmpty &&
          fallback.passwordlessScope.isNotEmpty) {
        display.passwordlessScope = fallback.passwordlessScope;
      }
    }
    return MobileHomePeerEntry(
      peer: display,
      isFavorite: isFav,
      isLan: lanIds.contains(id),
      online: resolvedOnline(display, fallback: peer.online),
      sourceTab: liveTabs[id] ?? local?.sourceTab ?? tab,
      isImportedOnly: local?.isImportedOnly == true && !liveTabs.containsKey(id),
      isAccountOnly: local == null,
      isSyncedPersonal: personal != null,
      isShared: shared != null,
      ownerLabel: shared?.ownerLabel ?? '',
      sharedPassword: shared?.sharedPassword ?? '',
      sharedAbName: shared?.sharedAbName ?? '',
    );
  }

  // Signed-in mode converges into 3 focused groups matching macOS:
  // 1) 我的设备 (starred -> passwordless owned -> remaining personal)
  // 2) 共享设备 (starred -> remaining shared/team)
  // 3) 最近 (remaining local starred -> recent)
  final seen = <String>{};
  final syncedPersonalRaw = <MobileHomePeerEntry>[];
  for (final peer in personalById.values) {
    if (!seen.add(peer.id)) continue;
    final tab = personalAbById.containsKey(peer.id)
        ? PeerTabIndex.ab
        : PeerTabIndex.group;
    syncedPersonalRaw.add(entryFor(
      peer,
      tab,
      isFav: allFavoriteIds.contains(peer.id),
    ));
  }
  final syncedPersonal = <MobileHomePeerEntry>[
    for (final e in syncedPersonalRaw)
      if (e.isFavorite && e.peer.ownedByMe) e,
    for (final e in syncedPersonalRaw)
      if (e.isFavorite && !e.peer.ownedByMe) e,
    for (final e in syncedPersonalRaw)
      if (!e.isFavorite && e.peer.ownedByMe) e,
    for (final e in syncedPersonalRaw)
      if (!e.isFavorite && !e.peer.ownedByMe) e,
  ];

  final sharedRaw = <MobileHomePeerEntry>[];
  for (final input in sharedById.values) {
    if (!seen.add(input.peer.id)) continue;
    final tab = sharedAbIds.contains(input.peer.id)
        ? PeerTabIndex.ab
        : PeerTabIndex.group;
    sharedRaw.add(entryFor(
      input.peer,
      tab,
      isFav: allFavoriteIds.contains(input.peer.id),
    ));
  }
  final shared = <MobileHomePeerEntry>[
    for (final e in sharedRaw)
      if (e.isFavorite) e,
    for (final e in sharedRaw)
      if (!e.isFavorite) e,
  ];

  final remainingRecent = <MobileHomePeerEntry>[
    for (final entry in favorites)
      if (seen.add(entry.peer.id)) entry,
    for (final entry in recent)
      if (seen.add(entry.peer.id)) entry,
    for (final entry in lanDiscovered)
      if (seen.add(entry.peer.id)) entry,
  ];

  return MobileHomeSections(
    favorites: const [],
    lanDiscovered: const [],
    syncedPersonal: syncedPersonal,
    shared: shared,
    recent: remainingRecent,
  );
}

bool _useChineseLabels(BuildContext context) {
  final locale = Localizations.maybeLocaleOf(context);
  if (locale != null && locale.languageCode.toLowerCase().startsWith('zh')) {
    return true;
  }
  try {
    return translate('Connect') == '连接';
  } catch (_) {
    return false;
  }
}

/// Pure presentation widget for the mobile Home peer list using a clean
/// UU-style 2-tab layout (`我的设备` | `共享设备`) and large touch-friendly
/// device cards (pull-to-refresh only; search/refresh buttons and LAN discovery
/// omitted).
class MobileHomeSectionsList extends StatefulWidget {
  final MobileHomeSections sections;
  final void Function(MobileHomePeerEntry entry) onTapPeer;
  final void Function(MobileHomePeerEntry entry) onToggleFavorite;
  final void Function(MobileHomePeerEntry entry, Offset globalPosition)?
      onOpenMenu;
  final VoidCallback? onTapNewConnection;
  final Future<void> Function()? onRefresh;
  final Widget Function(String platform)? platformIconBuilder;
  final bool? forceZh;
  final int pendingPreLoginCount;
  final bool isSyncingPreLogin;
  final VoidCallback? onSyncPreLoginPeers;
  final VoidCallback? onDismissPreLoginPeers;
  final bool? isSignedIn;
  final List<MobilePeerTabKind>? tabs;
  final MobilePeerTabKind? activeTab;
  final ValueChanged<MobilePeerTabKind>? onSelectTab;
  final VoidCallback? onRefreshTap;
  final bool isLoading;
  final String? errorMessage;
  final KapiPeerThumbnailMeta? Function(String peerId)? thumbnailLookup;
  final void Function(String peerId)? onThumbnailBroken;
  final DateTime? nowForThumbnailAge;
  final KapiActiveSessionInfo? Function(String peerId)? activeSessionLookup;
  final String myPeerId;
  final Map<MobilePeerTabKind, List<String>>? customOrderByTab;
  final void Function(MobilePeerTabKind tab, List<String> newOrderIds)?
      onReorderPeers;
  final VoidCallback? onReorderBlockedByFavorites;

  const MobileHomeSectionsList({
    super.key,
    required this.sections,
    required this.onTapPeer,
    required this.onToggleFavorite,
    this.onOpenMenu,
    this.onTapNewConnection,
    this.onRefresh,
    this.platformIconBuilder,
    this.forceZh,
    this.pendingPreLoginCount = 0,
    this.isSyncingPreLogin = false,
    this.onSyncPreLoginPeers,
    this.onDismissPreLoginPeers,
    this.isSignedIn,
    this.tabs,
    this.activeTab,
    this.onSelectTab,
    this.onRefreshTap,
    this.isLoading = false,
    this.errorMessage,
    this.thumbnailLookup,
    this.onThumbnailBroken,
    this.nowForThumbnailAge,
    this.activeSessionLookup,
    this.myPeerId = '',
    this.customOrderByTab,
    this.onReorderPeers,
    this.onReorderBlockedByFavorites,
  });

  @override
  State<MobileHomeSectionsList> createState() => _MobileHomeSectionsListState();
}

class _MobileHomeSectionsListState extends State<MobileHomeSectionsList> {
  MobilePeerTabKind? _internalActiveTab;
  final Map<MobilePeerTabKind, List<String>> _internalOrderByTab = {};

  @override
  void didUpdateWidget(covariant MobileHomeSectionsList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isSignedIn != oldWidget.isSignedIn) {
      _internalActiveTab = null;
      _internalOrderByTab.clear();
    }
  }

  List<String> _savedOrderForTab(MobilePeerTabKind tab) {
    return widget.customOrderByTab?[tab] ??
        _internalOrderByTab[tab] ??
        const [];
  }

  void _handleReorder(
    MobilePeerTabKind tab,
    List<MobileHomePeerEntry> orderedEntries,
    int oldIndex,
    int newIndex,
  ) {
    final outcome = reorderMobilePeerListWithinFavoritePartition(
      entries: orderedEntries,
      oldIndex: oldIndex,
      newIndex: newIndex,
      previousSavedOrderIds: _savedOrderForTab(tab),
    );
    if (outcome.clampedByFavoriteBoundary) {
      widget.onReorderBlockedByFavorites?.call();
    }
    final nextOrder = outcome.updatedOrderIds;
    if (nextOrder == null) return;
    if (widget.onReorderPeers != null) {
      widget.onReorderPeers!(tab, nextOrder);
    } else {
      setState(() => _internalOrderByTab[tab] = nextOrder);
    }
  }

  List<MobileHomePeerEntry> _entriesForTab(
    MobilePeerTabKind tab, {
    required bool isSignedIn,
  }) {
    final s = widget.sections;
    switch (tab) {
      case MobilePeerTabKind.myDevices:
        if (isSignedIn) {
          return s.syncedPersonal;
        }
        if (s.favorites.isEmpty && s.recent.isEmpty) {
          return s.syncedPersonal;
        }
        final seen = <String>{};
        return [
          for (final e in s.syncedPersonal)
            if (seen.add(e.peer.id)) e,
          for (final e in s.favorites)
            if (seen.add(e.peer.id)) e,
          for (final e in s.recent)
            if (seen.add(e.peer.id)) e,
        ];
      case MobilePeerTabKind.shared:
        return s.shared;
    }
  }

  MobilePeerTabKind _resolveActiveTab(
    List<MobilePeerTabKind> tabs, {
    required bool isSignedIn,
    required bool explicitSignedIn,
  }) {
    if (widget.activeTab != null && tabs.contains(widget.activeTab)) {
      return widget.activeTab!;
    }
    if (_internalActiveTab != null && tabs.contains(_internalActiveTab)) {
      return _internalActiveTab!;
    }
    if (explicitSignedIn) {
      return tabs.first;
    }
    for (final tab in tabs) {
      if (_entriesForTab(tab, isSignedIn: isSignedIn).isNotEmpty) {
        return tab;
      }
    }
    return tabs.first;
  }

  void _selectTab(MobilePeerTabKind tab) {
    if (widget.onSelectTab != null) {
      widget.onSelectTab!(tab);
    } else {
      setState(() => _internalActiveTab = tab);
    }
  }

  Widget _buildPreLoginSyncBanner(BuildContext context, bool isZh) {
    final theme = Theme.of(context);
    return Container(
      key: const Key('mobile_prelogin_sync_banner'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.primaryContainer.withOpacity(0.45),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: theme.colorScheme.primary.withOpacity(0.22),
        ),
      ),
      child: Row(
        children: [
          Icon(
            Icons.devices_other_rounded,
            size: 16,
            color: theme.colorScheme.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              isZh
                  ? '本机有 ${widget.pendingPreLoginCount} 台登录前连接过的设备'
                  : '${widget.pendingPreLoginCount} pre-login local device(s)',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          const SizedBox(width: 4),
          TextButton(
            key: const Key('mobile_prelogin_sync_dismiss_btn'),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed:
                widget.isSyncingPreLogin ? null : widget.onDismissPreLoginPeers,
            child: Text(
              isZh ? '仅留本机' : 'Keep Local',
              style: const TextStyle(fontSize: 12),
            ),
          ),
          const SizedBox(width: 4),
          FilledButton(
            key: const Key('mobile_prelogin_sync_confirm_btn'),
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed:
                widget.isSyncingPreLogin ? null : widget.onSyncPreLoginPeers,
            child: Text(
              widget.isSyncingPreLogin
                  ? (isZh ? '同步中…' : 'Syncing…')
                  : (isZh ? '同步到账号' : 'Sync'),
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildToolbar(
    BuildContext context, {
    required List<MobilePeerTabKind> tabs,
    required MobilePeerTabKind activeTab,
    required bool isZh,
  }) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final accentColor = isDark ? const Color(0xFF3B82F6) : MyTheme.accent;
    final inactiveColor =
        theme.colorScheme.onSurface.withOpacity(isDark ? 0.50 : 0.46);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Row(
        key: const Key('mobile_peers_segmented_bar'),
        mainAxisSize: MainAxisSize.max,
        children: [
          for (var i = 0; i < tabs.length; i++) ...[
            if (i > 0) const SizedBox(width: 20),
            Flexible(
              child: _buildTabItem(
                context,
                tab: tabs[i],
                selected: tabs[i] == activeTab,
                isZh: isZh,
                accentColor: accentColor,
                inactiveColor: inactiveColor,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTabItem(
    BuildContext context, {
    required MobilePeerTabKind tab,
    required bool selected,
    required bool isZh,
    required Color accentColor,
    required Color inactiveColor,
  }) {
    final theme = Theme.of(context);
    return GestureDetector(
      key: Key('mobile_peers_tab_${tab.name}'),
      onTap: () => _selectTab(tab),
      behavior: HitTestBehavior.opaque,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Text(
              mobilePeerTabLabel(tab, isZh: isZh),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: selected ? 16.5 : 15.5,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: selected ? theme.colorScheme.onSurface : inactiveColor,
                height: 1.25,
              ),
            ),
            const SizedBox(height: 6),
            if (selected)
              Container(
                key: Key('mobile_peers_tab_indicator_${tab.name}'),
                width: 26,
                height: 3.5,
                decoration: BoxDecoration(
                  color: accentColor,
                  borderRadius: BorderRadius.circular(2),
                ),
              )
            else
              const SizedBox(width: 26, height: 3.5),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final canvasBg = isDark ? const Color(0xFF14151A) : const Color(0xFFF4F6FA);
    final isZh = widget.forceZh ?? _useChineseLabels(context);
    final inferredSignedIn = widget.sections.syncedPersonal.isNotEmpty ||
        widget.sections.shared.isNotEmpty;
    final effectiveSignedIn = widget.isSignedIn ?? inferredSignedIn;
    final tabs = widget.tabs ??
        computeMobilePeerTabs(isLoggedIn: effectiveSignedIn);
    final activeTab = _resolveActiveTab(
      tabs,
      isSignedIn: effectiveSignedIn,
      explicitSignedIn: widget.isSignedIn == true,
    );
    final entries = _entriesForTab(activeTab, isSignedIn: effectiveSignedIn);
    final showPreLoginBanner = widget.pendingPreLoginCount > 0 &&
        (activeTab == MobilePeerTabKind.myDevices || tabs.length == 1);

    Widget body;
    if (widget.isLoading && entries.isEmpty) {
      body = ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 72),
        children: [
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              const SizedBox(height: 12),
              Text(
                isZh ? '正在同步设备列表…' : 'Syncing devices…',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurface.withOpacity(0.55),
                ),
              ),
            ],
          ),
        ],
      );
    } else if (widget.errorMessage != null &&
        widget.errorMessage!.isNotEmpty &&
        entries.isEmpty) {
      body = _buildErrorState(context, widget.errorMessage!, isZh);
    } else if (entries.isEmpty && !showPreLoginBanner) {
      body = _buildEmptyState(
        context,
        activeTab: activeTab,
        isZh: isZh,
        isSignedIn: effectiveSignedIn,
      );
    } else {
      final orderedEntries = applyMobilePeerCustomOrder(
        entries,
        _savedOrderForTab(activeTab),
      );
      body = ReorderableListView.builder(
        key: Key('mobile_peers_reorderable_list_${activeTab.name}'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 28),
        buildDefaultDragHandles: false,
        header: showPreLoginBanner
            ? _buildPreLoginSyncBanner(context, isZh)
            : null,
        itemCount: orderedEntries.length,
        onReorderStart: (_) {
          try {
            HapticFeedback.mediumImpact();
          } catch (_) {}
        },
        onReorder: (oldIndex, newIndex) =>
            _handleReorder(activeTab, orderedEntries, oldIndex, newIndex),
        proxyDecorator: (child, index, animation) {
          return AnimatedBuilder(
            animation: animation,
            builder: (context, child) {
              final t = Curves.easeInOut.transform(animation.value);
              final scale = lerpDouble(1.0, 1.02, t) ?? 1.0;
              return Transform.scale(
                scale: scale,
                child: Material(
                  type: MaterialType.transparency,
                  child: child,
                ),
              );
            },
            child: child,
          );
        },
        itemBuilder: (context, index) {
          final entry = orderedEntries[index];
          return ReorderableDelayedDragStartListener(
            key: ValueKey(
              'mobile_peer_reorder_${activeTab.name}_${entry.peer.id}',
            ),
            index: index,
            enabled: orderedEntries.length > 1,
            child: _buildCard(context, entry, isZh),
          );
        },
      );
    }

    if (widget.onRefresh != null) {
      body = RefreshIndicator(
        onRefresh: widget.onRefresh!,
        child: body,
      );
    }

    return ColoredBox(
      color: canvasBg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildToolbar(
            context,
            tabs: tabs,
            activeTab: activeTab,
            isZh: isZh,
          ),
          Expanded(child: body),
        ],
      ),
    );
  }

  Widget _buildErrorState(BuildContext context, String message, bool isZh) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurface.withOpacity(0.6);
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 72),
      children: [
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.cloud_off_rounded,
              size: 36,
              color: theme.colorScheme.error.withOpacity(0.8),
            ),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: muted),
            ),
            if (widget.onRefreshTap != null || widget.onRefresh != null) ...[
              const SizedBox(height: 16),
              OutlinedButton.icon(
                onPressed: () {
                  if (widget.onRefreshTap != null) {
                    widget.onRefreshTap!();
                  } else if (widget.onRefresh != null) {
                    unawaited(widget.onRefresh!());
                  }
                },
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: Text(isZh ? '重试' : 'Retry'),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Widget _buildEmptyState(
    BuildContext context, {
    required MobilePeerTabKind activeTab,
    required bool isZh,
    required bool isSignedIn,
  }) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurface.withOpacity(0.55);
    final title = mobilePeerEmptyLabel(
      activeTab,
      isZh: isZh,
      isSignedIn: isSignedIn,
    );
    final subtitle = activeTab == MobilePeerTabKind.shared
        ? (isSignedIn
            ? (isZh
                ? '同事共享给你的设备会显示在这里'
                : 'Devices shared with you will appear here')
            : (isZh
                ? '登录公司账号后可查看同事共享给你的设备'
                : 'Sign in with your company account to view shared devices'))
        : (isZh
            ? '点击右上角 + 输入远程 ID 或导入设备列表'
            : 'Tap + in the top right to connect or import devices');
    final showNewConnBtn =
        widget.onTapNewConnection != null && activeTab != MobilePeerTabKind.shared;

    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 64),
      children: [
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 68,
              height: 68,
              decoration: BoxDecoration(
                color: theme.colorScheme.primary.withOpacity(0.1),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Icon(
                activeTab == MobilePeerTabKind.shared
                    ? Icons.people_outline_rounded
                    : Icons.devices_rounded,
                size: 34,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              title,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: muted),
            ),
            if (showNewConnBtn) ...[
              const SizedBox(height: 20),
              ElevatedButton.icon(
                key: const Key('mobile_home_empty_new_connection_btn'),
                onPressed: widget.onTapNewConnection,
                icon: const Icon(Icons.add_rounded, size: 20),
                label: Text(isZh ? '新建连接' : 'New Connection'),
                style: ElevatedButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Widget _buildPlatformIcon(String platform, {required double size}) {
    if (widget.platformIconBuilder != null) {
      return widget.platformIconBuilder!(platform);
    }
    if (platform.isEmpty) {
      return Icon(Icons.devices_rounded, size: size, color: Colors.white);
    }
    return getPlatformImage(platform, size: size);
  }

  (Color, Color, Color) _placeholderPalette(String platform, bool isDark) {
    final lower = platform.toLowerCase();
    if (lower.contains('win')) {
      return isDark
          ? (
              const Color(0xFF1A2538),
              const Color(0xFF141B29),
              const Color(0xFF2563EB),
            )
          : (
              const Color(0xFFEAF2FE),
              const Color(0xFFDCE9FC),
              const Color(0xFF2563EB),
            );
    }
    if (lower.contains('mac') || lower.contains('darwin')) {
      return isDark
          ? (
              const Color(0xFF1F2433),
              const Color(0xFF161A26),
              const Color(0xFF4F46E5),
            )
          : (
              const Color(0xFFEEF1FA),
              const Color(0xFFE1E6F5),
              const Color(0xFF4F46E5),
            );
    }
    return isDark
        ? (
            const Color(0xFF1A282B),
            const Color(0xFF131D20),
            const Color(0xFF0D9488),
          )
        : (
            const Color(0xFFEAF5F4),
            const Color(0xFFDAEBE9),
            const Color(0xFF0D9488),
          );
  }

  Widget _buildThumbnailPlaceholder(
    BuildContext context, {
    required MobileHomePeerEntry entry,
    required bool isDark,
  }) {
    final peer = entry.peer;
    final (bgTop, bgBottom, badgeAccent) =
        _placeholderPalette(peer.platform, isDark);

    return Container(
      key: Key('mobile_peer_thumbnail_placeholder_${peer.id}'),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [bgTop, bgBottom],
        ),
      ),
      child: Center(
        child: Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: badgeAccent.withOpacity(isDark ? 0.88 : 0.90),
            borderRadius: BorderRadius.circular(8),
          ),
          alignment: Alignment.center,
          padding: const EdgeInsets.all(5),
          child: _buildPlatformIcon(peer.platform, size: 16),
        ),
      ),
    );
  }

  Widget _buildCard(
    BuildContext context,
    MobileHomePeerEntry entry,
    bool isZh,
  ) {
    final peer = entry.peer;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final accentColor = isDark ? const Color(0xFF3B82F6) : MyTheme.accent;
    final title = resolveMobilePeerDisplayName(peer);
    final showSharedOwner = entry.isShared && entry.ownerLabel.isNotEmpty;
    final showPasswordless =
        peer.ownedByMe || peer.passwordlessScope == 'shared';
    final thumbnail = widget.thumbnailLookup?.call(peer.id);
    final activeSession = widget.activeSessionLookup?.call(peer.id);
    final isSelfOtherDevice = activeSession != null &&
        activeSession.isSelfAccount &&
        !activeSession.isControlledByLocalPeer(widget.myPeerId);
    final hasValidThumb = thumbnail != null && thumbnail.filePath.isNotEmpty;
    final showThumbAgeText = activeSession == null &&
        entry.online &&
        hasValidThumb &&
        !(showSharedOwner && showPasswordless);
    final showPlainStatusText = activeSession == null &&
        !(showSharedOwner && showPasswordless) &&
        (!entry.online || (!hasValidThumb && !showSharedOwner));

    final cardColor = isDark ? const Color(0xFF21232B) : Colors.white;
    final borderColor = isSelfOtherDevice
        ? const Color(0xFF2563EB).withOpacity(isDark ? 0.55 : 0.45)
        : (isDark
            ? Colors.white.withOpacity(0.08)
            : const Color(0xFFE5E8F0));

    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          boxShadow: isDark
              ? null
              : [
                  BoxShadow(
                    color: const Color(0xFF0F172A).withOpacity(0.04),
                    blurRadius: 8,
                    offset: const Offset(0, 2),
                  ),
                ],
        ),
        child: Material(
          color: cardColor,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: borderColor, width: 1),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: Key('mobile_peer_card_${peer.id}'),
            onTap: () => widget.onTapPeer(entry),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(9, 9, 4, 9),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  _MobilePeerCompactThumb(
                    entry: entry,
                    thumbnail: thumbnail,
                    placeholder: _buildThumbnailPlaceholder(
                      context,
                      entry: entry,
                      isDark: isDark,
                    ),
                    isDark: isDark,
                    onThumbnailBroken: widget.onThumbnailBroken,
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                            fontSize: 15,
                            height: 1.25,
                          ),
                        ),
                        const SizedBox(height: 5),
                        Row(
                          children: [
                            if (activeSession != null)
                              Flexible(
                                child: KapiActiveSessionBadge(
                                  key: Key(
                                      'mobile_peer_active_badge_${peer.id}'),
                                  session: activeSession,
                                  myPeerId: widget.myPeerId,
                                  isZh: isZh,
                                  compact: true,
                                ),
                              ),
                            if (showSharedOwner && activeSession == null) ...[
                              Flexible(
                                child: Container(
                                  key: Key(
                                      'mobile_peer_shared_badge_${peer.id}'),
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 6, vertical: 1.5),
                                  decoration: BoxDecoration(
                                    color: isDark
                                        ? Colors.white.withOpacity(0.10)
                                        : theme.colorScheme.secondaryContainer,
                                    borderRadius: BorderRadius.circular(5),
                                  ),
                                  child: Text(
                                    isZh
                                        ? '来自 ${entry.ownerLabel}'
                                        : 'From ${entry.ownerLabel}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w500,
                                      color: isDark
                                          ? Colors.white.withOpacity(0.84)
                                          : theme.colorScheme
                                              .onSecondaryContainer,
                                    ),
                                  ),
                                ),
                              ),
                              if (showPasswordless ||
                                  showThumbAgeText ||
                                  showPlainStatusText)
                                const SizedBox(width: 5),
                            ],
                            if (showPasswordless && activeSession == null) ...[
                              Container(
                                key: Key(
                                    'mobile_peer_passwordless_badge_${peer.id}'),
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 1.5),
                                decoration: BoxDecoration(
                                  color: accentColor
                                      .withOpacity(isDark ? 0.18 : 0.12),
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Text(
                                  isZh ? '免密' : 'Direct',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: isDark
                                        ? const Color(0xFF60A5FA)
                                        : accentColor,
                                  ),
                                ),
                              ),
                              if (showThumbAgeText || showPlainStatusText)
                                const SizedBox(width: 6),
                            ],
                            if (showThumbAgeText)
                              Flexible(
                                child: Text(
                                  formatKapiThumbnailAge(
                                    thumbnail.updatedAt,
                                    isZh: isZh,
                                    now: widget.nowForThumbnailAge,
                                  ),
                                  key: Key('mobile_peer_thumb_age_${peer.id}'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: theme.colorScheme.onSurface
                                        .withOpacity(0.48),
                                  ),
                                ),
                              )
                            else if (showPlainStatusText)
                              Flexible(
                                child: Text(
                                  entry.online
                                      ? (isZh ? '在线' : 'Online')
                                      : (isZh ? '离线' : 'Offline'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: theme.colorScheme.onSurface
                                        .withOpacity(0.48),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    key: Key('mobile_peer_star_${peer.id}'),
                    tooltip: entry.isFavorite
                        ? (isZh ? '取消收藏' : 'Remove from Favorites')
                        : (isZh ? '加入收藏' : 'Add to Favorites'),
                    style: IconButton.styleFrom(
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    padding: const EdgeInsets.all(6),
                    constraints:
                        const BoxConstraints(minWidth: 34, minHeight: 36),
                    icon: Icon(
                      entry.isFavorite
                          ? Icons.star_rounded
                          : Icons.star_outline_rounded,
                      size: 20,
                      color: entry.isFavorite
                          ? const Color(0xFFF59E0B)
                          : theme.colorScheme.onSurface.withOpacity(0.32),
                    ),
                    onPressed: () => widget.onToggleFavorite(entry),
                  ),
                  if (widget.onOpenMenu != null)
                    GestureDetector(
                      key: Key('mobile_peer_menu_btn_${peer.id}'),
                      behavior: HitTestBehavior.opaque,
                      onTapUp: (details) =>
                          widget.onOpenMenu!(entry, details.globalPosition),
                      child: SizedBox(
                        width: 32,
                        height: 36,
                        child: Center(
                          child: Icon(
                            Icons.more_horiz_rounded,
                            size: 20,
                            color:
                                theme.colorScheme.onSurface.withOpacity(0.48),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MobilePeerCompactThumb extends StatefulWidget {
  final MobileHomePeerEntry entry;
  final KapiPeerThumbnailMeta? thumbnail;
  final Widget placeholder;
  final bool isDark;
  final void Function(String peerId)? onThumbnailBroken;

  const _MobilePeerCompactThumb({
    required this.entry,
    required this.thumbnail,
    required this.placeholder,
    required this.isDark,
    this.onThumbnailBroken,
  });

  @override
  State<_MobilePeerCompactThumb> createState() =>
      _MobilePeerCompactThumbState();
}

class _MobilePeerCompactThumbState extends State<_MobilePeerCompactThumb> {
  String? _brokenSignature;

  String? _thumbSignature(KapiPeerThumbnailMeta? meta) {
    if (meta == null || meta.filePath.isEmpty) return null;
    return '${meta.filePath}#${meta.version}';
  }

  @override
  void didUpdateWidget(covariant _MobilePeerCompactThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_thumbSignature(widget.thumbnail) !=
        _thumbSignature(oldWidget.thumbnail)) {
      _brokenSignature = null;
    }
  }

  void _handleLoadError(String sig) {
    if (_brokenSignature == sig) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _brokenSignature == sig ||
          _thumbSignature(widget.thumbnail) != sig) {
        return;
      }
      setState(() => _brokenSignature = sig);
      widget.onThumbnailBroken?.call(widget.entry.peer.id);
    });
  }

  @override
  Widget build(BuildContext context) {
    final peer = widget.entry.peer;
    final thumbnail = widget.thumbnail;
    final sig = _thumbSignature(thumbnail);
    final showThumb = sig != null && _brokenSignature != sig;

    return ClipRRect(
      borderRadius: BorderRadius.circular(9),
      child: SizedBox(
        width: 92,
        height: 58,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (showThumb)
              KeyedSubtree(
                key: Key('mobile_peer_thumbnail_${peer.id}'),
                child: ColoredBox(
                  color: widget.isDark
                      ? const Color(0xFF1A1D26)
                      : const Color(0xFFE7ECF5),
                  child: Image.file(
                    File(thumbnail!.filePath),
                    key: ValueKey(sig),
                    fit: BoxFit.cover,
                    width: 92,
                    height: 58,
                    gaplessPlayback: true,
                    filterQuality: FilterQuality.medium,
                    errorBuilder: (_, __, ___) {
                      _handleLoadError(sig);
                      return widget.placeholder;
                    },
                  ),
                ),
              )
            else
              widget.placeholder,
            if (showThumb && !widget.entry.online)
              ColoredBox(color: Colors.black.withOpacity(0.32)),
            Positioned(
              top: 5,
              left: 5,
              child: Container(
                width: 8.5,
                height: 8.5,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: widget.entry.online
                      ? const Color(0xFF22C55E)
                      : const Color(0xFF9CA3AF),
                  border: Border.all(
                    color: showThumb || widget.isDark
                        ? const Color(0xCC11141C)
                        : Colors.white,
                    width: 1.5,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Typed result returned when [MobileNewConnectionSheet] completes an export
/// or import so the caller can show a centered confirmation dialog after the
/// bottom sheet cleanly dismisses.
class MobileConnectionSheetResult {
  final PeerExportSummary? exportSummary;
  final PeerImportPlan? importCompletedPlan;

  const MobileConnectionSheetResult.exported(PeerExportSummary summary)
      : exportSummary = summary,
        importCompletedPlan = null;

  const MobileConnectionSheetResult.imported(PeerImportPlan plan)
      : exportSummary = null,
        importCompletedPlan = plan;
}

/// BottomSheet opened from the top-right '+' button on mobile Home.
///
/// Supports:
/// 1. Single remote ID connection (preserves last manually entered ID until cleared).
/// 2. One-tap export of all saved devices + self ID to clipboard (`LDPEERS:...`).
/// 3. One-tap import from clipboard with preview & incremental merge confirmation.
class MobileNewConnectionSheet extends StatefulWidget {
  final String initialDraftId;
  final void Function(String rawId) onDraftChanged;
  final void Function(String rawId) onConnect;
  final Future<PeerExportSummary?> Function()? onExportPeers;
  final Future<PeerImportPlan?> Function()? onLoadImportFromClipboard;
  final Future<void> Function(PeerImportPlan plan)? onConfirmImport;
  final List<Peer> knownPeers;
  final bool? forceZh;

  const MobileNewConnectionSheet({
    super.key,
    required this.initialDraftId,
    required this.onDraftChanged,
    required this.onConnect,
    this.onExportPeers,
    this.onLoadImportFromClipboard,
    this.onConfirmImport,
    this.knownPeers = const [],
    this.forceZh,
  });

  @override
  State<MobileNewConnectionSheet> createState() =>
      _MobileNewConnectionSheetState();
}

class _MobileNewConnectionSheetState extends State<MobileNewConnectionSheet> {
  late final IDTextEditingController _controller;
  late final FocusNode _focusNode;
  late bool _isRetainedInitialDraft;
  PeerImportPlan? _pendingImportPlan;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialDraftId.trim();
    _controller = IDTextEditingController();
    if (initial.isNotEmpty) {
      _controller.id = initial;
    }
    _isRetainedInitialDraft = initial.isNotEmpty;
    _focusNode = FocusNode();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _pendingImportPlan == null) {
        _focusNode.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _focusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  String get _rawId => _controller.id.trim();

  void _handleTextChanged(String text) {
    final cleaned = text.replaceAll(' ', '').trim();
    if (_isRetainedInitialDraft && cleaned != widget.initialDraftId.trim()) {
      _isRetainedInitialDraft = false;
    }
    widget.onDraftChanged(cleaned);
    setState(() {});
  }

  void _handleClear() {
    _controller.clear();
    _isRetainedInitialDraft = false;
    widget.onDraftChanged('');
    setState(() {});
    _focusNode.requestFocus();
  }

  void _handleSubmit() {
    final id = _rawId;
    if (id.isEmpty) return;
    widget.onDraftChanged(id);
    _focusNode.unfocus();
    Navigator.of(context).pop();
    widget.onConnect(id);
  }

  Future<void> _handleExportTap() async {
    if (_busy || widget.onExportPeers == null) return;
    _focusNode.unfocus();
    setState(() => _busy = true);
    try {
      final summary = await widget.onExportPeers!();
      if (mounted && summary != null) {
        Navigator.of(context)
            .pop(MobileConnectionSheetResult.exported(summary));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleImportTap() async {
    if (_busy || widget.onLoadImportFromClipboard == null) return;
    _focusNode.unfocus();
    setState(() => _busy = true);
    try {
      final plan = await widget.onLoadImportFromClipboard!();
      if (!mounted) return;
      if (plan != null && !plan.isEmpty) {
        setState(() {
          _pendingImportPlan = plan;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleConfirmImportTap() async {
    final plan = _pendingImportPlan;
    if (_busy || plan == null || widget.onConfirmImport == null) return;
    setState(() => _busy = true);
    try {
      await widget.onConfirmImport!(plan);
      if (mounted) {
        Navigator.of(context).pop(MobileConnectionSheetResult.imported(plan));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isZh = widget.forceZh ?? _useChineseLabels(context);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return AnimatedPadding(
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOut,
      padding: EdgeInsets.only(bottom: bottomInset),
      child: Container(
        decoration: BoxDecoration(
          color: theme.scaffoldBackgroundColor,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(isDark ? 0.45 : 0.16),
              blurRadius: 24,
              offset: const Offset(0, -4),
            ),
          ],
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
            child: _pendingImportPlan != null
                ? _buildImportPreview(context, _pendingImportPlan!, isZh)
                : _buildMainConnectForm(context, isZh),
          ),
        ),
      ),
    );
  }

  Widget _buildMainConnectForm(BuildContext context, bool isZh) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final hasText = _controller.text.trim().isNotEmpty;
    final accent = theme.colorScheme.primary;
    final showTransferActions = widget.onExportPeers != null ||
        widget.onLoadImportFromClipboard != null;
    final suggestions = hasText && widget.knownPeers.isNotEmpty
        ? filterMobileAutocompletePeers(widget.knownPeers, _controller.text)
            .take(4)
            .toList(growable: false)
        : const <Peer>[];

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Center(
          child: Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: theme.colorScheme.onSurface.withOpacity(0.22),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    isZh ? '新建远程连接' : 'New Remote Connection',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      fontSize: 17,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    isZh
                        ? '输入对方 ID 或 IP 地址'
                        : 'Enter remote ID or IP address',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurface.withOpacity(0.55),
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              key: const Key('mobile_new_conn_close_btn'),
              onPressed: () => Navigator.of(context).pop(),
              icon: Icon(
                Icons.close_rounded,
                size: 22,
                color: theme.colorScheme.onSurface.withOpacity(0.55),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
          decoration: BoxDecoration(
            color: isDark ? theme.cardColor : theme.colorScheme.surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: accent.withOpacity(0.85),
              width: 1.8,
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('mobile_new_conn_id_field'),
                  controller: _controller,
                  focusNode: _focusNode,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: TextInputType.visiblePassword,
                  textInputAction: TextInputAction.go,
                  inputFormatters: [IDTextInputFormatter()],
                  onChanged: _handleTextChanged,
                  onSubmitted: (_) => _handleSubmit(),
                  style: TextStyle(
                    fontFamily: 'WorkSans',
                    fontWeight: FontWeight.bold,
                    fontSize: 24,
                    letterSpacing: 0.6,
                    color: MyTheme.idColor,
                  ),
                  decoration: InputDecoration(
                    border: InputBorder.none,
                    hintText: isZh ? '输入 9 位设备 ID' : 'Enter remote ID',
                    hintStyle: TextStyle(
                      fontWeight: FontWeight.w500,
                      fontSize: 17,
                      letterSpacing: 0,
                      color: theme.colorScheme.onSurface.withOpacity(0.35),
                    ),
                  ),
                ),
              ),
              if (hasText)
                IconButton(
                  key: const Key('mobile_new_conn_clear_btn'),
                  tooltip: isZh ? '清空' : 'Clear',
                  onPressed: _handleClear,
                  icon: Icon(
                    Icons.cancel_rounded,
                    size: 22,
                    color: theme.colorScheme.onSurface.withOpacity(0.45),
                  ),
                ),
            ],
          ),
        ),
        if (suggestions.isNotEmpty) ...[
          const SizedBox(height: 8),
          Material(
            key: const Key('mobile_new_conn_autocomplete_list'),
            color: isDark ? theme.cardColor : theme.colorScheme.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(
                color: theme.dividerColor.withOpacity(isDark ? 0.28 : 0.2),
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < suggestions.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 1,
                      color: theme.dividerColor.withOpacity(0.18),
                    ),
                  InkWell(
                    key: Key('mobile_new_conn_suggestion_${suggestions[i].id}'),
                    onTap: () {
                      final peerId = trimID(suggestions[i].id);
                      if (peerId.isEmpty) return;
                      _controller.id = peerId;
                      widget.onDraftChanged(peerId);
                      _focusNode.unfocus();
                      Navigator.of(context).pop();
                      widget.onConnect(peerId);
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 9),
                      child: Row(
                        children: [
                          Icon(
                            Icons.devices_rounded,
                            size: 16,
                            color: theme.colorScheme.primary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              suggestions[i].alias.trim().isNotEmpty
                                  ? suggestions[i].alias.trim()
                                  : (suggestions[i].hostname.trim().isNotEmpty
                                      ? suggestions[i].hostname.trim()
                                      : formatID(suggestions[i].id)),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            formatID(suggestions[i].id),
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontSize: 12,
                              color:
                                  theme.colorScheme.onSurface.withOpacity(0.55),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            _isRetainedInitialDraft && hasText
                ? (isZh
                    ? '已保留上次手动输入的 ID（点 ✕ 清空）'
                    : 'Retained last manually entered ID (tap × to clear)')
                : (isZh
                    ? '点击立即连接后自动收起，并保留当前输入的 ID'
                    : 'Closes automatically after connecting and keeps this ID'),
            style: theme.textTheme.bodySmall?.copyWith(
              fontSize: 12,
              color: theme.colorScheme.onSurface.withOpacity(0.55),
            ),
          ),
        ),
        const SizedBox(height: 16),
        SizedBox(
          height: 48,
          child: ElevatedButton(
            key: const Key('mobile_new_conn_submit_btn'),
            onPressed: hasText ? _handleSubmit : null,
            style: ElevatedButton.styleFrom(
              backgroundColor: accent,
              foregroundColor: Colors.white,
              disabledBackgroundColor: accent.withOpacity(0.35),
              disabledForegroundColor: Colors.white70,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  isZh ? '立即连接' : 'Connect',
                  style: const TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 6),
                const Icon(Icons.arrow_forward_rounded, size: 19),
              ],
            ),
          ),
        ),
        if (showTransferActions) ...[
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: Divider(
                  height: 1,
                  color: theme.dividerColor.withOpacity(0.35),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Text(
                  isZh ? '设备列表跨端同步' : 'Sync Device List',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: 11.5,
                    color: theme.colorScheme.onSurface.withOpacity(0.48),
                  ),
                ),
              ),
              Expanded(
                child: Divider(
                  height: 1,
                  color: theme.dividerColor.withOpacity(0.35),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              if (widget.onExportPeers != null)
                Expanded(
                  child: OutlinedButton.icon(
                    key: const Key('mobile_export_peers_btn'),
                    onPressed: _busy ? null : _handleExportTap,
                    icon: const Icon(Icons.ios_share_rounded, size: 17),
                    label: Text(
                      isZh ? '导出设备列表' : 'Export List',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                          vertical: 11, horizontal: 10),
                      side: BorderSide(
                        color: theme.dividerColor.withOpacity(0.45),
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                ),
              if (widget.onExportPeers != null &&
                  widget.onLoadImportFromClipboard != null)
                const SizedBox(width: 10),
              if (widget.onLoadImportFromClipboard != null)
                Expanded(
                  child: OutlinedButton.icon(
                    key: const Key('mobile_import_peers_btn'),
                    onPressed: _busy ? null : _handleImportTap,
                    icon: const Icon(Icons.content_paste_go_rounded, size: 17),
                    label: Text(
                      isZh ? '从剪贴板导入' : 'Import Clipboard',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                          vertical: 11, horizontal: 10),
                      side: BorderSide(
                        color: theme.dividerColor.withOpacity(0.45),
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildImportPreview(
      BuildContext context, PeerImportPlan plan, bool isZh) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final cardBg = isDark ? theme.cardColor : theme.colorScheme.surface;
    final subtitleParts = <String>[
      isZh
          ? '新增 ${plan.newCount} 台，已存在 ${plan.existingCount} 台（增量合并）'
          : '${plan.newCount} new, ${plan.existingCount} existing (merge)',
      if (plan.skippedSelfCount > 0)
        isZh ? '已自动剔除本机 ID' : 'self ID skipped',
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Center(
          child: Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: theme.colorScheme.onSurface.withOpacity(0.22),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            IconButton(
              key: const Key('mobile_import_back_btn'),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
              onPressed: _busy
                  ? null
                  : () {
                      setState(() {
                        _pendingImportPlan = null;
                      });
                    },
              icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 18),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    isZh ? '确认导入设备' : 'Confirm Device Import',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      fontSize: 17,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitleParts.join(' · '),
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontSize: 12,
                      color: theme.colorScheme.onSurface.withOpacity(0.58),
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              onPressed: () => Navigator.of(context).pop(),
              icon: Icon(
                Icons.close_rounded,
                size: 22,
                color: theme.colorScheme.onSurface.withOpacity(0.55),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 280),
          child: ListView.separated(
            shrinkWrap: true,
            itemCount: plan.items.length,
            separatorBuilder: (_, __) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final item = plan.items[index];
              final p = item.peer;
              final badgeColor = item.isNew
                  ? const Color(0xFF10B981)
                  : const Color(0xFFF59E0B);
              final badgeText = item.isNew
                  ? (isZh ? '新增' : 'New')
                  : (item.existingAlias.isNotEmpty
                      ? (isZh ? '已存在·保留原别名' : 'Exists · keep alias')
                      : (isZh ? '已存在' : 'Exists'));
              return Container(
                key: Key('mobile_import_preview_${p.id}'),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: theme.dividerColor.withOpacity(0.28),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 6,
                            runSpacing: 4,
                            children: [
                              Text(
                                item.displayTitle == p.id
                                    ? formatID(p.id)
                                    : item.displayTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 14,
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 1.5),
                                decoration: BoxDecoration(
                                  color: badgeColor.withOpacity(0.14),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  badgeText,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: badgeColor,
                                  ),
                                ),
                              ),
                              if (item.willAddFav)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 6, vertical: 1.5),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF59E0B)
                                        .withOpacity(0.14),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    isZh ? '+收藏 ★' : '+Fav ★',
                                    style: const TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w600,
                                      color: Color(0xFFF59E0B),
                                    ),
                                  ),
                                )
                              else if (p.fav)
                                const Icon(Icons.star_rounded,
                                    size: 15, color: Color(0xFFF59E0B)),
                            ],
                          ),
                          const SizedBox(height: 3),
                          Text(
                            p.platform.isNotEmpty
                                ? '${formatID(p.id)} · ${p.platform}'
                                : formatID(p.id),
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontSize: 12,
                              color:
                                  theme.colorScheme.onSurface.withOpacity(0.55),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 16),
        SizedBox(
          height: 48,
          child: ElevatedButton.icon(
            key: const Key('mobile_import_confirm_btn'),
            onPressed: _busy ? null : _handleConfirmImportTap,
            icon: const Icon(Icons.check_rounded, size: 20),
            label: Text(
              isZh
                  ? '确认导入 (${plan.items.length} 台)'
                  : 'Import (${plan.items.length})',
              style: const TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF10B981),
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Centered confirmation dialog shown right after exporting the device list.
class MobilePeerExportResultDialog extends StatelessWidget {
  final PeerExportSummary summary;
  final bool? forceZh;

  const MobilePeerExportResultDialog({
    super.key,
    required this.summary,
    this.forceZh,
  });

  @override
  Widget build(BuildContext context) {
    final isZh = forceZh ?? _useChineseLabels(context);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final boxBg = isDark
        ? theme.colorScheme.onSurface.withOpacity(0.06)
        : theme.colorScheme.onSurface.withOpacity(0.04);

    return Dialog(
      key: const Key('mobile_export_result_dialog'),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      insetPadding: const EdgeInsets.symmetric(horizontal: 28),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 22, 20, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: const Color(0xFF10B981).withOpacity(0.14),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: const Icon(
                  Icons.check_rounded,
                  color: Color(0xFF10B981),
                  size: 28,
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              isZh ? '设备列表已复制到剪贴板' : 'Device List Copied',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
                fontSize: 16.5,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              isZh
                  ? '可直接粘贴发送到另一台控制端进行导入'
                  : 'Paste and send to another device to import',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurface.withOpacity(0.6),
              ),
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: boxBg,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _ResultStatRow(
                    label: isZh ? '导出总数' : 'Total Exported',
                    value: isZh
                        ? '${summary.totalCount} 台设备'
                        : '${summary.totalCount} devices',
                  ),
                  const SizedBox(height: 8),
                  _ResultStatRow(
                    label: isZh ? '其中已收藏' : 'Favorites',
                    value: isZh ? '${summary.favCount} 台' : '${summary.favCount}',
                  ),
                  if (summary.includedSelfId != null &&
                      summary.includedSelfId!.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    _ResultStatRow(
                      label: isZh ? '自动附带本机 ID' : 'Included This Device',
                      value: formatID(summary.includedSelfId!),
                      valueColor: theme.colorScheme.primary,
                    ),
                  ],
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: Divider(
                      height: 1,
                      color: theme.dividerColor.withOpacity(0.3),
                    ),
                  ),
                  Text(
                    isZh
                        ? '不含连接密码，可安全分享给另一台控制端'
                        : 'Passwords are never included.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontSize: 12,
                      color: theme.colorScheme.onSurface.withOpacity(0.58),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              height: 44,
              child: ElevatedButton(
                key: const Key('mobile_export_result_ok_btn'),
                onPressed: () => Navigator.of(context).pop(),
                style: ElevatedButton.styleFrom(
                  backgroundColor: theme.colorScheme.primary,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: Text(
                  isZh ? '知道了' : 'Got it',
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Centered confirmation dialog shown right after importing a peer list.
class MobilePeerImportResultDialog extends StatelessWidget {
  final PeerImportPlan plan;
  final bool? forceZh;

  const MobilePeerImportResultDialog({
    super.key,
    required this.plan,
    this.forceZh,
  });

  @override
  Widget build(BuildContext context) {
    final isZh = forceZh ?? _useChineseLabels(context);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final boxBg = isDark
        ? theme.colorScheme.onSurface.withOpacity(0.06)
        : theme.colorScheme.onSurface.withOpacity(0.04);

    final newNames = plan.items
        .where((e) => e.isNew)
        .map((e) => e.peer.alias.isNotEmpty ? e.peer.alias : formatID(e.peer.id))
        .take(4)
        .toList();
    final hasMoreNew = plan.newCount > newNames.length;

    return Dialog(
      key: const Key('mobile_import_result_dialog'),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      insetPadding: const EdgeInsets.symmetric(horizontal: 28),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 22, 20, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: const Color(0xFF10B981).withOpacity(0.14),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: const Icon(
                  Icons.check_rounded,
                  color: Color(0xFF10B981),
                  size: 28,
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              isZh ? '导入完成' : 'Import Complete',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
                fontSize: 16.5,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              isZh
                  ? '设备列表已增量合并到当前首页'
                  : 'Devices have been merged into your list',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurface.withOpacity(0.6),
              ),
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: boxBg,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _ResultStatRow(
                    label: isZh ? '新增设备' : 'Added',
                    value: isZh ? '+${plan.newCount} 台' : '+${plan.newCount}',
                    valueColor: const Color(0xFF10B981),
                  ),
                  if (newNames.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      isZh
                          ? '包含：${newNames.join('、')}${hasMoreNew ? ' 等' : ''}'
                          : 'Includes: ${newNames.join(', ')}${hasMoreNew ? ', ...' : ''}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontSize: 12,
                        color: theme.colorScheme.onSurface.withOpacity(0.58),
                      ),
                    ),
                  ],
                  if (plan.existingCount > 0) ...[
                    const SizedBox(height: 8),
                    _ResultStatRow(
                      label: isZh ? '已存在（保留原别名）' : 'Existing (kept alias)',
                      value: isZh
                          ? '${plan.existingCount} 台'
                          : '${plan.existingCount}',
                    ),
                  ],
                  if (plan.favMergedCount > 0) ...[
                    const SizedBox(height: 8),
                    _ResultStatRow(
                      label: isZh ? '同步加入收藏' : 'Added to Favorites',
                      value: isZh
                          ? '★ ${plan.favMergedCount} 台'
                          : '★ ${plan.favMergedCount}',
                      valueColor: const Color(0xFFF59E0B),
                    ),
                  ],
                  if (plan.skippedSelfCount > 0) ...[
                    const SizedBox(height: 8),
                    _ResultStatRow(
                      label: isZh ? '自动剔除本机 ID' : 'Skipped Self ID',
                      value: isZh
                          ? '${plan.skippedSelfCount} 台'
                          : '${plan.skippedSelfCount}',
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              height: 44,
              child: ElevatedButton(
                key: const Key('mobile_import_result_ok_btn'),
                onPressed: () => Navigator.of(context).pop(),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF10B981),
                  foregroundColor: Colors.white,
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: Text(
                  isZh ? '完成' : 'Done',
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ResultStatRow extends StatelessWidget {
  final String label;
  final String value;
  final Color? valueColor;

  const _ResultStatRow({
    required this.label,
    required this.value,
    this.valueColor,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Flexible(
          child: Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              fontSize: 12.5,
              color: theme.colorScheme.onSurface.withOpacity(0.62),
            ),
          ),
        ),
        const SizedBox(width: 12),
        Text(
          value,
          style: theme.textTheme.bodyMedium?.copyWith(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: valueColor ?? theme.colorScheme.onSurface,
          ),
        ),
      ],
    );
  }
}

/// Live FFI-connected unified peer list body for mobile Home.
class MobileHomePeersBody extends StatefulWidget {
  final VoidCallback onTapNewConnection;

  const MobileHomePeersBody({
    super.key,
    required this.onTapNewConnection,
  });

  @override
  State<MobileHomePeersBody> createState() => _MobileHomePeersBodyState();
}

class _MobileHomePeersBodyState extends State<MobileHomePeersBody>
    with WidgetsBindingObserver {
  static const String _onlineHandlerName = 'mobile_home_imported_onlines';
  static const _abListenerKey = 'mobile_home_address_books';
  static const _groupListenerKey = 'mobile_home_groups';

  Timer? _onlineTimer;
  Timer? _localLoadFallbackTimer;
  Worker? _userNameWorker;
  Worker? _sessionRevisionWorker;
  Future<void>? _accountLoad;
  DateTime? _lastAccountSync;
  List<String> _accountFavoriteIds = const [];
  String _syncedSessionKey = '';
  String _accountSyncAttemptedSessionKey = '';
  bool _accountSyncInFlight = false;
  bool _favPeersLoaded = false;
  bool _recentPeersLoaded = false;
  bool _localPeersLoaded = false;
  String _myId = '';
  Set<String> _lastQueriedIds = {};
  bool _isResumed = true;
  List<TransferPeer> _importedPeers = const [];
  final Map<String, bool> _onlineOverrides = {};
  final Set<String> _syncedAliases = {};
  MobilePeerTabKind _activeTab = MobilePeerTabKind.myDevices;
  String _orderScopeKey = 'local';
  Map<MobilePeerTabKind, List<String>> _peerOrdersByTab = {};

  String _currentSessionKey() => gFFI.userModel.sessionKey;

  String _computeOrderScopeKey() =>
      MobilePeerOrderStore.scopeKeyForUser(gFFI.userModel.userName.value);

  void _reloadPeerOrderForCurrentScope() {
    _orderScopeKey = _computeOrderScopeKey();
    _peerOrdersByTab = MobilePeerOrderStore.loadForScope(_orderScopeKey);
  }

  void _handleReorderPeers(MobilePeerTabKind tab, List<String> newOrderIds) {
    final scopeKey = _computeOrderScopeKey();
    setState(() {
      _orderScopeKey = scopeKey;
      _peerOrdersByTab = {
        ..._peerOrdersByTab,
        tab: newOrderIds,
      };
    });
    unawaited(MobilePeerOrderStore.saveForScopeTab(scopeKey, tab, newOrderIds));
  }

  void _prunePeerFromSavedOrder(String peerId, {required String scopeKey}) {
    final norm = normalizePeerId(peerId);
    if (norm.isEmpty) return;
    if (mounted && _orderScopeKey == scopeKey) {
      var changed = false;
      final next = <MobilePeerTabKind, List<String>>{};
      for (final entry in _peerOrdersByTab.entries) {
        final filtered = entry.value.where((id) => id != norm).toList();
        if (filtered.length != entry.value.length) changed = true;
        if (filtered.isNotEmpty) next[entry.key] = filtered;
      }
      if (changed) {
        setState(() => _peerOrdersByTab = next);
      }
    }
    unawaited(MobilePeerOrderStore.removePeerIdFromScope(scopeKey, peerId));
  }

  List<MobilePeerTabKind> _visibleTabs(bool isLoggedIn) {
    final abEnabled = !(bind.isDisableAb() || bind.isDisableAccount());
    final groupEnabled =
        !(bind.isDisableGroupPanel() || bind.isDisableAccount());
    return computeMobilePeerTabs(
      isLoggedIn: isLoggedIn,
      abEnabled: abEnabled,
      groupEnabled: groupEnabled,
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _importedPeers = MobileImportedPeersStore.load();
    _reloadPeerOrderForCurrentScope();
    final initialLoggedIn = gFFI.userModel.isLogin;
    final initialTabs = _visibleTabs(initialLoggedIn);
    _activeTab =
        initialLoggedIn && initialTabs.contains(MobilePeerTabKind.myDevices)
            ? MobilePeerTabKind.myDevices
            : initialTabs.first;
    gFFI.favoritePeersModel.addListener(_onFavoritesChanged);
    gFFI.recentPeersModel.addListener(_onRecentPeersChanged);
    _userNameWorker = ever(gFFI.userModel.userName, (String name) {
      if (!mounted) return;
      final nowLoggedIn = name.isNotEmpty;
      _syncedSessionKey = '';
      _accountSyncAttemptedSessionKey = '';
      _accountFavoriteIds = const [];
      _lastQueriedIds = _currentSections().allPeerIds.toSet();
      final tabs = _visibleTabs(nowLoggedIn);
      setState(() {
        _reloadPeerOrderForCurrentScope();
        if (nowLoggedIn && tabs.contains(MobilePeerTabKind.myDevices)) {
          _activeTab = MobilePeerTabKind.myDevices;
        } else if (!tabs.contains(_activeTab)) {
          _activeTab = tabs.first;
        }
      });
      if (name.isEmpty) return;
      _loadSyncedAccountPeers(force: true);
    });
    // Handles SSO/password logins where `userName` is published before
    // `access_token` is persisted: once `refreshCurrentUser` completes and
    // bumps `sessionRevision`, kick off the cloud sync cleanly.
    _sessionRevisionWorker = ever(gFFI.userModel.sessionRevision, (_) {
      if (!mounted) return;
      final sessionKey = _currentSessionKey();
      if (sessionKey.isEmpty) return;
      if (_accountLoad == null &&
          _syncedSessionKey != sessionKey &&
          _accountSyncAttemptedSessionKey != sessionKey) {
        _loadSyncedAccountPeers();
      }
    });
    gFFI.abModel.addPeerUpdateListener(_abListenerKey, _onAccountPeersChanged);
    gFFI.groupModel
        .addPeerUpdateListener(_groupListenerKey, _onAccountPeersChanged);
    gFFI.abModel.peersModel.addListener(_onPeersChanged);
    gFFI.groupModel.peersModel.addListener(_onPeersChanged);
    mobileImportedPeersRevision.addListener(_onImportedChanged);
    KapiPeerThumbnailStore.instance.revision.addListener(_onThumbnailsChanged);
    unawaited(KapiPeerThumbnailStore.instance.ensureInitialized());
    KapiActiveSessionStore.instance.addListener(_onActiveSessionsChanged);
    KapiActiveSessionStore.instance.acquirePolling();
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
    _favPeersLoaded = gFFI.favoritePeersModel.peers.isNotEmpty;
    _recentPeersLoaded = gFFI.recentPeersModel.peers.isNotEmpty;
    _localPeersLoaded =
        _favPeersLoaded || _recentPeersLoaded || _importedPeers.isNotEmpty;
    if (!_localPeersLoaded) {
      _localLoadFallbackTimer = Timer(const Duration(milliseconds: 600), () {
        if (!mounted || _localPeersLoaded) return;
        setState(() => _localPeersLoaded = true);
      });
    }
    _hydrateLocalFavorites();
    _loadAllPeers();
    _startOnlinePolling();
  }

  void _onThumbnailsChanged() {
    if (!mounted) return;
    setState(() {});
  }

  String _myPeerId = '';

  void _onActiveSessionsChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _hydrateLocalFavorites() {
    unawaited(bind.mainGetFav().then((favs) {
      if (!mounted || listEquals(favs, _accountFavoriteIds)) return;
      setState(() => _accountFavoriteIds = favs);
    }).catchError((_) {}));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    gFFI.favoritePeersModel.removeListener(_onFavoritesChanged);
    gFFI.recentPeersModel.removeListener(_onRecentPeersChanged);
    _userNameWorker?.dispose();
    _sessionRevisionWorker?.dispose();
    gFFI.abModel.removePeerUpdateListener(_abListenerKey);
    gFFI.groupModel.removePeerUpdateListener(_groupListenerKey);
    gFFI.abModel.peersModel.removeListener(_onPeersChanged);
    gFFI.groupModel.peersModel.removeListener(_onPeersChanged);
    mobileImportedPeersRevision.removeListener(_onImportedChanged);
    KapiPeerThumbnailStore.instance.revision
        .removeListener(_onThumbnailsChanged);
    KapiActiveSessionStore.instance.removeListener(_onActiveSessionsChanged);
    KapiActiveSessionStore.instance.releasePolling();
    platformFFI.unregisterEventHandler(
      'callback_query_onlines',
      _onlineHandlerName,
    );
    _onlineTimer?.cancel();
    _localLoadFallbackTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _isResumed = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _lastAccountSync = null;
      KapiActiveSessionStore.instance.setBackgrounded(true);
    } else if (_isResumed) {
      // Always unpause active-session polling on app resume even if the user
      // resumed while inside RemotePage (where isInMainPage is temporarily false),
      // so popping back to Home never stays deadlocked in _backgrounded=true.
      KapiActiveSessionStore.instance.setBackgrounded(false);
      if (stateGlobal.isInMainPage) {
        final now = DateTime.now();
        final lastSync = _lastAccountSync;
        if (lastSync == null ||
            now.difference(lastSync) > const Duration(seconds: 5)) {
          _lastAccountSync = now;
          _loadAllPeers(force: true);
          unawaited(maybeRefreshKapiAccountTrust(
            refreshUser: () =>
                gFFI.userModel.refreshCurrentUser(refreshOtherModels: false),
          ));
        }
      }
    }
  }

  void _handleOnlineEvent(Map<String, dynamic> evt) {
    if (applyMobileOnlineEvent(evt, _onlineOverrides) && mounted) {
      setState(() {});
    }
  }

  Future<void> _loadAllPeers({bool force = false}) async {
    bind.mainLoadFavPeers();
    bind.mainLoadRecentPeers();
    if (!isIOS) {
      final myId = normalizePeerId(await bind.mainGetMyId());
      if (!mounted) return;
      if (myId != _myId) setState(() => _myId = myId);
    }
    await _loadSyncedAccountPeers(force: force);
  }

  void _onAccountPeersChanged() {
    final sessionKey = _currentSessionKey();
    if (_syncedSessionKey != sessionKey) {
      _syncedSessionKey = '';
      _accountFavoriteIds = const [];
    }
    _onPeersChanged();
    // Password login can publish the username before persisting the token.
    if (mounted &&
        sessionKey.isNotEmpty &&
        _accountLoad == null &&
        (_syncedSessionKey != sessionKey ||
            (!bind.isDisableAb() &&
                gFFI.abModel.listInitialized &&
                gFFI.abModel.addressbooks.values.any((ab) => !ab.initialized)))) {
      _loadSyncedAccountPeers();
    }
  }

  Future<void> _loadSyncedAccountPeers({bool force = false}) async {
    final sessionKey = _currentSessionKey();
    if (sessionKey.isEmpty) return;
    if (gFFI.userModel.networkError.value.isNotEmpty) {
      if (!force) {
        if (mounted && _accountSyncAttemptedSessionKey != sessionKey) {
          setState(() => _accountSyncAttemptedSessionKey = sessionKey);
        }
        return;
      }
      await gFFI.userModel.refreshCurrentUser(refreshOtherModels: false);
      if (!mounted ||
          sessionKey != _currentSessionKey() ||
          gFFI.userModel.networkError.value.isNotEmpty) {
        if (mounted && sessionKey == _currentSessionKey()) {
          setState(() => _accountSyncAttemptedSessionKey = sessionKey);
        }
        return;
      }
    }
    while (_accountLoad != null) {
      await _accountLoad;
      if (!mounted || sessionKey != _currentSessionKey()) return;
      if (!force && _syncedSessionKey == sessionKey) return;
    }
    if (mounted) {
      setState(() => _accountSyncInFlight = true);
    }
    try {
      if (_isResumed) _lastAccountSync = DateTime.now();
      _accountLoad = _pullAccountPeers(sessionKey, force: force);
      await _accountLoad;
    } finally {
      _accountLoad = null;
      _accountSyncInFlight = false;
      if (mounted && sessionKey == _currentSessionKey()) {
        _accountSyncAttemptedSessionKey = sessionKey;
      }
      if (mounted) {
        setState(() {});
      }
    }
  }

  Future<void> _pullAccountPeers(String sessionKey, {required bool force}) async {
    bool stillCurrent() => mounted && sessionKey == _currentSessionKey();
    final abModel = gFFI.abModel;
    await Future.wait([
      if (!bind.isDisableAb())
        abModel.pullAllBooksForCurrentSession(force: force, quiet: true),
      if (!bind.isDisableGroupPanel())
        gFFI.groupModel.pull(force: force, quiet: true),
    ]);
    if (!stillCurrent()) return;
    final booksReady = !bind.isDisableAb() &&
        abModel.listInitialized &&
        abModel.addressbooks.values.any((ab) => ab.initialized);
    final groupsReady =
        !bind.isDisableGroupPanel() && gFFI.groupModel.initialized;
    if (!booksReady && !groupsReady) return;
    final favs = await bind.mainGetFav();
    if (!stillCurrent()) return;
    setState(() {
      _accountFavoriteIds = favs;
      _syncedSessionKey = sessionKey;
    });
    _queryAllOnlines();
  }

  void _startOnlinePolling() async {
    final isPublic = await bind.mainIsUsingPublicServer();
    if (!mounted) return;
    final interval = isPublic
        ? const Duration(seconds: 20)
        : const Duration(seconds: 6);
    _onlineTimer?.cancel();
    _onlineTimer = Timer.periodic(interval, (_) {
      if (!mounted || !_isResumed || !stateGlobal.isInMainPage) return;
      _queryAllOnlines(force: true);
    });
  }

  MobileHomeSections _currentSections() {
    List<Peer> personal = const [];
    final shared = <MobileSharedPeerInput>[];
    List<Peer> groups = const [];
    final user = gFFI.userModel;
    final currentSession = _currentSessionKey();
    final synced =
        _syncedSessionKey.isNotEmpty && _syncedSessionKey == currentSession;
    final abModel = gFFI.abModel;
    final groupModel = gFFI.groupModel;
    // If live in-memory books/groups are already initialized for this session
    // (e.g. returning from Settings tab), render them immediately on Frame 1.
    final hasLiveAb = !bind.isDisableAb() &&
        currentSession.isNotEmpty &&
        abModel.listInitialized;
    final hasLiveGroups = !bind.isDisableGroupPanel() &&
        currentSession.isNotEmpty &&
        groupModel.initialized;
    // Cold-start personal AB disk cache (verified against current access_token)
    // renders immediately on My Devices; shared AB & group caches wait for live
    // sync because disk cache omits sharedPassword/owner/loginName.
    final hasPersonalAbCache = !synced &&
        !hasLiveAb &&
        user.isLogin &&
        !bind.isDisableAb() &&
        abModel.hasLoadedCacheForCurrentSession;
    if (synced || hasLiveAb || hasLiveGroups || hasPersonalAbCache) {
      bool otherDevice(Peer peer) => isIOS || _myId.isEmpty || peer.id != _myId;
      if (hasLiveAb) {
        for (final ab in abModel.addressbooks.values) {
          if (!ab.initialized) continue;
          if (ab.isPersonal()) {
            if (ab.isLegacy() == abModel.legacyMode.value) {
              personal = ab.peers.where(otherDevice).toList();
            }
            continue;
          }
          final profile = ab.sharedProfile();
          final owner = profile?.owner.trim() ?? '';
          final info = profile?.info;
          final rawPw = info is Map ? info['password'] : null;
          final password = rawPw is String && rawPw.isNotEmpty ? rawPw : '';
          for (final peer in ab.peers.where(otherDevice)) {
            shared.add(MobileSharedPeerInput(
              peer: peer,
              ownerLabel: owner.isEmpty ? ab.name() : owner,
              sharedPassword: peer.password.isEmpty ? password : peer.password,
              sharedAbName: ab.name(),
            ));
          }
        }
      } else if (hasPersonalAbCache) {
        for (final ab in abModel.addressbooks.values) {
          if (!ab.isPersonal() || ab.peers.isEmpty) continue;
          if (ab.isLegacy() == abModel.legacyMode.value) {
            personal = ab.peers.where(otherDevice).toList();
          }
        }
      }
      if (hasLiveGroups) {
        groups = groupModel.peers.where(otherDevice).toList();
      }
    }
    return buildMobileHomeSections(
      favPeers: gFFI.favoritePeersModel.peers,
      lanPeers: const [],
      recentPeers: gFFI.recentPeersModel.peers,
      importedPeers: _importedPeers,
      onlineOverrides: _onlineOverrides,
      personalAbPeers: personal,
      sharedPeers: shared,
      groupPeers: groups,
      currentUserName: user.userName.value,
      accountFavoriteIds:
          (synced || hasLiveAb || hasLiveGroups || hasPersonalAbCache)
              ? _accountFavoriteIds
              : const [],
      allowLanDiscovery: false,
    );
  }

  void _queryAllOnlines({bool force = false}) {
    final ids = _currentSections().allPeerIds.toSet();
    if (ids.isEmpty) {
      _lastQueriedIds = {};
      return;
    }
    if (force || !setEquals(ids, _lastQueriedIds)) {
      _lastQueriedIds = ids;
      bind.queryOnlines(ids: ids.toList(growable: false));
    }
  }

  void _syncImportedAliasesToRust() {
    if (_importedPeers.isEmpty) return;
    final importedById = <String, TransferPeer>{
      for (final p in _importedPeers) p.id: p,
    };
    for (final live in [
      ...gFFI.recentPeersModel.peers,
      ...gFFI.favoritePeersModel.peers,
    ]) {
      final imported = importedById[live.id];
      if (imported != null &&
          imported.alias.isNotEmpty &&
          live.alias.trim().isEmpty &&
          _syncedAliases.add(live.id)) {
        bind.mainSetPeerAlias(id: live.id, alias: imported.alias);
      }
    }
  }

  void _markLocalPeersLoadedIfReady() {
    if (_localPeersLoaded) return;
    if ((_favPeersLoaded && _recentPeersLoaded) ||
        gFFI.favoritePeersModel.peers.isNotEmpty ||
        gFFI.recentPeersModel.peers.isNotEmpty ||
        _importedPeers.isNotEmpty) {
      _localPeersLoaded = true;
      _localLoadFallbackTimer?.cancel();
      _localLoadFallbackTimer = null;
    }
  }

  void _onFavoritesChanged() async {
    if (gFFI.favoritePeersModel.event == UpdateEvent.load ||
        gFFI.favoritePeersModel.peers.isNotEmpty) {
      _favPeersLoaded = true;
      _markLocalPeersLoadedIfReady();
    }
    _onPeersChanged();
    final sessionKey = _syncedSessionKey;
    if (sessionKey.isEmpty ||
        sessionKey != _currentSessionKey() ||
        gFFI.favoritePeersModel.event != UpdateEvent.load) return;
    final favs = await bind.mainGetFav();
    if (mounted &&
        sessionKey == _currentSessionKey() &&
        !listEquals(favs, _accountFavoriteIds)) {
      setState(() => _accountFavoriteIds = favs);
    }
  }

  void _onRecentPeersChanged() {
    if (gFFI.recentPeersModel.event == UpdateEvent.load ||
        gFFI.recentPeersModel.peers.isNotEmpty) {
      _recentPeersLoaded = true;
      _markLocalPeersLoadedIfReady();
    }
    _onPeersChanged();
  }

  void _onPeersChanged() {
    if (!mounted) return;
    _syncImportedAliasesToRust();
    setState(() {});
    _queryAllOnlines();
  }

  void _onImportedChanged() {
    if (!mounted) return;
    setState(() {
      _importedPeers = MobileImportedPeersStore.load();
    });
    _queryAllOnlines(force: true);
  }

  Future<void> _handleRefresh() async {
    _importedPeers = MobileImportedPeersStore.load();
    final user = gFFI.userModel;
    if (user.isLogin || bind.mainGetLocalOption(key: 'access_token').isNotEmpty) {
      await user.refreshCurrentUser(refreshOtherModels: false);
      if (!mounted) return;
    }
    await _loadAllPeers(force: true);
    if (!mounted) return;
    unawaited(KapiActiveSessionStore.instance.refresh(force: true));
    _queryAllOnlines(force: true);
    await Future.delayed(const Duration(milliseconds: 300));
  }

  bool _canUseEntry(MobileHomePeerEntry entry, String sessionKey) {
    if (!mounted) return false;
    if (!(entry.isShared || entry.isSyncedPersonal)) return true;
    final current = _currentSessionKey();
    if (sessionKey.isEmpty || sessionKey != current) return false;
    if (sessionKey == _syncedSessionKey) return true;
    if ((!bind.isDisableAb() && gFFI.abModel.listInitialized) ||
        (!bind.isDisableGroupPanel() && gFFI.groupModel.initialized)) {
      return true;
    }
    return entry.isSyncedPersonal &&
        gFFI.abModel.hasLoadedCacheForCurrentSession;
  }

  Future<void> _handleToggleFavorite(
      MobileHomePeerEntry entry, String sessionKey) async {
    final favs = (await bind.mainGetFav()).toList();
    if (!_canUseEntry(entry, sessionKey)) return;
    final isZh = _useChineseLabels(context);
    if (entry.isFavorite) {
      if (favs.remove(entry.peer.id)) {
        await bind.mainStoreFav(favs: favs);
      }
      await MobileImportedPeersStore.setFav(entry.peer.id, false);
      showToast(isZh ? '已取消收藏' : translate('Remove from Favorites'));
    } else {
      if (!favs.contains(entry.peer.id)) {
        favs.add(entry.peer.id);
        await bind.mainStoreFav(favs: favs);
      }
      await MobileImportedPeersStore.setFav(entry.peer.id, true);
      showToast(isZh ? '已置顶到收藏' : translate('Add to Favorites'));
    }
    bind.mainLoadFavPeers();
    bind.mainLoadRecentPeers();
    if (mounted && sessionKey.isNotEmpty && sessionKey == _currentSessionKey()) {
      setState(() => _accountFavoriteIds = favs);
    }
  }

  Future<void> _handleTapPeer(MobileHomePeerEntry entry, String sessionKey,
      {bool isFileTransfer = false}) async {
    if (entry.isShared || entry.isSyncedPersonal) {
      return _accountPeerConnect(entry, sessionKey)(
          isFileTransfer: isFileTransfer);
    }
    if (!_canUseEntry(entry, sessionKey)) return;
    connectInPeerTab(context, entry.peer, entry.sourceTab,
        isFileTransfer: isFileTransfer);
  }

  PeerCardConnect _accountPeerConnect(
      MobileHomePeerEntry entry, String sessionKey) {
    return ({
      bool isFileTransfer = false,
      bool isViewCamera = false,
      bool isTcpTunneling = false,
      bool isRDP = false,
      bool isTerminal = false,
      bool isTerminalRunAsAdmin = false,
      String loginMethod = '',
    }) async {
      if (!_canUseEntry(entry, sessionKey)) return;
      final peer = entry.peer;
      if (peer.alias.isNotEmpty &&
          (await bind.mainGetPeerOption(id: peer.id, key: 'alias')).isEmpty) {
        if (!_canUseEntry(entry, sessionKey)) return;
        await bind.mainSetPeerAlias(id: peer.id, alias: peer.alias);
      }
      if (!_canUseEntry(entry, sessionKey)) return;
      if (isTerminalRunAsAdmin) setEnvTerminalAdmin();
      connect(context, peer.id,
          password: entry.isShared ? entry.sharedPassword : null,
          isSharedPassword:
              entry.isShared ? entry.sharedPassword.isNotEmpty : null,
          isFileTransfer: isFileTransfer,
          isViewCamera: isViewCamera,
          isTcpTunneling: isTcpTunneling,
          isRDP: isRDP,
          isTerminal: isTerminal,
          loginMethod: loginMethod);
    };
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

  Future<void> _handleOpenMenu(
      MobileHomePeerEntry entry, Offset globalPos, String sessionKey) async {
    if (!_canUseEntry(entry, sessionKey)) return;
    final menuScopeKey = _orderScopeKey;
    final peer = entry.peer;
    final isZh = _useChineseLabels(context);
    final personalAb = _findPersonalAb();
    final isInPersonalAb = personalAb != null &&
        personalAb.peers.any((p) => p.id == peer.id);
    final canAddToMyDevices = gFFI.userModel.isLogin &&
        personalAb != null &&
        personalAb.canWrite() &&
        !isInPersonalAb;
    final sharedAb = entry.sharedAbName.isNotEmpty
        ? gFFI.abModel.addressbooks[entry.sharedAbName]
        : null;
    final writableAb = (sharedAb != null && sharedAb.canWrite())
        ? sharedAb
        : (entry.isSyncedPersonal && personalAb != null && personalAb.canWrite()
            ? personalAb
            : null);
    final canRename = !entry.isAccountOnly || writableAb != null;
    final canRemove = !entry.isAccountOnly || writableAb != null;

    var hasSavedPassword = peer.hash.isNotEmpty ||
        (personalAb != null &&
            personalAb.peers
                .any((p) => p.id == peer.id && p.hash.isNotEmpty));
    if (!hasSavedPassword && !entry.isImportedOnly) {
      try {
        hasSavedPassword = await bind.mainPeerHasPassword(id: peer.id);
      } catch (_) {}
    }
    if (!_canUseEntry(entry, sessionKey)) return;

    final canShare = gFFI.userModel.isLogin &&
        entry.isSyncedPersonal &&
        !entry.isShared &&
        peer.ownedByMe;
    final canUnbind = gFFI.userModel.isLogin &&
        entry.isSyncedPersonal &&
        !entry.isShared &&
        peer.ownedByMe;

    final items = buildMobilePeerPopupMenuEntries(
      context: context,
      entry: entry,
      isZh: isZh,
      canAddToMyDevices: canAddToMyDevices,
      hasSavedPassword: hasSavedPassword,
      canShare: canShare,
      canUnbind: canUnbind,
      canRename: canRename,
      canRemove: canRemove,
    );
    if (!mounted || items.isEmpty) return;

    final selected = await showMenu<MobilePeerMenuAction>(
      context: context,
      position: RelativeRect.fromLTRB(
        globalPos.dx,
        globalPos.dy,
        globalPos.dx,
        globalPos.dy,
      ),
      items: items,
      elevation: 8,
    );
    if (!_canUseEntry(entry, sessionKey) || selected == null) return;

    switch (selected) {
      case MobilePeerMenuAction.copyId:
        final normalized = normalizePeerId(peer.id);
        final toCopy = normalized.isNotEmpty ? normalized : peer.id.trim();
        if (toCopy.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: toCopy));
          showToast(isZh ? '已复制设备 ID' : 'Device ID copied');
        }
        break;
      case MobilePeerMenuAction.fileTransfer:
        await _handleTapPeer(entry, sessionKey, isFileTransfer: true);
        break;
      case MobilePeerMenuAction.shareDevice:
        await showKapiShareDeviceDialog(
          context,
          peer: peer,
          isZh: isZh,
        );
        break;
      case MobilePeerMenuAction.unbindDevice:
        final isSelf = !isIOS &&
            _myId.isNotEmpty &&
            normalizePeerId(peer.id) == _myId;
        final unbound = await showKapiUnbindDeviceDialog(
          context,
          peer: peer,
          isSelf: isSelf,
          isZh: isZh,
          onUnbound: () async {
            if (isSelf) {
              await clearKapiAccountTrust();
            }
            await gFFI.userModel.refreshCurrentUser(refreshOtherModels: false);
            await _loadAllPeers(force: true);
          },
        );
        if (unbound) {
          unawaited(KapiPeerThumbnailStore.instance.deleteThumbnail(peer.id));
          _prunePeerFromSavedOrder(peer.id, scopeKey: menuScopeKey);
          showToast(isZh ? '已解绑设备' : 'Device unbound');
        }
        break;
      case MobilePeerMenuAction.toggleFavorite:
        await _handleToggleFavorite(entry, sessionKey);
        break;
      case MobilePeerMenuAction.addToMyDevices:
        final personalName = gFFI.abModel.personalAddressBookName();
        final err =
            await gFFI.abModel.addPeersTo([peer.toJson()], personalName);
        if (err == null || err.isEmpty) {
          showToast(translate('Successful'));
        } else {
          showToast(err);
        }
        break;
      case MobilePeerMenuAction.rename:
        renameDialog(
          oldName: peer.alias,
          onSubmit: (newName) async {
            final trimmed = newName.trim();
            if (entry.isImportedOnly) {
              await MobileImportedPeersStore.updateAlias(peer.id, trimmed);
            } else {
              await bind.mainSetPeerAlias(id: peer.id, alias: trimmed);
              if (_importedPeers.any((p) => p.id == peer.id)) {
                await MobileImportedPeersStore.updateAlias(peer.id, trimmed);
              }
            }
            if (writableAb != null) {
              await writableAb.changeAlias(id: peer.id, alias: trimmed);
              await writableAb.pullAb(quiet: true);
            }
            bind.mainLoadRecentPeers();
            bind.mainLoadFavPeers();
            showToast(translate('Successful'));
          },
        );
        break;
      case MobilePeerMenuAction.forgetPassword:
        await bind.mainForgetPassword(id: peer.id);
        if (entry.isSyncedPersonal &&
            personalAb != null &&
            personalAb.canWrite()) {
          await personalAb.changePersonalHashPassword(peer.id, '');
          await personalAb.pullAb(quiet: true);
        }
        showToast(translate('Successful'));
        break;
      case MobilePeerMenuAction.remove:
        deleteConfirmDialog(() async {
          await removeMobileHomePeer(
            entry: entry,
            getFavs: () => bind.mainGetFav(),
            storeFavs: (favs) => bind.mainStoreFav(favs: favs),
            loadFavPeers: () => bind.mainLoadFavPeers(),
            setImportedFav: MobileImportedPeersStore.setFav,
            removeImportedPeer: MobileImportedPeersStore.remove,
            removeLocalPeer: (id) => bind.mainRemovePeer(id: id),
            loadRecentPeers: () => bind.mainLoadRecentPeers(),
            removeDiscoveredPeer: (id) => bind.mainRemoveDiscovered(id: id),
            loadLanPeers: () {},
            onFavoritesUpdated: (favs) {
              if (mounted &&
                  sessionKey.isNotEmpty &&
                  sessionKey == _currentSessionKey()) {
                setState(() => _accountFavoriteIds = favs);
              }
            },
            deleteFromWritableAb: writableAb == null
                ? null
                : (id) async {
                    await writableAb.deletePeers([id]);
                    await writableAb.pullAb(quiet: true);
                  },
            deleteFromPersonalAb:
                (personalAb != null && personalAb.canWrite())
                    ? (id) async {
                        await personalAb.deletePeers([id]);
                        await personalAb.pullAb(quiet: true);
                      }
                    : null,
            removeThumbnail: KapiPeerThumbnailStore.instance.deleteThumbnail,
          );
          _prunePeerFromSavedOrder(peer.id, scopeKey: menuScopeKey);
          showToast(translate('Successful'));
        }, '${isZh ? '移除' : translate('Remove')} "${peer.alias.isEmpty ? formatID(peer.id) : peer.alias}"?');
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      // Observe UserModel session revision & refresh state so expired-token
      // 401 resets (when userName was already empty) always trigger a rebuild.
      final sessionRev = gFFI.userModel.sessionRevision.value;
      final refreshingUser = gFFI.userModel.refreshingCurrentUser.value;
      final currentSession = _currentSessionKey();
      final isLoggedIn = gFFI.userModel.isLogin;
      final hasAccessToken =
          bind.mainGetLocalOption(key: 'access_token').isNotEmpty;
      final restoringSession = !isLoggedIn &&
          hasAccessToken &&
          (refreshingUser || sessionRev == 0);
      final hasSyncedSession =
          _syncedSessionKey.isNotEmpty && _syncedSessionKey == currentSession;
      final hasLiveInMemorySession = !hasSyncedSession &&
          isLoggedIn &&
          currentSession.isNotEmpty &&
          ((!bind.isDisableAb() && gFFI.abModel.listInitialized) ||
              (!bind.isDisableGroupPanel() && gFFI.groupModel.initialized));
      final hasCachedSession = !hasSyncedSession &&
          !hasLiveInMemorySession &&
          isLoggedIn &&
          !bind.isDisableAb() &&
          gFFI.abModel.hasLoadedCacheForCurrentSession;
      final sessionKey = hasSyncedSession
          ? _syncedSessionKey
          : ((hasLiveInMemorySession || hasCachedSession)
              ? currentSession
              : '');
      final sections = _currentSections();
      final tabs = _visibleTabs(isLoggedIn);
      final activeTab = tabs.contains(_activeTab) ? _activeTab : tabs.first;
      final pendingCount =
          (hasSyncedSession || hasLiveInMemorySession) &&
                  activeTab == MobilePeerTabKind.myDevices
              ? gFFI.abModel.pendingPreLoginSyncPeers.length
              : 0;
      final isSyncing = gFFI.abModel.syncingPreLoginPeers.value;
      final abEnabled = !bind.isDisableAb();
      final groupEnabled = !bind.isDisableGroupPanel();
      final cloudPanelsEnabled =
          !bind.isDisableAccount() && (abEnabled || groupEnabled);
      final isCloudTab = isLoggedIn &&
          (activeTab == MobilePeerTabKind.myDevices ||
              activeTab == MobilePeerTabKind.shared);
      final isCloudContext =
          isCloudTab || (restoringSession && cloudPanelsEnabled);
      final tabEmpty = activeTab == MobilePeerTabKind.myDevices
          ? (isLoggedIn
              ? sections.syncedPersonal.isEmpty
              : (sections.favorites.isEmpty && sections.recent.isEmpty))
          : sections.shared.isEmpty;
      final groupErr = groupEnabled ? gFFI.groupModel.groupLoadError.value : '';
      final abErr = abEnabled ? gFFI.abModel.abPullError.value : '';
      final errorMessage = isCloudContext && tabEmpty
          ? (gFFI.userModel.networkError.value.isNotEmpty
              ? gFFI.userModel.networkError.value
              : (abErr.isNotEmpty
                  ? abErr
                  : ((groupErr.isNotEmpty &&
                          (!abEnabled ||
                              activeTab == MobilePeerTabKind.shared))
                      ? groupErr
                      : null)))
          : null;
      final isLoading = computeMobileHomePeersLoading(
        isLoggedIn: isLoggedIn,
        hasAccessToken: restoringSession,
        hasSessionError: errorMessage != null && errorMessage.isNotEmpty,
        isCloudTab: isCloudTab,
        tabEmpty: tabEmpty,
        hasSyncedSession: hasSyncedSession || hasLiveInMemorySession,
        accountSyncInFlight: _accountSyncInFlight,
        accountSyncAttempted: currentSession.isNotEmpty &&
            _accountSyncAttemptedSessionKey == currentSession,
        modelLoading: gFFI.abModel.currentAbLoading.value ||
            gFFI.groupModel.groupLoading.value,
        localPeersLoaded: _localPeersLoaded,
        cloudPanelsEnabled: cloudPanelsEnabled,
        activeTab: activeTab,
        hasSessionKey: currentSession.isNotEmpty,
      );
      return MobileHomeSectionsList(
        sections: sections,
        isSignedIn: isLoggedIn,
        tabs: tabs,
        activeTab: activeTab,
        isLoading: isLoading,
        errorMessage: errorMessage,
        thumbnailLookup: KapiPeerThumbnailStore.instance.thumbnailFor,
        onThumbnailBroken: (id) =>
            unawaited(KapiPeerThumbnailStore.instance.deleteThumbnail(id)),
        activeSessionLookup: KapiActiveSessionStore.instance.sessionFor,
        myPeerId: _myPeerId,
        customOrderByTab: _peerOrdersByTab,
        onReorderPeers: _handleReorderPeers,
        onReorderBlockedByFavorites: () {
          final isZh = _useChineseLabels(context);
          showToast(
            isZh ? '已收藏设备固定置顶' : 'Favorites stay pinned on top',
          );
        },
        pendingPreLoginCount: pendingCount,
        isSyncingPreLogin: isSyncing,
        onSelectTab: (tab) {
          setState(() => _activeTab = tab);
          _queryAllOnlines(force: true);
        },
        onRefreshTap: () => unawaited(_handleRefresh()),
        onSyncPreLoginPeers: () =>
            unawaited(gFFI.abModel.syncPendingPreLoginPeersToAccount()),
        onDismissPreLoginPeers: () =>
            unawaited(gFFI.abModel.dismissPendingPreLoginPeers()),
        onTapPeer: (entry) => _handleTapPeer(entry, sessionKey),
        onToggleFavorite: (entry) => _handleToggleFavorite(entry, sessionKey),
        onOpenMenu: (entry, pos) => _handleOpenMenu(entry, pos, sessionKey),
        onTapNewConnection: widget.onTapNewConnection,
        onRefresh: _handleRefresh,
      );
    });
  }
}
