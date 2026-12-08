import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/models/input_model.dart';

enum MacGesturePhase {
  idle,
  singlePending,
  longPressArmed,
  precisionCursor,
  dragging,
  panningCanvas,
  scrolling,
  cursorMoving,
  twoFingerUndecided,
  twoFingerCanvas,
  twoFingerPan,
  twoFingerScroll,
  twoFingerRemoteZoom,
  threeFingerTracking,
  settled,
}

enum _ScrollAxisLock {
  none,
  horizontal,
  vertical,
  free,
}

class _ActivePointer {
  final int pointer;
  final Offset downPosition;
  Offset position;
  final Duration downTimestamp;
  final VelocityTracker velocityTracker;

  _ActivePointer({
    required this.pointer,
    required this.downPosition,
    required this.downTimestamp,
    required PointerDeviceKind kind,
  })  : position = downPosition,
        velocityTracker = VelocityTracker.withKind(kind);
}

class _PrecisionMotion {
  bool canceled = false;
  bool committed = false;
  // The bus uses callback identity to coalesce deltas from this gesture.
  late final bool Function() isCanceled;

  _PrecisionMotion(MacTouchGestureController controller) {
    isCanceled = () => canceled || (!committed && controller._disposed);
  }
}

/// Zero-latency multi-touch gesture engine tuned for controlling macOS from Android phones.
///
/// Key properties:
/// - Eliminates the legacy 200ms debounce timer in [CustomTouchGestureRecognizer].
/// - Feeds macOS pixel-level bidirectional trackpad scrolling (`type: 'trackpad'`) with inertial fling.
/// - Separates single-finger scroll, tap-and-drag, long-press right-click, and long-press precision cursor.
/// - Prevents accidental single-finger taps/drags when lifting multi-finger gestures asynchronously.
class MacTouchGestureController {
  // Matches Android's natural thumb tap tolerance so tiny finger-pad jitter
  // on tap doesn't accidentally trigger scrolling and drop the click.
  static const double kTouchSlop = 16.0;
  static const double kPrecisionMoveSlop = 12.0;
  static const double kTwoFingerTapSlop = 14.0;
  static const double kDoubleTapDistanceSlop = 36.0;
  static const Duration kTapDragWindow = Duration(milliseconds: 280);
  static const Duration kLongPressTimeout = Duration(milliseconds: 420);
  static const Duration kTwoFingerTapMaxDuration = Duration(milliseconds: 280);
  static const Duration kDefaultClickPulse = Duration(milliseconds: 25);
  static const double kThreeFingerTriggerDistance = 48.0;
  static const double kRemoteZoomStepRatio = 0.14;
  static const double kAxisLockRatio = 2.0;
  static const double kScrollAxisLockDistance = 14.0;
  static const double kScrollAxisLockCommitRatio = 1.5;
  static const double kMinFlingSpeedPxPerSec = 140.0;
  static const double kFlingDecayPerFrame = 0.94;
  static const double kFlingStopThresholdPx = 0.45;
  static const Duration kFlingFrameDuration = Duration(milliseconds: 16);

  final MacGestureActionSink sink;
  final MacGestureConfig Function() configProvider;
  final String Function()? peerPlatformProvider;
  final MacTouchFeedbackBus? feedback;
  final Duration clickPulseDuration;

  MacShortcutDispatcher get shortcuts =>
      MacShortcutDispatcher(sink, peerPlatform: _peerPlatform);

  String get _peerPlatform =>
      peerPlatformProvider?.call() ?? kPeerPlatformMacOS;

  final Map<int, _ActivePointer> _pointers = {};
  MacGesturePhase _phase = MacGesturePhase.idle;
  int _maxPointersInGesture = 0;
  bool _leftButtonHeld = false;
  bool _isSecondTapCandidate = false;
  bool _gestureBlocked = false;

  late final _leftHold = feedback ?? MacTouchFeedbackBus();
  MacGesturePreset? _activeGesturePreset;
  _PrecisionMotion? _precisionMotion;
  bool _disposed = false;
  bool _suppressTwoFingerTap = false;

  Timer? _longPressTimer;
  Offset? _longPressArmedPos;
  Duration? _lastSingleTapUpTs;
  Offset? _lastSingleTapUpPos;

  // Scroll fractional remainder, axis lock & inertial fling state.
  double _scrollRemX = 0.0;
  double _scrollRemY = 0.0;
  _ScrollAxisLock _scrollAxisLock = _ScrollAxisLock.none;
  double _scrollAccumX = 0.0;
  double _scrollAccumY = 0.0;
  Timer? _flingTimer;
  double _flingStepX = 0.0;
  double _flingStepY = 0.0;

