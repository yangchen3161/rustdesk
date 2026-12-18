import 'dart:async';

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

enum MacMagnifierMode {
  /// Stage 1: white loupe for precision cursor positioning (left button NOT held).
  locating,

  /// Stage 2: blue loupe with left button held for precise character/region selection.
  selecting,
}

class MacMagnifierState {
  final MacMagnifierMode mode;

  /// Screen-local finger anchor in direct-touch mode; `null` in trackpad /
  /// virtual-mouse modes where the loupe follows the remote cursor position.
  final Offset? anchorLocalPos;
  final bool isDirectTouch;

  /// True after 420ms stationary hold while lifting still emits right-click.
  final bool rightClickReady;

  const MacMagnifierState({
    required this.mode,
    required this.anchorLocalPos,
    required this.isDirectTouch,
    this.rightClickReady = false,
  });

  bool get isSelecting => mode == MacMagnifierMode.selecting;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is MacMagnifierState &&
          other.mode == mode &&
          other.anchorLocalPos == anchorLocalPos &&
          other.isDirectTouch == isDirectTouch &&
          other.rightClickReady == rightClickReady);

  @override
  int get hashCode =>
      Object.hash(mode, anchorLocalPos, isDirectTouch, rightClickReady);
}

/// Ephemeral floating action pill shown right above a completed magnifier
/// drag-selection so users can Copy / Paste / Cut / Right-click in 1 tap
/// without needing to aim a two-finger tap onto a tiny line of selected text.
@immutable
class MacSelectionActionMenuState {
  /// Screen-local anchor X/Y in direct-touch mode; `null` in trackpad mode
  /// where the pill follows the remote cursor offset.
  final Offset? anchorLocalPos;

  /// Exact screen-local midpoint of the selection in direct-touch mode used
  /// when the user taps the pill's Right-click action.
  final Offset? selectionMidpoint;
  final double? selectionTopY;
  final double? selectionBottomY;
  final bool isDirectTouch;
  final bool isMacPeer;
  final bool autoCopied;
  final Duration autoDismiss;

  const MacSelectionActionMenuState({
    required this.anchorLocalPos,
    required this.selectionMidpoint,
    this.selectionTopY,
    this.selectionBottomY,
    required this.isDirectTouch,
    required this.isMacPeer,
    this.autoCopied = false,
    this.autoDismiss = const Duration(seconds: 4),
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is MacSelectionActionMenuState &&
          other.anchorLocalPos == anchorLocalPos &&
          other.selectionMidpoint == selectionMidpoint &&
          other.selectionTopY == selectionTopY &&
          other.selectionBottomY == selectionBottomY &&
          other.isDirectTouch == isDirectTouch &&
          other.isMacPeer == isMacPeer &&
          other.autoCopied == autoCopied &&
          other.autoDismiss == autoDismiss);

  @override
  int get hashCode => Object.hash(
        anchorLocalPos,
        selectionMidpoint,
        selectionTopY,
        selectionBottomY,
        isDirectTouch,
        isMacPeer,
        autoCopied,
        autoDismiss,
      );
}

// One native down/up pair. Teardown can interrupt its pulse or wait directly
// for an in-flight down, even when cursor motion is blocking the input queue.
class _NativeButtonPress {
  final MouseButtons button;
  final MacGestureActionSink? sink;
  final int pressEpoch;
  Duration minHoldDuration = Duration.zero;
  MacLeftHolder? pulseOwner;
  final _downReady = Completer<void>();
  final _heldFor = WidgetsBinding.instance.samplingClock.stopwatch();
  Completer<void>? _pulse;
  Timer? _timer;
  Future<void>? _up;
  bool _ending = false;

  _NativeButtonPress(this.button, this.sink, {this.pressEpoch = 0});

  bool get hasPendingPulse =>
      pulseOwner != null && _heldFor.elapsed < minHoldDuration;
  bool get isPulsing => _pulse != null && !_pulse!.isCompleted;

  Future<void> down() async {
    try {
      final target = sink;
      if (target != null) await target.mouseDown(button);
      _heldFor.start();
    } finally {
      _downReady.complete();
    }
  }

