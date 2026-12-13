import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:get/get.dart' show ever, RxBool, Worker;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_controller.dart';

/// Cardinal scroll direction for the 4-way middle-button scroll cross slider.
enum VirtualMouseScrollDir {
  none,
  up,
  down,
  left,
  right,
}

/// Pure, unit-testable result of mapping a finger offset from the center of the
/// 4-way middle-button scroll pad to puck position, direction, speed tier, and
/// per-frame scroll delta.
class VirtualMouseScrollSample {
  final Offset puckOffset;
  final VirtualMouseScrollDir direction;
  final int speedTier;
  final double speedMultiplier;
  final Offset scrollDeltaPx;

  const VirtualMouseScrollSample({
    required this.puckOffset,
    required this.direction,
    required this.speedTier,
    required this.speedMultiplier,
    required this.scrollDeltaPx,
  });

  static const zero = VirtualMouseScrollSample(
    puckOffset: Offset.zero,
    direction: VirtualMouseScrollDir.none,
    speedTier: 0,
    speedMultiplier: 0.0,
    scrollDeltaPx: Offset.zero,
  );
}

/// Computes puck coordinates (strictly constrained to a single cardinal axis —
/// pure vertical OR pure horizontal, never diagonal/combined), active
/// direction, speed tier (0..3), and per-60Hz-frame viewport scroll step.
///
/// Sign convention matches `MacTouchGestureController`:
/// - pushing puck DOWN (`rawDelta.dy > 0`) emits `(0, negative)`
///   so the remote viewport scrolls DOWN (revealing lower content);
/// - pushing puck RIGHT (`rawDelta.dx > 0`) emits `(negative, 0)`
///   so the remote viewport scrolls RIGHT.
VirtualMouseScrollSample computeVirtualMouseScrollSample(
  Offset rawDelta, {
  VirtualMouseScrollDir previousDirection = VirtualMouseScrollDir.none,
  double maxTravel = 62.0,
  double deadzone = 10.0,
  double axisSwitchHysteresis = 1.15,
  double sensitivity = 1.0,
}) {
  final absX = rawDelta.dx.abs();
  final absY = rawDelta.dy.abs();
  final rawDist = rawDelta.distance;
  if (rawDist <= deadzone || maxTravel <= deadzone) {
    return VirtualMouseScrollSample(
      puckOffset: rawDist > 0
          ? Offset(
              rawDelta.dx.clamp(-deadzone, deadzone).toDouble(),
              rawDelta.dy.clamp(-deadzone, deadzone).toDouble(),
            )
          : Offset.zero,
      direction: VirtualMouseScrollDir.none,
      speedTier: 0,
      speedMultiplier: 0.0,
      scrollDeltaPx: Offset.zero,
    );
  }

  // Strictly choose ONE cardinal axis (vertical OR horizontal), with gentle
  // hysteresis to prevent jitter right along the 45-degree boundary.
  final bool wasVertical = previousDirection == VirtualMouseScrollDir.up ||
      previousDirection == VirtualMouseScrollDir.down;
  final bool wasHorizontal = previousDirection == VirtualMouseScrollDir.left ||
      previousDirection == VirtualMouseScrollDir.right;
  final bool useVertical;
  if (wasVertical) {
    useVertical = absX <= absY * axisSwitchHysteresis;
  } else if (wasHorizontal) {
    useVertical = absY > absX * axisSwitchHysteresis;
  } else {
    useVertical = absY >= absX;
  }

  final double axisSigned = useVertical ? rawDelta.dy : rawDelta.dx;
  final double clampedAxis =
      axisSigned.clamp(-maxTravel, maxTravel).toDouble();
  final double axisDist = clampedAxis.abs();
  if (axisDist <= deadzone) {
    return VirtualMouseScrollSample(
      puckOffset:
          useVertical ? Offset(0.0, clampedAxis) : Offset(clampedAxis, 0.0),
      direction: VirtualMouseScrollDir.none,
      speedTier: 0,
      speedMultiplier: 0.0,
      scrollDeltaPx: Offset.zero,
    );
  }

  final norm =
      ((axisDist - deadzone) / (maxTravel - deadzone)).clamp(0.0, 1.0);
  final tier = norm > 0.72 ? 3 : (norm > 0.34 ? 2 : 1);
  final VirtualMouseScrollDir dir;
  if (useVertical) {
    dir = clampedAxis < 0
        ? VirtualMouseScrollDir.up
        : VirtualMouseScrollDir.down;
  } else {
    dir = clampedAxis < 0
        ? VirtualMouseScrollDir.left
        : VirtualMouseScrollDir.right;
  }

  // Smooth nonlinear curve: precise line-by-line near center, rapid fly-scroll
  // near the outer bumper (aligned with UU Remote Android's 4-way scroll pad).
  final baseSpeedPx =
      (2.0 + math.pow(norm, 1.85).toDouble() * 20.0) * sensitivity;
  final double sign = clampedAxis > 0 ? -1.0 : 1.0;
  final Offset puck =
      useVertical ? Offset(0.0, clampedAxis) : Offset(clampedAxis, 0.0);
  final Offset scrollDeltaPx = useVertical
      ? Offset(0.0, sign * baseSpeedPx)
      : Offset(sign * baseSpeedPx, 0.0);
  final multiplier = 0.6 + math.pow(norm, 1.65).toDouble() * 3.4;

  return VirtualMouseScrollSample(
    puckOffset: puck,
    direction: dir,
    speedTier: tier,
    speedMultiplier: multiplier,
    scrollDeltaPx: scrollDeltaPx,
  );
}

