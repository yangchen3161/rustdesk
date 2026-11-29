import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_controller.dart';
import 'package:flutter_hbb/models/model.dart';

enum CapsuleSwipeDirection {
  none,
  left,
  right,
  up,
  down,
}

enum CapsuleDockAlignment {
  bottomCenter,
  bottomRight,
  bottomLeft,
}

/// Pure swipe classifier for the floating Mac gesture capsule.
CapsuleSwipeDirection classifyCapsuleSwipe(
  Offset totalDelta, {
  double threshold = 32.0,
}) {
  final absX = totalDelta.dx.abs();
  final absY = totalDelta.dy.abs();
  if (absX < threshold && absY < threshold) {
    return CapsuleSwipeDirection.none;
  }
  if (absX >= absY) {
    return totalDelta.dx > 0
        ? CapsuleSwipeDirection.right
        : CapsuleSwipeDirection.left;
  }
  return totalDelta.dy < 0
      ? CapsuleSwipeDirection.up
      : CapsuleSwipeDirection.down;
}

/// Floating single-thumb Mac gesture capsule for Android phones.
///
/// Avoids Android OEM 3-finger screenshot and edge-back collisions by letting
/// one thumb trigger macOS multi-finger gestures directly on the pill:
/// - Swipe left/right: switch macOS desktop spaces (`Ctrl + ←/→`)
/// - Swipe up: Mission Control (`Ctrl + ↑`)
/// - Swipe down: App Exposé (`Ctrl + ↓`)
/// - Tap: toggle quick action tray (preset switch, canvas lock, reset view,
///   back/forward, Spotlight, app switch, copy/paste/undo)
/// - Long-press & drag: temporary one-handed precision trackpad
class MacGestureCapsuleOverlay extends StatefulWidget {
  final FFI ffi;
  final MacGestureActionSink? sinkOverride;
  final MacGestureConfigStore? configStore;
  final VoidCallback? onToggleKeyboard;
  final VoidCallback? onToggleBottomBar;
  final bool isBottomBarVisible;

  const MacGestureCapsuleOverlay({
    super.key,
    required this.ffi,
    this.sinkOverride,
    this.configStore,
    this.onToggleKeyboard,
    this.onToggleBottomBar,
    this.isBottomBarVisible = true,
  });

  @override
  State<MacGestureCapsuleOverlay> createState() =>
      _MacGestureCapsuleOverlayState();
}

class _MacGestureCapsuleOverlayState extends State<MacGestureCapsuleOverlay> {
  static const Duration _kLongPressTrackpadDelay = Duration(milliseconds: 320);
  static const double _kSwipeThreshold = 32.0;

  late final MacGestureActionSink _sink;
  late final MacShortcutDispatcher _shortcuts;

  bool _expanded = false;
  bool _trackpadMode = false;
  CapsuleDockAlignment _dock = CapsuleDockAlignment.bottomCenter;
  CapsuleSwipeDirection _previewDir = CapsuleSwipeDirection.none;
  String? _statusBadge;
  Timer? _badgeTimer;

  Timer? _longPressTimer;
  Offset? _dragStart;
  Offset? _lastDragPos;
  bool _movedBeyondTap = false;

  MacGestureConfigStore get _store =>
      widget.configStore ?? MacGestureConfigStore.instance;

  @override
  void initState() {
    super.initState();
    _sink = widget.sinkOverride ??
        FfiMacGestureActionSink(
          widget.ffi,
          onHint: _showBadge,
        );
    _shortcuts = MacShortcutDispatcher(_sink);
    _store.addListener(_onConfigChanged);
  }

  void _onConfigChanged() {
    if (mounted) setState(() {});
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

  @override
  void dispose() {
    _store.removeListener(_onConfigChanged);
    _longPressTimer?.cancel();
    _badgeTimer?.cancel();
    super.dispose();
  }

  void _onCapsulePointerDown(PointerDownEvent event) {
    _dragStart = event.position;
    _lastDragPos = event.position;
    _movedBeyondTap = false;
    _previewDir = CapsuleSwipeDirection.none;
    _longPressTimer?.cancel();
    _longPressTimer = Timer(_kLongPressTrackpadDelay, () {
      if (!mounted || _movedBeyondTap) return;
      _sink.triggerHaptic(MacHapticType.medium);
      MacTouchFeedbackBus.instance.showReticle(sticky: true);
      setState(() {
        _trackpadMode = true;
        _expanded = false;
      });
      _showBadge('单手触控板模式 · 移动光标', transient: false);
    });
  }

  void _onCapsulePointerMove(PointerMoveEvent event) {
    if (_dragStart == null || _lastDragPos == null) return;
    final delta = event.position - _lastDragPos!;
    _lastDragPos = event.position;

    if (_trackpadMode) {
      final gain = MacTouchGestureController.computeCursorGain(
        delta.distance * 60.0,
        _store.config.trackpadSensitivity,
      );
      unawaited(_sink.moveCursorByDelta(delta * gain, isTouchMode: false));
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
        _sink.triggerHaptic(MacHapticType.selection);
      }
    }
  }

