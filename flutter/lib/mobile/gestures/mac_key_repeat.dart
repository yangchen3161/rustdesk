import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Default initial hold delay before a repeatable key starts auto-repeating.
const Duration kMacKeyRepeatInitialDelay = Duration(milliseconds: 400);

/// Default Stage 1 steady repeat interval (~13.3 keys/sec).
const Duration kMacKeyRepeatSteadyInterval = Duration(milliseconds: 75);

/// Total continuous hold duration after which accelerated keys enter Stage 2.
const Duration kMacKeyRepeatAccelerationThreshold =
    Duration(milliseconds: 1200);

/// Stage 2 accelerated repeat interval for Backspace (~22.2 keys/sec).
const Duration kMacKeyRepeatAcceleratedInterval = Duration(milliseconds: 45);

/// Ergonomic hit-slop (in logical pixels) around a repeatable key's bounding
/// box so minor thumb tremor does not cancel repeat, while sliding off cancels
/// immediately.
const double kMacKeyRepeatHitSlop = 12.0;

/// Pressed keycap fill color shown while a repeatable key is held down.
const Color kMacKeyRepeatPressedColor = Color(0xFF3B4050);

/// Timing profile governing long-press auto-repeat for a virtual key.
@immutable
class MacKeyRepeatProfile {
  final Duration initialDelay;
  final Duration repeatInterval;
  final Duration? acceleratedAfter;
  final Duration? acceleratedInterval;

  const MacKeyRepeatProfile({
    required this.initialDelay,
    required this.repeatInterval,
    this.acceleratedAfter,
    this.acceleratedInterval,
  }) : assert(
          (acceleratedAfter == null) == (acceleratedInterval == null),
          'acceleratedAfter and acceleratedInterval must both be set or both be null',
        );

  bool get hasAcceleration =>
      acceleratedAfter != null && acceleratedInterval != null;

  /// Returns the interval to wait after a repeat tick at [heldFor] total hold
  /// duration.
  Duration intervalForHoldDuration(Duration heldFor) {
    final threshold = acceleratedAfter;
    final fastInterval = acceleratedInterval;
    if (threshold != null && fastInterval != null && heldFor >= threshold) {
      return fastInterval;
    }
    return repeatInterval;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is MacKeyRepeatProfile &&
        other.initialDelay == initialDelay &&
        other.repeatInterval == repeatInterval &&
        other.acceleratedAfter == acceleratedAfter &&
        other.acceleratedInterval == acceleratedInterval;
  }

  @override
  int get hashCode => Object.hash(
        initialDelay,
        repeatInterval,
        acceleratedAfter,
        acceleratedInterval,
      );
}

/// Two-stage accelerated profile for Backspace (`VK_BACK`):
/// - Press #1 fires immediately on pointer down.
/// - Repeats after 400ms at 75ms steady cadence.
/// - After 1200ms total hold, accelerates to 45ms.
const MacKeyRepeatProfile kMacBackspaceRepeatProfile = MacKeyRepeatProfile(
  initialDelay: kMacKeyRepeatInitialDelay,
  repeatInterval: kMacKeyRepeatSteadyInterval,
  acceleratedAfter: kMacKeyRepeatAccelerationThreshold,
  acceleratedInterval: kMacKeyRepeatAcceleratedInterval,
);

/// Single-stage steady profile for Delete, Space, and Arrow keys:
/// - Press #1 fires immediately on pointer down.
/// - Repeats after 400ms at 75ms steady cadence (no fast stage to prevent
///   overshoot).
const MacKeyRepeatProfile kMacSteadyKeyRepeatProfile = MacKeyRepeatProfile(
  initialDelay: kMacKeyRepeatInitialDelay,
  repeatInterval: kMacKeyRepeatSteadyInterval,
);