  // Two-finger tracking state.
  Duration _twoFingerDownTs = Duration.zero;
  Offset _twoFingerInitialFocal = Offset.zero;
  Offset _twoFingerLastFocal = Offset.zero;
  double _twoFingerInitialSpan = 0.0;
  double _twoFingerLastSpan = 0.0;
  double _remoteZoomAccum = 0.0;
  final Map<int, Offset> _twoFingerStartPos = {};
  VelocityTracker? _twoFingerFocalVelocity;

  // Three-finger tracking state.
  Offset _threeFingerInitialFocal = Offset.zero;
  bool _threeFingerTriggered = false;

  MacTouchGestureController({
    required this.sink,
    required this.configProvider,
    this.peerPlatformProvider,
    this.feedback,
    this.clickPulseDuration = kDefaultClickPulse,
  });

  MacGesturePhase get phase => _phase;
  bool get isFlingActive => _flingTimer != null;
  bool get isLeftButtonHeld => _leftButtonHeld;

  MacGestureConfig get _config => configProvider();
  MacGesturePreset get _effectivePreset =>
      _activeGesturePreset ?? _config.preset;

  void handlePointerDown(PointerDownEvent event) {
    if (!kTouchBasedDeviceKinds.contains(event.kind)) return;

    // Native mobile feel: any touch immediately halts inertial scrolling.
    stopFling();

    final track = _ActivePointer(
      pointer: event.pointer,
      downPosition: event.localPosition,
      downTimestamp: event.timeStamp,
      kind: event.kind,
    );
    track.velocityTracker.addPosition(event.timeStamp, event.localPosition);
    _pointers[event.pointer] = track;

    final count = _pointers.length;
    if (count > _maxPointersInGesture) {
      _maxPointersInGesture = count;
    }

    if (count == 1) {
      _onFirstFingerDown(event);
    } else if (count == 2) {
      _onSecondFingerDown(event);
    } else if (count >= 3) {
      _onThirdFingerDown(event);
    }
  }

  void handlePointerMove(PointerMoveEvent event) {
    if (!kTouchBasedDeviceKinds.contains(event.kind)) return;
    final track = _pointers[event.pointer];
    if (track == null || _gestureBlocked) return;

    final delta = event.localPosition - track.position;
    track.position = event.localPosition;
    track.velocityTracker.addPosition(event.timeStamp, event.localPosition);

    final count = _pointers.length;
    if (count == 1 && _maxPointersInGesture == 1) {
      _onSingleFingerMove(track, delta);
    } else if (count == 2 && _maxPointersInGesture == 2) {
      _onTwoFingerMove(event.timeStamp);
    } else if (count >= 3) {
      _onThreeFingerMove();
    }
  }

  void handlePointerUp(PointerUpEvent event) {
    if (!kTouchBasedDeviceKinds.contains(event.kind)) return;
    final track = _pointers.remove(event.pointer);
    if (track == null) return;

    final remaining = _pointers.length;
    if (!_gestureBlocked) {
      if (_maxPointersInGesture == 1 && remaining == 0) {
        _onSingleFingerUp(track, event);
      } else if (_maxPointersInGesture == 2 && remaining == 0) {
        _onTwoFingerAllUp(event.timeStamp);
      } else if (_maxPointersInGesture == 2 &&
          remaining == 1 &&
          _phase == MacGesturePhase.twoFingerScroll) {
        // Trigger fling as soon as two-finger scroll releases one finger.
        _startFlingFromTracker(_twoFingerFocalVelocity);
        _phase = MacGesturePhase.settled;
      }
    }

    if (remaining == 0) {
      _resetGestureCycle();
    }
  }

  void handlePointerCancel(PointerCancelEvent event) {
    if (!kTouchBasedDeviceKinds.contains(event.kind)) return;
    if (_pointers.remove(event.pointer) != null) {
      _precisionMotion?.canceled = true;
    }
    _cancelLongPressTimer();
    _releaseLeftButtonIfHeld(interrupted: true);
    if (_pointers.isEmpty) {
      sink.showStatusHint(null);
      _resetGestureCycle();
    }
  }

  void stopFling() {
    _flingTimer?.cancel();
    _flingTimer = null;
    _flingStepX = 0.0;
    _flingStepY = 0.0;
  }

  void dispose() {
    _disposed = true;
    _precisionMotion = null;
    stopFling();
    _cancelLongPressTimer();
    _leftButtonHeld = false;
    _leftHold.forceReleaseLeftHold(MacLeftHolder.canvasDrag, sink);
    _pointers.clear();
  }