/// Computes the clamped center point of the 4-way scroll cross pad inside
/// [viewport] so none of the 4 directional arms ever clip off-screen.
Offset clampScrollCrossCenter(
  Offset desiredCenter,
  Size viewport, {
  double padSize = 188.0,
  double topMargin = 36.0,
  double edgeMargin = 10.0,
}) {
  final half = padSize / 2.0;
  final minX = math.min(viewport.width / 2.0, half + edgeMargin);
  final maxX = math.max(minX, viewport.width - half - edgeMargin);
  final minY = math.min(viewport.height / 2.0, half + topMargin);
  final maxY = math.max(minY, viewport.height - half - edgeMargin);
  return Offset(
    desiredCenter.dx.clamp(minX, maxX).toDouble(),
    desiredCenter.dy.clamp(minY, maxY).toDouble(),
  );
}

/// Optional, draggable compact floating Left / Middle (4-way scroll) / Right
/// virtual mouse bar mounted above [MacTouchGestureSurface].
///
/// Key invariants:
/// - Hidden by default (`MacGestureConfig.showVirtualMouseButtons == false`).
/// - Compact single-row horizontal glass pill (`46px` tall) so it never blocks
///   the remote workspace while preserving multi-touch drag-selection.
/// - Short-tapping the middle wheel emits an atomic `MouseButtons.wheel` click.
/// - Long-pressing (or press-and-dragging) the middle wheel expands a 4-way
///   cross scroll slider (↑ / ↓ / ← / →) driving smooth 60fps bidirectional
///   `sendTrackpadScroll(dx, dy)` with nonlinear velocity control.
/// - Force-releases any held mouse button and tears down active scrolling on
///   cancel, silent resume, app backgrounding, toggle off, or widget disposal.
class MacVirtualMouseOverlay extends StatefulWidget {
  final MacGestureActionSink sink;
  final MacGestureConfigStore? configStore;
  final MacTouchFeedbackBus? feedback;
  final Duration clickPulseDuration;
  final Duration scrollLongPressDuration;
  final String peerPlatform;
  final RxBool? silentResume;

  const MacVirtualMouseOverlay({
    super.key,
    required this.sink,
    this.configStore,
    this.silentResume,
    this.feedback,
    this.peerPlatform = kPeerPlatformMacOS,
    this.clickPulseDuration = MacTouchGestureController.kDefaultClickPulse,
    this.scrollLongPressDuration = const Duration(milliseconds: 180),
  });

  @override
  State<MacVirtualMouseOverlay> createState() => _MacVirtualMouseOverlayState();
}

