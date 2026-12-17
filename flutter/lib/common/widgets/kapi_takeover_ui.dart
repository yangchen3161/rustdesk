import 'dart:convert';

import 'package:bot_toast/bot_toast.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/kapi_active_session_service.dart';

const String kKapiTakenOverPrefix = '__kapi_taken_over__:';
const String kKapiOccupiedOwnerConfirmPrefix =
    '__kapi_occupied_owner_confirm__:';
const String kKapiOccupiedByOtherPrefix = '__kapi_occupied_by_other__:';
const String kKapiPeerJoinedPrefix = '__kapi_peer_joined__:';
const String kSessionCommonKeyKapiForceTakeover = 'kapi_force_takeover';
const String kSessionCommonKeyKapiJoinMode = 'kapi_join_mode';

enum KapiJoinMode {
  takeover,
  coConnect,
  viewOnly;

  String get wireValue {
    switch (this) {
      case KapiJoinMode.takeover:
        return 'takeover';
      case KapiJoinMode.coConnect:
        return 'co_connect';
      case KapiJoinMode.viewOnly:
        return 'view_only';
    }
  }
}

@immutable
class KapiTakenOverInfo {
  final String byName;
  final String byPlatform;
  final bool byOwner;
  final bool sameAccount;

  const KapiTakenOverInfo({
    this.byName = '',
    this.byPlatform = '',
    this.byOwner = false,
    this.sameAccount = true,
  });

  static KapiTakenOverInfo parse(String raw) {
    final trimmed = raw.trim();
    final jsonBody = trimmed.startsWith(kKapiTakenOverPrefix)
        ? trimmed.substring(kKapiTakenOverPrefix.length)
        : trimmed;
    try {
      final decoded = jsonDecode(jsonBody);
      if (decoded is Map) {
        return KapiTakenOverInfo(
          byName: (decoded['by_name'] ?? '').toString().trim(),
          byPlatform: (decoded['by_platform'] ?? '').toString().trim(),
          byOwner: decoded['by_owner'] == true,
          sameAccount: decoded['same_account'] != false,
        );
      }
    } catch (_) {}
    return const KapiTakenOverInfo();
  }

  String _deviceLabel({required bool isZh}) {
    if (byName.isNotEmpty) return byName;
    final p = byPlatform.toLowerCase();
    if (p.contains('ios')) return 'iPhone / iPad';
    if (p.contains('android')) return isZh ? '安卓手机' : 'Android';
    if (p.contains('mac')) return 'Mac';
    if (p.contains('win')) return 'Windows';
    if (p.contains('linux')) return 'Linux';
    return isZh ? '另一台设备' : 'another device';
  }

  String message({required bool isZh}) {
    if (byOwner) {
      return isZh
          ? '设备所有者已接管当前远控'
          : 'The device owner has taken over this remote session';
    }
    final dev = _deviceLabel(isZh: isZh);
    if (!sameAccount) {
      return isZh
          ? '当前远控已被 $dev 接管'
          : 'Remote control was taken over by $dev';
    }
    return isZh
        ? '当前远控已被你的 $dev 接管'
        : 'Remote control was taken over by your $dev';
  }
}

@immutable
class KapiOccupiedOwnerConfirmInfo {
  final String actorName;
  final String actorUsername;
  final String controllerName;
  final String controllerPlatform;
  final bool privacyActive;
  final bool isLegacy;
  final bool sameAccount;
  final int sessionCount;

  const KapiOccupiedOwnerConfirmInfo({
    this.actorName = '',
    this.actorUsername = '',
    this.controllerName = '',
    this.controllerPlatform = '',
    this.privacyActive = false,
    this.isLegacy = false,
    this.sameAccount = false,
    this.sessionCount = 1,
  });

