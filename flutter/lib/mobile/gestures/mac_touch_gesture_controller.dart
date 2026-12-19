import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/models/input_model.dart';

enum MacGesturePhase {
  idle,
  singlePending,
  magnifierPreview,
  longPressArmed,
  magnifierLocating,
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

/// Zero-latency multi-touch gesture engine tuned for controlling macOS from Android phones.
///
/// Key properties:
/// - Eliminates the legacy 200ms debounce timer in [CustomTouchGestureRecognizer].
/// - Feeds macOS pixel-level bidirectional trackpad scrolling (`type: 'trackpad'`) with inertial fling.
/// - Separates single-finger scroll, tap-and-drag, long-press right-click, and long-press drag-select.
/// - Prevents accidental single-finger taps/drags when lifting multi-finger gestures asynchronously.
class MacTouchGestureController {
  // Matches Android's natural thumb tap tolerance so tiny finger-pad jitter
  // on tap doesn't accidentally trigger scrolling and drop the click.
  static const double kTouchSlop = 16.0;
  static const double kPrecisionMoveSlop = 12.0;
  static const double kMagnifierDwellSlop = 6.0;
  static const double kMagnifierPrecisionGain = 0.65;
  static const double kTwoFingerTapSlop = 22.0;
  static const double kTwoFingerLandingStaggerSlop = 32.0;
  static const Duration kTwoFingerLandingStaggerMaxDelay =
      Duration(milliseconds: 180);
  static const double kTwoFingerPostLiftDriftSlop = 28.0;
  static const double kDoubleTapDistanceSlop = 36.0;
  static const Duration kTapDragWindow = Duration(milliseconds: 280);
  static const Duration kMagnifierPreviewDelay = Duration(milliseconds: 200);
  static const Duration kLongPressTimeout = Duration(milliseconds: 420);
  static const Duration kMagnifierDwellSelectTimeout =
      Duration(milliseconds: 1000);
  static const Duration kTwoFingerTapMaxDuration = Duration(milliseconds: 400);
  static const Duration kTwoFingerTapOverlapMaxDuration =
      Duration(milliseconds: 300);
  static const Duration kTwoFingerTapStaggeredMaxDuration =
      Duration(milliseconds: 550);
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
  static const double kSelectionActionMenuMinDragDistance = 12.0;
  static const Duration kSelectionActionMenuTimeout = Duration(seconds: 4);
  static const Duration kAutoCopiedMenuTimeout = Duration(milliseconds: 2600);
  static const Duration kAutoCopyAfterReleaseDelay = Duration(milliseconds: 60);
  static const Duration kSelectionRightTapSnapWindow = Duration(seconds: 3);
  static const double kSelectionRightTapSnapRadius = 84.0;

  final MacGestureActionSink sink;
  final Future<void> Function(Future<void> Function()) runTapSequence;
  final MacGestureConfig Function() configProvider;
  final String Function()? peerPlatformProvider;
  final MacTouchFeedbackBus? feedback;
  final VoidCallback? onSingleTap;
  final Size Function()? viewportSizeProvider;
  final bool Function()? isCanvasZoomedProvider;
  final Duration clickPulseDuration;
  final Duration autoCopyDelay;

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
  bool? _activeDirectTouchMagnifier;
  bool _suppressTwoFingerTap = false;

  Timer? _magnifierPreviewTimer;
  Timer? _longPressTimer;
  Timer? _dwellSelectTimer;
  Offset? _magnifierPreviewPos;
  Offset? _longPressArmedPos;
  Offset? _dwellAnchorPos;
  int? _primaryMagnifierPointerId;
  int? _auxSelectPointerId;
  int _locatingMoveEpoch = 0;
  int _holdStartLeftEpoch = 0;
  int _locatingStartLeftEpoch = 0;
  Offset? _pendingLocatingDirectPos;
  bool _locatingDirectInFlight = false;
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
  Duration? _twoFingerFirstUpTs;
  Offset _twoFingerInitialFocal = Offset.zero;
  Offset _twoFingerLastFocal = Offset.zero;
  Offset? _twoFingerFirstPointerStartPos;
  Offset? _twoFingerSecondPointerStartPos;
  double _twoFingerInitialSpan = 0.0;
  double _twoFingerLastSpan = 0.0;
  double _twoFingerMaxPostLiftDrift = 0.0;
  double _remoteZoomAccum = 0.0;
  final Map<int, Offset> _twoFingerStartPos = {};
  VelocityTracker? _twoFingerFocalVelocity;

  // Three-finger tracking state.
  Offset _threeFingerInitialFocal = Offset.zero;
  bool _threeFingerTriggered = false;

  // Magnifier selection geometry & post-selection action pill / snap state.
  bool _dragStartedFromMagnifier = false;
  Offset? _dragStartPos;
  Offset? _dragLastValidPos;
  double _dragMaxExtent = 0.0;
  Offset? _recentSelectionStart;
  Offset? _recentSelectionEnd;
  Offset? _recentSelectionMidpoint;
  Duration? _recentSelectionEndedAt;
  Timer? _autoCopyTimer;
  Timer? _edgeAutoPanTimer;
  Offset? _edgeAutoPanTouchPos;

  MacTouchGestureController({
    required this.sink,
    required this.configProvider,
    this.runTapSequence = _runTapImmediately,
    this.peerPlatformProvider,
    this.feedback,
    this.onSingleTap,
    this.viewportSizeProvider,
    this.isCanvasZoomedProvider,
    this.clickPulseDuration = kDefaultClickPulse,
    this.autoCopyDelay = kAutoCopyAfterReleaseDelay,
  });

  static Future<void> _runTapImmediately(Future<void> Function() tap) => tap();

  MacGesturePhase get phase => _phase;
  bool get isFlingActive => _flingTimer != null;
  bool get isLeftButtonHeld => _leftButtonHeld;

  MacGestureConfig get _config => configProvider();
  MacGesturePreset get _effectivePreset =>
      _activeGesturePreset ?? _config.preset;
  bool get _effectiveDirectTouchMagnifier =>
      _effectivePreset == MacGesturePreset.directTouchScroll &&
      (_activeDirectTouchMagnifier ?? _config.enableDirectTouchMagnifier);