  Future<void> release(Duration minimum,
      [MacGestureActionSink? fallback, bool flushMotion = true]) async {
    if (_up != null) return _up!;
    final remaining = minimum - _heldFor.elapsed;
    if (isPulsing) {
      await _pulse!.future;
    } else if (!_ending && remaining > Duration.zero) {
      final pulse = _pulse = Completer<void>();
      _timer = Timer(remaining, pulse.complete);
      await pulse.future;
    }
    final target = sink ?? fallback;
    if (flushMotion &&
        !_ending &&
        button == MouseButtons.left &&
        target is FfiMacGestureActionSink) {
      final motion = target.flushCursorMoves();
      if (motion != null) await motion;
    }
    await _sendUp(target);
  }

  void interruptPulse() {
    _ending = true;
    _timer?.cancel();
    final pulse = _pulse;
    if (pulse != null && !pulse.isCompleted) pulse.complete();
  }

  Future<void> endNow([MacGestureActionSink? fallback]) {
    _ending = true;
    _timer?.cancel();
    final pulse = _pulse;
    if (pulse != null && !pulse.isCompleted) pulse.complete();
    final target = sink ?? fallback;
    if (!_downReady.isCompleted) {
      return _downReady.future.then((_) => _sendUp(target));
    }
    return _sendUp(target);
  }

  Future<void> _sendUp(MacGestureActionSink? target) {
    if (target == null) return Future<void>.value();
    return _up ??=
        button == MouseButtons.left && target is FfiMacGestureActionSink
            ? target.sendLeftUp()
            : target.mouseUp(button);
  }
}

class _LeftHoldToken {
  final MacLeftHolder holder;
  final MacGestureActionSink? sink;
  final Offset? dragOrigin;
  final int pressEpoch;
  bool canceled = false;
  bool teardown = false;
  bool enteredNative = false;
  bool released = false;
  Duration minHoldDuration = Duration.zero;

  _LeftHoldToken(this.holder, this.sink, this.dragOrigin, this.pressEpoch);
}

class _RightHoldToken {
  _NativeButtonPress? native;
  bool teardown = false;
}

class _HeldCursorMove {
  final MacGestureActionSink sink;
  final bool absolute;
  final _LeftHoldToken? token;
  final Object? cancelTag;
  bool Function()? isCanceled;
  Offset offset;

  _HeldCursorMove(
    this.sink,
    this.offset,
    this.absolute,
    this.token,
    this.cancelTag,
    this.isCanceled,
  );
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
/// - Touch-and-hold charging ring before right-click / drag-select activates
/// - Dragging halo during long-press drag-select and tap-and-drag
/// - On-demand iPadOS-style frosted dot reticle during
///   capsule one-handed trackpad or enhanced trackpad cursor motion
class MacTouchFeedbackBus extends ChangeNotifier {
  static final MacTouchFeedbackBus instance = MacTouchFeedbackBus();

  static const Duration kRippleDuration = Duration(milliseconds: 220);
  static const Duration kReticleIdleFadeDelay = Duration(milliseconds: 1400);

  final List<MacTouchRipple> _ripples = [];
  Offset? _holdOrigin;
  DateTime? _holdStartedAt;
  bool _holdArmed = false;
  Offset? _dragPosition;
  MacMagnifierState? _magnifier;
  MacSelectionActionMenuState? _selectionMenu;
  Rect? virtualMouseAvoidRect;
  bool _reticleVisible = false;
  bool _reticleSticky = false;
  final _input = MacInputQueue();
  // Pointer events update active holders immediately. Each token takes and
  // releases its share of the native button only when its FIFO job runs.
  final _activeHoldTokens = <MacLeftHolder, _LeftHoldToken>{};
  final _queuedTokens = <_LeftHoldToken>{};
  final _nativeLeftTokens = <_LeftHoldToken>{};
  int _pressEpoch = 0;
  _NativeButtonPress? _nativeLeft;
  _HeldCursorMove? _pendingMove;
  FfiMacGestureActionSink? _activeMovingSink;

  _RightHoldToken? _activeRightToken;
  final _queuedRightTokens = <_RightHoldToken>{};

  final _queuedMiddleTokens = <_RightHoldToken>{};

  Timer? _reticleFadeTimer;