  // --- Single-finger handling ---

  void _onFirstFingerDown(PointerDownEvent event) {
    _activeGesturePreset = _config.preset;
    _gestureBlocked = sink.isBlocked(event.localPosition);
    if (_gestureBlocked) {
      _phase = MacGesturePhase.settled;
      return;
    }

    if (feedback?.virtualLeftButtonHeld == true) {
      _phase = MacGesturePhase.cursorMoving;
      feedback?.showReticle(sticky: true);
      return;
    }

    _phase = MacGesturePhase.singlePending;
    _isSecondTapCandidate = _lastSingleTapUpTs != null &&
        _lastSingleTapUpPos != null &&
        (event.timeStamp - _lastSingleTapUpTs!) <= kTapDragWindow &&
        (event.localPosition - _lastSingleTapUpPos!).distance <=
            kDoubleTapDistanceSlop;

    if (!_isSecondTapCandidate) {
      feedback?.beginHold(event.localPosition);
      _startLongPressTimer();
    }

    // Pre-hover on finger down in direct-touch mode so macOS/Electron apps
    // finish processing mouseMoved/mouseEntered before the click arrives on lift.
    if (_effectivePreset == MacGesturePreset.directTouchScroll &&
        sink.isInRemoteRect(event.localPosition)) {
      unawaited(_moveDirectCursor(event.localPosition));
    }
  }

  void _startLongPressTimer() {
    _cancelLongPressTimer();
    _longPressTimer = Timer(kLongPressTimeout, () {
      if (_phase != MacGesturePhase.singlePending ||
          _pointers.length != 1 ||
          _maxPointersInGesture != 1) {
        return;
      }
      final armedPos = _pointers.values.first.position;
      _longPressArmedPos = armedPos;
      _phase = MacGesturePhase.longPressArmed;
      feedback?.markHoldArmed();
      sink.triggerHaptic(MacHapticType.medium);
      final isDirect = _effectivePreset == MacGesturePreset.directTouchScroll;
      sink.showStatusHint(
        isDirect ? '松手右键 · 移动微调光标' : '松手右键 · 拖动左键框选',
        transient: false,
      );
      if (isDirect && sink.isInRemoteRect(armedPos)) {
        unawaited(_moveDirectCursor(armedPos));
      }
    });
  }

  void _onSingleFingerMove(_ActivePointer track, Offset delta) {
    final totalDistance = (track.position - track.downPosition).distance;

    if (_phase == MacGesturePhase.singlePending) {
      if (totalDistance < kTouchSlop) return;
      _cancelLongPressTimer();
      feedback?.clearHold();

      if (_isSecondTapCandidate) {
        _beginTapAndDrag(track);
        return;
      }

      if (_effectivePreset == MacGesturePreset.directTouchScroll) {
        if (_config.directTouchLayout ==
            DirectTouchScrollLayout.singleFingerScrollTwoFingerPan) {
          _phase = MacGesturePhase.scrolling;
          _resetScrollAxisState();
          _emitTrackpadScroll(track.position - track.downPosition);
        } else if (sink.isCanvasLocked) {
          _phase = MacGesturePhase.settled;
        } else {
          _phase = MacGesturePhase.panningCanvas;
          sink.panCanvas(delta);
        }
      } else {
        _phase = MacGesturePhase.cursorMoving;
        feedback?.showReticle(sticky: false);
        _moveCursorAccelerated(
          track.position - track.downPosition,
          track.velocityTracker.getVelocity().pixelsPerSecond.distance,
        );
      }
      return;
    }

    switch (_phase) {
      case MacGesturePhase.panningCanvas:
        if (!sink.isCanvasLocked) {
          sink.panCanvas(delta);
        }
        break;
      case MacGesturePhase.longPressArmed:
        final armedOrigin = _longPressArmedPos ?? track.downPosition;
        final armedDist = (track.position - armedOrigin).distance;
        if (armedDist >= kPrecisionMoveSlop) {
          if (_effectivePreset == MacGesturePreset.directTouchScroll) {
            _phase = MacGesturePhase.precisionCursor;
            final motion = _precisionMotion = _PrecisionMotion(this);
            feedback?.clearHold();
            feedback?.showReticle(sticky: true);
            feedback?.updatePrecisionFinger(track.position);
            sink.triggerHaptic(MacHapticType.selection);
            sink.showStatusHint(
              _config.precisionAutoClickOnRelease
                  ? '精准微调 · 松手点击'
                  : '精准微调光标',
              transient: false,
            );
            final offsetAnchor =
                computePrecisionOffsetOrigin(track.downPosition);
            final firstDelta = delta * _config.precisionCursorFactor;
            unawaited(_leftHold.queueLeftInput(() async {
              if (motion.isCanceled()) return;
              if (sink.isInRemoteRect(offsetAnchor)) {
                await sink.moveCursorToLocal(offsetAnchor);
              }
              if (motion.isCanceled()) return;
              await sink.moveCursorByDelta(firstDelta, isTouchMode: false);
            }));
          } else {
            _phase = MacGesturePhase.dragging;
            feedback?.clearHold();
            feedback?.updateDrag(track.position);
            feedback?.showReticle(sticky: false);
            sink.triggerHaptic(MacHapticType.light);
            sink.showStatusHint('拖拽中', transient: false);
            _acquireCanvasDrag();
            _moveCursorAccelerated(
              track.position - armedOrigin,
              track.velocityTracker.getVelocity().pixelsPerSecond.distance,
            );
          }
        }
        break;
      case MacGesturePhase.precisionCursor:
        feedback?.updatePrecisionFinger(track.position);
        _moveCursorPrecision(delta);
        break;
      case MacGesturePhase.dragging:
        feedback?.updateDrag(track.position);
        if (_effectivePreset == MacGesturePreset.directTouchScroll) {
          if (_leftHold.canvasDragHeld && sink.isInRemoteRect(track.position)) {
            _leftHold.moveHeldCursorToLocal(sink, track.position);
          }
        } else {
          feedback?.showReticle(sticky: false);
          _moveCursorAccelerated(
            delta,
            track.velocityTracker.getVelocity().pixelsPerSecond.distance,
          );
        }
        break;
      case MacGesturePhase.scrolling:
        _emitTrackpadScroll(delta);
        break;
      case MacGesturePhase.cursorMoving:
        feedback?.showReticle(sticky: false);
        _moveCursorAccelerated(
          delta,
          track.velocityTracker.getVelocity().pixelsPerSecond.distance,
        );
        break;
      default:
        break;
    }
  }