  void handlePointerDown(PointerDownEvent event) {
    if (!kTouchBasedDeviceKinds.contains(event.kind)) return;

    // Native mobile feel: any touch immediately halts inertial scrolling and
    // dismisses any transient selection action pill without consuming the touch.
    stopFling();
    _cancelAutoCopyTimer();
    feedback?.clearSelectionMenu();

    final track = _ActivePointer(
      pointer: event.pointer,
      downPosition: event.localPosition,
      downTimestamp: event.timeStamp,
      kind: event.kind,
    );
    track.velocityTracker.addPosition(event.timeStamp, event.localPosition);
    _pointers[event.pointer] = track;

    final count = _pointers.length;

    // Two-hand instant selection trigger: while finger 1 is actively positioning
    // the cursor inside the Stage 1 white magnifier, tapping a 2nd finger on
    // screen promotes straight to Stage 2 blue drag-selection without breaking
    // finger 1's hold.
    if (count == 2 &&
        _phase == MacGesturePhase.magnifierLocating &&
        _auxSelectPointerId == null &&
        !_gestureBlocked) {
      _auxSelectPointerId = event.pointer;
      if (promoteMagnifierToSelection()) {
        return;
      }
      _auxSelectPointerId = null;
    }

    if (count > _maxPointersInGesture) {
      _maxPointersInGesture = count;
    }

    if (count == 1) {
      _onFirstFingerDown(event);
    } else if (count == 2) {
      _onSecondFingerDown(event);
    } else if (count >= 3) {
      _auxSelectPointerId = null;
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

    if (_auxSelectPointerId != null) {
      if (event.pointer == _auxSelectPointerId) return;
      if (_primaryMagnifierPointerId != null &&
          event.pointer == _primaryMagnifierPointerId &&
          _phase == MacGesturePhase.dragging) {
        _onSingleFingerMove(track, delta);
      }
      return;
    }

    final count = _pointers.length;
    if (count == 1 && _maxPointersInGesture == 1) {
      _onSingleFingerMove(track, delta);
    } else if (count == 2 && _maxPointersInGesture == 2) {
      _onTwoFingerMove(event.timeStamp);
    } else if (count == 1 &&
        _maxPointersInGesture == 2 &&
        _phase == MacGesturePhase.twoFingerUndecided) {
      final startPos = _twoFingerStartPos[track.pointer] ?? track.downPosition;
      final drift = (track.position - startPos).distance;
      if (drift > _twoFingerMaxPostLiftDrift) {
        _twoFingerMaxPostLiftDrift = drift;
      }
    } else if (count >= 3) {
      _onThreeFingerMove();
    }
  }

  void handlePointerUp(PointerUpEvent event) {
    if (!kTouchBasedDeviceKinds.contains(event.kind)) return;
    final track = _pointers.remove(event.pointer);
    if (track == null) return;

    final remaining = _pointers.length;
    if (_auxSelectPointerId != null) {
      if (event.pointer == _auxSelectPointerId) {
        _auxSelectPointerId = null;
        if (remaining == 0) {
          _resetGestureCycle();
        }
        return;
      }
      if (event.pointer == _primaryMagnifierPointerId) {
        if (!_gestureBlocked) {
          _onSingleFingerUp(track, event);
        }
        _primaryMagnifierPointerId = null;
        _auxSelectPointerId = null;
        if (remaining == 0) {
          _resetGestureCycle();
        } else {
          _phase = MacGesturePhase.settled;
        }
        return;
      }
    }

    if (!_gestureBlocked) {
      if (_maxPointersInGesture == 1 && remaining == 0) {
        _onSingleFingerUp(track, event);
      } else if (_maxPointersInGesture == 2 && remaining == 0) {
        if (_phase == MacGesturePhase.twoFingerUndecided) {
          final startPos =
              _twoFingerStartPos[track.pointer] ?? track.downPosition;
          final drift = (event.localPosition - startPos).distance;
          if (drift > _twoFingerMaxPostLiftDrift) {
            _twoFingerMaxPostLiftDrift = drift;
          }
        }
        _onTwoFingerAllUp(event.timeStamp);
      } else if (_maxPointersInGesture == 2 &&
          remaining == 1 &&
          _phase == MacGesturePhase.twoFingerUndecided) {
        _twoFingerFirstUpTs ??= event.timeStamp;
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
    _pointers.remove(event.pointer);
    if (_auxSelectPointerId != null && event.pointer == _auxSelectPointerId) {
      _auxSelectPointerId = null;
      if (_pointers.isEmpty) {
        sink.showStatusHint(null);
        _resetGestureCycle();
      }
      return;
    }
    _cancelHoldTimers();
    _cancelDwellSelectTimer();
    _cancelAutoCopyTimer();
    _stopEdgeAutoPan();
    _clearRecentSelection();
    _invalidateLocatingDirectMoves();
    feedback?.clearHold();
    feedback?.updateDrag(null);
    feedback?.clearMagnifier();
    feedback?.clearSelectionMenu();
    if (feedback?.reticleVisible == true && !_leftHold.virtualLeftButtonHeld) {
      feedback?.hideReticle();
    }
    _releaseLeftButtonIfHeld(interrupted: true);
    sink.showStatusHint(null);
    if (_pointers.isEmpty) {
      _resetGestureCycle();
    } else {
      // Any canceled pointer in an active multi-touch cycle must prevent
      // remaining fingers from synthesizing a right-click on lift and clear
      // any dangling auxiliary selection pointer state.
      _suppressTwoFingerTap = true;
      _phase = MacGesturePhase.settled;
      _auxSelectPointerId = null;
      if (event.pointer == _primaryMagnifierPointerId) {
        _primaryMagnifierPointerId = null;
      }
    }
  }

  void stopFling() {
    _flingTimer?.cancel();
    _flingTimer = null;
    _flingStepX = 0.0;
    _flingStepY = 0.0;
  }

  void dispose() {
    stopFling();
    _cancelHoldTimers();
    _cancelDwellSelectTimer();
    _cancelAutoCopyTimer();
    _stopEdgeAutoPan();
    _clearRecentSelection();
    _invalidateLocatingDirectMoves();
    _leftButtonHeld = false;
    feedback?.clearMagnifier();
    feedback?.clearSelectionMenu();
    _leftHold.forceReleaseLeftHold(MacLeftHolder.canvasDrag, sink);
    _pointers.clear();
  }

  // --- Single-finger handling ---

  void _onFirstFingerDown(PointerDownEvent event) {
    _activeGesturePreset = _config.preset;
    _activeDirectTouchMagnifier = _config.enableDirectTouchMagnifier;
    _gestureBlocked = sink.isBlocked(event.localPosition);
    if (_gestureBlocked) {
      _phase = MacGesturePhase.settled;
      return;
    }

    if (feedback?.virtualLeftButtonHeld == true) {
      _phase = MacGesturePhase.cursorMoving;
      feedback?.showReticle(sticky: true);
      if (_effectiveDirectTouchMagnifier) {
        feedback?.updateMagnifier(const MacMagnifierState(
          mode: MacMagnifierMode.selecting,
          anchorLocalPos: null,
          isDirectTouch: false,
        ));
      } else {
        feedback?.clearMagnifier();
      }
      return;
    }

    _phase = MacGesturePhase.singlePending;
    _primaryMagnifierPointerId = event.pointer;
    _holdStartLeftEpoch = _leftHold.leftPressEpoch;
    _isSecondTapCandidate = _lastSingleTapUpTs != null &&
        _lastSingleTapUpPos != null &&
        (event.timeStamp - _lastSingleTapUpTs!) <= kTapDragWindow &&
        (event.localPosition - _lastSingleTapUpPos!).distance <=
            kDoubleTapDistanceSlop;

    if (!_isSecondTapCandidate) {
      feedback?.beginHold(event.localPosition);
      if (_effectiveDirectTouchMagnifier) {
        _startMagnifierPreviewTimer();
      }
      _startLongPressTimer();
    }

    // Pre-hover on finger down in direct-touch mode so macOS/Electron apps
    // finish processing mouseMoved/mouseEntered before the click arrives on lift.
    if (_effectivePreset == MacGesturePreset.directTouchScroll &&
        sink.isInRemoteRect(event.localPosition)) {
      unawaited(_moveDirectCursor(event.localPosition));
    }
  }

  void _startMagnifierPreviewTimer() {
    _magnifierPreviewTimer?.cancel();
    _magnifierPreviewTimer = Timer(kMagnifierPreviewDelay, () {
      if (_phase != MacGesturePhase.singlePending ||
          _pointers.length != 1 ||
          _maxPointersInGesture != 1) {
        return;
      }
      final pos = _pointers.values.first.position;
      if (_effectivePreset == MacGesturePreset.directTouchScroll) {
        if (!sink.isInRemoteRect(pos)) return;
        _magnifierPreviewPos = pos;
        _phase = MacGesturePhase.magnifierPreview;
        unawaited(_moveDirectCursor(pos));
        feedback?.updateMagnifier(MacMagnifierState(
          mode: MacMagnifierMode.locating,
          anchorLocalPos: pos,
          isDirectTouch: true,
        ));
      } else {
        _magnifierPreviewPos = pos;
        _phase = MacGesturePhase.magnifierPreview;
        feedback?.showReticle(sticky: true);
        feedback?.updateMagnifier(const MacMagnifierState(
          mode: MacMagnifierMode.locating,
          anchorLocalPos: null,
          isDirectTouch: false,
        ));
      }
    });
  }

  void _startLongPressTimer() {
    _longPressTimer?.cancel();
    _longPressTimer = Timer(kLongPressTimeout, () {
      if ((_phase != MacGesturePhase.singlePending &&
              _phase != MacGesturePhase.magnifierPreview) ||
          _pointers.length != 1 ||
          _maxPointersInGesture != 1) {
        return;
      }
      final armedPos = _pointers.values.first.position;
      _longPressArmedPos = armedPos;
      _phase = MacGesturePhase.longPressArmed;
      feedback?.markHoldArmed();
      sink.triggerHaptic(MacHapticType.medium);
      if (_effectivePreset == MacGesturePreset.directTouchScroll) {
        if (_effectiveDirectTouchMagnifier) {
          sink.showStatusHint('松手右键 · 滑动定位光标', transient: false);
          if (sink.isInRemoteRect(armedPos)) {
            unawaited(_moveDirectCursor(armedPos));
            feedback?.updateMagnifier(MacMagnifierState(
              mode: MacMagnifierMode.locating,
              anchorLocalPos: armedPos,
              isDirectTouch: true,
              rightClickReady: true,
            ));
          }
        } else {
          sink.showStatusHint('松手右键 · 拖动左键拖拽', transient: false);
          feedback?.clearMagnifier();
          if (sink.isInRemoteRect(armedPos)) {
            unawaited(_moveDirectCursor(armedPos));
          }
        }
      } else {
        sink.showStatusHint('松手右键 · 拖动左键拖拽', transient: false);
        feedback?.showReticle(sticky: true);
      }
    });
  }

  /// Promotes an active Stage 1 white cursor-locating magnifier into Stage 2
  /// blue left-button selection drag (called by the silent 1.0s dwell timer,
  /// the quick-select thumb button, or a 2nd-finger tap while locating).
  bool promoteMagnifierToSelection() {
    if (!_effectiveDirectTouchMagnifier ||
        !_config.isDirectTouchMagnifierActive) {
      return false;
    }
    if (_phase != MacGesturePhase.magnifierPreview &&
        _phase != MacGesturePhase.longPressArmed &&
        _phase != MacGesturePhase.magnifierLocating) {
      return false;
    }
    final primary = _primaryMagnifierPointerId != null
        ? _pointers[_primaryMagnifierPointerId!]
        : (_pointers.isNotEmpty ? _pointers.values.first : null);
    if (primary == null) return false;

    final isDirect = _effectivePreset == MacGesturePreset.directTouchScroll;
    if (isDirect && !sink.isInRemoteRect(primary.position)) {
      return false;
    }

    _cancelHoldTimers();
    _cancelDwellSelectTimer();
    if (isDirect) {
      _invalidateLocatingDirectMoves();
    }
    feedback?.clearHold();

    _phase = MacGesturePhase.dragging;
    _dragStartedFromMagnifier = true;
    _dragStartPos = primary.position;
    _dragLastValidPos = primary.position;
    _dragMaxExtent = 0.0;
    _clearRecentSelection();
    sink.triggerHaptic(MacHapticType.medium);
    sink.showStatusHint(null);
    feedback?.updateDrag(primary.position);

    if (isDirect) {
      _acquireCanvasDrag(origin: primary.position);
      feedback?.updateMagnifier(MacMagnifierState(
        mode: MacMagnifierMode.selecting,
        anchorLocalPos: primary.position,
        isDirectTouch: true,
      ));
    } else {
      _acquireCanvasDrag();
      feedback?.showReticle(sticky: true);
      feedback?.updateMagnifier(const MacMagnifierState(
        mode: MacMagnifierMode.selecting,
        anchorLocalPos: null,
        isDirectTouch: false,
      ));
    }
    return true;
  }

  void _restartDwellSelectTimer() {
    _dwellSelectTimer?.cancel();
    _dwellSelectTimer = Timer(kMagnifierDwellSelectTimeout, () {
      if (_phase != MacGesturePhase.magnifierLocating) return;
      if (_leftHold.virtualLeftButtonHeld ||
          _leftHold.leftPressEpoch != _locatingStartLeftEpoch) {
        return;
      }
      promoteMagnifierToSelection();
    });
  }

  void _invalidateLocatingDirectMoves() {
    _locatingMoveEpoch++;
    _pendingLocatingDirectPos = null;
  }

  void _scheduleDirectLocatingMove(Offset position) {
    if (sink is FfiMacGestureActionSink) {
      // Route directly through FfiMacGestureActionSink (outer ime.queue only)
      // with latest-position coalescing so locating moves never acquire
      // `_leftHold._input` before `ime.queue`.
      _pendingLocatingDirectPos = position;
      if (_locatingDirectInFlight) return;
      _drainDirectLocatingMoves();
      return;
    }
    final epoch = _locatingMoveEpoch;
    _leftHold.moveCursorToLocalCoalesced(
      sink,
      position,
      cancelTag: 'locating_direct_$epoch',
      isCanceled: () => epoch != _locatingMoveEpoch,
    );
  }

  void _drainDirectLocatingMoves() {
    final next = _pendingLocatingDirectPos;
    if (next == null) {
      _locatingDirectInFlight = false;
      return;
    }
    _pendingLocatingDirectPos = null;
    _locatingDirectInFlight = true;
    unawaited(sink.moveCursorToLocal(next).whenComplete(() {
      _locatingDirectInFlight = false;
      if (_pendingLocatingDirectPos != null) {
        _drainDirectLocatingMoves();
      }
    }));
  }

  void _enterMagnifierLocating(
    _ActivePointer track, {
    required Offset originPos,
  }) {
    _cancelHoldTimers();
    feedback?.clearHold();
    sink.showStatusHint(null);

    if (_effectivePreset == MacGesturePreset.directTouchScroll) {
      if (!sink.isInRemoteRect(originPos)) {
        _phase = MacGesturePhase.settled;
        feedback?.clearMagnifier();
        return;
      }
      _phase = MacGesturePhase.magnifierLocating;
      _locatingStartLeftEpoch = _leftHold.leftPressEpoch;
      _invalidateLocatingDirectMoves();
      _dwellAnchorPos = track.position;
      if (sink.isInRemoteRect(track.position)) {
        _scheduleDirectLocatingMove(track.position);
        feedback?.updateMagnifier(MacMagnifierState(
          mode: MacMagnifierMode.locating,
          anchorLocalPos: track.position,
          isDirectTouch: true,
        ));
        _restartDwellSelectTimer();
      } else {
        feedback?.clearMagnifier();
      }
      return;
    }

    _phase = MacGesturePhase.magnifierLocating;
    _locatingStartLeftEpoch = _leftHold.leftPressEpoch;
    _dwellAnchorPos = track.position;
    feedback?.showReticle(sticky: true);
    _moveCursorForMagnifier(track.position - originPos);
    feedback?.updateMagnifier(const MacMagnifierState(
      mode: MacMagnifierMode.locating,
      anchorLocalPos: null,
      isDirectTouch: false,
    ));
    _restartDwellSelectTimer();
  }

  void _enterDraggingWithVirtualLeft(
    _ActivePointer track, {
    required Offset anchorOrigin,
  }) {
    _cancelHoldTimers();
    _cancelDwellSelectTimer();
    _invalidateLocatingDirectMoves();
    feedback?.clearHold();
    sink.showStatusHint(null);
    if (_effectivePreset == MacGesturePreset.directTouchScroll) {
      if (!sink.isInRemoteRect(anchorOrigin) ||
          !sink.isInRemoteRect(track.position)) {
        _phase = MacGesturePhase.settled;
        feedback?.clearMagnifier();
        return;
      }
      _phase = MacGesturePhase.dragging;
      _dragStartedFromMagnifier = false;
      _clearRecentSelection();
      feedback?.updateDrag(track.position);
      sink.triggerHaptic(MacHapticType.light);
      _acquireCanvasDrag(origin: anchorOrigin);
      if (track.position != anchorOrigin) {
        _leftHold.moveHeldCursorToLocal(sink, track.position);
      }
      if (_effectiveDirectTouchMagnifier) {
        feedback?.updateMagnifier(MacMagnifierState(
          mode: MacMagnifierMode.selecting,
          anchorLocalPos: track.position,
          isDirectTouch: true,
        ));
      } else {
        feedback?.clearMagnifier();
      }
    } else {
      _phase = MacGesturePhase.dragging;
      _dragStartedFromMagnifier = false;
      _clearRecentSelection();
      feedback?.clearMagnifier();
      feedback?.updateDrag(track.position);
      feedback?.showReticle(sticky: true);
      sink.triggerHaptic(MacHapticType.light);
      _acquireCanvasDrag();
      _moveCursorAccelerated(
        track.position - anchorOrigin,
        track.velocityTracker.getVelocity().pixelsPerSecond.distance,
      );
    }
  }

  void _enterDirectHoldDrag(
    _ActivePointer track, {
    required Offset anchorOrigin,
  }) {
    _cancelHoldTimers();
    _cancelDwellSelectTimer();
    _invalidateLocatingDirectMoves();
    feedback?.clearHold();
    feedback?.clearMagnifier();
    if (!sink.isInRemoteRect(anchorOrigin) ||
        !sink.isInRemoteRect(track.position)) {
      _phase = MacGesturePhase.settled;
      sink.showStatusHint(null);
      return;
    }
    _phase = MacGesturePhase.dragging;
    _dragStartedFromMagnifier = false;
    _dragStartPos = null;
    _dragLastValidPos = null;
    _dragMaxExtent = 0.0;
    _clearRecentSelection();
    feedback?.updateDrag(track.position);
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('拖拽中', transient: false);
    _acquireCanvasDrag(origin: anchorOrigin);
    if (track.position != anchorOrigin) {
      _leftHold.moveHeldCursorToLocal(sink, track.position);
    }
    _updateEdgeAutoPan(track.position);
  }

  void _enterTrackpadHoldDrag(
    _ActivePointer track, {
    required Offset anchorOrigin,
  }) {
    _cancelHoldTimers();
    _cancelDwellSelectTimer();
    feedback?.clearHold();
    feedback?.clearMagnifier();
    _phase = MacGesturePhase.dragging;
    _dragStartedFromMagnifier = false;
    _dragStartPos = null;
    _dragLastValidPos = null;
    _dragMaxExtent = 0.0;
    _clearRecentSelection();
    feedback?.updateDrag(track.position);
    feedback?.showReticle(sticky: true);
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('拖拽中', transient: false);
    _acquireCanvasDrag();
    _moveCursorAccelerated(
      track.position - anchorOrigin,
      track.velocityTracker.getVelocity().pixelsPerSecond.distance,
    );
  }

  void _onSingleFingerMove(_ActivePointer track, Offset delta) {
    final totalDistance = (track.position - track.downPosition).distance;

    if (_phase == MacGesturePhase.singlePending) {
      if (totalDistance < kTouchSlop) return;
      _cancelHoldTimers();
      feedback?.clearHold();
      feedback?.clearMagnifier();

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
      case MacGesturePhase.magnifierPreview:
        final previewOrigin = _magnifierPreviewPos ?? track.downPosition;
        final previewDist = (track.position - previewOrigin).distance;
        if (previewDist >= kPrecisionMoveSlop) {
          if (_leftHold.virtualLeftButtonHeld) {
            _enterDraggingWithVirtualLeft(track, anchorOrigin: previewOrigin);
          } else if (_config.isDirectTouchMagnifierActive) {
            _enterMagnifierLocating(track, originPos: previewOrigin);
          } else {
            _cancelHoldTimers();
            feedback?.clearHold();
            feedback?.clearMagnifier();
            sink.showStatusHint(null);
            _phase = MacGesturePhase.settled;
          }
        }
        break;
      case MacGesturePhase.longPressArmed:
        final armedOrigin = _longPressArmedPos ?? track.downPosition;
        final armedDist = (track.position - armedOrigin).distance;
        if (armedDist >= kPrecisionMoveSlop) {
          if (_leftHold.virtualLeftButtonHeld) {
            _enterDraggingWithVirtualLeft(track, anchorOrigin: armedOrigin);
          } else if (_effectivePreset == MacGesturePreset.enhancedTrackpad) {
            _enterTrackpadHoldDrag(track, anchorOrigin: armedOrigin);
          } else if (_effectiveDirectTouchMagnifier &&
              _config.isDirectTouchMagnifierActive) {
            _enterMagnifierLocating(track, originPos: armedOrigin);
          } else {
            _enterDirectHoldDrag(track, anchorOrigin: armedOrigin);
          }
        }
        break;
      case MacGesturePhase.magnifierLocating:
        if (_leftHold.virtualLeftButtonHeld) {
          _enterDraggingWithVirtualLeft(track, anchorOrigin: track.position);
          break;
        }
        if (!_config.isDirectTouchMagnifierActive) {
          _cancelDwellSelectTimer();
          _dwellAnchorPos = null;
          feedback?.clearMagnifier();
          break;
        }
        if (_effectivePreset == MacGesturePreset.directTouchScroll) {
          if (sink.isInRemoteRect(track.position)) {
            _scheduleDirectLocatingMove(track.position);
            feedback?.updateMagnifier(MacMagnifierState(
              mode: MacMagnifierMode.locating,
              anchorLocalPos: track.position,
              isDirectTouch: true,
            ));
            if (_leftHold.leftPressEpoch == _locatingStartLeftEpoch) {
              if (_dwellAnchorPos == null ||
                  (track.position - _dwellAnchorPos!).distance >
                      kMagnifierDwellSlop) {
                _dwellAnchorPos = track.position;
                _restartDwellSelectTimer();
              } else if (_dwellSelectTimer == null) {
                _restartDwellSelectTimer();
              }
            }
          } else {
            _cancelDwellSelectTimer();
            _dwellAnchorPos = null;
            feedback?.clearMagnifier();
          }
        } else {
          feedback?.showReticle(sticky: true);
          _moveCursorForMagnifier(delta);
          feedback?.updateMagnifier(const MacMagnifierState(
            mode: MacMagnifierMode.locating,
            anchorLocalPos: null,
            isDirectTouch: false,
          ));
          if (_leftHold.leftPressEpoch == _locatingStartLeftEpoch) {
            if (_dwellAnchorPos == null ||
                (track.position - _dwellAnchorPos!).distance >
                    kMagnifierDwellSlop) {
              _dwellAnchorPos = track.position;
              _restartDwellSelectTimer();
            } else if (_dwellSelectTimer == null) {
              _restartDwellSelectTimer();
            }
          }
        }
        break;
      case MacGesturePhase.dragging:
        feedback?.updateDrag(track.position);
        if (_effectivePreset == MacGesturePreset.directTouchScroll) {
          if (_leftHold.canvasDragHeld && sink.isInRemoteRect(track.position)) {
            _dragLastValidPos = track.position;
            if (_dragStartPos != null) {
              _dragMaxExtent = math.max(
                _dragMaxExtent,
                (track.position - _dragStartPos!).distance,
              );
            }
            _leftHold.moveHeldCursorToLocal(sink, track.position);
            if (_effectiveDirectTouchMagnifier &&
                _config.isDirectTouchMagnifierActive) {
              feedback?.updateMagnifier(MacMagnifierState(
                mode: MacMagnifierMode.selecting,
                anchorLocalPos: track.position,
                isDirectTouch: true,
              ));
            } else if (feedback?.magnifier != null) {
              feedback?.clearMagnifier();
            }
            _updateEdgeAutoPan(track.position);
          } else {
            _stopEdgeAutoPan();
          }
        } else {
          _stopEdgeAutoPan();
          _dragMaxExtent += delta.distance;
          feedback?.showReticle(sticky: true);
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
        feedback?.showReticle(sticky: _leftHold.virtualLeftButtonHeld);
        _moveCursorAccelerated(
          delta,
          track.velocityTracker.getVelocity().pixelsPerSecond.distance,
        );
        if (_leftHold.virtualLeftButtonHeld && _effectiveDirectTouchMagnifier) {
          feedback?.updateMagnifier(const MacMagnifierState(
            mode: MacMagnifierMode.selecting,
            anchorLocalPos: null,
            isDirectTouch: false,
          ));
        } else if (feedback?.magnifier?.isSelecting == true) {
          feedback?.clearMagnifier();
        }
        break;
      default:
        break;
    }
  }

  void _beginTapAndDrag(_ActivePointer track) {
    _phase = MacGesturePhase.dragging;
    _dragStartedFromMagnifier = false;
    _clearRecentSelection();
    _isSecondTapCandidate = false;
    _lastSingleTapUpTs = null;
    _lastSingleTapUpPos = null;
    feedback?.updateDrag(track.position);
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('拖拽中', transient: false);

    if (_effectivePreset == MacGesturePreset.directTouchScroll) {
      if (!sink.isInRemoteRect(track.downPosition)) {
        _phase = MacGesturePhase.settled;
        feedback?.clearMagnifier();
        return;
      }
      if (!_effectiveDirectTouchMagnifier) {
        feedback?.clearMagnifier();
      }
      // A normal lift can arrive before the previous tap's native up completes.
      _acquireCanvasDrag(origin: track.downPosition);
      if (sink.isInRemoteRect(track.position)) {
        _leftHold.moveHeldCursorToLocal(sink, track.position);
        if (_effectiveDirectTouchMagnifier) {
          feedback?.updateMagnifier(MacMagnifierState(
            mode: MacMagnifierMode.selecting,
            anchorLocalPos: track.position,
            isDirectTouch: true,
          ));
        }
        _updateEdgeAutoPan(track.position);
      }
    } else {
      feedback?.clearMagnifier();
      _acquireCanvasDrag();
      _moveCursorAccelerated(
        track.position - track.downPosition,
        track.velocityTracker.getVelocity().pixelsPerSecond.distance,
      );
      feedback?.showReticle(sticky: true);
    }
  }

  void _acquireCanvasDrag({Offset? origin}) {
    _leftButtonHeld = true;
    _leftHold.acquireLeftHold(MacLeftHolder.canvasDrag, sink,
        dragOrigin: origin);
  }

  Future<bool> _moveDirectCursor(Offset position) {
    // Route directly through sink so mobile IME serializes the move on
    // ime.queue (outer) before PointerUp's runTapSequence, avoiding any
    // _leftHold._input -> ime.queue lock-order inversion.
    if (sink is FfiMacGestureActionSink) {
      return sink.moveCursorToLocal(position);
    }
    return _leftHold.queueLeftInput(() => sink.moveCursorToLocal(position));
  }

  void _onSingleFingerUp(_ActivePointer track, PointerUpEvent event) {
    _cancelHoldTimers();
    _cancelDwellSelectTimer();
    _stopEdgeAutoPan();
    if (_effectivePreset == MacGesturePreset.directTouchScroll) {
      _invalidateLocatingDirectMoves();
    }
    feedback?.clearHold();
    feedback?.updateDrag(null);
    feedback?.clearMagnifier();

    switch (_phase) {
      case MacGesturePhase.singlePending:
      case MacGesturePhase.magnifierPreview:
        _clearRecentSelection();
        if (_leftHold.virtualLeftButtonHeld ||
            _leftHold.leftPressEpoch != _holdStartLeftEpoch) {
          if (feedback?.reticleVisible == true &&
              !_leftHold.virtualLeftButtonHeld) {
            feedback?.hideReticle();
          }
          break;
        }
        final tapPos = event.localPosition;
        if (_effectivePreset == MacGesturePreset.directTouchScroll) {
          if (sink.isInRemoteRect(tapPos)) {
            _recordTapForPotentialDoubleTap(tapPos, event.timeStamp);
            feedback?.emitRipple(tapPos, kind: MacTouchRippleKind.leftTap);
            unawaited(runTapSequence(
                () => _performDirectTap(tapPos, downPos: track.downPosition)));
            onSingleTap?.call();
          }
        } else {
          _recordTapForPotentialDoubleTap(tapPos, event.timeStamp);
          feedback?.showReticle(sticky: false);
          unawaited(
              runTapSequence(() => _performPulsedClick(MouseButtons.left)));
          onSingleTap?.call();
        }
        break;
      case MacGesturePhase.longPressArmed:
        if (_leftHold.virtualLeftButtonHeld ||
            _leftHold.leftPressEpoch != _holdStartLeftEpoch) {
          sink.showStatusHint(null);
          if (feedback?.reticleVisible == true &&
              !_leftHold.virtualLeftButtonHeld) {
            feedback?.hideReticle();
          }
          break;
        }
        feedback?.emitRipple(
          event.localPosition,
          kind: MacTouchRippleKind.rightTap,
        );
        sink.showStatusHint('右键');
        if (_effectivePreset == MacGesturePreset.directTouchScroll) {
          unawaited(_performDirectRightTap());
        } else {
          feedback?.hideReticle();
          unawaited(_performPulsedClick(MouseButtons.right));
        }
        break;
      case MacGesturePhase.magnifierLocating:
        _clearRecentSelection();
        if (_leftHold.virtualLeftButtonHeld ||
            _leftHold.leftPressEpoch != _locatingStartLeftEpoch) {
          if (feedback?.reticleVisible == true &&
              !_leftHold.virtualLeftButtonHeld) {
            feedback?.hideReticle();
          }
          break;
        }
        final pos = event.localPosition;
        if (_config.pureHoverOnMagnifierRelease) {
          if (_effectivePreset == MacGesturePreset.directTouchScroll) {
            if (sink.isInRemoteRect(pos)) {
              unawaited(_moveDirectCursor(pos));
              sink.showStatusHint('已悬停定位');
            }
          } else {
            feedback?.showReticle(sticky: false);
            sink.showStatusHint('已悬停定位');
          }
          break;
        }
        if (_effectivePreset == MacGesturePreset.directTouchScroll) {
          if (sink.isInRemoteRect(pos)) {
            feedback?.emitRipple(pos, kind: MacTouchRippleKind.leftTap);
            unawaited(runTapSequence(() => _performDirectTap(
                  pos,
                  downPos: track.downPosition,
                  forceMove: true,
                )));
          }
        } else {
          feedback?.showReticle(sticky: false);
          unawaited(
              runTapSequence(() => _performPulsedClick(MouseButtons.left)));
        }
        break;
      case MacGesturePhase.dragging:
        final fromMagnifier = _dragStartedFromMagnifier;
        final dragStart = _dragStartPos;
        final dragEnd = _dragLastValidPos ?? event.localPosition;
        final dragExtent = _dragMaxExtent;
        final isDirect = _effectivePreset == MacGesturePreset.directTouchScroll;
        _dragStartedFromMagnifier = false;
        _dragStartPos = null;
        _dragLastValidPos = null;
        _dragMaxExtent = 0.0;
        _releaseLeftButtonIfHeld();
        sink.showStatusHint(null);
        if (_effectivePreset == MacGesturePreset.enhancedTrackpad) {
          feedback?.showReticle(sticky: false);
        }
        if (fromMagnifier &&
            dragExtent >= kSelectionActionMenuMinDragDistance) {
          _presentSelectionActionsAfterDrag(
            isDirect: isDirect,
            start: dragStart,
            end: dragEnd,
            releaseTimestamp: event.timeStamp,
          );
        }
        break;
      case MacGesturePhase.scrolling:
        _clearRecentSelection();
        _startFlingFromTracker(track.velocityTracker);
        break;
      case MacGesturePhase.panningCanvas:
        _clearRecentSelection();
        break;
      case MacGesturePhase.cursorMoving:
        if (!_leftHold.virtualLeftButtonHeld) {
          if (_effectivePreset == MacGesturePreset.enhancedTrackpad) {
            feedback?.showReticle(sticky: false);
          } else if (feedback?.reticleVisible == true) {
            feedback?.hideReticle();
          }
        }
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
    bool forceMove = false,
  }) async {
    final shouldClick = !_leftHold.leftButtonHeld;
    final needsMove = forceMove || (localPosition - downPos).distance > 2.0;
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
    _ActivePointer? firstFinger;
    for (final p in _pointers.values) {
      if (p.pointer != event.pointer) {
        firstFinger = p;
        break;
      }
    }
    final isBounce = _phase == MacGesturePhase.twoFingerUndecided;
    if (_leftHold.virtualLeftButtonHeld) {
      // Never synthesize a right-click while the virtual Left button is held
      // for drag/selection; keep the drag cursor undisturbed.
      _suppressTwoFingerTap = true;
    } else if (isBounce) {
      // Only preserve tap eligibility across a genuinely brief bounce: if the
      // remaining finger already dragged past slop, or total/lift gap exceeded
      // tap limits, permanently suppress right-click for this cycle.
      final totalElapsed = event.timeStamp - _twoFingerDownTs;
      final liftGap = _twoFingerFirstUpTs != null
          ? event.timeStamp - _twoFingerFirstUpTs!
          : Duration.zero;
      if (_twoFingerMaxPostLiftDrift > kTwoFingerPostLiftDriftSlop ||
          totalElapsed < Duration.zero ||
          totalElapsed > kTwoFingerTapMaxDuration ||
          liftGap < Duration.zero ||
          liftGap > kTwoFingerLandingStaggerMaxDelay) {
        _suppressTwoFingerTap = true;
      }
    } else if (_phase == MacGesturePhase.singlePending ||
        _phase == MacGesturePhase.magnifierPreview) {
      _suppressTwoFingerTap = false;
    } else if (_phase == MacGesturePhase.panningCanvas ||
        _phase == MacGesturePhase.scrolling ||
        _phase == MacGesturePhase.cursorMoving) {
      // Allow natural asynchronous 2-finger landings (where finger 1 slid
      // slightly before finger 2 touched down), while still suppressing
      // accidental right-clicks after sustained 1-finger pan/scroll/cursor moves.
      if (firstFinger != null) {
        final f1Dist = (firstFinger.position - firstFinger.downPosition).distance;
        final f1Delay = event.timeStamp - firstFinger.downTimestamp;
        _suppressTwoFingerTap = !(f1Dist <= kTwoFingerLandingStaggerSlop &&
            f1Delay >= Duration.zero &&
            f1Delay <= kTwoFingerLandingStaggerMaxDelay);
      } else {
        _suppressTwoFingerTap = true;
      }
    } else {
      _suppressTwoFingerTap = true;
    }
    _auxSelectPointerId = null;
    _cancelHoldTimers();
    _cancelDwellSelectTimer();
    _stopEdgeAutoPan();
    _invalidateLocatingDirectMoves();
    _releaseLeftButtonIfHeld(interrupted: true);
    feedback?.clearHold();
    feedback?.updateDrag(null);
    feedback?.clearMagnifier();
    if (feedback?.reticleVisible == true && !_leftHold.virtualLeftButtonHeld) {
      feedback?.hideReticle();
    }
    if (_phase == MacGesturePhase.magnifierPreview ||
        _phase == MacGesturePhase.longPressArmed ||
        _phase == MacGesturePhase.magnifierLocating ||
        _phase == MacGesturePhase.dragging) {
      sink.showStatusHint(null);
    }

    _phase = MacGesturePhase.twoFingerUndecided;
    final preservedFirstStart = isBounce && firstFinger != null
        ? _twoFingerStartPos[firstFinger.pointer]
        : null;
    if (!isBounce) {
      _twoFingerDownTs = event.timeStamp;
      _twoFingerMaxPostLiftDrift = 0.0;
    }
    if (!isBounce || !_suppressTwoFingerTap) {
      _twoFingerFirstUpTs = null;
    }
    _twoFingerInitialFocal = _computeFocalPoint();
    _twoFingerLastFocal = _twoFingerInitialFocal;
    _twoFingerFirstPointerStartPos =
        preservedFirstStart ?? firstFinger?.position;
    _twoFingerSecondPointerStartPos = event.localPosition;
    _twoFingerInitialSpan = _computeTwoFingerSpan();
    _twoFingerLastSpan = _twoFingerInitialSpan;
    _remoteZoomAccum = 0.0;
    _resetScrollAxisState();
    _twoFingerStartPos
      ..clear()
      ..addEntries(_pointers.entries.map((e) {
        if (preservedFirstStart != null &&
            firstFinger != null &&
            e.key == firstFinger.pointer) {
          return MapEntry(e.key, preservedFirstStart);
        }
        return MapEntry(e.key, e.value.position);
      }));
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
      // Prevent fleshy two-finger tap-pad rolling (14-21px same-direction micro
      // shift during a tap) from prematurely locking into scroll/pan and eating
      // the two-finger right-click.
      if (intent == TwoFingerIntent.parallelDrag &&
          totalFocalDist < kTwoFingerTapSlop) {
        return;
      }
      _clearRecentSelection();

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
          if (_config.simultaneousPinchPan) {
            // Anchor scale at _twoFingerLastFocal BEFORE panning by focalDelta
            // so the remote point under F1 lands cleanly under F2 with zero
            // affine slip, and emit all non-zero focal deltas cleanly at 120-240Hz.
            if (_twoFingerLastSpan > 1.0 && span > 1.0) {
              final factor = span / _twoFingerLastSpan;
              if ((factor - 1.0).abs() > 0.0005) {
                sink.scaleCanvas(factor, _twoFingerLastFocal);
              }
            }
            if (focalDelta != Offset.zero) {
              sink.panCanvas(focalDelta);
            }
          } else if (_twoFingerLastSpan > 1.0 && span > 1.0) {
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

  Offset? _resolveTwoFingerDirectTapTarget(Duration timeStamp) {
    final snapped = _resolveSnappedSelectionRightTap(
      _twoFingerInitialFocal,
      timeStamp,
    );
    if (sink.isInRemoteRect(snapped) && !sink.isBlocked(snapped)) {
      return snapped;
    }
    final first = _twoFingerFirstPointerStartPos;
    if (first != null && sink.isInRemoteRect(first) && !sink.isBlocked(first)) {
      return first;
    }
    final second = _twoFingerSecondPointerStartPos;
    if (second != null &&
        sink.isInRemoteRect(second) &&
        !sink.isBlocked(second)) {
      return second;
    }
    return null;
  }

  void _onTwoFingerAllUp(Duration timeStamp) {
    if (_phase == MacGesturePhase.twoFingerUndecided) {
      final totalElapsed = timeStamp - _twoFingerDownTs;
      final overlapElapsed =
          (_twoFingerFirstUpTs ?? timeStamp) - _twoFingerDownTs;
      final withinTapDuration = totalElapsed >= Duration.zero &&
          (totalElapsed <= kTwoFingerTapMaxDuration ||
              (overlapElapsed >= Duration.zero &&
                  overlapElapsed <= kTwoFingerTapOverlapMaxDuration &&
                  totalElapsed <= kTwoFingerTapStaggeredMaxDuration));
      if (!_suppressTwoFingerTap &&
          !_leftHold.virtualLeftButtonHeld &&
          withinTapDuration &&
          _twoFingerMaxPostLiftDrift <= kTwoFingerPostLiftDriftSlop) {
        if (_effectivePreset == MacGesturePreset.directTouchScroll) {
          final targetPos = _resolveTwoFingerDirectTapTarget(timeStamp);
          if (targetPos != null) {
            sink.triggerHaptic(MacHapticType.light);
            feedback?.emitRipple(
              targetPos,
              kind: MacTouchRippleKind.rightTap,
            );
            unawaited(_performDirectRightTap(targetPos));
          }
        } else {
          _clearRecentSelection();
          sink.triggerHaptic(MacHapticType.light);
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
            await Future<void>.delayed(const Duration(milliseconds: 16));
          }
        }
        await _performPulsedClick(MouseButtons.right);
      });

  // --- Three-finger handling ---

  void _onThirdFingerDown(PointerDownEvent event) {
    _auxSelectPointerId = null;
    _cancelHoldTimers();
    _cancelDwellSelectTimer();
    _cancelAutoCopyTimer();
    _stopEdgeAutoPan();
    _clearRecentSelection();
    _invalidateLocatingDirectMoves();
    feedback?.clearHold();
    feedback?.updateDrag(null);
    feedback?.clearMagnifier();
    feedback?.clearSelectionMenu();
    if (feedback?.reticleVisible == true && !_leftHold.virtualLeftButtonHeld) {
      feedback?.hideReticle();
    }
    sink.showStatusHint(null);
    _releaseLeftButtonIfHeld(interrupted: true);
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

  void _moveCursorForMagnifier(Offset delta) {
    if (delta == Offset.zero) return;
    final gain = _config.trackpadSensitivity * kMagnifierPrecisionGain;
    // Stage 1 locating has no held mouse button: route through the sink's
    // per-frame coalescer directly (never acquiring `_leftHold._input` before
    // `ime.queue`, avoiding AB-BA lock inversion with mobile IME).
    unawaited(sink.moveCursorByDelta(delta * gain, isTouchMode: false));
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

  void _presentSelectionActionsAfterDrag({
    required bool isDirect,
    required Offset? start,
    required Offset end,
    required Duration releaseTimestamp,
  }) {
    final isMacPeer = shortcuts.isMac;
    final shouldAutoCopy =
        _config.autoCopyOnMagnifierSelectMacOs && isMacPeer;

    Offset? anchorPos;
    Offset? midpoint;
    double? topY;
    double? bottomY;
    if (isDirect) {
      final s = start ?? end;
      final mid = Offset((s.dx + end.dx) / 2, (s.dy + end.dy) / 2);
      midpoint = sink.isInRemoteRect(mid) ? mid : end;
      anchorPos = midpoint;
      topY = math.min(s.dy, end.dy);
      bottomY = math.max(s.dy, end.dy);
      _recentSelectionStart = s;
      _recentSelectionEnd = end;
      _recentSelectionMidpoint = midpoint;
      _recentSelectionEndedAt = releaseTimestamp;
    }

    feedback?.showSelectionMenu(
      MacSelectionActionMenuState(
        anchorLocalPos: anchorPos,
        selectionMidpoint: midpoint,
        selectionTopY: topY,
        selectionBottomY: bottomY,
        isDirectTouch: isDirect,
        isMacPeer: isMacPeer,
        autoCopied: shouldAutoCopy,
        autoDismiss: shouldAutoCopy
            ? kAutoCopiedMenuTimeout
            : kSelectionActionMenuTimeout,
      ),
    );

    if (shouldAutoCopy) {
      _cancelAutoCopyTimer();
      _autoCopyTimer = Timer(autoCopyDelay, () {
        _autoCopyTimer = null;
        unawaited(shortcuts.copy());
      });
    }
  }

  /// Resolves whether a direct-touch two-finger tap within 3 seconds of a
  /// magnifier selection drag should snap cleanly onto the selection midpoint.
  Offset _resolveSnappedSelectionRightTap(
    Offset focal,
    Duration timeStamp,
  ) {
    final mid = _recentSelectionMidpoint;
    final start = _recentSelectionStart;
    final end = _recentSelectionEnd;
    final endedAt = _recentSelectionEndedAt;
    _clearRecentSelection();
    if (mid == null || start == null || end == null || endedAt == null) {
      return focal;
    }
    final elapsed = timeStamp - endedAt;
    if (elapsed < Duration.zero || elapsed > kSelectionRightTapSnapWindow) {
      return focal;
    }
    final dist = distanceToSelectionBounds(focal, start, end);
    if (dist <= kSelectionRightTapSnapRadius && sink.isInRemoteRect(mid)) {
      return mid;
    }
    return focal;
  }

  Future<void> triggerSelectionCopy() {
    _cancelAutoCopyTimer();
    _clearRecentSelection();
    feedback?.clearSelectionMenu();
    return shortcuts.copy();
  }

  Future<void> triggerSelectionPaste() {
    _cancelAutoCopyTimer();
    _clearRecentSelection();
    feedback?.clearSelectionMenu();
    return shortcuts.paste();
  }

  Future<void> triggerSelectionCut() {
    _cancelAutoCopyTimer();
    _clearRecentSelection();
    feedback?.clearSelectionMenu();
    return shortcuts.cut();
  }

  Future<void> triggerSelectionRightClick(Offset? localPosition) {
    _cancelAutoCopyTimer();
    _clearRecentSelection();
    feedback?.clearSelectionMenu();
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('右键');
    if (localPosition != null && sink.isInRemoteRect(localPosition)) {
      feedback?.emitRipple(localPosition, kind: MacTouchRippleKind.rightTap);
      return _performDirectRightTap(localPosition);
    }
    return _performPulsedClick(MouseButtons.right);
  }

  void _cancelAutoCopyTimer() {
    _autoCopyTimer?.cancel();
    _autoCopyTimer = null;
  }

  void _clearRecentSelection() {
    _recentSelectionStart = null;
    _recentSelectionEnd = null;
    _recentSelectionMidpoint = null;
    _recentSelectionEndedAt = null;
  }

  void _cancelHoldTimers() {
    _magnifierPreviewTimer?.cancel();
    _magnifierPreviewTimer = null;
    _longPressTimer?.cancel();
    _longPressTimer = null;
  }

  void _cancelDwellSelectTimer() {
    _dwellSelectTimer?.cancel();
    _dwellSelectTimer = null;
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

  void handleLifecycleInactive() {
    stopFling();
    _cancelAutoCopyTimer();
    _clearRecentSelection();
    _pointers.clear();
    if (_leftButtonHeld) {
      _leftButtonHeld = false;
    }
    _leftHold.forceReleaseLeftHold(MacLeftHolder.canvasDrag, sink);
    feedback?.clearMagnifier();
    feedback?.clearSelectionMenu();
    sink.showStatusHint(null);
    _resetGestureCycle();
  }

  void _updateEdgeAutoPan(Offset pos) {
    final viewport = viewportSizeProvider?.call();
    final isZoomed = isCanvasZoomedProvider?.call() ?? false;
    if (viewport == null ||
        viewport.isEmpty ||
        !isZoomed ||
        sink.isCanvasLocked) {
      _stopEdgeAutoPan();
      return;
    }
    const edgeMargin = 38.0;
    final nearEdge = pos.dx < edgeMargin ||
        pos.dx > viewport.width - edgeMargin ||
        pos.dy < edgeMargin ||
        pos.dy > viewport.height - edgeMargin;
    if (!nearEdge) {
      _stopEdgeAutoPan();
      return;
    }
    _edgeAutoPanTouchPos = pos;
    _edgeAutoPanTimer ??= Timer.periodic(kFlingFrameDuration, (_) {
      final p = _edgeAutoPanTouchPos;
      final vp = viewportSizeProvider?.call();
      if (p == null ||
          vp == null ||
          vp.isEmpty ||
          _phase != MacGesturePhase.dragging ||
          !_leftHold.canvasDragHeld ||
          sink.isCanvasLocked ||
          !(isCanvasZoomedProvider?.call() ?? false)) {
        _stopEdgeAutoPan();
        return;
      }
      const maxSpeed = 10.0;
      double dx = 0;
      double dy = 0;
      if (p.dx < edgeMargin) {
        dx = maxSpeed * ((edgeMargin - p.dx) / edgeMargin).clamp(0.15, 1.0);
      } else if (p.dx > vp.width - edgeMargin) {
        dx = -maxSpeed *
            ((p.dx - (vp.width - edgeMargin)) / edgeMargin).clamp(0.15, 1.0);
      }
      if (p.dy < edgeMargin) {
        dy = maxSpeed * ((edgeMargin - p.dy) / edgeMargin).clamp(0.15, 1.0);
      } else if (p.dy > vp.height - edgeMargin) {
        dy = -maxSpeed *
            ((p.dy - (vp.height - edgeMargin)) / edgeMargin).clamp(0.15, 1.0);
      }
      if (dx == 0 && dy == 0) {
        _stopEdgeAutoPan();
        return;
      }
      final panDelta = Offset(dx, dy);
      sink.panCanvas(panDelta);
      _dragMaxExtent += panDelta.distance;
      if (sink.isInRemoteRect(p)) {
        _leftHold.moveHeldCursorToLocal(sink, p);
      }
    });
  }

  void _stopEdgeAutoPan() {
    _edgeAutoPanTimer?.cancel();
    _edgeAutoPanTimer = null;
    _edgeAutoPanTouchPos = null;
  }

  void _resetGestureCycle() {
    _cancelHoldTimers();
    _cancelDwellSelectTimer();
    _stopEdgeAutoPan();
    _invalidateLocatingDirectMoves();
    _releaseLeftButtonIfHeld();
    feedback?.clearHold();
    feedback?.updateDrag(null);
    feedback?.clearMagnifier();
    _phase = MacGesturePhase.idle;
    _activeGesturePreset = null;
    _activeDirectTouchMagnifier = null;
    _suppressTwoFingerTap = false;
    _maxPointersInGesture = 0;
    _isSecondTapCandidate = false;
    _gestureBlocked = false;
    _dragStartedFromMagnifier = false;
    _dragStartPos = null;
    _dragLastValidPos = null;
    _dragMaxExtent = 0.0;
    _twoFingerFirstUpTs = null;
    _twoFingerFirstPointerStartPos = null;
    _twoFingerSecondPointerStartPos = null;
    _twoFingerMaxPostLiftDrift = 0.0;
    _twoFingerStartPos.clear();
    _twoFingerFocalVelocity = null;
    _threeFingerTriggered = false;
    _magnifierPreviewPos = null;
    _longPressArmedPos = null;
    _dwellAnchorPos = null;
    _primaryMagnifierPointerId = null;
    _auxSelectPointerId = null;
    _scrollAxisLock = _ScrollAxisLock.none;
    _scrollAccumX = 0.0;
    _scrollAccumY = 0.0;
  }
}

/// Pure distance from [point] to the axis-aligned bounding box spanned by
/// [start] and [end]. Returns `0.0` when [point] lies inside the box.
double distanceToSelectionBounds(Offset point, Offset start, Offset end) {
  final minX = math.min(start.dx, end.dx);
  final maxX = math.max(start.dx, end.dx);
  final minY = math.min(start.dy, end.dy);
  final maxY = math.max(start.dy, end.dy);
  final dx = point.dx < minX
      ? minX - point.dx
      : (point.dx > maxX ? point.dx - maxX : 0.0);
  final dy = point.dy < minY
      ? minY - point.dy
      : (point.dy > maxY ? point.dy - maxY : 0.0);
  return math.sqrt(dx * dx + dy * dy);
}