  List<MacTouchRipple> get ripples => List.unmodifiable(_ripples);
  Offset? get holdOrigin => _holdOrigin;
  DateTime? get holdStartedAt => _holdStartedAt;
  bool get holdArmed => _holdArmed;
  Offset? get dragPosition => _dragPosition;
  MacMagnifierState? get magnifier => _magnifier;
  MacSelectionActionMenuState? get selectionMenu => _selectionMenu;
  bool get reticleVisible => _reticleVisible;
  bool get virtualLeftButtonHeld =>
      _activeHoldTokens.containsKey(MacLeftHolder.virtualLeft);
  bool get canvasDragHeld =>
      _activeHoldTokens.containsKey(MacLeftHolder.canvasDrag);
  bool get leftButtonHeld => _activeHoldTokens.isNotEmpty;
  int get leftPressEpoch => _pressEpoch;
  bool get hasPendingLeftInput => _input.isBusy;
  bool get virtualRightButtonActive =>
      _activeRightToken != null ||
      _queuedRightTokens.any((token) => !token.teardown);
  bool get virtualMiddleButtonActive =>
      _queuedMiddleTokens.any((token) => !token.teardown);

  Future<void> _queueForSink(
      MacGestureActionSink? sink, Future<void> Function() action) {
    if (sink is FfiMacGestureActionSink &&
        sink.runtimeType == FfiMacGestureActionSink) {
      return sink.runSerializedWithIme(() => queueLeftInput(action));
    }
    return queueLeftInput(action);
  }

  bool acquireLeftHold(MacLeftHolder holder, MacGestureActionSink? sink,
      {Offset? dragOrigin}) {
    if (_activeHoldTokens.containsKey(holder)) return false;
    final first = _activeHoldTokens.isEmpty;
    if (first) _pressEpoch++;
    final token = _LeftHoldToken(holder, sink, dragOrigin, _pressEpoch);
    _activeHoldTokens[holder] = token;
    _queuedTokens.add(token);
    // An external hold is already down. Joining it on an idle queue needs
    // no native call before the first relative cursor update.
    final external = _activeHoldTokens[MacLeftHolder.virtualLeft];
    if (sink == null ||
        (external != null &&
            external.sink == null &&
            dragOrigin == null &&
            !_input.isBusy)) {
      unawaited(_joinNativeLeft(token));
    } else {
      unawaited(_queueForSink(sink, () => _enterLeftToken(token)));
    }
    notifyListeners();
    return first;
  }

  Future<void> _enterLeftToken(_LeftHoldToken token) async {
    if (token.holder == MacLeftHolder.virtualLeft) await Future<void>.value();
    if (!token.canceled && token.dragOrigin != null) {
      final positioned = await token.sink!.moveCursorToLocal(token.dragOrigin!);
      if (!positioned) token.canceled = true;
    }
    if (token.canceled) {
      _queuedTokens.remove(token);
      if (identical(_activeHoldTokens[token.holder], token)) {
        _activeHoldTokens.remove(token.holder);
        if (identical(_pendingMove?.token, token)) _pendingMove = null;
        notifyListeners();
      }
      return;
    }
    await _joinNativeLeft(token);
  }

  Future<void> _joinNativeLeft(_LeftHoldToken token) {
    token.enteredNative = true;
    _nativeLeftTokens.add(token);
    if (_nativeLeft != null) return Future<void>.value();
    final press = _nativeLeft = _NativeButtonPress(MouseButtons.left, token.sink,
        pressEpoch: token.pressEpoch);
    return press.down();
  }

  bool releaseLeftHold(MacLeftHolder holder, MacGestureActionSink? sink,
      {Duration minHoldDuration = Duration.zero,
      bool cancelUnstarted = false}) {
    final token = _activeHoldTokens.remove(holder);
    if (token == null) return false;
    token.minHoldDuration = minHoldDuration;
    if (cancelUnstarted && !token.enteredNative) token.canceled = true;
    final last = _activeHoldTokens.isEmpty;
    if (last) {
      unawaited(_activeMovingSink?.flushCursorMoves());
      if (_magnifier?.isSelecting == true) {
        _magnifier = null;
      }
    }
    unawaited(_queueForSink(sink, () => _exitLeftToken(token, sink)));
    notifyListeners();
    return last;
  }

  bool cancelLeftHold(MacLeftHolder holder, [MacGestureActionSink? sink]) {
    final token = _activeHoldTokens.remove(holder);
    if (token == null) return false;
    _markLeftTeardown(token);
    if (token.pressEpoch == _nativeLeft?.pressEpoch) {
      _maybeFastReleaseNativeLeft(sink);
    }
    if (_activeHoldTokens.isEmpty && _magnifier?.isSelecting == true) {
      _magnifier = null;
    }
    unawaited(_queueForSink(sink, () => _exitLeftToken(token, sink)));
    notifyListeners();
    return _activeHoldTokens.isEmpty;
  }