  static KapiOccupiedOwnerConfirmInfo parse(String raw) {
    final trimmed = raw.trim();
    final jsonBody = trimmed.startsWith(kKapiOccupiedOwnerConfirmPrefix)
        ? trimmed.substring(kKapiOccupiedOwnerConfirmPrefix.length)
        : trimmed;
    try {
      final decoded = jsonDecode(jsonBody);
      if (decoded is Map) {
        final rawCount = decoded['session_count'];
        final count = rawCount is int
            ? rawCount
            : (int.tryParse(rawCount?.toString() ?? '') ?? 1);
        return KapiOccupiedOwnerConfirmInfo(
          actorName: (decoded['actor_name'] ?? '').toString().trim(),
          actorUsername: (decoded['actor_username'] ?? '').toString().trim(),
          controllerName: (decoded['controller_name'] ?? '').toString().trim(),
          controllerPlatform:
              (decoded['controller_platform'] ?? '').toString().trim(),
          privacyActive: decoded['privacy_active'] == true,
          isLegacy: decoded['is_legacy'] == true,
          sameAccount: decoded['same_account'] == true,
          sessionCount: count > 0 ? count : 1,
        );
      }
    } catch (_) {}
    return const KapiOccupiedOwnerConfirmInfo();
  }

  String _deviceLabel({required bool isZh}) {
    if (controllerName.isNotEmpty) return controllerName;
    final p = controllerPlatform.toLowerCase();
    if (p.contains('ios')) return 'iPhone / iPad';
    if (p.contains('android')) return isZh ? '安卓手机' : 'Android';
    if (p.contains('mac')) return 'Mac';
    if (p.contains('win')) return 'Windows';
    if (p.contains('linux')) return 'Linux';
    return isZh ? '另一台设备' : 'another device';
  }

  String message({required bool isZh}) {
    if (sessionCount > 1) {
      if (privacyActive) {
        return isZh
            ? '当前已有 $sessionCount 台设备正在隐私远控这台设备，请选择接入方式'
            : '$sessionCount devices are controlling this device in privacy mode. Choose how to join.';
      }
      return isZh
          ? '当前已有 $sessionCount 台设备正在控制这台设备，请选择接入方式'
          : '$sessionCount devices are currently controlling this device. Choose how to join.';
    }
    if (sameAccount) {
      final dev = _deviceLabel(isZh: isZh);
      if (privacyActive) {
        return isZh
            ? '你的 $dev 正在隐私远控这台设备，请选择接入方式'
            : 'Your $dev is controlling this device in privacy mode. Choose how to join.';
      }
      return isZh
          ? '你的 $dev 正在控制这台设备，请选择接入方式'
          : 'Your $dev is currently controlling this device. Choose how to join.';
    }
    if (isLegacy) {
      final dev = _deviceLabel(isZh: isZh);
      if (privacyActive) {
        return isZh
            ? '$dev 正在隐私远控这台设备，请选择接入方式'
            : '$dev is controlling this device in privacy mode. Choose how to join.';
      }
      return isZh
          ? '$dev 正在控制这台设备，请选择接入方式'
          : '$dev is currently controlling this device. Choose how to join.';
    }
    final who = actorName.isNotEmpty
        ? actorName
        : (actorUsername.isNotEmpty
            ? actorUsername
            : (isZh ? '其他同事' : 'Another colleague'));
    if (privacyActive) {
      return isZh
          ? '同事 $who 正在隐私远控这台设备，请选择接入方式'
          : '$who is controlling this device in privacy mode. Choose how to join.';
    }
    return isZh
        ? '同事 $who 正在控制这台设备，请选择接入方式'
        : '$who is currently controlling this device. Choose how to join.';
  }
}

@immutable
class KapiPeerJoinedInfo {
  final String byName;
  final String byPlatform;
  final String byActorName;
  final bool byOwner;
  final bool sameAccount;
  final bool viewOnly;
  final int activeCount;

  const KapiPeerJoinedInfo({
    this.byName = '',
    this.byPlatform = '',
    this.byActorName = '',
    this.byOwner = false,
    this.sameAccount = false,
    this.viewOnly = false,
    this.activeCount = 2,
  });