/// Strict allowlist mapping a virtual key name to its [MacKeyRepeatProfile].
///
/// Only `VK_BACK`, `VK_DELETE`, `VK_SPACE`, and the four arrow keys
/// (`VK_LEFT`, `VK_UP`, `VK_DOWN`, `VK_RIGHT`) are repeatable.
/// All other keys — explicitly including `VK_RETURN` (`Enter`), letters,
/// digits, symbols, function keys, Tab/Esc, navigation keys, and modifiers —
/// return `null` and remain strictly single-tap.
MacKeyRepeatProfile? macKeyRepeatProfileFor(String vkName) {
  switch (vkName) {
    case 'VK_BACK':
      return kMacBackspaceRepeatProfile;
    case 'VK_DELETE':
    case 'VK_SPACE':
    case 'VK_LEFT':
    case 'VK_UP':
    case 'VK_DOWN':
    case 'VK_RIGHT':
      return kMacSteadyKeyRepeatProfile;
    default:
      return null;
  }
}

typedef MacKeyRepeatFireCallback = FutureOr<void> Function(bool isRepeat);

/// Timer state machine for virtual key auto-repeat.
///
/// Uses a single chained one-shot [Timer] and a monotonic session token so
/// cancellation, disposal, and re-entrant callbacks can never leak timers or
/// trigger stuck-key repeats.
class MacKeyRepeatController {
  final Duration Function()? elapsedClock;
  final Stopwatch _stopwatch = Stopwatch();
  Timer? _timer;
  int _sessionId = 0;
  bool _active = false;
  bool _inFlight = false;
  Duration _scheduledElapsed = Duration.zero;
  MacKeyRepeatProfile? _profile;
  MacKeyRepeatFireCallback? _onFire;

  MacKeyRepeatController({this.elapsedClock});

  /// Whether a repeat session is currently active.
  bool get isActive => _active;

  /// Starts a repeat session for [profile].
  ///
  /// Fires press #1 synchronously via `onFire(false)`, then schedules repeat
  /// ticks (`onFire(true)`) according to [profile]. Any previously active
  /// session is cancelled first.
  void start({
    required MacKeyRepeatProfile profile,
    required MacKeyRepeatFireCallback onFire,
    bool Function()? canFireRepeat,
  }) {
    assert(profile.initialDelay > Duration.zero);
    assert(profile.repeatInterval > Duration.zero);
    assert(
      profile.acceleratedInterval == null ||
          profile.acceleratedInterval! > Duration.zero,
    );
    cancel();
    final sessionId = ++_sessionId;
    _active = true;
    _stopwatch
      ..reset()
      ..start();
    _profile = profile;
    _onFire = onFire;

    _fire(false, sessionId);

    if (!_active || _sessionId != sessionId) {
      return;
    }
    _scheduleNext(profile.initialDelay, sessionId, canFireRepeat);
  }

  void _fire(bool isRepeat, int sessionId) {
    if (_inFlight) return;
    final result = _onFire?.call(isRepeat);
    if (result is Future<void>) {
      // The callback can synchronously cancel or replace this session.
      if (_sessionId == sessionId) _inFlight = true;
      unawaited(result.whenComplete(() {
        if (_sessionId == sessionId) _inFlight = false;
      }).catchError((Object error, StackTrace stack) {
        FlutterError.reportError(
          FlutterErrorDetails(exception: error, stack: stack),
        );
      }));
    }
  }

  void _scheduleNext(
      Duration delay, int sessionId, bool Function()? canFireRepeat) {
    _timer?.cancel();
    _timer = Timer(delay, () {
      if (!_active || _sessionId != sessionId) {
        return;
      }
      _scheduledElapsed += delay;
      if (canFireRepeat?.call() ?? true) {
        _fire(true, sessionId);
      }
      if (!_active || _sessionId != sessionId) {
        return;
      }
      final profile = _profile;
      if (profile == null) {
        return;
      }
      final actualElapsed = elapsedClock?.call() ?? _stopwatch.elapsed;
      final effectiveElapsed =
          actualElapsed > _scheduledElapsed ? actualElapsed : _scheduledElapsed;
      _scheduleNext(
        profile.intervalForHoldDuration(effectiveElapsed),
        sessionId,
        canFireRepeat,
      );
    });
  }

  /// Immediately stops any pending repeat timer and resets session state.
  void cancel() {
    _sessionId++;
    _active = false;
    _timer?.cancel();
    _timer = null;
    _inFlight = false;
    _stopwatch.stop();
    _scheduledElapsed = Duration.zero;
    _profile = null;
    _onFire = null;
  }

