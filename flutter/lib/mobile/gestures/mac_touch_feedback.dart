import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';

enum MacTouchRippleKind {
  leftTap,
  rightTap,
}

enum MacLeftHolder { canvasDrag, virtualLeft }

class _LeftPress {
  MacGestureActionSink? sink;
  final downReady = Completer<void>();
  bool downSent = false;
  bool cancelPress = false;
  bool virtualLeftHeld = false;
  bool hasCommittedHold = false;
  final List<Duration> _pendingVirtualClicks = [];
  bool _deliverFailedOriginClick = false;
  MacGestureActionSink? virtualSink;
  int activeCanvasDragEpoch = 0;
  final _startedCanvasEpochs = <int>{};
  final _canceledCanvasEpochs = <int>{};
  FfiMacGestureActionSink? movingSink;
  Future<void>? _up;
  final _heldFor = WidgetsBinding.instance.samplingClock.stopwatch();
  Duration minHoldDuration = Duration.zero;
  Completer<void>? _pulse;
  Timer? _pulseTimer;

  _LeftPress(this.sink);

  bool get requiresPress => virtualLeftHeld || hasCommittedHold;

  bool beginMove(int? canvasEpoch) {
    if (cancelPress || _canceledCanvasEpochs.contains(canvasEpoch)) return false;
    if (canvasEpoch != null) {
      if (!downSent) return false;
      _startedCanvasEpochs.add(canvasEpoch);
    }
    return true;
  }

  Future<void> positionCanvasOrigin(
    MacGestureActionSink target,
    Offset origin,
    int canvasEpoch, {
    required VoidCallback onCanvasOriginFailed,
  }) async {
    if (cancelPress || _canceledCanvasEpochs.contains(canvasEpoch)) return;
    final positioned = downSent && await target.moveCursorToLocal(origin);
    if (!positioned ||
        cancelPress ||
        _canceledCanvasEpochs.contains(canvasEpoch)) {
      _canceledCanvasEpochs.add(canvasEpoch);
      if (!positioned && !cancelPress) onCanvasOriginFailed();
      return;
    }
    _startedCanvasEpochs.add(canvasEpoch);
  }

  Future<void> sendDown(Offset? dragOrigin, {
    int? canvasEpoch,
    VoidCallback? onCanvasOriginFailed,
    bool deferDispatch = true,
  }) async {
    try {
      // A virtual down and cancel can arrive in the same pointer packet.
      if (deferDispatch && canvasEpoch == null) await Future<void>.value();
      if (cancelPress) return;
      if (dragOrigin != null && !_canceledCanvasEpochs.contains(canvasEpoch)) {
        final positioned = await sink!.moveCursorToLocal(dragOrigin);
        if (cancelPress) return;
        if (!positioned) {
          // A failed canvas origin can still leave a virtual click to deliver.
          if (canvasEpoch != null) _canceledCanvasEpochs.add(canvasEpoch);
          onCanvasOriginFailed?.call();
          if (cancelPress || (!virtualLeftHeld && !_deliverFailedOriginClick)) {
            return;
          }
        }
      }
      // Canvas cancellation can arrive while positioning is in flight.
      final originCanceled = _canceledCanvasEpochs.contains(canvasEpoch);
      if (originCanceled || canvasEpoch == null) sink = virtualSink ?? sink;
      final target = sink;
      if (target == null) return;
      _pendingVirtualClicks.clear();
      downSent = true;
      if (canvasEpoch != null && !originCanceled) {
        _startedCanvasEpochs.add(canvasEpoch);
      }
      await target.mouseDown(MouseButtons.left);
      _heldFor.start();
    } finally {
      downReady.complete();
    }
  }

