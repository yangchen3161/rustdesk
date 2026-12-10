import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_capsule.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_controller.dart';

/// Orientation override state controlled by the "旋转屏幕" quick button.
enum MacOrientationLock {
  system,
  portrait,
  landscape,
}

/// Computes the next forced orientation when the user taps "旋转屏幕".
MacOrientationLock nextForcedOrientationLock(Orientation currentOrientation) {
  return currentOrientation == Orientation.portrait
      ? MacOrientationLock.landscape
      : MacOrientationLock.portrait;
}

/// Applies [lock] via [SystemChrome.setPreferredOrientations].
Future<void> applyMacOrientationLock(MacOrientationLock lock) {
  switch (lock) {
    case MacOrientationLock.portrait:
      return SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
      ]);
    case MacOrientationLock.landscape:
      return SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    case MacOrientationLock.system:
      return SystemChrome.setPreferredOrientations(const []);
  }
}

/// Pure helper deciding whether the persistent portrait bottom dock should be
/// used instead of the landscape edge handle.
bool shouldUsePortraitDock(Orientation orientation) =>
    orientation == Orientation.portrait;

/// Minimal black 4-button bottom dock for portrait mode (inspired by UU Remote).
///
/// Sits naturally inside the portrait bottom letterbox area with zero occlusion
/// of the macOS desktop, while integrating single-thumb swipe gestures on the
/// dock itself (swipe left/right to switch Spaces, swipe up for Mission Control,
/// swipe down for App Exposé, long-press & drag for one-handed trackpad).
class MacPortraitBottomDock extends StatefulWidget {
  final MacGestureActionSink sink;
  final MacGestureConfigStore? configStore;
  final String peerPlatform;
  final bool isKeyboardOpen;
  final VoidCallback onDisconnect;
  final VoidCallback onToggleRotation;
  final VoidCallback onToggleKeyboard;
  final VoidCallback onOpenActions;

  const MacPortraitBottomDock({
    super.key,
    required this.sink,
    this.configStore,
    this.peerPlatform = kPeerPlatformMacOS,
    required this.isKeyboardOpen,
    required this.onDisconnect,
    required this.onToggleRotation,
    required this.onToggleKeyboard,
    required this.onOpenActions,
  });

  @override
  State<MacPortraitBottomDock> createState() => _MacPortraitBottomDockState();
}

class _MacPortraitBottomDockState extends State<MacPortraitBottomDock> {
  static const Duration _kLongPressTrackpadDelay = Duration(milliseconds: 340);
  static const double _kSwipeThreshold = 34.0;

  Timer? _longPressTimer;
  Timer? _badgeTimer;
  Offset? _dragStart;
  Offset? _lastDragPos;
  bool _trackpadMode = false;
  bool _consumedSwipe = false;
  CapsuleSwipeDirection _previewDir = CapsuleSwipeDirection.none;
  String? _statusBadge;

  MacGestureConfigStore get _store =>
      widget.configStore ?? MacGestureConfigStore.instance;

  MacShortcutDispatcher get _shortcuts =>
      MacShortcutDispatcher(widget.sink, peerPlatform: widget.peerPlatform);

  @override
  void dispose() {
    _longPressTimer?.cancel();
    _badgeTimer?.cancel();
    super.dispose();
  }

  void _showBadge(String? text, {bool transient = true}) {
    _badgeTimer?.cancel();
    if (!mounted) return;
    setState(() => _statusBadge = text);
    if (text != null && transient) {
      _badgeTimer = Timer(const Duration(milliseconds: 900), () {
        if (mounted) setState(() => _statusBadge = null);
      });
    }
  }

  void _onStripPointerDown(PointerDownEvent event) {
    _dragStart = event.position;
    _lastDragPos = event.position;
    _consumedSwipe = false;
    _previewDir = CapsuleSwipeDirection.none;
    _longPressTimer?.cancel();
    _longPressTimer = Timer(_kLongPressTrackpadDelay, () {
      if (!mounted || _consumedSwipe) return;
      widget.sink.triggerHaptic(MacHapticType.medium);
      MacTouchFeedbackBus.instance.showReticle(sticky: true);
      setState(() => _trackpadMode = true);
      _showBadge('单手触控板模式 · 移动光标', transient: false);
    });
  }

  void _onStripPointerMove(PointerMoveEvent event) {
    if (_dragStart == null || _lastDragPos == null) return;
    final delta = event.position - _lastDragPos!;
    _lastDragPos = event.position;

    if (_trackpadMode) {
      final gain = MacTouchGestureController.computeCursorGain(
        delta.distance * 60.0,
        _store.config.trackpadSensitivity,
      );
      unawaited(widget.sink.moveCursorByDelta(delta * gain, isTouchMode: false));
      return;
    }

    final total = event.position - _dragStart!;
    if (total.distance > 12.0) {
      _consumedSwipe = true;
      _longPressTimer?.cancel();
    }

    final dir = classifyCapsuleSwipe(total, threshold: _kSwipeThreshold);
    if (dir != _previewDir) {
      setState(() => _previewDir = dir);
      if (dir != CapsuleSwipeDirection.none) {
        widget.sink.triggerHaptic(MacHapticType.selection);
      }
    }
  }

  void _onStripPointerUp(PointerUpEvent event) {
    _longPressTimer?.cancel();
    if (_trackpadMode) {
      setState(() => _trackpadMode = false);
      MacTouchFeedbackBus.instance
          .hideReticle(delay: const Duration(milliseconds: 220));
      _showBadge(null);
      _resetGesture();
      return;
    }

    final dir = _previewDir;
    _resetGesture();
    switch (dir) {
      case CapsuleSwipeDirection.right:
        unawaited(_shortcuts.switchSpaceLeft());
        _showBadge('← 上一桌面');
        break;
      case CapsuleSwipeDirection.left:
        unawaited(_shortcuts.switchSpaceRight());
        _showBadge('下一桌面 →');
        break;
      case CapsuleSwipeDirection.up:
        unawaited(_shortcuts.missionControl());
        _showBadge(_previewLabel(CapsuleSwipeDirection.up));
        break;
      case CapsuleSwipeDirection.down:
        unawaited(_shortcuts.appExpose());
        _showBadge(_previewLabel(CapsuleSwipeDirection.down));
        break;
      case CapsuleSwipeDirection.none:
        break;
    }
  }

  void _onStripPointerCancel(PointerCancelEvent event) {
    _longPressTimer?.cancel();
    if (_trackpadMode) {
      setState(() => _trackpadMode = false);
      MacTouchFeedbackBus.instance.hideReticle();
      _showBadge(null);
    }
    _resetGesture();
  }

  void _resetGesture() {
    _dragStart = null;
    _lastDragPos = null;
    _consumedSwipe = false;
    if (_previewDir != CapsuleSwipeDirection.none && mounted) {
      setState(() => _previewDir = CapsuleSwipeDirection.none);
    }
  }

  String _previewLabel(CapsuleSwipeDirection dir) {
    final platform = resolveDesktopPlatform(widget.peerPlatform);
    switch (dir) {
      case CapsuleSwipeDirection.right:
        return '← 上一桌面';
      case CapsuleSwipeDirection.left:
        return '下一桌面 →';
      case CapsuleSwipeDirection.up:
        return platform == RemoteDesktopPlatform.macos
            ? '↑ Mission Control'
            : (platform == RemoteDesktopPlatform.windows
                ? '↑ 任务视图'
                : '↑ 窗口概览');
      case CapsuleSwipeDirection.down:
        return platform == RemoteDesktopPlatform.macos
            ? '↓ App Exposé'
            : '↓ 切换窗口';
      case CapsuleSwipeDirection.none:
        return '';
    }
  }