  void _onCapsulePointerUp(PointerUpEvent event) {
    _longPressTimer?.cancel();
    if (_trackpadMode) {
      setState(() => _trackpadMode = false);
      MacTouchFeedbackBus.instance
          .hideReticle(delay: const Duration(milliseconds: 220));
      _showBadge(null);
      _resetDragState();
      return;
    }

    if (!_movedBeyondTap) {
      _sink.triggerHaptic(MacHapticType.selection);
      setState(() => _expanded = !_expanded);
      _resetDragState();
      return;
    }

    final dir = _previewDir;
    _resetDragState();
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
  }

  void _onCapsulePointerCancel(PointerCancelEvent event) {
    _longPressTimer?.cancel();
    if (_trackpadMode) {
      setState(() => _trackpadMode = false);
      MacTouchFeedbackBus.instance.hideReticle();
      _showBadge(null);
    }
    _resetDragState();
  }

  void _resetDragState() {
    _dragStart = null;
    _lastDragPos = null;
    _movedBeyondTap = false;
    if (_previewDir != CapsuleSwipeDirection.none && mounted) {
      setState(() => _previewDir = CapsuleSwipeDirection.none);
    }
  }

  void _cycleDock() {
    _sink.triggerHaptic(MacHapticType.selection);
    setState(() {
      switch (_dock) {
        case CapsuleDockAlignment.bottomCenter:
          _dock = CapsuleDockAlignment.bottomRight;
          break;
        case CapsuleDockAlignment.bottomRight:
          _dock = CapsuleDockAlignment.bottomLeft;
          break;
        case CapsuleDockAlignment.bottomLeft:
          _dock = CapsuleDockAlignment.bottomCenter;
          break;
      }
    });
  }

  String _previewLabel(CapsuleSwipeDirection dir) {
    switch (dir) {
      case CapsuleSwipeDirection.right:
        return '← 上一桌面';
      case CapsuleSwipeDirection.left:
        return '下一桌面 →';
      case CapsuleSwipeDirection.up:
        return '↑ Mission Control';
      case CapsuleSwipeDirection.down:
        return '↓ App Exposé';
      case CapsuleSwipeDirection.none:
        return '';
    }
  }

  Alignment get _alignment {
    switch (_dock) {
      case CapsuleDockAlignment.bottomLeft:
        return Alignment.bottomLeft;
      case CapsuleDockAlignment.bottomRight:
        return Alignment.bottomRight;
      case CapsuleDockAlignment.bottomCenter:
        return Alignment.bottomCenter;
    }
  }