  void forceReleaseLeftHold(MacLeftHolder holder,
      [MacGestureActionSink? sink]) {
    final active = _activeHoldTokens.remove(holder);
    final virtualEpoch =
        _activeHoldTokens[MacLeftHolder.virtualLeft]?.pressEpoch;
    for (final token in _queuedTokens.where((t) => t.holder == holder)) {
      // A normal canvas lift has already committed its last move. Keep it
      // when the overlay is still holding the same native button down.
      _markLeftTeardown(token,
          keepMotion: token != active &&
              token.enteredNative &&
              token.pressEpoch == virtualEpoch);
    }
    _maybeFastReleaseNativeLeft(sink, teardownHolder: holder);
    final clearedMagnifier =
        _activeHoldTokens.isEmpty && _magnifier?.isSelecting == true;
    if (clearedMagnifier) {
      _magnifier = null;
    }
    if (active != null) {
      unawaited(_queueForSink(sink, () => _exitLeftToken(active, sink)));
      notifyListeners();
    } else if (clearedMagnifier) {
      notifyListeners();
    }
  }

  void _markLeftTeardown(_LeftHoldToken token, {bool keepMotion = false}) {
    token.teardown = true;
    if (!keepMotion) token.canceled = true;
    if (identical(_pendingMove?.token, token)) _pendingMove = null;
  }

  void _maybeFastReleaseNativeLeft(MacGestureActionSink? fallback,
      {MacLeftHolder? teardownHolder}) {
    final press = _nativeLeft;
    if (press == null) return;
    // Canceling one pointer cannot revoke a pulse committed by an earlier tap.
    final revokedPulse =
        teardownHolder != null && press.pulseOwner == teardownHolder;
    if (revokedPulse) {
      press.minHoldDuration = Duration.zero;
      press.pulseOwner = null;
    }
    if (_activeHoldTokens.values.any((t) => t.pressEpoch == press.pressEpoch) ||
        _nativeLeftTokens.any((t) => !t.teardown) ||
        _queuedTokens.any((t) =>
            t.pressEpoch == press.pressEpoch &&
            !t.canceled &&
            !t.teardown &&
            !t.released &&
            !(revokedPulse && press.isPulsing))) {
      return;
    }
    _activeMovingSink?.discardPendingCursorMove();
    for (final token in _nativeLeftTokens) {
      token.released = true;
    }
    _nativeLeftTokens.clear();
    if (press.hasPendingPulse) {
      unawaited(press.release(press.minHoldDuration, fallback, false));
    } else {
      unawaited(press.endNow(fallback));
    }
  }

  Future<void> _exitLeftToken(
      _LeftHoldToken token, MacGestureActionSink? fallback) async {
    try {
      if (!token.enteredNative) return;
      _nativeLeftTokens.remove(token);
      final press = _nativeLeft;
      if (press == null) return;
      if (!token.teardown && token.minHoldDuration > press.minHoldDuration) {
        press.minHoldDuration = token.minHoldDuration;
        press.pulseOwner = token.holder;
      }
      if (_nativeLeftTokens.isNotEmpty) return;
      try {
        if (token.teardown && !press.hasPendingPulse) {
          await press.endNow(fallback);
        } else {
          await press.release(
              press.minHoldDuration, token.sink == null ? null : fallback);
        }
      } finally {
        _nativeLeft = null;
      }
    } finally {
      token.released = true;
      _queuedTokens.remove(token);
    }
  }

  Future<T> queueLeftInput<T>(FutureOr<T> Function() send) {
    _pendingMove = null;
    return _input.run(send);
  }

  void acquireRightHold(MacGestureActionSink sink) {
    if (_activeRightToken != null) return;
    final token = _activeRightToken = _RightHoldToken();
    _queuedRightTokens.add(token);
    unawaited(queueLeftInput(() async {
      await Future<void>.value();
      if (token.teardown) return;
      final press = token.native = _NativeButtonPress(MouseButtons.right, sink);
      await press.down();
    }));
    notifyListeners();
  }

  Future<void> releaseRightHold({Duration minHoldDuration = Duration.zero}) {
    final token = _activeRightToken;
    if (token == null) return Future<void>.value();
    _activeRightToken = null;
    return queueLeftInput(() async {
      try {
        await token.native?.release(minHoldDuration);
      } finally {
        _queuedRightTokens.remove(token);
        notifyListeners();
      }
    });
  }

