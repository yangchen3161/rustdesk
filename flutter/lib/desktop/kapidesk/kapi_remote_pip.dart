import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

/// Supported desktop quick-FPS presets (honestly bounded by server
/// `video_qos::MAX_FPS = 120`).
const List<int> kDesktopQuickFpsPresets = <int>[30, 60, 90, 120];

const double kKapiPipDefaultWidth = 380.0;
const double kKapiPipDefaultHeight = 236.0;
const double kKapiPipHoverBarHeight = 32.0;

/// Native desktop host window bridge for sub-window always-on-top PiP z-order.
class KapiDesktopHostWindowBridge {
  static const MethodChannel _channel =
      MethodChannel('org.rustdesk.rustdesk/host');

  static Future<bool> setAlwaysOnTop(
    bool enabled, {
    bool? hideTitleBarButtons,
  }) async {
    if (kIsWeb) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('setAlwaysOnTop', {
        'enabled': enabled,
        'hideTitleBarButtons': hideTitleBarButtons ?? enabled,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Computes a compact 16:10 PiP frame anchored to the bottom-right corner of
  /// [currentFrame] so entering PiP keeps the mini-window inside the same
  /// monitor without jumping off-screen.
  ///
  /// On Windows (`desktop_multi_window` Win32 `GetWindowRect`/`MoveWindow` use
  /// physical pixels and `WM_NCCALCSIZE` reserves a 16×8 resize border in
  /// hidden-titlebar mode), callers pass [devicePixelRatio] and [chromeInset]
  /// so the logical Flutter client area stays exact at 380×236 across DPI
  /// scales.
  static Rect computePipWindowFrame(
    Rect? currentFrame, {
    double width = kKapiPipDefaultWidth,
    double height = kKapiPipDefaultHeight,
    double devicePixelRatio = 1.0,
    Size chromeInset = Size.zero,
  }) {
    final safeDpr =
        devicePixelRatio.isFinite && devicePixelRatio > 0 ? devicePixelRatio : 1.0;
    final physicalW = width * safeDpr + chromeInset.width;
    final physicalH = height * safeDpr + chromeInset.height;
    final minW = 300.0 * safeDpr + chromeInset.width;
    final minH = 190.0 * safeDpr + chromeInset.height;
    final margin = 20.0 * safeDpr;
    if (currentFrame == null ||
        currentFrame.width <= 0 ||
        currentFrame.height <= 0) {
      return Rect.fromLTWH(80.0 * safeDpr, 80.0 * safeDpr, physicalW, physicalH);
    }
    final targetW = math.min(physicalW, math.max(minW, currentFrame.width));
    final targetH = math.min(physicalH, math.max(minH, currentFrame.height));
    final left = currentFrame.right - targetW - margin;
    final top = currentFrame.bottom - targetH - margin;
    return Rect.fromLTWH(
      math.max(currentFrame.left, left),
      math.max(currentFrame.top, top),
      targetW,
      targetH,
    );
  }
}

typedef KapiPipHoverBarBuilder = Widget Function(
  BuildContext context,
  bool hovered,
);

/// Single-line 32px translucent hover bar rendered inside [KapiRemotePipOverlay].
class KapiRemotePipHoverBar extends StatelessWidget {
  final bool hovered;
  final String title;
  final String? rttLabel;
  final bool isMuted;
  final bool showMuteButton;
  final bool isZh;
  final VoidCallback onToggleMute;
  final VoidCallback onExitPip;
  final VoidCallback onClose;
  final VoidCallback? onStartWindowDrag;
  final VoidCallback? onEndWindowDrag;

  const KapiRemotePipHoverBar({
    super.key,
    required this.hovered,
    required this.title,
    this.rttLabel,
    this.isMuted = false,
    this.showMuteButton = true,
    this.isZh = true,
    required this.onToggleMute,
    required this.onExitPip,
    required this.onClose,
    this.onStartWindowDrag,
    this.onEndWindowDrag,
  });

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !hovered,
      child: AnimatedOpacity(
        key: const Key('kapi_pip_hover_bar_opacity'),
        duration: const Duration(milliseconds: 140),
        opacity: hovered ? 1.0 : 0.0,
        child: Container(
          key: const Key('kapi_pip_hover_bar'),
          height: kKapiPipHoverBarHeight,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Color(0xE810141D),
                Color(0xC810141D),
              ],
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanStart: (_) => onStartWindowDrag?.call(),
                  onPanEnd: (_) => onEndWindowDrag?.call(),
                  onPanCancel: () => onEndWindowDrag?.call(),
                  onDoubleTap: onExitPip,
                  child: Row(
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        decoration: const BoxDecoration(
                          color: Color(0xFF22C55E),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          title,
                          key: const Key('kapi_pip_title_text'),
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            height: 1.0,
                          ),
                        ),
                      ),
                      if (rttLabel != null && rttLabel!.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Text(
                          rttLabel!,
                          maxLines: 1,
                          softWrap: false,
                          style: TextStyle(
                            color: Colors.white.withOpacity(0.68),
                            fontSize: 10.5,
                            height: 1.0,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              if (showMuteButton) ...[
                _PipIconButton(
                  key: const Key('kapi_pip_mute_btn'),
                  icon: isMuted
                      ? Icons.volume_off_rounded
                      : Icons.volume_up_outlined,
                  tooltip: isMuted
                      ? (isZh ? '取消静音' : 'Unmute')
                      : (isZh ? '静音' : 'Mute'),
                  onTap: onToggleMute,
                ),
                const SizedBox(width: 2),
              ],
              _PipIconButton(
                key: const Key('kapi_pip_restore_btn'),
                icon: Icons.open_in_full_rounded,
                tooltip: isZh ? '还原窗口' : 'Restore window',
                onTap: onExitPip,
              ),
              const SizedBox(width: 2),
              _PipIconButton(
                key: const Key('kapi_pip_close_btn'),
                icon: Icons.close_rounded,
                tooltip: isZh ? '断开连接' : 'Close',
                danger: true,
                onTap: onClose,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Hover-only always-on-top Picture-in-Picture overlay for Desktop remote
/// sessions.
///
/// Design invariants (aligned with UU Remote and verified at 368px width):
/// - **Invariant tree depth**: Always keeps `child` at slot 0 of the same
///   `MouseRegion -> DecoratedBox -> Stack` whether [active] is `true` or
///   `false`, so toggling PiP never unmounts `DesktopTab` / `RemotePage` or
///   kills active FFI sessions.
/// - **At rest** (pointer outside window): ZERO topbar chrome; 100% of the
///   mini-window renders unobstructed remote canvas.
/// - **On hover**: fades in a single-line 32px translucent dark strip with
///   ellipsized title + compact RTT indicator + 3 pure-icon buttons (Mute /
///   Restore / Close) — zero text-boxed buttons and zero wrapping.
class KapiRemotePipOverlay extends StatefulWidget {
  final Widget child;
  final bool active;
  final String title;
  final String? rttLabel;
  final bool isMuted;
  final bool showMuteButton;
  final bool isZh;
  final VoidCallback onToggleMute;
  final VoidCallback onExitPip;
  final VoidCallback onClose;
  final VoidCallback? onStartWindowDrag;
  final VoidCallback? onEndWindowDrag;

  /// Optional builder for the sibling hover bar (slot 1 of the overlay stack),
  /// allowing reactive `Obx`/`ListenableBuilder` subscriptions for title/RTT/mute
  /// without ever wrapping or reparenting [child].
  final KapiPipHoverBarBuilder? hoverBarBuilder;

  const KapiRemotePipOverlay({
    super.key,
    required this.child,
    required this.active,
    required this.title,
    this.rttLabel,
    this.isMuted = false,
    this.showMuteButton = true,
    this.isZh = true,
    required this.onToggleMute,
    required this.onExitPip,
    required this.onClose,
    this.onStartWindowDrag,
    this.onEndWindowDrag,
    this.hoverBarBuilder,
  });

  @override
  State<KapiRemotePipOverlay> createState() => _KapiRemotePipOverlayState();
}

class _KapiRemotePipOverlayState extends State<KapiRemotePipOverlay> {
  bool _hovered = false;

  @override
  void didUpdateWidget(covariant KapiRemotePipOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.active && _hovered) {
      _hovered = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      key: const Key('kapi_pip_hover_region'),
      opaque: false,
      onEnter: widget.active
          ? (_) {
              if (!_hovered) setState(() => _hovered = true);
            }
          : null,
      onExit: widget.active
          ? (_) {
              if (_hovered) setState(() => _hovered = false);
            }
          : null,
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: widget.active
            ? BoxDecoration(
                border: Border.all(
                  color: const Color(0xFF3B82F6).withOpacity(0.65),
                  width: 1.0,
                ),
              )
            : const BoxDecoration(),
        child: Stack(
          fit: StackFit.expand,
          children: [
            widget.child,
            if (widget.active)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: kKapiPipHoverBarHeight,
                child: widget.hoverBarBuilder?.call(context, _hovered) ??
                    KapiRemotePipHoverBar(
                      hovered: _hovered,
                      title: widget.title,
                      rttLabel: widget.rttLabel,
                      isMuted: widget.isMuted,
                      showMuteButton: widget.showMuteButton,
                      isZh: widget.isZh,
                      onToggleMute: widget.onToggleMute,
                      onExitPip: widget.onExitPip,
                      onClose: widget.onClose,
                      onStartWindowDrag: widget.onStartWindowDrag,
                      onEndWindowDrag: widget.onEndWindowDrag,
                    ),
              ),
          ],
        ),
      ),
    );
  }
}

class _PipIconButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool danger;

  const _PipIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.danger = false,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(5),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(5),
          hoverColor: danger
              ? const Color(0x55EF4444)
              : Colors.white.withOpacity(0.14),
          child: SizedBox(
            width: 24,
            height: 24,
            child: Icon(
              icon,
              size: 14,
              color: danger
                  ? const Color(0xFFFCA5A5)
                  : Colors.white.withOpacity(0.9),
            ),
          ),
        ),
      ),
    );
  }
}