  Future<void> release() async {
    final remaining = minHoldDuration - _heldFor.elapsed;
    if (downSent && !cancelPress && remaining > Duration.zero) {
      final pulse = _pulse = Completer<void>();
      _pulseTimer = Timer(remaining, pulse.complete);
      await pulse.future;
    }
    final target = sink;
    if (!cancelPress && target is FfiMacGestureActionSink) {
      final moves = target.flushCursorMoves();
      if (moves != null) await moves;
    }
    await _sendUp();
  }

  Future<void> releaseOnTeardown() {
    cancelPress = true;
    if (activeCanvasDragEpoch != 0) {
      _canceledCanvasEpochs.add(activeCanvasDragEpoch);
    }
    movingSink?.discardPendingCursorMove();
    _pulseTimer?.cancel();
    final pulse = _pulse;
    if (pulse != null && !pulse.isCompleted) pulse.complete();
    if (downSent && !downReady.isCompleted) {
      return downReady.future.then((_) => _sendUp());
    }
    return _sendUp();
  }

  Future<void> _sendUp() {
    final target = sink;
    if (!downSent || target == null) return Future<void>.value();
    return _up ??= target is FfiMacGestureActionSink
        ? target.sendLeftUp()
        : target.mouseUp(MouseButtons.left);
  }
}

class _HeldCursorMove {
  final MacGestureActionSink sink;
  final bool absolute;
  final _LeftPress? press;
  final int? canvasEpoch;
  Offset offset;
  _HeldCursorMove(
      this.sink, this.offset, this.absolute, this.press, this.canvasEpoch);

  bool belongsTo(_LeftPress? owner, int? epoch) =>
      identical(press, owner) && canvasEpoch == epoch;
}

class MacTouchRipple {
  final Offset position;
  final MacTouchRippleKind kind;
  final DateTime createdAt;

  const MacTouchRipple({
    required this.position,
    required this.kind,
    required this.createdAt,
  });
}

/// Shared visual state for native-feeling mobile touch feedback:
/// - Short tap / right-click ripples (replaces permanent PC cursor arrow)
/// - Touch-and-hold charging ring before right-click / precision cursor activates
/// - Dragging halo during tap-and-drag
/// - On-demand iPadOS-style frosted dot reticle during precision-tuning,
///   capsule one-handed trackpad, or enhanced trackpad cursor motion
class MacTouchFeedbackBus extends ChangeNotifier {
  static final MacTouchFeedbackBus instance = MacTouchFeedbackBus();

  static const Duration kRippleDuration = Duration(milliseconds: 220);
  static const Duration kReticleIdleFadeDelay = Duration(milliseconds: 1400);

  final List<MacTouchRipple> _ripples = [];
  Offset? _holdOrigin;
  DateTime? _holdStartedAt;
  bool _holdArmed = false;
  Offset? _dragPosition;
  Offset? _precisionFingerPosition;
  bool _reticleVisible = false;
  bool _reticleSticky = false;
  final _leftHolders = <MacLeftHolder>{};
  final _leftInput = MacInputQueue();
  _HeldCursorMove? _pendingMove;
  _LeftPress? _leftPress;
  final _releasing = <_LeftPress, MacLeftHolder>{};

  Timer? _reticleFadeTimer;

  List<MacTouchRipple> get ripples => List.unmodifiable(_ripples);
  Offset? get holdOrigin => _holdOrigin;
  DateTime? get holdStartedAt => _holdStartedAt;
  bool get holdArmed => _holdArmed;
  Offset? get dragPosition => _dragPosition;
  Offset? get precisionFingerPosition => _precisionFingerPosition;
  bool get reticleVisible => _reticleVisible;
  bool get virtualLeftButtonHeld =>
      _leftHolders.contains(MacLeftHolder.virtualLeft);
  bool get canvasDragHeld => _leftHolders.contains(MacLeftHolder.canvasDrag);
  bool get leftButtonHeld => _leftHolders.isNotEmpty;
  bool get hasPendingLeftInput => _leftInput.isBusy;