  void cancelRightHold() {
    final token = _activeRightToken;
    if (token == null) return;
    token.teardown = true;
    unawaited(token.native?.endNow());
    unawaited(releaseRightHold());
  }

  void forceReleaseRightHold() {
    for (final token in _queuedRightTokens) {
      token.teardown = true;
      unawaited(token.native?.endNow());
    }
    unawaited(releaseRightHold());
  }

  /// Sends an atomic middle-button click (`down` -> minHoldDuration -> `up`)
  /// serialized with IME + cursor motion (same `ime.queue` -> `_input` order as
  /// left holds), while remaining abortable via [forceReleaseMiddleHold].
  Future<void> tapMiddle(
    MacGestureActionSink sink, {
    Duration minHoldDuration = Duration.zero,
  }) {
    final token = _RightHoldToken();
    _queuedMiddleTokens.add(token);
    notifyListeners();
    return _queueForSink(sink, () async {
      try {
        await Future<void>.value();
        if (token.teardown) return;
        final press =
            token.native = _NativeButtonPress(MouseButtons.wheel, sink);
        try {
          await press.down();
        } finally {
          if (token.teardown) {
            await press.endNow();
          } else {
            await press.release(minHoldDuration);
          }
        }
      } finally {
        _queuedMiddleTokens.remove(token);
        notifyListeners();
      }
    });
  }

  void forceReleaseMiddleHold() {
    for (final token in _queuedMiddleTokens) {
      token.teardown = true;
      token.native?.interruptPulse();
    }
  }

  void moveHeldCursor(MacGestureActionSink sink, Offset delta,
          {bool bindHold = true,
          Object? cancelTag,
          bool Function()? isCanceled}) =>
      _queueCursorMove(sink, delta,
          absolute: false,
          bindHold: bindHold,
          cancelTag: cancelTag,
          isCanceled: isCanceled);

  void moveHeldCursorToLocal(MacGestureActionSink sink, Offset position) {
    if (canvasDragHeld) _queueCursorMove(sink, position, absolute: true);
  }

  /// Coalesced absolute cursor move for non-FFI/test sinks when positioning
  /// without holding a mouse button (FFI sinks route locating moves directly
  /// on the outer IME queue to avoid `_input -> ime.queue` lock inversion).
  void moveCursorToLocalCoalesced(
    MacGestureActionSink sink,
    Offset position, {
    Object? cancelTag,
    bool Function()? isCanceled,
  }) =>
      _queueCursorMove(
        sink,
        position,
        absolute: true,
        bindHold: false,
        cancelTag: cancelTag,
        isCanceled: isCanceled,
      );