/// Specification for a cross-OS quick shortcut command in Desktop Control Center.
class KapiCrossOsShortcutSpec {
  final String id;
  final String label;
  final String shortcutHint;
  final IconData icon;
  final String? vkName;
  final bool ctrl;
  final bool alt;
  final bool shift;
  final bool command;
  final bool isLockScreen;
  final bool isCtrlAltDel;

  const KapiCrossOsShortcutSpec({
    required this.id,
    required this.label,
    required this.shortcutHint,
    required this.icon,
    this.vkName,
    this.ctrl = false,
    this.alt = false,
    this.shift = false,
    this.command = false,
    this.isLockScreen = false,
    this.isCtrlAltDel = false,
  });
}

/// Returns peer-OS-aware quick shortcut commands for Desktop Control Center.
List<KapiCrossOsShortcutSpec> buildKapiCrossOsQuickShortcuts({
  required String peerPlatform,
  required bool isZh,
  bool sasEnabled = false,
}) {
  if (peerPlatform == kPeerPlatformMacOS) {
    return [
      KapiCrossOsShortcutSpec(
        id: 'mac_spotlight',
        label: isZh ? '聚焦搜索' : 'Spotlight',
        shortcutHint: '⌘+Space',
        icon: Icons.search_rounded,
        vkName: 'VK_SPACE',
        command: true,
      ),
      KapiCrossOsShortcutSpec(
        id: 'mac_switch_app',
        label: isZh ? '切换应用' : 'Switch App',
        shortcutHint: '⌘+Tab',
        icon: Icons.swap_horiz_rounded,
        vkName: 'VK_TAB',
        command: true,
      ),
      KapiCrossOsShortcutSpec(
        id: 'mac_mission_control',
        label: isZh ? '调度中心' : 'Mission Control',
        shortcutHint: '⌃+↑',
        icon: Icons.grid_view_rounded,
        vkName: 'VK_UP',
        ctrl: true,
      ),
      KapiCrossOsShortcutSpec(
        id: 'mac_force_quit',
        label: isZh ? '强制退出窗口' : 'Force Quit',
        shortcutHint: '⌥+⌘+Esc',
        icon: Icons.cancel_presentation_rounded,
        vkName: 'VK_ESCAPE',
        alt: true,
        command: true,
      ),
      KapiCrossOsShortcutSpec(
        id: 'mac_lock',
        label: isZh ? '锁定屏幕' : 'Lock Screen',
        shortcutHint: '⌃+⌘+Q',
        icon: Icons.lock_outline_rounded,
        isLockScreen: true,
      ),
    ];
  }

  if (peerPlatform == kPeerPlatformLinux) {
    return [
      KapiCrossOsShortcutSpec(
        id: 'linux_switch_win',
        label: isZh ? '切换窗口' : 'Switch Window',
        shortcutHint: 'Alt+Tab',
        icon: Icons.swap_horiz_rounded,
        vkName: 'VK_TAB',
        alt: true,
      ),
      KapiCrossOsShortcutSpec(
        id: 'linux_show_desktop',
        label: isZh ? '显示桌面' : 'Show Desktop',
        shortcutHint: 'Ctrl+Alt+D',
        icon: Icons.desktop_windows_outlined,
        vkName: 'VK_D',
        ctrl: true,
        alt: true,
      ),
      KapiCrossOsShortcutSpec(
        id: 'linux_terminal',
        label: isZh ? '打开终端' : 'Terminal',
        shortcutHint: 'Ctrl+Alt+T',
        icon: Icons.terminal_rounded,
        vkName: 'VK_T',
        ctrl: true,
        alt: true,
      ),
      KapiCrossOsShortcutSpec(
        id: 'linux_cad',
        label: 'Ctrl+Alt+Del',
        shortcutHint: 'SAS',
        icon: Icons.security_rounded,
        isCtrlAltDel: true,
      ),
    ];
  }

  if (peerPlatform == kPeerPlatformWindows) {
    return [
      KapiCrossOsShortcutSpec(
        id: 'win_show_desktop',
        label: isZh ? '显示桌面' : 'Show Desktop',
        shortcutHint: 'Win+D',
        icon: Icons.desktop_windows_outlined,
        vkName: 'VK_D',
        command: true,
      ),
      KapiCrossOsShortcutSpec(
        id: 'win_task_mgr',
        label: isZh ? '任务管理器' : 'Task Manager',
        shortcutHint: 'Ctrl+Shift+Esc',
        icon: Icons.monitor_heart_outlined,
        vkName: 'VK_ESCAPE',
        ctrl: true,
        shift: true,
      ),
      KapiCrossOsShortcutSpec(
        id: 'win_switch_win',
        label: isZh ? '切换窗口' : 'Switch Window',
        shortcutHint: 'Alt+Tab',
        icon: Icons.swap_horiz_rounded,
        vkName: 'VK_TAB',
        alt: true,
      ),
      KapiCrossOsShortcutSpec(
        id: 'win_lock',
        label: isZh ? '锁定屏幕' : 'Lock Screen',
        shortcutHint: 'Win+L',
        icon: Icons.lock_outline_rounded,
        isLockScreen: true,
      ),
      if (sasEnabled)
        KapiCrossOsShortcutSpec(
          id: 'win_cad',
          label: 'Ctrl+Alt+Del',
          shortcutHint: 'SAS',
          icon: Icons.security_rounded,
          isCtrlAltDel: true,
        ),
    ];
  }

  return const [];
}

