import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' hide Dialog;
import 'package:flutter_hbb/common/kapi_app_updater.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/autocomplete.dart';
import 'package:flutter_hbb/common/widgets/kapi_auto_unlock_dialog.dart';
import 'package:flutter_hbb/common/widgets/kapi_brand_logo.dart';
import 'package:flutter_hbb/common/widgets/kapi_takeover_ui.dart';
import 'package:flutter_hbb/common/widgets/kapi_update_widgets.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_assist_widgets.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_local_host_sessions_panel.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_macos_service_health.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_peers_panel.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_sso_login.dart';
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart';
import 'package:flutter_hbb/models/kapi_account_trust.dart';
import 'package:flutter_hbb/models/kapi_active_session_service.dart';
import 'package:flutter_hbb/models/kapi_assist_service.dart';
import 'package:flutter_hbb/models/kapi_peer_thumbnail_store.dart';
import 'package:flutter_hbb/models/kapi_privacy_guard.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/utils/platform_channel.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';

/// Matches upstream `ConnectionPage` peer autocomplete filtering: strips spaces
/// from numeric queries and matches case-insensitively across id, username,
/// hostname, and alias.
List<Peer> filterKapiAutocompletePeers(Iterable<Peer> peers, String rawQuery) {
  if (rawQuery.isEmpty) return const <Peer>[];
  final withoutSpaces = rawQuery.replaceAll(' ', '');
  final normalized =
      (int.tryParse(withoutSpaces) != null ? withoutSpaces : rawQuery)
          .toLowerCase();
  return peers
      .where((peer) =>
          peer.id.toLowerCase().contains(normalized) ||
          peer.username.toLowerCase().contains(normalized) ||
          peer.hostname.toLowerCase().contains(normalized) ||
          peer.alias.toLowerCase().contains(normalized))
      .toList(growable: false);
}

enum KapiConnectMode { remote, fileTransfer, terminal, tcpTunneling, camera }

enum KapiDesktopNavSection { remoteControl, localHost, settings }

enum KapiAccessModeKind {
  manualApproval,
  permanentOnly,
  temporaryOnly,
  both,
}

KapiAccessModeKind resolveKapiAccessModeKind({
  required String approveMode,
  required String verificationMethod,
  required bool showOneTimePassword,
}) {
  if (approveMode == 'click') {
    return KapiAccessModeKind.manualApproval;
  }
  if (verificationMethod == kUsePermanentPassword) {
    return KapiAccessModeKind.permanentOnly;
  }
  if (verificationMethod == kUseTemporaryPassword) {
    return KapiAccessModeKind.temporaryOnly;
  }
  if (!showOneTimePassword) {
    return KapiAccessModeKind.permanentOnly;
  }
  return KapiAccessModeKind.both;
}

@immutable
class KapiConnectRequest {
  final KapiConnectMode mode;
  final bool requestApproval;

  const KapiConnectRequest(this.mode, {this.requestApproval = false});
}

@immutable
class KapiSystemPermissionItem {
  final String id;
  final String label;
  final bool granted;
  final String actionLabel;
  final VoidCallback onAction;

  const KapiSystemPermissionItem({
    required this.id,
    required this.label,
    required this.granted,
    required this.actionLabel,
    required this.onAction,
  });
}

@immutable
class KapiHomeUpdateNotice {
  final String label;
  final String actionLabel;
  final VoidCallback onAction;
  final String? changelogLabel;
  final VoidCallback? onOpenChangelog;
  final VoidCallback onDismiss;

  const KapiHomeUpdateNotice({
    required this.label,
    required this.actionLabel,
    required this.onAction,
    this.changelogLabel,
    this.onOpenChangelog,
    required this.onDismiss,
  });
}

/// Builds the concise 1-line summary for the collapsed macOS permission bar.
String formatKapiMissingPermissionsSummary(
  List<KapiSystemPermissionItem> permissions, {
  required bool isZh,
}) {
  final missing = permissions.where((item) => !item.granted).toList();
  if (missing.isEmpty) return '';
  final joined = missing.map((item) => item.label).join(' / ');
  if (isZh) {
    return '缺少 ${missing.length} 项系统权限（$joined）';
  }
  return 'Missing ${missing.length} permissions ($joined)';
}

const String kLocalOptionMacPermGuideShown = 'kapi-macos-perm-guide-shown';

/// Returns `true` when the macOS first-launch UU-aligned permissions sheet
/// should auto-open once. Optional permissions (such as Input Monitoring) never
/// trigger auto-open on their own.
@visibleForTesting
bool shouldAutoOpenKapiMacPermissionsModal({
  required bool isMacOs,
  required bool isOutgoingOnly,
  bool isIncomingOnly = false,
  required bool hideHelpCards,
  required bool needsInstallInApplications,
  required bool hasMissingRequiredPermissions,
  required bool alreadyShownBefore,
}) {
  if (!isMacOs || isOutgoingOnly || isIncomingOnly || hideHelpCards) {
    return false;
  }
  if (!needsInstallInApplications && !hasMissingRequiredPermissions) {
    return false;
  }
  return !alreadyShownBefore;
}

/// Pure presentation modal aligned with UU Remote's native macOS
/// "系统权限配置" sheet (left blue spotlight graphic + right grouped card,
/// zero explanatory prose).
class KapiPermissionsDialogContent extends StatefulWidget {
  final String brandName;
  final List<KapiSystemPermissionItem> permissions;
  final bool needsInstallInApplications;
  final VoidCallback? onOpenApplicationsGuide;
  final VoidCallback? onRevealAppInFinder;
  final VoidCallback onClose;

  const KapiPermissionsDialogContent({
    Key? key,
    this.brandName = kKapiMacDefaultBrandName,
    required this.permissions,
    this.needsInstallInApplications = false,
    this.onOpenApplicationsGuide,
    this.onRevealAppInFinder,
    required this.onClose,
  }) : super(key: key);

  @override
  State<KapiPermissionsDialogContent> createState() =>
      _KapiPermissionsDialogContentState();
}