  bool acquireLeftHold(MacLeftHolder holder, MacGestureActionSink? sink,
      {Offset? dragOrigin}) {
    if (!_leftHolders.add(holder)) return false;
    final first = _leftHolders.length == 1;
    final press = _leftPress ??= _LeftPress(sink);
    final canvasEpoch = holder == MacLeftHolder.canvasDrag
        ? ++press.activeCanvasDragEpoch
        : null;
    void onCanvasOriginFailed() {
      if (canvasEpoch != null) _onCanvasOriginFailed(press, canvasEpoch);
    }

    if (holder == MacLeftHolder.virtualLeft) {
      press.virtualLeftHeld = true;
      if (sink != null) press.virtualSink = sink;
    }
    if (first) {
      if (sink == null) {
        // The compatibility setter represents an already pressed external button.
        press.downSent = true;
        press._heldFor.start();
        press.downReady.complete();
      } else {
        unawaited(queueLeftInput(() => press.sendDown(
              dragOrigin,
              canvasEpoch: canvasEpoch,
              onCanvasOriginFailed: onCanvasOriginFailed,
            )));
      }
    } else if (canvasEpoch != null && dragOrigin != null && sink != null) {
      unawaited(queueLeftInput(() => press.positionCanvasOrigin(
            sink, dragOrigin, canvasEpoch,
            onCanvasOriginFailed: onCanvasOriginFailed,
          )));
    }
    notifyListeners();
    return first;
  }

  void _onCanvasOriginFailed(_LeftPress press, int canvasEpoch) {
    final active = identical(_leftPress, press) &&
        press.activeCanvasDragEpoch == canvasEpoch;
    if (active) {
      if (!_leftHolders.remove(MacLeftHolder.canvasDrag) &&
          press._pendingVirtualClicks.isEmpty) return;
      if (_pendingMove?.belongsTo(press, canvasEpoch) == true) _pendingMove = null;
    }
    final clicks = List<Duration>.of(press._pendingVirtualClicks);
    press._pendingVirtualClicks.clear();
    if (clicks.isNotEmpty) {
      final stillHeld = active && press.virtualLeftHeld;
      final sink = press.virtualSink ?? press.sink;
      press._deliverFailedOriginClick = true;
      press.minHoldDuration = clicks.first;
      press.virtualLeftHeld = false;
      // A detached press already has a release queued behind its down.
      if (active) _queueLeftRelease(press, MacLeftHolder.virtualLeft);
      for (final pulse in clicks.skip(1)) {
        final extra = _LeftPress(sink)..minHoldDuration = pulse;
        unawaited(queueLeftInput(() => extra.sendDown(null, deferDispatch: false)));
        _queueLeftRelease(extra, MacLeftHolder.virtualLeft);
      }
      if (stillHeld) {
        final live = _LeftPress(sink)
          ..virtualLeftHeld = true
          ..virtualSink = press.virtualSink;
        _leftPress = live;
        unawaited(queueLeftInput(() => live.sendDown(null, deferDispatch: false)));
      } else if (active) {
        _leftPress = null;
      }
    } else if (active && _leftHolders.isEmpty) {
      _leftPress = null;
      if (press.downSent) _queueLeftRelease(press, MacLeftHolder.virtualLeft);
    }
    if (active) notifyListeners();
  }

  bool releaseLeftHold(
    MacLeftHolder holder,
    MacGestureActionSink? sink, {
    Duration minHoldDuration = Duration.zero,
    bool cancelUnstarted = false,
  }) =>
      _releaseLeftHold(holder, sink,
          minHoldDuration: minHoldDuration, cancelUnstarted: cancelUnstarted);

  bool cancelLeftHold(MacLeftHolder holder, [MacGestureActionSink? sink]) =>
      _releaseLeftHold(holder, sink, teardown: true);

  void forceReleaseLeftHold(MacLeftHolder holder, [MacGestureActionSink? sink]) {
    // A lift can already have queued this owner's up when disposal begins.
    for (final entry in _releasing.entries) {
      if (entry.value == holder && !entry.key.cancelPress) {
        unawaited(entry.key.releaseOnTeardown());
      }
    }
    _releaseLeftHold(holder, sink, teardown: true);
  }

