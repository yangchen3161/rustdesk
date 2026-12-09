import 'package:flutter/material.dart';
import 'package:get/get.dart' show ever, RxBool, Worker;
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_controller.dart';

/// Optional, draggable floating Left/Right virtual mouse buttons mounted above
/// [MacTouchGestureSurface].
///
/// Key invariants:
/// - Hidden by default (`MacGestureConfig.showVirtualMouseButtons == false`).
/// - Lives outside the canvas touch surface so holding the virtual Left button
///   with one thumb while gliding the other finger on the canvas performs
///   accurate drag-selection (e.g. Terminal text selection) without conflicting
///   with multi-touch gesture blocking.
/// - Guarantees a minimum pulse hold duration on quick taps so macOS
///   WindowServer / Electron / Terminal reliably register clicks.
/// - Force-releases any held mouse button on cancel, app backgrounding, toggle
///   off, or session disposal so the remote host never gets stuck in a pressed
///   button state.
class MacVirtualMouseOverlay extends StatefulWidget {
  final MacGestureActionSink sink;
  final MacGestureConfigStore? configStore;
  final MacTouchFeedbackBus? feedback;
  final Duration clickPulseDuration;
  final RxBool? silentResume;

  const MacVirtualMouseOverlay({
    super.key,
    required this.sink,
    this.configStore,
    this.silentResume,
    this.feedback,
    this.clickPulseDuration = MacTouchGestureController.kDefaultClickPulse,
  });

  @override
  State<MacVirtualMouseOverlay> createState() => _MacVirtualMouseOverlayState();
}

class _MacVirtualMouseOverlayState extends State<MacVirtualMouseOverlay>
    with WidgetsBindingObserver {
  static const double _kPillWidth = 152.0;
  static const double _kPillHeight = 46.0;
  static const double _kEdgeMargin = 12.0;

  Offset? _position;
  Worker? _silentResumeWorker;

  int? _leftPointerId;

  int? _rightPointerId;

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
    if (!identical(oldWidget.silentResume, widget.silentResume)) _watchSilentResume();
    final oldStore = oldWidget.configStore ?? MacGestureConfigStore.instance;
    if (oldStore != _store) {
      oldStore.removeListener(_onConfigChanged);
      _store.addListener(_onConfigChanged);
    }
    if (!_isEnabled) {
      _forceReleaseAll();
    }
  }

  void _onConfigChanged() {
    if (!_isEnabled) {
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
    _forceReleaseAll(notifyUi: false);
    super.dispose();
  }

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
      {bool notifyUi = true, bool teardown = false, bool cancelPointer = false}) {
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
    await _feedback.releaseRightHold(minHoldDuration: widget.clickPulseDuration);
    if (mounted) setState(() {});
  }

  void _onRightPointerCancel(PointerCancelEvent event) {
    if (_rightPointerId != event.pointer) return;
    _rightPointerId = null;
    _feedback.cancelRightHold();
    if (mounted) setState(() {});
  }

  void _forceReleaseAll({bool notifyUi = true}) {
    _rightPointerId = null;
    _feedback.forceReleaseRightHold();
    _commitLeftRelease(notifyUi: notifyUi, teardown: true);
  }

  Offset _clampedPosition(Size viewport) {
    final maxX =
        (viewport.width - _kPillWidth - _kEdgeMargin).clamp(_kEdgeMargin, double.infinity);
    final maxY =
        (viewport.height - _kPillHeight - _kEdgeMargin).clamp(_kEdgeMargin, double.infinity);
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

  @override
  Widget build(BuildContext context) {
    if (!_isEnabled) {
      return const SizedBox.shrink();
    }

    return SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final viewport = constraints.biggest;
          if (viewport.width < _kPillWidth || viewport.height < _kPillHeight) {
            return const SizedBox.shrink();
          }
          final pos = _clampedPosition(viewport);
          final leftActive = _leftPointerId != null;
          final rightActive = _feedback.virtualRightButtonActive;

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
                      color: const Color(0xFF14161D).withOpacity(0.86),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: leftActive
                            ? const Color(0xFF4C8DFF).withOpacity(0.85)
                            : Colors.white.withOpacity(0.18),
                        width: 1.0,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withOpacity(0.36),
                          blurRadius: 10,
                          offset: const Offset(0, 3),
                        ),
                      ],
                    ),
                    child: Row(
                      children: [
                        GestureDetector(
                          key: const ValueKey('virtual-mouse-drag-handle'),
                          behavior: HitTestBehavior.opaque,
                          onPanUpdate: (details) {
                            setState(() {
                              final next = _clampedPosition(viewport) + details.delta;
                              _position = Offset(
                                next.dx.clamp(
                                  _kEdgeMargin,
                                  (viewport.width - _kPillWidth - _kEdgeMargin)
                                      .clamp(_kEdgeMargin, double.infinity),
                                ),
                                next.dy.clamp(
                                  _kEdgeMargin,
                                  (viewport.height - _kPillHeight - _kEdgeMargin)
                                      .clamp(_kEdgeMargin, double.infinity),
                                ),
                              );
                            });
                          },
                          child: SizedBox(
                            width: 26,
                            height: _kPillHeight,
                            child: Icon(
                              Icons.drag_indicator_rounded,
                              size: 16,
                              color: Colors.white.withOpacity(0.55),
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
                                    : Colors.white.withOpacity(0.10),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              alignment: Alignment.center,
                              child: Text(
                                leftActive ? '左键按住' : '左键',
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
                                    ? const Color(0xFF3378FF)
                                    : Colors.white.withOpacity(0.10),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              alignment: Alignment.center,
                              child: const Text(
                                '右键',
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
            ],
          );
        },
      ),
    );
  }
}