  @override
  Widget build(BuildContext context) {
    final badgeText = _previewDir != CapsuleSwipeDirection.none
        ? _previewLabel(_previewDir)
        : _statusBadge;
    final bottomInset = MediaQuery.paddingOf(context).bottom;

    return Material(
      color: const Color(0xFF0A0B0E),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (badgeText != null && badgeText.isNotEmpty)
            Container(
              width: double.infinity,
              color: const Color(0xFF14171F),
              padding: const EdgeInsets.symmetric(vertical: 4),
              alignment: Alignment.center,
              child: Text(
                badgeText,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          // Top swipe/trackpad gesture strip integrated seamlessly into the dock.
          Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: _onStripPointerDown,
            onPointerMove: _onStripPointerMove,
            onPointerUp: _onStripPointerUp,
            onPointerCancel: _onStripPointerCancel,
            child: Container(
              height: 18,
              width: double.infinity,
              decoration: BoxDecoration(
                color: _trackpadMode
                    ? Colors.blueAccent.withOpacity(0.28)
                    : Colors.transparent,
                border: Border(
                  top: BorderSide(
                    color: _trackpadMode
                        ? Colors.blueAccent.withOpacity(0.75)
                        : Colors.white.withOpacity(0.08),
                    width: 0.6,
                  ),
                ),
              ),
              alignment: Alignment.center,
              child: Container(
                width: 38,
                height: 3.5,
                decoration: BoxDecoration(
                  color: _trackpadMode
                      ? Colors.blueAccent
                      : Colors.white.withOpacity(0.28),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ),
          Padding(
            padding: EdgeInsets.only(
              top: 2,
              bottom: bottomInset > 0 ? bottomInset : 6,
            ),
            child: Row(
              children: [
                _dockButton(
                  icon: Icons.exit_to_app_rounded,
                  label: '退出远控',
                  onTap: widget.onDisconnect,
                ),
                _dockButton(
                  icon: Icons.screen_rotation_rounded,
                  label: '旋转屏幕',
                  onTap: widget.onToggleRotation,
                ),
                _dockButton(
                  icon: Icons.keyboard_outlined,
                  label: '键盘',
                  active: widget.isKeyboardOpen,
                  onTap: widget.onToggleKeyboard,
                ),
                _dockButton(
                  icon: Icons.tune_rounded,
                  label: '操作',
                  onTap: widget.onOpenActions,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _dockButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool active = false,
  }) {
    final fg = active ? const Color(0xFF4C8DFF) : Colors.white.withOpacity(0.88);
    return Expanded(
      child: InkWell(
        onTap: () {
          widget.sink.triggerHaptic(MacHapticType.selection);
          onTap();
        },
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, color: fg, size: 21),
              const SizedBox(height: 3),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: fg,
                  fontSize: 10.5,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Compact edge-docked semi-transparent handle for landscape mode.
///
/// Frees 100% of the bottom screen height so macOS Dock and editor status bars
/// remain completely unobstructed. Supports 4-way swipe shortcuts, long-press
/// one-handed trackpad, and tap to reveal compact quick triggers.
class MacLandscapeEdgeHandle extends StatefulWidget {
  final MacGestureActionSink sink;
  final MacGestureConfigStore? configStore;
  final String peerPlatform;
  final bool dockOnLeft;
  final VoidCallback onToggleKeyboard;
  final VoidCallback onOpenActions;
  final VoidCallback? onOpenMonitors;
  final VoidCallback onToggleRotation;
  final VoidCallback? onDisconnect;

  const MacLandscapeEdgeHandle({
    super.key,
    required this.sink,
    this.configStore,
    this.peerPlatform = kPeerPlatformMacOS,
    this.dockOnLeft = false,
    required this.onToggleKeyboard,
    required this.onOpenActions,
    this.onOpenMonitors,
    required this.onToggleRotation,
    this.onDisconnect,
  });

  @override
  State<MacLandscapeEdgeHandle> createState() => _MacLandscapeEdgeHandleState();
}

class _MacLandscapeEdgeHandleState extends State<MacLandscapeEdgeHandle> {
  static const Duration _kLongPressTrackpadDelay = Duration(milliseconds: 320);
  static const Duration _kIdleDimDelay = Duration(seconds: 3);
  static const double _kSwipeThreshold = 32.0;

  bool _expanded = false;
  bool _trackpadMode = false;
  bool _idleDimmed = false;
  CapsuleSwipeDirection _previewDir = CapsuleSwipeDirection.none;
  String? _badge;

  Timer? _longPressTimer;
  Timer? _idleTimer;
  Timer? _badgeTimer;
  Offset? _dragStart;
  Offset? _lastDragPos;
  bool _movedBeyondTap = false;

  MacGestureConfigStore get _store =>
      widget.configStore ?? MacGestureConfigStore.instance;

  MacShortcutDispatcher get _shortcuts =>
      MacShortcutDispatcher(widget.sink, peerPlatform: widget.peerPlatform);

  @override
  void initState() {
    super.initState();
    _scheduleIdleDim();
  }

  @override
  void dispose() {
    _longPressTimer?.cancel();
    _idleTimer?.cancel();
    _badgeTimer?.cancel();
    super.dispose();
  }

  void _scheduleIdleDim() {
    _idleTimer?.cancel();
    _idleTimer = Timer(_kIdleDimDelay, () {
      if (mounted && !_expanded && !_trackpadMode) {
        setState(() => _idleDimmed = true);
      }
    });
  }

  void _wakeUp() {
    _idleTimer?.cancel();
    if (_idleDimmed && mounted) {
      setState(() => _idleDimmed = false);
    }
  }

  void _showBadge(String? text, {bool transient = true}) {
    _badgeTimer?.cancel();
    if (!mounted) return;
    setState(() => _badge = text);
    if (text != null && transient) {
      _badgeTimer = Timer(const Duration(milliseconds: 900), () {
        if (mounted) setState(() => _badge = null);
      });
    }
  }

  void _onPointerDown(PointerDownEvent event) {
    _wakeUp();
    _dragStart = event.position;
    _lastDragPos = event.position;
    _movedBeyondTap = false;
    _previewDir = CapsuleSwipeDirection.none;
    _longPressTimer?.cancel();
    _longPressTimer = Timer(_kLongPressTrackpadDelay, () {
      if (!mounted || _movedBeyondTap) return;
      widget.sink.triggerHaptic(MacHapticType.medium);
      MacTouchFeedbackBus.instance.showReticle(sticky: true);
      setState(() {
        _trackpadMode = true;
        _expanded = false;
      });
      _showBadge('单手触控板', transient: false);
    });
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (_dragStart == null || _lastDragPos == null) return;
    final delta = event.position - _lastDragPos!;
    _lastDragPos = event.position;

    if (_trackpadMode) {
      final gain = MacTouchGestureController.computeCursorGain(
        delta.distance * 60.0,
        _store.config.trackpadSensitivity,
      );
      unawaited(widget.sink.moveCursorByDelta(delta * gain, isTouchMode: false));
      return;
    }

    final total = event.position - _dragStart!;
    if (total.distance > 10.0) {
      _movedBeyondTap = true;
      _longPressTimer?.cancel();
    }

    final dir = classifyCapsuleSwipe(total, threshold: _kSwipeThreshold);
    if (dir != _previewDir) {
      setState(() => _previewDir = dir);
      if (dir != CapsuleSwipeDirection.none) {
        widget.sink.triggerHaptic(MacHapticType.selection);
      }
    }
  }

  void _onPointerUp(PointerUpEvent event) {
    _longPressTimer?.cancel();
    if (_trackpadMode) {
      setState(() => _trackpadMode = false);
      MacTouchFeedbackBus.instance
          .hideReticle(delay: const Duration(milliseconds: 220));
      _showBadge(null);
      _resetDrag();
      _scheduleIdleDim();
      return;
    }

    if (!_movedBeyondTap) {
      widget.sink.triggerHaptic(MacHapticType.selection);
      setState(() => _expanded = !_expanded);
      _resetDrag();
      if (!_expanded) _scheduleIdleDim();
      return;
    }

    final dir = _previewDir;
    _resetDrag();
    switch (dir) {
      case CapsuleSwipeDirection.right:
        unawaited(_shortcuts.switchSpaceLeft());
        break;
      case CapsuleSwipeDirection.left:
        unawaited(_shortcuts.switchSpaceRight());
        break;
      case CapsuleSwipeDirection.up:
        unawaited(_shortcuts.missionControl());
        break;
      case CapsuleSwipeDirection.down:
        unawaited(_shortcuts.appExpose());
        break;
      case CapsuleSwipeDirection.none:
        break;
    }
    _scheduleIdleDim();
  }

  void _onPointerCancel(PointerCancelEvent event) {
    _longPressTimer?.cancel();
    if (_trackpadMode) {
      setState(() => _trackpadMode = false);
      MacTouchFeedbackBus.instance.hideReticle();
      _showBadge(null);
    }
    _resetDrag();
    _scheduleIdleDim();
  }

  void _resetDrag() {
    _dragStart = null;
    _lastDragPos = null;
    _movedBeyondTap = false;
    if (_previewDir != CapsuleSwipeDirection.none && mounted) {
      setState(() => _previewDir = CapsuleSwipeDirection.none);
    }
  }

  @override
  Widget build(BuildContext context) {
    final align =
        widget.dockOnLeft ? Alignment.centerLeft : Alignment.centerRight;

    return Positioned.fill(
      child: Align(
        alignment: align,
        child: Padding(
          padding: EdgeInsets.only(
            left: widget.dockOnLeft ? 4 : 0,
            right: widget.dockOnLeft ? 0 : 4,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!widget.dockOnLeft && _expanded) _buildQuickRail(),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_badge != null)
                    Container(
                      margin: const EdgeInsets.only(bottom: 6),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: Colors.black.withOpacity(0.8),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        _badge!,
                        style:
                            const TextStyle(color: Colors.white, fontSize: 10),
                      ),
                    ),
                  AnimatedOpacity(
                    duration: const Duration(milliseconds: 220),
                    opacity: _idleDimmed && !_expanded && !_trackpadMode
                        ? 0.36
                        : 0.92,
                    child: Listener(
                      behavior: HitTestBehavior.opaque,
                      onPointerDown: _onPointerDown,
                      onPointerMove: _onPointerMove,
                      onPointerUp: _onPointerUp,
                      onPointerCancel: _onPointerCancel,
                      child: Container(
                        width: 26,
                        height: 68,
                        decoration: BoxDecoration(
                          color: _trackpadMode
                              ? Colors.blueAccent.withOpacity(0.9)
                              : const Color(0xFF14161D).withOpacity(0.82),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: _trackpadMode
                                ? Colors.white.withOpacity(0.75)
                                : Colors.white.withOpacity(0.2),
                            width: 0.9,
                          ),
                          boxShadow: const [
                            BoxShadow(
                              color: Colors.black38,
                              blurRadius: 6,
                            ),
                          ],
                        ),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              _trackpadMode
                                  ? Icons.control_camera
                                  : (_expanded
                                      ? Icons.close
                                      : (widget.dockOnLeft
                                          ? Icons.chevron_right
                                          : Icons.chevron_left)),
                              color: Colors.white,
                              size: 16,
                            ),
                            const SizedBox(height: 3),
                            Container(
                              width: 3,
                              height: 16,
                              decoration: BoxDecoration(
                                color: Colors.white.withOpacity(0.45),
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              if (widget.dockOnLeft && _expanded) _buildQuickRail(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildQuickRail() {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 6),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFF14161D).withOpacity(0.92),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.white.withOpacity(0.16), width: 0.8),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _railAction(
            icon: Icons.keyboard_outlined,
            label: '键盘',
            onTap: () {
              setState(() => _expanded = false);
              _scheduleIdleDim();
              widget.onToggleKeyboard();
            },
          ),
          _railAction(
            icon: Icons.tune_rounded,
            label: '操作',
            onTap: () {
              setState(() => _expanded = false);
              _scheduleIdleDim();
              widget.onOpenActions();
            },
          ),
          _railAction(
            iconWidget: const MultiDisplayIcon(size: 16, color: Colors.white),
            label: '显示器',
            onTap: () {
              setState(() => _expanded = false);
              _scheduleIdleDim();
              (widget.onOpenMonitors ?? widget.onOpenActions)();
            },
          ),
          _railAction(
            icon: Icons.screen_rotation_outlined,
            label: '旋转',
            onTap: () {
              setState(() => _expanded = false);
              _scheduleIdleDim();
              widget.onToggleRotation();
            },
          ),
          if (widget.onDisconnect != null) ...[
            Container(
              width: 72,
              height: 0.7,
              margin: const EdgeInsets.symmetric(vertical: 4),
              color: Colors.white.withOpacity(0.12),
            ),
            _railAction(
              key: const ValueKey('landscape-edge-disconnect-btn'),
              icon: Icons.exit_to_app_rounded,
              label: '退出远控',
              danger: true,
              onTap: () {
                setState(() => _expanded = false);
                _scheduleIdleDim();
                widget.onDisconnect!();
              },
            ),
          ],
        ],
      ),
    );
  }

  Widget _railAction({
    Key? key,
    IconData? icon,
    Widget? iconWidget,
    required String label,
    required VoidCallback onTap,
    bool danger = false,
  }) {
    final fg = danger ? const Color(0xFFFF7B88) : Colors.white;
    return InkWell(
      key: key,
      onTap: () {
        widget.sink.triggerHaptic(MacHapticType.selection);
        onTap();
      },
      borderRadius: BorderRadius.circular(8),
      child: Container(
        decoration: danger
            ? BoxDecoration(
                color: const Color(0xFFFF5D6C).withOpacity(0.12),
                borderRadius: BorderRadius.circular(8),
              )
            : null,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            iconWidget ?? Icon(icon, color: fg, size: 16),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                color: fg,
                fontSize: 11.5,
                fontWeight: danger ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Active page inside the two-level dark action drawer.
enum MacActionDrawerPage {
  root,
  monitors,
  display,
  security,
  shortcuts,
  more,
}

/// Snapshot of a single remote monitor for the action drawer.
class MacActionDrawerDisplayItem {
  final int index;
  final int width;
  final int height;
  final double scale;
  final int originalWidth;
  final int originalHeight;

  const MacActionDrawerDisplayItem({
    required this.index,
    required this.width,
    required this.height,
    this.scale = 1.0,
    this.originalWidth = -1,
    this.originalHeight = -1,
  });
}

/// Live snapshot of remote displays and resolutions for the monitor/resolution picker.
class MacActionDrawerMonitorSnapshot {
  final List<MacActionDrawerDisplayItem> displays;
  final int currentDisplay;
  final List<RemoteResolutionPair> resolutions;
  final bool canSwitchDisplay;
  final bool canChangeResolution;

  const MacActionDrawerMonitorSnapshot({
    this.displays = const [],
    this.currentDisplay = 0,
    this.resolutions = const [],
    this.canSwitchDisplay = true,
    this.canChangeResolution = true,
  });

  MacActionDrawerDisplayItem? get activeDisplay {
    if (displays.isEmpty) return null;
    if (currentDisplay >= 0 && currentDisplay < displays.length) {
      return displays[currentDisplay];
    }
    return displays.first;
  }
}

/// Snapshot of per-session options passed into [showMacActionDrawer].
class MacActionDrawerSessionState {
  final String peerPlatform;
  final String peerVersion;
  final bool isMuted;
  final bool landscapeHandleOnLeft;
  final String imageQuality;
  final String viewStyle;
  final bool showQualityMonitor;
  final bool followRemoteCursor;
  final bool autoUnlockOnConnect;
  final bool autoLockOnDisconnect;
  final String osPassword;
  final bool supportsPrivacyMode;
  final bool isPrivacyModeOn;
  final bool isViewOnly;
  final bool isClipboardDisabled;
  final bool isRecording;
  final bool canRestartRemote;
  final bool canToggleRecording;
  final MacActionDrawerMonitorSnapshot monitors;

  const MacActionDrawerSessionState({
    this.peerPlatform = kPeerPlatformMacOS,
    this.peerVersion = '',
    this.isMuted = true,
    this.landscapeHandleOnLeft = false,
    this.imageQuality = kRemoteImageQualityBalanced,
    this.viewStyle = kRemoteViewStyleAdaptive,
    this.showQualityMonitor = false,
    this.followRemoteCursor = false,
    this.autoUnlockOnConnect = false,
    this.autoLockOnDisconnect = false,
    this.osPassword = '',
    this.supportsPrivacyMode = false,
    this.isPrivacyModeOn = false,
    this.isViewOnly = false,
    this.isClipboardDisabled = false,
    this.isRecording = false,
    this.canRestartRemote = true,
    this.canToggleRecording = true,
    this.monitors = const MacActionDrawerMonitorSnapshot(),
  });
}

class _OsPasswordModalResult {
  final bool cleared;
  final String password;

  const _OsPasswordModalResult({
    required this.cleared,
    required this.password,
  });
}

/// Unified two-level dark action drawer (bottom sheet) with a streamlined
/// Level-1 panel (quick cards, control mode, and 4 single-row submenu entries:
/// 显示 / 安全 / 系统快捷操作 / 更多) and animated Level-2 subpages.
Future<void> showMacActionDrawer({
  required BuildContext context,
  required MacGestureActionSink sink,
  required VoidCallback onToggleMute,
  required VoidCallback onToggleLandscapeHandleSide,
  required VoidCallback onOpenDisplayOptions,
  required VoidCallback onOpenMoreActions,
  MacActionDrawerSessionState sessionState =
      const MacActionDrawerSessionState(),
  MacActionDrawerPage initialPage = MacActionDrawerPage.root,
  Listenable? monitorListenable,
  MacActionDrawerMonitorSnapshot Function()? readMonitorSnapshot,
  Listenable? privacyListenable,
  bool Function()? readPrivacyModeOn,
  bool Function()? readSupportsPrivacyMode,
  bool Function()? readCanTogglePrivacyMode,
  bool Function()? readViewOnly,
  ValueChanged<int>? onSwitchDisplay,
  void Function(int display, int width, int height)? onChangeResolution,
  ValueChanged<String>? onSetImageQuality,
  ValueChanged<String>? onSetViewStyle,
  VoidCallback? onToggleQualityMonitor,
  VoidCallback? onToggleFollowRemoteCursor,
  ValueChanged<bool>? onSetAutoUnlock,
  ValueChanged<String>? onSaveOsPassword,
  ValueChanged<bool>? onSetAutoLock,
  ValueChanged<String>? onUnlockNow,
  VoidCallback? onLockNow,
  VoidCallback? onTogglePrivacyMode,
  ValueChanged<bool>? onSetViewOnly,
  VoidCallback? onSendClipboardKeystrokes,
  VoidCallback? onRefreshVideo,
  VoidCallback? onRestartRemote,
  VoidCallback? onOpenChat,
  VoidCallback? onToggleRecording,
  VoidCallback? onToggleDisableClipboard,
  ValueChanged<bool>? onLocalTextInputActiveChanged,
  VoidCallback? onDisconnect,
  MacGestureConfigStore? configStore,
}) {
  final store = configStore ?? MacGestureConfigStore.instance;
  final peerPlatform = sessionState.peerPlatform;
  final shortcuts = MacShortcutDispatcher(sink, peerPlatform: peerPlatform);
  final platform = resolveDesktopPlatform(peerPlatform);
  final isMac = platform == RemoteDesktopPlatform.macos;
  final searchLabel = isMac
      ? 'Spotlight'
      : (platform == RemoteDesktopPlatform.windows ? '搜索' : '概览');
  final copyLabel = isMac ? '复制 ⌘C' : '复制 Ctrl+C';
  final pasteLabel = isMac ? '粘贴 ⌘V' : '粘贴 Ctrl+V';
  final undoLabel = isMac ? '撤销 ⌘Z' : '撤销 Ctrl+Z';
  final safeOsLogin =
      isSafeOsLoginPeer(peerPlatform, sessionState.peerVersion);

  // Keep the current page and local edits when rotation rebuilds the route.
  var activePage = initialPage;
  var localMuted = sessionState.isMuted;
  var localHandleLeft = sessionState.landscapeHandleOnLeft;
  var localQuality = sessionState.imageQuality.isEmpty
      ? kRemoteImageQualityBalanced
      : sessionState.imageQuality;
  var localViewStyle = sessionState.viewStyle.isEmpty
      ? kRemoteViewStyleAdaptive
      : sessionState.viewStyle;
  var localQualityMonitor = sessionState.showQualityMonitor;
  var localFollowCursor = sessionState.followRemoteCursor;
  var localAutoUnlock = sessionState.autoUnlockOnConnect;
  var localAutoLock = sessionState.autoLockOnDisconnect;
  var localOsPassword = sessionState.osPassword;
  var localPrivacyMode = sessionState.isPrivacyModeOn;
  var localViewOnly = sessionState.isViewOnly;
  var localDisableClipboard = sessionState.isClipboardDisabled;
  var localRecording = sessionState.isRecording;
  var localCurrentDisplay = sessionState.monitors.currentDisplay;
  String? pendingResolutionKey;

  Widget buildDrawerRouteBody(
    BuildContext sheetCtx, {
    required bool isLandscapeSideDrawer,
  }) {
    String qualityLabel(String q) {
      switch (q) {
        case kRemoteImageQualityBest:
          return '最佳画质';
        case kRemoteImageQualityLow:
          return '流畅优先';
        case kRemoteImageQualityCustom:
          return '自定义';
        default:
          return '平衡';
      }
    }

    String cursorLabel(MacCursorVisibilityMode mode) {
      switch (mode) {
        case MacCursorVisibilityMode.alwaysHidden:
          return '纯隐身';
        case MacCursorVisibilityMode.alwaysVisible:
          return '经典箭头';
        case MacCursorVisibilityMode.smartAuto:
          return '智能隐身';
      }
    }

    String pageTitle(MacActionDrawerPage page) {
      switch (page) {
        case MacActionDrawerPage.monitors:
          return '显示器分辨率';
        case MacActionDrawerPage.display:
          return '显示';
        case MacActionDrawerPage.security:
          return '安全';
        case MacActionDrawerPage.shortcuts:
          return '系统快捷操作';
        case MacActionDrawerPage.more:
          return '更多';
        case MacActionDrawerPage.root:
          return '操作';
      }
    }

    return StatefulBuilder(
      builder: (ctx, setSheetState) {
        final cfg = store.config;
        final isDirect = cfg.preset == MacGesturePreset.directTouchScroll;
        final isLocked = sink.isCanvasLocked;
        final mediaSize = MediaQuery.sizeOf(ctx);
        final maxHeight = mediaSize.height * 0.50;

        Future<void> editOsPassword({
          bool enableAutoUnlockAfterSave = false,
          bool unlockImmediatelyAfterSave = false,
        }) async {
          final res = await _showOsPasswordModal(
            ctx,
            initialPassword: localOsPassword,
            onLocalTextInputActiveChanged: onLocalTextInputActiveChanged,
          );
          if (res == null || !ctx.mounted) return;
          if (res.cleared) {
            localOsPassword = '';
            localAutoUnlock = false;
            onSaveOsPassword?.call('');
            onSetAutoUnlock?.call(false);
            setSheetState(() {});
            return;
          }
          if (res.password.isEmpty) return;
          localOsPassword = res.password;
          onSaveOsPassword?.call(res.password);
          if (enableAutoUnlockAfterSave) {
            localAutoUnlock = true;
            onSetAutoUnlock?.call(true);
          }
          if (unlockImmediatelyAfterSave) {
            if (sheetCtx.mounted) {
              Navigator.of(sheetCtx).pop();
            }
            onUnlockNow?.call(res.password);
            return;
          }
          setSheetState(() {});
        }

        bool currentPrivacyModeOn() =>
            readPrivacyModeOn?.call() ?? localPrivacyMode;
        bool currentSupportsPrivacyMode() =>
            readSupportsPrivacyMode?.call() ?? sessionState.supportsPrivacyMode;
        bool currentViewOnly() => readViewOnly?.call() ?? localViewOnly;
        bool currentCanTogglePrivacyMode() =>
            readCanTogglePrivacyMode?.call() ?? !currentViewOnly();

        Widget buildRootContent(MacActionDrawerMonitorSnapshot monitorSnap) {
          final isPrivacyOn = currentPrivacyModeOn();
          final supportsPrivacy = currentSupportsPrivacyMode();
          final isViewOnly = currentViewOnly();
          final canTogglePrivacy = currentCanTogglePrivacyMode();
          final securitySummary = formatSecurityDrawerSummary(
            autoUnlock: localAutoUnlock,
            autoLock: localAutoLock,
          );
          final securityActive = localAutoUnlock || localAutoLock;
          final displaySummary =
              '${qualityLabel(localQuality)} · ${cursorLabel(cfg.cursorVisibility)}';
          final hasMultiDisplays =
              monitorSnap.displays.length > 1 && monitorSnap.canSwitchDisplay;
          final activeDispIdx =
              (monitorSnap.currentDisplay >= 0 &&
                      monitorSnap.currentDisplay < monitorSnap.displays.length)
                  ? monitorSnap.currentDisplay
                  : (localCurrentDisplay >= 0 &&
                          localCurrentDisplay < monitorSnap.displays.length
                      ? localCurrentDisplay
                      : 0);
          final monitorCardLabel = hasMultiDisplays
              ? '显示器 ${activeDispIdx + 1}/${monitorSnap.displays.length}'
              : '显示器分辨率';

          return Column(
            key: const ValueKey('drawer-page-root'),
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (supportsPrivacy || isPrivacyOn) ...[
                Opacity(
                  opacity: canTogglePrivacy ? 1.0 : 0.5,
                  child: Material(
                    color: isPrivacyOn
                        ? const Color(0xFF2B6CB0)
                        : const Color(0xFF2A2D36),
                    borderRadius: BorderRadius.circular(10),
                    child: InkWell(
                      key: const ValueKey('drawer-quick-privacy'),
                      borderRadius: BorderRadius.circular(10),
                      onTap: !canTogglePrivacy
                          ? null
                          : () {
                              if (readPrivacyModeOn == null) {
                                setSheetState(
                                    () => localPrivacyMode = !localPrivacyMode);
                              }
                              onTogglePrivacyMode?.call();
                            },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        child: Row(
                          children: [
                            Icon(
                              isPrivacyOn
                                  ? Icons.visibility_off_rounded
                                  : Icons.visibility_outlined,
                              size: 18,
                              color: Colors.white,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              isPrivacyOn ? '解除防窥' : '开启防窥',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const Spacer(),
                            Text(
                              !canTogglePrivacy
                                  ? (isViewOnly ? '仅观看' : '受被控端限制')
                                  : (isPrivacyOn ? '防窥保护中' : '已关闭'),
                              style: TextStyle(
                                color: Colors.white.withOpacity(0.75),
                                fontSize: 11.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
              ],
              // Tier 1: 5 compact instant action cards + compact control mode toggle.
              Row(
                children: [
                  _compactActionCard(
                    icon: localMuted
                        ? Icons.volume_off_rounded
                        : Icons.volume_up_rounded,
                    label: localMuted ? '已静音' : '声音',
                    active: !localMuted,
                    onTap: () {
                      onToggleMute();
                      setSheetState(() => localMuted = !localMuted);
                    },
                  ),
                  const SizedBox(width: 6),
                  _compactActionCard(
                    icon: isLocked
                        ? Icons.lock_rounded
                        : Icons.lock_open_rounded,
                    label: isLocked ? '已锁画布' : '锁画布',
                    active: isLocked,
                    onTap: () {
                      sink.setCanvasLocked(!isLocked);
                      setSheetState(() {});
                    },
                  ),
                  const SizedBox(width: 6),
                  _compactActionCard(
                    icon: Icons.center_focus_strong_rounded,
                    label: '复位视野',
                    onTap: () {
                      sink.resetCanvas();
                      Navigator.of(sheetCtx).pop();
                    },
                  ),
                  const SizedBox(width: 6),
                  _compactActionCard(
                    key: const ValueKey('drawer-quick-monitors'),
                    iconWidget: const MultiDisplayIcon(
                      size: 19,
                      color: Colors.white,
                    ),
                    label: monitorCardLabel,
                    active: hasMultiDisplays,
                    onTap: () => setSheetState(
                        () => activePage = MacActionDrawerPage.monitors),
                  ),
                  const SizedBox(width: 6),
                  _compactActionCard(
                    icon: Icons.desktop_mac_outlined,
                    label: '显示桌面',
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      unawaited(shortcuts.showDesktop());
                    },
                  ),
                ],
              ),
              const SizedBox(height: 8),
              // Prominent elevated Touchpad & Virtual Mouse control zone,
              // clearly differentiated from the lower utility cards.
              Container(
                key: const ValueKey('drawer-touch-control-zone'),
                padding: const EdgeInsets.fromLTRB(9, 8, 9, 8),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      const Color(0xFF3378FF)
                          .withOpacity(cfg.showVirtualMouseButtons ? 0.22 : 0.14),
                      const Color(0xFF1F2536),
                      const Color(0xFF1A1E2B),
                    ],
                  ),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: const Color(0xFF60A5FA)
                        .withOpacity(cfg.showVirtualMouseButtons ? 0.62 : 0.36),
                    width: 1.0,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.28),
                      blurRadius: 12,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: Color(0xFF5B9DFF),
                          ),
                        ),
                        const SizedBox(width: 6),
                        const Text(
                          '触控板与鼠标操控',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Color(0xFFE8F1FF),
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color:
                                    const Color(0xFF3B82FF).withOpacity(0.20),
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: const Color(0xFF60A5FA)
                                      .withOpacity(0.32),
                                  width: 0.7,
                                ),
                              ),
                              child: Text(
                                cfg.showVirtualMouseButtons
                                    ? '${isDirect ? "触屏" : "妙控板"} · 鼠标开'
                                    : (isDirect ? '直觉触屏' : '增强妙控板'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Color(0xFF9BC5FF),
                                  fontSize: 10,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.all(2.5),
                      decoration: BoxDecoration(
                        color: const Color(0xFF0C0F18).withOpacity(0.75),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: Colors.white.withOpacity(0.07),
                          width: 0.7,
                        ),
                      ),
                      child: Row(
                        children: [
                          _segmentTab(
                            label: '直觉触屏',
                            selected: isDirect,
                            verticalPadding: 6.0,
                            onTap: () {
                              unawaited(store.update(cfg.copyWith(
                                  preset: MacGesturePreset.directTouchScroll)));
                              setSheetState(() {});
                            },
                          ),
                          _segmentTab(
                            label: '增强妙控板',
                            selected: !isDirect,
                            verticalPadding: 6.0,
                            onTap: () {
                              unawaited(store.update(cfg.copyWith(
                                  preset: MacGesturePreset.enhancedTrackpad)));
                              setSheetState(() {});
                            },
                          ),
                        ],
                      ),
                    ),
                    if (isDirect) ...[
                      const SizedBox(height: 5),
                      Container(
                        key: const ValueKey('direct-touch-layout-row'),
                        padding: const EdgeInsets.all(2.5),
                        decoration: BoxDecoration(
                          color: const Color(0xFF141824).withOpacity(0.85),
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(
                            color: Colors.white.withOpacity(0.08),
                            width: 0.7,
                          ),
                        ),
                        child: Row(
                          children: [
                            _segmentTab(
                              label: '单指移屏 · 双指滚动',
                              selected: cfg.directTouchLayout ==
                                  DirectTouchScrollLayout
                                      .singleFingerPanTwoFingerScroll,
                              verticalPadding: 4.5,
                              onTap: () {
                                unawaited(store.update(cfg.copyWith(
                                  directTouchLayout: DirectTouchScrollLayout
                                      .singleFingerPanTwoFingerScroll,
                                )));
                                setSheetState(() {});
                              },
                            ),
                            _segmentTab(
                              label: '单指滚动 · 双指移屏',
                              selected: cfg.directTouchLayout ==
                                  DirectTouchScrollLayout
                                      .singleFingerScrollTwoFingerPan,
                              verticalPadding: 4.5,
                              onTap: () {
                                unawaited(store.update(cfg.copyWith(
                                  directTouchLayout: DirectTouchScrollLayout
                                      .singleFingerScrollTwoFingerPan,
                                )));
                                setSheetState(() {});
                              },
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 6),
                    Material(
                      color: cfg.showVirtualMouseButtons
                          ? const Color(0xFF2D6CF4).withOpacity(0.18)
                          : const Color(0xFF0E121C).withOpacity(0.62),
                      borderRadius: BorderRadius.circular(11),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(11),
                        onTap: () {
                          unawaited(store.update(
                            cfg.copyWith(
                              showVirtualMouseButtons:
                                  !cfg.showVirtualMouseButtons,
                            ),
                          ));
                          setSheetState(() {});
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 9, vertical: 5),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(11),
                            border: Border.all(
                              color: cfg.showVirtualMouseButtons
                                  ? const Color(0xFF60A5FA).withOpacity(0.55)
                                  : Colors.white.withOpacity(0.08),
                              width: 0.8,
                            ),
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 32,
                                height: 32,
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(9),
                                  gradient: LinearGradient(
                                    begin: Alignment.topLeft,
                                    end: Alignment.bottomRight,
                                    colors: cfg.showVirtualMouseButtons
                                        ? const [
                                            Color(0xFF4B90FF),
                                            Color(0xFF2563EB),
                                          ]
                                        : [
                                            const Color(0xFF3B82FF)
                                                .withOpacity(0.24),
                                            const Color(0xFF20273B),
                                          ],
                                  ),
                                  border: Border.all(
                                    color: const Color(0xFF93C5FD).withOpacity(
                                        cfg.showVirtualMouseButtons
                                            ? 0.65
                                            : 0.30),
                                    width: 0.7,
                                  ),
                                ),
                                child: const Icon(
                                  Icons.mouse_outlined,
                                  color: Colors.white,
                                  size: 17,
                                ),
                              ),
                              const SizedBox(width: 9),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Wrap(
                                      spacing: 5,
                                      runSpacing: 2,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        const Text(
                                          '悬浮虚拟鼠标',
                                          style: TextStyle(
                                            color: Color(0xFFF0F5FF),
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 5, vertical: 1),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFF60A5FA)
                                                .withOpacity(0.20),
                                            borderRadius:
                                                BorderRadius.circular(5),
                                          ),
                                          child: const Text(
                                            '三键 · 四向滚屏',
                                            style: TextStyle(
                                              color: Color(0xFF9BC5FF),
                                              fontSize: 9.5,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 1),
                                    Text(
                                      '左 / 中 / 右键 · 长按中键四向滚屏',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: const Color(0xFFB6C4DE)
                                            .withOpacity(0.82),
                                        fontSize: 10.5,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Transform.scale(
                                scale: 0.82,
                                child: Switch(
                                  key: const ValueKey(
                                      'switch-virtual-mouse-buttons'),
                                  value: cfg.showVirtualMouseButtons,
                                  activeColor: const Color(0xFF4C8DFF),
                                  materialTapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  onChanged: (v) {
                                    unawaited(store.update(
                                      cfg.copyWith(showVirtualMouseButtons: v),
                                    ));
                                    setSheetState(() {});
                                  },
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
              const SizedBox(height: 9),
              // Subtle labeled divider separating Touch/Mouse zone from lower utility cards.
              Row(
                children: [
                  Text(
                    '其他功能与设置',
                    style: TextStyle(
                      color: Colors.white.withOpacity(0.50),
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Container(
                      height: 0.7,
                      color: Colors.white.withOpacity(0.08),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              // Tier 2: 2x2 Level-2 category card grid.
              Row(
                children: [
                  Expanded(
                    child: _categoryGridCard(
                      key: const ValueKey('drawer-entry-display'),
                      icon: Icons.tv_rounded,
                      title: '显示',
                      subtitle: displaySummary,
                      onTap: () => setSheetState(
                          () => activePage = MacActionDrawerPage.display),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _categoryGridCard(
                      key: const ValueKey('drawer-entry-security'),
                      icon: Icons.shield_outlined,
                      title: '安全',
                      subtitle: securitySummary,
                      highlightSubtitle: securityActive,
                      onTap: () => setSheetState(
                          () => activePage = MacActionDrawerPage.security),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: _categoryGridCard(
                      key: const ValueKey('drawer-entry-shortcuts'),
                      icon: Icons.bolt_rounded,
                      title: '系统快捷操作',
                      subtitle: '窗口 · 剪贴板 · 重启',
                      onTap: () => setSheetState(
                          () => activePage = MacActionDrawerPage.shortcuts),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _categoryGridCard(
                      key: const ValueKey('drawer-entry-more'),
                      icon: Icons.tune_rounded,
                      title: '更多',
                      subtitle: '触控手势 · 聊天 · 录像',
                      onTap: () => setSheetState(
                          () => activePage = MacActionDrawerPage.more),
                    ),
                  ),
                ],
              ),
              if (hasMultiDisplays) ...[
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _sectionTitle('切换显示器'),
                    Text(
                      '当前显示器 ${activeDispIdx + 1}/${monitorSnap.displays.length}',
                      style: const TextStyle(
                        color: Color(0xFF60A5FA),
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Container(
                  key: const ValueKey('drawer-root-monitor-switcher'),
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2A2D36),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      for (var i = 0; i < monitorSnap.displays.length; i++)
                        _segmentTab(
                          label: '显示器 ${i + 1}',
                          selected: i == activeDispIdx,
                          verticalPadding: 7.0,
                          onTap: () {
                            if (i == activeDispIdx) return;
                            setSheetState(() {
                              localCurrentDisplay = i;
                              pendingResolutionKey = null;
                            });
                            onSwitchDisplay?.call(i);
                          },
                        ),
                    ],
                  ),
                ),
              ],
            ],
          );
        }

          Widget buildDisplaySubpage() {
            return Column(
              key: const ValueKey('drawer-page-display'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _sectionTitle('光标显示'),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2A2D36),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      _segmentTab(
                        label: '智能隐身',
                        selected: cfg.cursorVisibility ==
                            MacCursorVisibilityMode.smartAuto,
                        onTap: () {
                          unawaited(store.update(cfg.copyWith(
                              cursorVisibility:
                                  MacCursorVisibilityMode.smartAuto)));
                          setSheetState(() {});
                        },
                      ),
                      _segmentTab(
                        label: '纯隐身',
                        selected: cfg.cursorVisibility ==
                            MacCursorVisibilityMode.alwaysHidden,
                        onTap: () {
                          unawaited(store.update(cfg.copyWith(
                              cursorVisibility:
                                  MacCursorVisibilityMode.alwaysHidden)));
                          setSheetState(() {});
                        },
                      ),
                      _segmentTab(
                        label: '经典箭头',
                        selected: cfg.cursorVisibility ==
                            MacCursorVisibilityMode.alwaysVisible,
                        onTap: () {
                          unawaited(store.update(cfg.copyWith(
                              cursorVisibility:
                                  MacCursorVisibilityMode.alwaysVisible)));
                          setSheetState(() {});
                        },
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                _sectionTitle('画质清晰度'),
                const SizedBox(height: 8),
                Row(
                  children: [
                    _choicePill(
                      label: '最佳画质',
                      selected: localQuality == kRemoteImageQualityBest,
                      onTap: () {
                        setSheetState(
                            () => localQuality = kRemoteImageQualityBest);
                        onSetImageQuality?.call(kRemoteImageQualityBest);
                      },
                    ),
                    const SizedBox(width: 6),
                    _choicePill(
                      label: '平衡',
                      selected: localQuality == kRemoteImageQualityBalanced,
                      onTap: () {
                        setSheetState(
                            () => localQuality = kRemoteImageQualityBalanced);
                        onSetImageQuality?.call(kRemoteImageQualityBalanced);
                      },
                    ),
                    const SizedBox(width: 6),
                    _choicePill(
                      label: '流畅优先',
                      selected: localQuality == kRemoteImageQualityLow,
                      onTap: () {
                        setSheetState(
                            () => localQuality = kRemoteImageQualityLow);
                        onSetImageQuality?.call(kRemoteImageQualityLow);
                      },
                    ),
                    const SizedBox(width: 6),
                    _choicePill(
                      label: '自定义',
                      selected: localQuality == kRemoteImageQualityCustom,
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        onSetImageQuality?.call(kRemoteImageQualityCustom);
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                _sectionTitle('画面适配'),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2A2D36),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      _segmentTab(
                        label: '自适应屏幕',
                        selected: localViewStyle != kRemoteViewStyleOriginal,
                        onTap: () {
                          setSheetState(
                              () => localViewStyle = kRemoteViewStyleAdaptive);
                          onSetViewStyle?.call(kRemoteViewStyleAdaptive);
                        },
                      ),
                      _segmentTab(
                        label: '原始比例',
                        selected: localViewStyle == kRemoteViewStyleOriginal,
                        onTap: () {
                          setSheetState(
                              () => localViewStyle = kRemoteViewStyleOriginal);
                          onSetViewStyle?.call(kRemoteViewStyleOriginal);
                        },
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF23262F),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    children: [
                      _switchTile(
                        title: '连接质量监控浮窗（P2P/Relay）',
                        value: localQualityMonitor,
                        onChanged: (v) {
                          setSheetState(() => localQualityMonitor = v);
                          onToggleQualityMonitor?.call();
                        },
                      ),
                      _divider(),
                      _switchTile(
                        title: '远端光标跟随',
                        value: localFollowCursor,
                        onChanged: (v) {
                          setSheetState(() => localFollowCursor = v);
                          onToggleFollowRemoteCursor?.call();
                        },
                      ),
                      _divider(),
                      _submenuRow(
                        iconWidget: MultiDisplayIcon(
                          size: 18,
                          color: Colors.white.withOpacity(0.86),
                        ),
                        title: '显示器分辨率',
                        trailingText: '切屏 · 分辨率',
                        onTap: () => setSheetState(
                            () => activePage = MacActionDrawerPage.monitors),
                      ),
                      _divider(),
                      _submenuRow(
                        icon: Icons.settings_display_rounded,
                        title: '编码与高级显示设置',
                        trailingText: '高级选项',
                        onTap: () {
                          Navigator.of(sheetCtx).pop();
                          onOpenDisplayOptions();
                        },
                      ),
                    ],
                  ),
                ),
              ],
            );
          }

          Widget buildSecuritySubpage() {
            return Column(
              key: const ValueKey('drawer-page-security'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: double.infinity,
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      _sectionTitle('锁屏与解锁（两项独立生效）'),
                      if (sessionState.peerVersion.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: safeOsLogin
                                ? const Color(0xFF10B981).withOpacity(0.16)
                                : const Color(0xFFF59E0B).withOpacity(0.16),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            safeOsLogin
                                ? '✓ ${sessionState.peerVersion} 锁屏安全检测'
                                : '⚠ ${sessionState.peerVersion} 旧版',
                            style: TextStyle(
                              color: safeOsLogin
                                  ? const Color(0xFF34D399)
                                  : const Color(0xFFFBBF24),
                              fontSize: 10.5,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF23262F),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    children: [
                      _switchTile(
                        switchKey: const ValueKey('switch-auto-unlock'),
                        title: '远程开始，自动解锁',
                        subtitle: '连上电脑且处于锁屏时自动输入密码',
                        value: localAutoUnlock,
                        onChanged: (v) {
                          if (v && localOsPassword.isEmpty) {
                            unawaited(editOsPassword(
                                enableAutoUnlockAfterSave: true));
                            return;
                          }
                          setSheetState(() => localAutoUnlock = v);
                          onSetAutoUnlock?.call(v);
                        },
                      ),
                      _divider(),
                      _submenuRow(
                        key: const ValueKey('row-os-password'),
                        icon: Icons.key_rounded,
                        title: '操作系统密码',
                        trailingText:
                            localOsPassword.isNotEmpty ? '已保存 ••••••' : '未设置',
                        highlightTrailing: localOsPassword.isNotEmpty,
                        onTap: () => unawaited(editOsPassword()),
                      ),
                      _divider(),
                      _switchTile(
                        switchKey: const ValueKey('switch-auto-lock'),
                        title: '远程结束，自动锁屏',
                        subtitle: '退出远控连接时自动锁定电脑',
                        value: localAutoLock,
                        onChanged: (v) {
                          setSheetState(() => localAutoLock = v);
                          onSetAutoLock?.call(v);
                        },
                      ),
                    ],
                  ),
                ),
                if (localAutoUnlock && !safeOsLogin) ...[
                  const SizedBox(height: 8),
                  Container(
                    key: const ValueKey('security-legacy-peer-warning'),
                    width: double.infinity,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF59E0B).withOpacity(0.12),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: const Color(0xFFF59E0B).withOpacity(0.32),
                        width: 0.8,
                      ),
                    ),
                    child: const Text(
                      '提示：当前被控端不支持锁屏界面检测（需 macOS/Windows ≥ 1.5.1），未锁屏时连上可能将密码输入到当前焦点窗口，建议升级电脑端或同时开启「远程结束，自动锁屏」。',
                      style: TextStyle(
                        color: Color(0xFFFDE68A),
                        fontSize: 11,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: _pillButton(
                        key: const ValueKey('btn-unlock-now'),
                        icon: Icons.lock_open_rounded,
                        label: '立即解锁',
                        onTap: () {
                          if (localOsPassword.isEmpty) {
                            unawaited(editOsPassword(
                                unlockImmediatelyAfterSave: true));
                            return;
                          }
                          Navigator.of(sheetCtx).pop();
                          onUnlockNow?.call(localOsPassword);
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _pillButton(
                        key: const ValueKey('btn-lock-now'),
                        icon: Icons.lock_outline_rounded,
                        label: '立即锁屏',
                        onTap: () {
                          Navigator.of(sheetCtx).pop();
                          onLockNow?.call();
                        },
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                _sectionTitle('防窥与只读保护'),
                const SizedBox(height: 8),
                Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF23262F),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    children: [
                      if (currentSupportsPrivacyMode() ||
                          currentPrivacyModeOn()) ...[
                        _switchTile(
                          switchKey: const ValueKey('drawer-security-privacy'),
                          title: currentPrivacyModeOn()
                              ? '防窥模式（点击解除）'
                              : '防窥模式',
                          subtitle: !currentCanTogglePrivacyMode()
                              ? (currentViewOnly()
                                  ? '仅观看模式下不可切换'
                                  : '当前权限下不可切换')
                              : '被控端显示防窥壁纸或黑屏',
                          value: currentPrivacyModeOn(),
                          onChanged: !currentCanTogglePrivacyMode()
                              ? null
                              : (v) {
                                  if (readPrivacyModeOn == null) {
                                    setSheetState(() => localPrivacyMode = v);
                                  }
                                  onTogglePrivacyMode?.call();
                                },
                        ),
                        _divider(),
                      ],
                      _switchTile(
                        title: '仅观看模式',
                        subtitle: '禁用远程键鼠输入防误触',
                        value: currentViewOnly(),
                        onChanged: (v) {
                          setSheetState(() => localViewOnly = v);
                          onSetViewOnly?.call(v);
                        },
                      ),
                    ],
                  ),
                ),
              ],
            );
          }

          Widget buildShortcutsSubpage() {
            return Column(
              key: const ValueKey('drawer-page-shortcuts'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _sectionTitle('窗口与多桌面'),
                const SizedBox(height: 8),
                _gridButtons([
                  _GridBtnSpec(
                    icon: Icons.grid_view_rounded,
                    label: '所有窗口',
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      unawaited(shortcuts.missionControl());
                    },
                  ),
                  _GridBtnSpec(
                    icon: Icons.desktop_mac_outlined,
                    label: '显示桌面',
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      unawaited(shortcuts.showDesktop());
                    },
                  ),
                  _GridBtnSpec(
                    icon: Icons.swap_horiz_rounded,
                    label: '切应用',
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      unawaited(shortcuts.switchApp());
                    },
                  ),
                  _GridBtnSpec(
                    icon: Icons.chevron_left_rounded,
                    label: '上一桌面',
                    onTap: () => unawaited(shortcuts.switchSpaceLeft()),
                  ),
                  _GridBtnSpec(
                    icon: Icons.chevron_right_rounded,
                    label: '下一桌面',
                    onTap: () => unawaited(shortcuts.switchSpaceRight()),
                  ),
                  _GridBtnSpec(
                    icon: Icons.search_rounded,
                    label: searchLabel,
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      unawaited(shortcuts.spotlight());
                    },
                  ),
                  if (peerPlatform == kPeerPlatformMacOS)
                    _GridBtnSpec(
                      icon: Icons.dock_rounded,
                      label: '程序坞',
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        unawaited(shortcuts.toggleDock());
                      },
                    ),
                ]),
                const SizedBox(height: 14),
                _sectionTitle('编辑与导航'),
                const SizedBox(height: 8),
                _gridButtons([
                  _GridBtnSpec(
                    icon: Icons.arrow_back_rounded,
                    label: '后退',
                    onTap: () => unawaited(shortcuts.navigateBack(
                        useCmdBracket: cfg.useCmdBracketForNav)),
                  ),
                  _GridBtnSpec(
                    icon: Icons.arrow_forward_rounded,
                    label: '前进',
                    onTap: () => unawaited(shortcuts.navigateForward(
                        useCmdBracket: cfg.useCmdBracketForNav)),
                  ),
                  _GridBtnSpec(
                    icon: Icons.undo_rounded,
                    label: undoLabel,
                    onTap: () => unawaited(shortcuts.undo()),
                  ),
                  _GridBtnSpec(
                    icon: Icons.content_copy_rounded,
                    label: copyLabel,
                    onTap: () => unawaited(shortcuts.copy()),
                  ),
                  _GridBtnSpec(
                    icon: Icons.content_paste_rounded,
                    label: pasteLabel,
                    onTap: () => unawaited(shortcuts.paste()),
                  ),
                  _GridBtnSpec(
                    icon: Icons.keyboard_alt_outlined,
                    label: '键入剪贴板',
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      onSendClipboardKeystrokes?.call();
                    },
                  ),
                ]),
                const SizedBox(height: 14),
                _sectionTitle('系统与运维'),
                const SizedBox(height: 8),
                _gridButtons([
                  _GridBtnSpec(
                    icon: Icons.refresh_rounded,
                    label: '刷新画面',
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      onRefreshVideo?.call();
                    },
                  ),
                  if (sessionState.canRestartRemote)
                    _GridBtnSpec(
                      icon: Icons.restart_alt_rounded,
                      label: '重启设备',
                      danger: true,
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        onRestartRemote?.call();
                      },
                    ),
                  _GridBtnSpec(
                    icon: Icons.more_horiz_rounded,
                    label: '更多系统命令',
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      onOpenMoreActions();
                    },
                  ),
                ]),
              ],
            );
          }

          Widget buildMoreSubpage() {
            return Column(
              key: const ValueKey('drawer-page-more'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _sectionTitle('远控工具'),
                const SizedBox(height: 8),
                _gridButtons([
                  _GridBtnSpec(
                    icon: Icons.chat_bubble_outline_rounded,
                    label: '文字聊天',
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      onOpenChat?.call();
                    },
                  ),
                  if (sessionState.canToggleRecording)
                    _GridBtnSpec(
                      icon: localRecording
                          ? Icons.stop_circle_outlined
                          : Icons.fiber_manual_record_outlined,
                      label: localRecording ? '停止录像' : '开始录像',
                      active: localRecording,
                      onTap: () {
                        setSheetState(() => localRecording = !localRecording);
                        onToggleRecording?.call();
                      },
                    ),
                  _GridBtnSpec(
                    icon: Icons.more_horiz_rounded,
                    label: '原生菜单',
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      onOpenMoreActions();
                    },
                  ),
                ]),
                const SizedBox(height: 14),
                _sectionTitle('触控与手势设置'),
                const SizedBox(height: 8),
                Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF23262F),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    children: [
                      _switchTile(
                        title: '自然滚动方向',
                        value: cfg.naturalScroll,
                        onChanged: (v) {
                          unawaited(
                              store.update(cfg.copyWith(naturalScroll: v)));
                          setSheetState(() {});
                        },
                      ),
                      _divider(),
                      _switchTile(
                        title: '系统侧滑返回 → 远端后退',
                        value: cfg.backGestureToMacBack,
                        onChanged: (v) {
                          unawaited(store
                              .update(cfg.copyWith(backGestureToMacBack: v)));
                          setSheetState(() {});
                        },
                      ),
                      _divider(),
                      _switchTile(
                        title: '三指下滑切换窗口（可能触发截屏）',
                        value: cfg.enableThreeFingerSwipeDown,
                        onChanged: (v) {
                          unawaited(store.update(
                              cfg.copyWith(enableThreeFingerSwipeDown: v)));
                          setSheetState(() {});
                        },
                      ),
                      _divider(),
                      _switchTile(
                        title: '横屏侧边拉手停靠左侧',
                        value: localHandleLeft,
                        onChanged: (v) {
                          onToggleLandscapeHandleSide();
                          setSheetState(() => localHandleLeft = v);
                        },
                      ),
                      _divider(),
                      _switchTile(
                        title: '禁用剪贴板同步',
                        value: localDisableClipboard,
                        onChanged: (v) {
                          setSheetState(() => localDisableClipboard = v);
                          onToggleDisableClipboard?.call();
                        },
                      ),
                      _divider(),
                      _switchTile(
                        title: '统一触屏增强模式（关闭切回原版）',
                        value: cfg.enabledOverride ?? true,
                        onChanged: (v) {
                          unawaited(
                              store.update(cfg.copyWith(enabledOverride: v)));
                          if (!v) {
                            Navigator.of(sheetCtx).pop();
                          } else {
                            setSheetState(() {});
                          }
                        },
                      ),
                    ],
                  ),
                ),
              ],
            );
          }

          Widget buildMonitorsSubpage(
              MacActionDrawerMonitorSnapshot monitorSnap) {
            final activeDispIdx =
                (monitorSnap.currentDisplay >= 0 &&
                        monitorSnap.currentDisplay < monitorSnap.displays.length)
                    ? monitorSnap.currentDisplay
                    : (localCurrentDisplay >= 0 &&
                            localCurrentDisplay < monitorSnap.displays.length
                        ? localCurrentDisplay
                        : 0);
            final activeDisp = monitorSnap.displays.isNotEmpty
                ? monitorSnap.displays[activeDispIdx]
                : null;
            final effective = activeDisp != null
                ? resolveEffectiveDisplayResolution(
                    width: activeDisp.width,
                    height: activeDisp.height,
                    scale: activeDisp.scale,
                    peerPlatform: peerPlatform,
                    supportedResolutions: monitorSnap.resolutions,
                  )
                : null;
            if (effective != null && pendingResolutionKey == effective.key) {
              pendingResolutionKey = null;
            }
            final options = effective != null
                ? classifyResolutionOptions(
                    resolutions: monitorSnap.resolutions,
                    peerPlatform: peerPlatform,
                    current: effective,
                    originalWidth: activeDisp?.originalWidth ?? -1,
                    originalHeight: activeDisp?.originalHeight ?? -1,
                  )
                : const <ClassifiedResolutionOption>[];
            final hiDpiOptions =
                options.where((o) => o.isHiDpi).toList(growable: false);
            final physical1xOptions =
                options.where((o) => o.isPhysical1x).toList(growable: false);
            final hasMacHiDpiSplit =
                hiDpiOptions.isNotEmpty && physical1xOptions.isNotEmpty;
            final origW = activeDisp?.originalWidth ?? -1;
            final origH = activeDisp?.originalHeight ?? -1;
            final canRestoreOriginal = monitorSnap.canChangeResolution &&
                origW > 0 &&
                origH > 0 &&
                effective != null &&
                (origW != effective.width || origH != effective.height) &&
                options.any((o) => o.width == origW && o.height == origH);

            Widget buildResolutionRows(List<ClassifiedResolutionOption> list) {
              return Container(
                decoration: BoxDecoration(
                  color: const Color(0xFF23262F),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  children: [
                    for (var idx = 0; idx < list.length; idx++) ...[
                      if (idx > 0) _divider(),
                      Builder(builder: (_) {
                        final opt = list[idx];
                        final isSelected = opt.isCurrent;
                        final isPending = pendingResolutionKey == opt.key &&
                            !opt.isCurrent;
                        return InkWell(
                          key: ValueKey('drawer-res-${opt.key}'),
                          borderRadius: BorderRadius.vertical(
                            top: idx == 0
                                ? const Radius.circular(12)
                                : Radius.zero,
                            bottom: idx == list.length - 1
                                ? const Radius.circular(12)
                                : Radius.zero,
                          ),
                          onTap: () {
                            if (!monitorSnap.canChangeResolution) return;
                            if (opt.isCurrent) return;
                            setSheetState(
                                () => pendingResolutionKey = opt.key);
                            onChangeResolution?.call(
                                activeDispIdx, opt.width, opt.height);
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 10),
                            decoration: BoxDecoration(
                              color: isSelected
                                  ? const Color(0xFF3378FF).withOpacity(0.14)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.vertical(
                                top: idx == 0
                                    ? const Radius.circular(12)
                                    : Radius.zero,
                                bottom: idx == list.length - 1
                                    ? const Radius.circular(12)
                                    : Radius.zero,
                              ),
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Row(
                                    children: [
                                      Text(
                                        opt.label,
                                        style: TextStyle(
                                          color: isSelected
                                              ? const Color(0xFF93C5FD)
                                              : Colors.white.withOpacity(0.92),
                                          fontSize: 13,
                                          fontWeight: isSelected
                                              ? FontWeight.w600
                                              : FontWeight.w500,
                                        ),
                                      ),
                                      if (opt.isHiDpi) ...[
                                        const SizedBox(width: 6),
                                        _resBadge(
                                          'HiDPI',
                                          bg: const Color(0xFF3378FF)
                                              .withOpacity(0.18),
                                          fg: const Color(0xFF93C5FD),
                                        ),
                                      ] else if (opt.isPhysical1x) ...[
                                        const SizedBox(width: 6),
                                        _resBadge(
                                          '1x 物理',
                                          bg: Colors.white.withOpacity(0.08),
                                          fg: Colors.white.withOpacity(0.62),
                                        ),
                                      ],
                                      if (opt.isOriginal) ...[
                                        const SizedBox(width: 6),
                                        _resBadge(
                                          '原始',
                                          bg: const Color(0xFF10B981)
                                              .withOpacity(0.18),
                                          fg: const Color(0xFF6EE7B7),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                if (isPending)
                                  Text(
                                    '切换中…',
                                    style: TextStyle(
                                      color: Colors.white.withOpacity(0.55),
                                      fontSize: 11.5,
                                    ),
                                  )
                                else if (isSelected)
                                  const Icon(
                                    Icons.check_circle_rounded,
                                    color: Color(0xFF60A5FA),
                                    size: 18,
                                  ),
                              ],
                            ),
                          ),
                        );
                      }),
                    ],
                  ],
                ),
              );
            }

            return Column(
              key: const ValueKey('drawer-page-monitors'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _sectionTitle(monitorSnap.displays.length > 1
                        ? '多显示器切换（共 ${monitorSnap.displays.length} 台）'
                        : '当前显示器'),
                    if (effective != null)
                      Flexible(
                        child: Text(
                          effective.isHiDpi
                              ? '逻辑 ${effective.label} · 2x'
                              : effective.label,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Color(0xFF60A5FA),
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                if (monitorSnap.displays.length > 1 &&
                    monitorSnap.canSwitchDisplay)
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (var i = 0; i < monitorSnap.displays.length; i++)
                        Builder(builder: (_) {
                          final d = monitorSnap.displays[i];
                          final dispEff = resolveEffectiveDisplayResolution(
                            width: d.width,
                            height: d.height,
                            scale: d.scale,
                            peerPlatform: peerPlatform,
                          );
                          final selected = i == activeDispIdx;
                          return InkWell(
                            key: ValueKey('drawer-monitor-$i'),
                            borderRadius: BorderRadius.circular(10),
                            onTap: () {
                              if (selected) return;
                              setSheetState(() {
                                localCurrentDisplay = i;
                                pendingResolutionKey = null;
                              });
                              onSwitchDisplay?.call(i);
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 12, vertical: 9),
                              decoration: BoxDecoration(
                                color: selected
                                    ? const Color(0xFF3378FF).withOpacity(0.2)
                                    : const Color(0xFF23262F),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: selected
                                      ? const Color(0xFF60A5FA)
                                      : Colors.white.withOpacity(0.1),
                                  width: selected ? 1.1 : 0.8,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.monitor_rounded,
                                    size: 16,
                                    color: selected
                                        ? const Color(0xFF60A5FA)
                                        : Colors.white.withOpacity(0.75),
                                  ),
                                  const SizedBox(width: 6),
                                  Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        '显示器 ${i + 1}',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontSize: 12.5,
                                          fontWeight: selected
                                              ? FontWeight.w600
                                              : FontWeight.w500,
                                        ),
                                      ),
                                      Text(
                                        dispEff.label,
                                        style: TextStyle(
                                          color: Colors.white.withOpacity(0.55),
                                          fontSize: 10.5,
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          );
                        }),
                    ],
                  )
                else if (effective != null)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                      color: const Color(0xFF23262F),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.monitor_rounded,
                          color: Color(0xFF60A5FA),
                          size: 18,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                '显示器 1',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                effective.summaryLabel,
                                style: TextStyle(
                                  color: Colors.white.withOpacity(0.62),
                                  fontSize: 11.5,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _sectionTitle('分辨率设置'),
                    if (canRestoreOriginal)
                      InkWell(
                        key: const ValueKey('drawer-res-restore-original'),
                        borderRadius: BorderRadius.circular(8),
                        onTap: () {
                          setSheetState(() =>
                              pendingResolutionKey = '${origW}x$origH');
                          onChangeResolution?.call(activeDispIdx, origW, origH);
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: const Color(0xFF10B981).withOpacity(0.16),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            '恢复原始 $origW×$origH',
                            style: const TextStyle(
                              color: Color(0xFF6EE7B7),
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                if (!monitorSnap.canChangeResolution)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFF23262F),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      '当前无键鼠控制权限，无法切换远端分辨率',
                      style: TextStyle(
                        color: Colors.white.withOpacity(0.55),
                        fontSize: 12,
                      ),
                    ),
                  )
                else if (options.length <= 1)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFF23262F),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      '当前显示器无可切换的其他分辨率',
                      style: TextStyle(
                        color: Colors.white.withOpacity(0.55),
                        fontSize: 12,
                      ),
                    ),
                  )
                else if (hasMacHiDpiSplit) ...[
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(
                      'Retina HiDPI（推荐 · 清晰缩放）',
                      style: TextStyle(
                        color: Colors.white.withOpacity(0.58),
                        fontSize: 11,
                      ),
                    ),
                  ),
                  buildResolutionRows(hiDpiOptions),
                  const SizedBox(height: 12),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(
                      '1x 物理分辨率（原生像素，字号较小）',
                      style: TextStyle(
                        color: Colors.white.withOpacity(0.5),
                        fontSize: 11,
                      ),
                    ),
                  ),
                  buildResolutionRows(physical1xOptions),
                ] else
                  buildResolutionRows(options),
                const SizedBox(height: 14),
                Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF23262F),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: _submenuRow(
                    icon: Icons.settings_display_rounded,
                    title: '编码与虚拟显示器设置',
                    trailingText: '高级选项',
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      onOpenDisplayOptions();
                    },
                  ),
                ),
              ],
            );
          }

          Widget buildActiveBody(MacActionDrawerMonitorSnapshot monitorSnap) {
            switch (activePage) {
              case MacActionDrawerPage.root:
                return buildRootContent(monitorSnap);
              case MacActionDrawerPage.monitors:
                return buildMonitorsSubpage(monitorSnap);
              case MacActionDrawerPage.display:
                return buildDisplaySubpage();
              case MacActionDrawerPage.security:
                return buildSecuritySubpage();
              case MacActionDrawerPage.shortcuts:
                return buildShortcutsSubpage();
              case MacActionDrawerPage.more:
                return buildMoreSubpage();
            }
          }

          Widget buildAnimatedBody(MacActionDrawerMonitorSnapshot monitorSnap) {
            return AnimatedSwitcher(
              duration: const Duration(milliseconds: 180),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              transitionBuilder: (child, anim) {
                return FadeTransition(
                  opacity: anim,
                  child: child,
                );
              },
              child: buildActiveBody(monitorSnap),
            );
          }

          Widget buildBackButton() {
            return InkWell(
              key: const ValueKey('drawer-back-btn'),
              borderRadius: BorderRadius.circular(8),
              onTap: () =>
                  setSheetState(() => activePage = MacActionDrawerPage.root),
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.chevron_left_rounded,
                      color: Color(0xFF60A5FA),
                      size: 20,
                    ),
                    Text(
                      '返回',
                      style: TextStyle(
                        color: Color(0xFF60A5FA),
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            );
          }

          Widget buildSheetShell(MacActionDrawerMonitorSnapshot monitorSnap) {
            if (isLandscapeSideDrawer) {
              final maxWidth = mediaSize.width * 0.50;
              final minWidth = math.min(280.0, maxWidth);
              final drawerWidth =
                  (mediaSize.width * 0.46).clamp(minWidth, maxWidth).toDouble();
              return Container(
                key: const ValueKey('mac-action-drawer-shell'),
                width: drawerWidth,
                height: double.infinity,
                decoration: const BoxDecoration(
                  color: Color(0xFF181A20),
                  borderRadius:
                      BorderRadius.horizontal(left: Radius.circular(18)),
                ),
                child: SafeArea(
                  left: false,
                  child: Column(
                    children: [
                      Container(
                        padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
                        decoration: BoxDecoration(
                          border: Border(
                            bottom: BorderSide(
                              color: Colors.white.withOpacity(0.08),
                              width: 0.6,
                            ),
                          ),
                        ),
                        child: Row(
                          children: [
                            if (activePage != MacActionDrawerPage.root)
                              buildBackButton()
                            else
                              const SizedBox(width: 40),
                            Expanded(
                              child: Text(
                                pageTitle(activePage),
                                textAlign: TextAlign.center,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            InkWell(
                              key: const ValueKey('drawer-close-btn'),
                              borderRadius: BorderRadius.circular(8),
                              onTap: () => Navigator.of(sheetCtx).pop(),
                              child: SizedBox(
                                width: 40,
                                height: 30,
                                child: Center(
                                  child: Icon(
                                    Icons.close_rounded,
                                    color: Colors.white.withOpacity(0.76),
                                    size: 19,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: _MacDrawerScrollViewport(
                          pageKey: activePage,
                          padding: const EdgeInsets.fromLTRB(14, 10, 14, 16),
                          child: buildAnimatedBody(monitorSnap),
                        ),
                      ),
                      if (onDisconnect != null)
                        Container(
                          padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
                          decoration: BoxDecoration(
                            border: Border(
                              top: BorderSide(
                                color: Colors.white.withOpacity(0.08),
                                width: 0.6,
                              ),
                            ),
                          ),
                          child: Material(
                            color: const Color(0xFFFF5D6C).withOpacity(0.14),
                            borderRadius: BorderRadius.circular(10),
                            child: InkWell(
                              key: const ValueKey(
                                  'drawer-landscape-disconnect-btn'),
                              borderRadius: BorderRadius.circular(10),
                              onTap: () {
                                sink.triggerHaptic(MacHapticType.selection);
                                Navigator.of(sheetCtx).pop();
                                onDisconnect();
                              },
                              child: Container(
                                width: double.infinity,
                                padding:
                                    const EdgeInsets.symmetric(vertical: 9),
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: const Color(0xFFFF5D6C)
                                        .withOpacity(0.32),
                                    width: 0.8,
                                  ),
                                ),
                                child: const Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Icon(
                                      Icons.exit_to_app_rounded,
                                      size: 16,
                                      color: Color(0xFFFF7B88),
                                    ),
                                    SizedBox(width: 6),
                                    Text(
                                      '退出远控',
                                      style: TextStyle(
                                        color: Color(0xFFFF7B88),
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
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
              );
            }

            return _PortraitDrawerSheet(
              maxHeight: maxHeight,
              headerChildren: [
                if (activePage != MacActionDrawerPage.root)
                  Container(
                    padding: const EdgeInsets.fromLTRB(6, 4, 14, 6),
                    decoration: BoxDecoration(
                      border: Border(
                        bottom: BorderSide(
                          color: Colors.white.withOpacity(0.08),
                          width: 0.6,
                        ),
                      ),
                    ),
                    child: Row(
                      children: [
                        buildBackButton(),
                        Expanded(
                          child: Text(
                            pageTitle(activePage),
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 52),
                      ],
                    ),
                  ),
              ],
              body: _MacDrawerScrollViewport(
                pageKey: activePage,
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 16),
                child: buildAnimatedBody(monitorSnap),
              ),
            );
          }

          final listenables = <Listenable>[
            if (monitorListenable != null) monitorListenable,
            if (privacyListenable != null) privacyListenable,
          ];
          if (listenables.isNotEmpty) {
            final combined = listenables.length == 1
                ? listenables.first
                : Listenable.merge(listenables);
            return AnimatedBuilder(
              animation: combined,
              builder: (_, __) => buildSheetShell(
                  readMonitorSnapshot?.call() ?? sessionState.monitors),
            );
          }
          return buildSheetShell(
              readMonitorSnapshot?.call() ?? sessionState.monitors);
      },
    );
  }

  final launchedInLandscape =
      MediaQuery.orientationOf(context) == Orientation.landscape;
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    useRootNavigator: launchedInLandscape,
    barrierLabel: Localizations.of<MaterialLocalizations>(
            context, MaterialLocalizations)
        ?.modalBarrierDismissLabel ??
        'Dismiss',
    barrierColor: Colors.black54,
    transitionDuration: const Duration(milliseconds: 220),
    pageBuilder: (sheetCtx, _, __) {
      final landscape =
          MediaQuery.orientationOf(sheetCtx) == Orientation.landscape;
      return Align(
        alignment: landscape ? Alignment.centerRight : Alignment.bottomCenter,
        child: Material(
          color: Colors.transparent,
          child: buildDrawerRouteBody(sheetCtx, isLandscapeSideDrawer: landscape),
        ),
      );
    },
    transitionBuilder: (_, animation, __, child) {
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      return SlideTransition(
        position: Tween<Offset>(
          begin: launchedInLandscape ? const Offset(1, 0) : const Offset(0, 1),
          end: Offset.zero,
        ).animate(curved),
        child: child,
      );
    },
  );
}

class _PortraitDrawerSheet extends StatefulWidget {
  const _PortraitDrawerSheet({
    required this.maxHeight,
    required this.headerChildren,
    required this.body,
  });

  final double maxHeight;
  final List<Widget> headerChildren;
  final Widget body;

  @override
  State<_PortraitDrawerSheet> createState() => _PortraitDrawerSheetState();
}

class _PortraitDrawerSheetState extends State<_PortraitDrawerSheet> {
  double _dragOffset = 0;

  void _resetDrag() {
    if (_dragOffset != 0) setState(() => _dragOffset = 0);
  }

  void _endDrag(DragEndDetails details) {
    if (_dragOffset == 0) return;
    final threshold = math.min(120.0, context.size!.height * 0.35);
    if ((details.primaryVelocity ?? 0) > 300 || _dragOffset >= threshold) {
      Navigator.of(context).pop();
    } else {
      _resetDrag();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Transform.translate(
      offset: Offset(0, _dragOffset),
      child: Container(
        key: const ValueKey('mac-action-drawer-shell'),
        width: double.infinity,
        constraints: BoxConstraints(maxHeight: widget.maxHeight),
        decoration: const BoxDecoration(
          color: Color(0xFF181A20),
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.translucent,
                dragStartBehavior: DragStartBehavior.down,
                onVerticalDragUpdate: (details) => setState(() {
                  _dragOffset = (_dragOffset + details.delta.dy)
                      .clamp(0.0, widget.maxHeight)
                      .toDouble();
                }),
                onVerticalDragEnd: _endDrag,
                onVerticalDragCancel: _resetDrag,
                // Flutter 3.24 ends an accepted drag even on pointer cancel.
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerCancel: (_) => _resetDrag(),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: double.infinity,
                        alignment: Alignment.center,
                        padding: const EdgeInsets.only(top: 8),
                        child: Container(
                          width: 36,
                          height: 4,
                          decoration: BoxDecoration(
                            color: Colors.white.withOpacity(0.24),
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ),
                      ...widget.headerChildren,
                    ],
                  ),
                ),
              ),
              Flexible(child: widget.body),
            ],
          ),
        ),
      ),
    );
  }
}

class _MacDrawerScrollViewport extends StatefulWidget {
  final Object pageKey;
  final EdgeInsetsGeometry padding;
  final Widget child;

  const _MacDrawerScrollViewport({
    required this.pageKey,
    required this.padding,
    required this.child,
  });

  @override
  State<_MacDrawerScrollViewport> createState() =>
      _MacDrawerScrollViewportState();
}

class _MacDrawerScrollViewportState extends State<_MacDrawerScrollViewport> {
  late final ScrollController _scrollController;
  bool _hasMoreBelow = false;

  @override
  void initState() {
    super.initState();
    _scrollController = ScrollController();
    _scheduleOverflowCheck();
  }

  @override
  void didUpdateWidget(covariant _MacDrawerScrollViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pageKey != widget.pageKey && _scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
    _scheduleOverflowCheck();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _scheduleOverflowCheck() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      _updateFromMetrics(_scrollController.position);
    });
  }

  void _updateFromMetrics(ScrollMetrics metrics) {
    final remaining = metrics.maxScrollExtent - metrics.pixels;
    final next = metrics.maxScrollExtent > 0 && remaining > 8.0;
    if (next != _hasMoreBelow && mounted) {
      setState(() => _hasMoreBelow = next);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            if (notification.depth == 0) {
              _updateFromMetrics(notification.metrics);
            }
            return false;
          },
          child: NotificationListener<ScrollMetricsNotification>(
            onNotification: (notification) {
              if (notification.depth == 0) {
                _updateFromMetrics(notification.metrics);
              }
              return false;
            },
            child: SingleChildScrollView(
              controller: _scrollController,
              padding: widget.padding,
              child: widget.child,
            ),
          ),
        ),
        if (_hasMoreBelow)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: IgnorePointer(
              child: Container(
                key: const ValueKey('drawer-scroll-more-hint'),
                height: 36,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      const Color(0xFF181A20).withOpacity(0.0),
                      const Color(0xFF181A20).withOpacity(0.88),
                      const Color(0xFF181A20),
                    ],
                    stops: const [0.0, 0.55, 1.0],
                  ),
                ),
                alignment: Alignment.bottomCenter,
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 14,
                      color: Colors.white.withOpacity(0.52),
                    ),
                    const SizedBox(width: 2),
                    Text(
                      '下滑查看更多',
                      style: TextStyle(
                        color: Colors.white.withOpacity(0.52),
                        fontSize: 10.5,
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

Future<_OsPasswordModalResult?> _showOsPasswordModal(
  BuildContext context, {
  required String initialPassword,
  ValueChanged<bool>? onLocalTextInputActiveChanged,
}) async {
  onLocalTextInputActiveChanged?.call(true);
  try {
    return await showDialog<_OsPasswordModalResult>(
      context: context,
      builder: (_) => _OsPasswordDialog(initialPassword: initialPassword),
    );
  } finally {
    onLocalTextInputActiveChanged?.call(false);
  }
}

class _OsPasswordDialog extends StatefulWidget {
  final String initialPassword;

  const _OsPasswordDialog({required this.initialPassword});

  @override
  State<_OsPasswordDialog> createState() => _OsPasswordDialogState();
}

class _OsPasswordDialogState extends State<_OsPasswordDialog> {
  late final TextEditingController _controller;
  late final FocusNode _focusNode;
  Timer? _focusTimer;
  bool _obscure = true;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialPassword);
    _focusNode = FocusNode();
    // Request focus shortly after the route opens so Android's
    // `enable_soft_keyboard(true)` platform call has already cleared
    // `FLAG_ALT_FOCUSABLE_IM` before the IME attaches to this TextField.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _focusTimer = Timer(const Duration(milliseconds: 80), () {
        if (!mounted) return;
        _focusNode.requestFocus();
        unawaited(SystemChannels.textInput.invokeMethod('TextInput.show'));
      });
    });
  }

  @override
  void dispose() {
    _focusTimer?.cancel();
    _focusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final pwd = _controller.text.trim();
    if (pwd.isEmpty) return;
    Navigator.of(context).pop(
      _OsPasswordModalResult(cleared: false, password: pwd),
    );
  }

  @override
  Widget build(BuildContext context) {
    return FocusScope(
      autofocus: true,
      child: AlertDialog(
        backgroundColor: const Color(0xFF1E212B),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        ),
        titlePadding: const EdgeInsets.fromLTRB(18, 16, 12, 8),
        contentPadding: const EdgeInsets.fromLTRB(18, 4, 18, 12),
        actionsPadding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
        title: const Text(
          '设置操作系统密码',
          style: TextStyle(
            color: Colors.white,
            fontSize: 15,
            fontWeight: FontWeight.w600,
          ),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '密码仅保存于本机，用于「远程开始，自动解锁」和「立即解锁」。',
              style: TextStyle(
                color: Colors.white.withOpacity(0.62),
                fontSize: 11.5,
                height: 1.35,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('os-password-field'),
              controller: _controller,
              focusNode: _focusNode,
              obscureText: _obscure,
              autocorrect: false,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
              style: const TextStyle(color: Colors.white, fontSize: 13.5),
              decoration: InputDecoration(
                hintText: '输入电脑锁屏密码',
                hintStyle: TextStyle(
                  color: Colors.white.withOpacity(0.35),
                  fontSize: 13,
                ),
                filled: true,
                fillColor: const Color(0xFF12141A),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: Colors.white.withOpacity(0.16)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: Colors.white.withOpacity(0.16)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: const BorderSide(color: Color(0xFF3378FF)),
                ),
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscure
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                    color: Colors.white.withOpacity(0.6),
                    size: 18,
                  ),
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
              ),
            ),
          ],
        ),
        actions: [
          if (widget.initialPassword.isNotEmpty)
            TextButton(
              key: const ValueKey('os-password-clear-btn'),
              onPressed: () => Navigator.of(context).pop(
                const _OsPasswordModalResult(cleared: true, password: ''),
              ),
              child: const Text(
                '清除密码',
                style: TextStyle(color: Color(0xFFFF7A85), fontSize: 12.5),
              ),
            ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(
              '取消',
              style: TextStyle(
                color: Colors.white.withOpacity(0.72),
                fontSize: 12.5,
              ),
            ),
          ),
          ElevatedButton(
            key: const ValueKey('os-password-save-btn'),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF3378FF),
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(9),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            ),
            onPressed: _submit,
            child: const Text('保存', style: TextStyle(fontSize: 12.5)),
          ),
        ],
      ),
    );
  }
}

class _GridBtnSpec {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool active;
  final bool danger;

  const _GridBtnSpec({
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = false,
    this.danger = false,
  });
}

Widget _gridButtons(List<_GridBtnSpec> items) {
  final rows = <Widget>[];
  for (var i = 0; i < items.length; i += 3) {
    final slice = items.sublist(i, i + 3 > items.length ? items.length : i + 3);
    rows.add(
      Padding(
        padding: EdgeInsets.only(bottom: i + 3 < items.length ? 8 : 0),
        child: Row(
          children: [
            for (var j = 0; j < 3; j++) ...[
              if (j > 0) const SizedBox(width: 8),
              Expanded(
                child: j < slice.length
                    ? _pillButton(
                        icon: slice[j].icon,
                        label: slice[j].label,
                        active: slice[j].active,
                        danger: slice[j].danger,
                        onTap: slice[j].onTap,
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ],
        ),
      ),
    );
  }
  return Column(children: rows);
}

Widget _pillButton({
  Key? key,
  required IconData icon,
  required String label,
  required VoidCallback onTap,
  bool active = false,
  bool danger = false,
}) {
  final bg = active
      ? const Color(0xFF3378FF)
      : (danger ? const Color(0xFF3A2327) : const Color(0xFF2B2E38));
  final fg = danger ? const Color(0xFFFF7A85) : Colors.white;
  return Material(
    key: key,
    color: bg,
    borderRadius: BorderRadius.circular(11),
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(11),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: fg.withOpacity(0.92), size: 15),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: fg,
                  fontSize: 11.5,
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

Widget _choicePill({
  required String label,
  required bool selected,
  required VoidCallback onTap,
}) {
  return Expanded(
    child: GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(vertical: 8),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF3378FF) : const Color(0xFF2A2D36),
          borderRadius: BorderRadius.circular(9),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: selected ? Colors.white : Colors.white.withOpacity(0.76),
            fontSize: 11.5,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    ),
  );
}

Widget _categoryGridCard({
  Key? key,
  required IconData icon,
  required String title,
  required String subtitle,
  required VoidCallback onTap,
  bool highlightSubtitle = false,
}) {
  return Material(
    key: key,
    color: const Color(0xFF23262F),
    borderRadius: BorderRadius.circular(12),
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(icon, color: Colors.white.withOpacity(0.86), size: 17),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  color: Colors.white.withOpacity(0.38),
                  size: 16,
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: highlightSubtitle
                    ? const Color(0xFF60A5FA)
                    : Colors.white.withOpacity(0.48),
                fontSize: 11,
                fontWeight:
                    highlightSubtitle ? FontWeight.w500 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

Widget _submenuRow({
  Key? key,
  IconData? icon,
  Widget? iconWidget,
  required String title,
  required String trailingText,
  required VoidCallback onTap,
  bool highlightTrailing = false,
}) {
  return InkWell(
    key: key,
    onTap: onTap,
    borderRadius: BorderRadius.circular(12),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      child: Row(
        children: [
          iconWidget ?? Icon(icon, color: Colors.white.withOpacity(0.86), size: 18),
          const SizedBox(width: 10),
          Text(
            title,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              trailingText,
              textAlign: TextAlign.right,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: highlightTrailing
                    ? const Color(0xFF60A5FA)
                    : Colors.white.withOpacity(0.46),
                fontSize: 11.5,
                fontWeight:
                    highlightTrailing ? FontWeight.w500 : FontWeight.w400,
              ),
            ),
          ),
          const SizedBox(width: 4),
          Icon(
            Icons.chevron_right_rounded,
            color: Colors.white.withOpacity(0.38),
            size: 18,
          ),
        ],
      ),
    ),
  );
}

Widget _sectionTitle(String text) => Text(
      text,
      style: TextStyle(
        color: Colors.white.withOpacity(0.62),
        fontSize: 12,
        fontWeight: FontWeight.w500,
      ),
    );

Widget _resBadge(String text, {required Color bg, required Color fg}) {
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(5),
    ),
    child: Text(
      text,
      style: TextStyle(
        color: fg,
        fontSize: 10,
        fontWeight: FontWeight.w500,
      ),
    ),
  );
}

/// Apple SF Symbols `display.2`-inspired dual overlapping monitor icon.
///
/// Communicates multi-display & display settings at a glance at 16-24dp.
class MultiDisplayIcon extends StatelessWidget {
  final double size;
  final Color color;

  const MultiDisplayIcon({
    super.key,
    this.size = 20,
    this.color = Colors.white,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _MultiDisplayIconPainter(color: color),
      ),
    );
  }
}

class _MultiDisplayIconPainter extends CustomPainter {
  final Color color;

  const _MultiDisplayIconPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final sx = size.width / 24.0;
    final sy = size.height / 24.0;
    final scale = (sx + sy) * 0.5;

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.7 * scale
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    // Back monitor peeking cleanly above and to the right of the front display.
    final backPath = Path()
      ..moveTo(8.8 * sx, 6.2 * sy)
      ..lineTo(8.8 * sx, 4.8 * sy)
      ..quadraticBezierTo(8.8 * sx, 3.0 * sy, 10.6 * sx, 3.0 * sy)
      ..lineTo(20.2 * sx, 3.0 * sy)
      ..quadraticBezierTo(22.0 * sx, 3.0 * sy, 22.0 * sx, 4.8 * sy)
      ..lineTo(22.0 * sx, 10.2 * sy)
      ..quadraticBezierTo(22.0 * sx, 12.0 * sy, 20.2 * sx, 12.0 * sy)
      ..lineTo(17.2 * sx, 12.0 * sy);
    canvas.drawPath(backPath, stroke);

    // Front monitor frame + stand.
    final frontRect = RRect.fromLTRBR(
      2.0 * sx,
      8.2 * sy,
      15.2 * sx,
      17.2 * sy,
      Radius.circular(1.8 * scale),
    );
    canvas.drawRRect(frontRect, stroke);

    // Stand neck and base.
    canvas.drawLine(
      Offset(8.6 * sx, 17.2 * sy),
      Offset(8.6 * sx, 20.1 * sy),
      stroke,
    );
    canvas.drawLine(
      Offset(5.6 * sx, 20.2 * sy),
      Offset(11.6 * sx, 20.2 * sy),
      stroke,
    );
  }

  @override
  bool shouldRepaint(covariant _MultiDisplayIconPainter oldDelegate) =>
      oldDelegate.color != color;
}

Widget _compactActionCard({
  Key? key,
  IconData? icon,
  Widget? iconWidget,
  required String label,
  required VoidCallback onTap,
  bool active = false,
}) {
  final bg = active ? const Color(0xFF3378FF) : const Color(0xFF2B2E38);
  const fg = Colors.white;
  return Expanded(
    child: Material(
      key: key,
      color: bg,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              iconWidget ?? Icon(icon, color: fg, size: 19),
              const SizedBox(height: 4),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  style: const TextStyle(
                    color: fg,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w500,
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

Widget _segmentTab({
  required String label,
  required bool selected,
  required VoidCallback onTap,
  double verticalPadding = 9.0,
}) {
  return Expanded(
    child: GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: EdgeInsets.symmetric(vertical: verticalPadding),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF3378FF) : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: selected ? Colors.white : Colors.white.withOpacity(0.72),
            fontSize: 12.5,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    ),
  );
}

Widget _switchTile({
  Key? switchKey,
  required String title,
  String? subtitle,
  required bool value,
  required ValueChanged<bool>? onChanged,
}) {
  return Padding(
    padding: EdgeInsets.symmetric(
      horizontal: 12,
      vertical: subtitle != null ? 6 : 2,
    ),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(color: Colors.white, fontSize: 12.5),
              ),
              if (subtitle != null) ...[
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.48),
                    fontSize: 10.5,
                  ),
                ),
              ],
            ],
          ),
        ),
        Switch(
          key: switchKey,
          value: value,
          activeColor: const Color(0xFF3378FF),
          onChanged: onChanged,
        ),
      ],
    ),
  );
}