  @override
  Widget build(BuildContext context) {
    final config = _store.config;
    final isDirect = config.preset == MacGesturePreset.directTouchScroll;
    final isLocked = _sink.isCanvasLocked;
    final badgeText = _previewDir != CapsuleSwipeDirection.none
        ? _previewLabel(_previewDir)
        : _statusBadge;

    return Positioned.fill(
      child: Align(
        alignment: _alignment,
        child: Padding(
          padding: const EdgeInsets.only(left: 12, right: 12, bottom: 14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: _dock == CapsuleDockAlignment.bottomLeft
                ? CrossAxisAlignment.start
                : _dock == CapsuleDockAlignment.bottomRight
                    ? CrossAxisAlignment.end
                    : CrossAxisAlignment.center,
            children: [
              if (badgeText != null && badgeText.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: IgnorePointer(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 5),
                      decoration: BoxDecoration(
                        color: Colors.black.withOpacity(0.78),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text(
                        badgeText,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ),
                ),
              if (_expanded)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: _buildActionTray(config, isDirect, isLocked),
                ),
              Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: _onCapsulePointerDown,
                onPointerMove: _onCapsulePointerMove,
                onPointerUp: _onCapsulePointerUp,
                onPointerCancel: _onCapsulePointerCancel,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 140),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  decoration: BoxDecoration(
                    color: _trackpadMode
                        ? Colors.blueAccent.withOpacity(0.88)
                        : Colors.black.withOpacity(_expanded ? 0.82 : 0.56),
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(
                      color: _trackpadMode
                          ? Colors.white.withOpacity(0.7)
                          : Colors.white.withOpacity(0.24),
                      width: 1.0,
                    ),
                    boxShadow: const [
                      BoxShadow(
                        color: Colors.black26,
                        blurRadius: 8,
                        offset: Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _trackpadMode
                            ? Icons.control_camera
                            : (isDirect
                                ? Icons.swipe_vertical
                                : Icons.touch_app),
                        color: Colors.white,
                        size: 16,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        _trackpadMode
                            ? '触控板'
                            : (isDirect ? '直觉滑' : '妙控板'),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Icon(
                        _expanded ? Icons.expand_more : Icons.drag_handle,
                        color: Colors.white70,
                        size: 15,
                      ),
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

  Widget _buildActionTray(
    MacGestureConfig config,
    bool isDirect,
    bool isLocked,
  ) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 340),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.84),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white.withOpacity(0.16), width: 0.8),
      ),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        alignment: WrapAlignment.center,
        children: [
          _trayChip(
            icon: isDirect ? Icons.mouse : Icons.swipe,
            label: isDirect ? '切妙控板' : '切直觉滑',
            active: true,
            onTap: () {
              unawaited(_store.togglePreset());
              _showBadge(isDirect ? '已切换：增强妙控板' : '已切换：直觉触屏滑');
            },
          ),
          _trayChip(
            icon: config.shouldHideLegacyArrow
                ? Icons.visibility_off
                : Icons.near_me,
            label: config.shouldHideLegacyArrow ? '隐形光标' : '经典箭头',
            active: config.shouldHideLegacyArrow,
            onTap: () {
              final nextVis = config.shouldHideLegacyArrow
                  ? MacCursorVisibilityMode.alwaysVisible
                  : MacCursorVisibilityMode.smartAuto;
              unawaited(_store.update(config.copyWith(cursorVisibility: nextVis)));
              _showBadge(nextVis == MacCursorVisibilityMode.smartAuto
                  ? '光标：智能隐身（按需浮现圆点）'
                  : '光标：经典箭头常显');
            },
          ),
          if (widget.onToggleKeyboard != null)
            _trayChip(
              icon: Icons.keyboard,
              label: '键盘',
              onTap: () {
                setState(() => _expanded = false);
                widget.onToggleKeyboard!.call();
              },
            ),
          if (widget.onToggleBottomBar != null)
            _trayChip(
              icon: widget.isBottomBarVisible
                  ? Icons.fullscreen
                  : Icons.fullscreen_exit,
              label: widget.isBottomBarVisible ? '隐藏底栏' : '显示底栏',
              onTap: () {
                widget.onToggleBottomBar!.call();
              },
            ),
          _trayChip(
            icon: isLocked ? Icons.lock : Icons.lock_open,
            label: isLocked ? '已锁画布' : '锁画布',
            active: isLocked,
            onTap: () {
              _sink.setCanvasLocked(!isLocked);
              setState(() {});
              _showBadge(!isLocked ? '画布已锁 · 双指缩放Mac' : '画布已解锁');
            },
          ),
          _trayChip(
            icon: Icons.center_focus_strong,
            label: '复位视野',
            onTap: () {
              _sink.resetCanvas();
              _showBadge('视野已复位');
            },
          ),
          _trayChip(
            icon: Icons.arrow_back,
            label: '后退',
            onTap: () => unawaited(_shortcuts.navigateBack(
                useCmdBracket: config.useCmdBracketForNav)),
          ),
          _trayChip(
            icon: Icons.arrow_forward,
            label: '前进',
            onTap: () => unawaited(_shortcuts.navigateForward(
                useCmdBracket: config.useCmdBracketForNav)),
          ),
          _trayChip(
            icon: Icons.search,
            label: 'Spotlight',
            onTap: () => unawaited(_shortcuts.spotlight()),
          ),
          _trayChip(
            icon: Icons.swap_horiz,
            label: '切应用',
            onTap: () => unawaited(_shortcuts.switchApp()),
          ),
          _trayChip(
            icon: Icons.content_copy,
            label: '复制',
            onTap: () => unawaited(_shortcuts.copy()),
          ),
          _trayChip(
            icon: Icons.content_paste,
            label: '粘贴',
            onTap: () => unawaited(_shortcuts.paste()),
          ),
          _trayChip(
            icon: Icons.undo,
            label: '撤销',
            onTap: () => unawaited(_shortcuts.undo()),
          ),
          _trayChip(
            icon: Icons.dock,
            label: '换位',
            onTap: _cycleDock,
          ),
        ],
      ),
    );
  }

  Widget _trayChip({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool active = false,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: active
              ? Colors.blueAccent.withOpacity(0.32)
              : Colors.white.withOpacity(0.1),
          borderRadius: BorderRadius.circular(12),
          border: active
              ? Border.all(color: Colors.blueAccent.withOpacity(0.75))
              : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white, size: 14),
            const SizedBox(width: 4),
            Text(
              label,
              style: const TextStyle(color: Colors.white, fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }
}