/// Dispatches a [KapiCrossOsShortcutSpec] onto [ffi] using existing FFI APIs.
Future<void> dispatchKapiCrossOsShortcut(
  FFI ffi,
  KapiCrossOsShortcutSpec spec,
) async {
  if (ffi.closed) return;
  if (spec.isLockScreen) {
    await bind.sessionLockScreen(sessionId: ffi.sessionId);
    return;
  }
  if (spec.isCtrlAltDel) {
    await bind.sessionCtrlAltDel(sessionId: ffi.sessionId);
    return;
  }
  final vk = spec.vkName;
  if (vk == null || vk.isEmpty) return;
  // Control Center quick shortcuts already encode target-OS modifiers (e.g.
  // ⌘+Space / ⌃+↑ for macOS). Pre-compensate when Ctrl<->Cmd swapping is
  // enabled so Rust's `swap_modifier_key` restores the exact intended shortcut.
  var swapCtrlCmd = false;
  try {
    swapCtrlCmd = bind.sessionGetToggleOptionSync(
      sessionId: ffi.sessionId,
      arg: 'allow_swap_key',
    );
  } catch (_) {}
  final effectiveCtrl = swapCtrlCmd ? spec.command : spec.ctrl;
  final effectiveCommand = swapCtrlCmd ? spec.ctrl : spec.command;
  await bind.sessionInputKey(
    sessionId: ffi.sessionId,
    name: vk,
    down: false,
    press: true,
    alt: spec.alt,
    ctrl: effectiveCtrl,
    shift: spec.shift,
    command: effectiveCommand,
  );
}