  /// Releases all timers; equivalent to [cancel].
  void dispose() {
    cancel();
  }
}

/// Touch-first repeatable virtual key button with anti-stuck-key guarantees.
///
/// Uses a raw [Listener] tracking the active pointer ID and local hit-test
/// bounds (with [hitSlop] tolerance) so it behaves reliably inside a
/// [PageView], ignores secondary multi-touch pointers while held, and
/// immediately cancels repeat on pointer up, pointer cancel, sliding outside
/// bounds, enclosing scroll takeover, lifecycle pause/inactive, widget config
/// change, deactivation, or disposal.
class MacRepeatableKeyButton extends StatefulWidget {
  final String vkName;
  final MacKeyRepeatProfile profile;
  final MacKeyRepeatFireCallback onFire;
  final bool Function()? canFireRepeat;
  final Widget child;
  final Color backgroundColor;
  final Color pressedColor;
  final BorderRadius borderRadius;
  final double hitSlop;
  final bool repeatEnabled;

  const MacRepeatableKeyButton({
    super.key,
    required this.vkName,
    required this.profile,
    required this.onFire,
    this.canFireRepeat,
    required this.child,
    this.backgroundColor = const Color(0xFF2D313C),
    this.pressedColor = kMacKeyRepeatPressedColor,
    this.borderRadius = const BorderRadius.all(Radius.circular(5)),
    this.hitSlop = kMacKeyRepeatHitSlop,
    this.repeatEnabled = true,
  });

  @override
  State<MacRepeatableKeyButton> createState() => _MacRepeatableKeyButtonState();
}

class _KeyTapGestureRecognizer extends TapGestureRecognizer {
  // Rejecting a tap on vertical drift would give PageView the arena by
  // default. The key checks its own bounds while PageView checks horizontal drag.
  @override
  double? get preAcceptSlopTolerance => null;
}

