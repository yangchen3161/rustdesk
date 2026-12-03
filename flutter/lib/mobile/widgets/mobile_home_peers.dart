import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' hide Dialog;
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/peer_card.dart';
import 'package:flutter_hbb/desktop/widgets/material_mod_popup_menu.dart'
    as mod_menu;
import 'package:flutter_hbb/mobile/peer_transfer.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';

/// A single peer item prepared for rendering in the unified mobile Home list.
class MobileHomePeerEntry {
  final Peer peer;
  final bool isFavorite;
  final bool isLan;
  final bool online;
  final PeerTabIndex sourceTab;
  final bool isImportedOnly;

  const MobileHomePeerEntry({
    required this.peer,
    required this.isFavorite,
    required this.isLan,
    required this.online,
    required this.sourceTab,
    this.isImportedOnly = false,
  });
}

/// Partitioned and deduplicated mobile Home sections:
/// 1. [favorites] (pinned at top; hidden entirely when empty)
/// 2. [lanDiscovered] (inserted between favorites & recent; hidden when empty)
/// 3. [recent] (remaining non-favorited, non-LAN recent peers; hidden when empty)
class MobileHomeSections {
  final List<MobileHomePeerEntry> favorites;
  final List<MobileHomePeerEntry> lanDiscovered;
  final List<MobileHomePeerEntry> recent;

  const MobileHomeSections({
    required this.favorites,
    required this.lanDiscovered,
    required this.recent,
  });

  bool get isEmpty =>
      favorites.isEmpty && lanDiscovered.isEmpty && recent.isEmpty;

  List<String> get allPeerIds => [
        for (final e in favorites) e.peer.id,
        for (final e in lanDiscovered) e.peer.id,
        for (final e in recent) e.peer.id,
      ];
}

