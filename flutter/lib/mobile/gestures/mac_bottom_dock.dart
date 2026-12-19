import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/kapi_privacy_guard.dart';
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

/// Minimal dark bottom dock for portrait mode (aligned with UU Remote and
/// sharing the exact same 6-button order/labels as [MacLandscapeEdgeHandle]).
///
/// Sits naturally inside the portrait bottom letterbox area with zero occlusion
/// of the desktop, while integrating single-thumb swipe gestures on the top
/// strip (swipe left/right to switch Spaces, swipe up for Mission Control,
/// swipe down for App Exposé, long-press & drag for one-handed trackpad).
class MacPortraitBottomDock extends StatefulWidget {
  final MacGestureActionSink sink;
  final MacGestureConfigStore? configStore;
  final String peerPlatform;
  final bool isKeyboardOpen;
  /// Deprecated compatibility hook; exit remote control now lives inside the
  /// action drawer (`showMacActionDrawer`), while the dock exposes `所有窗口`
  /// (`Mission Control` / `Win+Tab`).
  final VoidCallback? onDisconnect;
  final VoidCallback? onShowAllWindows;
  final VoidCallback onToggleRotation;
  final VoidCallback onToggleKeyboard;
  final VoidCallback onOpenActions;
  final VoidCallback? onOpenMonitors;
  final VoidCallback? onOpenFileTransfer;