class _MacRepeatableKeyButtonState extends State<MacRepeatableKeyButton>
    with WidgetsBindingObserver {
  final MacKeyRepeatController _controller = MacKeyRepeatController();
  ScrollPosition? _scrollPosition;
  double? _scrollPixelsAtDown;
  int? _activePointer;
  late Offset _pointerDownLocalPosition;
  late Offset _lastPointerLocalPosition;
  bool _isPressed = false;
  bool _showFocusHighlight = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _detachScrollListener();
    _scrollPosition = Scrollable.maybeOf(context)?.position;
    _scrollPosition?.addListener(_onScrollPixelsChanged);
    _scrollPosition?.isScrollingNotifier.addListener(_onScrollingChanged);
  }

  @override
  void didUpdateWidget(covariant MacRepeatableKeyButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.vkName != widget.vkName ||
        oldWidget.profile != widget.profile ||
        (oldWidget.repeatEnabled && !widget.repeatEnabled)) {
      _cancelSession(notifyUi: false);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _cancelSession();
    }
  }

  @override
  void deactivate() {
    _cancelSession(notifyUi: false);
    super.deactivate();
  }

  @override
  void dispose() {
    _cancelSession(notifyUi: false);
    _detachScrollListener();
    WidgetsBinding.instance.removeObserver(this);
    _controller.dispose();
    super.dispose();
  }

  void _detachScrollListener() {
    _scrollPosition?.removeListener(_onScrollPixelsChanged);
    _scrollPosition?.isScrollingNotifier.removeListener(_onScrollingChanged);
    _scrollPosition = null;
    _scrollPixelsAtDown = null;
  }

  void _onScrollingChanged() {
    if (_activePointer != null && _scrollPosition!.isScrollingNotifier.value) {
      _cancelSession();
    }
  }

  void _onScrollPixelsChanged() {
    final position = _scrollPosition;
    final startPixels = _scrollPixelsAtDown;
    if (position == null || startPixels == null || _activePointer == null) {
      return;
    }
    if ((position.pixels - startPixels).abs() > 2.0) {
      _cancelSession();
    }
  }

  FutureOr<void> _dispatchFire(bool isRepeat) {
    if (mounted) return widget.onFire(isRepeat);
  }

  void _handlePointerDown(PointerDownEvent event) {
    // Ignore secondary pointers while a repeat pointer is already active.
    if (_activePointer != null ||
        (event.kind == PointerDeviceKind.mouse &&
            (event.buttons & kPrimaryMouseButton) == 0)) {
      return;
    }
    _activePointer = event.pointer;
    _pointerDownLocalPosition = _lastPointerLocalPosition = event.localPosition;
    final scrollPos = _scrollPosition;
    _scrollPixelsAtDown =
        (scrollPos != null && scrollPos.hasPixels) ? scrollPos.pixels : null;
    if (!_isPressed && mounted) {
      setState(() => _isPressed = true);
    } else {
      _isPressed = true;
    }

    if (widget.repeatEnabled) {
      _controller.start(
        profile: widget.profile,
        onFire: _dispatchFire,
        canFireRepeat: widget.canFireRepeat,
      );
    } else {
      _dispatchFire(false);
    }
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (event.pointer != _activePointer) {
      return;
    }
    _lastPointerLocalPosition = event.localPosition;
    if (!_isWithinHitBounds(event.localPosition)) {
      _cancelSession();
    }
  }

  void _handleTapCancel() {
    if (_activePointer == null) return;
    final delta = _lastPointerLocalPosition - _pointerDownLocalPosition;
    if (_scrollPosition?.isScrollingNotifier.value == true ||
        (delta.dx.abs() >= kTouchSlop && delta.dx.abs() >= delta.dy.abs())) {
      _cancelSession();
    }
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (event.pointer != _activePointer) {
      return;
    }
    _cancelSession();
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    if (event.pointer != _activePointer) {
      return;
    }
    _cancelSession();
  }

  bool _isWithinHitBounds(Offset localPosition) {
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) {
      return false;
    }
    final size = renderObject.size;
    final slop = widget.hitSlop;
    return localPosition.dx >= -slop &&
        localPosition.dx <= size.width + slop &&
        localPosition.dy >= -slop &&
        localPosition.dy <= size.height + slop;
  }

  void _cancelSession({bool notifyUi = true}) {
    if (_activePointer == null) return;
    final wasPressed = _isPressed;
    _activePointer = null;
    _scrollPixelsAtDown = null;
    _controller.cancel();
    if (wasPressed) {
      _isPressed = false;
      if (notifyUi && mounted) {
        setState(() {});
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final fillColor = _isPressed ? widget.pressedColor : widget.backgroundColor;
    final activate =
        CallbackAction<Intent>(onInvoke: (_) => _dispatchFire(false));
    final button = Semantics(
      button: true,
      onTap: () => _dispatchFire(false),
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _handlePointerDown,
        onPointerMove: _handlePointerMove,
        onPointerUp: _handlePointerUp,
        onPointerCancel: _handlePointerCancel,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          gestures: {
            _KeyTapGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<_KeyTapGestureRecognizer>(
              _KeyTapGestureRecognizer.new,
              (tap) => tap.onTapCancel = _handleTapCancel,
            ),
          },
          child: FocusableActionDetector(
            actions: {ActivateIntent: activate, ButtonActivateIntent: activate},
            onShowFocusHighlight: (show) =>
                setState(() => _showFocusHighlight = show),
            child: Material(
              color: fillColor,
              shape: RoundedRectangleBorder(
                borderRadius: widget.borderRadius,
                side: _showFocusHighlight
                    ? const BorderSide(color: Colors.white54)
                    : _isPressed
                        ? BorderSide(
                            color: Colors.white.withOpacity(0.18),
                            width: 0.8,
                          )
                        : BorderSide.none,
              ),
              child: widget.child,
            ),
          ),
        ),
      ),
    );
    return Focus(
      canRequestFocus: false,
      includeSemantics: false,
      onKeyEvent: (_, event) {
        const activationKeys = [
          LogicalKeyboardKey.enter,
          LogicalKeyboardKey.numpadEnter,
          LogicalKeyboardKey.space,
        ];
        return event is KeyRepeatEvent &&
                activationKeys.contains(event.logicalKey)
            ? KeyEventResult.handled
            : KeyEventResult.ignored;
      },
      child: button,
    );
  }
}