class _MacVirtualMouseOverlayState extends State<MacVirtualMouseOverlay>
    with WidgetsBindingObserver {
  static const double _kPillWidth = 216.0;
  static const double _kPillHeight = 46.0;
  static const double _kEdgeMargin = 12.0;
  static const double _kDragHandleWidth = 24.0;
  static const double _kMiddleSlotWidth = 44.0;
  static const double _kScrollPadSize = 188.0;
  static const double _kScrollMaxTravel = 62.0;
  static const double _kScrollDeadzone = 10.0;
  static const double _kImmediateScrollSlop = 11.0;
  static const Duration _kScrollTickInterval = Duration(milliseconds: 16);

  Offset? _position;
  Size _lastViewport = Size.zero;
  Worker? _silentResumeWorker;

  int? _leftPointerId;
  int? _rightPointerId;

  // Middle wheel & 4-way scroll pad state.
  int? _middlePointerId;
  Offset? _middleDownGlobal;
  Timer? _middleLongPressTimer;
  Timer? _scrollTickTimer;
  bool _scrollPadOpen = false;
  Offset _scrollPadCenter = Offset.zero;
  VirtualMouseScrollSample _scrollSample = VirtualMouseScrollSample.zero;
  double _scrollRemX = 0.0;
  double _scrollRemY = 0.0;

  MacGestureConfigStore get _store =>
      widget.configStore ?? MacGestureConfigStore.instance;

  MacTouchFeedbackBus get _feedback =>
      widget.feedback ?? MacTouchFeedbackBus.instance;

  bool get _isEnabled => _store.config.showVirtualMouseButtons;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _store.addListener(_onConfigChanged);
    _watchSilentResume();
  }

  void _watchSilentResume() {
    _silentResumeWorker?.dispose();
    final resume = widget.silentResume;
    if (resume != null) {
      // A quick tap can still hold the button for its minimum pulse after pointer-up.
      _silentResumeWorker = ever(resume, (bool active) {
        if (active) _forceReleaseAll();
      });
    }
  }

  @override
  void didUpdateWidget(covariant MacVirtualMouseOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.silentResume, widget.silentResume)) {
      _watchSilentResume();
    }
    final oldStore = oldWidget.configStore ?? MacGestureConfigStore.instance;
    if (oldStore != _store) {
      oldStore.removeListener(_onConfigChanged);
      _store.addListener(_onConfigChanged);
    }
    if (!identical(oldWidget.feedback, widget.feedback)) {
      (oldWidget.feedback ?? MacTouchFeedbackBus.instance)
          .virtualMouseAvoidRect = null;
    }
    if (!_isEnabled) {
      _feedback.virtualMouseAvoidRect = null;
      _forceReleaseAll();
    }
  }

  void _onConfigChanged() {
    if (!_isEnabled) {
      _feedback.virtualMouseAvoidRect = null;
      _forceReleaseAll();
    }
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _forceReleaseAll();
    }
  }

  @override
  void dispose() {
    _silentResumeWorker?.dispose();
    _store.removeListener(_onConfigChanged);
    WidgetsBinding.instance.removeObserver(this);
    _feedback.virtualMouseAvoidRect = null;
    _forceReleaseAll(notifyUi: false);
    super.dispose();
  }

  // ----- Left Button -----

  void _onLeftPointerDown(PointerDownEvent event) {
    if (_leftPointerId != null) return;
    _leftPointerId = event.pointer;
    _feedback.acquireLeftHold(MacLeftHolder.virtualLeft, widget.sink);
    _feedback.showReticle(sticky: true);
    widget.sink.triggerHaptic(MacHapticType.light);
    if (mounted) setState(() {});
  }

  void _onLeftPointerUp(PointerUpEvent event) {
    if (_leftPointerId != event.pointer) return;
    _commitLeftRelease();
  }

  void _onLeftPointerCancel(PointerCancelEvent event) {
    if (_leftPointerId != event.pointer) return;
    _commitLeftRelease(cancelPointer: true);
  }

  void _commitLeftRelease(
      {bool notifyUi = true,
      bool teardown = false,
      bool cancelPointer = false}) {
    final wasDown = _leftPointerId != null;
    _leftPointerId = null;
    if (teardown) {
      _feedback.forceReleaseLeftHold(MacLeftHolder.virtualLeft);
    } else if (cancelPointer) {
      _feedback.cancelLeftHold(MacLeftHolder.virtualLeft, widget.sink);
    } else if (wasDown) {
      _feedback.releaseLeftHold(MacLeftHolder.virtualLeft, widget.sink,
          minHoldDuration: widget.clickPulseDuration);
    }
    if (wasDown) _feedback.hideReticle(delay: const Duration(milliseconds: 220));
    if (notifyUi && mounted) setState(() {});
  }

  // ----- Right Button -----

  void _onRightPointerDown(PointerDownEvent event) {
    if (_rightPointerId != null) return;
    _rightPointerId = event.pointer;
    _feedback.acquireRightHold(widget.sink);
    widget.sink.triggerHaptic(MacHapticType.light);
    if (mounted) setState(() {});
  }

  Future<void> _onRightPointerUp(PointerUpEvent event) async {
    if (_rightPointerId != event.pointer) return;
    _rightPointerId = null;
    await _feedback.releaseRightHold(
        minHoldDuration: widget.clickPulseDuration);
    if (mounted) setState(() {});
  }

  void _onRightPointerCancel(PointerCancelEvent event) {
    if (_rightPointerId != event.pointer) return;
    _rightPointerId = null;
    _feedback.cancelRightHold();
    if (mounted) setState(() {});
  }

  // ----- Middle Wheel Button + 4-Way Scroll Pad -----

  Offset _middleButtonCenterInViewport(Size viewport) {
    final pos = _clampedPosition(viewport);
    final innerWidth = _kPillWidth - _kDragHandleWidth - 4.0;
    final leftRightTotal = innerWidth - _kMiddleSlotWidth - 10.0;
    final leftWidth = leftRightTotal / 2.0;
    final cx = pos.dx + _kDragHandleWidth + leftWidth + 5.0 + _kMiddleSlotWidth / 2.0;
    final cy = pos.dy + _kPillHeight / 2.0;
    return Offset(cx, cy);
  }

  void _onMiddlePointerDown(PointerDownEvent event) {
    if (_middlePointerId != null) return;
    _middlePointerId = event.pointer;
    _middleDownGlobal = event.position;
    _scrollPadOpen = false;
    _scrollSample = VirtualMouseScrollSample.zero;
    _scrollRemX = 0.0;
    _scrollRemY = 0.0;
    widget.sink.triggerHaptic(MacHapticType.light);

    _middleLongPressTimer?.cancel();
    _middleLongPressTimer = Timer(widget.scrollLongPressDuration, () {
      if (!mounted || _middlePointerId != event.pointer) return;
      _openScrollPad();
    });
    if (mounted) setState(() {});
  }

  void _openScrollPad() {
    if (_scrollPadOpen) return;
    _scrollPadOpen = true;
    _middleLongPressTimer?.cancel();
    _middleLongPressTimer = null;
    final rawCenter = _middleButtonCenterInViewport(_lastViewport);
    _scrollPadCenter = clampScrollCrossCenter(
      rawCenter,
      _lastViewport,
      padSize: _kScrollPadSize,
    );
    _scrollRemX = 0.0;
    _scrollRemY = 0.0;
    widget.sink.triggerHaptic(MacHapticType.medium);
    _startScrollTicker();
    if (mounted) setState(() {});
  }

  void _startScrollTicker() {
    _scrollTickTimer?.cancel();
    _scrollTickTimer = Timer.periodic(_kScrollTickInterval, (_) {
      if (!mounted || !_scrollPadOpen) {
        _scrollTickTimer?.cancel();
        _scrollTickTimer = null;
        return;
      }
      final step = _scrollSample.scrollDeltaPx;
      if (step == Offset.zero) return;
      final platformScale = scrollScaleForPlatform(widget.peerPlatform);
      if (step.dx == 0.0) {
        _scrollRemX = 0.0;
      }
      if (step.dy == 0.0) {
        _scrollRemY = 0.0;
      }
      _scrollRemX += step.dx * platformScale;
      _scrollRemY += step.dy * platformScale;
      final dx = _scrollRemX.truncate();
      final dy = _scrollRemY.truncate();
      _scrollRemX -= dx;
      _scrollRemY -= dy;
      if (dx != 0 || dy != 0) {
        widget.sink.sendTrackpadScroll(dx, dy);
      }
    });
  }

  void _onMiddlePointerMove(PointerMoveEvent event) {
    if (_middlePointerId != event.pointer || _middleDownGlobal == null) return;
    final delta = event.position - _middleDownGlobal!;
    if (!_scrollPadOpen && delta.distance >= _kImmediateScrollSlop) {
      _openScrollPad();
    }
    if (!_scrollPadOpen) return;

    final prevDir = _scrollSample.direction;
    final prevTier = _scrollSample.speedTier;
    final nextSample = computeVirtualMouseScrollSample(
      delta,
      previousDirection: prevDir,
      maxTravel: _kScrollMaxTravel,
      deadzone: _kScrollDeadzone,
      sensitivity: _store.config.scrollSensitivity,
    );
    if (nextSample.direction != prevDir) {
      _scrollRemX = 0.0;
      _scrollRemY = 0.0;
    }
    _scrollSample = nextSample;
    if (nextSample.direction != VirtualMouseScrollDir.none &&
        (nextSample.direction != prevDir || nextSample.speedTier > prevTier)) {
      widget.sink.triggerHaptic(MacHapticType.selection);
    }
    if (mounted) setState(() {});
  }

  Future<void> _onMiddlePointerUp(PointerUpEvent event) async {
    if (_middlePointerId != event.pointer) return;
    final wasScrollOpen = _scrollPadOpen;
    Future<void>? middleTap;
    if (!wasScrollOpen) {
      middleTap = _feedback.tapMiddle(
        widget.sink,
        minHoldDuration: widget.clickPulseDuration,
      );
    }
    _closeMiddleState();
    if (middleTap != null) {
      try {
        await middleTap;
      } finally {
        if (mounted) setState(() {});
      }
    }
  }

  void _onMiddlePointerCancel(PointerCancelEvent event) {
    if (_middlePointerId != event.pointer) return;
    _closeMiddleState();
  }

  void _closeMiddleState({bool notifyUi = true}) {
    _middleLongPressTimer?.cancel();
    _middleLongPressTimer = null;
    _scrollTickTimer?.cancel();
    _scrollTickTimer = null;
    _middlePointerId = null;
    _middleDownGlobal = null;
    _scrollPadOpen = false;
    _scrollSample = VirtualMouseScrollSample.zero;
    _scrollRemX = 0.0;
    _scrollRemY = 0.0;
    if (notifyUi && mounted) setState(() {});
  }

  void _forceReleaseAll({bool notifyUi = true}) {
    _rightPointerId = null;
    _feedback.forceReleaseRightHold();
    _feedback.forceReleaseMiddleHold();
    _closeMiddleState(notifyUi: false);
    _commitLeftRelease(notifyUi: notifyUi, teardown: true);
  }

  Offset _clampedPosition(Size viewport) {
    final maxX = (viewport.width - _kPillWidth - _kEdgeMargin)
        .clamp(_kEdgeMargin, double.infinity);
    final maxY = (viewport.height - _kPillHeight - _kEdgeMargin)
        .clamp(_kEdgeMargin, double.infinity);
    final raw = _position ??
        Offset(
          maxX,
          (viewport.height - _kPillHeight - 24.0).clamp(_kEdgeMargin, maxY),
        );
    return Offset(
      raw.dx.clamp(_kEdgeMargin, maxX).toDouble(),
      raw.dy.clamp(_kEdgeMargin, maxY).toDouble(),
    );
  }

  String _scrollHudLabel(VirtualMouseScrollSample sample) {
    final speed = sample.speedMultiplier.toStringAsFixed(1);
    switch (sample.direction) {
      case VirtualMouseScrollDir.up:
        return '↑ 向上滚屏 · ${speed}x';
      case VirtualMouseScrollDir.down:
        return '↓ 向下滚屏 · ${speed}x';
      case VirtualMouseScrollDir.left:
        return '← 向左滚屏 · ${speed}x';
      case VirtualMouseScrollDir.right:
        return '→ 向右滚屏 · ${speed}x';
      case VirtualMouseScrollDir.none:
        return '四向滚屏 · 拖动 ↑ ↓ ← →';
    }
  }

  String _puckGlyph(VirtualMouseScrollDir dir) {
    switch (dir) {
      case VirtualMouseScrollDir.up:
        return '↑';
      case VirtualMouseScrollDir.down:
        return '↓';
      case VirtualMouseScrollDir.left:
        return '←';
      case VirtualMouseScrollDir.right:
        return '→';
      case VirtualMouseScrollDir.none:
        return '✦';
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_isEnabled) {
      _feedback.virtualMouseAvoidRect = null;
      return const SizedBox.shrink();
    }

    return SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final viewport = constraints.biggest;
          _lastViewport = viewport;
          if (viewport.width < _kPillWidth || viewport.height < _kPillHeight) {
            // Unmounting the Listener widgets skips PointerCancelEvent; cancel
            // timers/scroll synchronously and release any held buttons right
            // after build so no scroll timer or button press can ever stick.
            _closeMiddleState(notifyUi: false);
            if (_leftPointerId != null ||
                _rightPointerId != null ||
                _feedback.virtualLeftButtonHeld ||
                _feedback.virtualRightButtonActive ||
                _feedback.virtualMiddleButtonActive) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) _forceReleaseAll(notifyUi: false);
              });
            }
            _feedback.virtualMouseAvoidRect = null;
            return const SizedBox.shrink();
          }
          final pos = _clampedPosition(viewport);
          _feedback.virtualMouseAvoidRect =
              Rect.fromLTWH(pos.dx, pos.dy, _kPillWidth, _kPillHeight);
          final leftActive = _leftPointerId != null;
          final rightActive = _feedback.virtualRightButtonActive;
          final middleCharging = _middlePointerId != null && !_scrollPadOpen;
          final middleHighlight =
              _scrollPadOpen || middleCharging || _feedback.virtualMiddleButtonActive;

          return Stack(
            fit: StackFit.expand,
            children: [
              Positioned(
                left: pos.dx,
                top: pos.dy,
                child: Material(
                  key: const ValueKey('virtual-mouse-overlay'),
                  color: Colors.transparent,
                  child: Container(
                    width: _kPillWidth,
                    height: _kPillHeight,
                    decoration: BoxDecoration(
                      color: const Color(0xFF141720).withOpacity(0.90),
                      borderRadius: BorderRadius.circular(15),
                      border: Border.all(
                        color: (leftActive || _scrollPadOpen)
                            ? const Color(0xFF5A98FF).withOpacity(0.88)
                            : Colors.white.withOpacity(0.18),
                        width: 1.0,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withOpacity(0.42),
                          blurRadius: 12,
                          offset: const Offset(0, 4),
                        ),
                        if (leftActive || _scrollPadOpen)
                          BoxShadow(
                            color: const Color(0xFF3B82FF).withOpacity(0.24),
                            blurRadius: 14,
                          ),
                      ],
                    ),
                    child: Row(
                      children: [
                        GestureDetector(
                          key: const ValueKey('virtual-mouse-drag-handle'),
                          behavior: HitTestBehavior.opaque,
                          onPanUpdate: (details) {
                            if (_scrollPadOpen) return;
                            setState(() {
                              final next =
                                  _clampedPosition(viewport) + details.delta;
                              _position = Offset(
                                next.dx.clamp(
                                  _kEdgeMargin,
                                  (viewport.width - _kPillWidth - _kEdgeMargin)
                                      .clamp(_kEdgeMargin, double.infinity),
                                ),
                                next.dy.clamp(
                                  _kEdgeMargin,
                                  (viewport.height -
                                          _kPillHeight -
                                          _kEdgeMargin)
                                      .clamp(_kEdgeMargin, double.infinity),
                                ),
                              );
                            });
                          },
                          child: SizedBox(
                            width: _kDragHandleWidth,
                            height: _kPillHeight,
                            child: Icon(
                              Icons.drag_indicator_rounded,
                              size: 15,
                              color: Colors.white.withOpacity(0.50),
                            ),
                          ),
                        ),
                        Expanded(
                          child: Listener(
                            key: const ValueKey('virtual-mouse-left-btn'),
                            behavior: HitTestBehavior.opaque,
                            onPointerDown: _onLeftPointerDown,
                            onPointerUp: _onLeftPointerUp,
                            onPointerCancel: _onLeftPointerCancel,
                            child: Container(
                              height: _kPillHeight - 8,
                              margin: const EdgeInsets.symmetric(vertical: 4),
                              decoration: BoxDecoration(
                                color: leftActive
                                    ? const Color(0xFF3378FF)
                                    : Colors.white.withOpacity(0.09),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: leftActive
                                      ? const Color(0xFF93C5FD)
                                          .withOpacity(0.75)
                                      : Colors.white.withOpacity(0.07),
                                  width: 0.7,
                                ),
                              ),
                              alignment: Alignment.center,
                              child: Text(
                                leftActive ? '按住' : '左键',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 5),
                        SizedBox(
                          width: _kMiddleSlotWidth,
                          height: _kPillHeight - 8,
                          child: Listener(
                            key: const ValueKey('virtual-mouse-middle-btn'),
                            behavior: HitTestBehavior.opaque,
                            onPointerDown: _onMiddlePointerDown,
                            onPointerMove: _onMiddlePointerMove,
                            onPointerUp: _onMiddlePointerUp,
                            onPointerCancel: _onMiddlePointerCancel,
                            child: Container(
                              padding: const EdgeInsets.all(2.5),
                              decoration: BoxDecoration(
                                color: const Color(0xFF0A0C12).withOpacity(0.85),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: middleHighlight
                                      ? const Color(0xFF67A3FF)
                                      : Colors.white.withOpacity(0.12),
                                  width: middleHighlight ? 1.1 : 0.7,
                                ),
                              ),
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: _scrollPadOpen
                                        ? const [
                                            Color(0xFF4C91FF),
                                            Color(0xFF2563EB),
                                          ]
                                        : const [
                                            Color(0xFF30384D),
                                            Color(0xFF1C2130),
                                            Color(0xFF2A3145),
                                          ],
                                  ),
                                  borderRadius: BorderRadius.circular(7.5),
                                ),
                                child: Column(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceEvenly,
                                  children: [
                                    Icon(
                                      Icons.keyboard_arrow_up_rounded,
                                      size: 10,
                                      color: Colors.white.withOpacity(
                                          middleHighlight ? 0.95 : 0.55),
                                    ),
                                    Container(
                                      width: middleCharging ? 10 : 8,
                                      height: middleCharging ? 10 : 8,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        gradient: const RadialGradient(
                                          center: Alignment(-0.3, -0.3),
                                          colors: [
                                            Color(0xFFAED0FF),
                                            Color(0xFF3B82FF),
                                          ],
                                        ),
                                        boxShadow: [
                                          BoxShadow(
                                            color: const Color(0xFF3B82FF)
                                                .withOpacity(0.75),
                                            blurRadius: 6,
                                          ),
                                        ],
                                      ),
                                    ),
                                    Icon(
                                      Icons.keyboard_arrow_down_rounded,
                                      size: 10,
                                      color: Colors.white.withOpacity(
                                          middleHighlight ? 0.95 : 0.55),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Listener(
                            key: const ValueKey('virtual-mouse-right-btn'),
                            behavior: HitTestBehavior.opaque,
                            onPointerDown: _onRightPointerDown,
                            onPointerUp: _onRightPointerUp,
                            onPointerCancel: _onRightPointerCancel,
                            child: Container(
                              height: _kPillHeight - 8,
                              margin: const EdgeInsets.only(
                                top: 4,
                                bottom: 4,
                                right: 5,
                              ),
                              decoration: BoxDecoration(
                                color: rightActive
                                    ? const Color(0xFF5D56F0)
                                    : Colors.white.withOpacity(0.09),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: rightActive
                                      ? const Color(0xFFC4B5FD)
                                          .withOpacity(0.75)
                                      : Colors.white.withOpacity(0.07),
                                  width: 0.7,
                                ),
                              ),
                              alignment: Alignment.center,
                              child: const Text(
                                '右键',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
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
              if (_scrollPadOpen) _buildFourWayScrollOverlay(viewport),
            ],
          );
        },
      ),
    );
  }

  Widget _buildFourWayScrollOverlay(Size viewport) {
    final half = _kScrollPadSize / 2.0;
    final sample = _scrollSample;
    final clampedCenter = clampScrollCrossCenter(
      _scrollPadCenter,
      viewport,
      padSize: _kScrollPadSize,
    );

    return Positioned(
      left: clampedCenter.dx - half,
      top: clampedCenter.dy - half - 28.0,
      child: IgnorePointer(
        child: SizedBox(
          width: _kScrollPadSize,
          height: _kScrollPadSize + 28.0,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                key: const ValueKey('virtual-mouse-scroll-hud'),
                height: 22.0,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: const Color(0xFF0E121C).withOpacity(0.92),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: const Color(0xFF60A5FA).withOpacity(0.60),
                    width: 0.9,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.42),
                      blurRadius: 10,
                    ),
                  ],
                ),
                alignment: Alignment.center,
                child: Text(
                  _scrollHudLabel(sample),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFFE2EEFF),
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    decoration: TextDecoration.none,
                  ),
                ),
              ),
              const SizedBox(height: 6.0),
              SizedBox(
                key: const ValueKey('virtual-mouse-scroll-pad'),
                width: _kScrollPadSize,
                height: _kScrollPadSize,
                child: CustomPaint(
                  painter: _FourWayScrollCrossPainter(
                    sample: sample,
                    puckGlyph: _puckGlyph(sample.direction),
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

class _FourWayScrollCrossPainter extends CustomPainter {
  final VirtualMouseScrollSample sample;
  final String puckGlyph;

  const _FourWayScrollCrossPainter({
    required this.sample,
    required this.puckGlyph,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2.0;
    final cy = size.height / 2.0;
    final center = Offset(cx, cy);
    const armThickness = 50.0;
    const padInset = 6.0;
    const armRadius = Radius.circular(25.0);

    // Subtle radial backdrop aura
    final auraPaint = Paint()
      ..shader = RadialGradient(
        colors: [
          const Color(0xFF3B82FF).withOpacity(0.20),
          const Color(0xFF0F131E).withOpacity(0.55),
          Colors.transparent,
        ],
        stops: const [0.0, 0.62, 1.0],
      ).createShader(Rect.fromCircle(center: center, radius: size.width * 0.46));
    canvas.drawCircle(center, size.width * 0.46, auraPaint);

    // Unified cross path (vertical + horizontal rounded capsules)
    final vRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(
        cx - armThickness / 2,
        padInset,
        armThickness,
        size.height - padInset * 2,
      ),
      armRadius,
    );
    final hRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(
        padInset,
        cy - armThickness / 2,
        size.width - padInset * 2,
        armThickness,
      ),
      armRadius,
    );
    final crossPath = Path.combine(
      PathOperation.union,
      Path()..addRRect(vRect),
      Path()..addRRect(hRect),
    );

    canvas.drawShadow(crossPath, Colors.black.withOpacity(0.65), 10.0, false);
    canvas.drawPath(
      crossPath,
      Paint()..color = const Color(0xFF121622).withOpacity(0.90),
    );

    // Directional active arm glow gradient
    if (sample.direction != VirtualMouseScrollDir.none && sample.speedTier > 0) {
      canvas.save();
      canvas.clipPath(crossPath);
      final Rect glowRect;
      final Alignment begin;
      final Alignment end;
      switch (sample.direction) {
        case VirtualMouseScrollDir.up:
          glowRect = Rect.fromLTWH(cx - 24, padInset, 48, cy - padInset);
          begin = Alignment.topCenter;
          end = Alignment.bottomCenter;
          break;
        case VirtualMouseScrollDir.down:
          glowRect = Rect.fromLTWH(cx - 24, cy, 48, cy - padInset);
          begin = Alignment.bottomCenter;
          end = Alignment.topCenter;
          break;
        case VirtualMouseScrollDir.left:
          glowRect = Rect.fromLTWH(padInset, cy - 24, cx - padInset, 48);
          begin = Alignment.centerLeft;
          end = Alignment.centerRight;
          break;
        case VirtualMouseScrollDir.right:
          glowRect = Rect.fromLTWH(cx, cy - 24, cx - padInset, 48);
          begin = Alignment.centerRight;
          end = Alignment.centerLeft;
          break;
        case VirtualMouseScrollDir.none:
          glowRect = Rect.zero;
          begin = Alignment.center;
          end = Alignment.center;
          break;
      }
      if (glowRect != Rect.zero) {
        final glowPaint = Paint()
          ..shader = LinearGradient(
            begin: begin,
            end: end,
            colors: [
              const Color(0xFF3B82FF).withOpacity(0.38),
              const Color(0xFF3B82FF).withOpacity(0.02),
            ],
          ).createShader(glowRect);
        canvas.drawRect(glowRect, glowPaint);
      }
      canvas.restore();
    }

    // Crisp rim outline around cross
    canvas.drawPath(
      crossPath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..color = Colors.white.withOpacity(0.20),
    );

    // Subtle center deadzone ring
    canvas.drawCircle(
      center,
      16.0,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..color = const Color(0xFF93C5FD).withOpacity(0.28),
    );

    // 3 progressive chevrons on each arm
    _paintArmChevrons(canvas, center, VirtualMouseScrollDir.up);
    _paintArmChevrons(canvas, center, VirtualMouseScrollDir.down);
    _paintArmChevrons(canvas, center, VirtualMouseScrollDir.left);
    _paintArmChevrons(canvas, center, VirtualMouseScrollDir.right);

    // Energy tether from center to thumb puck
    final puckCenter = center + sample.puckOffset;
    if (sample.puckOffset.distance > 4.0) {
      canvas.drawLine(
        center,
        puckCenter,
        Paint()
          ..color = const Color(0xFF7CB6FF).withOpacity(0.75)
          ..strokeWidth = 3.0
          ..strokeCap = StrokeCap.round,
      );
    }

    // Luminous thumb puck
    const puckRadius = 18.0;
    canvas.drawCircle(
      puckCenter,
      puckRadius + 4.0,
      Paint()
        ..color = const Color(0xFF3B82FF).withOpacity(0.34)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8.0),
    );
    canvas.drawCircle(
      puckCenter,
      puckRadius,
      Paint()
        ..shader = const RadialGradient(
          center: Alignment(-0.35, -0.35),
          colors: [
            Color(0xFFB4D4FF),
            Color(0xFF4589FF),
            Color(0xFF225CE0),
          ],
          stops: [0.0, 0.52, 1.0],
        ).createShader(Rect.fromCircle(center: puckCenter, radius: puckRadius)),
    );
    canvas.drawCircle(
      puckCenter,
      puckRadius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4
        ..color = Colors.white.withOpacity(0.82),
    );

    // Direction glyph inside puck
    final tp = TextPainter(
      text: TextSpan(
        text: puckGlyph,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 13.5,
          fontWeight: FontWeight.w700,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, puckCenter - Offset(tp.width / 2, tp.height / 2));
  }

  void _paintArmChevrons(
      Canvas canvas, Offset center, VirtualMouseScrollDir dir) {
    final isActiveDir = sample.direction == dir;
    for (var tier = 1; tier <= 3; tier++) {
      final dist = 34.0 + (tier - 1) * 14.0;
      final lit = isActiveDir && tier <= sample.speedTier;
      final turbo = isActiveDir && sample.speedTier == 3;
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = lit ? 2.1 : 1.6
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = turbo
            ? Colors.white
            : (lit
                ? const Color(0xFF7EB8FF)
                : const Color(0xFFB0C6EC).withOpacity(0.34));

      final path = Path();
      switch (dir) {
        case VirtualMouseScrollDir.up:
          final y = center.dy - dist;
          path.moveTo(center.dx - 5.5, y + 3.0);
          path.lineTo(center.dx, y - 2.5);
          path.lineTo(center.dx + 5.5, y + 3.0);
          break;
        case VirtualMouseScrollDir.down:
          final y = center.dy + dist;
          path.moveTo(center.dx - 5.5, y - 3.0);
          path.lineTo(center.dx, y + 2.5);
          path.lineTo(center.dx + 5.5, y - 3.0);
          break;
        case VirtualMouseScrollDir.left:
          final x = center.dx - dist;
          path.moveTo(x + 3.0, center.dy - 5.5);
          path.lineTo(x - 2.5, center.dy);
          path.lineTo(x + 3.0, center.dy + 5.5);
          break;
        case VirtualMouseScrollDir.right:
          final x = center.dx + dist;
          path.moveTo(x - 3.0, center.dy - 5.5);
          path.lineTo(x + 2.5, center.dy);
          path.lineTo(x - 3.0, center.dy + 5.5);
          break;
        case VirtualMouseScrollDir.none:
          return;
      }
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _FourWayScrollCrossPainter oldDelegate) {
    return oldDelegate.sample.puckOffset != sample.puckOffset ||
        oldDelegate.sample.direction != sample.direction ||
        oldDelegate.sample.speedTier != sample.speedTier ||
        oldDelegate.puckGlyph != puckGlyph;
  }
}