  void _beginTapAndDrag(_ActivePointer track) {
    _phase = MacGesturePhase.dragging;
    _isSecondTapCandidate = false;
    _lastSingleTapUpTs = null;
    _lastSingleTapUpPos = null;
    feedback?.updateDrag(track.position);
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('拖拽中', transient: false);

    if (_effectivePreset == MacGesturePreset.directTouchScroll) {
      if (!sink.isInRemoteRect(track.downPosition)) {
        _phase = MacGesturePhase.settled;
        return;
      }
      // A normal lift can arrive before the previous tap's native up completes.
      _acquireCanvasDrag(origin: track.downPosition);
      if (sink.isInRemoteRect(track.position)) {
        _leftHold.moveHeldCursorToLocal(sink, track.position);
      }
    } else {
      _acquireCanvasDrag();
      _moveCursorAccelerated(
        track.position - track.downPosition,
        track.velocityTracker.getVelocity().pixelsPerSecond.distance,
      );
    }
  }

  void _acquireCanvasDrag({Offset? origin}) {
    _leftButtonHeld = true;
    _leftHold.acquireLeftHold(MacLeftHolder.canvasDrag, sink,
        dragOrigin: origin);
  }

  Future<bool> _moveDirectCursor(Offset position) =>
      _leftHold.queueLeftInput(() => sink.moveCursorToLocal(position));

  void _onSingleFingerUp(_ActivePointer track, PointerUpEvent event) {
    _cancelLongPressTimer();
    feedback?.clearHold();
    feedback?.updateDrag(null);

    switch (_phase) {
      case MacGesturePhase.singlePending:
        final tapPos = event.localPosition;
        if (_effectivePreset == MacGesturePreset.directTouchScroll) {
          if (sink.isInRemoteRect(tapPos)) {
            _recordTapForPotentialDoubleTap(tapPos, event.timeStamp);
            feedback?.emitRipple(tapPos, kind: MacTouchRippleKind.leftTap);
            unawaited(_performDirectTap(tapPos, downPos: track.downPosition));
          }
        } else {
          _recordTapForPotentialDoubleTap(tapPos, event.timeStamp);
          feedback?.showReticle(sticky: false);
          unawaited(_performPulsedClick(MouseButtons.left));
        }
        break;
      case MacGesturePhase.longPressArmed:
        feedback?.emitRipple(
          event.localPosition,
          kind: MacTouchRippleKind.rightTap,
        );
        sink.showStatusHint('右键');
        if (_effectivePreset == MacGesturePreset.directTouchScroll) {
          unawaited(_performDirectRightTap());
        } else {
          unawaited(_performPulsedClick(MouseButtons.right));
        }
        break;
      case MacGesturePhase.precisionCursor:
        _precisionMotion?.committed = true;
        feedback?.updatePrecisionFinger(null);
        sink.showStatusHint(null);
        if (_config.precisionAutoClickOnRelease) {
          unawaited(_performPulsedClick(MouseButtons.left));
        }
        feedback?.hideReticle(delay: const Duration(milliseconds: 220));
        break;
      case MacGesturePhase.dragging:
        _releaseLeftButtonIfHeld();
        sink.showStatusHint(null);
        break;
      case MacGesturePhase.scrolling:
        _startFlingFromTracker(track.velocityTracker);
        break;
      default:
        break;
    }
  }

