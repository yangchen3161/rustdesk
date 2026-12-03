import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/peer_card.dart';
import 'package:flutter_hbb/desktop/widgets/material_mod_popup_menu.dart'
    as mod_menu;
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

  const MobileHomePeerEntry({
    required this.peer,
    required this.isFavorite,
    required this.isLan,
    required this.online,
    required this.sourceTab,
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
/// - LAN discovered peers exclude any peer already shown in Favorites.
/// - Recent peers exclude any peer already shown in Favorites or LAN.
/// - Online status is merged across all three sources so pinning/unpinning
///   never causes a peer's online dot to flicker offline.
MobileHomeSections buildMobileHomeSections({
  required List<Peer> favPeers,
  required List<Peer> lanPeers,
  required List<Peer> recentPeers,
}) {
  final onlineById = <String, bool>{};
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

  final lanIds = <String>{
    for (final p in lanPeers)
      if (p.id.isNotEmpty) p.id,
  };

  final favIds = <String>{};
  final favorites = <MobileHomePeerEntry>[];
  for (final p in favPeers) {
    if (p.id.isEmpty || !favIds.add(p.id)) continue;
    favorites.add(MobileHomePeerEntry(
      peer: p,
      isFavorite: true,
      isLan: lanIds.contains(p.id),
      online: onlineById[p.id] ?? p.online,
      sourceTab: PeerTabIndex.fav,
    ));
  }

  final lanOnlyIds = <String>{};
  final lanDiscovered = <MobileHomePeerEntry>[];
  for (final p in lanPeers) {
    if (p.id.isEmpty || favIds.contains(p.id) || !lanOnlyIds.add(p.id)) {
      continue;
    }
    lanDiscovered.add(MobileHomePeerEntry(
      peer: p,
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
      peer: p,
      isFavorite: false,
      isLan: false,
      online: onlineById[p.id] ?? p.online,
      sourceTab: PeerTabIndex.recent,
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
                  ? '点击右上角 + 输入远程 ID 开始连接'
                  : 'Tap + in the top right to connect with a remote ID',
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

    final cardColor = isDark
        ? theme.cardColor
        : theme.colorScheme.surface;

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
                      : getPlatformImage(peer.platform, size: 32),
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
                          color:
                              theme.colorScheme.onSurface.withOpacity(0.58),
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

/// BottomSheet opened from the top-right '+' button on mobile Home.
///
/// Preserves the last manually entered Remote ID across sessions until the
/// user explicitly clears it with '×' or replaces it.
class MobileNewConnectionSheet extends StatefulWidget {
  final String initialDraftId;
  final void Function(String rawId) onDraftChanged;
  final void Function(String rawId) onConnect;
  final bool? forceZh;

  const MobileNewConnectionSheet({
    super.key,
    required this.initialDraftId,
    required this.onDraftChanged,
    required this.onConnect,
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
      if (mounted) {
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

  @override
  Widget build(BuildContext context) {
    final isZh = widget.forceZh ?? _useChineseLabels(context);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final hasText = _controller.text.trim().isNotEmpty;
    final accent = theme.colorScheme.primary;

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
            child: Column(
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
                              color:
                                  theme.colorScheme.onSurface.withOpacity(0.55),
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
                    color: isDark
                        ? theme.cardColor
                        : theme.colorScheme.surface,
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
                              color: theme.colorScheme.onSurface
                                  .withOpacity(0.35),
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
                            color:
                                theme.colorScheme.onSurface.withOpacity(0.45),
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
              ],
            ),
          ),
        ),
      ),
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
  Timer? _onlineTimer;
  Set<String> _lastQueriedIds = {};
  bool _isResumed = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    gFFI.favoritePeersModel.addListener(_onPeersChanged);
    gFFI.lanPeersModel.addListener(_onPeersChanged);
    gFFI.recentPeersModel.addListener(_onPeersChanged);
    _loadAllPeers();
    _startOnlinePolling();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    gFFI.favoritePeersModel.removeListener(_onPeersChanged);
    gFFI.lanPeersModel.removeListener(_onPeersChanged);
    gFFI.recentPeersModel.removeListener(_onPeersChanged);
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

  void _onPeersChanged() {
    if (!mounted) return;
    setState(() {});
    _queryAllOnlines();
  }

  Future<void> _handleRefresh() async {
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
      showToast(isZh ? '已取消收藏' : translate('Remove from Favorites'));
    } else {
      if (!favs.contains(entry.peer.id)) {
        favs.add(entry.peer.id);
        await bind.mainStoreFav(favs: favs);
      }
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