  bool _releaseLeftHold(
    MacLeftHolder holder,
    MacGestureActionSink? sink, {
    bool teardown = false,
    Duration minHoldDuration = Duration.zero,
    bool cancelUnstarted = false,
  }) {
    if (!_leftHolders.remove(holder)) return false;
    final press = _leftPress!;
    if (holder == MacLeftHolder.virtualLeft) {
      press.virtualLeftHeld = false;
    } else {
      final epoch = press.activeCanvasDragEpoch;
      if (teardown ||
          (cancelUnstarted && !press._startedCanvasEpochs.contains(epoch))) {
        press._canceledCanvasEpochs.add(epoch);
        if (_pendingMove?.belongsTo(press, epoch) == true) _pendingMove = null;
      }
    }
    if (!teardown && !cancelUnstarted) {
      press.hasCommittedHold = true;
      if (holder == MacLeftHolder.virtualLeft && !press.downSent) {
        press._pendingVirtualClicks.add(minHoldDuration);
      }
    }
    if (minHoldDuration > press.minHoldDuration) {
      press.minHoldDuration = minHoldDuration;
    }
    final last = _leftHolders.isEmpty;
    if (last) {
      if (cancelUnstarted && !press.downSent && !press.requiresPress) {
        press.cancelPress = true;
      }
      _leftPress = null;
      press.sink ??= sink;
      _queueLeftRelease(press, holder, teardown: teardown);
    }
    notifyListeners();
    return last;
  }

  void _queueLeftRelease(_LeftPress press, MacLeftHolder holder,
      {bool teardown = false}) {
    _releasing[press] = holder;
    if (teardown) {
      unawaited(press.releaseOnTeardown());
    } else {
      unawaited(press.movingSink?.flushCursorMoves());
    }
    unawaited(queueLeftInput(() async {
      try {
        await press.release();
      } finally {
        _releasing.remove(press);
      }
    }));
  }

  Future<T> queueLeftInput<T>(FutureOr<T> Function() send) {
    _pendingMove = null;
    return _leftInput.run(send);
  }

  void moveHeldCursor(MacGestureActionSink sink, Offset delta) =>
      _queueCursorMove(sink, delta, absolute: false);

  void moveHeldCursorToLocal(MacGestureActionSink sink, Offset position) {
    if (canvasDragHeld) _queueCursorMove(sink, position, absolute: true);
  }

  void _queueCursorMove(MacGestureActionSink sink, Offset offset,
      {required bool absolute}) {
    final press = _leftPress;
    final canvasEpoch = canvasDragHeld ? press?.activeCanvasDragEpoch : null;
    final pending = _pendingMove;
    if (pending != null &&
        identical(pending.sink, sink) &&
        pending.belongsTo(press, canvasEpoch) &&
        pending.absolute == absolute) {
      pending.offset = absolute ? offset : pending.offset + offset;
      return;
    }
    final move = _HeldCursorMove(sink, offset, absolute, press, canvasEpoch);
    _pendingMove = move;
    unawaited(_leftInput.run<void>(() async {
      if (identical(_pendingMove, move)) _pendingMove = null;
      if (press != null && !press.beginMove(canvasEpoch)) return;
      if (absolute) {
        if (press?.downSent != true) return;
        await sink.moveCursorToLocal(move.offset);
        return;
      }
      final frameSink = sink is FfiMacGestureActionSink ? sink : null;
      press?.movingSink = frameSink;
      try {
        final moved = sink.moveCursorByDelta(move.offset, isTouchMode: false);
        if (!identical(press, _leftPress) || press == null) {
          unawaited(frameSink?.flushCursorMoves());
        }
        await moved;
      } finally {
        press?.movingSink = null;
      }
    }));
  }