  void _recordTapForPotentialDoubleTap(Offset pos, Duration timeStamp) {
    if (_isSecondTapCandidate) {
      // Clear after second tap so a triple tap starts cleanly.
      _lastSingleTapUpTs = null;
      _lastSingleTapUpPos = null;
    } else {
      _lastSingleTapUpTs = timeStamp;
      _lastSingleTapUpPos = pos;
    }
  }

  Future<void> _performDirectTap(
    Offset localPosition, {
    required Offset downPos,
  }) async {
    final shouldClick = !_leftHold.leftButtonHeld;
    final needsMove = (localPosition - downPos).distance > 2.0;
    if (!needsMove && !shouldClick) return;
    await _leftHold.queueLeftInput(() async {
      if (needsMove) {
        if (!await sink.moveCursorToLocal(localPosition)) return;
        if (shouldClick && clickPulseDuration > Duration.zero) {
          await Future<void>.delayed(const Duration(milliseconds: 12));
        }
      }
      if (shouldClick) await _emitPulsedClick(MouseButtons.left);
    });
  }

  /// Holds the mouse button briefly so macOS WindowServer / Electron / Web apps
  /// reliably register the click instead of treating a 0ms down+up as focus-only.
  Future<void> _emitPulsedClick(MouseButtons button) async {
    await sink.mouseDown(button);
    if (clickPulseDuration > Duration.zero) {
      await Future<void>.delayed(clickPulseDuration);
    }
    await sink.mouseUp(button);
  }

  Future<void> _performPulsedClick(MouseButtons button) async {
    if (button == MouseButtons.left) {
      if (!_leftHold.leftButtonHeld) {
        await _leftHold.queueLeftInput(() => _emitPulsedClick(button));
      }
    } else {
      await _emitPulsedClick(button);
    }
  }

  // --- Two-finger handling ---

  void _onSecondFingerDown(PointerDownEvent event) {
    _suppressTwoFingerTap = _phase != MacGesturePhase.singlePending;
    _cancelLongPressTimer();
    _releaseLeftButtonIfHeld(interrupted: true);
    feedback?.clearHold();
    feedback?.updateDrag(null);
    feedback?.updatePrecisionFinger(null);
    if (_phase == MacGesturePhase.precisionCursor) {
      _precisionMotion?.canceled = true;
      _precisionMotion = null;
      feedback?.hideReticle();
    }
    if (_phase == MacGesturePhase.longPressArmed ||
        _phase == MacGesturePhase.precisionCursor ||
        _phase == MacGesturePhase.dragging) {
      sink.showStatusHint(null);
    }

    _phase = MacGesturePhase.twoFingerUndecided;
    _twoFingerDownTs = event.timeStamp;
    _twoFingerInitialFocal = _computeFocalPoint();
    _twoFingerLastFocal = _twoFingerInitialFocal;
    _twoFingerInitialSpan = _computeTwoFingerSpan();
    _twoFingerLastSpan = _twoFingerInitialSpan;
    _remoteZoomAccum = 0.0;
    _resetScrollAxisState();
    _twoFingerStartPos
      ..clear()
      ..addEntries(_pointers.entries.map((e) => MapEntry(e.key, e.value.position)));
    _twoFingerFocalVelocity = VelocityTracker.withKind(event.kind)
      ..addPosition(event.timeStamp, _twoFingerInitialFocal);
  }

  (Offset, Offset) _computeTwoFingerDisplacements() {
    if (_pointers.length < 2) return (Offset.zero, Offset.zero);
    final it = _pointers.values.iterator;
    it.moveNext();
    final p1 = it.current;
    it.moveNext();
    final p2 = it.current;
    final s1 = _twoFingerStartPos[p1.pointer] ?? p1.downPosition;
    final s2 = _twoFingerStartPos[p2.pointer] ?? p2.downPosition;
    return (p1.position - s1, p2.position - s2);
  }