  void _queueCursorMove(MacGestureActionSink sink, Offset offset,
      {required bool absolute,
      bool bindHold = true,
      Object? cancelTag,
      bool Function()? isCanceled}) {
    final token = bindHold
        ? (_activeHoldTokens[MacLeftHolder.canvasDrag] ??
            _activeHoldTokens[MacLeftHolder.virtualLeft])
        : null;
    final pending = _pendingMove;
    if (pending != null &&
        identical(pending.sink, sink) &&
        identical(pending.token, token) &&
        pending.cancelTag == cancelTag &&
        pending.absolute == absolute) {
      pending.offset = absolute ? offset : pending.offset + offset;
      pending.isCanceled = isCanceled;
      return;
    }
    final move =
        _HeldCursorMove(sink, offset, absolute, token, cancelTag, isCanceled);
    _pendingMove = move;
    unawaited(_input.run<void>(() async {
      if (identical(_pendingMove, move)) _pendingMove = null;
      if (move.isCanceled?.call() == true) return;
      if (token != null &&
          (token.canceled || token.released || !token.enteredNative)) return;
      if (absolute) {
        if (token == null || _nativeLeft != null) {
          await sink.moveCursorToLocal(move.offset);
        }
        return;
      }
      final frameSink = sink is FfiMacGestureActionSink ? sink : null;
      _activeMovingSink = frameSink;
      try {
        final moved = sink.moveCursorByDelta(move.offset, isTouchMode: false);
        if (token == null ||
            !identical(token, _activeHoldTokens[token.holder])) {
          unawaited(frameSink?.flushCursorMoves());
        }
        await moved;
      } finally {
        _activeMovingSink = null;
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

  bool get needsContinuousAnimation => _ripples.isNotEmpty;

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

  void updateMagnifier(MacMagnifierState? next) {
    final hadMenu = next != null && _selectionMenu != null;
    if (hadMenu) {
      _selectionMenu = null;
    }
    if (_magnifier == next && !hadMenu) return;
    _magnifier = next;
    notifyListeners();
  }

  void clearMagnifier() => updateMagnifier(null);

  void showSelectionMenu(MacSelectionActionMenuState state) {
    _selectionMenu = state;
    notifyListeners();
  }

  void clearSelectionMenu() {
    if (_selectionMenu == null) return;
    _selectionMenu = null;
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
    _magnifier = null;
    _selectionMenu = null;
    _reticleVisible = false;
    _reticleSticky = false;
    // The canvas resets these visuals on disposal. Its sibling overlay can
    // still own a real press and will release it on pointer up or disposal.
    final external = _activeHoldTokens[MacLeftHolder.virtualLeft];
    if (external != null && external.sink == null) {
      _activeHoldTokens.remove(MacLeftHolder.virtualLeft);
      _queuedTokens.remove(external);
      _nativeLeftTokens.remove(external);
      if (_nativeLeftTokens.isEmpty && _nativeLeft?.sink == null) {
        _nativeLeft = null;
      }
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
  late final AnimationController _ticker;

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

  @override
  void didUpdateWidget(covariant MacTouchVisualOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.bus, widget.bus)) {
      (oldWidget.bus ?? MacTouchFeedbackBus.instance)
          .removeListener(_onBusChanged);
      _bus.addListener(_onBusChanged);
      _syncTickerState();
    }
    if (!identical(oldWidget.configStore, widget.configStore)) {
      (oldWidget.configStore ?? MacGestureConfigStore.instance)
          .removeListener(_onStateChanged);
      _store.addListener(_onStateChanged);
    }
    if (!identical(oldWidget.ffi, widget.ffi)) {
      oldWidget.ffi.cursorModel.removeListener(_onCursorOrCanvasChanged);
      oldWidget.ffi.canvasModel.removeListener(_onCursorOrCanvasChanged);
      widget.ffi.cursorModel.addListener(_onCursorOrCanvasChanged);
      widget.ffi.canvasModel.addListener(_onCursorOrCanvasChanged);
    }
  }

  void _syncTickerState() {
    final hasRipples = _bus.ripples.isNotEmpty;
    if (hasRipples) {
      if (!_ticker.isAnimating) {
        _ticker.repeat();
      }
      return;
    }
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
    if (!_bus.reticleVisible) {
      return;
    }
    setState(() {});
  }

  @override
  void dispose() {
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
              magnifier:
                  cfg.isDirectTouchMagnifierActive ? _bus.magnifier : null,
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
  final MacMagnifierState? magnifier;
  final DateTime now;

  _MacTouchFeedbackPainter({
    required this.ripples,
    required this.holdOrigin,
    required this.holdStartedAt,
    required this.holdArmed,
    required this.dragPosition,
    this.magnifier,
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

    // 2. Subtle touch halo under finger during magnifier cursor-locating
    // (no progress bar or sweeping ring per UX design).
    if (magnifier != null &&
        magnifier!.isDirectTouch &&
        magnifier!.anchorLocalPos != null &&
        !magnifier!.isSelecting) {
      final pos = magnifier!.anchorLocalPos!;
      canvas.drawCircle(
        pos,
        16.0,
        Paint()
          ..color = Colors.white.withOpacity(0.14)
          ..style = PaintingStyle.fill,
      );
      canvas.drawCircle(
        pos,
        16.0,
        Paint()
          ..color = Colors.white.withOpacity(0.72)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6,
      );
    } else if (holdOrigin != null && holdArmed && magnifier == null) {
      // Letterbox / fallback stationary right-click ready halo (no progress arc).
      canvas.drawCircle(
        holdOrigin!,
        20.0,
        Paint()
          ..color = Colors.lightBlueAccent.withOpacity(0.82)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.4,
      );
    }

    // 3. Dragging halo during Stage 2 blue selection and tap-and-drag.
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
  }

  @override
  bool shouldRepaint(covariant _MacTouchFeedbackPainter oldDelegate) {
    if (ripples.isNotEmpty || oldDelegate.ripples.isNotEmpty) {
      return true;
    }
    return oldDelegate.holdOrigin != holdOrigin ||
        oldDelegate.holdArmed != holdArmed ||
        oldDelegate.dragPosition != dragPosition ||
        oldDelegate.magnifier != magnifier;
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