  void setVirtualLeftButtonHeld(bool held) {
    if (held) {
      acquireLeftHold(MacLeftHolder.virtualLeft, null);
    } else {
      releaseLeftHold(MacLeftHolder.virtualLeft, null);
    }
  }

  bool get needsContinuousAnimation =>
      _ripples.isNotEmpty || _holdOrigin != null;

  void emitRipple(Offset position, {MacTouchRippleKind kind = MacTouchRippleKind.leftTap}) {
    final now = DateTime.now();
    _ripples.removeWhere((r) => now.difference(r.createdAt) > kRippleDuration);
    _ripples.add(MacTouchRipple(position: position, kind: kind, createdAt: now));
    notifyListeners();
  }

  void beginHold(Offset position) {
    _holdOrigin = position;
    _holdStartedAt = DateTime.now();
    _holdArmed = false;
    notifyListeners();
  }

  void markHoldArmed() {
    if (_holdOrigin == null) return;
    _holdArmed = true;
    notifyListeners();
  }

  void clearHold() {
    if (_holdOrigin == null && !_holdArmed) return;
    _holdOrigin = null;
    _holdStartedAt = null;
    _holdArmed = false;
    notifyListeners();
  }

  void updateDrag(Offset? position) {
    if (_dragPosition == position) return;
    _dragPosition = position;
    notifyListeners();
  }

  void updatePrecisionFinger(Offset? position) {
    if (_precisionFingerPosition == position) return;
    _precisionFingerPosition = position;
    notifyListeners();
  }

  /// Shows the iPadOS-style dot reticle. If [sticky] is false, it auto-fades
  /// after [kReticleIdleFadeDelay] of inactivity.
  void showReticle({bool sticky = false}) {
    _reticleFadeTimer?.cancel();
    _reticleSticky = sticky;
    if (!_reticleVisible) {
      _reticleVisible = true;
      notifyListeners();
    }
    if (!sticky) {
      _reticleFadeTimer = Timer(kReticleIdleFadeDelay, () {
        if (!_reticleSticky && _reticleVisible) {
          _reticleVisible = false;
          notifyListeners();
        }
      });
    }
  }

  void hideReticle({Duration delay = Duration.zero}) {
    _reticleFadeTimer?.cancel();
    _reticleSticky = false;
    if (delay == Duration.zero) {
      if (_reticleVisible) {
        _reticleVisible = false;
        notifyListeners();
      }
      return;
    }
    _reticleFadeTimer = Timer(delay, () {
      if (!_reticleSticky && _reticleVisible) {
        _reticleVisible = false;
        notifyListeners();
      }
    });
  }

  bool pruneExpiredRipples(DateTime now) {
    final before = _ripples.length;
    _ripples.removeWhere((r) => now.difference(r.createdAt) > kRippleDuration);
    return _ripples.length != before;
  }

  void resetAll() {
    _reticleFadeTimer?.cancel();
    _ripples.clear();
    _holdOrigin = null;
    _holdStartedAt = null;
    _holdArmed = false;
    _dragPosition = null;
    _precisionFingerPosition = null;
    _reticleVisible = false;
    _reticleSticky = false;
    // The canvas resets these visuals on disposal. Its sibling overlay can
    // still own a real press and will release it on pointer up or disposal.
    if (_leftPress?.sink == null) {
      _leftHolders.remove(MacLeftHolder.virtualLeft);
      _leftPress?.virtualLeftHeld = false;
      if (_leftHolders.isEmpty) _leftPress = null;
    }
    notifyListeners();
  }
}

/// Pure helper computing the local canvas position of the remote cursor.
Offset computeRemoteCursorScreenPos({
  required double cursorX,
  required double cursorY,
  required double canvasX,
  required double canvasY,
  required double canvasScale,
  required double adjustY,
}) {
  return Offset(
    cursorX * canvasScale + canvasX,
    cursorY * canvasScale + canvasY + adjustY,
  );
}