  void _onTwoFingerMove(Duration timeStamp) {
    final focal = _computeFocalPoint();
    final span = _computeTwoFingerSpan();
    final focalDelta = focal - _twoFingerLastFocal;
    _twoFingerFocalVelocity?.addPosition(timeStamp, focal);

    if (_phase == MacGesturePhase.twoFingerUndecided) {
      final totalFocalDist = (focal - _twoFingerInitialFocal).distance;
      final (d1, d2) = _computeTwoFingerDisplacements();
      final intent = classifyTwoFingerIntent(
        d1: d1,
        d2: d2,
        initialSpan: _twoFingerInitialSpan,
        currentSpan: span,
        totalFocalDist: totalFocalDist,
      );

      if (intent == TwoFingerIntent.undecided) {
        return;
      }

      // One-shot intent lock shared by all modes:
      // - pinch: strictly in-place zoom (never pans or scrolls)
      // - parallelDrag: pure 2-finger pan in singleFingerScrollTwoFingerPan,
      //   or pure 2-finger inertial scroll in the other modes (never zooms).
      if (intent == TwoFingerIntent.pinch) {
        _phase = sink.isCanvasLocked
            ? MacGesturePhase.twoFingerRemoteZoom
            : MacGesturePhase.twoFingerCanvas;
      } else if (_effectivePreset == MacGesturePreset.directTouchScroll &&
          _config.directTouchLayout ==
              DirectTouchScrollLayout.singleFingerScrollTwoFingerPan) {
        _phase = sink.isCanvasLocked
            ? MacGesturePhase.settled
            : MacGesturePhase.twoFingerPan;
      } else {
        _phase = MacGesturePhase.twoFingerScroll;
      }
    }

    switch (_phase) {
      case MacGesturePhase.twoFingerCanvas:
        if (!sink.isCanvasLocked) {
          if (_twoFingerLastSpan > 1.0 && span > 1.0) {
            final factor = span / _twoFingerLastSpan;
            if ((factor - 1.0).abs() > 0.0005) {
              // Lock anchor to initial midpoint and never call panCanvas so
              // pinching zooms strictly in place without drifting the viewport.
              sink.scaleCanvas(factor, _twoFingerInitialFocal);
            }
          }
        }
        break;
      case MacGesturePhase.twoFingerPan:
        if (!sink.isCanvasLocked && focalDelta != Offset.zero) {
          sink.panCanvas(focalDelta);
        }
        break;
      case MacGesturePhase.twoFingerRemoteZoom:
        if (_twoFingerLastSpan > 1.0 && span > 1.0) {
          _remoteZoomAccum += (span / _twoFingerLastSpan) - 1.0;
          if (_remoteZoomAccum >= kRemoteZoomStepRatio) {
            _remoteZoomAccum = 0.0;
            unawaited(shortcuts.zoomIn());
          } else if (_remoteZoomAccum <= -kRemoteZoomStepRatio) {
            _remoteZoomAccum = 0.0;
            unawaited(shortcuts.zoomOut());
          }
        }
        break;
      case MacGesturePhase.twoFingerScroll:
        _emitTrackpadScroll(focalDelta);
        break;
      default:
        break;
    }

    _twoFingerLastFocal = focal;
    _twoFingerLastSpan = span;
  }

  void _onTwoFingerAllUp(Duration timeStamp) {
    if (_phase == MacGesturePhase.twoFingerUndecided) {
      final elapsed = timeStamp - _twoFingerDownTs;
      if (!_suppressTwoFingerTap && elapsed <= kTwoFingerTapMaxDuration) {
        if (_effectivePreset == MacGesturePreset.directTouchScroll) {
          if (sink.isInRemoteRect(_twoFingerInitialFocal)) {
            feedback?.emitRipple(
              _twoFingerInitialFocal,
              kind: MacTouchRippleKind.rightTap,
            );
            unawaited(_performDirectRightTap(_twoFingerInitialFocal));
          }
        } else {
          unawaited(_performPulsedClick(MouseButtons.right));
        }
      }
    } else if (_phase == MacGesturePhase.twoFingerScroll) {
      _startFlingFromTracker(_twoFingerFocalVelocity);
    }
  }