/// Pure sectioning & deduplication logic for the mobile Home screen.
///
/// Rules:
/// - Favorites come first. If a favorited peer is also discovered on LAN,
///   its entry carries `isLan: true` so the UI can show a subtle LAN badge
///   without duplicating it in the LAN section.
/// - Imported peers (before first connection) seamlessly fill Favorites or
///   Recent and deduplicate automatically once Rust creates a live PeerConfig.
/// - LAN discovered peers exclude any peer already shown in Favorites.
/// - Recent peers exclude any peer already shown in Favorites or LAN.
/// - Online status is merged across all sources and [onlineOverrides] so
///   pinning/unpinning never causes a peer's online dot to flicker offline.
MobileHomeSections buildMobileHomeSections({
  required List<Peer> favPeers,
  required List<Peer> lanPeers,
  required List<Peer> recentPeers,
  List<TransferPeer> importedPeers = const [],
  Map<String, bool> onlineOverrides = const {},
}) {
  final onlineById = <String, bool>{};
  for (final entry in onlineOverrides.entries) {
    if (entry.key.isNotEmpty) {
      onlineById[entry.key] = entry.value;
    }
  }
  for (final list in [favPeers, lanPeers, recentPeers]) {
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

  return MobileHomeSections(
    favorites: favorites,
    lanDiscovered: lanDiscovered,
    recent: recent,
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

/// Pure presentation widget for the unified 3-section mobile Home peer list.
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
  });

  @override
  Widget build(BuildContext context) {
    final isZh = forceZh ?? _useChineseLabels(context);

    Widget content;
    if (sections.isEmpty) {
      content = _buildEmptyState(context, isZh);
    } else {
      final children = <Widget>[];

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
      BuildContext context, MobileHomePeerEntry entry, bool isZh) {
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
                          if (entry.isLan && entry.isFavorite) ...[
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

  Timer? _onlineTimer;
  Set<String> _lastQueriedIds = {};
  bool _isResumed = true;
  List<TransferPeer> _importedPeers = const [];
  final Map<String, bool> _onlineOverrides = {};
  final Set<String> _syncedAliases = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _importedPeers = MobileImportedPeersStore.load();
    gFFI.favoritePeersModel.addListener(_onPeersChanged);
    gFFI.lanPeersModel.addListener(_onPeersChanged);
    gFFI.recentPeersModel.addListener(_onPeersChanged);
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
    gFFI.favoritePeersModel.removeListener(_onPeersChanged);
    gFFI.lanPeersModel.removeListener(_onPeersChanged);
    gFFI.recentPeersModel.removeListener(_onPeersChanged);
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
    if (_isResumed && stateGlobal.isInMainPage) {
      _loadAllPeers();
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

  Future<void> _loadAllPeers() async {
    bind.mainLoadFavPeers();
    bind.mainLoadLanPeers();
    bind.mainDiscover();
    bind.mainLoadRecentPeers();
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
    return buildMobileHomeSections(
      favPeers: gFFI.favoritePeersModel.peers,
      lanPeers: gFFI.lanPeersModel.peers,
      recentPeers: gFFI.recentPeersModel.peers,
      importedPeers: _importedPeers,
      onlineOverrides: _onlineOverrides,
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
    await _loadAllPeers();
    _queryAllOnlines(force: true);
    await Future.delayed(const Duration(milliseconds: 300));
  }

  Future<void> _handleToggleFavorite(MobileHomePeerEntry entry) async {
    final favs = (await bind.mainGetFav()).toList();
    final isZh = mounted ? _useChineseLabels(context) : false;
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
  }

  void _handleTapPeer(MobileHomePeerEntry entry) {
    connectInPeerTab(context, entry.peer, entry.sourceTab);
  }

  Future<void> _handleOpenMenu(
      MobileHomePeerEntry entry, Offset globalPos) async {
    if (entry.isImportedOnly) {
      await _showImportedPeerMenu(entry, globalPos);
      return;
    }
    final BasePeerCard card;
    switch (entry.sourceTab) {
      case PeerTabIndex.fav:
        card = FavoritePeerCard(peer: entry.peer);
        break;
      case PeerTabIndex.lan:
        card = DiscoveredPeerCard(peer: entry.peer);
        break;
      case PeerTabIndex.recent:
      case PeerTabIndex.ab:
      case PeerTabIndex.group:
        card = RecentPeerCard(peer: entry.peer);
        break;
    }
    final items = await card.buildPopupMenuEntries(context);
    if (!mounted || items.isEmpty) return;
    await mod_menu.showMenu(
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
  }

  Future<void> _showImportedPeerMenu(
      MobileHomePeerEntry entry, Offset globalPos) async {
    final peer = entry.peer;
    final isZh = _useChineseLabels(context);
    final selected = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        globalPos.dx,
        globalPos.dy,
        globalPos.dx,
        globalPos.dy,
      ),
      items: [
        PopupMenuItem(
          value: 'connect',
          child: Text(peer.alias.isEmpty
              ? translate('Connect')
              : '${translate('Connect')} ${peer.id}'),
        ),
        PopupMenuItem(
          value: 'file',
          child: Text(translate('Transfer file')),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: 'rename',
          child: Text(translate('Rename')),
        ),
        PopupMenuItem(
          value: 'fav',
          child: Text(entry.isFavorite
              ? (isZh ? '取消收藏' : translate('Remove from Favorites'))
              : (isZh ? '加入收藏' : translate('Add to Favorites'))),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: 'delete',
          child: Text(
            translate('Delete'),
            style: const TextStyle(color: Colors.red),
          ),
        ),
      ],
    );
    if (!mounted || selected == null) return;
    switch (selected) {
      case 'connect':
        connectInPeerTab(context, peer, entry.sourceTab);
        break;
      case 'file':
        connectInPeerTab(context, peer, entry.sourceTab, isFileTransfer: true);
        break;
      case 'rename':
        renameDialog(
          oldName: peer.alias,
          onSubmit: (newName) async {
            await MobileImportedPeersStore.updateAlias(peer.id, newName);
            showToast(translate('Successful'));
          },
        );
        break;
      case 'fav':
        await _handleToggleFavorite(entry);
        break;
      case 'delete':
        deleteConfirmDialog(() async {
          await MobileImportedPeersStore.remove(peer.id);
          final favs = (await bind.mainGetFav()).toList();
          if (favs.remove(peer.id)) {
            await bind.mainStoreFav(favs: favs);
            bind.mainLoadFavPeers();
          }
          showToast(translate('Successful'));
        }, '${translate('Delete')} "${peer.alias.isEmpty ? formatID(peer.id) : peer.alias}"?');
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final sections = _currentSections();
    return MobileHomeSectionsList(
      sections: sections,
      onTapPeer: _handleTapPeer,
      onToggleFavorite: _handleToggleFavorite,
      onOpenMenu: _handleOpenMenu,
      onTapNewConnection: widget.onTapNewConnection,
      onRefresh: _handleRefresh,
    );
  }
}
