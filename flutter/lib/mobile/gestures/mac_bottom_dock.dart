import 'dart:async';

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
  final VoidCallback onToggleRotation;

  const MacLandscapeEdgeHandle({
    super.key,
    required this.sink,
    this.configStore,
    this.peerPlatform = kPeerPlatformMacOS,
    this.dockOnLeft = false,
    required this.onToggleKeyboard,
    required this.onOpenActions,
    required this.onToggleRotation,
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
            icon: Icons.grid_view_rounded,
            label: '窗口',
            onTap: () {
              setState(() => _expanded = false);
              _scheduleIdleDim();
              unawaited(_shortcuts.missionControl());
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
        ],
      ),
    );
  }

  Widget _railAction({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: () {
        widget.sink.triggerHaptic(MacHapticType.selection);
        onTap();
      },
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white, size: 16),
            const SizedBox(width: 5),
            Text(
              label,
              style: const TextStyle(color: Colors.white, fontSize: 11.5),
            ),
          ],
        ),
      ),
    );
  }
}

/// Unified dark action drawer (bottom sheet) consolidating disconnect,
/// screen rotation, audio mute, touch/trackpad mode, cursor visibility,
/// quick Mac shortcuts, and advanced display/action menus without shifting canvas.
Future<void> showMacActionDrawer({
  required BuildContext context,
  required MacGestureActionSink sink,
  required MacOrientationLock orientationLock,
  required bool landscapeHandleOnLeft,
  required bool isMuted,
  required VoidCallback onDisconnect,
  required VoidCallback onToggleRotation,
  required VoidCallback onToggleMute,
  required VoidCallback onToggleLandscapeHandleSide,
  required VoidCallback onOpenDisplayOptions,
  required VoidCallback onOpenMoreActions,
  String peerPlatform = kPeerPlatformMacOS,
  MacGestureConfigStore? configStore,
}) {
  final store = configStore ?? MacGestureConfigStore.instance;
  final shortcuts = MacShortcutDispatcher(sink, peerPlatform: peerPlatform);
  final platform = resolveDesktopPlatform(peerPlatform);
  final isMac = platform == RemoteDesktopPlatform.macos;
  final searchLabel = isMac
      ? 'Spotlight'
      : (platform == RemoteDesktopPlatform.windows ? '搜索' : '概览');
  final copyLabel = isMac ? '复制 ⌘C' : '复制 Ctrl+C';
  final pasteLabel = isMac ? '粘贴 ⌘V' : '粘贴 Ctrl+V';
  final undoLabel = isMac ? '撤销 ⌘Z' : '撤销 Ctrl+Z';

  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (sheetCtx) {
      var localMuted = isMuted;
      var localHandleLeft = landscapeHandleOnLeft;

      return StatefulBuilder(
        builder: (ctx, setSheetState) {
          final cfg = store.config;
          final isDirect = cfg.preset == MacGesturePreset.directTouchScroll;
          final isLocked = sink.isCanvasLocked;
          final maxHeight = MediaQuery.sizeOf(ctx).height * 0.72;

          return Container(
            constraints: BoxConstraints(maxHeight: maxHeight),
            decoration: const BoxDecoration(
              color: Color(0xFF181A20),
              borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
            ),
            child: SafeArea(
              top: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(height: 8),
                  Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.24),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // Row 1: Horizontal quick action cards (UU Remote style).
                          SizedBox(
                            height: 78,
                            child: ListView(
                              scrollDirection: Axis.horizontal,
                              children: [
                                _actionCard(
                                  icon: Icons.exit_to_app_rounded,
                                  label: '退出远控',
                                  danger: true,
                                  onTap: () {
                                    Navigator.of(sheetCtx).pop();
                                    onDisconnect();
                                  },
                                ),
                                _actionCard(
                                  icon: Icons.screen_rotation_rounded,
                                  label: '旋转屏幕',
                                  active: orientationLock !=
                                      MacOrientationLock.system,
                                  onTap: () {
                                    Navigator.of(sheetCtx).pop();
                                    onToggleRotation();
                                  },
                                ),
                                _actionCard(
                                  icon: localMuted
                                      ? Icons.volume_off_rounded
                                      : Icons.volume_up_rounded,
                                  label: localMuted ? '已静音' : '声音',
                                  active: !localMuted,
                                  onTap: () {
                                    onToggleMute();
                                    setSheetState(
                                        () => localMuted = !localMuted);
                                  },
                                ),
                                _actionCard(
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
                                _actionCard(
                                  icon: Icons.center_focus_strong_rounded,
                                  label: '复位视野',
                                  onTap: () {
                                    sink.resetCanvas();
                                    Navigator.of(sheetCtx).pop();
                                  },
                                ),
                                _actionCard(
                                  icon: Icons.tv_rounded,
                                  label: '显示画质',
                                  onTap: () {
                                    Navigator.of(sheetCtx).pop();
                                    onOpenDisplayOptions();
                                  },
                                ),
                                _actionCard(
                                  icon: Icons.more_horiz_rounded,
                                  label: '更多菜单',
                                  onTap: () {
                                    Navigator.of(sheetCtx).pop();
                                    onOpenMoreActions();
                                  },
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 14),
                          _sectionTitle('操控模式'),
                          const SizedBox(height: 8),
                          // Segmented preset switch (directTouchScroll vs enhancedTrackpad).
                          Container(
                            padding: const EdgeInsets.all(3),
                            decoration: BoxDecoration(
                              color: const Color(0xFF2A2D36),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Row(
                              children: [
                                _segmentTab(
                                  label: '直觉触屏',
                                  selected: isDirect,
                                  onTap: () {
                                    unawaited(store.update(cfg.copyWith(
                                        preset: MacGesturePreset
                                            .directTouchScroll)));
                                    setSheetState(() {});
                                  },
                                ),
                                _segmentTab(
                                  label: '增强妙控板',
                                  selected: !isDirect,
                                  onTap: () {
                                    unawaited(store.update(cfg.copyWith(
                                        preset: MacGesturePreset
                                            .enhancedTrackpad)));
                                    setSheetState(() {});
                                  },
                                ),
                              ],
                            ),
                          ),
                          if (isDirect) ...[
                            const SizedBox(height: 10),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                _sectionTitle('触屏滑动方式'),
                                const Text(
                                  '双指捏合始终为纯缩放',
                                  style: TextStyle(
                                    color: Color(0xFF60A5FA),
                                    fontSize: 11,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Container(
                              key: const ValueKey('direct-touch-layout-row'),
                              padding: const EdgeInsets.all(3),
                              decoration: BoxDecoration(
                                color: const Color(0xFF2A2D36),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: const Color(0xFF3378FF)
                                      .withOpacity(0.45),
                                  width: 0.9,
                                ),
                              ),
                              child: Row(
                                children: [
                                  _segmentTab(
                                    label: '单指移屏 · 双指滚动',
                                    selected: cfg.directTouchLayout ==
                                        DirectTouchScrollLayout
                                            .singleFingerPanTwoFingerScroll,
                                    onTap: () {
                                      unawaited(store.update(cfg.copyWith(
                                        directTouchLayout:
                                            DirectTouchScrollLayout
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
                                    onTap: () {
                                      unawaited(store.update(cfg.copyWith(
                                        directTouchLayout:
                                            DirectTouchScrollLayout
                                                .singleFingerScrollTwoFingerPan,
                                      )));
                                      setSheetState(() {});
                                    },
                                  ),
                                ],
                              ),
                            ),
                          ],
                          const SizedBox(height: 12),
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
                                            MacCursorVisibilityMode
                                                .smartAuto)));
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
                                            MacCursorVisibilityMode
                                                .alwaysHidden)));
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
                                            MacCursorVisibilityMode
                                                .alwaysVisible)));
                                    setSheetState(() {});
                                  },
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 14),
                          _sectionTitle('常用快捷动作'),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              _quickChip(
                                icon: Icons.grid_view_rounded,
                                label: '所有窗口',
                                onTap: () {
                                  Navigator.of(sheetCtx).pop();
                                  unawaited(shortcuts.missionControl());
                                },
                              ),
                              _quickChip(
                                icon: Icons.desktop_mac_outlined,
                                label: '显示桌面',
                                onTap: () {
                                  Navigator.of(sheetCtx).pop();
                                  unawaited(shortcuts.showDesktop());
                                },
                              ),
                              _quickChip(
                                icon: Icons.arrow_back_rounded,
                                label: '后退',
                                onTap: () => unawaited(shortcuts.navigateBack(
                                    useCmdBracket: cfg.useCmdBracketForNav)),
                              ),
                              _quickChip(
                                icon: Icons.arrow_forward_rounded,
                                label: '前进',
                                onTap: () => unawaited(
                                    shortcuts.navigateForward(
                                        useCmdBracket:
                                            cfg.useCmdBracketForNav)),
                              ),
                              _quickChip(
                                icon: Icons.search_rounded,
                                label: searchLabel,
                                onTap: () {
                                  Navigator.of(sheetCtx).pop();
                                  unawaited(shortcuts.spotlight());
                                },
                              ),
                              _quickChip(
                                icon: Icons.swap_horiz_rounded,
                                label: '切应用',
                                onTap: () {
                                  Navigator.of(sheetCtx).pop();
                                  unawaited(shortcuts.switchApp());
                                },
                              ),
                              _quickChip(
                                icon: Icons.content_copy_rounded,
                                label: copyLabel,
                                onTap: () => unawaited(shortcuts.copy()),
                              ),
                              _quickChip(
                                icon: Icons.content_paste_rounded,
                                label: pasteLabel,
                                onTap: () => unawaited(shortcuts.paste()),
                              ),
                              _quickChip(
                                icon: Icons.undo_rounded,
                                label: undoLabel,
                                onTap: () => unawaited(shortcuts.undo()),
                              ),
                            ],
                          ),
                          const SizedBox(height: 14),
                          _sectionTitle('触控与布局设置'),
                          const SizedBox(height: 6),
                          Container(
                            decoration: BoxDecoration(
                              color: const Color(0xFF23262F),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Column(
                              children: [
                                _switchTile(
                                  title: '长按精准微调松手自动点击',
                                  value: cfg.precisionAutoClickOnRelease,
                                  onChanged: (v) {
                                    unawaited(store.update(cfg.copyWith(
                                        precisionAutoClickOnRelease: v)));
                                    setSheetState(() {});
                                  },
                                ),
                                _divider(),
                                _switchTile(
                                  title: '自然滚动方向',
                                  value: cfg.naturalScroll,
                                  onChanged: (v) {
                                    unawaited(store.update(
                                        cfg.copyWith(naturalScroll: v)));
                                    setSheetState(() {});
                                  },
                                ),
                                _divider(),
                                _switchTile(
                                  title: '系统侧滑返回 → 远端后退',
                                  value: cfg.backGestureToMacBack,
                                  onChanged: (v) {
                                    unawaited(store.update(
                                        cfg.copyWith(backGestureToMacBack: v)));
                                    setSheetState(() {});
                                  },
                                ),
                                _divider(),
                                _switchTile(
                                  title: '三指下滑切换窗口（可能触发截屏）',
                                  value: cfg.enableThreeFingerSwipeDown,
                                  onChanged: (v) {
                                    unawaited(store.update(cfg.copyWith(
                                        enableThreeFingerSwipeDown: v)));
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
                                  title: '统一触屏增强模式（关闭切回原版）',
                                  value: cfg.enabledOverride ?? true,
                                  onChanged: (v) {
                                    unawaited(store.update(
                                        cfg.copyWith(enabledOverride: v)));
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
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );
    },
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

Widget _actionCard({
  required IconData icon,
  required String label,
  required VoidCallback onTap,
  bool active = false,
  bool danger = false,
}) {
  final bg = active
      ? const Color(0xFF3378FF)
      : (danger
          ? const Color(0xFF3A2327)
          : const Color(0xFF2B2E38));
  final fg = danger ? const Color(0xFFFF7A85) : Colors.white;
  return Container(
    width: 78,
    margin: const EdgeInsets.only(right: 10),
    child: Material(
      color: bg,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: fg, size: 22),
              const SizedBox(height: 6),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: fg,
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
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
}) {
  return Expanded(
    child: GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(vertical: 9),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF3378FF) : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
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

Widget _quickChip({
  required IconData icon,
  required String label,
  required VoidCallback onTap,
}) {
  return Material(
    color: const Color(0xFF2B2E38),
    borderRadius: BorderRadius.circular(10),
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white.withOpacity(0.9), size: 15),
            const SizedBox(width: 5),
            Text(
              label,
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ],
        ),
      ),
    ),
  );
}

Widget _switchTile({
  required String title,
  required bool value,
  required ValueChanged<bool> onChanged,
}) {
  return Padding(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
    child: Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: const TextStyle(color: Colors.white, fontSize: 12.5),
          ),
        ),
        Switch(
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