  Future<void> _performDirectRightTap([Offset? localPosition]) =>
      _leftHold.queueLeftInput(() async {
        if (localPosition != null) {
          if (!await sink.moveCursorToLocal(localPosition)) return;
          if (clickPulseDuration > Duration.zero) {
            await Future<void>.delayed(const Duration(milliseconds: 12));
          }
        }
        await _performPulsedClick(MouseButtons.right);
      });

  // --- Three-finger handling ---

  void _onThirdFingerDown(PointerDownEvent event) {
    _cancelLongPressTimer();
    _releaseLeftButtonIfHeld();
    _phase = MacGesturePhase.threeFingerTracking;
    _threeFingerInitialFocal = _computeFocalPoint();
    _threeFingerTriggered = false;
  }

  void _onThreeFingerMove() {
    if (_phase != MacGesturePhase.threeFingerTracking ||
        _threeFingerTriggered) {
      return;
    }
    final focal = _computeFocalPoint();
    final total = focal - _threeFingerInitialFocal;
    final absX = total.dx.abs();
    final absY = total.dy.abs();

    if (absX >= kThreeFingerTriggerDistance && absX >= absY * 1.25) {
      if (_config.enableThreeFingerHorizontal) {
        _threeFingerTriggered = true;
        if (total.dx > 0) {
          unawaited(shortcuts.switchSpaceLeft());
        } else {
          unawaited(shortcuts.switchSpaceRight());
        }
      }
      return;
    }

    if (absY >= kThreeFingerTriggerDistance && absY >= absX * 1.25) {
      if (total.dy < 0 && _config.enableThreeFingerSwipeUp) {
        _threeFingerTriggered = true;
        unawaited(shortcuts.missionControl());
      } else if (total.dy > 0 && _config.enableThreeFingerSwipeDown) {
        _threeFingerTriggered = true;
        unawaited(shortcuts.appExpose());
      }
    }
  }

  // --- Motion curves & scroll physics ---

  /// Nonlinear trackpad acceleration: fine 0.75x at low speed, up to 2.6x on fast swipes.
  static double computeCursorGain(double speedPxPerSec, double baseSensitivity) {
    final accel = 0.75 + 1.85 * (speedPxPerSec / (speedPxPerSec + 550.0));
    return baseSensitivity * accel;
  }

  void _moveCursorAccelerated(Offset delta, double speedPxPerSec) {
    if (delta == Offset.zero) return;
    final gain = computeCursorGain(speedPxPerSec, _config.trackpadSensitivity);
    if (_phase == MacGesturePhase.dragging ||
        _leftHold.virtualLeftButtonHeld ||
        _leftHold.hasPendingLeftInput) {
      _leftHold.moveHeldCursor(sink, delta * gain);
    } else {
      unawaited(sink.moveCursorByDelta(delta * gain, isTouchMode: false));
    }
  }

  void _moveCursorPrecision(Offset delta) {
    if (delta == Offset.zero) return;
    final scaled = delta * _config.precisionCursorFactor;
    _leftHold.moveHeldCursor(sink, scaled,
        bindHold: false, isCanceled: _precisionMotion?.isCanceled);
  }

  void _resetScrollAxisState() {
    _scrollRemX = 0.0;
    _scrollRemY = 0.0;
    _scrollAxisLock = _ScrollAxisLock.none;
    _scrollAccumX = 0.0;
    _scrollAccumY = 0.0;
  }

  Offset _filterScrollAxis(Offset delta, {bool updateLock = true}) {
    if (updateLock && _scrollAxisLock == _ScrollAxisLock.none) {
      _scrollAccumX += delta.dx;
      _scrollAccumY += delta.dy;
      final ax = _scrollAccumX.abs();
      final ay = _scrollAccumY.abs();
      final total = math.sqrt(ax * ax + ay * ay);
      if (total >= kScrollAxisLockDistance) {
        if (ay >= ax * kScrollAxisLockCommitRatio) {
          _scrollAxisLock = _ScrollAxisLock.vertical;
          _scrollRemX = 0.0;
        } else if (ax >= ay * kScrollAxisLockCommitRatio) {
          _scrollAxisLock = _ScrollAxisLock.horizontal;
          _scrollRemY = 0.0;
        } else {
          _scrollAxisLock = _ScrollAxisLock.free;
        }
      }
    }

    switch (_scrollAxisLock) {
      case _ScrollAxisLock.vertical:
        return Offset(0, delta.dy);
      case _ScrollAxisLock.horizontal:
        return Offset(delta.dx, 0);
      case _ScrollAxisLock.free:
        return delta;
      case _ScrollAxisLock.none:
        final absX = delta.dx.abs();
        final absY = delta.dy.abs();
        if (absY >= absX * kAxisLockRatio) {
          return Offset(0, delta.dy);
        }
        if (absX >= absY * kAxisLockRatio) {
          return Offset(delta.dx, 0);
        }
        return delta;
    }
  }