  static KapiPeerJoinedInfo parse(String raw) {
    final trimmed = raw.trim();
    final jsonBody = trimmed.startsWith(kKapiPeerJoinedPrefix)
        ? trimmed.substring(kKapiPeerJoinedPrefix.length)
        : trimmed;
    try {
      final decoded = jsonDecode(jsonBody);
      if (decoded is Map) {
        final rawCount = decoded['active_count'];
        final count = rawCount is int
            ? rawCount
            : (int.tryParse(rawCount?.toString() ?? '') ?? 2);
        return KapiPeerJoinedInfo(
          byName: (decoded['by_name'] ?? '').toString().trim(),
          byPlatform: (decoded['by_platform'] ?? '').toString().trim(),
          byActorName: (decoded['by_actor_name'] ?? '').toString().trim(),
          byOwner: decoded['by_owner'] == true,
          sameAccount: decoded['same_account'] == true,
          viewOnly: decoded['view_only'] == true,
          activeCount: count > 0 ? count : 2,
        );
      }
    } catch (_) {}
    return const KapiPeerJoinedInfo();
  }

  String _deviceLabel({required bool isZh}) {
    if (byName.isNotEmpty) return byName;
    final p = byPlatform.toLowerCase();
    if (p.contains('ios')) return 'iPhone / iPad';
    if (p.contains('android')) return isZh ? '安卓手机' : 'Android';
    if (p.contains('mac')) return 'Mac';
    if (p.contains('win')) return 'Windows';
    if (p.contains('linux')) return 'Linux';
    return isZh ? '另一台设备' : 'another device';
  }

  String message({required bool isZh}) {
    final dev = _deviceLabel(isZh: isZh);
    if (sameAccount) {
      final hasSpecificDev = byName.isNotEmpty || byPlatform.isNotEmpty;
      final enSubject = hasSpecificDev ? 'Your $dev' : 'Another of your devices';
      return viewOnly
          ? (isZh
              ? '你的 $dev 已以仅观看模式接入'
              : '$enSubject joined in view-only mode')
          : (isZh
              ? '你的 $dev 已同时接入控制'
              : '$enSubject joined to co-control');
    }
    if (byOwner) {
      return viewOnly
          ? (isZh
              ? '设备所有者（$dev）已以仅观看模式接入'
              : 'Device owner ($dev) joined in view-only mode')
          : (isZh
              ? '设备所有者（$dev）已同时接入控制'
              : 'Device owner ($dev) joined to co-control');
    }
    final who = byActorName.isNotEmpty && byActorName != dev
        ? (isZh ? '$byActorName（$dev）' : '$byActorName ($dev)')
        : (isZh
            ? dev
            : (dev.isNotEmpty ? '${dev[0].toUpperCase()}${dev.substring(1)}' : dev));
    final zhSep = who.endsWith('）') ? '' : ' ';
    return viewOnly
        ? (isZh
            ? '$who$zhSep已以仅观看模式接入当前设备'
            : '$who joined in view-only mode')
        : (isZh
            ? '$who$zhSep已同时接入控制当前设备'
            : '$who joined to co-control this device');
  }
}

@immutable
class KapiOccupiedByOtherInfo {
  final String actorName;
  final String actorUsername;
  final bool isOwnerControlled;
  final bool privacyActive;

  const KapiOccupiedByOtherInfo({
    this.actorName = '',
    this.actorUsername = '',
    this.isOwnerControlled = false,
    this.privacyActive = false,
  });

  static KapiOccupiedByOtherInfo parse(String raw) {
    final trimmed = raw.trim();
    final jsonBody = trimmed.startsWith(kKapiOccupiedByOtherPrefix)
        ? trimmed.substring(kKapiOccupiedByOtherPrefix.length)
        : trimmed;
    try {
      final decoded = jsonDecode(jsonBody);
      if (decoded is Map) {
        return KapiOccupiedByOtherInfo(
          actorName: (decoded['actor_name'] ?? '').toString().trim(),
          actorUsername: (decoded['actor_username'] ?? '').toString().trim(),
          isOwnerControlled: decoded['is_owner_controlled'] == true,
          privacyActive: decoded['privacy_active'] == true,
        );
      }
    } catch (_) {}
    return const KapiOccupiedByOtherInfo();
  }