  const MacPortraitBottomDock({
    super.key,
    required this.sink,
    this.configStore,
    this.peerPlatform = kPeerPlatformMacOS,
    required this.isKeyboardOpen,
    this.onDisconnect,
    this.onShowAllWindows,
    required this.onToggleRotation,
    required this.onToggleKeyboard,
    required this.onOpenActions,
    this.onOpenMonitors,
    this.onOpenFileTransfer,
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
                  key: const ValueKey('portrait-dock-keyboard-btn'),
                  icon: Icons.keyboard_outlined,
                  label: '键盘',
                  active: widget.isKeyboardOpen,
                  onTap: widget.onToggleKeyboard,
                ),
                _dockButton(
                  key: const ValueKey('portrait-dock-actions-btn'),
                  icon: Icons.tune_rounded,
                  label: '操作',
                  onTap: widget.onOpenActions,
                ),
                _dockButton(
                  key: const ValueKey('portrait-dock-monitors-btn'),
                  iconWidget: MultiDisplayIcon(
                    size: 20,
                    color: Colors.white.withOpacity(0.88),
                  ),
                  label: '显示器',
                  onTap: widget.onOpenMonitors ?? widget.onOpenActions,
                ),
                if (widget.onOpenFileTransfer != null)
                  _dockButton(
                    key: const ValueKey('portrait-dock-file-btn'),
                    icon: Icons.folder_open_rounded,
                    label: '传文件',
                    onTap: widget.onOpenFileTransfer!,
                  ),
                _dockButton(
                  key: const ValueKey('portrait-dock-rotate-btn'),
                  icon: Icons.screen_rotation_rounded,
                  label: '旋转',
                  onTap: widget.onToggleRotation,
                ),
                _dockButton(
                  key: const ValueKey('portrait-dock-all-windows-btn'),
                  icon: Icons.grid_view_rounded,
                  label: '所有窗口',
                  onTap: widget.onShowAllWindows ??
                      () {
                        unawaited(_shortcuts.missionControl());
                      },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _dockButton({
    Key? key,
    IconData? icon,
    Widget? iconWidget,
    required String label,
    required VoidCallback onTap,
    bool active = false,
  }) {
    final fg = active ? const Color(0xFF4C8DFF) : Colors.white.withOpacity(0.88);
    return Expanded(
      child: InkWell(
        key: key,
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
              SizedBox(
                height: 21,
                child: Center(
                  child: iconWidget ?? Icon(icon, color: fg, size: 20),
                ),
              ),
              const SizedBox(height: 3),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  style: TextStyle(
                    color: fg,
                    fontSize: 10.5,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                  ),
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
  final double verticalRatio;
  final ValueChanged<double>? onVerticalRatioChanged;
  final ValueChanged<bool>? onDockSideChanged;
  final VoidCallback onToggleKeyboard;
  final VoidCallback onOpenActions;
  final VoidCallback? onOpenMonitors;
  final VoidCallback? onOpenFileTransfer;
  final VoidCallback onToggleRotation;
  /// Optional override for the quick-rail "所有窗口" (Mission Control / Task View)
  /// action; defaults to dispatching `MacShortcutDispatcher.missionControl()`.
  final VoidCallback? onShowAllWindows;
  /// Deprecated compatibility hook; exit remote control lives inside the action
  /// drawer footer (`showMacActionDrawer`).
  final VoidCallback? onDisconnect;

  const MacLandscapeEdgeHandle({
    super.key,
    required this.sink,
    this.configStore,
    this.peerPlatform = kPeerPlatformMacOS,
    this.dockOnLeft = false,
    this.verticalRatio = 0.5,
    this.onVerticalRatioChanged,
    this.onDockSideChanged,
    required this.onToggleKeyboard,
    required this.onOpenActions,
    this.onOpenMonitors,
    this.onOpenFileTransfer,
    required this.onToggleRotation,
    this.onShowAllWindows,
    this.onDisconnect,
  });

  @override
  State<MacLandscapeEdgeHandle> createState() => _MacLandscapeEdgeHandleState();
}

class _MacLandscapeEdgeHandleState extends State<MacLandscapeEdgeHandle> {
  static const Duration _kLongPressTrackpadDelay = Duration(milliseconds: 320);
  static const Duration _kIdleDimDelay = Duration(seconds: 3);
  static const double _kSwipeThreshold = 32.0;

  bool _expanded = true;
  bool _trackpadMode = false;
  bool _repositioning = false;
  bool _idleDimmed = false;
  late double _localVerticalRatio;
  late bool _localDockOnLeft;
  CapsuleSwipeDirection _previewDir = CapsuleSwipeDirection.none;
  String? _badge;

  Timer? _longPressTimer;
  Timer? _idleTimer;
  Timer? _badgeTimer;
  Offset? _dragStart;
  Offset? _lastDragPos;
  double _dragStartRatio = 0.5;
  bool _movedBeyondTap = false;

  bool get _supportsDragReposition =>
      widget.onVerticalRatioChanged != null || widget.onDockSideChanged != null;

  MacGestureConfigStore get _store =>
      widget.configStore ?? MacGestureConfigStore.instance;

  MacShortcutDispatcher get _shortcuts =>
      MacShortcutDispatcher(widget.sink, peerPlatform: widget.peerPlatform);

  @override
  void initState() {
    super.initState();
    _localVerticalRatio = widget.verticalRatio.clamp(0.15, 0.85).toDouble();
    _localDockOnLeft = widget.dockOnLeft;
    _scheduleIdleDim();
  }

  @override
  void didUpdateWidget(covariant MacLandscapeEdgeHandle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_repositioning) {
      if (oldWidget.verticalRatio != widget.verticalRatio) {
        _localVerticalRatio = widget.verticalRatio.clamp(0.15, 0.85).toDouble();
      }
      if (oldWidget.dockOnLeft != widget.dockOnLeft) {
        _localDockOnLeft = widget.dockOnLeft;
      }
    }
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
      if (mounted && !_trackpadMode && !_repositioning) {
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
    _dragStartRatio = _localVerticalRatio;
    _movedBeyondTap = false;
    _previewDir = CapsuleSwipeDirection.none;
    _longPressTimer?.cancel();
    _longPressTimer = Timer(_kLongPressTrackpadDelay, () {
      if (!mounted || _movedBeyondTap) return;
      widget.sink.triggerHaptic(MacHapticType.medium);
      MacTouchFeedbackBus.instance.showReticle(sticky: true);
      setState(() {
        _trackpadMode = true;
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
    if (!_movedBeyondTap && total.distance > 10.0) {
      _movedBeyondTap = true;
      _longPressTimer?.cancel();
    }
    if (_movedBeyondTap && _supportsDragReposition) {
      final mediaSize = MediaQuery.sizeOf(context);
      if (mediaSize.height > 0 && mediaSize.width > 0) {
        final nextRatio = (_dragStartRatio + total.dy / mediaSize.height)
            .clamp(0.15, 0.85)
            .toDouble();
        final nextLeft = event.position.dx < mediaSize.width * 0.5;
        setState(() {
          _repositioning = true;
          _localVerticalRatio = nextRatio;
          if (widget.onDockSideChanged != null) {
            _localDockOnLeft = nextLeft;
          }
        });
      }
      return;
    }

    if (_repositioning) {
      return;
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

    if (_repositioning) {
      final finalRatio = _localVerticalRatio;
      final finalLeft = _localDockOnLeft;
      setState(() => _repositioning = false);
      _resetDrag();
      widget.sink.triggerHaptic(MacHapticType.selection);
      widget.onVerticalRatioChanged?.call(finalRatio);
      if (finalLeft != widget.dockOnLeft) {
        widget.onDockSideChanged?.call(finalLeft);
      }
      _scheduleIdleDim();
      return;
    }

    if (!_movedBeyondTap) {
      widget.sink.triggerHaptic(MacHapticType.selection);
      setState(() => _expanded = !_expanded);
      _resetDrag();
      _scheduleIdleDim();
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
    if (_repositioning) {
      setState(() {
        _repositioning = false;
        _localVerticalRatio = widget.verticalRatio.clamp(0.15, 0.85).toDouble();
        _localDockOnLeft = widget.dockOnLeft;
      });
    }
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
    final onLeft = _localDockOnLeft;
    final alignY = (_localVerticalRatio * 2.0 - 1.0).clamp(-0.70, 0.70).toDouble();
    final align = Alignment(onLeft ? -1.0 : 1.0, alignY);

    return Positioned.fill(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final availH = constraints.maxHeight.isFinite
              ? constraints.maxHeight
              : MediaQuery.sizeOf(context).height;
          final topPad = (!onLeft && _expanded && availH >= 260.0) ? 34.0 : 4.0;
          const bottomPad = 4.0;

          return Padding(
            padding: EdgeInsets.only(
              left: onLeft ? 4 : 0,
              right: onLeft ? 0 : 4,
              top: topPad,
              bottom: bottomPad,
            ),
            child: Align(
              alignment: align,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment:
                    onLeft ? CrossAxisAlignment.start : CrossAxisAlignment.end,
                children: [
                  if (_badge != null)
                    Container(
                      margin: const EdgeInsets.only(bottom: 6),
                      padding:
                          const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: Colors.black.withOpacity(0.82),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        _badge!,
                        style: const TextStyle(color: Colors.white, fontSize: 10),
                      ),
                    ),
                  if (_expanded)
                    Flexible(
                      child: _buildPersistentSideDock(onLeft: onLeft),
                    )
                  else
                    _buildCollapsedEdgePill(onLeft: onLeft),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildCollapsedEdgePill({required bool onLeft}) {
    return AnimatedOpacity(
      duration: const Duration(milliseconds: 220),
      opacity:
          _idleDimmed && !_trackpadMode && !_repositioning ? 0.40 : 0.92,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _onPointerDown,
        onPointerMove: _onPointerMove,
        onPointerUp: _onPointerUp,
        onPointerCancel: _onPointerCancel,
        child: Container(
          key: const ValueKey('landscape-edge-handle-pill'),
          width: 26,
          height: 62,
          decoration: BoxDecoration(
            color: (_trackpadMode || _repositioning)
                ? Colors.blueAccent.withOpacity(0.9)
                : const Color(0xFF14161D).withOpacity(0.84),
            borderRadius: BorderRadius.circular(13),
            border: Border.all(
              color: (_trackpadMode || _repositioning)
                  ? Colors.white.withOpacity(0.75)
                  : Colors.white.withOpacity(0.22),
              width: 0.9,
            ),
            boxShadow: const [
              BoxShadow(color: Colors.black38, blurRadius: 6),
            ],
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                _trackpadMode
                    ? Icons.control_camera
                    : (onLeft ? Icons.chevron_right : Icons.chevron_left),
                color: Colors.white,
                size: 16,
              ),
              const SizedBox(height: 3),
              Container(
                width: 3,
                height: 14,
                decoration: BoxDecoration(
                  color: Colors.white.withOpacity(0.45),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Persistent slim 52pt vertical side dock for landscape mode, aligned 1:1
  /// with [MacPortraitBottomDock]'s 6-button order (`键盘 · 操作 · 显示器 ·
  /// 传文件 · 旋转 · 所有窗口`). Sits inside the side pillarbox of 16:9 / 16:10
  /// remote screens with zero blocking scrim so the desktop stays directly
  /// interactive; tapping the top handle still collapses to a slim pill and
  /// dragging switches left/right edge.
  Widget _buildPersistentSideDock({required bool onLeft}) {
    final activeDragOrTrackpad = _trackpadMode || _repositioning;

    return AnimatedOpacity(
      duration: const Duration(milliseconds: 220),
      opacity: _idleDimmed && !activeDragOrTrackpad ? 0.78 : 0.94,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        child: Container(
          key: const ValueKey('landscape-edge-quick-rail'),
          width: 52,
          decoration: BoxDecoration(
            color: const Color(0xFF0E1016).withOpacity(0.90),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: activeDragOrTrackpad
                  ? Colors.blueAccent.withOpacity(0.75)
                  : Colors.white.withOpacity(0.16),
              width: 0.85,
            ),
            boxShadow: const [
              BoxShadow(
                color: Colors.black45,
                blurRadius: 10,
                offset: Offset(0, 3),
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: _onPointerDown,
                onPointerMove: _onPointerMove,
                onPointerUp: _onPointerUp,
                onPointerCancel: _onPointerCancel,
                child: Container(
                  key: const ValueKey('landscape-edge-handle-pill'),
                  width: 52,
                  height: 24,
                  color: activeDragOrTrackpad
                      ? Colors.blueAccent.withOpacity(0.32)
                      : Colors.white.withOpacity(0.05),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        _trackpadMode
                            ? Icons.control_camera
                            : (onLeft
                                ? Icons.chevron_left
                                : Icons.chevron_right),
                        color: Colors.white.withOpacity(0.82),
                        size: 15,
                      ),
                    ],
                  ),
                ),
              ),
              Container(
                height: 0.6,
                width: double.infinity,
                color: Colors.white.withOpacity(0.10),
              ),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox(height: 2),
                      _railAction(
                        key: const ValueKey('landscape-edge-keyboard-btn'),
                        icon: Icons.keyboard_outlined,
                        label: '键盘',
                        onTap: () {
                          _wakeUp();
                          _scheduleIdleDim();
                          widget.onToggleKeyboard();
                        },
                      ),
                      _railAction(
                        key: const ValueKey('landscape-edge-actions-btn'),
                        icon: Icons.tune_rounded,
                        label: '操作',
                        onTap: () {
                          _wakeUp();
                          _scheduleIdleDim();
                          widget.onOpenActions();
                        },
                      ),
                      _railAction(
                        key: const ValueKey('landscape-edge-monitors-btn'),
                        iconWidget: const MultiDisplayIcon(
                            size: 18, color: Colors.white),
                        label: '显示器',
                        onTap: () {
                          _wakeUp();
                          _scheduleIdleDim();
                          (widget.onOpenMonitors ?? widget.onOpenActions)();
                        },
                      ),
                      if (widget.onOpenFileTransfer != null)
                        _railAction(
                          key: const ValueKey('landscape-edge-file-btn'),
                          icon: Icons.folder_open_rounded,
                          label: '传文件',
                          onTap: () {
                            _wakeUp();
                            _scheduleIdleDim();
                            widget.onOpenFileTransfer!();
                          },
                        ),
                      _railAction(
                        key: const ValueKey('landscape-edge-rotate-btn'),
                        icon: Icons.screen_rotation_rounded,
                        label: '旋转',
                        onTap: () {
                          _wakeUp();
                          _scheduleIdleDim();
                          widget.onToggleRotation();
                        },
                      ),
                      _railAction(
                        key: const ValueKey('landscape-edge-all-windows-btn'),
                        icon: Icons.grid_view_rounded,
                        label: '所有窗口',
                        onTap: () {
                          _wakeUp();
                          _scheduleIdleDim();
                          if (widget.onShowAllWindows != null) {
                            widget.onShowAllWindows!();
                          } else {
                            unawaited(_shortcuts.missionControl());
                          }
                        },
                      ),
                      const SizedBox(height: 2),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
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
    final fg = danger ? const Color(0xFFFF7B88) : Colors.white.withOpacity(0.92);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: key,
        onTap: () {
          widget.sink.triggerHaptic(MacHapticType.selection);
          onTap();
        },
        borderRadius: BorderRadius.circular(8),
        child: Container(
          width: 46,
          decoration: danger
              ? BoxDecoration(
                  color: const Color(0xFFFF5D6C).withOpacity(0.12),
                  borderRadius: BorderRadius.circular(8),
                )
              : null,
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                height: 18,
                child: Center(
                  child: iconWidget ?? Icon(icon, color: fg, size: 17.5),
                ),
              ),
              const SizedBox(height: 1.5),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  style: TextStyle(
                    color: fg,
                    fontSize: 9.5,
                    fontWeight: danger ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            ],
          ),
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
  final bool supportsPrivacyMode;
  final bool isPrivacyModeOn;
  final bool isViewOnly;
  final bool isViewOnlyLocked;
  final bool isClipboardDisabled;
  final bool canRestartRemote;
  final bool canSendCtrlAltDel;
  final int customFps;
  final String codecFormat;
  final List<String> supportedCodecs;
  final bool isI444;
  final bool isVoiceCallActive;
  final bool isBlockInputOn;
  final bool supportsVirtualDisplay;
  final bool isVirtualDisplayOn;
  final bool supportsAllDisplays;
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
    this.supportsPrivacyMode = false,
    this.isPrivacyModeOn = false,
    this.isViewOnly = false,
    this.isViewOnlyLocked = false,
    this.isClipboardDisabled = false,
    this.canRestartRemote = true,
    this.canSendCtrlAltDel = false,
    this.customFps = 30,
    this.codecFormat = '',
    this.supportedCodecs = const ['h264', 'h265', 'av1', 'vp9'],
    this.isI444 = false,
    this.isVoiceCallActive = false,
    this.isBlockInputOn = false,
    this.supportsVirtualDisplay = false,
    this.isVirtualDisplayOn = false,
    this.supportsAllDisplays = false,
    this.monitors = const MacActionDrawerMonitorSnapshot(),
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
  VoidCallback? onOpenDisplayOptions,
  VoidCallback? onOpenMoreActions,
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
  bool Function()? readBlockInputOn,
  bool Function()? readVirtualDisplayOn,
  bool Function()? readVoiceCallActive,
  String? Function()? readTemporaryOrientationLabel,
  KapiRemoteAutoUnlockState? Function()? readRemoteAutoUnlockState,
  VoidCallback? onOpenRemoteAutoUnlock,
  ValueChanged<int>? onSwitchDisplay,
  void Function(int display, int width, int height)? onChangeResolution,
  ValueChanged<String>? onSetImageQuality,
  ValueChanged<String>? onSetViewStyle,
  VoidCallback? onToggleQualityMonitor,
  VoidCallback? onToggleFollowRemoteCursor,
  VoidCallback? onLockNow,
  VoidCallback? onTogglePrivacyMode,
  ValueChanged<bool>? onSetViewOnly,
  VoidCallback? onSendClipboardKeystrokes,
  VoidCallback? onRefreshVideo,
  VoidCallback? onSendCtrlAltDel,
  VoidCallback? onRestartRemote,
  VoidCallback? onToggleDisableClipboard,
  VoidCallback? onDisconnect,
  ValueChanged<int>? onSetCustomFps,
  ValueChanged<String>? onSetCodecFormat,
  ValueChanged<bool>? onSetI444,
  VoidCallback? onToggleVoiceCall,
  ValueChanged<bool>? onSetBlockInput,
  ValueChanged<bool>? onToggleVirtualDisplay,
  VoidCallback? onSelectAllDisplays,
  VoidCallback? onOpenFileTransfer,
  VoidCallback? onTakeScreenshot,
  VoidCallback? onOpenGestureGuide,
  ValueChanged<MacOrientationPolicy>? onSetOrientationPolicy,
  ValueChanged<MobileKeepaliveMode>? onSetKeepaliveMode,
  ValueChanged<bool>? onSetAutoFitResolution,
  String? temporaryOrientationLabel,
  VoidCallback? onClearTemporaryOrientation,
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
  var localPrivacyMode = sessionState.isPrivacyModeOn;
  var localViewOnly = sessionState.isViewOnly;
  var localDisableClipboard = sessionState.isClipboardDisabled;
  var localCurrentDisplay = sessionState.monitors.currentDisplay;
  var localCustomFps = sessionState.customFps;
  var localCodec = sessionState.codecFormat;
  var localI444 = sessionState.isI444;
  var localVoiceCall = sessionState.isVoiceCallActive;
  var localBlockInput = sessionState.isBlockInputOn;
  var localVirtualDisplay = sessionState.isVirtualDisplayOn;
  var localTempOrientationLabel = temporaryOrientationLabel;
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
                              const Expanded(
                                child: Text(
                                  '悬浮虚拟鼠标',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Color(0xFFF0F5FF),
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                  ),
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
                        setSheetState(() {
                          localQuality = kRemoteImageQualityBest;
                          localCustomFps = kDefaultFps.toInt();
                        });
                        onSetImageQuality?.call(kRemoteImageQualityBest);
                      },
                    ),
                    const SizedBox(width: 6),
                    _choicePill(
                      label: '平衡',
                      selected: localQuality == kRemoteImageQualityBalanced,
                      onTap: () {
                        setSheetState(() {
                          localQuality = kRemoteImageQualityBalanced;
                          localCustomFps = kDefaultFps.toInt();
                        });
                        onSetImageQuality?.call(kRemoteImageQualityBalanced);
                      },
                    ),
                    const SizedBox(width: 6),
                    _choicePill(
                      label: '流畅优先',
                      selected: localQuality == kRemoteImageQualityLow,
                      onTap: () {
                        setSheetState(() {
                          localQuality = kRemoteImageQualityLow;
                          localCustomFps = kDefaultFps.toInt();
                        });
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
                _sectionTitle('屏幕旋转策略'),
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
                        label: '跟随系统',
                        selected: cfg.orientationPolicy ==
                            MacOrientationPolicy.followSystem,
                        onTap: () {
                          unawaited(store.update(cfg.copyWith(
                              orientationPolicy:
                                  MacOrientationPolicy.followSystem)));
                          onSetOrientationPolicy
                              ?.call(MacOrientationPolicy.followSystem);
                          setSheetState(() => localTempOrientationLabel = null);
                        },
                      ),
                      _segmentTab(
                        label: '锁定横屏',
                        selected: cfg.orientationPolicy ==
                            MacOrientationPolicy.lockLandscape,
                        onTap: () {
                          unawaited(store.update(cfg.copyWith(
                              orientationPolicy:
                                  MacOrientationPolicy.lockLandscape)));
                          onSetOrientationPolicy
                              ?.call(MacOrientationPolicy.lockLandscape);
                          setSheetState(() => localTempOrientationLabel = null);
                        },
                      ),
                      _segmentTab(
                        label: '锁定竖屏',
                        selected: cfg.orientationPolicy ==
                            MacOrientationPolicy.lockPortrait,
                        onTap: () {
                          unawaited(store.update(cfg.copyWith(
                              orientationPolicy:
                                  MacOrientationPolicy.lockPortrait)));
                          onSetOrientationPolicy
                              ?.call(MacOrientationPolicy.lockPortrait);
                          setSheetState(() => localTempOrientationLabel = null);
                        },
                      ),
                    ],
                  ),
                ),
                if ((readTemporaryOrientationLabel?.call() ??
                        localTempOrientationLabel) !=
                    null) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '当前处于 ${readTemporaryOrientationLabel?.call() ?? localTempOrientationLabel}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Color(0xFFFBBF24),
                            fontSize: 11,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      if (onClearTemporaryOrientation != null)
                        InkWell(
                          onTap: () {
                            onClearTemporaryOrientation();
                            setSheetState(
                                () => localTempOrientationLabel = null);
                          },
                          child: const Text(
                            '立即恢复',
                            style: TextStyle(
                              color: Color(0xFF60A5FA),
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
                if (onSetCustomFps != null) ...[
                  const SizedBox(height: 14),
                  _sectionTitle('目标帧率'),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      for (final fps in const [30, 60, 120]) ...[
                        if (fps != 30) const SizedBox(width: 6),
                        _choicePill(
                          label: '${fps}fps',
                          selected: localCustomFps == fps,
                          onTap: () {
                            setSheetState(() => localCustomFps = fps);
                            onSetCustomFps(fps);
                          },
                        ),
                      ],
                    ],
                  ),
                ],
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
                        selected: localViewStyle != kRemoteViewStyleOriginal &&
                            localViewStyle != kRemoteViewStyleFill,
                        onTap: () {
                          setSheetState(
                              () => localViewStyle = kRemoteViewStyleAdaptive);
                          onSetViewStyle?.call(kRemoteViewStyleAdaptive);
                        },
                      ),
                      _segmentTab(
                        label: '满屏铺满',
                        selected: localViewStyle == kRemoteViewStyleFill,
                        onTap: () {
                          setSheetState(
                              () => localViewStyle = kRemoteViewStyleFill);
                          onSetViewStyle?.call(kRemoteViewStyleFill);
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
                if (onSetCodecFormat != null &&
                    sessionState.supportedCodecs.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  _sectionTitle('视频编码'),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      for (final entry in [
                        ('', '自动'),
                        if (sessionState.supportedCodecs.contains('h264'))
                          ('h264', 'H264'),
                        if (sessionState.supportedCodecs.contains('h265'))
                          ('h265', 'H265'),
                        if (sessionState.supportedCodecs.contains('av1'))
                          ('av1', 'AV1'),
                        if (sessionState.supportedCodecs.contains('vp9'))
                          ('vp9', 'VP9'),
                      ]) ...[
                        if (entry.$1.isNotEmpty) const SizedBox(width: 5),
                        _choicePill(
                          label: entry.$2,
                          selected: localCodec.toLowerCase() == entry.$1,
                          onTap: () {
                            setSheetState(() => localCodec = entry.$1);
                            onSetCodecFormat(entry.$1);
                          },
                        ),
                      ],
                    ],
                  ),
                ],
                const SizedBox(height: 14),
                Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF23262F),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    children: [
                      _switchTile(
                        switchKey: const ValueKey('switch-perf-capsule'),
                        title: '顶部精简延迟 / 帧率胶囊',
                        value: cfg.showPerfCapsule,
                        onChanged: (v) {
                          unawaited(store
                              .update(cfg.copyWith(showPerfCapsule: v)));
                          setSheetState(() {});
                        },
                      ),
                      _divider(),
                      _switchTile(
                        switchKey: const ValueKey('switch-auto-fit-res'),
                        title: '横屏自动适配远端分辨率',
                        value: cfg.autoFitRemoteResolution,
                        onChanged: (v) {
                          unawaited(store.update(
                              cfg.copyWith(autoFitRemoteResolution: v)));
                          onSetAutoFitResolution?.call(v);
                          setSheetState(() {});
                        },
                      ),
                      if (onSetI444 != null) ...[
                        _divider(),
                        _switchTile(
                          switchKey: const ValueKey('switch-i444-truecolor'),
                          title: '真彩 4:4:4',
                          value: localI444,
                          onChanged: (v) {
                            setSheetState(() => localI444 = v);
                            onSetI444(v);
                          },
                        ),
                      ],
                      _divider(),
                      _switchTile(
                        title: '连接质量监控浮窗',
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
                        onTap: () => setSheetState(
                            () => activePage = MacActionDrawerPage.monitors),
                      ),
                    ],
                  ),
                ),
              ],
            );
          }

          Widget buildSecuritySubpage() {
            final remoteAutoUnlock = readRemoteAutoUnlockState?.call();
            final showRemoteAutoUnlock =
                remoteAutoUnlock != null &&
                remoteAutoUnlock.supported &&
                onOpenRemoteAutoUnlock != null;
            final isPrelogin = remoteAutoUnlock?.isPrelogin == true;
            final isRemoteLocked = remoteAutoUnlock?.screenLocked == true;
            final isRemoteConfigured =
                remoteAutoUnlock?.autoUnlockConfigured == true;
            final String remoteStatusText;
            final Color remoteBadgeColor;
            if (isPrelogin) {
              remoteStatusText = '开机加密界面';
              remoteBadgeColor = const Color(0xFFF59E0B);
            } else if (isRemoteLocked && !isRemoteConfigured) {
              remoteStatusText = '当前锁屏 · 未开启';
              remoteBadgeColor = const Color(0xFFF59E0B);
            } else if (isRemoteLocked) {
              remoteStatusText = '当前锁屏 · 点击解锁';
              remoteBadgeColor = const Color(0xFF3B82F6);
            } else if (isRemoteConfigured) {
              remoteStatusText = '已开启';
              remoteBadgeColor = const Color(0xFF22C55E);
            } else {
              remoteStatusText = '未开启';
              remoteBadgeColor = Colors.white54;
            }
            return Column(
              key: const ValueKey('drawer-page-security'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (showRemoteAutoUnlock) ...[
                  _sectionTitle('锁屏免密解锁'),
                  const SizedBox(height: 8),
                  Material(
                    color: const Color(0xFF23262F),
                    borderRadius: BorderRadius.circular(12),
                    child: InkWell(
                      key: const ValueKey('btn-remote-auto-unlock'),
                      borderRadius: BorderRadius.circular(12),
                      onTap: isPrelogin
                          ? null
                          : () {
                              Navigator.of(sheetCtx).pop();
                              onOpenRemoteAutoUnlock.call();
                            },
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
                        child: Row(
                          children: [
                            Icon(
                              isRemoteLocked
                                  ? Icons.lock_open_rounded
                                  : Icons.verified_user_outlined,
                              size: 18,
                              color: remoteBadgeColor == Colors.white54
                                  ? const Color(0xFF60A5FA)
                                  : remoteBadgeColor,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                isRemoteLocked
                                    ? '解锁屏幕 / 配置免密'
                                    : (isRemoteConfigured
                                        ? '更新锁屏免密密码'
                                        : '开启远程锁屏免密'),
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 7, vertical: 2.5),
                              decoration: BoxDecoration(
                                color: remoteBadgeColor.withOpacity(0.16),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                remoteStatusText,
                                style: TextStyle(
                                  color: remoteBadgeColor,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                ],
                _sectionTitle('快捷锁屏'),
                const SizedBox(height: 8),
                _pillButton(
                  key: const ValueKey('btn-lock-now'),
                  icon: Icons.lock_outline_rounded,
                  label: '立即锁屏',
                  onTap: () {
                    Navigator.of(sheetCtx).pop();
                    onLockNow?.call();
                  },
                ),
                const SizedBox(height: 14),
                _sectionTitle('会话保护'),
                const SizedBox(height: 8),
                Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF23262F),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    children: [
                      _switchTile(
                        switchKey: const ValueKey('switch-view-only'),
                        title: '仅观看模式',
                        value: currentViewOnly(),
                        onChanged: sessionState.isViewOnlyLocked
                            ? null
                            : (v) {
                                setSheetState(() => localViewOnly = v);
                                onSetViewOnly?.call(v);
                              },
                      ),
                      if (peerPlatform == kPeerPlatformWindows &&
                          onSetBlockInput != null) ...[
                        _divider(),
                        _switchTile(
                          switchKey: const ValueKey('switch-block-input'),
                          title: '锁定被控端键鼠',
                          value: readBlockInputOn?.call() ?? localBlockInput,
                          onChanged: (v) {
                            setSheetState(() => localBlockInput = v);
                            onSetBlockInput(v);
                          },
                        ),
                      ],
                    ],
                  ),
                ),
                if (onSetKeepaliveMode != null) ...[
                  const SizedBox(height: 14),
                  _sectionTitle('后台切出保活时长'),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(3),
                    decoration: BoxDecoration(
                      color: const Color(0xFF2A2D36),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: [
                        for (final mode in MobileKeepaliveMode.values)
                          _segmentTab(
                            label: mode.label,
                            selected: cfg.keepaliveMode == mode,
                            onTap: () {
                              unawaited(store
                                  .update(cfg.copyWith(keepaliveMode: mode)));
                              onSetKeepaliveMode(mode);
                              setSheetState(() {});
                            },
                          ),
                      ],
                    ),
                  ),
                ],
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
                  if (onOpenFileTransfer != null)
                    _GridBtnSpec(
                      icon: Icons.folder_open_rounded,
                      label: '传文件',
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        onOpenFileTransfer();
                      },
                    ),
                  if (onToggleVoiceCall != null)
                    _GridBtnSpec(
                      icon: (readVoiceCallActive?.call() ?? localVoiceCall)
                          ? Icons.mic_rounded
                          : Icons.mic_none_rounded,
                      label: (readVoiceCallActive?.call() ?? localVoiceCall)
                          ? '挂断语音'
                          : '语音通话',
                      onTap: () {
                        setSheetState(() => localVoiceCall =
                            !(readVoiceCallActive?.call() ?? localVoiceCall));
                        onToggleVoiceCall();
                      },
                    ),
                  if (onTakeScreenshot != null)
                    _GridBtnSpec(
                      icon: Icons.camera_alt_outlined,
                      label: '远端截图',
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        onTakeScreenshot();
                      },
                    ),
                  _GridBtnSpec(
                    icon: Icons.refresh_rounded,
                    label: '刷新画面',
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      onRefreshVideo?.call();
                    },
                  ),
                  if (sessionState.canSendCtrlAltDel)
                    _GridBtnSpec(
                      icon: Icons.keyboard_command_key_rounded,
                      label: 'Ctrl+Alt+Del',
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        onSendCtrlAltDel?.call();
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
                ]),
              ],
            );
          }

          Widget buildMoreSubpage() {
            return Column(
              key: const ValueKey('drawer-page-more'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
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
                        switchKey:
                            const ValueKey('switch-direct-touch-magnifier'),
                        title: '触屏长按放大镜定位/选字',
                        value: cfg.enableDirectTouchMagnifier,
                        onChanged: (v) {
                          unawaited(store.update(
                              cfg.copyWith(enableDirectTouchMagnifier: v)));
                          setSheetState(() {});
                        },
                      ),
                      _divider(),
                      _switchTile(
                        switchKey: const ValueKey(
                            'mac-gesture-auto-copy-macos-switch'),
                        title: '放大镜选字自动复制',
                        value: cfg.autoCopyOnMagnifierSelectMacOs,
                        onChanged: (v) {
                          unawaited(store.update(cfg.copyWith(
                              autoCopyOnMagnifierSelectMacOs: v)));
                          setSheetState(() {});
                        },
                      ),
                      _divider(),
                      _switchTile(
                        title: '三指下滑切换窗口',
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
                        switchKey: const ValueKey('switch-pure-hover'),
                        title: '放大镜纯悬停定位',
                        value: cfg.pureHoverOnMagnifierRelease,
                        onChanged: (v) {
                          unawaited(store.update(cfg.copyWith(
                              pureHoverOnMagnifierRelease: v)));
                          setSheetState(() {});
                        },
                      ),
                      _divider(),
                      _switchTile(
                        switchKey: const ValueKey('switch-simul-pinch-pan'),
                        title: '双指同步缩放与平移',
                        value: cfg.simultaneousPinchPan,
                        onChanged: (v) {
                          unawaited(store
                              .update(cfg.copyWith(simultaneousPinchPan: v)));
                          setSheetState(() {});
                        },
                      ),
                      _divider(),
                      _switchTile(
                        switchKey: const ValueKey('switch-floating-macros'),
                        title: '自定义悬浮快捷按键',
                        value: cfg.showFloatingMacros,
                        onChanged: (v) {
                          unawaited(store
                              .update(cfg.copyWith(showFloatingMacros: v)));
                          setSheetState(() {});
                        },
                      ),
                      _divider(),
                      _switchTile(
                        switchKey: const ValueKey('switch-haptics-enabled'),
                        title: '触觉震动反馈',
                        value: cfg.hapticsEnabled,
                        onChanged: (v) {
                          unawaited(
                              store.update(cfg.copyWith(hapticsEnabled: v)));
                          setSheetState(() {});
                        },
                      ),
                      _divider(),
                      _switchTile(
                        switchKey: const ValueKey('switch-swap-ctrl-cmd'),
                        title: '物理键盘 Ctrl / Cmd 互换',
                        value: cfg.swapCtrlCmd,
                        onChanged: (v) {
                          unawaited(store.update(cfg.copyWith(swapCtrlCmd: v)));
                          setSheetState(() {});
                        },
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                _sectionTitle('指针与滚轮灵敏度'),
                const SizedBox(height: 8),
                Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF23262F),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    children: [
                      _sliderTile(
                        title: '触控板移动灵敏度',
                        value: cfg.trackpadSensitivity,
                        min: 0.4,
                        max: 3.0,
                        valueLabel:
                            '${cfg.trackpadSensitivity.toStringAsFixed(1)}x',
                        onChanged: (v) {
                          unawaited(store.update(
                              cfg.copyWith(trackpadSensitivity: v)));
                          setSheetState(() {});
                        },
                      ),
                      _divider(),
                      _sliderTile(
                        title: '双指滚轮灵敏度',
                        value: cfg.scrollSensitivity,
                        min: 0.4,
                        max: 3.0,
                        valueLabel:
                            '${cfg.scrollSensitivity.toStringAsFixed(1)}x',
                        onChanged: (v) {
                          unawaited(store
                              .update(cfg.copyWith(scrollSensitivity: v)));
                          setSheetState(() {});
                        },
                      ),
                      _divider(),
                      _sliderTile(
                        title: '放大镜微调倍率',
                        value: cfg.precisionCursorFactor,
                        min: 0.15,
                        max: 0.8,
                        valueLabel:
                            '${cfg.precisionCursorFactor.toStringAsFixed(2)}x',
                        onChanged: (v) {
                          unawaited(store.update(
                              cfg.copyWith(precisionCursorFactor: v)));
                          setSheetState(() {});
                        },
                      ),
                    ],
                  ),
                ),
                if (onOpenGestureGuide != null) ...[
                  const SizedBox(height: 12),
                  _pillButton(
                    key: const ValueKey('btn-open-gesture-guide'),
                    icon: Icons.help_outline_rounded,
                    label: '查看触控与手势指南',
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      onOpenGestureGuide();
                    },
                  ),
                ],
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
                          final isAllDisplays =
                              monitorSnap.currentDisplay == kAllDisplayValue;
                          final selected = !isAllDisplays && i == activeDispIdx;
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
                      if (sessionState.supportsAllDisplays &&
                          onSelectAllDisplays != null)
                        InkWell(
                          key: const ValueKey('drawer-monitor-all'),
                          borderRadius: BorderRadius.circular(10),
                          onTap: () {
                            setSheetState(() {
                              localCurrentDisplay = kAllDisplayValue;
                              pendingResolutionKey = null;
                            });
                            onSelectAllDisplays();
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 9),
                            decoration: BoxDecoration(
                              color: monitorSnap.currentDisplay ==
                                      kAllDisplayValue
                                  ? const Color(0xFF3378FF).withOpacity(0.2)
                                  : const Color(0xFF23262F),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: monitorSnap.currentDisplay ==
                                        kAllDisplayValue
                                    ? const Color(0xFF60A5FA)
                                    : Colors.white.withOpacity(0.1),
                                width: monitorSnap.currentDisplay ==
                                        kAllDisplayValue
                                    ? 1.1
                                    : 0.8,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.view_carousel_rounded,
                                  size: 16,
                                  color: monitorSnap.currentDisplay ==
                                          kAllDisplayValue
                                      ? const Color(0xFF60A5FA)
                                      : Colors.white.withOpacity(0.75),
                                ),
                                const SizedBox(width: 6),
                                const Text(
                                  '全部屏幕',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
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
                if (sessionState.supportsVirtualDisplay &&
                    onToggleVirtualDisplay != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    decoration: BoxDecoration(
                      color: const Color(0xFF23262F),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: _switchTile(
                      switchKey: const ValueKey('switch-virtual-display'),
                      title: '虚拟扩展屏',
                      value: readVirtualDisplayOn?.call() ?? localVirtualDisplay,
                      onChanged: (readPrivacyModeOn?.call() ?? localPrivacyMode)
                          ? null
                          : (v) {
                              setSheetState(() => localVirtualDisplay = v);
                              onToggleVirtualDisplay(v);
                            },
                    ),
                  ),
                ],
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
                else if (options.isEmpty ||
                    (options.length == 1 && options.first.isCurrent))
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
                      'Retina HiDPI',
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
                      '1x 物理分辨率',
                      style: TextStyle(
                        color: Colors.white.withOpacity(0.5),
                        fontSize: 11,
                      ),
                    ),
                  ),
                  buildResolutionRows(physical1xOptions),
                ] else
                  buildResolutionRows(options),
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
                            else if (onOpenGestureGuide != null)
                              InkWell(
                                key: const ValueKey('drawer-help-btn'),
                                borderRadius: BorderRadius.circular(8),
                                onTap: () {
                                  Navigator.of(sheetCtx).pop();
                                  onOpenGestureGuide();
                                },
                                child: SizedBox(
                                  width: 40,
                                  height: 30,
                                  child: Center(
                                    child: Icon(
                                      Icons.help_outline_rounded,
                                      color: Colors.white.withOpacity(0.76),
                                      size: 18,
                                    ),
                                  ),
                                ),
                              )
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
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                child: buildAnimatedBody(monitorSnap),
              ),
              footer: onDisconnect == null
                  ? null
                  : Container(
                      width: double.infinity,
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
                              'drawer-portrait-disconnect-btn'),
                          borderRadius: BorderRadius.circular(10),
                          onTap: () {
                            sink.triggerHaptic(MacHapticType.selection);
                            Navigator.of(sheetCtx).pop();
                            onDisconnect();
                          },
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(vertical: 9),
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
    this.footer,
  });

  final double maxHeight;
  final List<Widget> headerChildren;
  final Widget body;
  final Widget? footer;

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
              if (widget.footer != null) widget.footer!,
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
  String? subtitle,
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
        padding: EdgeInsets.symmetric(
          horizontal: 11,
          vertical: subtitle != null ? 10 : 12,
        ),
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
            if (subtitle != null && subtitle.isNotEmpty) ...[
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
  String? trailingText,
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
            child: trailingText != null && trailingText.isNotEmpty
                ? Text(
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
                  )
                : const SizedBox.shrink(),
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

Widget _sliderTile({
  required String title,
  required double value,
  required double min,
  required double max,
  required String valueLabel,
  required ValueChanged<double> onChanged,
}) {
  return Padding(
    padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: const TextStyle(color: Colors.white, fontSize: 12.5),
              ),
            ),
            Text(
              valueLabel,
              style: const TextStyle(
                color: Color(0xFF60A5FA),
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        SliderTheme(
          data: SliderThemeData(
            trackHeight: 3,
            activeTrackColor: const Color(0xFF3378FF),
            inactiveTrackColor: Colors.white.withOpacity(0.14),
            thumbColor: const Color(0xFF60A5FA),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
          ),
          child: Slider(
            value: value.clamp(min, max).toDouble(),
            min: min,
            max: max,
            onChanged: onChanged,
          ),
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
            String? subtitle,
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
                        horizontal: 12, vertical: 11),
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
                              if (subtitle != null && subtitle.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  subtitle,
                                  style: TextStyle(
                                    color: Colors.white.withOpacity(0.68),
                                    fontSize: 11.5,
                                  ),
                                ),
                              ],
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
                      title: '单指移屏 · 双指滚动',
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