  void _emitTrackpadScroll(Offset rawDelta) {
    if (rawDelta == Offset.zero) return;
    final filtered = _filterScrollAxis(rawDelta);
    final sign = _config.naturalScroll ? 1.0 : -1.0;
    final platformScale = scrollScaleForPlatform(_peerPlatform);
    final scale = _config.scrollSensitivity * sign * platformScale;

    _scrollRemX += filtered.dx * scale;
    _scrollRemY += filtered.dy * scale;

    final dx = _scrollRemX.truncate();
    final dy = _scrollRemY.truncate();
    _scrollRemX -= dx;
    _scrollRemY -= dy;

    if (dx != 0 || dy != 0) {
      sink.sendTrackpadScroll(dx, dy);
    }
  }

  void _startFlingFromTracker(VelocityTracker? tracker) {
    if (tracker == null) return;
    final v = tracker.getVelocity().pixelsPerSecond;
    if (v.distance < kMinFlingSpeedPxPerSec) return;

    final filteredV = _filterScrollAxis(v, updateLock: false);
    final sign = _config.naturalScroll ? 1.0 : -1.0;
    final baseScale = _config.scrollSensitivity * sign;
    final platformScale = scrollScaleForPlatform(_peerPlatform);
    // Keep fling decay in screen-pixel units so Linux/Windows/macOS share
    // identical fling duration and feel, applying platform unit scaling on emit.
    _flingStepX = (filteredV.dx / 62.5) * baseScale;
    _flingStepY = (filteredV.dy / 62.5) * baseScale;

    _flingTimer?.cancel();
    _flingTimer = Timer.periodic(kFlingFrameDuration, (timer) {
      _flingStepX *= kFlingDecayPerFrame;
      _flingStepY *= kFlingDecayPerFrame;

      if (_flingStepX.abs() < kFlingStopThresholdPx &&
          _flingStepY.abs() < kFlingStopThresholdPx) {
        stopFling();
        return;
      }

      _scrollRemX += _flingStepX * platformScale;
      _scrollRemY += _flingStepY * platformScale;
      final dx = _scrollRemX.truncate();
      final dy = _scrollRemY.truncate();
      _scrollRemX -= dx;
      _scrollRemY -= dy;

      if (dx != 0 || dy != 0) {
        sink.sendTrackpadScroll(dx, dy);
      }
    });
  }

  // --- Helpers ---

  Offset _computeFocalPoint() {
    if (_pointers.isEmpty) return Offset.zero;
    double sumX = 0;
    double sumY = 0;
    for (final p in _pointers.values) {
      sumX += p.position.dx;
      sumY += p.position.dy;
    }
    return Offset(sumX / _pointers.length, sumY / _pointers.length);
  }

  double _computeTwoFingerSpan() {
    if (_pointers.length < 2) return 0.0;
    final it = _pointers.values.iterator;
    it.moveNext();
    final a = it.current.position;
    it.moveNext();
    final b = it.current.position;
    return math.sqrt(math.pow(a.dx - b.dx, 2) + math.pow(a.dy - b.dy, 2));
  }

  void _cancelLongPressTimer() {
    _longPressTimer?.cancel();
    _longPressTimer = null;
  }

  void _releaseLeftButtonIfHeld({bool interrupted = false}) {
    if (_leftButtonHeld) {
      _leftButtonHeld = false;
      _leftHold.releaseLeftHold(
        MacLeftHolder.canvasDrag,
        sink,
        cancelUnstarted:
            interrupted && _effectivePreset == MacGesturePreset.directTouchScroll,
      );
    }
  }

  void _resetGestureCycle() {
    _cancelLongPressTimer();
    _releaseLeftButtonIfHeld();
    feedback?.clearHold();
    feedback?.updateDrag(null);
    feedback?.updatePrecisionFinger(null);
    _phase = MacGesturePhase.idle;
    _activeGesturePreset = null;
    _precisionMotion = null;
    _suppressTwoFingerTap = false;
    _maxPointersInGesture = 0;
    _isSecondTapCandidate = false;
    _gestureBlocked = false;
    _twoFingerStartPos.clear();
    _twoFingerFocalVelocity = null;
    _threeFingerTriggered = false;
    _longPressArmedPos = null;
    _scrollAxisLock = _ScrollAxisLock.none;
    _scrollAccumX = 0.0;
    _scrollAccumY = 0.0;
  }
}