/// Pure helper computing the upward-offset precision anchor so the user's finger
/// never obscures tiny macOS window buttons or text characters.
Offset computePrecisionOffsetOrigin(
  Offset fingerDownPos, {
  double upwardOffset = 36.0,
}) {
  final y = math.max(4.0, fingerDownPos.dy - upwardOffset);
  return Offset(fingerDownPos.dx, y);
}

/// Non-interactive overlay rendering mobile-native touch ripples, hold rings,
/// drag halos, and the on-demand iPadOS-style frosted dot reticle.
class MacTouchVisualOverlay extends StatefulWidget {
  final FFI ffi;
  final MacTouchFeedbackBus? bus;
  final MacGestureConfigStore? configStore;

  const MacTouchVisualOverlay({
    super.key,
    required this.ffi,
    this.bus,
    this.configStore,
  });

  @override
  State<MacTouchVisualOverlay> createState() => _MacTouchVisualOverlayState();
}

class _MacTouchVisualOverlayState extends State<MacTouchVisualOverlay>
    with SingleTickerProviderStateMixin {
  static const Duration _kHoldRingDelay = Duration(milliseconds: 110);

  late final AnimationController _ticker;
  Timer? _holdRevealTimer;

  MacTouchFeedbackBus get _bus => widget.bus ?? MacTouchFeedbackBus.instance;
  MacGestureConfigStore get _store =>
      widget.configStore ?? MacGestureConfigStore.instance;

  @override
  void initState() {
    super.initState();
    _ticker = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 1),
    )..addListener(_onTick);
    _bus.addListener(_onBusChanged);
    _store.addListener(_onStateChanged);
    widget.ffi.cursorModel.addListener(_onCursorOrCanvasChanged);
    widget.ffi.canvasModel.addListener(_onCursorOrCanvasChanged);
  }

  void _syncTickerState() {
    final hasRipples = _bus.ripples.isNotEmpty;
    final hasPendingHold = _bus.holdOrigin != null && !_bus.holdArmed;
    if (hasRipples) {
      _holdRevealTimer?.cancel();
      _holdRevealTimer = null;
      if (!_ticker.isAnimating) {
        _ticker.repeat();
      }
      return;
    }
    if (hasPendingHold) {
      final started = _bus.holdStartedAt;
      final elapsed = started == null
          ? Duration.zero
          : DateTime.now().difference(started);
      if (elapsed >= _kHoldRingDelay) {
        _holdRevealTimer?.cancel();
        _holdRevealTimer = null;
        if (!_ticker.isAnimating) {
          _ticker.repeat();
        }
      } else {
        // Skip 60/120Hz ticking during the first 110ms so normal quick taps
        // and drags never trigger continuous overlay rebuilds.
        _holdRevealTimer ??= Timer(_kHoldRingDelay - elapsed, () {
          _holdRevealTimer = null;
          if (!mounted) return;
          if (_bus.holdOrigin != null && !_bus.holdArmed) {
            if (!_ticker.isAnimating) {
              _ticker.repeat();
            }
            setState(() {});
          }
        });
      }
      return;
    }
    _holdRevealTimer?.cancel();
    _holdRevealTimer = null;
    if (_ticker.isAnimating) {
      _ticker.stop();
    }
  }

  void _onBusChanged() {
    _syncTickerState();
    if (mounted) setState(() {});
  }

  void _onTick() {
    _bus.pruneExpiredRipples(DateTime.now());
    _syncTickerState();
    if (mounted) setState(() {});
  }

  void _onStateChanged() {
    if (mounted) setState(() {});
  }

  void _onCursorOrCanvasChanged() {
    if (!mounted) return;
    if (!_bus.reticleVisible && _bus.precisionFingerPosition == null) {
      return;
    }
    setState(() {});
  }

  @override
  void dispose() {
    _holdRevealTimer?.cancel();
    _bus.removeListener(_onBusChanged);
    _store.removeListener(_onStateChanged);
    widget.ffi.cursorModel.removeListener(_onCursorOrCanvasChanged);
    widget.ffi.canvasModel.removeListener(_onCursorOrCanvasChanged);
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cfg = _store.config;
    final showReticle = _bus.reticleVisible &&
        cfg.cursorVisibility == MacCursorVisibilityMode.smartAuto;
    final cursorModel = widget.ffi.cursorModel;
    final canvasModel = widget.ffi.canvasModel;
    final cursorPos = computeRemoteCursorScreenPos(
      cursorX: cursorModel.x,
      cursorY: cursorModel.y,
      canvasX: canvasModel.x,
      canvasY: canvasModel.y,
      canvasScale: canvasModel.scale,
      adjustY: canvasModel.getAdjustY(),
    );

    return IgnorePointer(
      child: Stack(
        fit: StackFit.expand,
        children: [
          CustomPaint(
            painter: _MacTouchFeedbackPainter(
              ripples: _bus.ripples,
              holdOrigin: _bus.holdOrigin,
              holdStartedAt: _bus.holdStartedAt,
              holdArmed: _bus.holdArmed,
              dragPosition: _bus.dragPosition,
              precisionFingerPosition:
                  showReticle ? _bus.precisionFingerPosition : null,
              reticlePosition: showReticle ? cursorPos : null,
              now: DateTime.now(),
            ),
          ),
          AnimatedOpacity(
            opacity: showReticle ? 1.0 : 0.0,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            child: CustomPaint(
              painter: _IpadReticlePainter(position: cursorPos),
            ),
          ),
        ],
      ),
    );
  }
}