Widget _divider() => Divider(
      height: 1,
      thickness: 0.6,
      indent: 12,
      endIndent: 12,
      color: Colors.white.withOpacity(0.08),
    );

/// Compact bottom sheet for the Home Settings page so users can pre-select
/// their preferred control mode before connecting to a remote desktop.
Future<void> showTouchGestureModeSheet(
  BuildContext context, {
  MacGestureConfigStore? configStore,
}) {
  final store = configStore ?? MacGestureConfigStore.instance;
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    builder: (sheetCtx) {
      return StatefulBuilder(
        builder: (ctx, setSheetState) {
          final cfg = store.config;
          final isDirect = cfg.preset == MacGesturePreset.directTouchScroll;
          final isPan1 = isDirect &&
              cfg.directTouchLayout ==
                  DirectTouchScrollLayout.singleFingerPanTwoFingerScroll;
          final isScroll1 = isDirect &&
              cfg.directTouchLayout ==
                  DirectTouchScrollLayout.singleFingerScrollTwoFingerPan;

          Widget optionTile({
            required String title,
            required String subtitle,
            required bool selected,
            required VoidCallback onTap,
          }) {
            return Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Material(
                color: selected
                    ? const Color(0xFF3378FF).withOpacity(0.22)
                    : const Color(0xFF262933),
                borderRadius: BorderRadius.circular(12),
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: onTap,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: selected
                            ? const Color(0xFF3378FF)
                            : Colors.transparent,
                        width: 1.0,
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                subtitle,
                                style: TextStyle(
                                  color: Colors.white.withOpacity(0.68),
                                  fontSize: 11.5,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Icon(
                          selected
                              ? Icons.radio_button_checked_rounded
                              : Icons.radio_button_unchecked_rounded,
                          color: selected
                              ? const Color(0xFF4C8DFF)
                              : Colors.white.withOpacity(0.38),
                          size: 20,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          }

          return Container(
            decoration: const BoxDecoration(
              color: Color(0xFF181A20),
              borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
            ),
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: Container(
                        width: 36,
                        height: 4,
                        decoration: BoxDecoration(
                          color: Colors.white.withOpacity(0.24),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      '默认触控操控模式',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 10),
                    optionTile(
                      title: '单指移屏 · 双指滚动（默认）',
                      subtitle: '单指移动画面（未放大锁定），双指同向惯性滚动，双指捏合纯缩放',
                      selected: isPan1,
                      onTap: () {
                        unawaited(store.update(cfg.copyWith(
                          preset: MacGesturePreset.directTouchScroll,
                          directTouchLayout: DirectTouchScrollLayout
                              .singleFingerPanTwoFingerScroll,
                        )));
                        setSheetState(() {});
                      },
                    ),
                    optionTile(
                      title: '单指滚动 · 双指移屏',
                      subtitle: '单指惯性滚网页/文档，双指同向纯移动画面，双指捏合纯缩放',
                      selected: isScroll1,
                      onTap: () {
                        unawaited(store.update(cfg.copyWith(
                          preset: MacGesturePreset.directTouchScroll,
                          directTouchLayout: DirectTouchScrollLayout
                              .singleFingerScrollTwoFingerPan,
                        )));
                        setSheetState(() {});
                      },
                    ),
                    optionTile(
                      title: '增强妙控板',
                      subtitle: '单指移光标（贴边自动推视野），双指同向滚动，双指捏合纯缩放',
                      selected: !isDirect,
                      onTap: () {
                        unawaited(store.update(cfg.copyWith(
                          preset: MacGesturePreset.enhancedTrackpad,
                        )));
                        setSheetState(() {});
                      },
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );
    },
  );
}