  String message({required bool isZh}) {
    if (isOwnerControlled) {
      return isZh
          ? '设备所有者正在控制这台设备，请稍后再试'
          : 'The device owner is currently controlling this device. Please try again later.';
    }
    final who = actorName.isNotEmpty
        ? actorName
        : (actorUsername.isNotEmpty
            ? actorUsername
            : (isZh ? '其他同事' : 'Another user'));
    return isZh
        ? '同事 $who 正在控制这台设备，请稍后再试'
        : '$who is currently controlling this device. Please try again later.';
  }
}

/// Calm floating notification banner shown on the displaced old device when
/// another same-account device (or the device owner) takes over the session.
/// Provides a one-tap "Take Back" action for same-account handovers.
void showKapiTakenOverBanner({
  required KapiTakenOverInfo info,
  required bool isZh,
  VoidCallback? onTakeBack,
}) {
  final msg = info.message(isZh: isZh);
  final showTakeBack = !info.byOwner && onTakeBack != null;
  BotToast.showCustomNotification(
    duration: Duration(seconds: showTakeBack ? 7 : 5),
    align: const Alignment(0, 0.86),
    onlyOne: true,
    dismissDirections: const [DismissDirection.horizontal, DismissDirection.down],
    toastBuilder: (cancelFunc) {
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Material(
            color: const Color(0xFF1F2430),
            elevation: 8,
            borderRadius: BorderRadius.circular(12),
            child: Container(
              constraints: const BoxConstraints(maxWidth: 440),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: const Color(0xFF4F7CFF).withOpacity(0.45),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.swap_horiz_rounded,
                    color: Color(0xFF7FA6FF),
                    size: 19,
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      msg,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  if (showTakeBack) ...[
                    const SizedBox(width: 10),
                    TextButton(
                      onPressed: () {
                        cancelFunc();
                        onTakeBack();
                      },
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.white,
                        backgroundColor: const Color(0xFF3B6EF6),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        minimumSize: const Size(0, 28),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(7),
                        ),
                      ),
                      child: Text(
                        isZh ? '重新接管' : 'Take back',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

CancelFunc? _activePeerJoinedToastCancel;

/// Real-time floating alert shown on an active controller (A) whenever another
/// device (B) joins the same controlled host in co-connect or view-only mode.
void showKapiPeerJoinedBanner({
  required KapiPeerJoinedInfo info,
  required bool isZh,
}) {
  final msg = info.message(isZh: isZh);
  final countSuffix = info.activeCount > 1
      ? (isZh ? '（当前 ${info.activeCount} 台在线）' : ' (${info.activeCount} connected)')
      : '';
  final accentColor = info.viewOnly
      ? const Color(0xFF38BDF8)
      : const Color(0xFFF59E0B);
  // Replace only a previous peer-joined notice without cancelling an active
  // taken-over banner (and its Take Back button) from another remote tab.
  _activePeerJoinedToastCancel?.call();
  CancelFunc? handle;
  handle = BotToast.showCustomNotification(
    duration: const Duration(seconds: 6),
    align: const Alignment(0, -0.84),
    onlyOne: false,
    onClose: () {
      if (identical(_activePeerJoinedToastCancel, handle)) {
        _activePeerJoinedToastCancel = null;
      }
    },
    dismissDirections: const [DismissDirection.horizontal, DismissDirection.up],
    toastBuilder: (cancelFunc) {
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Material(
            color: const Color(0xFF1F2430),
            elevation: 8,
            borderRadius: BorderRadius.circular(12),
            child: Container(
              key: const Key('kapi_peer_joined_banner'),
              constraints: const BoxConstraints(maxWidth: 460),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: accentColor.withOpacity(0.5),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    info.viewOnly
                        ? Icons.visibility_outlined
                        : Icons.group_add_rounded,
                    color: accentColor,
                    size: 19,
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      '$msg$countSuffix',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  InkWell(
                    onTap: cancelFunc,
                    borderRadius: BorderRadius.circular(6),
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(
                        Icons.close_rounded,
                        size: 16,
                        color: Color(0xFF94A3B8),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
  _activePeerJoinedToastCancel = handle;
}

/// Compact pill badge shown on Home peer cards when the device currently has an
/// active remote-control session.
class KapiActiveSessionBadge extends StatelessWidget {
  final KapiActiveSessionInfo session;
  final String myPeerId;
  final bool isZh;
  final bool compact;
  final int sessionCount;

  const KapiActiveSessionBadge({
    super.key,
    required this.session,
    required this.myPeerId,
    required this.isZh,
    this.compact = false,
    this.sessionCount = 1,
  });

  @override
  Widget build(BuildContext context) {
    final isLocal = session.isControlledByLocalPeer(myPeerId);
    final isSelf = session.isSelfAccount;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    final Color fg;
    final Color bg;
    final Color border;
    final IconData icon;

    if (session.privacyActive) {
      fg = isDark ? const Color(0xFF93C5FD) : const Color(0xFF1D4ED8);
      bg = isDark
          ? const Color(0xFF1D4ED8).withOpacity(0.24)
          : const Color(0xFFDBEAFE);
      border = fg.withOpacity(0.35);
      icon = Icons.visibility_off_rounded;
    } else if (isLocal && sessionCount <= 1) {
      fg = isDark ? const Color(0xFF5EEAD4) : const Color(0xFF0F766E);
      bg = isDark
          ? const Color(0xFF0F766E).withOpacity(0.24)
          : const Color(0xFFCCFBF1);
      border = fg.withOpacity(0.35);
      icon = Icons.cast_connected_rounded;
    } else if (isSelf || sessionCount > 1) {
      fg = isDark ? const Color(0xFF93C5FD) : const Color(0xFF1D4ED8);
      bg = isDark
          ? const Color(0xFF1D4ED8).withOpacity(0.24)
          : const Color(0xFFDBEAFE);
      border = fg.withOpacity(0.35);
      icon = sessionCount > 1
          ? Icons.devices_rounded
          : Icons.swap_horiz_rounded;
    } else {
      fg = isDark ? const Color(0xFFFCD34D) : const Color(0xFFB45309);
      bg = isDark
          ? const Color(0xFFB45309).withOpacity(0.24)
          : const Color(0xFFFEF3C7);
      border = fg.withOpacity(0.35);
      icon = Icons.person_outline_rounded;
    }

    final label = session.cardBadgeLabel(
      isZh: isZh,
      myPeerId: myPeerId,
      sessionCount: sessionCount,
    );

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 6 : 7,
        vertical: compact ? 2 : 2.5,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: border, width: 0.8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: compact ? 11 : 12, color: fg),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: compact ? 10 : 10.5,
                fontWeight: FontWeight.w600,
                color: fg,
                height: 1.15,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Whether Home should present the pre-connect 3-way join chooser before opening
/// a remote connection:
/// - Returns `false` when no active sessions exist.
/// - Returns `false` when THIS local device already holds an active session on
///   the host (tapping should focus/switch back to the open remote tab instead
///   of showing a chooser whose mode cannot replace an already-open local tab).
/// - Returns `false` when the peer is a non-owned shared device occupied solely
///   by another user (server enforces fail-closed `RejectOccupiedByOther` for
///   all join modes, so offering Takeover/CoConnect/ViewOnly is misleading).
bool canShowKapiMultiSessionChooser({
  required List<KapiActiveSessionInfo> activeSessions,
  required String myPeerId,
  required bool isSharedPeer,
  required bool ownedByMe,
}) {
  if (activeSessions.isEmpty) return false;
  if (activeSessions.any((s) => s.isControlledByLocalPeer(myPeerId))) {
    return false;
  }
  if (isSharedPeer &&
      !ownedByMe &&
      activeSessions.any((s) => !s.isSelfAccount)) {
    return false;
  }
  return true;
}

/// Clean UU-style multi-device join chooser presented when connecting to a
/// host that currently has one or more active remote sessions.
Future<KapiJoinMode?> showKapiMultiSessionJoinDialog(
  BuildContext context, {
  required String deviceTitle,
  required List<KapiActiveSessionInfo> activeSessions,
  required String myPeerId,
  required bool isZh,
}) {
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final surface = isDark ? const Color(0xFF161B26) : Colors.white;
  final subtle = isDark ? const Color(0xFF1F2737) : const Color(0xFFF8FAFC);
  final border = isDark ? const Color(0xFF2B3548) : const Color(0xFFE2E8F0);
  final textPrimary =
      isDark ? const Color(0xFFF1F5F9) : const Color(0xFF0F172A);
  final textSecondary =
      isDark ? const Color(0xFF94A3B8) : const Color(0xFF475569);
  final anyPrivacy = activeSessions.any((s) => s.privacyActive);

  return showDialog<KapiJoinMode>(
    context: context,
    barrierDismissible: true,
    builder: (dialogCtx) {
      Widget optionCard({
        required Key key,
        required IconData icon,
        required String title,
        required bool primary,
        required KapiJoinMode mode,
      }) {
        return Material(
          color: primary ? const Color(0xFF2563EB) : subtle,
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            key: key,
            borderRadius: BorderRadius.circular(10),
            onTap: () => Navigator.of(dialogCtx).pop(mode),
            child: Container(
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 13),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: primary ? const Color(0xFF2563EB) : border,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    icon,
                    size: 16,
                    color: primary ? Colors.white : const Color(0xFF2563EB),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: primary ? Colors.white : textPrimary,
                      ),
                    ),
                  ),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 17,
                    color: primary
                        ? Colors.white.withOpacity(0.85)
                        : textSecondary,
                  ),
                ],
              ),
            ),
          ),
        );
      }

      return Dialog(
        key: const Key('kapi_multi_session_join_dialog'),
        backgroundColor: Colors.transparent,
        elevation: 0,
        child: Container(
          width: 344,
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
          decoration: BoxDecoration(
            color: surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: border),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.22),
                blurRadius: 28,
                offset: const Offset(0, 12),
              ),
            ],
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      deviceTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: textPrimary,
                      ),
                    ),
                  ),
                  if (anyPrivacy)
                    Container(
                      margin: const EdgeInsets.only(right: 6),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: const Color(0xFF2563EB).withOpacity(0.14),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        isZh ? '防窥中' : 'Privacy',
                        style: const TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF2563EB),
                        ),
                      ),
                    ),
                  IconButton(
                    icon: Icon(Icons.close_rounded,
                        size: 17, color: textSecondary),
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 26, minHeight: 26),
                    onPressed: () => Navigator.of(dialogCtx).pop(),
                  ),
                ],
              ),
              if (activeSessions.isNotEmpty) ...[
                const SizedBox(height: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  decoration: BoxDecoration(
                    color: subtle,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: border),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < activeSessions.length; i++) ...[
                        if (i > 0) Divider(height: 8, color: border),
                        Row(
                          children: [
                            Icon(
                              activeSessions[i].privacyActive
                                  ? Icons.visibility_off_rounded
                                  : (activeSessions[i].viewOnly
                                      ? Icons.visibility_outlined
                                      : Icons.devices_rounded),
                              size: 13.5,
                              color: const Color(0xFF2563EB),
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: Text(
                                activeSessions[i].sessionRowTitle(
                                  isZh: isZh,
                                  myPeerId: myPeerId,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  color: textPrimary,
                                ),
                              ),
                            ),
                            if (activeSessions[i].viewOnly)
                              Text(
                                isZh ? '仅观看' : 'View only',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: textSecondary,
                                ),
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              optionCard(
                key: const Key('kapi_join_mode_takeover_btn'),
                icon: Icons.bolt_rounded,
                title: isZh ? '强制接管控制' : 'Force Take Over',
                primary: true,
                mode: KapiJoinMode.takeover,
              ),
              const SizedBox(height: 7),
              optionCard(
                key: const Key('kapi_join_mode_co_connect_btn'),
                icon: Icons.group_add_rounded,
                title: isZh ? '多设备同时接入' : 'Connect Alongside',
                primary: false,
                mode: KapiJoinMode.coConnect,
              ),
              const SizedBox(height: 7),
              optionCard(
                key: const Key('kapi_join_mode_view_only_btn'),
                icon: Icons.visibility_outlined,
                title: isZh ? '仅观看模式' : 'Join View-Only',
                primary: false,
                mode: KapiJoinMode.viewOnly,
              ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

/// Clean mobile-friendly vertical chooser for server-authoritative
/// `RequireOwnerConfirm` prompts (avoids 4 identical stacked TextButtons on
/// narrow portrait viewports while staying scrollable on landscape/large text).
class KapiOwnerTakeoverConfirmDialog extends StatelessWidget {
  final String title;
  final String message;
  final bool isZh;
  final VoidCallback onTakeOver;
  final VoidCallback onCoConnect;
  final VoidCallback onViewOnly;
  final VoidCallback onCancel;

  const KapiOwnerTakeoverConfirmDialog({
    super.key,
    required this.title,
    required this.message,
    required this.isZh,
    required this.onTakeOver,
    required this.onCoConnect,
    required this.onViewOnly,
    required this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final surface = isDark ? const Color(0xFF1F232B) : Colors.white;
    final border = isDark ? const Color(0xFF2F3542) : const Color(0xFFE5E9F0);
    final textPrimary =
        isDark ? const Color(0xFFF3F6FB) : const Color(0xFF1E293B);
    final textSecondary =
        isDark ? const Color(0xFF9AA4B2) : const Color(0xFF64748B);
    final accent = isDark ? const Color(0xFF3B82F6) : const Color(0xFF2563EB);

    Widget actionCard({
      required Key key,
      required IconData icon,
      required String label,
      required bool primary,
      required VoidCallback onTap,
    }) {
      return Material(
        color: primary
            ? accent
            : (isDark ? const Color(0xFF272C37) : const Color(0xFFF8FAFC)),
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          key: key,
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: primary ? accent : border,
              ),
            ),
            child: Row(
              children: [
                Icon(icon, size: 17, color: primary ? Colors.white : accent),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: primary ? Colors.white : textPrimary,
                    ),
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 17,
                  color: primary ? Colors.white.withOpacity(0.85) : textSecondary,
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Dialog(
      key: const Key('kapi_owner_takeover_confirm_dialog'),
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 344),
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
        decoration: BoxDecoration(
          color: surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: border),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.22),
              blurRadius: 28,
              offset: const Offset(0, 12),
            ),
          ],
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: textPrimary,
                      ),
                    ),
                  ),
                  InkWell(
                    key: const Key('kapi_owner_takeover_cancel_btn'),
                    onTap: onCancel,
                    borderRadius: BorderRadius.circular(6),
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        Icons.close_rounded,
                        size: 18,
                        color: textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                message,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.4,
                  color: textSecondary,
                ),
              ),
              const SizedBox(height: 14),
              actionCard(
                key: const Key('kapi_owner_takeover_confirm_btn'),
                icon: Icons.bolt_rounded,
                label: isZh ? '接管控制' : 'Take Over',
                primary: true,
                onTap: onTakeOver,
              ),
              const SizedBox(height: 8),
              actionCard(
                key: const Key('kapi_owner_takeover_co_connect_btn'),
                icon: Icons.group_add_rounded,
                label: isZh ? '多设备同时接入' : 'Connect Alongside',
                primary: false,
                onTap: onCoConnect,
              ),
              const SizedBox(height: 8),
              actionCard(
                key: const Key('kapi_owner_takeover_view_only_btn'),
                icon: Icons.visibility_outlined,
                label: isZh ? '仅观看模式' : 'Join View-Only',
                primary: false,
                onTap: onViewOnly,
              ),
              const SizedBox(height: 6),
              TextButton(
                onPressed: onCancel,
                style: TextButton.styleFrom(
                  foregroundColor: textSecondary,
                  padding: const EdgeInsets.symmetric(vertical: 8),
                ),
                child: Text(
                  isZh ? '取消' : 'Cancel',
                  style: const TextStyle(fontSize: 13),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
