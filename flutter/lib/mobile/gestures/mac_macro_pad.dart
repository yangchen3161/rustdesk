import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';

/// Optional UU-style floating quick macro bar for mobile sessions.
///
/// Positioned cleanly along the bottom-left safe region (auto-hidden whenever
/// the keyboard panel opens so it never collides with IME or the portrait dock).
class MacFloatingMacroPad extends StatelessWidget {
  final MacGestureActionSink sink;
  final String peerPlatform;
  final VoidCallback onDismiss;

  const MacFloatingMacroPad({
    super.key,
    required this.sink,
    this.peerPlatform = kPeerPlatformMacOS,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    final shortcuts = MacShortcutDispatcher(sink, peerPlatform: peerPlatform);
    final isMac = resolveDesktopPlatform(peerPlatform) ==
        RemoteDesktopPlatform.macos;

    Widget macroButton({
      required Key key,
      required String label,
      required Future<void> Function() action,
    }) {
      return Padding(
        padding: const EdgeInsets.only(right: 6),
        child: Material(
          color: const Color(0xCC161B26),
          shape: StadiumBorder(
            side: BorderSide(
              color: Colors.white.withOpacity(0.16),
              width: 0.8,
            ),
          ),
          child: InkWell(
            key: key,
            customBorder: const StadiumBorder(),
            onTap: () => unawaited(action()),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
              child: Text(
                label,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  height: 1.1,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Positioned(
      left: 12,
      right: 12,
      bottom: 12,
      child: Align(
        alignment: Alignment.bottomLeft,
        child: Material(
          key: const ValueKey('mac-floating-macro-pad'),
          color: Colors.transparent,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                macroButton(
                  key: const ValueKey('macro-pill-esc'),
                  label: 'Esc',
                  action: () async {
                    sink.triggerHaptic(MacHapticType.selection);
                    await sink.sendMacCombo('VK_ESCAPE');
                  },
                ),
                macroButton(
                  key: const ValueKey('macro-pill-copy'),
                  label: isMac ? '⌘C' : 'Ctrl+C',
                  action: shortcuts.copy,
                ),
                macroButton(
                  key: const ValueKey('macro-pill-paste'),
                  label: isMac ? '⌘V' : 'Ctrl+V',
                  action: shortcuts.paste,
                ),
                macroButton(
                  key: const ValueKey('macro-pill-switch-app'),
                  label: isMac ? '⌘Tab' : 'Alt+Tab',
                  action: shortcuts.switchApp,
                ),
                Material(
                  color: const Color(0xB8161B26),
                  shape: CircleBorder(
                    side: BorderSide(
                      color: Colors.white.withOpacity(0.14),
                      width: 0.8,
                    ),
                  ),
                  child: InkWell(
                    key: const ValueKey('macro-pill-close'),
                    customBorder: const CircleBorder(),
                    onTap: () {
                      sink.triggerHaptic(MacHapticType.selection);
                      onDismiss();
                    },
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Icon(
                        Icons.close_rounded,
                        size: 13,
                        color: Colors.white.withOpacity(0.75),
                      ),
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