class _KapiPermissionsDialogContentState
    extends State<KapiPermissionsDialogContent> {
  String? _focusedId;

  bool get _isZhUi =>
      kapiTranslate('Configure') == '配置' || kapiTranslate('Login') == '登录';

  List<KapiSystemPermissionItem> _buildOrderedMainItems(bool isZh) {
    final byId = <String, KapiSystemPermissionItem>{
      for (final item in widget.permissions) item.id: item,
    };
    final result = <KapiSystemPermissionItem>[];
    if (widget.needsInstallInApplications &&
        widget.onOpenApplicationsGuide != null &&
        !byId.containsKey('apps')) {
      result.add(KapiSystemPermissionItem(
        id: 'apps',
        label: isZh ? '移入应用程序' : 'Move to Applications',
        granted: false,
        actionLabel: isZh ? '打开' : 'Open',
        onAction: widget.onOpenApplicationsGuide!,
      ));
    }
    // UU order: precondition -> Accessibility (instant) -> Screen Recording (single reopen).
    for (final id in const ['apps', 'daemon', 'acc', 'screen']) {
      final item = byId.remove(id);
      if (item != null) result.add(item);
    }
    for (final item in widget.permissions) {
      if (item.id == 'input') continue;
      if (byId.containsKey(item.id)) {
        result.add(item);
      }
    }
    return result;
  }

  List<KapiSystemPermissionItem> _buildOptionalItems() => widget.permissions
      .where((item) => item.id == 'input')
      .toList(growable: false);

  String _resolveFocusedId(
    List<KapiSystemPermissionItem> mainItems,
    List<KapiSystemPermissionItem> optionalItems,
  ) {
    final all = [...mainItems, ...optionalItems];
    if (_focusedId != null && all.any((i) => i.id == _focusedId)) {
      return _focusedId!;
    }
    for (final item in mainItems) {
      if (!item.granted) return item.id;
    }
    if (mainItems.isNotEmpty) return mainItems.first.id;
    if (optionalItems.isNotEmpty) return optionalItems.first.id;
    return 'acc';
  }

  KapiSystemPermissionItem? _findById(
    List<KapiSystemPermissionItem> items,
    String id,
  ) {
    for (final item in items) {
      if (item.id == id) return item;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isZh = _isZhUi;
    final mainItems = _buildOrderedMainItems(isZh);
    final optionalItems = _buildOptionalItems();
    final allItems = [...mainItems, ...optionalItems];
    final focusedId = _resolveFocusedId(mainItems, optionalItems);
    final focusedItem = _findById(allItems, focusedId);
    final screenItem = _findById(widget.permissions, 'screen');
    final accItem = _findById(widget.permissions, 'acc');
    final primaryPool = mainItems.isNotEmpty ? mainItems : optionalItems;
    final allPrimaryGranted = primaryPool.every((item) => item.granted);
    final firstMissingPrimary =
        primaryPool.cast<KapiSystemPermissionItem?>().firstWhere(
              (item) => item != null && !item.granted,
              orElse: () => null,
            );
    final confirmLabel = mainItems.isEmpty
        ? (isZh ? '完成' : 'Done')
        : (isZh ? '允许被控' : 'Allow Control');

    final sheetBg = isDark ? const Color(0xFF22242C) : Colors.white;
    final groupBg = isDark ? const Color(0xFF292C36) : Colors.white;
    final groupBorder =
        isDark ? Colors.white.withOpacity(0.10) : const Color(0xFFE6E8EC);
    final groupHover =
        isDark ? const Color(0xFF313541) : const Color(0xFFF2F3F5);

    return LayoutBuilder(
      builder: (context, constraints) {
        final showSpotlight = constraints.maxWidth >= 600;
        final isNarrow = constraints.maxWidth < 380;
        final targetWidth = showSpotlight ? 656.0 : 420.0;
        final hPad = isNarrow ? 14.0 : 28.0;
        return ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: targetWidth,
            maxHeight: constraints.maxHeight.isFinite
                ? constraints.maxHeight
                : 620.0,
          ),
          child: Container(
            key: const Key('kapi_permissions_dialog'),
            decoration: BoxDecoration(
              color: sheetBg,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: isDark
                    ? Colors.white.withOpacity(0.10)
                    : const Color(0x140F172A),
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withOpacity(isDark ? 0.56 : 0.24),
                  blurRadius: 42,
                  offset: const Offset(0, 18),
                ),
              ],
            ),
            clipBehavior: Clip.antiAlias,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      hPad,
                      isNarrow ? 16 : 22,
                      hPad,
                      isNarrow ? 12 : 16,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isZh ? '系统权限配置' : kapiTranslate('Permissions'),
                          style: TextStyle(
                            fontSize: isNarrow ? 16 : 19,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.3,
                            color: p.textPrimary,
                          ),
                        ),
                        if (screenItem != null || accItem != null) ...[
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: isNarrow ? 12 : 22,
                            runSpacing: 6,
                            children: [
                              if (screenItem != null)
                                _buildCapabilityChip(
                                  p: p,
                                  granted: screenItem.granted,
                                  label: isZh
                                      ? '允许观看本设备屏幕'
                                      : 'Allow Screen View',
                                ),
                              if (accItem != null)
                                _buildCapabilityChip(
                                  p: p,
                                  granted: accItem.granted,
                                  label: isZh
                                      ? '允许控制本设备'
                                      : 'Allow Remote Control',
                                ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      hPad,
                      2,
                      hPad,
                      isNarrow ? 14 : 22,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (showSpotlight) ...[
                          _buildSpotlightVisual(
                            focusedId: focusedId,
                            focusedItem: focusedItem,
                            isZh: isZh,
                          ),
                          const SizedBox(width: 18),
                        ],
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (mainItems.isNotEmpty)
                                _buildGroupedCard(
                                  items: mainItems,
                                  focusedId: focusedId,
                                  isZh: isZh,
                                  isDark: isDark,
                                  isNarrow: isNarrow,
                                  p: p,
                                  groupBg: groupBg,
                                  groupBorder: groupBorder,
                                  groupHover: groupHover,
                                  compact: isNarrow || mainItems.length > 2,
                                ),
                              if (optionalItems.isNotEmpty) ...[
                                if (mainItems.isNotEmpty)
                                  const SizedBox(height: 10),
                                _buildGroupedCard(
                                  items: optionalItems,
                                  focusedId: focusedId,
                                  isZh: isZh,
                                  isDark: isDark,
                                  isNarrow: isNarrow,
                                  p: p,
                                  groupBg: groupBg,
                                  groupBorder: groupBorder,
                                  groupHover: groupHover,
                                  compact: true,
                                  isOptional: true,
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  Divider(height: 1, thickness: 1, color: groupBorder),
                  Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: isNarrow ? 12 : 24,
                      vertical: isNarrow ? 10 : 13,
                    ),
                    child: _buildFooterBar(
                      p: p,
                      isZh: isZh,
                      isDark: isDark,
                      isNarrow: isNarrow,
                      allPrimaryGranted: allPrimaryGranted,
                      firstMissingPrimary: firstMissingPrimary,
                      confirmLabel: confirmLabel,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildFooterBar({
    required KapiDesktopPalette p,
    required bool isZh,
    required bool isDark,
    required bool isNarrow,
    required bool allPrimaryGranted,
    required KapiSystemPermissionItem? firstMissingPrimary,
    required String confirmLabel,
  }) {
    final revealBtn = widget.onRevealAppInFinder == null
        ? null
        : TextButton(
            key: const Key('kapi_perms_reveal_app_btn'),
            onPressed: widget.onRevealAppInFinder,
            style: TextButton.styleFrom(
              foregroundColor: p.textMuted,
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              minimumSize: const Size(0, 28),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(
              isZh ? '在访达中定位' : 'Reveal in Finder',
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          );

    final cancelBtn = OutlinedButton(
      key: const Key('kapi_perms_close_btn'),
      onPressed: widget.onClose,
      style: OutlinedButton.styleFrom(
        foregroundColor: p.textPrimary,
        backgroundColor: isDark ? const Color(0xFF2E313C) : Colors.white,
        side: BorderSide(
          color: isDark
              ? Colors.white.withOpacity(0.14)
              : const Color(0xFFD5D8DF),
        ),
        minimumSize: Size(isNarrow ? 60 : 76, 32),
        padding: EdgeInsets.symmetric(horizontal: isNarrow ? 11 : 16),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(7),
        ),
      ),
      child: Text(
        isZh ? '取消' : kapiTranslate('Cancel'),
        style: TextStyle(
          fontSize: isNarrow ? 12 : 13,
          fontWeight: FontWeight.w500,
        ),
      ),
    );

    final confirmBtn = ElevatedButton(
      key: const Key('kapi_perms_confirm_btn'),
      onPressed: () {
        if (allPrimaryGranted || firstMissingPrimary == null) {
          widget.onClose();
          return;
        }
        setState(() => _focusedId = firstMissingPrimary.id);
        firstMissingPrimary.onAction();
      },
      style: ElevatedButton.styleFrom(
        backgroundColor:
            const Color(0xFF3B82F6).withOpacity(allPrimaryGranted ? 1.0 : 0.56),
        foregroundColor: Colors.white,
        elevation: 0,
        minimumSize: Size(isNarrow ? 68 : 86, 32),
        padding: EdgeInsets.symmetric(horizontal: isNarrow ? 11 : 16),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(7),
        ),
      ),
      child: Text(
        confirmLabel,
        style: TextStyle(
          fontSize: isNarrow ? 12 : 13,
          fontWeight: FontWeight.w500,
        ),
      ),
    );

    if (isNarrow) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (revealBtn != null) ...[
            Align(alignment: Alignment.centerLeft, child: revealBtn),
            const SizedBox(height: 6),
          ],
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 8,
            children: [cancelBtn, confirmBtn],
          ),
        ],
      );
    }

    return Row(
      children: [
        if (revealBtn != null) revealBtn,
        const Spacer(),
        cancelBtn,
        const SizedBox(width: 10),
        confirmBtn,
      ],
    );
  }

  Widget _buildCapabilityChip({
    required KapiDesktopPalette p,
    required bool granted,
    required String label,
  }) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildUuCheckCircle(granted: granted, borderColor: p.borderStrong),
        const SizedBox(width: 7),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w500,
              color: granted ? p.textPrimary : p.textSecondary,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildUuCheckCircle({
    required bool granted,
    required Color borderColor,
  }) {
    return Container(
      width: 16,
      height: 16,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: granted ? const Color(0xFF3B82F6) : Colors.transparent,
        border: granted ? null : Border.all(color: borderColor, width: 1.5),
      ),
      alignment: Alignment.center,
      child: granted
          ? const Icon(Icons.check_rounded, size: 11, color: Colors.white)
          : null,
    );
  }

  Widget _buildGroupedCard({
    required List<KapiSystemPermissionItem> items,
    required String focusedId,
    required bool isZh,
    required bool isDark,
    required bool isNarrow,
    required KapiDesktopPalette p,
    required Color groupBg,
    required Color groupBorder,
    required Color groupHover,
    required bool compact,
    bool isOptional = false,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: groupBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: groupBorder),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) Divider(height: 1, thickness: 1, color: groupBorder),
            _buildPermissionRow(
              item: items[i],
              isFocused: items[i].id == focusedId,
              isZh: isZh,
              isDark: isDark,
              isNarrow: isNarrow,
              p: p,
              groupHover: groupHover,
              compact: compact,
              isOptional: isOptional,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPermissionRow({
    required KapiSystemPermissionItem item,
    required bool isFocused,
    required bool isZh,
    required bool isDark,
    required bool isNarrow,
    required KapiDesktopPalette p,
    required Color groupHover,
    required bool compact,
    required bool isOptional,
  }) {
    final optionalPill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: p.subtle,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        isZh ? '可选' : 'Optional',
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: p.textSecondary,
        ),
      ),
    );

    return MouseRegion(
      onEnter: (_) {
        if (_focusedId != item.id) {
          setState(() => _focusedId = item.id);
        }
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          if (_focusedId != item.id) {
            setState(() => _focusedId = item.id);
          }
        },
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 110),
          color: isFocused ? groupHover : Colors.transparent,
          padding: EdgeInsets.symmetric(
            horizontal: isNarrow ? 10 : 16,
            vertical: compact ? 11 : 17,
          ),
          child: Row(
            children: [
              _buildMacSystemIcon(item.id, size: isNarrow ? 28 : 34),
              SizedBox(width: isNarrow ? 8 : 12),
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 3,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      item.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: isNarrow ? 13 : 14.5,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                      ),
                    ),
                    if (isOptional) optionalPill,
                  ],
                ),
              ),
              SizedBox(width: isNarrow ? 6 : 10),
              if (item.granted)
                InkWell(
                  key: Key('kapi_perm_action_${item.id}'),
                  borderRadius: BorderRadius.circular(6),
                  onTap: () {
                    setState(() => _focusedId = item.id);
                    item.onAction();
                  },
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _buildUuCheckCircle(
                          granted: true,
                          borderColor: p.borderStrong,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          isZh ? '已授权' : 'Granted',
                          style: TextStyle(
                            fontSize: isNarrow ? 12 : 13,
                            fontWeight: FontWeight.w500,
                            color: p.textPrimary,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              else
                OutlinedButton(
                  key: Key('kapi_perm_action_${item.id}'),
                  onPressed: () {
                    setState(() => _focusedId = item.id);
                    item.onAction();
                  },
                  style: OutlinedButton.styleFrom(
                    foregroundColor: p.textPrimary,
                    backgroundColor:
                        isDark ? const Color(0xFF2E313C) : Colors.white,
                    side: BorderSide(
                      color: isDark
                          ? Colors.white.withOpacity(0.14)
                          : const Color(0xFFD5D8DF),
                    ),
                    padding: EdgeInsets.symmetric(
                      horizontal: isNarrow ? 8 : 11,
                    ),
                    minimumSize: const Size(0, 27),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(7),
                    ),
                  ),
                  child: Text(
                    item.actionLabel,
                    style: TextStyle(
                      fontSize: isNarrow ? 11.5 : 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMacSystemIcon(String id, {double size = 34}) {
    final glyphSize = size * 0.57;
    List<Color> gradientColors;
    Widget glyph;
    switch (id) {
      case 'acc':
        gradientColors = const [Color(0xFF1E90FF), Color(0xFF007AFF)];
        glyph = Icon(
          Icons.accessibility_new_rounded,
          size: glyphSize,
          color: Colors.white,
        );
        break;
      case 'screen':
        gradientColors = const [Color(0xFFFF554A), Color(0xFFFF3B30)];
        glyph = Container(
          width: glyphSize,
          height: glyphSize,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white, width: 1.7),
          ),
          alignment: Alignment.center,
          child: Container(
            width: glyphSize * 0.5,
            height: glyphSize * 0.5,
            decoration: const BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.white,
            ),
          ),
        );
        break;
      case 'input':
        gradientColors = const [Color(0xFF6E6CE8), Color(0xFF5856D6)];
        glyph = Icon(
          Icons.keyboard_rounded,
          size: glyphSize,
          color: Colors.white,
        );
        break;
      case 'apps':
        gradientColors = const [Color(0xFF3B9EFF), Color(0xFF2563EB)];
        glyph = Icon(
          Icons.folder_rounded,
          size: glyphSize,
          color: Colors.white,
        );
        break;
      default:
        gradientColors = const [Color(0xFF64748B), Color(0xFF475569)];
        glyph = Icon(
          Icons.settings_rounded,
          size: glyphSize,
          color: Colors.white,
        );
        break;
    }

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(size * 0.265),
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: gradientColors,
        ),
      ),
      alignment: Alignment.center,
      child: glyph,
    );
  }

  Widget _buildSpotlightVisual({
    required String focusedId,
    required KapiSystemPermissionItem? focusedItem,
    required bool isZh,
  }) {
    final isApps = focusedId == 'apps';
    final isDaemon = focusedId == 'daemon';

    return Container(
      key: const Key('kapi_perms_spotlight'),
      width: 224,
      height: 220,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF6BB2FA), Color(0xFF4E96F6)],
        ),
      ),
      child: (isApps || isDaemon)
          ? _buildPreconditionSpotlight(
              isApps: isApps,
              focusedItem: focusedItem,
              isZh: isZh,
            )
          : _buildSystemSettingsSpotlight(
              focusedId: focusedId,
              focusedItem: focusedItem,
              isZh: isZh,
            ),
    );
  }

  Widget _buildPreconditionSpotlight({
    required bool isApps,
    required KapiSystemPermissionItem? focusedItem,
    required bool isZh,
  }) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Container(
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.95),
          borderRadius: BorderRadius.circular(9),
          boxShadow: const [
            BoxShadow(
              color: Color(0x360F2D6E),
              blurRadius: 20,
              offset: Offset(0, 8),
            ),
          ],
        ),
        padding: const EdgeInsets.all(14),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (isApps)
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  KapiBrandLogo(brandName: widget.brandName, size: 42),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 10),
                    child: Icon(
                      Icons.arrow_forward_rounded,
                      size: 18,
                      color: Color(0xFF3B82F6),
                    ),
                  ),
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      color: const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(11),
                      border: Border.all(
                        color: const Color(0x473B82F6),
                      ),
                    ),
                    alignment: Alignment.center,
                    child: const Icon(
                      Icons.folder_rounded,
                      size: 22,
                      color: Color(0xFF2563EB),
                    ),
                  ),
                ],
              )
            else ...[
              KapiBrandLogo(brandName: widget.brandName, size: 44),
              const SizedBox(height: 10),
              Text(
                focusedItem?.label ?? (isZh ? '后台服务' : 'System Daemon'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF1D1D1F),
                ),
              ),
            ],
            if (focusedItem != null) ...[
              const SizedBox(height: 12),
              OutlinedButton(
                onPressed: focusedItem.onAction,
                style: OutlinedButton.styleFrom(
                  foregroundColor: const Color(0xFF1D1D1F),
                  backgroundColor: Colors.white,
                  side: const BorderSide(color: Color(0xFFD5D8DF)),
                  minimumSize: const Size(0, 26),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(7),
                  ),
                ),
                child: Text(
                  focusedItem.actionLabel,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSystemSettingsSpotlight({
    required String focusedId,
    required KapiSystemPermissionItem? focusedItem,
    required bool isZh,
  }) {
    final paneLabel = focusedItem?.label ??
        (focusedId == 'screen'
            ? (isZh ? '录屏与系统录音' : 'Screen Recording')
            : focusedId == 'input'
                ? (isZh ? '输入监控' : 'Input Monitoring')
                : (isZh ? '辅助功能' : 'Accessibility'));
    final isOn = focusedItem?.granted ?? false;

    return Stack(
      clipBehavior: Clip.none,
      children: [
        // Blurred miniature macOS System Settings window
        Positioned.fill(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 22, 16, 14),
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xFFF6F7F9),
                borderRadius: BorderRadius.circular(8),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x380F2D6E),
                    blurRadius: 20,
                    offset: Offset(0, 8),
                  ),
                ],
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  Container(
                    height: 15,
                    color: const Color(0xFFECEEF2),
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Row(
                      children: const [
                        _MiniTrafficDot(Color(0xFFFF5F57)),
                        SizedBox(width: 3.5),
                        _MiniTrafficDot(Color(0xFFFEBC2E)),
                        SizedBox(width: 3.5),
                        _MiniTrafficDot(Color(0xFF28C840)),
                      ],
                    ),
                  ),
                  Expanded(
                    child: ImageFiltered(
                      imageFilter: ImageFilter.blur(sigmaX: 1.2, sigmaY: 1.2),
                      child: Opacity(
                        opacity: 0.72,
                        child: Row(
                          children: [
                            Container(
                              width: 56,
                              color: const Color(0xFFEAECEF),
                              padding: const EdgeInsets.all(6),
                              child: Column(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceEvenly,
                                children: List.generate(
                                  8,
                                  (_) => Row(
                                    children: [
                                      Container(
                                        width: 7,
                                        height: 7,
                                        decoration: BoxDecoration(
                                          color: const Color(0xFF94A3B8),
                                          borderRadius:
                                              BorderRadius.circular(2),
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      Expanded(
                                        child: Container(
                                          height: 3.5,
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFB8C0CC),
                                            borderRadius:
                                                BorderRadius.circular(2),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            Container(
                              width: 1,
                              color: const Color(0xFFDFDFE3),
                            ),
                            Expanded(
                              child: Container(
                                color: const Color(0xFFF9FAFB),
                                padding: const EdgeInsets.all(8),
                                child: Column(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceEvenly,
                                  children: List.generate(
                                    6,
                                    (_) => Row(
                                      children: [
                                        Expanded(
                                          child: Container(
                                            height: 4,
                                            decoration: BoxDecoration(
                                              color: const Color(0xFFC4CBD6),
                                              borderRadius:
                                                  BorderRadius.circular(2),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Container(
                                          width: 14,
                                          height: 7,
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFD1D5DB),
                                            borderRadius:
                                                BorderRadius.circular(99),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        // Floating top pane label pill
        Positioned(
          top: 13,
          left: 24,
          right: 12,
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3.5),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(7),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x360F2D6E),
                    blurRadius: 12,
                    offset: Offset(0, 4),
                  ),
                ],
              ),
              child: Text(
                paneLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF1D1D1F),
                ),
              ),
            ),
          ),
        ),
        // Floating bottom-left blue Privacy & Security pill
        Positioned(
          left: 6,
          bottom: 54,
          child: Container(
            padding: const EdgeInsets.fromLTRB(6, 4.5, 9, 4.5),
            decoration: BoxDecoration(
              color: const Color(0xFF3B82F6),
              borderRadius: BorderRadius.circular(7),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x470F2D6E),
                  blurRadius: 14,
                  offset: Offset(0, 5),
                ),
              ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 16,
                  height: 16,
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.22),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  alignment: Alignment.center,
                  child: const Icon(
                    Icons.front_hand_rounded,
                    size: 10.5,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(width: 5),
                Text(
                  isZh ? '隐私与安全性' : 'Privacy',
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ],
            ),
          ),
        ),
        // Floating center-right KapiDesk toggle card (exact UU spotlight)
        Positioned(
          right: -6,
          top: 80,
          child: MouseRegion(
            cursor: focusedItem != null
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            child: GestureDetector(
              onTap: focusedItem?.onAction,
              child: Container(
              width: 158,
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7.5),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: const Color(0x100F172A)),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x420F2D6E),
                    blurRadius: 20,
                    offset: Offset(0, 8),
                  ),
                ],
              ),
              child: Row(
                children: [
                  KapiBrandLogo(brandName: widget.brandName, size: 22),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      widget.brandName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF1D1D1F),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  _buildMiniMacToggle(isOn),
                ],
              ),
            ),
          ),
        ),
        ),
      ],
    );
  }

  Widget _buildMiniMacToggle(bool isOn) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 140),
      width: 30,
      height: 17,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(999),
        color: isOn ? const Color(0xFF3B82F6) : const Color(0xFFCBD5E1),
      ),
      child: Align(
        alignment: isOn ? Alignment.centerRight : Alignment.centerLeft,
        child: Container(
          width: 13,
          height: 13,
          decoration: const BoxDecoration(
            shape: BoxShape.circle,
            color: Colors.white,
            boxShadow: [
              BoxShadow(
                color: Color(0x3D000000),
                blurRadius: 2,
                offset: Offset(0, 1),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MiniTrafficDot extends StatelessWidget {
  final Color color;
  const _MiniTrafficDot(this.color);

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 5,
      height: 5,
      decoration: BoxDecoration(shape: BoxShape.circle, color: color),
    );
  }
}

/// Stateful wrapper that binds [KapiDesktopHomeContent] to live RustDesk models
/// (`ServerModel`, `UserModel`, `KapiDesktopPeersPanel`, `stateGlobal`,
/// `WindowListener`, and `bind.*`).
class KapiDesktopHomeView extends StatefulWidget {
  final ServerModel serverModel;
  final RxBool svcStopped;
  final String systemError;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenSafetySettings;
  final VoidCallback onRequestScreenRecording;
  final VoidCallback onRequestAccessibility;
  final VoidCallback onRequestInputMonitoring;
  final VoidCallback onInstallDaemon;
  final VoidCallback? onIncomingOnlySizeChanged;
  final GlobalKey? childKey;

  const KapiDesktopHomeView({
    Key? key,
    required this.serverModel,
    required this.svcStopped,
    required this.systemError,
    required this.onOpenSettings,
    required this.onOpenSafetySettings,
    required this.onRequestScreenRecording,
    required this.onRequestAccessibility,
    required this.onRequestInputMonitoring,
    required this.onInstallDaemon,
    this.onIncomingOnlySizeChanged,
    this.childKey,
  }) : super(key: key);

  @override
  State<KapiDesktopHomeView> createState() => _KapiDesktopHomeViewState();
}

/// Returns true when the configured rendezvous server string points to a
/// non-empty private server (not blank and not upstream `rustdesk.com`).
bool isKapiConfiguredRendezvousServer(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return false;
  for (final part in trimmed.split(',')) {
    final host = normalizeKapiServerHost(part);
    if (host.isEmpty) continue;
    if (host == 'rustdesk.com' || host.endsWith('.rustdesk.com')) continue;
    return true;
  }
  return false;
}

/// Resolves the effective [SvcStatus] displayed in the KapiDesk desktop header
/// and sidebar, preventing cold-start / post-resume flashes of red "Not Ready"
/// before the background daemon IPC poll has settled.
SvcStatus resolveEffectiveKapiHomeServiceStatus({
  required SvcStatus rawStatus,
  required bool connectStatusPolled,
  required bool inStartupOrResumeGrace,
}) {
  if (rawStatus == SvcStatus.notReady &&
      (!connectStatusPolled || inStartupOrResumeGrace)) {
    return SvcStatus.connecting;
  }
  return rawStatus;
}

String _cachedKapiResolvedFullVersion = '';
String _cachedKapiResolvedBuildDate = '';

/// Pre-warms version metadata before `runApp()` so the sidebar footer renders
/// the exact Kapi release version on Frame 1 without jumping after mount.
Future<void> prewarmKapiDesktopVersionMetadata() async {
  try {
    final kapiVer = (await resolveCurrentKapiVersion()).trim();
    final rawVer = (await bind.mainGetVersion()).trim();
    final buildDate = (await bind.mainGetBuildDate()).trim();
    final resolved = kapiVer.isNotEmpty ? kapiVer : rawVer;
    if (resolved.isNotEmpty) {
      _cachedKapiResolvedFullVersion = resolved;
    }
    if (buildDate.isNotEmpty) {
      _cachedKapiResolvedBuildDate = buildDate;
    }
  } catch (_) {
    // Safe no-op in tests or early startup.
  }
}

class _KapiDesktopHomeViewState extends State<KapiDesktopHomeView>
    with WindowListener {
  final IDTextEditingController _idController = IDTextEditingController();
  final TextEditingController _idEditingController = TextEditingController();
  final FocusNode _idFocusNode = FocusNode();
  final AllPeersLoader _allPeersLoader = AllPeersLoader();
  final ValueNotifier<List<KapiSystemPermissionItem>> _permissionsNotifier =
      ValueNotifier<List<KapiSystemPermissionItem>>(const []);
  final GlobalKey<KapiForceUpdateGateState> _updateGateKey =
      GlobalKey<KapiForceUpdateGateState>();
  final GlobalKey<KapiDesktopHomeContentState> _homeContentKey =
      GlobalKey<KapiDesktopHomeContentState>();
  final KapiMacServerKickstartController _macServerKickstartController =
      KapiMacServerKickstartController();

  bool _showPassword = false;
  bool _permanentPasswordSet = false;
  bool _isPresetPassword = false;
  Timer? _statusTimer;
  Timer? _graceExpiryTimer;
  bool _statusTimerInFlight = false;
  bool _windowFocused = true;
  DateTime? _lastBlurAt;
  DateTime? _resumeGraceUntil;
  DateTime? _lastPermanentPasswordRefreshAt;
  bool _registeredIdController = false;
  bool _registeredTextController = false;
  String _lastIncomingOnlySignature = '';
  String _lastUpdateBannerSignature = '';
  bool _canScreenRecording = true;
  bool _isProcessTrusted = true;
  bool _canInputMonitoring = true;
  bool _daemonInstalled = true;
  KapiMacDaemonState _legacyDaemonState = KapiMacDaemonState.healthy;
  bool _permissionsInitialized = false;
  bool _connectStatusPolled = false;
  bool _permissionsDialogOpen = false;
  bool _firstLaunchPermAutoOpenChecked = false;
  bool _firstLaunchPermAutoOpenInFlight = false;
  String _lastAppliedMacTitle = '';
  String _resolvedFullVersion = _cachedKapiResolvedFullVersion;
  String _resolvedBuildDate = _cachedKapiResolvedBuildDate;
  final DateTime _viewStartedAt = DateTime.now();

  String get _effectiveFullVersion {
    final fromController = KapiAppUpdateController.instance.currentVersion.trim();
    if (fromController.isNotEmpty) return fromController;
    if (_resolvedFullVersion.isNotEmpty) return _resolvedFullVersion;
    return version.trim();
  }

  bool _handleEmbeddedSettingsRequest(SettingsTabKey tab) {
    if (!mounted || bind.isIncomingOnly() || bind.isDisableSettings()) {
      return false;
    }
    if (tab == SettingsTabKey.about) {
      unawaited(_openAboutUpdateDialog());
      return true;
    }
    final state = _homeContentKey.currentState;
    if (state == null) return false;
    state.openEmbeddedSettings(tab);
    return true;
  }

  Future<void> _openAboutUpdateDialog() async {
    if (!mounted) return;
    final platformLabel = isMacOS
        ? 'macOS arm64'
        : (isWindows ? 'Windows x64' : null);
    await showKapiAboutUpdateDialog(
      context,
      controller: KapiAppUpdateController.instance,
      currentVersion: _effectiveFullVersion,
      buildDate: _resolvedBuildDate,
      platformLabel: platformLabel,
      forceZh: _isZhUi,
    );
  }

  Future<void> _loadVersionMetadata() async {
    try {
      final kapiVer = (await resolveCurrentKapiVersion()).trim();
      final rawVer = (await bind.mainGetVersion()).trim();
      final buildDate = (await bind.mainGetBuildDate()).trim();
      final resolved = kapiVer.isNotEmpty ? kapiVer : rawVer;
      if (resolved.isNotEmpty) {
        _cachedKapiResolvedFullVersion = resolved;
      }
      if (buildDate.isNotEmpty) {
        _cachedKapiResolvedBuildDate = buildDate;
      }
      if (!mounted) return;
      if (resolved != _resolvedFullVersion || buildDate != _resolvedBuildDate) {
        setState(() {
          _resolvedFullVersion = resolved;
          _resolvedBuildDate = buildDate;
        });
      }
    } catch (_) {
      // Ignore transient bridge errors in tests or startup.
    }
  }

  @override
  void initState() {
    super.initState();
    _allPeersLoader.init(setState);
    _idFocusNode.addListener(_onIdFocusChanged);
    if (!Get.isRegistered<TextEditingController>()) {
      Get.put<TextEditingController>(_idEditingController);
      _registeredTextController = true;
    }
    if (!Get.isRegistered<IDTextEditingController>()) {
      Get.put<IDTextEditingController>(_idController);
      _registeredIdController = true;
    }
    windowManager.addListener(this);
    KapiDesktopEmbeddedSettingsRouter.onOpenEmbedded =
        _handleEmbeddedSettingsRequest;
    if (isMacOS || isWindows) {
      KapiAppUpdateController.instance.addListener(_onKapiUpdateChanged);
      KapiAppUpdateController.instance.ensureStarted();
    }
    KapiAssistService.instance.guestSessionNotifier
        .addListener(_onGuestAssistChanged);
    unawaited(KapiAssistService.instance.loadPersistedGuestSession());
    if (stateGlobal.svcStatus.value == SvcStatus.ready) {
      _connectStatusPolled = true;
    }
    _armGraceExpiryTimer(
      _viewStartedAt.add(const Duration(milliseconds: 2550)),
    );
    if (_resolvedFullVersion.isEmpty || _resolvedBuildDate.isEmpty) {
      unawaited(_loadVersionMetadata());
    }
    _refreshPermissions(forceAll: true, notify: false);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _applyMacWindowTitle();
      if (mounted) {
        await _maybeAutoOpenFirstLaunchPermissionsModal();
      }

      final bootstrappedApi = await ensureKapiMacApiServerDefault();
      if (bootstrappedApi &&
          bind.mainGetLocalOption(key: 'access_token').isNotEmpty) {
        gFFI.userModel.refreshCurrentUser();
      }

      final lastRemoteId = await bind.mainGetLastRemoteId();
      if (mounted &&
          _idController.text.isEmpty &&
          lastRemoteId.isNotEmpty &&
          lastRemoteId != _idController.id) {
        setState(() {
          _idController.id = lastRemoteId;
          updateTextAndPreserveSelection(
              _idEditingController, _idController.text);
        });
      }
    });
    _statusTimer = periodic_immediate(const Duration(seconds: 1), () async {
      if (_statusTimerInFlight || KapiAppUpdateController.instance.isInstalling) {
        return;
      }
      _statusTimerInFlight = true;
      try {
        if (_windowFocused) {
          await _pollConnectStatus();
          final now = DateTime.now();
          if (_lastPermanentPasswordRefreshAt == null ||
              now.difference(_lastPermanentPasswordRefreshAt!) >=
                  const Duration(seconds: 15)) {
            _lastPermanentPasswordRefreshAt = now;
            await _refreshPermanentPasswordState();
          }
          _refreshPermissions(forceAll: false, notify: true);
          if (isMacOS && !_firstLaunchPermAutoOpenChecked) {
            unawaited(_maybeAutoOpenFirstLaunchPermissionsModal());
          }
        } else if (isMacOS &&
            (_permissionsDialogOpen ||
                !_firstLaunchPermAutoOpenChecked ||
                !_canScreenRecording ||
                !_isProcessTrusted ||
                !_canInputMonitoring ||
                !_daemonInstalled)) {
          // Keep macOS permission modal & post-grant daemon kickstart live
          // while System Settings is focused side-by-side.
          _refreshPermissions(forceAll: false, notify: true);
          if (!_firstLaunchPermAutoOpenChecked) {
            unawaited(_maybeAutoOpenFirstLaunchPermissionsModal());
          }
        }
      } finally {
        _statusTimerInFlight = false;
      }
    });
  }

  void _armGraceExpiryTimer(DateTime expiry) {
    _graceExpiryTimer?.cancel();
    final delay = expiry.difference(DateTime.now());
    if (delay <= Duration.zero) {
      if (mounted && stateGlobal.svcStatus.value == SvcStatus.notReady) {
        setState(() {});
      }
      return;
    }
    _graceExpiryTimer = Timer(delay, () {
      if (mounted && stateGlobal.svcStatus.value == SvcStatus.notReady) {
        setState(() {});
      }
    });
  }

  Future<void> _refreshPermanentPasswordState() async {
    var nextPermanentSet = _permanentPasswordSet;
    var nextIsPreset = _isPresetPassword;
    try {
      nextPermanentSet =
          (await bind.mainGetCommon(key: 'permanent-password-set')) == 'true';
    } catch (_) {
      // Ignore transient bridge errors during startup/teardown.
    }
    if (!bind.isOutgoingOnly()) {
      try {
        nextIsPreset = await bind.isPresetPassword();
      } catch (_) {
        // Ignore transient bridge errors during startup/teardown.
      }
    } else {
      nextIsPreset = false;
    }
    if (mounted &&
        (nextPermanentSet != _permanentPasswordSet ||
            nextIsPreset != _isPresetPassword)) {
      setState(() {
        _permanentPasswordSet = nextPermanentSet;
        _isPresetPassword = nextIsPreset;
      });
    }
  }

  Future<void> _applyMacWindowTitle() async {
    if (!isMacOS) return;
    try {
      final title = resolveKapiMacBrandName(bind.mainGetAppNameSync());
      if (title == _lastAppliedMacTitle) return;
      _lastAppliedMacTitle = title;
      await windowManager.setTitle(title);
    } catch (_) {
      // Ignore if window title API is unavailable in tests or teardown.
    }
  }

  void _onGuestAssistChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _openAssistCodeDialog() async {
    final redeemed = await showKapiRedeemAssistCodeDialog(context);
    if (redeemed != null && mounted) {
      setState(() {});
    }
  }

  Future<void> _leaveGuestAssist() async {
    await KapiAssistService.instance.leaveGuestSession();
    if (mounted) {
      setState(() {});
    }
  }

  void _onIdFocusChanged() {
    if (_idFocusNode.hasFocus) {
      if (_allPeersLoader.needLoad) {
        _allPeersLoader.getAllPeers();
      }
      final textLength = _idEditingController.value.text.length;
      _idEditingController.selection =
          TextSelection(baseOffset: 0, extentOffset: textLength);
    }
  }

  @override
  void dispose() {
    _statusTimer?.cancel();
    _graceExpiryTimer?.cancel();
    windowManager.removeListener(this);
    if (identical(KapiDesktopEmbeddedSettingsRouter.onOpenEmbedded,
        _handleEmbeddedSettingsRequest)) {
      KapiDesktopEmbeddedSettingsRouter.onOpenEmbedded = null;
    }
    if (isMacOS || isWindows) {
      KapiAppUpdateController.instance.removeListener(_onKapiUpdateChanged);
    }
    KapiAssistService.instance.guestSessionNotifier
        .removeListener(_onGuestAssistChanged);
    _allPeersLoader.clear();
    _idFocusNode.removeListener(_onIdFocusChanged);
    _idFocusNode.dispose();
    if (_registeredIdController && Get.isRegistered<IDTextEditingController>()) {
      Get.delete<IDTextEditingController>();
    }
    if (_registeredTextController &&
        Get.isRegistered<TextEditingController>()) {
      Get.delete<TextEditingController>();
    }
    _idController.dispose();
    _idEditingController.dispose();
    _permissionsNotifier.dispose();
    super.dispose();
  }

  @override
  void onWindowEnterFullScreen() {
    stateGlobal.resizeEdgeSize.value = 0;
  }

  @override
  void onWindowLeaveFullScreen() {
    stateGlobal.resizeEdgeSize.value = stateGlobal.isMaximized.isTrue
        ? kMaximizeEdgeSize
        : windowResizeEdgeSize;
  }

  @override
  void onWindowBlur() {
    super.onWindowBlur();
    _windowFocused = false;
    _lastBlurAt = DateTime.now();
  }

  @override
  void onWindowFocus() {
    super.onWindowFocus();
    _windowFocused = true;
    final now = DateTime.now();
    if (_lastBlurAt != null &&
        now.difference(_lastBlurAt!) >= const Duration(seconds: 30)) {
      _resumeGraceUntil = now.add(const Duration(milliseconds: 2500));
      _armGraceExpiryTimer(
        _resumeGraceUntil!.add(const Duration(milliseconds: 50)),
      );
    }
    _lastPermanentPasswordRefreshAt = now;
    unawaited(_applyMacWindowTitle());
    unawaited(_pollConnectStatus());
    unawaited(_refreshPermanentPasswordState());
    _refreshPermissions(forceAll: true, notify: true);
    if (isMacOS && !_firstLaunchPermAutoOpenChecked) {
      unawaited(_maybeAutoOpenFirstLaunchPermissionsModal());
    }
    _maybeRefreshAccountTrustOnFocus();
    if (isMacOS || isWindows) {
      KapiAppUpdateController.instance.checkOnResume();
    }
  }

  void _onKapiUpdateChanged() {
    if (!mounted) return;
    final updater = KapiAppUpdateController.instance;
    final sig =
        '${updater.shouldShowSoftBanner}|${updater.currentVersion}|${updater.remote?.version ?? ''}';
    if (sig == _lastUpdateBannerSignature) return;
    _lastUpdateBannerSignature = sig;
    setState(() {});
    widget.onIncomingOnlySizeChanged?.call();
  }

  void _maybeRefreshAccountTrustOnFocus() {
    unawaited(maybeRefreshKapiAccountTrust(
      refreshUser: () =>
          gFFI.userModel.refreshCurrentUser(refreshOtherModels: false),
    ));
  }

  @override
  void onWindowClose() {
    super.onWindowClose();
    bind.mainOnMainWindowClose();
  }

  bool get _isZhUi =>
      kapiTranslate('Configure') == '配置' || kapiTranslate('Login') == '登录';

  List<KapiSystemPermissionItem> _collectPermissions(bool isOutgoingOnly) {
    if (!isMacOS) return const [];
    if (!_permissionsInitialized) {
      _refreshPermissions(forceAll: true, notify: false);
    }
    final hideHelpCards =
        bind.mainGetBuildinOption(key: kOptionHideHelpCards) == 'Y';
    final isZh = _isZhUi;
    final openSettingsLabel = isZh ? '去开启' : kapiTranslate('Configure');
    final items = <KapiSystemPermissionItem>[];
    if (!hideHelpCards && !isOutgoingOnly) {
      items.add(KapiSystemPermissionItem(
        id: 'screen',
        label: isZh ? '录屏与系统录音' : 'Screen Recording',
        granted: _canScreenRecording,
        actionLabel: openSettingsLabel,
        onAction: () {
          if (!_canScreenRecording) {
            unawaited(_macServerKickstartController
                .markPermissionMissingOrRequested());
          }
          widget.onRequestScreenRecording();
        },
      ));
      items.add(KapiSystemPermissionItem(
        id: 'acc',
        label: isZh ? '辅助功能' : 'Accessibility',
        granted: _isProcessTrusted,
        actionLabel: openSettingsLabel,
        onAction: widget.onRequestAccessibility,
      ));
    }
    if (!hideHelpCards) {
      items.add(KapiSystemPermissionItem(
        id: 'input',
        label: isZh ? '输入监控' : 'Input Monitoring',
        granted: _canInputMonitoring,
        actionLabel: openSettingsLabel,
        onAction: widget.onRequestInputMonitoring,
      ));
    }
    if (!isOutgoingOnly &&
        !widget.svcStopped.value &&
        bind.mainIsInstalled() &&
        !_daemonInstalled) {
      final needsSwitch = _legacyDaemonState.isLegacyOrBroken;
      items.add(KapiSystemPermissionItem(
        id: 'daemon',
        label: needsSwitch
            ? (isZh ? '系统服务（需切换）' : 'System Daemon (Switch)')
            : (isZh ? '系统服务' : 'System Daemon'),
        granted: false,
        actionLabel: needsSwitch
            ? (isZh ? '一键切换' : 'Switch')
            : (isZh ? '安装服务' : kapiTranslate('Install')),
        onAction: widget.onInstallDaemon,
      ));
    }
    return items;
  }

  void _refreshPermissions({required bool forceAll, required bool notify}) {
    if (!isMacOS || (notify && !mounted)) return;
    final prevScreen = _canScreenRecording;
    final prevAcc = _isProcessTrusted;
    final prevInput = _canInputMonitoring;
    final prevDaemon = _daemonInstalled;
    final prevLegacyDaemonState = _legacyDaemonState;

    final needInit = !_permissionsInitialized;
    if (needInit || forceAll || !_canScreenRecording) {
      _canScreenRecording = bind.mainIsCanScreenRecording(prompt: false);
    }
    if (needInit || forceAll || !_isProcessTrusted) {
      _isProcessTrusted = bind.mainIsProcessTrusted(prompt: false);
    }
    if (needInit || forceAll || !_canInputMonitoring) {
      _canInputMonitoring = bind.mainIsCanInputMonitoring(prompt: false);
    }
    final appInstalled = bind.mainIsInstalled();
    if (needInit || forceAll || !_daemonInstalled) {
      _daemonInstalled =
          !appInstalled || bind.mainIsInstalledDaemon(prompt: false);
      _legacyDaemonState = appInstalled
          ? inspectKapiMacDaemonState(
              daemonInstalled: _daemonInstalled,
              currentAppBundlePath:
                  resolveKapiAppBundlePath(Platform.resolvedExecutable),
            )
          : KapiMacDaemonState.healthy;
    }
    final daemonJustSwitched =
        !needInit && !prevDaemon && appInstalled && _daemonInstalled;
    _permissionsInitialized = true;

    if (daemonJustSwitched && _canScreenRecording) {
      // `is_installed_daemon(true)` already runs `bootout + bootstrap` to spawn
      // a fresh `--server` with current TCC state; clear the pending flag so a
      // concurrent `launchctl kickstart -k` does not race with bootstrap.
      unawaited(_macServerKickstartController.clearPendingFlag());
    } else {
      unawaited(_macServerKickstartController.maybeKickstartAfterGrant(
        isMacOs: isMacOS,
        daemonInstalled: appInstalled && _daemonInstalled,
        screenRecordingGranted: _canScreenRecording,
        activeVideoConnCount: stateGlobal.videoConnCount.value,
        connectStatusReady: _connectStatusPolled,
      ));
    }

    final changed = prevScreen != _canScreenRecording ||
        prevAcc != _isProcessTrusted ||
        prevInput != _canInputMonitoring ||
        prevDaemon != _daemonInstalled ||
        prevLegacyDaemonState != _legacyDaemonState;
    if (notify && changed && mounted) {
      final latest = _collectPermissions(bind.isOutgoingOnly());
      _permissionsNotifier.value = latest;
      setState(() {});
      widget.onIncomingOnlySizeChanged?.call();
    }
  }

  Future<void> _maybeAutoOpenFirstLaunchPermissionsModal() async {
    if (!isMacOS ||
        !mounted ||
        _permissionsDialogOpen ||
        _firstLaunchPermAutoOpenChecked ||
        _firstLaunchPermAutoOpenInFlight) {
      return;
    }
    if (KapiAppUpdateController.instance.shouldShowForceModal ||
        KapiAppUpdateController.instance.isInstalling) {
      return;
    }
    _firstLaunchPermAutoOpenInFlight = true;
    try {
      try {
        if (!await windowManager.isVisible()) return;
      } catch (_) {
        // Ignore if window_manager channel is unavailable.
      }
      if (!mounted ||
          _permissionsDialogOpen ||
          _firstLaunchPermAutoOpenChecked) {
        return;
      }

      final isOutgoingOnly = bind.isOutgoingOnly();
      final isIncomingOnly = bind.isIncomingOnly();
      final hideHelpCards =
          bind.mainGetBuildinOption(key: kOptionHideHelpCards) == 'Y';
      final resolvedExe = Platform.resolvedExecutable;
      final appBundlePath = resolveKapiAppBundlePath(resolvedExe);
      final needsInstallInApplications = appBundlePath != null &&
          !isKapiAppInApplications(
            resolvedExe,
            homeDir: Platform.environment['HOME'],
          );
      final hasMissingRequired = !_isProcessTrusted ||
          !_canScreenRecording ||
          (!widget.svcStopped.value &&
              bind.mainIsInstalled() &&
              !_daemonInstalled);
      String alreadyShownRaw;
      try {
        alreadyShownRaw =
            bind.getLocalFlutterOption(k: kLocalOptionMacPermGuideShown).trim();
      } catch (_) {
        // Fail closed if option bridge is unavailable so we never spam dialogs.
        _firstLaunchPermAutoOpenChecked = true;
        return;
      }
      _firstLaunchPermAutoOpenChecked = true;
      if (!shouldAutoOpenKapiMacPermissionsModal(
        isMacOs: isMacOS,
        isOutgoingOnly: isOutgoingOnly,
        isIncomingOnly: isIncomingOnly,
        hideHelpCards: hideHelpCards,
        needsInstallInApplications: needsInstallInApplications,
        hasMissingRequiredPermissions: hasMissingRequired,
        alreadyShownBefore: alreadyShownRaw == 'Y',
      )) {
        return;
      }
      unawaited(() async {
        try {
          await bind.setLocalFlutterOption(
            k: kLocalOptionMacPermGuideShown,
            v: 'Y',
          );
        } catch (e) {
          debugPrint('write mac permission guide shown flag ignored: $e');
        }
      }());
      final brandName = resolveKapiMacBrandName(bind.mainGetAppNameSync());
      unawaited(_openPermissionsModal(
        brandName,
        appBundlePath,
        needsInstallInApplications: needsInstallInApplications,
      ));
    } finally {
      _firstLaunchPermAutoOpenInFlight = false;
    }
  }

  Future<void> _openPermissionsModal(
    String brandName,
    String? appBundlePath, {
    bool needsInstallInApplications = false,
  }) async {
    if (!mounted || _permissionsDialogOpen) return;
    _permissionsDialogOpen = true;
    _permissionsNotifier.value = _collectPermissions(bind.isOutgoingOnly());
    final screenWidth = MediaQuery.maybeOf(context)?.size.width ?? 800;
    try {
      await showDialog<void>(
        context: context,
        barrierDismissible: true,
        barrierColor: Colors.black.withOpacity(0.32),
        builder: (dialogCtx) {
          return Dialog(
            backgroundColor: Colors.transparent,
            elevation: 0,
            insetPadding: EdgeInsets.all(screenWidth < 380 ? 10 : 24),
            child: ValueListenableBuilder<List<KapiSystemPermissionItem>>(
              valueListenable: _permissionsNotifier,
              builder: (_, items, __) => KapiPermissionsDialogContent(
                brandName: brandName,
                permissions: items,
                needsInstallInApplications: needsInstallInApplications,
                onOpenApplicationsGuide: appBundlePath != null
                    ? () => _openApplicationsGuide(appBundlePath)
                    : null,
                onRevealAppInFinder: appBundlePath != null
                    ? () => _revealAppInFinder(appBundlePath)
                    : null,
                onClose: () {
                  if (dialogCtx.mounted) Navigator.of(dialogCtx).pop();
                },
              ),
            ),
          );
        },
      );
    } finally {
      _permissionsDialogOpen = false;
    }
  }

  Future<void> _pollConnectStatus() async {
    try {
      final status =
          jsonDecode(await bind.mainGetConnectStatus()) as Map<String, dynamic>;
      if (!mounted) return;
      final statusNum = status['status_num'] as int?;
      final prevStatus = stateGlobal.svcStatus.value;
      if (statusNum == 0) {
        stateGlobal.svcStatus.value = SvcStatus.connecting;
      } else if (statusNum == 1) {
        stateGlobal.svcStatus.value = SvcStatus.ready;
      } else {
        stateGlobal.svcStatus.value = SvcStatus.notReady;
      }
      if (prevStatus != stateGlobal.svcStatus.value) {
        widget.onIncomingOnlySizeChanged?.call();
      }
      final videoCount = status['video_conn_count'];
      if (videoCount is int) {
        stateGlobal.videoConnCount.value = videoCount;
      }
      final wasPolled = _connectStatusPolled;
      _connectStatusPolled = true;
      if (!wasPolled && mounted) {
        setState(() {});
      }
    } catch (_) {
      // Ignore transient status decode failures during startup/teardown.
    }
  }

  KapiHomeUpdateNotice? _buildUpdateNotice() {
    final hideHelpCards =
        bind.mainGetBuildinOption(key: kOptionHideHelpCards) == 'Y';
    if (!isMacOS) {
      return null;
    }
    final updater = KapiAppUpdateController.instance;
    if (hideHelpCards || !updater.shouldShowSoftBanner) {
      return null;
    }
    final remote = updater.remote;
    if (remote == null) return null;
    final isZh = _isZhUi;
    return KapiHomeUpdateNotice(
      label: formatKapiSoftUpdateLabel(
        currentVersion: updater.currentVersion,
        latestVersion: remote.version,
        isZh: isZh,
      ),
      actionLabel: isZh ? '立即更新' : kapiTranslate('Update'),
      onAction: () {
        unawaited(
          _updateGateKey.currentState?.openUpdateDialog(autoStart: true) ??
              showKapiUpdateDialog(
                context,
                controller: updater,
                autoStart: true,
              ),
        );
      },
      changelogLabel: isZh ? '下载页' : 'Download Page',
      onOpenChangelog: () {
        unawaited(updater.openFallbackDownloadPage());
      },
      onDismiss: () {
        updater.dismissOptionalUpdate();
        widget.onIncomingOnlySizeChanged?.call();
      },
    );
  }

  void _revealAppInFinder(String bundlePath) {
    if (!isMacOS) return;
    unawaited(Process.start('/usr/bin/open', ['-R', bundlePath]).catchError(
      (_) => Process.start('/usr/bin/open', ['/Applications']),
    ));
  }

  void _openApplicationsGuide(String bundlePath) {
    if (!isMacOS) return;
    unawaited(Process.start('/usr/bin/open', ['/Applications'])
        .catchError((_) => Process.start('/usr/bin/true', const [])));
    unawaited(Process.start('/usr/bin/open', ['-R', bundlePath])
        .catchError((_) => Process.start('/usr/bin/true', const [])));
  }

  Future<void> _configureAutoUnlockFromHome() async {
    final isZh = _isZhUi;
    final saved = await showKapiAutoUnlockPasswordDialog(
      context,
      isZh: isZh,
    );
    if (!saved || !mounted) return;
    try {
      if (!isKapiPrivacyGuardEnabled()) {
        await setKapiPrivacyGuardEnabled(true);
      }
      await setKapiAutoUnlockEnabled(true);
      showToast(isZh ? '已开启锁屏免密自动解锁' : 'Lock-screen auto-unlock enabled');
    } catch (e) {
      showToast(formatKapiAutoUnlockError(
        e,
        isZh: isZh,
        isPasswordVerification: false,
      ));
    } finally {
      if (mounted) setState(() {});
    }
  }

  void _connectTo(String peerId, KapiConnectRequest request) {
    final trimmed = trimID(peerId);
    if (trimmed.isEmpty) return;
    connect(
      context,
      trimmed,
      loginMethod: request.requestApproval ? 'request-approval' : '',
      isFileTransfer: request.mode == KapiConnectMode.fileTransfer,
      isTerminal: request.mode == KapiConnectMode.terminal,
      isTcpTunneling: request.mode == KapiConnectMode.tcpTunneling,
      isViewCamera: request.mode == KapiConnectMode.camera,
    );
  }

  Future<List<KapiLocalHostSession>> _fetchLocalHostSessions() {
    if (KapiAppUpdateController.instance.isInstalling) {
      return Future.value(const <KapiLocalHostSession>[]);
    }
    return fetchKapiLocalHostSessionsForPolling();
  }

  @override
  Widget build(BuildContext context) {
    final isIncomingOnly = bind.isIncomingOnly();
    final isOutgoingOnly = bind.isOutgoingOnly();
    final disableSettings = bind.isDisableSettings();
    final disableAccount = bind.isDisableAccount();
    final brandName = resolveKapiMacBrandName(bind.mainGetAppNameSync());
    final resolvedExe = isMacOS ? Platform.resolvedExecutable : '';
    final appBundlePath = resolveKapiAppBundlePath(resolvedExe);
    final needsInstallInApplications = isMacOS &&
        appBundlePath != null &&
        !isKapiAppInApplications(
          resolvedExe,
          homeDir: Platform.environment['HOME'],
        );

    return ChangeNotifierProvider<ServerModel>.value(
      value: widget.serverModel,
      child: Consumer<ServerModel>(
        builder: (context, serverModel, _) {
          final showOneTime = serverModel.approveMode != 'click' &&
              serverModel.verificationMethod != kUsePermanentPassword;
          final rawPasswd = serverModel.serverPasswd.text;

          return Obx(() {
            final svcStopped = widget.svcStopped.value;
            final now = DateTime.now();
            final inStartupGrace =
                now.difference(_viewStartedAt) < const Duration(milliseconds: 2500);
            final inResumeGrace =
                _resumeGraceUntil != null && now.isBefore(_resumeGraceUntil!);
            final svcStatus = resolveEffectiveKapiHomeServiceStatus(
              rawStatus: stateGlobal.svcStatus.value,
              connectStatusPolled: _connectStatusPolled,
              inStartupOrResumeGrace: inStartupGrace || inResumeGrace,
            );
            final updateNotice = _buildUpdateNotice();
            final systemPermissions = _collectPermissions(isOutgoingOnly);
            final isLoggedIn = gFFI.userModel.isLogin;
            final userDisplayName = gFFI.userModel.displayNameOrUserName;
            final guestAssistSession =
                KapiAssistService.instance.guestSessionNotifier.value;
            final hasConfiguredServer = isKapiConfiguredRendezvousServer(
              bind.mainGetOptionSync(key: 'custom-rendezvous-server'),
            );
            final showPasswordlessQuickEntry =
                !isOutgoingOnly && !disableSettings;
            final sameAccountPasswordless = showPasswordlessQuickEntry &&
                isKapiSameAccountConnectEnabled();
            final privacyGuardEnabled = showPasswordlessQuickEntry &&
                isMacOS &&
                isKapiPrivacyGuardEnabled();
            final autoUnlockEnabled =
                privacyGuardEnabled && isKapiAutoUnlockEnabled();
            final autoUnlockPasswordSet =
                privacyGuardEnabled && hasKapiAutoUnlockPassword();

            if (isIncomingOnly) {
              final permSig = systemPermissions
                  .where((e) => !e.granted)
                  .map((e) => e.id)
                  .join('|');
              final signature =
                  '$svcStopped|$svcStatus|${widget.systemError}|${updateNotice?.label ?? ''}|${_legacyDaemonState.name}|$permSig';
              if (_lastIncomingOnlySignature != signature) {
                _lastIncomingOnlySignature = signature;
                widget.onIncomingOnlySizeChanged?.call();
              }
            }

            Widget buildHomeContent(KapiDesktopPeersWorkspaceData? workspace) {
              final updater = KapiAppUpdateController.instance;
              return KapiDesktopHomeContent(
                key: _homeContentKey,
                contentKey: widget.childKey,
                brandName: brandName,
                serverId: serverModel.serverId.text,
                password: rawPasswd,
                showOneTimePassword: showOneTime,
                approveMode: serverModel.approveMode,
                verificationMethod: serverModel.verificationMethod,
                permanentPasswordSet: _permanentPasswordSet,
                passwordVisible: _showPassword,
                isIncomingOnly: isIncomingOnly,
                isOutgoingOnly: isOutgoingOnly,
                fetchLocalHostSessions:
                    isOutgoingOnly ? null : _fetchLocalHostSessions,
                disconnectLocalHostSession: isOutgoingOnly
                    ? null
                    : defaultDisconnectKapiLocalHostSession,
                disableSettings: disableSettings,
                disableAccount: disableAccount,
                isLoggedIn: isLoggedIn,
                accountDisplayName: userDisplayName,
                hasConfiguredServer: hasConfiguredServer,
                guestAssistSession: guestAssistSession,
                onOpenSsoLogin: () {
                  unawaited(showKapiSsoLoginDialog(
                    context,
                    brandName: brandName,
                    onEnterAssistCode: () => unawaited(_openAssistCodeDialog()),
                  ));
                },
                onOpenAssistCodeDialog: () =>
                    unawaited(_openAssistCodeDialog()),
                onLeaveGuestAssist: () => unawaited(_leaveGuestAssist()),
                onLogout: logOutConfirmDialog,
                serviceStopped: svcStopped,
                serviceStatus: svcStatus,
                systemError: widget.systemError,
                presetPasswordWarning: (!isOutgoingOnly && _isPresetPassword)
                    ? buildPresetPasswordWarningBanner()
                    : null,
                updateNotice: updateNotice,
                needsInstallInApplications: needsInstallInApplications,
                onOpenApplicationsGuide: appBundlePath != null
                    ? () => _openApplicationsGuide(appBundlePath)
                    : null,
                onRevealAppInFinder: appBundlePath != null
                    ? () => _revealAppInFinder(appBundlePath)
                    : null,
                legacyDaemonState: _legacyDaemonState,
                onSwitchLegacyDaemon: widget.onInstallDaemon,
                systemPermissions: systemPermissions,
                onOpenPermissionsDialog: () => unawaited(_openPermissionsModal(
                  brandName,
                  appBundlePath,
                  needsInstallInApplications: needsInstallInApplications,
                )),
                peersSection: workspace?.allDevicesPanel,
                myDevices: workspace?.myDevices ?? const <KapiPeerEntry>[],
                sharedDevices:
                    workspace?.sharedDevices ?? const <KapiPeerEntry>[],
                myPeerId: workspace?.myPeerId ?? trimID(serverModel.serverId.text),
                sessionsForPeer: workspace?.sessionsFor,
                thumbnailForPeer: workspace?.thumbnailFor,
                onRefreshDevices: workspace?.onRefresh,
                onConnectPeerEntry: workspace?.onConnectEntry,
                onPeerEntryAction: workspace?.onAction,
                onDisconnectPeerSession: workspace?.onDisconnectSession,
                onReorderMyDevices: workspace?.onReorderMyDevices,
                onReorderSharedDevices: workspace?.onReorderSharedDevices,
                idController: _idController,
                idEditingController: _idEditingController,
                idFocusNode: _idFocusNode,
                autocompletePeers: List<Peer>.of(_allPeersLoader.peers),
                autocompleteLoading: _allPeersLoader.peers.isEmpty &&
                    !_allPeersLoader.isPeersLoaded,
                onAutocompleteMatches: _allPeersLoader.queryOnlines,
                onCopyId: () {
                  final idText = serverModel.serverId.text;
                  if (idText.isEmpty) return;
                  Clipboard.setData(ClipboardData(text: idText));
                  showToast(kapiTranslate('Copied'));
                },
                onCopyPassword: () {
                  if (!showOneTime) return;
                  final pwd = serverModel.serverPasswd.text;
                  if (pwd.isEmpty || pwd == '-') return;
                  Clipboard.setData(ClipboardData(text: pwd));
                  showToast(kapiTranslate('Copied'));
                },
                onTogglePasswordVisible: () {
                  setState(() => _showPassword = !_showPassword);
                },
                onRefreshPassword: () {
                  bind.mainUpdateTemporaryPassword();
                },
                onOpenSettings: widget.onOpenSettings,
                onOpenSafetySettings: widget.onOpenSafetySettings,
                embeddedSettingsBuilder: (ctx, tab) =>
                    KapiEmbeddedSettingsBody(activeTab: tab),
                currentVersion: _effectiveFullVersion,
                hasAppUpdate:
                    updater.evaluation.hasUpdate && updater.remote != null,
                latestAppVersion: updater.remote?.version,
                onOpenAboutUpdate: () => unawaited(_openAboutUpdateDialog()),
                showPasswordlessQuickEntry: showPasswordlessQuickEntry,
                sameAccountPasswordless: sameAccountPasswordless,
                autoUnlockEnabled: autoUnlockEnabled,
                autoUnlockPasswordSet: autoUnlockPasswordSet,
                onConfigureAutoUnlock: isMacOS
                    ? () => unawaited(_configureAutoUnlockFromHome())
                    : null,
                onStartService: () => start_service(true),
                onQuitIncomingOnly: () => SystemNavigator.pop(),
                onConnect: (id, request) => _connectTo(id, request),
              );
            }

            return KapiForceUpdateGate(
              key: _updateGateKey,
              controller: KapiAppUpdateController.instance,
              onForceModalPresenting: isMacOS
                  ? () {
                      unawaited(windowManager
                          .show()
                          .then((_) => windowManager.focus())
                          .then((_) =>
                              RdPlatformChannel.instance.activateMainWindow())
                          .catchError((_) {}));
                    }
                  : null,
              child: isIncomingOnly
                  ? buildHomeContent(null)
                  : KapiDesktopPeersPanel(
                      myId: serverModel.serverId.text,
                      builder: (context, workspace) =>
                          buildHomeContent(workspace),
                    ),
            );
          });
        },
      ),
    );
  }
}

/// Pure presentation layer for the KapiDesk desktop main window (macOS & Windows),
/// implementing the approved Demo 3 layout (UU Remote navigation + mobile alignment).
class KapiDesktopHomeContent extends StatefulWidget {
  final Key? contentKey;
  final String brandName;
  final String serverId;
  final String password;
  final bool showOneTimePassword;
  final String approveMode;
  final String verificationMethod;
  final bool permanentPasswordSet;
  final bool passwordVisible;
  final bool isIncomingOnly;
  final bool isOutgoingOnly;
  final List<KapiLocalHostSession>? localHostSessions;
  final Future<List<KapiLocalHostSession>> Function()? fetchLocalHostSessions;
  final Future<void> Function(String target)? disconnectLocalHostSession;
  final Duration localHostSessionsPollInterval;
  final DateTime Function()? localHostSessionsNowProvider;
  final bool disableSettings;
  final bool disableAccount;
  final bool isLoggedIn;
  final String accountDisplayName;
  final bool hasConfiguredServer;
  final KapiGuestAssistSession? guestAssistSession;
  final VoidCallback? onOpenSsoLogin;
  final VoidCallback? onOpenAssistCodeDialog;
  final VoidCallback? onLeaveGuestAssist;
  final KapiAssistService? assistService;
  final VoidCallback? onLogout;
  final bool serviceStopped;
  final SvcStatus serviceStatus;
  final String systemError;
  final Widget? presetPasswordWarning;
  final KapiHomeUpdateNotice? updateNotice;
  final bool needsInstallInApplications;
  final VoidCallback? onOpenApplicationsGuide;
  final VoidCallback? onRevealAppInFinder;
  final KapiMacDaemonState legacyDaemonState;
  final VoidCallback? onSwitchLegacyDaemon;
  final List<KapiSystemPermissionItem> systemPermissions;
  final VoidCallback? onOpenPermissionsDialog;
  final Widget? peersSection;
  final List<KapiPeerEntry> myDevices;
  final List<KapiPeerEntry> sharedDevices;
  final String myPeerId;
  final List<KapiActiveSessionInfo> Function(String peerId)? sessionsForPeer;
  final KapiPeerThumbnailMeta? Function(String peerId)? thumbnailForPeer;
  final VoidCallback? onRefreshDevices;
  final KapiConnectEntryCallback? onConnectPeerEntry;
  final Future<void> Function(KapiPeerEntry entry, KapiPeerCardAction action)?
      onPeerEntryAction;
  final KapiDisconnectSessionCallback? onDisconnectPeerSession;
  final void Function(String draggedPeerId, String targetPeerId)?
      onReorderMyDevices;
  final void Function(String draggedPeerId, String targetPeerId)?
      onReorderSharedDevices;
  final IDTextEditingController idController;
  final TextEditingController? idEditingController;
  final FocusNode? idFocusNode;
  final List<Peer> autocompletePeers;
  final bool autocompleteLoading;
  final ValueChanged<Iterable<Peer>>? onAutocompleteMatches;
  final VoidCallback onCopyId;
  final VoidCallback onCopyPassword;
  final VoidCallback onTogglePasswordVisible;
  final VoidCallback onRefreshPassword;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenSafetySettings;
  final Widget Function(BuildContext context, SettingsTabKey tab)?
      embeddedSettingsBuilder;
  final SettingsTabKey initialSettingsTab;
  final String currentVersion;
  final bool hasAppUpdate;
  final String? latestAppVersion;
  final VoidCallback? onOpenAboutUpdate;
  final bool showPasswordlessQuickEntry;
  final bool sameAccountPasswordless;
  final bool autoUnlockEnabled;
  final bool autoUnlockPasswordSet;
  final VoidCallback? onConfigureAutoUnlock;
  final VoidCallback onStartService;
  final VoidCallback? onQuitIncomingOnly;
  final void Function(String peerId, KapiConnectRequest request) onConnect;
  final KapiDesktopNavSection initialSection;

  const KapiDesktopHomeContent({
    Key? key,
    this.contentKey,
    this.brandName = kKapiMacDefaultBrandName,
    required this.serverId,
    required this.password,
    required this.showOneTimePassword,
    this.approveMode = '',
    this.verificationMethod = kUseBothPasswords,
    this.permanentPasswordSet = false,
    required this.passwordVisible,
    required this.isIncomingOnly,
    required this.isOutgoingOnly,
    this.localHostSessions,
    this.fetchLocalHostSessions,
    this.disconnectLocalHostSession,
    this.localHostSessionsPollInterval = const Duration(seconds: 2),
    this.localHostSessionsNowProvider,
    required this.disableSettings,
    this.disableAccount = false,
    this.isLoggedIn = false,
    this.accountDisplayName = '',
    this.hasConfiguredServer = true,
    this.guestAssistSession,
    this.onOpenSsoLogin,
    this.onOpenAssistCodeDialog,
    this.onLeaveGuestAssist,
    this.assistService,
    this.onLogout,
    required this.serviceStopped,
    required this.serviceStatus,
    required this.systemError,
    this.presetPasswordWarning,
    this.updateNotice,
    this.needsInstallInApplications = false,
    this.onOpenApplicationsGuide,
    this.onRevealAppInFinder,
    this.legacyDaemonState = KapiMacDaemonState.healthy,
    this.onSwitchLegacyDaemon,
    this.systemPermissions = const [],
    this.onOpenPermissionsDialog,
    this.peersSection,
    this.myDevices = const <KapiPeerEntry>[],
    this.sharedDevices = const <KapiPeerEntry>[],
    this.myPeerId = '',
    this.sessionsForPeer,
    this.thumbnailForPeer,
    this.onRefreshDevices,
    this.onConnectPeerEntry,
    this.onPeerEntryAction,
    this.onDisconnectPeerSession,
    this.onReorderMyDevices,
    this.onReorderSharedDevices,
    required this.idController,
    this.idEditingController,
    this.idFocusNode,
    this.autocompletePeers = const [],
    this.autocompleteLoading = false,
    this.onAutocompleteMatches,
    required this.onCopyId,
    required this.onCopyPassword,
    required this.onTogglePasswordVisible,
    required this.onRefreshPassword,
    required this.onOpenSettings,
    required this.onOpenSafetySettings,
    this.embeddedSettingsBuilder,
    this.initialSettingsTab = SettingsTabKey.safety,
    this.currentVersion = '',
    this.hasAppUpdate = false,
    this.latestAppVersion,
    this.onOpenAboutUpdate,
    this.showPasswordlessQuickEntry = false,
    this.sameAccountPasswordless = true,
    this.autoUnlockEnabled = false,
    this.autoUnlockPasswordSet = false,
    this.onConfigureAutoUnlock,
    required this.onStartService,
    this.onQuitIncomingOnly,
    required this.onConnect,
    this.initialSection = KapiDesktopNavSection.remoteControl,
  }) : super(key: key);

  @override
  State<KapiDesktopHomeContent> createState() => KapiDesktopHomeContentState();
}

class KapiDesktopHomeContentState extends State<KapiDesktopHomeContent> {
  late KapiDesktopNavSection _activeSection;
  late SettingsTabKey _activeSettingsTab;
  String? _selectedPeerId;
  bool _userSelectedPeer = false;
  bool _userPickedAllDevices = false;
  bool _myDevicesExpanded = true;
  bool _sharedDevicesExpanded = true;
  bool _sessionsBannerExpanded = true;
  bool _localHostSessionsExpanded = true;
  final GlobalKey _localHostSessionsPanelKey = GlobalKey();
  late final _localHostPoller = KapiLocalHostSessionsPoller(() {
    if (mounted) setState(() {});
  });

  List<KapiLocalHostSession> get _effectiveLocalHostSessions => isOutgoingOnly
      ? const []
      : widget.localHostSessions ?? _localHostPoller.sessions;

  void _syncLocalHostPolling() {
    _localHostPoller.update(
      !isOutgoingOnly && widget.localHostSessions == null
          ? widget.fetchLocalHostSessions
          : null,
      widget.localHostSessionsPollInterval,
    );
  }

  Future<void> _handleDisconnectLocalHostSession(String target) async {
    try {
      await widget.disconnectLocalHostSession?.call(target);
    } finally {
      if (mounted) await _localHostPoller.refresh();
    }
  }

  List<SettingsTabKey> get _embeddedSettingsTabs => <SettingsTabKey>[
        if (!widget.isOutgoingOnly) SettingsTabKey.safety,
        SettingsTabKey.general,
        if (!widget.isIncomingOnly) SettingsTabKey.display,
      ];

  SettingsTabKey _coerceSettingsTab(SettingsTabKey requested) {
    final available = _embeddedSettingsTabs;
    if (available.contains(requested)) return requested;
    return available.isNotEmpty ? available.first : SettingsTabKey.general;
  }

  /// Switches the right workspace directly to the embedded Settings panel on
  /// [tab] while keeping the KapiDesk sidebar shell intact.
  void openEmbeddedSettings([SettingsTabKey tab = SettingsTabKey.safety]) {
    if (widget.disableSettings) return;
    final resolved = _coerceSettingsTab(tab);
    setState(() {
      _activeSettingsTab = resolved;
      _activeSection = KapiDesktopNavSection.settings;
    });
  }

  @override
  void initState() {
    super.initState();
    _activeSection = (widget.isOutgoingOnly &&
            widget.initialSection == KapiDesktopNavSection.localHost)
        ? KapiDesktopNavSection.remoteControl
        : widget.initialSection;
    _activeSettingsTab = _coerceSettingsTab(widget.initialSettingsTab);
    _syncSelectedPeer();
    _syncLocalHostPolling();
  }

  @override
  void didUpdateWidget(covariant KapiDesktopHomeContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isOutgoingOnly &&
        _activeSection == KapiDesktopNavSection.localHost) {
      _activeSection = KapiDesktopNavSection.remoteControl;
    } else if (oldWidget.initialSection != widget.initialSection &&
        !(widget.isOutgoingOnly &&
            widget.initialSection == KapiDesktopNavSection.localHost)) {
      _activeSection = widget.initialSection;
    }
    _activeSettingsTab = _coerceSettingsTab(_activeSettingsTab);
    _syncSelectedPeer();
    _syncLocalHostPolling();
  }

  @override
  void dispose() {
    _localHostPoller.dispose();
    super.dispose();
  }

  List<KapiPeerEntry> get _allSidebarDevices => <KapiPeerEntry>[
        ...widget.myDevices,
        ...widget.sharedDevices,
      ];

  String get _effectiveMyPeerId {
    final fromProp = trimID(widget.myPeerId.trim());
    if (fromProp.isNotEmpty) return fromProp;
    return trimID(widget.serverId.trim());
  }

  void _syncSelectedPeer() {
    final all = _allSidebarDevices;
    if (all.isEmpty) {
      _selectedPeerId = null;
      _userSelectedPeer = false;
      return;
    }
    if (_userPickedAllDevices) return;
    if (_selectedPeerId != null) {
      KapiPeerEntry? current;
      for (final e in all) {
        if (trimID(e.peer.id) == _selectedPeerId) {
          current = e;
          break;
        }
      }
      if (current != null) {
        // If we auto-selected a fallback device while online status or self-ID
        // was still probing and it turned out to be the local device or
        // confirmed offline while another personal device is available,
        // promote the preferred remote device once.
        if (!_userSelectedPeer &&
            (current.isSelf ||
                (!current.online && current.onlineStatusKnown))) {
          for (final e in widget.myDevices) {
            if (e.online && !e.isSelf) {
              _selectedPeerId = trimID(e.peer.id);
              return;
            }
          }
          if (current.isSelf) {
            for (final e in widget.myDevices) {
              if (!e.isSelf) {
                _selectedPeerId = trimID(e.peer.id);
                return;
              }
            }
          }
        }
        return;
      }
    }
    KapiPeerEntry? preferred;
    for (final e in widget.myDevices) {
      if (e.online && !e.isSelf) {
        preferred = e;
        break;
      }
    }
    preferred ??= widget.myDevices.firstWhere(
      (e) => !e.isSelf,
      orElse: () => all.first,
    );
    _selectedPeerId = trimID(preferred.peer.id);
  }

  KapiPeerEntry? get _focusedDeviceEntry {
    if (_activeSection != KapiDesktopNavSection.remoteControl ||
        _userPickedAllDevices ||
        _selectedPeerId == null) {
      return null;
    }
    for (final entry in _allSidebarDevices) {
      if (trimID(entry.peer.id) == _selectedPeerId) {
        return entry;
      }
    }
    return null;
  }

  List<KapiActiveSessionInfo> _sessionsFor(String peerId) {
    return widget.sessionsForPeer?.call(peerId) ??
        const <KapiActiveSessionInfo>[];
  }

  bool get _showPasswordlessAmberDot =>
      showPasswordlessQuickEntry && !sameAccountPasswordless;

  Key? get contentKey => widget.contentKey;
  String get brandName => widget.brandName;
  String get serverId => widget.serverId;
  String get password => widget.password;
  bool get showOneTimePassword => widget.showOneTimePassword;
  String get approveMode => widget.approveMode;
  String get verificationMethod => widget.verificationMethod;
  bool get permanentPasswordSet => widget.permanentPasswordSet;
  bool get passwordVisible => widget.passwordVisible;
  bool get isIncomingOnly => widget.isIncomingOnly;
  bool get isOutgoingOnly => widget.isOutgoingOnly;
  bool get disableSettings => widget.disableSettings;
  bool get disableAccount => widget.disableAccount;
  bool get isLoggedIn => widget.isLoggedIn;
  String get accountDisplayName => widget.accountDisplayName;
  VoidCallback? get onOpenSsoLogin => widget.onOpenSsoLogin;
  VoidCallback? get onLogout => widget.onLogout;
  bool get serviceStopped => widget.serviceStopped;
  SvcStatus get serviceStatus => widget.serviceStatus;
  String get systemError => widget.systemError;
  Widget? get presetPasswordWarning => widget.presetPasswordWarning;
  KapiHomeUpdateNotice? get updateNotice => widget.updateNotice;
  bool get needsInstallInApplications => widget.needsInstallInApplications;
  VoidCallback? get onOpenApplicationsGuide => widget.onOpenApplicationsGuide;
  VoidCallback? get onRevealAppInFinder => widget.onRevealAppInFinder;
  KapiMacDaemonState get legacyDaemonState => widget.legacyDaemonState;
  VoidCallback? get onSwitchLegacyDaemon => widget.onSwitchLegacyDaemon;
  List<KapiSystemPermissionItem> get systemPermissions =>
      widget.systemPermissions;
  VoidCallback? get onOpenPermissionsDialog => widget.onOpenPermissionsDialog;
  Widget? get peersSection => widget.peersSection;
  IDTextEditingController get idController => widget.idController;
  TextEditingController? get idEditingController => widget.idEditingController;
  FocusNode? get idFocusNode => widget.idFocusNode;
  List<Peer> get autocompletePeers => widget.autocompletePeers;
  bool get autocompleteLoading => widget.autocompleteLoading;
  ValueChanged<Iterable<Peer>>? get onAutocompleteMatches =>
      widget.onAutocompleteMatches;
  VoidCallback get onCopyId => widget.onCopyId;
  VoidCallback get onCopyPassword => widget.onCopyPassword;
  VoidCallback get onTogglePasswordVisible => widget.onTogglePasswordVisible;
  VoidCallback get onRefreshPassword => widget.onRefreshPassword;
  VoidCallback get onOpenSettings => widget.onOpenSettings;
  VoidCallback get onOpenSafetySettings => widget.onOpenSafetySettings;
  bool get showPasswordlessQuickEntry => widget.showPasswordlessQuickEntry;
  bool get sameAccountPasswordless => widget.sameAccountPasswordless;
  bool get autoUnlockEnabled => widget.autoUnlockEnabled;
  bool get autoUnlockPasswordSet => widget.autoUnlockPasswordSet;
  VoidCallback? get onConfigureAutoUnlock => widget.onConfigureAutoUnlock;
  VoidCallback get onStartService => widget.onStartService;
  VoidCallback? get onQuitIncomingOnly => widget.onQuitIncomingOnly;
  void Function(String peerId, KapiConnectRequest request) get onConnect =>
      widget.onConnect;

  bool get _isZhUi =>
      kapiTranslate('Configure') == '配置' || kapiTranslate('Login') == '登录';

  bool get _isUnconfiguredIdle =>
      !isLoggedIn &&
      widget.guestAssistSession == null &&
      !widget.hasConfiguredServer;

  Color _statusDotColor(KapiDesktopPalette p) {
    if (_isUnconfiguredIdle) {
      return p.textMuted;
    }
    if (serviceStopped || serviceStatus == SvcStatus.connecting) {
      return p.amber;
    }
    if (serviceStatus == SvcStatus.ready) {
      return p.green;
    }
    return p.danger;
  }

  String _sidebarStatusLabel() {
    if (_isUnconfiguredIdle) {
      return _isZhUi ? '未登录（未连接）' : 'Not signed in';
    }
    if (serviceStopped) return kapiTranslate('Service is not running');
    if (serviceStatus == SvcStatus.connecting) {
      return kapiTranslate('connecting_status');
    }
    if (serviceStatus == SvcStatus.ready) {
      return _isZhUi ? '就绪' : kapiTranslate('Ready');
    }
    return kapiTranslate('not_ready_status');
  }

  bool get _hasMissingScreenRecording =>
      !isOutgoingOnly &&
      systemPermissions.any((item) => item.id == 'screen' && !item.granted);

  bool get _hasMissingAccessibility =>
      !isOutgoingOnly &&
      systemPermissions.any((item) => item.id == 'acc' && !item.granted);

  bool get _hasLegacyOrBrokenDaemon =>
      !isOutgoingOnly && !serviceStopped && legacyDaemonState.isLegacyOrBroken;

  Color _headerBadgeColor(KapiDesktopPalette p) {
    if (_isUnconfiguredIdle) {
      return p.textMuted;
    }
    if (!serviceStopped && serviceStatus == SvcStatus.ready) {
      if (_hasLegacyOrBrokenDaemon) {
        return legacyDaemonState == KapiMacDaemonState.brokenOrTrashedTarget
            ? p.danger
            : p.amber;
      }
      if (_hasMissingScreenRecording || _hasMissingAccessibility) {
        return p.amber;
      }
      return p.green;
    }
    return _statusDotColor(p);
  }

  Color _headerBadgeSoftColor(KapiDesktopPalette p) {
    if (_isUnconfiguredIdle) return p.subtle;
    final color = _headerBadgeColor(p);
    if (color == p.green) return p.greenSoft;
    if (color == p.danger) return p.dangerSoft;
    return p.amberSoft;
  }

  String _headerStatusLabel() {
    if (_isUnconfiguredIdle) {
      return _isZhUi ? '未登录（未连接）' : 'Not signed in';
    }
    if (!serviceStopped && serviceStatus == SvcStatus.ready) {
      if (_hasLegacyOrBrokenDaemon) {
        return _isZhUi ? '需切换服务' : 'Switch Service';
      }
      if (_hasMissingScreenRecording) {
        return _isZhUi ? '缺少录屏权限' : 'Screen Perm Needed';
      }
      if (_hasMissingAccessibility) {
        return _isZhUi ? '缺少辅助功能' : 'Accessibility Needed';
      }
      return _isZhUi ? '允许被控' : kapiTranslate('Ready');
    }
    return _sidebarStatusLabel();
  }

  String _displayPassword() {
    if (!showOneTimePassword || password.isEmpty || password == '-') {
      return password.isEmpty ? '-' : password;
    }
    return passwordVisible ? password : '••••••';
  }

  bool get _hasCopyablePassword =>
      showOneTimePassword && password.isNotEmpty && password != '-';

  List<KapiSystemPermissionItem> get _stripPermissions =>
      _hasLegacyOrBrokenDaemon
          ? systemPermissions
              .where((item) => item.id != 'daemon')
              .toList(growable: false)
          : systemPermissions;

  List<KapiSystemPermissionItem> get _missingStripPermissions =>
      _stripPermissions.where((item) => !item.granted).toList(growable: false);

  void _handleOpenPermissions(BuildContext context) {
    if (onOpenPermissionsDialog != null) {
      onOpenPermissionsDialog!();
      return;
    }
    final screenWidth = MediaQuery.maybeOf(context)?.size.width ?? 800;
    showDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierColor: Colors.black.withOpacity(0.32),
      builder: (dialogCtx) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: EdgeInsets.all(screenWidth < 380 ? 10 : 24),
        child: KapiPermissionsDialogContent(
          brandName: brandName,
          permissions: systemPermissions,
          needsInstallInApplications: needsInstallInApplications,
          onOpenApplicationsGuide: onOpenApplicationsGuide,
          onRevealAppInFinder: onRevealAppInFinder,
          onClose: () {
            if (dialogCtx.mounted) Navigator.of(dialogCtx).pop();
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    final missingStrip = _missingStripPermissions;
    final showLegacyDaemonStrip =
        !needsInstallInApplications && _hasLegacyOrBrokenDaemon;

    if (isIncomingOnly) {
      return ColoredBox(
        color: p.windowBg,
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 280,
            child: SingleChildScrollView(
              child: Column(
                key: contentKey,
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildHeader(p),
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (presetPasswordWarning != null)
                          presetPasswordWarning!,
                        if (updateNotice != null)
                          _buildUpdateStrip(p, updateNotice!),
                        if (needsInstallInApplications)
                          _buildInstallToApplicationsStrip(p),
                        if (showLegacyDaemonStrip)
                          _buildLegacyDaemonMigrationStrip(p),
                        if (systemError.isNotEmpty)
                          _buildAlertStrip(
                            p: p,
                            color: p.danger,
                            bg: p.dangerSoft,
                            border: p.dangerBorder,
                            label: systemError,
                          ),
                        if (missingStrip.isNotEmpty)
                          _buildCompactPermissionsStrip(context, p),
                        _buildLocalHostCard(p),
                        if (_effectiveLocalHostSessions.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          _buildLocalHostSessionsPanel(showEmptyState: false),
                        ],
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            if (serviceStopped)
                              TextButton(
                                onPressed: onStartService,
                                child: Text(
                                  kapiTranslate('Start service'),
                                  style: TextStyle(
                                      fontSize: 12, color: p.accentText),
                                ),
                              ),
                            const Spacer(),
                            if (onQuitIncomingOnly != null)
                              OutlinedButton(
                                key: const Key('kapi_home_quit_btn'),
                                onPressed: onQuitIncomingOnly,
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: p.textPrimary,
                                  side: BorderSide(color: p.borderStrong),
                                ),
                                child: Text(kapiTranslate('Quit')),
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
        ),
      );
    }

    return ColoredBox(
      color: p.windowBg,
      child: Row(
        key: contentKey,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildSidebar(p),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildHeader(p),
                Expanded(
                  child: (_activeSection == KapiDesktopNavSection.settings &&
                          !disableSettings &&
                          widget.embeddedSettingsBuilder != null)
                      ? KeyedSubtree(
                          key: const Key('kapi_embedded_settings_body'),
                          child: widget.embeddedSettingsBuilder!(
                            context,
                            _activeSettingsTab,
                          ),
                        )
                      : Padding(
                          padding: const EdgeInsets.fromLTRB(18, 14, 18, 16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (widget.guestAssistSession != null)
                                KapiGuestAssistBanner(
                                  session: widget.guestAssistSession!,
                                  onLeave: widget.onLeaveGuestAssist ?? () {},
                                  onConnectTarget: (peerId) => onConnect(
                                    peerId,
                                    const KapiConnectRequest(
                                        KapiConnectMode.remote),
                                  ),
                                ),
                              if (presetPasswordWarning != null)
                                presetPasswordWarning!,
                              if (updateNotice != null)
                                _buildUpdateStrip(p, updateNotice!),
                              if (needsInstallInApplications)
                                _buildInstallToApplicationsStrip(p),
                              if (showLegacyDaemonStrip)
                                _buildLegacyDaemonMigrationStrip(p),
                              if (systemError.isNotEmpty)
                                _buildAlertStrip(
                                  p: p,
                                  color: p.danger,
                                  bg: p.dangerSoft,
                                  border: p.dangerBorder,
                                  label: systemError,
                                ),
                              if (missingStrip.isNotEmpty)
                                _buildCompactPermissionsStrip(context, p),
                              if (_activeSection ==
                                      KapiDesktopNavSection.localHost &&
                                  !isOutgoingOnly)
                                Expanded(
                                    child: _buildLocalHostSectionView(
                                        context, p))
                              else ...[
                          if (isOutgoingOnly) ...[
                            _buildQuickConnectBar(p),
                            const SizedBox(height: 10),
                          ],
                          if (showPasswordlessQuickEntry &&
                              !sameAccountPasswordless) ...[
                            _buildPasswordlessQuickRow(p, _isZhUi),
                            const SizedBox(height: 10),
                          ],
                          Expanded(
                            key: const Key('kapi_home_primary_body'),
                            child: _focusedDeviceEntry != null
                                ? _buildFocusedDeviceDetailView(
                                    context,
                                    p,
                                    _focusedDeviceEntry!,
                                  )
                                : _buildPeersCard(p),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSidebar(KapiDesktopPalette p) {
    final isZh = _isZhUi;
    final hasDeviceLists =
        widget.myDevices.isNotEmpty || widget.sharedDevices.isNotEmpty;
    final isAllDevicesSelected =
        _activeSection == KapiDesktopNavSection.remoteControl &&
            (_userPickedAllDevices || _focusedDeviceEntry == null);

    return Container(
      width: 224,
      decoration: BoxDecoration(
        color: p.sidebarBg,
        border: Border(right: BorderSide(color: p.border)),
      ),
      padding: const EdgeInsets.fromLTRB(10, 12, 10, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 2, 4, 12),
            child: Row(
              children: [
                KapiBrandLogo(
                  brandName: brandName,
                  size: 26,
                  borderRadius: 7,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    brandName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.2,
                      color: p.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (hasDeviceLists) ...[
                    if (widget.myDevices.isNotEmpty) ...[
                      _buildSidebarSectionHeader(
                        key: const Key('kapi_sidebar_my_devices_hdr'),
                        p: p,
                        icon: Icons.devices_rounded,
                        title: isZh ? '我的设备' : 'My Devices',
                        expanded: _myDevicesExpanded,
                        onToggle: () => setState(
                            () => _myDevicesExpanded = !_myDevicesExpanded),
                      ),
                      if (_myDevicesExpanded) ...[
                        const SizedBox(height: 2),
                        for (final entry in widget.myDevices)
                          _buildSidebarDeviceRow(
                            p,
                            entry,
                            isZh,
                            tab: KapiPeerTabKind.myDevices,
                            siblingEntries: widget.myDevices,
                            onReorder: widget.onReorderMyDevices,
                          ),
                      ],
                      const SizedBox(height: 2),
                    ],
                    _SidebarNavItem(
                      key: const Key('kapi_home_nav_remote'),
                      palette: p,
                      icon: Icons.grid_view_rounded,
                      label: isZh ? '全部设备' : 'All Devices',
                      selected: isAllDevicesSelected,
                      onTap: () {
                        setState(() {
                          _activeSection = KapiDesktopNavSection.remoteControl;
                          _userPickedAllDevices = true;
                        });
                      },
                    ),
                    if (widget.sharedDevices.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      _buildSidebarSectionHeader(
                        key: const Key('kapi_sidebar_shared_devices_hdr'),
                        p: p,
                        icon: Icons.people_outline_rounded,
                        title: isZh ? '共享设备' : 'Shared Devices',
                        expanded: _sharedDevicesExpanded,
                        onToggle: () => setState(() =>
                            _sharedDevicesExpanded = !_sharedDevicesExpanded),
                      ),
                      if (_sharedDevicesExpanded) ...[
                        const SizedBox(height: 2),
                        for (final entry in widget.sharedDevices)
                          _buildSidebarDeviceRow(
                            p,
                            entry,
                            isZh,
                            tab: KapiPeerTabKind.shared,
                            siblingEntries: widget.sharedDevices,
                            onReorder: widget.onReorderSharedDevices,
                          ),
                      ],
                    ],
                  ] else
                    _SidebarNavItem(
                      key: const Key('kapi_home_nav_remote'),
                      palette: p,
                      icon: Icons.desktop_windows_rounded,
                      label: isZh ? '全部设备' : 'All Devices',
                      selected:
                          _activeSection == KapiDesktopNavSection.remoteControl,
                      onTap: () {
                        if (_activeSection !=
                            KapiDesktopNavSection.remoteControl) {
                          setState(() => _activeSection =
                              KapiDesktopNavSection.remoteControl);
                        }
                      },
                    ),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Divider(height: 1, color: p.border),
                  ),
                  if (!isOutgoingOnly) ...[
                    _SidebarNavItem(
                      key: const Key('kapi_home_nav_host'),
                      palette: p,
                      icon: Icons.support_agent_rounded,
                      label: isZh ? '临时协助（设备码）' : 'Assist by ID',
                      selected:
                          _activeSection == KapiDesktopNavSection.localHost,
                      trailingDotColor: _hasMissingScreenRecording ||
                              _hasMissingAccessibility ||
                              _hasLegacyOrBrokenDaemon ||
                              serviceStopped
                          ? _headerBadgeColor(p)
                          : _effectiveLocalHostSessions.isNotEmpty
                              ? p.green
                              : null,
                      onTap: () {
                        if (_activeSection != KapiDesktopNavSection.localHost) {
                          setState(() =>
                              _activeSection = KapiDesktopNavSection.localHost);
                        }
                      },
                    ),
                    const SizedBox(height: 2),
                  ],
                  if (!disableSettings) ...[
                    _SidebarNavItem(
                      key: const Key('kapi_home_sidebar_settings_btn'),
                      palette: p,
                      icon: Icons.settings_outlined,
                      label: isZh ? '设置' : kapiTranslate('Settings'),
                      selected:
                          _activeSection == KapiDesktopNavSection.settings,
                      trailingDotColor:
                          _showPasswordlessAmberDot ? p.amber : null,
                      onTap: () {
                        if (widget.embeddedSettingsBuilder != null) {
                          openEmbeddedSettings(_activeSettingsTab);
                        } else {
                          onOpenSettings();
                        }
                      },
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (!disableAccount) ...[
            const SizedBox(height: 8),
            _buildSidebarAccountSlot(p, isZh),
          ],
          if (widget.currentVersion.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            _buildSidebarVersionBar(p, isZh),
          ],
        ],
      ),
    );
  }

  Widget _buildSidebarVersionBar(KapiDesktopPalette p, bool isZh) {
    final fullVer = widget.currentVersion.trim();
    final hasUpdate = widget.hasAppUpdate;
    return Material(
      color: hasUpdate ? p.accentSoft : Colors.transparent,
      borderRadius: BorderRadius.circular(7),
      child: InkWell(
        key: const Key('kapi_sidebar_version_bar'),
        borderRadius: BorderRadius.circular(7),
        onTap: widget.onOpenAboutUpdate,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'v$fullVer',
                  key: const Key('kapi_sidebar_version_text'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: hasUpdate ? FontWeight.w600 : FontWeight.w500,
                    color: hasUpdate ? p.accentText : p.textMuted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              const SizedBox(width: 6),
              if (hasUpdate)
                Container(
                  key: const Key('kapi_sidebar_version_update_pill'),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6.5, vertical: 1.5),
                  decoration: BoxDecoration(
                    color: p.accent,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    isZh ? '有新版本' : 'Update',
                    style: const TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                )
              else
                Text(
                  isZh ? '检查更新' : 'Updates',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: p.textSecondary,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSidebarSectionHeader({
    required Key key,
    required KapiDesktopPalette p,
    required IconData icon,
    required String title,
    required bool expanded,
    required VoidCallback onToggle,
  }) {
    return InkWell(
      key: key,
      borderRadius: BorderRadius.circular(7),
      onTap: onToggle,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          children: [
            SizedBox(
              width: 18,
              height: 18,
              child: Center(
                child: Icon(icon, size: 15.5, color: p.textSecondary),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: p.textSecondary,
                ),
              ),
            ),
            Icon(
              expanded
                  ? Icons.keyboard_arrow_up_rounded
                  : Icons.keyboard_arrow_down_rounded,
              size: 16,
              color: p.textMuted,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSidebarDeviceRow(
    KapiDesktopPalette p,
    KapiPeerEntry entry,
    bool isZh, {
    required KapiPeerTabKind tab,
    required List<KapiPeerEntry> siblingEntries,
    void Function(String draggedPeerId, String targetPeerId)? onReorder,
  }) {
    final cleanId = trimID(entry.peer.id);
    final selected = _activeSection == KapiDesktopNavSection.remoteControl &&
        !_userPickedAllDevices &&
        _selectedPeerId == cleanId;
    final sessions = _sessionsFor(entry.peer.id);
    final count = sessions.length;
    final anyPrivacy = sessions.any((s) => s.privacyActive);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final onlineColor =
        isDark ? const Color(0xFF22C55E) : const Color(0xFF16A34A);
    final canDrag = onReorder != null &&
        !entry.isSelf &&
        siblingEntries.where((e) => !e.isSelf).length > 1;

    Widget buildRowContent({bool isDropTarget = false}) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 2),
        child: Material(
          color: isDropTarget
              ? p.accentSoft
              : (selected ? p.accentSoft : Colors.transparent),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: isDropTarget
                ? BorderSide(color: p.accent, width: 1.5)
                : BorderSide.none,
          ),
          child: InkWell(
            key: Key('kapi_sidebar_peer_${entry.peer.id}'),
            borderRadius: BorderRadius.circular(8),
            onTap: () {
              setState(() {
                _activeSection = KapiDesktopNavSection.remoteControl;
                _userPickedAllDevices = false;
                _userSelectedPeer = true;
                _selectedPeerId = cleanId;
              });
            },
            onDoubleTap: (!entry.isSelf && widget.onConnectPeerEntry != null)
                ? () => unawaited(widget.onConnectPeerEntry!(entry))
                : null,
            child: Container(
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: entry.online
                          ? onlineColor
                          : p.textMuted.withOpacity(0.45),
                    ),
                  ),
                  const SizedBox(width: 6),
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: Center(
                      child: Icon(
                        kapiPlatformIcon(entry.peer.platform),
                        size: 15,
                        color: (entry.online || entry.isProbingOnline)
                            ? (selected ? p.accentText : p.accent)
                            : p.textMuted,
                      ),
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      entry.displayTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.w500,
                        color: (entry.online || entry.isProbingOnline)
                            ? (selected ? p.accentText : p.textPrimary)
                            : p.textMuted,
                      ),
                    ),
                  ),
                  if (entry.isSelf) ...[
                    const SizedBox(width: 5),
                    Container(
                      key: Key('kapi_sidebar_peer_self_${entry.peer.id}'),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5.5, vertical: 1.5),
                      decoration: BoxDecoration(
                        color: selected ? p.surface : p.accentSoft,
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(
                          color: p.accent.withOpacity(selected ? 0.35 : 0.22),
                        ),
                      ),
                      child: Text(
                        isZh ? '本机' : 'This',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: p.accentText,
                        ),
                      ),
                    ),
                  ],
                  if (count > 0) ...[
                    const SizedBox(width: 5),
                    Container(
                      key: Key('kapi_sidebar_peer_sessions_${entry.peer.id}'),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 1.5),
                      decoration: BoxDecoration(
                        color: p.surface,
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(
                          color: anyPrivacy
                              ? p.accent.withOpacity(0.55)
                              : p.accent.withOpacity(0.35),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            anyPrivacy
                                ? Icons.visibility_off_rounded
                                : Icons.cast_connected_rounded,
                            size: 10.5,
                            color: p.accentText,
                          ),
                          const SizedBox(width: 2.5),
                          Text(
                            '$count',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: p.accentText,
                              fontFeatures: const [
                                FontFeature.tabularFigures()
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (!canDrag) {
      return buildRowContent();
    }

    final dragData = _KapiSidebarPeerDragData(
      tab: tab,
      peerId: cleanId,
    );
    return DragTarget<_KapiSidebarPeerDragData>(
      onWillAcceptWithDetails: (details) {
        final d = details.data;
        return d.tab == tab && d.peerId != cleanId;
      },
      onAcceptWithDetails: (details) {
        onReorder(details.data.peerId, entry.peer.id);
      },
      builder: (context, candidateData, _) {
        final row = buildRowContent(isDropTarget: candidateData.isNotEmpty);
        return Draggable<_KapiSidebarPeerDragData>(
          data: dragData,
          axis: Axis.vertical,
          maxSimultaneousDrags: 1,
          feedback: Material(
            color: Colors.transparent,
            child: Opacity(
              opacity: 0.92,
              child: Container(
                width: 194,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: p.surface,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: p.accent, width: 1.5),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x33000000),
                      blurRadius: 12,
                      offset: Offset(0, 4),
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.drag_indicator_rounded,
                        size: 14, color: p.accent),
                    const SizedBox(width: 5),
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
                  ],
                ),
              ),
            ),
          ),
          childWhenDragging: Opacity(opacity: 0.4, child: row),
          child: row,
        );
      },
    );
  }

  Widget _buildSidebarAccountSlot(KapiDesktopPalette p, bool isZh) {
    if (!isLoggedIn) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(9),
              boxShadow: [
                BoxShadow(
                  color: const Color(0xFF2563EB).withOpacity(0.22),
                  blurRadius: 12,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: SizedBox(
              height: 38,
              child: ElevatedButton(
                key: const Key('kapi_home_sidebar_sso_btn'),
                onPressed: onOpenSsoLogin,
                style: ElevatedButton.styleFrom(
                  backgroundColor: p.accent,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(9),
                  ),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(Icons.verified_user_outlined, size: 14),
                    const SizedBox(width: 7),
                    Flexible(
                      child: Text(
                        isZh ? '公司 SSO 登录' : 'Company SSO',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (widget.onOpenAssistCodeDialog != null &&
              widget.guestAssistSession == null) ...[
            const SizedBox(height: 7),
            SizedBox(
              height: 34,
              child: OutlinedButton(
                key: const Key('kapi_home_sidebar_assist_code_btn'),
                onPressed: widget.onOpenAssistCodeDialog,
                style: OutlinedButton.styleFrom(
                  foregroundColor: p.textPrimary,
                  backgroundColor: p.surface,
                  side: BorderSide(color: p.borderStrong),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(9),
                  ),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.vpn_key_outlined, size: 13.5, color: p.accentText),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        isZh ? '输入外部协助码' : 'Assist Code',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      );
    }

    final displayName =
        accountDisplayName.trim().isNotEmpty ? accountDisplayName.trim() : 'SSO';
    final avatarChar = displayName.characters.first.toUpperCase();
    return Container(
      key: const Key('kapi_home_sidebar_user_card'),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.border),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      child: Row(
        children: [
          Container(
            width: 26,
            height: 26,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(7),
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFF2563EB), Color(0xFF0284C7)],
              ),
            ),
            alignment: Alignment.center,
            child: Text(
              avatarChar,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  ),
                ),
                const SizedBox(height: 1),
                Row(
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: p.green,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        isZh ? '公司 SSO' : 'Company SSO',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w500,
                          color: p.green,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (onLogout != null)
            Tooltip(
              message: isZh ? '退出登录' : kapiTranslate('Logout'),
              child: Material(
                color: p.subtle,
                borderRadius: BorderRadius.circular(6),
                child: InkWell(
                  key: const Key('kapi_home_sidebar_logout_btn'),
                  borderRadius: BorderRadius.circular(6),
                  onTap: onLogout,
                  child: Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: p.border),
                    ),
                    child: Icon(
                      Icons.logout_rounded,
                      size: 13,
                      color: p.textSecondary,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildEmbeddedSettingsTabBar(KapiDesktopPalette p, bool isZh) {
    final tabs = _embeddedSettingsTabs;
    String labelFor(SettingsTabKey tab) {
      switch (tab) {
        case SettingsTabKey.safety:
          return isZh ? '安全与免密' : 'Security';
        case SettingsTabKey.general:
          return isZh ? '通用' : 'General';
        case SettingsTabKey.display:
          return isZh ? '显示与画质' : 'Display';
        default:
          return tab.name;
      }
    }

    IconData iconFor(SettingsTabKey tab) {
      switch (tab) {
        case SettingsTabKey.safety:
          return Icons.shield_outlined;
        case SettingsTabKey.general:
          return Icons.tune_rounded;
        case SettingsTabKey.display:
          return Icons.desktop_windows_outlined;
        default:
          return Icons.settings_outlined;
      }
    }

    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: p.subtle,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: p.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final tab in tabs)
            Material(
              color: _activeSettingsTab == tab ? p.surface : Colors.transparent,
              borderRadius: BorderRadius.circular(7),
              child: InkWell(
                key: Key('kapi_settings_tab_${tab.name}'),
                borderRadius: BorderRadius.circular(7),
                onTap: () {
                  if (_activeSettingsTab != tab) {
                    setState(() => _activeSettingsTab = tab);
                  }
                },
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 15,
                        height: 15,
                        child: Center(
                          child: Icon(
                            iconFor(tab),
                            size: 14,
                            color: _activeSettingsTab == tab
                                ? p.accentText
                                : p.textSecondary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        labelFor(tab),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: _activeSettingsTab == tab
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: _activeSettingsTab == tab
                              ? p.accentText
                              : p.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildControlledCapsule(KapiDesktopPalette p, bool isZh) {
    final count = _effectiveLocalHostSessions.length;
    final label = isIncomingOnly
        ? (isZh ? '$count 台连入' : '$count active')
        : (isZh ? '正在被 $count 台设备连接' : '$count connected');
    return InkWell(
      key: const Key('kapi_home_controlled_capsule'),
      borderRadius: BorderRadius.circular(999),
      onTap: () {
        setState(() {
          if (!isIncomingOnly) {
            _activeSection = KapiDesktopNavSection.localHost;
          }
          _localHostSessionsExpanded = true;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final ctx = _localHostSessionsPanelKey.currentContext;
          if (ctx != null) {
            Scrollable.ensureVisible(
              ctx,
              duration: const Duration(milliseconds: 200),
              alignment: 0.1,
            );
          }
        });
      },
      child: Container(
        constraints: BoxConstraints(maxWidth: isIncomingOnly ? 100 : 170),
        padding: EdgeInsets.symmetric(
          horizontal: isIncomingOnly ? 6 : 10,
          vertical: 4,
        ),
        decoration: BoxDecoration(
          color: p.greenSoft,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!isIncomingOnly) ...[
              Icon(Icons.devices_rounded, size: 14, color: p.green),
              const SizedBox(width: 5),
            ],
            Flexible(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  style: TextStyle(
                    color: p.textPrimary,
                    fontSize: isIncomingOnly ? 11 : 11.5,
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

  Widget _buildHeader(KapiDesktopPalette p) {
    final isZh = _isZhUi;
    final hasControllers = _effectiveLocalHostSessions.isNotEmpty;
    final badgeColor = _headerBadgeColor(p);
    final badgeSoft = _headerBadgeSoftColor(p);
    final isSettings = _activeSection == KapiDesktopNavSection.settings &&
        !disableSettings &&
        widget.embeddedSettingsBuilder != null;
    final focused = isSettings ? null : _focusedDeviceEntry;
    final headerTitle = isSettings
        ? (isZh ? '设置' : kapiTranslate('Settings'))
        : (isIncomingOnly
            ? (isZh ? '本机' : kapiTranslate('Your Desktop'))
            : (_activeSection == KapiDesktopNavSection.localHost &&
                    !isOutgoingOnly
                ? (isZh ? '临时协助与本机被控' : 'Assist & This Device')
                : (focused != null
                    ? focused.displayTitle
                    : (isZh ? '全部设备' : 'All Devices'))));

    if (isSettings) {
      return Container(
        height: 48,
        padding: const EdgeInsets.symmetric(horizontal: 18),
        decoration: BoxDecoration(
          color: p.sidebarBg,
          border: Border(bottom: BorderSide(color: p.border)),
        ),
        child: Row(
          children: [
            Text(
              headerTitle,
              key: const Key('kapi_home_header_title'),
              style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
                color: p.textPrimary,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Align(
                alignment: Alignment.centerRight,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: _buildEmbeddedSettingsTabBar(p, isZh),
                ),
              ),
            ),
            if (hasControllers) ...[
              const SizedBox(width: 8),
              _buildControlledCapsule(p, isZh),
            ],
          ],
        ),
      );
    }

    Widget headerRow({
      required List<Widget> leading,
      required List<Widget> status,
    }) {
      if (!hasControllers) return Row(children: [...leading, ...status]);
      final indicators = Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 6,
        children: status,
      );
      final row = Row(children: [...leading, indicators]);
      if (isIncomingOnly) return row;

      return LayoutBuilder(builder: (context, constraints) {
        // Keep both status indicators together when the device and login
        // controls would otherwise squeeze them out of the window.
        final hasDeviceTag =
            focused != null && (focused.isSelf || focused.sharedAbName != null);
        final singleRowWidth = hasDeviceTag ? 660 : 580;
        if (constraints.maxWidth >= singleRowWidth) {
          return SizedBox(height: 45, child: row);
        }
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(height: 40, child: Row(children: leading)),
            Align(alignment: Alignment.centerRight, child: indicators),
            const SizedBox(height: 8),
          ],
        );
      });
    }

    return Container(
      height: hasControllers && !isIncomingOnly ? null : 46,
      padding: const EdgeInsets.symmetric(horizontal: 18),
      decoration: BoxDecoration(
        color: p.sidebarBg,
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: headerRow(
        leading: [
          if (focused != null && !isIncomingOnly) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: focused.online
                    ? const Color(0xFF0F172A)
                    : p.subtle,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 6.5,
                    height: 6.5,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: focused.online
                          ? const Color(0xFF22C55E)
                          : p.textMuted,
                    ),
                  ),
                  const SizedBox(width: 4.5),
                  Text(
                    focused.online
                        ? (isZh ? '在线' : 'Online')
                        : (focused.isProbingOnline
                            ? (isZh ? '检测中' : 'Checking')
                            : (isZh ? '离线' : 'Offline')),
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: focused.online ? Colors.white : p.textMuted,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 9),
          ],
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    headerTitle,
                    key: const Key('kapi_home_header_title'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: focused != null ? 16 : 15,
                      fontWeight: FontWeight.w700,
                      color: p.textPrimary,
                    ),
                  ),
                ),
                if (focused != null &&
                    (focused.isSelf || focused.sharedAbName != null)) ...[
                  const SizedBox(width: 7),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: p.accentSoft,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      focused.isSelf
                          ? (isZh ? '本机' : 'This Device')
                          : (isZh ? '共享' : 'Shared'),
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: p.accentText,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (widget.onRefreshDevices != null &&
              _activeSection == KapiDesktopNavSection.remoteControl &&
              !isIncomingOnly) ...[
            _KapiIconButton(
              key: const Key('kapi_home_header_refresh_btn'),
              palette: p,
              icon: Icons.refresh_rounded,
              tooltip: isZh ? '刷新设备与会话状态' : 'Refresh',
              onPressed: widget.onRefreshDevices!,
            ),
            const SizedBox(width: 8),
          ],
          if (!isLoggedIn && !disableAccount && !isIncomingOnly) ...[
            SizedBox(
              height: 28,
              child: OutlinedButton.icon(
                key: const Key('kapi_home_header_sso_btn'),
                onPressed: onOpenSsoLogin,
                style: OutlinedButton.styleFrom(
                  backgroundColor: p.accentSoft,
                  foregroundColor: p.accentText,
                  side: BorderSide(color: p.accent.withOpacity(0.28)),
                  padding: const EdgeInsets.symmetric(horizontal: 11),
                  minimumSize: const Size(0, 28),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(7),
                  ),
                ),
                icon: const Icon(Icons.login_rounded, size: 13),
                label: Text(
                  isZh ? 'SSO 登录' : 'SSO Login',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
        ],
        status: [
          if (hasControllers) _buildControlledCapsule(p, isZh),
          if (!isOutgoingOnly)
            ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: isIncomingOnly
                    ? (hasControllers ? 110 : 140)
                    : (hasControllers ? 160 : 220),
              ),
              child: InkWell(
                borderRadius: BorderRadius.circular(999),
                onTap: isIncomingOnly
                    ? null
                    : () {
                        if (!serviceStopped &&
                            serviceStatus == SvcStatus.ready &&
                            (_hasMissingScreenRecording ||
                                _hasMissingAccessibility ||
                                _hasLegacyOrBrokenDaemon)) {
                          _handleOpenPermissions(context);
                          return;
                        }
                        if (_activeSection != KapiDesktopNavSection.localHost) {
                          setState(() =>
                              _activeSection = KapiDesktopNavSection.localHost);
                        }
                      },
                child: Container(
                  key: const Key('kapi_home_header_status_badge'),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: badgeSoft,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: badgeColor,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          _headerStatusLabel(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: badgeColor,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildCompactPermissionsStrip(
    BuildContext context,
    KapiDesktopPalette p,
  ) {
    final isZh = _isZhUi;
    final summary = formatKapiMissingPermissionsSummary(
      _stripPermissions,
      isZh: isZh,
    );
    return Container(
      key: const Key('kapi_home_perm_strip'),
      height: 38,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(12, 0, 10, 0),
      decoration: BoxDecoration(
        color: p.amberSoft,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: p.amberBorder),
      ),
      child: Row(
        children: [
          Icon(Icons.warning_amber_rounded, size: 15, color: p.amber),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              summary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: p.amber,
              ),
            ),
          ),
          const SizedBox(width: 10),
          SizedBox(
            height: 25,
            child: ElevatedButton(
              key: const Key('kapi_home_open_perms_btn'),
              onPressed: () => _handleOpenPermissions(context),
              style: ElevatedButton.styleFrom(
                backgroundColor: p.accent,
                foregroundColor: Colors.white,
                elevation: 0,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                minimumSize: const Size(0, 25),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(6),
                ),
              ),
              child: Text(
                isZh ? '去授权' : kapiTranslate('Configure'),
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildUpdateStrip(KapiDesktopPalette p, KapiHomeUpdateNotice notice) {
    final actionBtn = SizedBox(
      height: 25,
      child: ElevatedButton(
        key: const Key('kapi_home_update_action_btn'),
        onPressed: notice.onAction,
        style: ElevatedButton.styleFrom(
          backgroundColor: p.accent,
          foregroundColor: Colors.white,
          elevation: 0,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          minimumSize: const Size(0, 25),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(6),
          ),
        ),
        child: Text(notice.actionLabel, style: const TextStyle(fontSize: 11.5)),
      ),
    );
    final changelogBtn =
        notice.changelogLabel != null && notice.onOpenChangelog != null
            ? TextButton(
                key: const Key('kapi_home_update_changelog_btn'),
                onPressed: notice.onOpenChangelog,
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 25),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(
                  notice.changelogLabel!,
                  style: TextStyle(fontSize: 11.5, color: p.accentText),
                ),
              )
            : null;
    final dismissBtn = InkWell(
      key: const Key('kapi_home_update_dismiss_btn'),
      borderRadius: BorderRadius.circular(6),
      onTap: notice.onDismiss,
      child: Padding(
        padding: const EdgeInsets.all(4),
        child: Icon(Icons.close_rounded, size: 14, color: p.accentText),
      ),
    );

    return Container(
      key: const Key('kapi_home_update_strip'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: p.accentSoft,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: p.accent.withOpacity(0.32)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 360) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(Icons.system_update_alt_rounded,
                        size: 15, color: p.accentText),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        notice.label,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: p.accentText,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    dismissBtn,
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    if (changelogBtn != null) changelogBtn,
                    actionBtn,
                  ],
                ),
              ],
            );
          }

          return Row(
            children: [
              Icon(Icons.system_update_alt_rounded,
                  size: 15, color: p.accentText),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  notice.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: p.accentText,
                  ),
                ),
              ),
              if (changelogBtn != null) ...[
                const SizedBox(width: 6),
                changelogBtn,
              ],
              const SizedBox(width: 6),
              actionBtn,
              const SizedBox(width: 4),
              dismissBtn,
            ],
          );
        },
      ),
    );
  }

  Widget _buildLegacyDaemonMigrationStrip(KapiDesktopPalette p) {
    final isZh = _isZhUi;
    final isBroken =
        legacyDaemonState == KapiMacDaemonState.brokenOrTrashedTarget;
    final fg = isBroken ? p.danger : p.amber;
    final bg = isBroken ? p.dangerSoft : p.amberSoft;
    final border = isBroken ? p.dangerBorder : p.amberBorder;
    final btnBg = isBroken ? p.danger : p.accent;
    final label = isBroken
        ? (isZh
            ? '旧版后台服务已失效，远控将无法传输画面'
            : 'Legacy background service is broken; remote screen will not render')
        : (isZh
            ? '后台仍在运行旧版 RustDesk 服务，请切换至当前应用'
            : 'Legacy RustDesk service is active; switch to this app');
    final btnLabel = isZh ? '一键切换服务' : 'Switch Service';
    return Container(
      key: const Key('kapi_home_legacy_daemon_strip'),
      height: 38,
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 0, 10, 0),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: border),
      ),
      child: Row(
        children: [
          Icon(
            isBroken ? Icons.error_outline_rounded : Icons.sync_problem_rounded,
            size: 15,
            color: fg,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: fg,
              ),
            ),
          ),
          if (onSwitchLegacyDaemon != null) ...[
            const SizedBox(width: 8),
            SizedBox(
              height: 25,
              child: ElevatedButton(
                key: const Key('kapi_home_switch_daemon_btn'),
                onPressed: onSwitchLegacyDaemon,
                style: ElevatedButton.styleFrom(
                  backgroundColor: btnBg,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  minimumSize: const Size(0, 25),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
                child: Text(
                  btnLabel,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildInstallToApplicationsStrip(KapiDesktopPalette p) {
    final label = _isZhUi
        ? '请先将 $brandName 拖入「应用程序」文件夹'
        : 'Move $brandName to Applications';
    final btnLabel = _isZhUi ? '打开应用程序' : 'Open Applications';
    return Container(
      key: const Key('kapi_home_install_apps_strip'),
      height: 38,
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 0, 10, 0),
      decoration: BoxDecoration(
        color: p.accentSoft,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: p.accent.withOpacity(0.32)),
      ),
      child: Row(
        children: [
          Icon(Icons.drive_file_move_outlined, size: 15, color: p.accentText),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: p.accentText,
              ),
            ),
          ),
          if (onOpenApplicationsGuide != null) ...[
            const SizedBox(width: 8),
            SizedBox(
              height: 25,
              child: ElevatedButton(
                key: const Key('kapi_home_open_apps_btn'),
                onPressed: onOpenApplicationsGuide,
                style: ElevatedButton.styleFrom(
                  backgroundColor: p.accent,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
                child: Text(btnLabel, style: const TextStyle(fontSize: 11.5)),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAlertStrip({
    required KapiDesktopPalette p,
    required Color color,
    required Color bg,
    required Color border,
    required String label,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: border),
      ),
      child: Row(
        children: [
          Icon(Icons.warning_amber_rounded, size: 15, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Compact UU-style quick connect bar at the top of the Remote Control view,
  /// replacing the bulky 2-column host + connect header so the device list gets full focus.
  Widget _buildQuickConnectBar(KapiDesktopPalette p) {
    final isZh = _isZhUi;
    return Container(
      key: const Key('kapi_home_quick_connect_bar'),
      padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: p.accentSoft,
              borderRadius: BorderRadius.circular(8),
            ),
            alignment: Alignment.center,
            child: Icon(
              Icons.cast_connected_rounded,
              size: 16,
              color: p.accent,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: _KapiRemoteIdAutocompleteField(
              palette: p,
              idController: idController,
              textEditingController: idEditingController,
              focusNode: idFocusNode,
              peers: autocompletePeers,
              loading: autocompleteLoading,
              hintText: isZh
                  ? '输入对方设备码或设备名，回车发起远程连接'
                  : kapiTranslate('Enter Remote ID'),
              onMatches: onAutocompleteMatches,
              onSubmitted: () {
                final id = idController.id.trim();
                if (id.isNotEmpty) {
                  onConnect(
                    id,
                    const KapiConnectRequest(KapiConnectMode.remote),
                  );
                }
              },
            ),
          ),
          const SizedBox(width: 10),
          SizedBox(
            height: 34,
            child: ElevatedButton.icon(
              key: const Key('kapi_home_connect_btn'),
              onPressed: () {
                final id = idController.id.trim();
                if (id.isNotEmpty) {
                  onConnect(
                    id,
                    const KapiConnectRequest(KapiConnectMode.remote),
                  );
                }
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: p.accent,
                foregroundColor: Colors.white,
                elevation: 0,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              icon: const Icon(Icons.play_arrow_rounded, size: 16),
              label: Text(
                isZh ? '远程连接' : kapiTranslate('Connect'),
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Dedicated Assist & Local Host management section (`临时协助（设备码）`),
  /// keeping ad-hoc 9-digit ID connect, local device code, password, and
  /// system permissions tucked away from the clutter-free device workspace.
  Widget _buildLocalHostSectionView(
    BuildContext context,
    KapiDesktopPalette p,
  ) {
    final isZh = _isZhUi;
    return Align(
      alignment: Alignment.topLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 660),
        child: SingleChildScrollView(
          key: const Key('kapi_home_local_host_view'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildQuickConnectBar(p),
              const SizedBox(height: 12),
              _buildLocalHostCard(p),
              const SizedBox(height: 12),
              _buildLocalHostSessionsPanel(),
              if (isLoggedIn) ...[
                const SizedBox(height: 12),
                KapiEmployeeExternalAssistCard(
                  myDevices: widget.myDevices,
                  myPeerId: _effectiveMyPeerId,
                  service: widget.assistService,
                  onConnectGuest: (peerId) => onConnect(
                    peerId,
                    const KapiConnectRequest(KapiConnectMode.remote),
                  ),
                ),
              ],
              if (systemPermissions.isNotEmpty) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.fromLTRB(16, 12, 14, 12),
                  decoration: BoxDecoration(
                    color: p.surface,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: p.border),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        _missingStripPermissions.isEmpty
                            ? Icons.verified_outlined
                            : Icons.admin_panel_settings_outlined,
                        size: 18,
                        color: _missingStripPermissions.isEmpty
                            ? p.green
                            : p.amber,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              isZh ? '本机系统权限' : 'System Permissions',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: p.textPrimary,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              _missingStripPermissions.isEmpty
                                  ? (isZh
                                      ? '录屏、辅助功能与输入监控已就绪'
                                      : 'Screen Recording & Accessibility ready')
                                  : formatKapiMissingPermissionsSummary(
                                      _stripPermissions,
                                      isZh: isZh,
                                    ),
                              style: TextStyle(
                                fontSize: 11.5,
                                color: _missingStripPermissions.isEmpty
                                    ? p.textSecondary
                                    : p.amber,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 10),
                      OutlinedButton(
                        onPressed: () => _handleOpenPermissions(context),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: p.accentText,
                          side: BorderSide(color: p.borderStrong),
                          minimumSize: const Size(0, 30),
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(7),
                          ),
                        ),
                        child: Text(
                          isZh ? '管理权限' : kapiTranslate('Configure'),
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLocalHostSessionsPanel({bool showEmptyState = true}) {
    final sessions = _effectiveLocalHostSessions;
    return KapiLocalHostSessionsPanel(
      key: _localHostSessionsPanelKey,
      sessions: sessions,
      disconnectSession:
          sessions.isEmpty || widget.disconnectLocalHostSession == null
              ? null
              : _handleDisconnectLocalHostSession,
      nowProvider: widget.localHostSessionsNowProvider,
      compact: isIncomingOnly,
      showEmptyState: showEmptyState,
      expanded: _localHostSessionsExpanded,
      onToggleExpanded: () => setState(() {
        _localHostSessionsExpanded = !_localHostSessionsExpanded;
      }),
      isZhOverride: _isZhUi,
    );
  }

  Widget _buildLocalHostCard(KapiDesktopPalette p) {
    final isZh = _isZhUi;
    final displayId = serverId.isEmpty ? '-' : serverId;

    return Container(
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              Text(
                isZh ? '本机设备' : (isMacOS ? 'This Mac' : 'This Device'),
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
              const Spacer(),
              if (!disableSettings)
                _KapiIconButton(
                  key: const Key('kapi_home_more_btn'),
                  palette: p,
                  icon: Icons.more_vert,
                  tooltip: isZh ? '安全设置' : kapiTranslate('Settings'),
                  onPressed: onOpenSafetySettings,
                ),
            ],
          ),
          const SizedBox(height: 11),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isZh ? '设备码' : kapiTranslate('ID'),
                      style: TextStyle(fontSize: 11, color: p.textMuted),
                    ),
                    const SizedBox(height: 2),
                    SelectableText(
                      displayId,
                      key: const Key('kapi_home_server_id'),
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.5,
                        color: p.textPrimary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              _KapiIconButton(
                key: const Key('kapi_home_copy_id_btn'),
                palette: p,
                icon: Icons.copy_rounded,
                tooltip: isZh ? '复制设备码' : kapiTranslate('Copy to clipboard'),
                onPressed: onCopyId,
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 9),
            child: Divider(height: 1, color: p.border),
          ),
          _buildAccessRow(p, isZh),
          if (showPasswordlessQuickEntry &&
              (!sameAccountPasswordless ||
                  (onConfigureAutoUnlock != null &&
                      !(autoUnlockEnabled && autoUnlockPasswordSet)))) ...[
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Divider(height: 1, color: p.border),
            ),
            _buildPasswordlessQuickRow(p, isZh),
          ],
        ],
      ),
    );
  }

  Widget _buildPasswordlessQuickRow(KapiDesktopPalette p, bool isZh) {
    final autoUnlockReady = autoUnlockEnabled && autoUnlockPasswordSet;
    final canQuickConfigure = onConfigureAutoUnlock != null && !autoUnlockReady;
    final String statusLabel;
    if (autoUnlockReady) {
      statusLabel = isZh ? '锁屏免密已开启' : 'Auto-unlock ready';
    } else if (onConfigureAutoUnlock != null) {
      statusLabel = sameAccountPasswordless
          ? (isZh ? '锁屏免密未开启' : 'Lock-screen unlock off')
          : (isZh ? '免密连接未开启' : 'Passwordless off');
    } else {
      statusLabel = sameAccountPasswordless
          ? (isZh ? '同账号免密已开启' : 'Passwordless enabled')
          : (isZh ? '免密连接未开启' : 'Passwordless off');
    }

    return Container(
      key: const Key('kapi_home_passwordless_row'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: autoUnlockReady ? p.greenSoft : p.accentSoft,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: autoUnlockReady
              ? p.green.withOpacity(0.28)
              : p.accent.withOpacity(0.28),
        ),
      ),
      child: Row(
        children: [
          Icon(
            autoUnlockReady
                ? Icons.lock_open_rounded
                : Icons.vpn_key_outlined,
            size: 14,
            color: autoUnlockReady ? p.green : p.accentText,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              statusLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: autoUnlockReady ? p.green : p.accentText,
              ),
            ),
          ),
          const SizedBox(width: 6),
          if (canQuickConfigure)
            SizedBox(
              height: 24,
              child: ElevatedButton(
                key: const Key('kapi_home_auto_unlock_btn'),
                onPressed: onConfigureAutoUnlock,
                style: ElevatedButton.styleFrom(
                  backgroundColor: p.accent,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(horizontal: 9),
                  minimumSize: const Size(0, 24),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
                child: Text(
                  isZh ? '一键开启' : 'Set up',
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            )
          else
            SizedBox(
              height: 24,
              child: OutlinedButton(
                key: const Key('kapi_home_passwordless_settings_btn'),
                onPressed: onOpenSafetySettings,
                style: OutlinedButton.styleFrom(
                  foregroundColor: autoUnlockReady ? p.green : p.accentText,
                  side: BorderSide(
                    color: autoUnlockReady
                        ? p.green.withOpacity(0.35)
                        : p.accent.withOpacity(0.35),
                  ),
                  backgroundColor: p.surface,
                  padding: const EdgeInsets.symmetric(horizontal: 9),
                  minimumSize: const Size(0, 24),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
                child: Text(
                  isZh ? '免密设置' : 'Manage',
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildAccessRow(KapiDesktopPalette p, bool isZh) {
    final accessMode = resolveKapiAccessModeKind(
      approveMode: approveMode,
      verificationMethod: verificationMethod,
      showOneTimePassword: showOneTimePassword,
    );

    if (accessMode == KapiAccessModeKind.manualApproval) {
      return Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isZh ? '访问方式' : 'Access',
                  style: TextStyle(fontSize: 11, color: p.textMuted),
                ),
                const SizedBox(height: 4),
                Container(
                  key: const Key('kapi_home_access_mode_badge'),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: p.accentSoft,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    isZh ? '手动批准' : 'Manual approval',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: p.accentText,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (!disableSettings)
            _KapiIconButton(
              key: const Key('kapi_home_edit_pwd_btn'),
              palette: p,
              icon: Icons.edit_outlined,
              tooltip: isZh ? '安全设置' : kapiTranslate('Security'),
              onPressed: onOpenSafetySettings,
            ),
        ],
      );
    }

    if (accessMode == KapiAccessModeKind.permanentOnly) {
      return Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isZh ? '固定密码' : kapiTranslate('Permanent Password'),
                  style: TextStyle(fontSize: 11, color: p.textMuted),
                ),
                const SizedBox(height: 4),
                Container(
                  key: const Key('kapi_home_permanent_pwd_badge'),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: permanentPasswordSet ? p.greenSoft : p.amberSoft,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    permanentPasswordSet
                        ? (isZh ? '已设置' : 'Configured')
                        : (isZh ? '未设置' : 'Not set'),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: permanentPasswordSet ? p.green : p.amber,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (!disableSettings)
            _KapiIconButton(
              key: const Key('kapi_home_edit_pwd_btn'),
              palette: p,
              icon: Icons.edit_outlined,
              tooltip: isZh ? '修改密码' : kapiTranslate('Change Password'),
              onPressed: onOpenSafetySettings,
            ),
        ],
      );
    }

    final showPermanentPill =
        accessMode == KapiAccessModeKind.both && permanentPasswordSet;

    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      isZh ? '一次性密码' : kapiTranslate('One-time Password'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: p.textMuted),
                    ),
                  ),
                  if (showPermanentPill) ...[
                    const SizedBox(width: 6),
                    Container(
                      key: const Key('kapi_home_both_permanent_badge'),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 1),
                      decoration: BoxDecoration(
                        color: p.greenSoft,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        isZh ? '固定密码已设置' : 'Permanent set',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: p.green,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 2),
              GestureDetector(
                onDoubleTap: _hasCopyablePassword ? onCopyPassword : null,
                child: SelectableText(
                  _displayPassword(),
                  key: const Key('kapi_home_password_value'),
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.9,
                    color: p.textPrimary,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (_hasCopyablePassword) ...[
          _KapiIconButton(
            key: const Key('kapi_home_copy_pwd_btn'),
            palette: p,
            icon: Icons.copy_rounded,
            tooltip: kapiTranslate('Copy to clipboard'),
            onPressed: onCopyPassword,
          ),
          const SizedBox(width: 5),
        ],
        if (showOneTimePassword) ...[
          _KapiIconButton(
            key: const Key('kapi_home_toggle_pwd_btn'),
            palette: p,
            icon: passwordVisible
                ? Icons.visibility_off_outlined
                : Icons.visibility_outlined,
            tooltip: isZh ? '显示/隐藏' : kapiTranslate('Password'),
            onPressed: onTogglePasswordVisible,
          ),
          const SizedBox(width: 5),
          _KapiIconButton(
            key: const Key('kapi_home_refresh_pwd_btn'),
            palette: p,
            icon: Icons.refresh_rounded,
            tooltip: isZh ? '刷新密码' : kapiTranslate('Refresh Password'),
            onPressed: onRefreshPassword,
          ),
        ],
        if (!disableSettings) ...[
          const SizedBox(width: 5),
          _KapiIconButton(
            key: const Key('kapi_home_edit_pwd_btn'),
            palette: p,
            icon: Icons.edit_outlined,
            tooltip: isZh ? '修改密码' : kapiTranslate('Change Password'),
            onPressed: onOpenSafetySettings,
          ),
        ],
      ],
    );
  }

  Widget _buildFocusedDeviceDetailView(
    BuildContext context,
    KapiDesktopPalette p,
    KapiPeerEntry entry,
  ) {
    final isZh = _isZhUi;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final sessions = _sessionsFor(entry.peer.id);
    final sessionCount = sessions.length;
    final anyPrivacy = sessions.any((s) => s.privacyActive);
    final hasLocalSession =
        sessions.any((s) => s.isControlledByLocalPeer(_effectiveMyPeerId));
    final isLocalOnlyControlled = sessionCount == 1 && hasLocalSession;
    final thumbMeta = widget.thumbnailForPeer?.call(entry.peer.id);
    final canDisconnectAll =
        entry.sharedAbName == null && widget.onDisconnectPeerSession != null;

    final String bannerSummary;
    if (sessionCount == 1 && isLocalOnlyControlled) {
      bannerSummary =
          isZh ? '本机正在控制此电脑' : 'This device is controlling this host';
    } else if (sessionCount == 1) {
      final who = sessions.first.sessionRowTitle(
        isZh: isZh,
        myPeerId: _effectiveMyPeerId,
      );
      bannerSummary =
          isZh ? '$who 正在控制此电脑' : '$who is controlling this host';
    } else {
      bannerSummary = isZh
          ? '当前共有 $sessionCount 台设备正在接入'
          : '$sessionCount devices currently connected';
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          key: const Key('kapi_detail_workspace'),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: constraints.maxHeight,
              maxWidth: 820,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (sessions.isNotEmpty) ...[
                  Container(
                    key: const Key('kapi_detail_active_sessions_banner'),
                    margin: const EdgeInsets.only(bottom: 12),
                    decoration: BoxDecoration(
                      color: isDark
                          ? const Color(0xFF1E3A8A).withOpacity(0.24)
                          : const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(11),
                      border: Border.all(
                        color: p.accent.withOpacity(isDark ? 0.45 : 0.28),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(13, 9, 10, 9),
                          child: Row(
                            children: [
                              Icon(
                                anyPrivacy
                                    ? Icons.visibility_off_rounded
                                    : Icons.cast_connected_rounded,
                                size: 16,
                                color: p.accentText,
                              ),
                              const SizedBox(width: 7),
                              Text(
                                anyPrivacy
                                    ? (isZh ? '隐私防窥中' : 'Privacy Active')
                                    : (isZh ? '被控中' : 'Controlled'),
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: p.accentText,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  bannerSummary,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: p.textSecondary,
                                  ),
                                ),
                              ),
                              if (canDisconnectAll) ...[
                                const SizedBox(width: 8),
                                SizedBox(
                                  height: 27,
                                  child: OutlinedButton(
                                    key: const Key(
                                        'kapi_detail_disconnect_all_btn'),
                                    onPressed: () {
                                      unawaited(
                                        widget.onDisconnectPeerSession!(
                                          entry.peer.id,
                                          all: true,
                                        ),
                                      );
                                    },
                                    style: OutlinedButton.styleFrom(
                                      foregroundColor: p.textPrimary,
                                      backgroundColor: p.surface,
                                      side: BorderSide(color: p.borderStrong),
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 10),
                                      minimumSize: const Size(0, 27),
                                      tapTargetSize:
                                          MaterialTapTargetSize.shrinkWrap,
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(7),
                                      ),
                                    ),
                                    child: Text(
                                      isZh ? '断开所有远控' : 'Disconnect all',
                                      style: const TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                              const SizedBox(width: 4),
                              InkWell(
                                key: const Key(
                                    'kapi_detail_toggle_sessions_btn'),
                                borderRadius: BorderRadius.circular(6),
                                onTap: () => setState(() =>
                                    _sessionsBannerExpanded =
                                        !_sessionsBannerExpanded),
                                child: Padding(
                                  padding: const EdgeInsets.all(4),
                                  child: Icon(
                                    _sessionsBannerExpanded
                                        ? Icons.keyboard_arrow_up_rounded
                                        : Icons.keyboard_arrow_down_rounded,
                                    size: 18,
                                    color: p.accentText,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (_sessionsBannerExpanded) ...[
                          Divider(
                            height: 1,
                            color: p.accent.withOpacity(isDark ? 0.30 : 0.16),
                          ),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(13, 6, 10, 8),
                            child: Column(
                              children: [
                                for (var i = 0; i < sessions.length; i++) ...[
                                  if (i > 0)
                                    Divider(
                                      height: 10,
                                      color: p.accent
                                          .withOpacity(isDark ? 0.22 : 0.12),
                                    ),
                                  _buildActiveSessionDetailRow(
                                    p: p,
                                    peerId: entry.peer.id,
                                    session: sessions[i],
                                    index: i,
                                    isZh: isZh,
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                // Hero wallpaper / live thumbnail preview stage
                ClipRRect(
                  key: const Key('kapi_detail_hero_stage'),
                  borderRadius: BorderRadius.circular(14),
                  child: Container(
                    height: 300,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: p.border),
                    ),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        KapiPeerThumbnailPreview(
                          platform: entry.peer.platform,
                          meta: thumbMeta,
                          online: entry.online || entry.isProbingOnline,
                          isDark: isDark,
                          compact: false,
                          showCenterEmblem: false,
                        ),
                        const DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                Color(0x400F172A),
                                Color(0x880F172A),
                              ],
                            ),
                          ),
                        ),
                        Center(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 20),
                            child: _buildHeroStageCenterContent(
                              p: p,
                              entry: entry,
                              sessions: sessions,
                              isLocalOnlyControlled: isLocalOnlyControlled,
                              anyPrivacy: anyPrivacy,
                              isZh: isZh,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                // UU-style 4-action bottom strip
                _buildDetailActionStrip(p, entry, sessions, isZh),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildActiveSessionDetailRow({
    required KapiDesktopPalette p,
    required String peerId,
    required KapiActiveSessionInfo session,
    required int index,
    required bool isZh,
  }) {
    final canDisconnectOne =
        session.connId.isNotEmpty && widget.onDisconnectPeerSession != null;
    final rowKey = session.connId.isNotEmpty ? session.connId : '$index';
    return Row(
      key: Key('kapi_detail_session_row_$rowKey'),
      children: [
        Icon(
          kapiPlatformIcon(session.controllerPlatform),
          size: 14,
          color: p.accentText,
        ),
        const SizedBox(width: 7),
        Expanded(
          child: Row(
            children: [
              Flexible(
                child: Text(
                  session.sessionRowTitle(
                    isZh: isZh,
                    myPeerId: _effectiveMyPeerId,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  ),
                ),
              ),
              if (session.privacyActive) ...[
                const SizedBox(width: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                  decoration: BoxDecoration(
                    color: p.accent.withOpacity(0.14),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    isZh ? '隐私防窥' : 'Privacy',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: p.accentText,
                    ),
                  ),
                ),
              ],
              if (session.viewOnly) ...[
                const SizedBox(width: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                  decoration: BoxDecoration(
                    color: p.subtle,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: p.border),
                  ),
                  child: Text(
                    isZh ? '仅观看' : 'View only',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: p.textSecondary,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        if (canDisconnectOne) ...[
          const SizedBox(width: 8),
          SizedBox(
            height: 24,
            child: OutlinedButton(
              key: Key('kapi_detail_disconnect_one_${session.connId}'),
              onPressed: () {
                unawaited(
                  widget.onDisconnectPeerSession!(
                    peerId,
                    connId: session.connId,
                    all: false,
                  ),
                );
              },
              style: OutlinedButton.styleFrom(
                foregroundColor: p.danger,
                backgroundColor: p.surface,
                side: BorderSide(color: p.danger.withOpacity(0.35)),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 24),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(6),
                ),
              ),
              child: Text(
                isZh ? '断开' : 'Disconnect',
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildHeroStageCenterContent({
    required KapiDesktopPalette p,
    required KapiPeerEntry entry,
    required List<KapiActiveSessionInfo> sessions,
    required bool isLocalOnlyControlled,
    required bool anyPrivacy,
    required bool isZh,
  }) {
    if (entry.isSelf) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            kapiPlatformIcon(entry.peer.platform),
            size: 38,
            color: Colors.white.withOpacity(0.9),
          ),
          const SizedBox(height: 10),
          Text(
            isZh ? '当前本机设备' : 'This Computer',
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: 14),
          if (!isOutgoingOnly)
            ElevatedButton.icon(
              key: const Key('kapi_detail_open_local_host_btn'),
              onPressed: () =>
                  setState(() => _activeSection = KapiDesktopNavSection.localHost),
              style: ElevatedButton.styleFrom(
                backgroundColor: p.accent,
                foregroundColor: Colors.white,
                elevation: 0,
                padding:
                    const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(9),
                ),
              ),
              icon: const Icon(Icons.qr_code_2_rounded, size: 16),
              label: Text(
                isZh ? '查看临时协助与本机被控' : 'View Assist & Host Info',
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
      );
    }

    if (!entry.online && entry.onlineStatusKnown) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.cloud_off_rounded,
            size: 36,
            color: Colors.white.withOpacity(0.65),
          ),
          const SizedBox(height: 10),
          Text(
            isZh ? '设备当前离线' : 'Device Offline',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: Colors.white.withOpacity(0.86),
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            key: const Key('kapi_detail_primary_connect_btn'),
            onPressed: widget.onConnectPeerEntry != null
                ? () => unawaited(
                      widget.onConnectPeerEntry!(entry, promptIfBusy: false),
                    )
                : null,
            style: OutlinedButton.styleFrom(
              foregroundColor: Colors.white,
              side: BorderSide(color: Colors.white.withOpacity(0.45)),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
            child: Text(
              isZh ? '尝试连接' : 'Try Connect',
              style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      );
    }

    final hasLocalSession =
        sessions.any((s) => s.isControlledByLocalPeer(_effectiveMyPeerId));
    final canJoinOccupiedPeer = canShowKapiMultiSessionChooser(
      activeSessions: sessions,
      myPeerId: _effectiveMyPeerId,
      isSharedPeer: entry.sharedAbName != null,
      ownedByMe: entry.peer.ownedByMe,
    );

    if (isLocalOnlyControlled || hasLocalSession) {
      final otherCount = sessions
          .where((s) => !s.isControlledByLocalPeer(_effectiveMyPeerId))
          .length;
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.cast_connected_rounded,
            size: 40,
            color: Colors.white.withOpacity(0.92),
          ),
          const SizedBox(height: 10),
          Text(
            otherCount > 0
                ? (isZh
                    ? '本机与其他 $otherCount 台设备正在接入'
                    : 'Connected alongside $otherCount other device(s)')
                : (isZh ? '已建立远程连接' : 'Remote Session Connected'),
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: 14),
          ElevatedButton.icon(
            key: const Key('kapi_detail_primary_connect_btn'),
            onPressed: widget.onConnectPeerEntry != null
                ? () => unawaited(
                      widget.onConnectPeerEntry!(entry, promptIfBusy: false),
                    )
                : null,
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF2563EB),
              foregroundColor: Colors.white,
              elevation: 0,
              padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(9),
              ),
            ),
            icon: const Icon(Icons.open_in_new_rounded, size: 16),
            label: Text(
              isZh ? '显示远控窗口' : 'Show Remote Window',
              style: const TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      );
    }

    if (sessions.isNotEmpty && !canJoinOccupiedPeer) {
      final blocking = sessions.firstWhere(
        (s) => !s.isSelfAccount,
        orElse: () => sessions.first,
      );
      final who = blocking.sessionRowTitle(
        isZh: isZh,
        myPeerId: _effectiveMyPeerId,
      );
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.person_outline_rounded,
            size: 36,
            color: Colors.white.withOpacity(0.9),
          ),
          const SizedBox(height: 9),
          Text(
            isZh
                ? '$who 正在控制此电脑，请稍后再试'
                : '$who is currently controlling this device',
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
        ],
      );
    }

    if (sessions.isNotEmpty) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            anyPrivacy ? Icons.visibility_off_rounded : Icons.devices_rounded,
            size: 36,
            color: Colors.white.withOpacity(0.92),
          ),
          const SizedBox(height: 9),
          Text(
            isZh
                ? '当前已有 ${sessions.length} 台设备正在接入${anyPrivacy ? '（隐私防窥中）' : ''}'
                : '${sessions.length} device(s) connected${anyPrivacy ? ' (Privacy Active)' : ''}',
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: 14),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 10,
            runSpacing: 8,
            children: [
              ElevatedButton.icon(
                key: const Key('kapi_detail_force_takeover_btn'),
                onPressed: widget.onConnectPeerEntry != null
                    ? () => unawaited(
                          widget.onConnectPeerEntry!(
                            entry,
                            joinMode: KapiJoinMode.takeover,
                            forceTakeover: true,
                            promptIfBusy: false,
                          ),
                        )
                    : null,
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF2563EB),
                  foregroundColor: Colors.white,
                  elevation: 0,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(9),
                  ),
                ),
                icon: const Icon(Icons.bolt_rounded, size: 16),
                label: Text(
                  isZh ? '强制接管控制' : 'Force Take Over',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              OutlinedButton.icon(
                key: const Key('kapi_detail_co_connect_btn'),
                onPressed: widget.onConnectPeerEntry != null
                    ? () => unawaited(
                          widget.onConnectPeerEntry!(
                            entry,
                            joinMode: KapiJoinMode.coConnect,
                            promptIfBusy: false,
                          ),
                        )
                    : null,
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white,
                  backgroundColor: Colors.white.withOpacity(0.14),
                  side: BorderSide(color: Colors.white.withOpacity(0.55)),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(9),
                  ),
                ),
                icon: const Icon(Icons.group_add_rounded, size: 16),
                label: Text(
                  isZh ? '多设备同时接入' : 'Connect Alongside',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          TextButton.icon(
            key: const Key('kapi_detail_view_only_btn'),
            onPressed: widget.onConnectPeerEntry != null
                ? () => unawaited(
                      widget.onConnectPeerEntry!(
                        entry,
                        joinMode: KapiJoinMode.viewOnly,
                        promptIfBusy: false,
                      ),
                    )
                : null,
            style: TextButton.styleFrom(
              foregroundColor: Colors.white.withOpacity(0.86),
            ),
            icon: const Icon(Icons.visibility_outlined, size: 15),
            label: Text(
              isZh ? '仅观看模式加入' : 'Join View-Only',
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
            ),
          ),
        ],
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          kapiPlatformIcon(entry.peer.platform),
          size: 38,
          color: Colors.white.withOpacity(0.9),
        ),
        const SizedBox(height: 8),
        Text(
          '${kapiFriendlyPlatformLabel(entry.peer.platform, isZh: isZh)} · ${isZh ? '在线可连接' : 'Ready'}',
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w500,
            color: Colors.white.withOpacity(0.86),
          ),
        ),
        const SizedBox(height: 14),
        ElevatedButton.icon(
          key: const Key('kapi_detail_primary_connect_btn'),
          onPressed: widget.onConnectPeerEntry != null
              ? () => unawaited(
                    widget.onConnectPeerEntry!(entry, promptIfBusy: false),
                  )
              : null,
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF2563EB),
            foregroundColor: Colors.white,
            elevation: 0,
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(9),
            ),
          ),
          icon: const Icon(Icons.play_arrow_rounded, size: 18),
          label: Text(
            isZh ? '立即远控' : 'Remote Control',
            style: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDetailActionStrip(
    KapiDesktopPalette p,
    KapiPeerEntry entry,
    List<KapiActiveSessionInfo> sessions,
    bool isZh,
  ) {
    Widget actionBtn({
      required Key key,
      required IconData icon,
      required String label,
      required VoidCallback? onTap,
      String? disabledTooltip,
    }) {
      final enabled = onTap != null;
      final btn = InkWell(
        key: key,
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 6),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 16,
                color: enabled
                    ? p.textSecondary
                    : p.textMuted.withOpacity(0.45),
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: enabled
                        ? p.textPrimary
                        : p.textMuted.withOpacity(0.5),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
      return Expanded(
        child: !enabled && disabledTooltip != null
            ? Tooltip(message: disabledTooltip, child: btn)
            : btn,
      );
    }

    final selfDisabledTip = isZh ? '当前为本机设备' : 'Unavailable for this device';
    final detailActionItems = <PopupMenuEntry<KapiPeerCardAction>>[
      if (entry.canRename)
        PopupMenuItem(
          value: KapiPeerCardAction.rename,
          height: 32,
          child: Text(
            isZh ? '重命名设备' : 'Rename',
            style: TextStyle(fontSize: 12.5, color: p.textPrimary),
          ),
        ),
      if (entry.hasSavedPassword)
        PopupMenuItem(
          value: KapiPeerCardAction.forgetPassword,
          height: 32,
          child: Text(
            isZh ? '忘记密码' : 'Forget Password',
            style: TextStyle(fontSize: 12.5, color: p.textPrimary),
          ),
        ),
      if (entry.canUnbind)
        PopupMenuItem(
          value: KapiPeerCardAction.unbindDevice,
          height: 32,
          child: Text(
            isZh ? '解绑设备' : 'Unbind Device',
            style: TextStyle(fontSize: 12.5, color: p.danger),
          ),
        ),
      if (entry.canRemove)
        PopupMenuItem(
          value: KapiPeerCardAction.remove,
          height: 32,
          child: Text(
            isZh ? '移除记录' : 'Remove',
            style: TextStyle(fontSize: 12.5, color: p.danger),
          ),
        ),
    ];
    final moreItems = <PopupMenuEntry<KapiPeerCardAction>>[
      ...buildKapiDesktopPeerIdMenuHeaderEntries(
        p,
        entry.peer.id,
        hasFollowingItems: detailActionItems.isNotEmpty,
        key: const Key('kapi_detail_menu_item_copyId'),
      ),
      ...detailActionItems,
    ];

    return Container(
      key: const Key('kapi_detail_action_strip'),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: [
          actionBtn(
            key: const Key('kapi_detail_action_file'),
            icon: Icons.folder_outlined,
            label: isZh ? '文件传输' : 'File Transfer',
            disabledTooltip: entry.isSelf ? selfDisabledTip : null,
            onTap: (!entry.isSelf && widget.onConnectPeerEntry != null)
                ? () => unawaited(
                      widget.onConnectPeerEntry!(
                        entry,
                        isFileTransfer: true,
                        promptIfBusy: false,
                      ),
                    )
                : null,
          ),
          Container(width: 1, height: 22, color: p.border),
          actionBtn(
            key: const Key('kapi_detail_action_view_only'),
            icon: Icons.visibility_outlined,
            label: isZh ? '观看模式' : 'View Mode',
            disabledTooltip: entry.isSelf ? selfDisabledTip : null,
            onTap: (!entry.isSelf && widget.onConnectPeerEntry != null)
                ? () => unawaited(
                      widget.onConnectPeerEntry!(
                        entry,
                        joinMode: KapiJoinMode.viewOnly,
                        promptIfBusy: false,
                      ),
                    )
                : null,
          ),
          if (entry.canShare) ...[
            Container(width: 1, height: 22, color: p.border),
            actionBtn(
              key: const Key('kapi_detail_action_share'),
              icon: Icons.share_outlined,
              label: isZh ? '共享管理' : 'Share',
              onTap: widget.onPeerEntryAction != null
                  ? () => unawaited(
                        widget.onPeerEntryAction!(
                          entry,
                          KapiPeerCardAction.shareDevice,
                        ),
                      )
                  : null,
            ),
          ],
          if (moreItems.isNotEmpty) ...[
            Container(width: 1, height: 22, color: p.border),
            Expanded(
              child: PopupMenuButton<KapiPeerCardAction>(
                key: const Key('kapi_detail_action_more'),
                tooltip: isZh ? '更多功能' : 'More',
                color: p.surface,
                surfaceTintColor: Colors.transparent,
                elevation: 6,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: p.border),
                ),
                onSelected: (action) {
                  if (widget.onPeerEntryAction != null) {
                    unawaited(widget.onPeerEntryAction!(entry, action));
                  } else if (action == KapiPeerCardAction.copyId) {
                    final cleaned = trimID(entry.peer.id);
                    final toCopy =
                        cleaned.isNotEmpty ? cleaned : entry.peer.id.trim();
                    if (toCopy.isNotEmpty) {
                      unawaited(Clipboard.setData(ClipboardData(text: toCopy)));
                      showToast(isZh ? '已复制设备 ID' : 'Device ID copied');
                    }
                  }
                },
                itemBuilder: (_) => moreItems,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(vertical: 11, horizontal: 6),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.more_horiz_rounded,
                          size: 16, color: p.textSecondary),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          isZh ? '更多功能' : 'More',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                            color: p.textPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildGuestAssistWorkspaceCard(
    KapiDesktopPalette p,
    KapiGuestAssistSession session,
  ) {
    final isZh = _isZhUi;
    if (session.isGuestToEmployee) {
      final targetTitle = session.targetDeviceName.isNotEmpty
          ? session.targetDeviceName
          : (session.targetPeerId.isNotEmpty
              ? formatID(session.targetPeerId)
              : (isZh ? '员工设备' : 'Employee Device'));
      return Container(
        key: const Key('kapi_guest_assist_workspace_card'),
        decoration: BoxDecoration(
          color: p.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: p.border),
        ),
        padding: const EdgeInsets.all(24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: p.accentSoft,
                    borderRadius: BorderRadius.circular(13),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    Icons.desktop_windows_rounded,
                    size: 24,
                    color: p.accentText,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  isZh ? '已授权连接员工设备' : 'Authorized to Connect',
                  style: TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                    color: p.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  isZh
                      ? '${session.creatorLabel} 已临时授权本机连接以下设备，退出或到期后将自动断开并清理临时配置。'
                      : '${session.creatorLabel} authorized temporary access to the device below.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: p.textSecondary,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 14),
                Container(
                  width: double.infinity,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  decoration: BoxDecoration(
                    color: p.subtle,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: p.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        targetTitle,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                      if (session.targetPeerId.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          '${isZh ? '设备码' : 'Device ID'}: ${formatID(session.targetPeerId)}',
                          style: TextStyle(
                            fontSize: 12,
                            color: p.textSecondary,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    if (session.targetPeerId.isNotEmpty)
                      SizedBox(
                        height: 36,
                        child: ElevatedButton.icon(
                          key: const Key('kapi_guest_workspace_connect_btn'),
                          onPressed: () => onConnect(
                            session.targetPeerId,
                            const KapiConnectRequest(KapiConnectMode.remote),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: p.accent,
                            foregroundColor: Colors.white,
                            elevation: 0,
                            padding:
                                const EdgeInsets.symmetric(horizontal: 16),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          icon: const Icon(Icons.play_arrow_rounded, size: 16),
                          label: Text(
                            isZh ? '一键连接员工设备' : 'Connect to Employee Device',
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                    if (widget.onLeaveGuestAssist != null)
                      SizedBox(
                        height: 36,
                        child: OutlinedButton(
                          key: const Key('kapi_guest_workspace_leave_btn'),
                          onPressed: widget.onLeaveGuestAssist,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: p.danger,
                            backgroundColor: p.surface,
                            side: BorderSide(color: p.dangerBorder),
                            padding:
                                const EdgeInsets.symmetric(horizontal: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          child: Text(
                            isZh ? '退出协助' : 'Leave Assist',
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    return SingleChildScrollView(
      key: const Key('kapi_guest_assist_workspace_card'),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 660),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              key: const Key('kapi_guest_workspace_waiting_card'),
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
              decoration: BoxDecoration(
                color: p.surface,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: p.border),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: p.greenSoft,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      Icons.check_circle_outline_rounded,
                      size: 20,
                      color: p.green,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isZh
                              ? '已就绪，等待 ${session.creatorLabel} 连接本机'
                              : 'Ready · Waiting for ${session.creatorLabel} to connect',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: p.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          isZh
                              ? '请保持本应用开启；员工将直接向本机发起协助，下方可查看本机设备码与临时访问密码。'
                              : 'Keep this window open. Your device ID and temporary access password are shown below.',
                          style: TextStyle(
                            fontSize: 12,
                            color: p.textSecondary,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            _buildLocalHostCard(p),
            if (_effectiveLocalHostSessions.isNotEmpty) ...[
              const SizedBox(height: 12),
              _buildLocalHostSessionsPanel(showEmptyState: false),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPeersCard(KapiDesktopPalette p) {
    if (_isUnconfiguredIdle) {
      final isZh = _isZhUi;
      return Container(
        key: const Key('kapi_home_unconfigured_card'),
        decoration: BoxDecoration(
          color: p.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: p.border),
        ),
        padding: const EdgeInsets.all(24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                KapiBrandLogo(
                  brandName: brandName,
                  size: 48,
                  borderRadius: 13,
                  showShadow: true,
                ),
                const SizedBox(height: 12),
                Text(
                  isZh ? '尚未登录或加入协助' : 'Sign in or join external assist',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: p.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  isZh
                      ? '内部员工请使用公司 SSO 登录；外部协助对象请输入员工提供的 8 位临时协助码。'
                      : 'Sign in with Company SSO, or enter an 8-char external assist code.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: p.textSecondary,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 18),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    if (onOpenSsoLogin != null)
                      SizedBox(
                        height: 36,
                        child: ElevatedButton.icon(
                          key: const Key('kapi_home_unconfigured_sso_btn'),
                          onPressed: onOpenSsoLogin,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: p.accent,
                            foregroundColor: Colors.white,
                            elevation: 0,
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          icon: const Icon(Icons.verified_user_outlined,
                              size: 15),
                          label: Text(
                            isZh ? '公司 SSO 登录' : 'Company SSO',
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                    if (widget.onOpenAssistCodeDialog != null)
                      SizedBox(
                        height: 36,
                        child: OutlinedButton.icon(
                          key: const Key('kapi_home_unconfigured_assist_btn'),
                          onPressed: widget.onOpenAssistCodeDialog,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: p.textPrimary,
                            backgroundColor: p.subtle,
                            side: BorderSide(color: p.borderStrong),
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          icon: Icon(Icons.vpn_key_outlined,
                              size: 15, color: p.accentText),
                          label: Text(
                            isZh ? '输入外部协助码' : 'Enter Assist Code',
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }
    if (!isLoggedIn && widget.guestAssistSession != null) {
      return _buildGuestAssistWorkspaceCard(p, widget.guestAssistSession!);
    }
    return Container(
      key: const Key('kapi_home_peers_card'),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: peersSection ??
          Center(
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
                  _isZhUi ? '暂无会话' : kapiTranslate('Empty'),
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: p.textMuted,
                  ),
                ),
              ],
            ),
          ),
    );
  }
}

class _KapiSidebarPeerDragData {
  final KapiPeerTabKind tab;
  final String peerId;

  const _KapiSidebarPeerDragData({
    required this.tab,
    required this.peerId,
  });
}

class _SidebarNavItem extends StatelessWidget {
  final KapiDesktopPalette palette;
  final IconData icon;
  final String label;
  final bool selected;
  final Color? trailingDotColor;
  final VoidCallback onTap;

  const _SidebarNavItem({
    Key? key,
    required this.palette,
    required this.icon,
    required this.label,
    required this.selected,
    this.trailingDotColor,
    required this.onTap,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? palette.accentSoft : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Container(
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              SizedBox(
                width: 18,
                height: 18,
                child: Center(
                  child: Icon(
                    icon,
                    size: 15.5,
                    color: selected ? palette.accentText : palette.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color:
                        selected ? palette.accentText : palette.textSecondary,
                  ),
                ),
              ),
              if (trailingDotColor != null) ...[
                const SizedBox(width: 6),
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: trailingDotColor,
                    shape: BoxShape.circle,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _KapiIconButton extends StatelessWidget {
  final KapiDesktopPalette palette;
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  const _KapiIconButton({
    Key? key,
    required this.palette,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: Material(
        color: palette.subtle,
        borderRadius: BorderRadius.circular(7),
        child: InkWell(
          borderRadius: BorderRadius.circular(7),
          onTap: onPressed,
          child: Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(7),
              border: Border.all(color: palette.border),
            ),
            child: Icon(icon, size: 15, color: palette.textSecondary),
          ),
        ),
      ),
    );
  }
}

class _KapiRemoteIdAutocompleteField extends StatefulWidget {
  final KapiDesktopPalette palette;
  final IDTextEditingController idController;
  final TextEditingController? textEditingController;
  final FocusNode? focusNode;
  final List<Peer> peers;
  final bool loading;
  final String hintText;
  final ValueChanged<Iterable<Peer>>? onMatches;
  final VoidCallback onSubmitted;

  const _KapiRemoteIdAutocompleteField({
    required this.palette,
    required this.idController,
    this.textEditingController,
    this.focusNode,
    required this.peers,
    required this.loading,
    required this.hintText,
    this.onMatches,
    required this.onSubmitted,
  });

  @override
  State<_KapiRemoteIdAutocompleteField> createState() =>
      _KapiRemoteIdAutocompleteFieldState();
}

class _KapiRemoteIdAutocompleteFieldState
    extends State<_KapiRemoteIdAutocompleteField> {
  final LayerLink _layerLink = LayerLink();
  final OverlayPortalController _overlayController = OverlayPortalController();
  TextEditingController? _ownedController;
  FocusNode? _ownedFocusNode;
  List<Peer> _matches = const <Peer>[];
  String _lastQuery = '';
  String _lastPeersSignature = '';
  String _lastQueriedMatchIds = '';
  bool _dismissedByUser = false;

  TextEditingController get _effectiveController =>
      widget.textEditingController ??
      (_ownedController ??=
          TextEditingController(text: widget.idController.text));

  FocusNode get _effectiveFocusNode =>
      widget.focusNode ?? (_ownedFocusNode ??= FocusNode());

  String _computePeersSignature(List<Peer> peers, bool loading) {
    final buf = StringBuffer(loading ? 'L:' : 'R:');
    for (final p in peers) {
      buf
        ..write(p.id)
        ..write('|')
        ..write(p.alias)
        ..write('|')
        ..write(p.hostname)
        ..write('|')
        ..write(p.username)
        ..write('|')
        ..write(p.online ? '1;' : '0;');
    }
    return buf.toString();
  }

  bool get _shouldShowOverlay =>
      !_dismissedByUser &&
      _effectiveFocusNode.hasFocus &&
      _effectiveController.text.isNotEmpty &&
      (_matches.isNotEmpty || (widget.loading && widget.peers.isEmpty));

  @override
  void initState() {
    super.initState();
    _lastPeersSignature = _computePeersSignature(widget.peers, widget.loading);
    _attachListeners(_effectiveController, _effectiveFocusNode);
    _recomputeMatches(allowOnlineQuery: false);
  }

  void _attachListeners(TextEditingController ctrl, FocusNode focus) {
    ctrl.addListener(_handleFieldOrFocusChanged);
    focus.addListener(_handleFieldOrFocusChanged);
  }

  void _detachListeners(TextEditingController ctrl, FocusNode focus) {
    ctrl.removeListener(_handleFieldOrFocusChanged);
    focus.removeListener(_handleFieldOrFocusChanged);
  }

  @override
  void didUpdateWidget(covariant _KapiRemoteIdAutocompleteField oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldCtrl = oldWidget.textEditingController ?? _ownedController;
    final oldFocus = oldWidget.focusNode ?? _ownedFocusNode;
    final newCtrl = _effectiveController;
    final newFocus = _effectiveFocusNode;
    if (!identical(oldCtrl, newCtrl) || !identical(oldFocus, newFocus)) {
      if (oldCtrl != null && oldFocus != null) {
        _detachListeners(oldCtrl, oldFocus);
      }
      _attachListeners(newCtrl, newFocus);
    }
    final nextSig = _computePeersSignature(widget.peers, widget.loading);
    if (nextSig != _lastPeersSignature) {
      _lastPeersSignature = nextSig;
      _recomputeMatches(allowOnlineQuery: _effectiveFocusNode.hasFocus);
      _syncOverlayPostFrame();
    }
  }

  @override
  void dispose() {
    _detachListeners(_effectiveController, _effectiveFocusNode);
    _ownedController?.dispose();
    _ownedFocusNode?.dispose();
    super.dispose();
  }

  void _handleFieldOrFocusChanged() {
    if (!mounted) return;
    final query = _effectiveController.text;
    final queryEdited = query != _lastQuery;
    if (queryEdited || !_effectiveFocusNode.hasFocus) {
      _dismissedByUser = false;
    }
    _lastQuery = query;
    _recomputeMatches(
      allowOnlineQuery: _effectiveFocusNode.hasFocus,
      forceOnlineQuery: queryEdited,
    );
    _syncOverlayVisibility();
    setState(() {});
  }

  void _recomputeMatches({
    required bool allowOnlineQuery,
    bool forceOnlineQuery = false,
  }) {
    final query = _effectiveController.text;
    if (query.isEmpty || (widget.loading && widget.peers.isEmpty)) {
      _matches = const <Peer>[];
      _lastQueriedMatchIds = '';
      return;
    }
    _matches = filterKapiAutocompletePeers(widget.peers, query);
    if (!allowOnlineQuery || _matches.isEmpty) {
      if (_matches.isEmpty) _lastQueriedMatchIds = '';
      return;
    }
    final matchIds = _matches.map((p) => p.id).join(',');
    if (forceOnlineQuery || matchIds != _lastQueriedMatchIds) {
      _lastQueriedMatchIds = matchIds;
      widget.onMatches?.call(_matches);
    }
  }

  void _dismissOverlay() {
    if (_overlayController.isShowing) {
      _dismissedByUser = true;
      _overlayController.hide();
      setState(() {});
    }
  }

  void _syncOverlayVisibility() {
    if (_shouldShowOverlay) {
      if (!_overlayController.isShowing) {
        _overlayController.show();
      }
    } else if (_overlayController.isShowing) {
      _overlayController.hide();
    }
  }

  void _syncOverlayPostFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncOverlayVisibility();
      if (_overlayController.isShowing) {
        setState(() {});
      }
    });
  }

  void _selectPeer(Peer peer) {
    if (peer.id.isEmpty) return;
    widget.idController.id = peer.id;
    updateTextAndPreserveSelection(
        _effectiveController, widget.idController.text);
    _lastQuery = _effectiveController.text;
    _matches = const <Peer>[];
    if (_overlayController.isShowing) {
      _overlayController.hide();
    }
    FocusScope.of(context).unfocus();
  }

  Widget _buildOverlayDropdown(BuildContext context) {
    final p = widget.palette;
    final showLoading = widget.loading && widget.peers.isEmpty;
    final maxHeight =
        showLoading ? 56.0 : (_matches.length * 46.0 + 10.0).clamp(48.0, 200.0);
    return CompositedTransformFollower(
      link: _layerLink,
      showWhenUnlinked: false,
      targetAnchor: Alignment.bottomLeft,
      followerAnchor: Alignment.topLeft,
      offset: const Offset(0, 4),
      child: Align(
        alignment: Alignment.topLeft,
        child: TextFieldTapRegion(
          child: Material(
            elevation: 6,
            color: p.surface,
            borderRadius: BorderRadius.circular(10),
            child: Container(
              constraints: BoxConstraints(
                maxHeight: maxHeight,
                maxWidth: 320,
              ),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: p.borderStrong),
              ),
              child: showLoading
                  ? const SizedBox(
                      height: 56,
                      child: Center(
                        child: SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      shrinkWrap: true,
                      itemCount: _matches.length,
                      itemBuilder: (context, index) {
                        final peer = _matches[index];
                        final title = peer.alias.isNotEmpty
                            ? peer.alias
                            : (peer.hostname.isNotEmpty
                                ? peer.hostname
                                : (peer.username.isNotEmpty
                                    ? peer.username
                                    : formatID(peer.id)));
                        return InkWell(
                          key: Key('kapi_home_autocomplete_${peer.id}'),
                          onTap: () => _selectPeer(peer),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 7),
                            child: Row(
                              children: [
                                Container(
                                  width: 6,
                                  height: 6,
                                  decoration: BoxDecoration(
                                    color:
                                        peer.online ? p.green : p.textMuted,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w500,
                                      color: p.textPrimary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  formatID(peer.id),
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: p.textMuted,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures()
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    if (widget.idController.text.isNotEmpty &&
        _effectiveController.text.isEmpty) {
      final pendingText = widget.idController.text;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _effectiveController.text.isNotEmpty) return;
        updateTextAndPreserveSelection(_effectiveController, pendingText);
      });
    }
    return CompositedTransformTarget(
      link: _layerLink,
      child: OverlayPortal(
        controller: _overlayController,
        overlayChildBuilder: _buildOverlayDropdown,
        child: Focus(
          skipTraversal: true,
          canRequestFocus: false,
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape &&
                _overlayController.isShowing) {
              _dismissOverlay();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: TextField(
            key: const Key('kapi_home_remote_id_input'),
            controller: _effectiveController,
            focusNode: _effectiveFocusNode,
            autocorrect: false,
            enableSuggestions: false,
            inputFormatters: [IDTextInputFormatter()],
            onChanged: (v) {
              widget.idController.id = v;
            },
            onSubmitted: (_) {
              if (_overlayController.isShowing) {
                _overlayController.hide();
              }
              widget.onSubmitted();
            },
            style: TextStyle(
              fontSize: 13.5,
              color: p.textPrimary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
            decoration: InputDecoration(
              hintText: widget.hintText,
              hintStyle: TextStyle(fontSize: 12.5, color: p.textMuted),
              filled: true,
              fillColor: p.inputBg,
              isDense: true,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide(color: p.borderStrong),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide(color: p.borderStrong),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide(color: p.accent, width: 1.5),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
