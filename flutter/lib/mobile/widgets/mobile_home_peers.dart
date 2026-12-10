import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' hide Dialog;
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/kapi_device_manage_dialogs.dart';
import 'package:flutter_hbb/common/widgets/peer_card.dart';
import 'package:flutter_hbb/mobile/peer_transfer.dart';
import 'package:flutter_hbb/models/ab_model.dart';
import 'package:flutter_hbb/models/kapi_account_trust.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart' show Obx, Worker, ever;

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
  for (final spec in specs) {
    if (spec.dividerBefore && items.isNotEmpty) {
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
/// - Logged-out mode shows `favorites`, `lanDiscovered`, and `recent`.
/// - Signed-in mode converges into 3 clean sections: `syncedPersonal` (我的设备),
///   `shared` (共享设备), and `recent` (最近连接), pinning favorites stably in-place
///   and carrying `isLan: true` badges without duplicating peers across sections.
/// - Imported peers (before first connection) seamlessly fill Favorites or
///   Recent and deduplicate automatically once Rust creates a live PeerConfig.
/// - Online status is merged across all sources and [onlineOverrides] so
///   pinning/unpinning never causes a peer's online dot to flicker offline.
MobileHomeSections buildMobileHomeSections({
  required List<Peer> favPeers,
  required List<Peer> lanPeers,
  required List<Peer> recentPeers,
  List<TransferPeer> importedPeers = const [],
  Map<String, bool> onlineOverrides = const {},
  List<Peer> personalAbPeers = const [],
  List<MobileSharedPeerInput> sharedPeers = const [],
  List<Peer> groupPeers = const [],
  String currentUserName = '',
  List<String> accountFavoriteIds = const [],
}) {
  final onlineById = <String, bool>{};
  for (final entry in onlineOverrides.entries) {
    if (entry.key.isNotEmpty) {
      onlineById[entry.key] = entry.value;
    }
  }
  for (final list in <Iterable<Peer>>[
    favPeers,
    lanPeers,
    recentPeers,
    personalAbPeers,
    sharedPeers.map((input) => input.peer),
    groupPeers,
  ]) {
    for (final p in list) {
      if (p.id.isEmpty) continue;
      if (p.online) {
        onlineById[p.id] = true;
      } else {
        onlineById.putIfAbsent(p.id, () => false);
      }
    }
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
    for (final p in lanPeers)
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
      online: onlineById[p.id] ?? p.online,
      sourceTab: PeerTabIndex.fav,
    ));
  }

  // Imported favorited peers that do not yet have a Rust PeerConfig file.
  for (final p in importedPeers) {
    if (!p.fav || p.id.isEmpty || !favIds.add(p.id)) continue;
    final online = onlineById[p.id] ?? false;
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
  for (final p in lanPeers) {
    if (p.id.isEmpty || favIds.contains(p.id) || !lanOnlyIds.add(p.id)) {
      continue;
    }
    lanDiscovered.add(MobileHomePeerEntry(
      peer: enrichWithImportedFallback(p),
      isFavorite: false,
      isLan: true,
      online: onlineById[p.id] ?? p.online,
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
      online: onlineById[p.id] ?? p.online,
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
    final online = onlineById[p.id] ?? false;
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
    for (final peer in lanPeers) peer.id: PeerTabIndex.lan,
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
      online: onlineById[id] ?? peer.online,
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

  // Signed-in mode converges from 5 stacked sections into 3 focused groups:
  // 1) 我的设备 (starred -> passwordless owned -> remaining personal)
  // 2) 共享设备 (starred -> remaining shared/team)
  // 3) 最近连接 (remaining local starred -> recent -> LAN-only, with LAN badge)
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

/// Pure presentation widget for the unified mobile Home peer list.
class MobileHomeSectionsList extends StatelessWidget {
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
  });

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
                  ? '本机有 $pendingPreLoginCount 台登录前连接过的设备'
                  : '$pendingPreLoginCount pre-login local device(s)',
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
            onPressed: isSyncingPreLogin ? null : onDismissPreLoginPeers,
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
            onPressed: isSyncingPreLogin ? null : onSyncPreLoginPeers,
            child: Text(
              isSyncingPreLogin
                  ? (isZh ? '同步中…' : 'Syncing…')
                  : (isZh ? '同步到账号' : 'Sync'),
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isZh = forceZh ?? _useChineseLabels(context);

    Widget content;
    if (sections.isEmpty && pendingPreLoginCount <= 0) {
      content = _buildEmptyState(context, isZh);
    } else {
      final children = <Widget>[];
      if (pendingPreLoginCount > 0) {
        children.add(_buildPreLoginSyncBanner(context, isZh));
      }

      if (sections.favorites.isNotEmpty) {
        children.add(_SectionHeader(
          key: const Key('mobile_home_section_favorites'),
          icon: Icons.star_rounded,
          iconColor: const Color(0xFFF59E0B),
          title: isZh ? '已收藏' : 'Favorites',
          count: sections.favorites.length,
        ));
        for (final entry in sections.favorites) {
          children.add(_buildCard(context, entry, isZh));
        }
      }

      if (sections.lanDiscovered.isNotEmpty) {
        if (children.isNotEmpty) {
          children.add(const SizedBox(height: 12));
        }
        children.add(_SectionHeader(
          key: const Key('mobile_home_section_lan'),
          icon: Icons.wifi_tethering_rounded,
          iconColor: const Color(0xFF10B981),
          title: isZh ? '局域网发现' : 'LAN Discovery',
          count: sections.lanDiscovered.length,
        ));
        for (final entry in sections.lanDiscovered) {
          children.add(_buildCard(context, entry, isZh, showLanBadge: false));
        }
      }

      if (sections.syncedPersonal.isNotEmpty) {
        if (children.isNotEmpty) children.add(const SizedBox(height: 12));
        children.add(_SectionHeader(
          key: const Key('mobile_home_section_synced_personal'),
          title: isZh ? '我的设备' : 'My Devices',
          icon: Icons.cloud_done_rounded,
          iconColor: Theme.of(context).colorScheme.primary,
          count: sections.syncedPersonal.length,
        ));
        for (final entry in sections.syncedPersonal) {
          children.add(_buildCard(context, entry, isZh));
        }
      }

      if (sections.shared.isNotEmpty) {
        if (children.isNotEmpty) children.add(const SizedBox(height: 12));
        children.add(_SectionHeader(
          key: const Key('mobile_home_section_shared'),
          title: isZh ? '共享设备' : 'Shared with Me',
          icon: Icons.people_alt_rounded,
          iconColor: const Color(0xFF6366F1),
          count: sections.shared.length,
        ));
        for (final entry in sections.shared) {
          children.add(_buildCard(context, entry, isZh));
        }
      }

      if (sections.recent.isNotEmpty) {
        if (children.isNotEmpty) {
          children.add(const SizedBox(height: 12));
        }
        children.add(_SectionHeader(
          key: const Key('mobile_home_section_recent'),
          icon: Icons.history_rounded,
          iconColor: Theme.of(context).colorScheme.onSurface.withOpacity(0.55),
          title: isZh ? '最近连接' : 'Recent',
          count: sections.recent.length,
        ));
        for (final entry in sections.recent) {
          children.add(_buildCard(context, entry, isZh));
        }
      }

      content = ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
        children: children,
      );
    }

    if (onRefresh != null) {
      return RefreshIndicator(
        onRefresh: onRefresh!,
        child: content,
      );
    }
    return content;
  }

  Widget _buildEmptyState(BuildContext context, bool isZh) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurface.withOpacity(0.55);
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 72),
      children: [
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: theme.colorScheme.primary.withOpacity(0.1),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Icon(
                Icons.devices_rounded,
                size: 32,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              isZh ? '暂无设备' : 'No devices yet',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              isZh
                  ? '点击右上角 + 输入远程 ID 或导入设备列表'
                  : 'Tap + in the top right to connect or import devices',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: muted),
            ),
            if (onTapNewConnection != null) ...[
              const SizedBox(height: 20),
              ElevatedButton.icon(
                key: const Key('mobile_home_empty_new_connection_btn'),
                onPressed: onTapNewConnection,
                icon: const Icon(Icons.add_rounded, size: 20),
                label: Text(isZh ? '新建连接' : 'New Connection'),
                style: ElevatedButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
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

  Widget _buildCard(
    BuildContext context,
    MobileHomePeerEntry entry,
    bool isZh, {
    bool showLanBadge = true,
  }) {
    final peer = entry.peer;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final title = peer.alias.isEmpty ? formatID(peer.id) : peer.alias;
    final userHost =
        '${peer.username}${peer.username.isNotEmpty && peer.hostname.isNotEmpty ? '@' : ''}${peer.hostname}';
    final subtitle = userHost.isNotEmpty ? userHost : formatID(peer.id);

    final borderColor = entry.isLan && !entry.isFavorite
        ? const Color(0xFF10B981).withOpacity(isDark ? 0.35 : 0.28)
        : theme.dividerColor.withOpacity(isDark ? 0.22 : 0.14);

    final cardColor = isDark ? theme.cardColor : theme.colorScheme.surface;

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: cardColor,
        elevation: isDark ? 0 : 0.5,
        shadowColor: Colors.black.withOpacity(0.08),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: borderColor, width: 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: Key('mobile_peer_card_${peer.id}'),
          onTap: () => onTapPeer(entry),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 11, 6, 11),
            child: Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: str2color('${peer.id}${peer.platform}', 0x7f),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  alignment: Alignment.center,
                  padding: const EdgeInsets.all(6),
                  child: platformIconBuilder != null
                      ? platformIconBuilder!(peer.platform)
                      : (peer.platform.isEmpty
                          ? const Icon(Icons.devices_rounded,
                              size: 26, color: Colors.white)
                          : getPlatformImage(peer.platform, size: 32)),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            margin: const EdgeInsets.only(right: 6),
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: entry.online
                                  ? const Color(0xFF22C55E)
                                  : theme.colorScheme.onSurface
                                      .withOpacity(0.28),
                            ),
                          ),
                          Flexible(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w600,
                                fontSize: 15,
                              ),
                            ),
                          ),
                          if (showLanBadge && entry.isLan) ...[
                            const SizedBox(width: 6),
                            Container(
                              key: Key('mobile_peer_lan_badge_${peer.id}'),
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 6, vertical: 1.5),
                              decoration: BoxDecoration(
                                color:
                                    const Color(0xFF10B981).withOpacity(0.14),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                isZh ? '局域网' : 'LAN',
                                style: const TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFF10B981),
                                ),
                              ),
                            ),
                          ],
                          if (peer.ownedByMe ||
                              peer.passwordlessScope == 'shared') ...[
                            const SizedBox(width: 6),
                            Container(
                              key: Key(
                                  'mobile_peer_passwordless_badge_${peer.id}'),
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 6, vertical: 1.5),
                              decoration: BoxDecoration(
                                color: theme.colorScheme.primary
                                    .withOpacity(0.12),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                isZh ? '免密' : 'Direct',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: theme.colorScheme.primary,
                                ),
                              ),
                            ),
                          ],
                          if (entry.isShared && entry.ownerLabel.isNotEmpty) ...[
                            const SizedBox(width: 4),
                            Flexible(
                              child: Container(
                                key: Key('mobile_peer_shared_badge_${peer.id}'),
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 5, vertical: 2),
                                decoration: BoxDecoration(
                                  color: theme.colorScheme.secondaryContainer,
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  isZh
                                      ? '来自 ${entry.ownerLabel}'
                                      : 'From ${entry.ownerLabel}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    color: theme.colorScheme.onSecondaryContainer,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontSize: 12.5,
                          color: theme.colorScheme.onSurface.withOpacity(0.58),
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  key: Key('mobile_peer_star_${peer.id}'),
                  tooltip: entry.isFavorite
                      ? (isZh ? '取消收藏' : 'Remove from Favorites')
                      : (isZh ? '加入收藏' : 'Add to Favorites'),
                  padding: const EdgeInsets.all(6),
                  constraints:
                      const BoxConstraints(minWidth: 38, minHeight: 38),
                  icon: Icon(
                    entry.isFavorite
                        ? Icons.star_rounded
                        : Icons.star_outline_rounded,
                    size: 22,
                    color: entry.isFavorite
                        ? const Color(0xFFF59E0B)
                        : theme.colorScheme.onSurface.withOpacity(0.36),
                  ),
                  onPressed: () => onToggleFavorite(entry),
                ),
                if (onOpenMenu != null)
                  GestureDetector(
                    key: Key('mobile_peer_menu_btn_${peer.id}'),
                    behavior: HitTestBehavior.opaque,
                    onTapDown: (details) =>
                        onOpenMenu!(entry, details.globalPosition),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 8),
                      child: Icon(
                        Icons.more_vert_rounded,
                        size: 20,
                        color: theme.colorScheme.onSurface.withOpacity(0.45),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final int count;

  const _SectionHeader({
    super.key,
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.count,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final labelColor = theme.colorScheme.onSurface.withOpacity(0.62);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 2, 4, 8),
      child: Row(
        children: [
          Icon(icon, size: 15, color: iconColor),
          const SizedBox(width: 5),
          Text(
            title,
            style: theme.textTheme.labelMedium?.copyWith(
              fontWeight: FontWeight.w600,
              fontSize: 12.5,
              color: labelColor,
            ),
          ),
          const SizedBox(width: 5),
          Text(
            '($count)',
            style: theme.textTheme.labelSmall?.copyWith(
              fontSize: 12,
              color: labelColor.withOpacity(0.75),
            ),
          ),
        ],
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
  final bool? forceZh;

  const MobileNewConnectionSheet({
    super.key,
    required this.initialDraftId,
    required this.onDraftChanged,
    required this.onConnect,
    this.onExportPeers,
    this.onLoadImportFromClipboard,
    this.onConfirmImport,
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
  Worker? _userNameWorker;
  Future<void>? _accountLoad;
  DateTime? _lastAccountSync;
  List<String> _accountFavoriteIds = const [];
  String _syncedSessionKey = '';
  String _myId = '';
  Set<String> _lastQueriedIds = {};
  bool _isResumed = true;
  List<TransferPeer> _importedPeers = const [];
  final Map<String, bool> _onlineOverrides = {};
  final Set<String> _syncedAliases = {};

  String _currentSessionKey() => gFFI.userModel.sessionKey;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _importedPeers = MobileImportedPeersStore.load();
    gFFI.favoritePeersModel.addListener(_onFavoritesChanged);
    gFFI.lanPeersModel.addListener(_onPeersChanged);
    gFFI.recentPeersModel.addListener(_onPeersChanged);
    _userNameWorker = ever(gFFI.userModel.userName, (String name) {
      if (!mounted) return;
      _syncedSessionKey = '';
      _accountFavoriteIds = const [];
      _lastQueriedIds = _currentSections().allPeerIds.toSet();
      setState(() {});
      if (name.isEmpty) return;
      _loadSyncedAccountPeers(force: true);
    });
    gFFI.abModel.addPeerUpdateListener(_abListenerKey, _onAccountPeersChanged);
    gFFI.groupModel
        .addPeerUpdateListener(_groupListenerKey, _onAccountPeersChanged);
    gFFI.abModel.peersModel.addListener(_onPeersChanged);
    gFFI.groupModel.peersModel.addListener(_onPeersChanged);
    mobileImportedPeersRevision.addListener(_onImportedChanged);
    platformFFI.registerEventHandler(
      'callback_query_onlines',
      _onlineHandlerName,
      (evt) async {
        _handleOnlineEvent(evt);
      },
    );
    _loadAllPeers();
    _startOnlinePolling();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    gFFI.favoritePeersModel.removeListener(_onFavoritesChanged);
    gFFI.lanPeersModel.removeListener(_onPeersChanged);
    gFFI.recentPeersModel.removeListener(_onPeersChanged);
    _userNameWorker?.dispose();
    gFFI.abModel.removePeerUpdateListener(_abListenerKey);
    gFFI.groupModel.removePeerUpdateListener(_groupListenerKey);
    gFFI.abModel.peersModel.removeListener(_onPeersChanged);
    gFFI.groupModel.peersModel.removeListener(_onPeersChanged);
    mobileImportedPeersRevision.removeListener(_onImportedChanged);
    platformFFI.unregisterEventHandler(
      'callback_query_onlines',
      _onlineHandlerName,
    );
    _onlineTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _isResumed = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _lastAccountSync = null;
    } else if (_isResumed && stateGlobal.isInMainPage) {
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

  void _handleOnlineEvent(Map<String, dynamic> evt) {
    var changed = false;
    final onlines = (evt['onlines'] ?? '').toString().split(',');
    for (final id in onlines) {
      if (id.isNotEmpty && _onlineOverrides[id] != true) {
        _onlineOverrides[id] = true;
        changed = true;
      }
    }
    final offlines = (evt['offlines'] ?? '').toString().split(',');
    for (final id in offlines) {
      if (id.isNotEmpty && _onlineOverrides[id] != false) {
        _onlineOverrides[id] = false;
        changed = true;
      }
    }
    if (changed && mounted) {
      setState(() {});
    }
  }

  Future<void> _loadAllPeers({bool force = false}) async {
    bind.mainLoadFavPeers();
    bind.mainLoadLanPeers();
    bind.mainDiscover();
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
      if (!force) return;
      await gFFI.userModel.refreshCurrentUser(refreshOtherModels: false);
      if (!mounted ||
          sessionKey != _currentSessionKey() ||
          gFFI.userModel.networkError.value.isNotEmpty) {
        return;
      }
    }
    while (_accountLoad != null) {
      await _accountLoad;
      if (!mounted || sessionKey != _currentSessionKey()) return;
      if (!force && _syncedSessionKey == sessionKey) return;
    }
    try {
      if (_isResumed) _lastAccountSync = DateTime.now();
      _accountLoad = _pullAccountPeers(sessionKey, force: force);
      await _accountLoad;
    } finally {
      _accountLoad = null;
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
    final synced = _syncedSessionKey.isNotEmpty &&
        _syncedSessionKey == _currentSessionKey();
    if (synced) {
      final abModel = gFFI.abModel;
      bool otherDevice(Peer peer) => isIOS || _myId.isEmpty || peer.id != _myId;
      if (!bind.isDisableAb() && abModel.listInitialized) {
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
      }
      if (!bind.isDisableGroupPanel() && gFFI.groupModel.initialized) {
        groups = gFFI.groupModel.peers.where(otherDevice).toList();
      }
    }
    return buildMobileHomeSections(
      favPeers: gFFI.favoritePeersModel.peers,
      lanPeers: gFFI.lanPeersModel.peers,
      recentPeers: gFFI.recentPeersModel.peers,
      importedPeers: _importedPeers,
      onlineOverrides: _onlineOverrides,
      personalAbPeers: personal,
      sharedPeers: shared,
      groupPeers: groups,
      currentUserName: user.userName.value,
      accountFavoriteIds: synced ? _accountFavoriteIds : const [],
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

  void _onFavoritesChanged() async {
    _onPeersChanged();
    final sessionKey = _syncedSessionKey;
    if (sessionKey.isEmpty || sessionKey != _currentSessionKey() ||
        gFFI.favoritePeersModel.event != UpdateEvent.load) return;
    final favs = await bind.mainGetFav();
    if (mounted && sessionKey == _currentSessionKey() &&
        !listEquals(favs, _accountFavoriteIds)) {
      setState(() => _accountFavoriteIds = favs);
    }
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
    _queryAllOnlines(force: true);
    await Future.delayed(const Duration(milliseconds: 300));
  }

  bool _canUseEntry(MobileHomePeerEntry entry, String sessionKey) =>
      mounted &&
      (!(entry.isShared || entry.isSyncedPersonal) ||
          (sessionKey.isNotEmpty &&
              sessionKey == _syncedSessionKey &&
              sessionKey == _currentSessionKey()));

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
            bind.mainLoadLanPeers();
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
            loadLanPeers: () => bind.mainLoadLanPeers(),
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
          );
          showToast(translate('Successful'));
        }, '${isZh ? '移除' : translate('Remove')} "${peer.alias.isEmpty ? formatID(peer.id) : peer.alias}"?');
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final sessionKey = _syncedSessionKey;
    final sections = _currentSections();
    return Obx(() {
      final hasSyncedSession =
          sessionKey.isNotEmpty && sessionKey == _currentSessionKey();
      final pendingCount = hasSyncedSession
          ? gFFI.abModel.pendingPreLoginSyncPeers.length
          : 0;
      final isSyncing = gFFI.abModel.syncingPreLoginPeers.value;
      return MobileHomeSectionsList(
        sections: sections,
        pendingPreLoginCount: pendingCount,
        isSyncingPreLogin: isSyncing,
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