class _MacTouchFeedbackPainter extends CustomPainter {
  final List<MacTouchRipple> ripples;
  final Offset? holdOrigin;
  final DateTime? holdStartedAt;
  final bool holdArmed;
  final Offset? dragPosition;
  final Offset? precisionFingerPosition;
  final Offset? reticlePosition;
  final DateTime now;

  static const int _holdDelayShowMs = 110;
  static const int _holdTotalMs = 420;

  _MacTouchFeedbackPainter({
    required this.ripples,
    required this.holdOrigin,
    required this.holdStartedAt,
    required this.holdArmed,
    required this.dragPosition,
    required this.precisionFingerPosition,
    required this.reticlePosition,
    required this.now,
  });

  @override
  void paint(Canvas canvas, Size size) {
    // 1. Short touch ripples (left tap = soft white, right tap = sky-blue double ring).
    for (final r in ripples) {
      final elapsedMs = now.difference(r.createdAt).inMilliseconds;
      final t = (elapsedMs / MacTouchFeedbackBus.kRippleDuration.inMilliseconds)
          .clamp(0.0, 1.0);
      final eased = Curves.easeOutCubic.transform(t);
      final alpha = (1.0 - eased) * 0.58;
      if (alpha <= 0.01) continue;

      if (r.kind == MacTouchRippleKind.leftTap) {
        final radius = 6.0 + 18.0 * eased;
        final stroke = Paint()
          ..color = Colors.white.withOpacity(alpha)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0 * (1.0 - 0.5 * eased);
        final fill = Paint()
          ..color = Colors.white.withOpacity(alpha * 0.28)
          ..style = PaintingStyle.fill;
        canvas.drawCircle(r.position, radius, fill);
        canvas.drawCircle(r.position, radius, stroke);
      } else {
        final radius = 8.0 + 22.0 * eased;
        final stroke = Paint()
          ..color = Colors.lightBlueAccent.withOpacity(alpha)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2;
        canvas.drawCircle(r.position, radius, stroke);
        canvas.drawCircle(
          r.position,
          radius * 0.62,
          Paint()
            ..color = Colors.white.withOpacity(alpha * 0.7)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.4,
        );
      }
    }

    // 2. Touch-and-hold charging ring (Chrome RD inspired).
    if (holdOrigin != null && holdStartedAt != null) {
      final elapsedMs = now.difference(holdStartedAt!).inMilliseconds;
      if (holdArmed || elapsedMs >= _holdDelayShowMs) {
        final progress = holdArmed
            ? 1.0
            : ((elapsedMs - _holdDelayShowMs) /
                    (_holdTotalMs - _holdDelayShowMs))
                .clamp(0.0, 1.0);
        final rect = Rect.fromCircle(center: holdOrigin!, radius: 22.0);
        canvas.drawCircle(
          holdOrigin!,
          22.0,
          Paint()
            ..color = Colors.white.withOpacity(0.18)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.2,
        );
        canvas.drawArc(
          rect,
          -math.pi / 2,
          math.pi * 2 * progress,
          false,
          Paint()
            ..color = holdArmed
                ? Colors.lightBlueAccent.withOpacity(0.92)
                : Colors.white.withOpacity(0.8)
            ..style = PaintingStyle.stroke
            ..strokeCap = StrokeCap.round
            ..strokeWidth = holdArmed ? 3.0 : 2.4,
        );
      }
    }

    // 3. Dragging halo during tap-and-drag.
    if (dragPosition != null) {
      canvas.drawCircle(
        dragPosition!,
        18.0,
        Paint()
          ..color = Colors.lightBlueAccent.withOpacity(0.18)
          ..style = PaintingStyle.fill,
      );
      canvas.drawCircle(
        dragPosition!,
        18.0,
        Paint()
          ..color = Colors.lightBlueAccent.withOpacity(0.75)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.8,
      );
    }

    // 4. Subtle guide tether connecting finger to offset precision reticle.
    if (precisionFingerPosition != null && reticlePosition != null) {
      canvas.drawLine(
        precisionFingerPosition!,
        reticlePosition!,
        Paint()
          ..color = Colors.white.withOpacity(0.32)
          ..strokeWidth = 1.2,
      );
      canvas.drawCircle(
        precisionFingerPosition!,
        5.0,
        Paint()
          ..color = Colors.white.withOpacity(0.35)
          ..style = PaintingStyle.fill,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _MacTouchFeedbackPainter oldDelegate) {
    if (ripples.isNotEmpty || oldDelegate.ripples.isNotEmpty) {
      return true;
    }
    if (holdOrigin != null && !holdArmed) {
      return true;
    }
    return oldDelegate.holdOrigin != holdOrigin ||
        oldDelegate.holdArmed != holdArmed ||
        oldDelegate.dragPosition != dragPosition ||
        oldDelegate.precisionFingerPosition != precisionFingerPosition ||
        oldDelegate.reticlePosition != reticlePosition;
  }
}

class _IpadReticlePainter extends CustomPainter {
  final Offset position;

  const _IpadReticlePainter({required this.position});

  @override
  void paint(Canvas canvas, Size size) {
    // Soft outer shadow for contrast on bright macOS windows.
    canvas.drawCircle(
      position,
      10.5,
      Paint()
        ..color = Colors.black.withOpacity(0.28)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3.0),
    );
    // Frosted translucent circular touch pointer (iPadOS aesthetic).
    canvas.drawCircle(
      position,
      9.0,
      Paint()
        ..color = Colors.white.withOpacity(0.42)
        ..style = PaintingStyle.fill,
    );
    canvas.drawCircle(
      position,
      9.0,
      Paint()
        ..color = Colors.white.withOpacity(0.88)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6,
    );
    // Crisp center dot so tiny macOS traffic-light buttons are effortless to target.
    canvas.drawCircle(
      position,
      2.2,
      Paint()
        ..color = Colors.lightBlueAccent.withOpacity(0.95)
        ..style = PaintingStyle.fill,
    );
  }

  @override
  bool shouldRepaint(covariant _IpadReticlePainter oldDelegate) =>
      oldDelegate.position != position;
}
