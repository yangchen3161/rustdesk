import 'dart:convert';

import 'package:bot_toast/bot_toast.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/kapi_active_session_service.dart';

const String kKapiTakenOverPrefix = '__kapi_taken_over__:';
const String kKapiOccupiedOwnerConfirmPrefix =
    '__kapi_occupied_owner_confirm__:';
const String kKapiOccupiedByOtherPrefix = '__kapi_occupied_by_other__:';
const String kSessionCommonKeyKapiForceTakeover = 'kapi_force_takeover';

@immutable
class KapiTakenOverInfo {
  final String byName;
  final String byPlatform;
  final bool byOwner;

  const KapiTakenOverInfo({
    this.byName = '',
    this.byPlatform = '',
    this.byOwner = false,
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

  const KapiOccupiedOwnerConfirmInfo({
    this.actorName = '',
    this.actorUsername = '',
    this.controllerName = '',
    this.controllerPlatform = '',
    this.privacyActive = false,
    this.isLegacy = false,
  });

  static KapiOccupiedOwnerConfirmInfo parse(String raw) {
    final trimmed = raw.trim();
    final jsonBody = trimmed.startsWith(kKapiOccupiedOwnerConfirmPrefix)
        ? trimmed.substring(kKapiOccupiedOwnerConfirmPrefix.length)
        : trimmed;
    try {
      final decoded = jsonDecode(jsonBody);
      if (decoded is Map) {
        return KapiOccupiedOwnerConfirmInfo(
          actorName: (decoded['actor_name'] ?? '').toString().trim(),
          actorUsername: (decoded['actor_username'] ?? '').toString().trim(),
          controllerName: (decoded['controller_name'] ?? '').toString().trim(),
          controllerPlatform:
              (decoded['controller_platform'] ?? '').toString().trim(),
          privacyActive: decoded['privacy_active'] == true,
          isLegacy: decoded['is_legacy'] == true,
        );
      }
    } catch (_) {}
    return const KapiOccupiedOwnerConfirmInfo();
  }

  String message({required bool isZh}) {
    if (isLegacy) {
      final dev = controllerName.isNotEmpty
          ? controllerName
          : (isZh ? '另一台设备' : 'another device');
      return isZh
          ? '$dev 正在控制这台设备，是否立即接管控制？'
          : '$dev is currently controlling this device. Take over control now?';
    }
    final who = actorName.isNotEmpty
        ? actorName
        : (actorUsername.isNotEmpty
            ? actorUsername
            : (isZh ? '其他同事' : 'Another colleague'));
    if (privacyActive) {
      return isZh
          ? '同事 $who 正在隐私远控这台设备，是否立即接管控制？'
          : '$who is controlling this device in privacy mode. Take over control now?';
    }
    return isZh
        ? '同事 $who 正在控制这台设备，是否立即接管控制？'
        : '$who is currently controlling this device. Take over control now?';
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

/// Compact pill badge shown on Home peer cards when the device currently has an
/// active remote-control session.
class KapiActiveSessionBadge extends StatelessWidget {
  final KapiActiveSessionInfo session;
  final String myPeerId;
  final bool isZh;
  final bool compact;

  const KapiActiveSessionBadge({
    super.key,
    required this.session,
    required this.myPeerId,
    required this.isZh,
    this.compact = false,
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

    if (isLocal) {
      fg = isDark ? const Color(0xFF5EEAD4) : const Color(0xFF0F766E);
      bg = isDark
          ? const Color(0xFF0F766E).withOpacity(0.24)
          : const Color(0xFFCCFBF1);
      border = fg.withOpacity(0.35);
      icon = Icons.cast_connected_rounded;
    } else if (isSelf) {
      fg = isDark ? const Color(0xFF93C5FD) : const Color(0xFF1D4ED8);
      bg = isDark
          ? const Color(0xFF1D4ED8).withOpacity(0.24)
          : const Color(0xFFDBEAFE);
      border = fg.withOpacity(0.35);
      icon = Icons.swap_horiz_rounded;
    } else {
      fg = isDark ? const Color(0xFFFCD34D) : const Color(0xFFB45309);
      bg = isDark
          ? const Color(0xFFB45309).withOpacity(0.24)
          : const Color(0xFFFEF3C7);
      border = fg.withOpacity(0.35);
      icon = Icons.person_outline_rounded;
    }

    final label = session.cardBadgeLabel(isZh: isZh, myPeerId: myPeerId);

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
