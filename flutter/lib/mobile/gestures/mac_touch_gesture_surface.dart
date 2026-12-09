import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_controller.dart';
import 'package:flutter_hbb/models/model.dart';

/// Wraps the remote canvas with the zero-latency [MacTouchGestureController]
/// and renders a non-interactive transient status pill at the top.
class MacTouchGestureSurface extends StatefulWidget {
  final Widget child;
  final FFI ffi;
  final MacGestureConfigStore? configStore;

  const MacTouchGestureSurface({
    super.key,
    required this.child,
    required this.ffi,
    this.configStore,
  });

  @override
  State<MacTouchGestureSurface> createState() => _MacTouchGestureSurfaceState();
}

class _MacTouchGestureSurfaceState extends State<MacTouchGestureSurface>
    with WidgetsBindingObserver {
  late final MacTouchGestureController _controller;
  late final FfiMacGestureActionSink _sink;
  String? _hintMessage;
  Timer? _hintTimer;

  MacGestureConfigStore get _store =>
      widget.configStore ?? MacGestureConfigStore.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _sink = FfiMacGestureActionSink(
      widget.ffi,
      onHint: _handleStatusHint,
    );
    _controller = MacTouchGestureController(
      sink: _sink,
      runTapSequence: widget.ffi.inputModel.runRemotePointerSequence,
      configProvider: () => _store.config,
      peerPlatformProvider: () => widget.ffi.ffiModel.pi.platform,
      feedback: MacTouchFeedbackBus.instance,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _controller.handleLifecycleInactive();
    }
  }

  void _handleStatusHint(String? message, {bool transient = true}) {
    _hintTimer?.cancel();
    if (!mounted) return;
    setState(() => _hintMessage = message);
    if (message != null && transient) {
      _hintTimer = Timer(const Duration(milliseconds: 950), () {
        if (mounted) {
          setState(() => _hintMessage = null);
        }
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _hintTimer?.cancel();
    _controller.dispose();
    MacTouchFeedbackBus.instance.resetAll();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _controller.handlePointerDown,
          onPointerMove: _controller.handlePointerMove,
          onPointerUp: _controller.handlePointerUp,
          onPointerCancel: _controller.handlePointerCancel,
          child: widget.child,
        ),
        RepaintBoundary(
          child: MacTouchVisualOverlay(
            ffi: widget.ffi,
            configStore: _store,
          ),
        ),
        if (_hintMessage != null)
          Positioned(
            top: 14,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: Center(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  decoration: BoxDecoration(
                    color: Colors.black.withOpacity(0.72),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: Colors.white.withOpacity(0.16),
                      width: 0.8,
                    ),
                  ),
                  child: Text(
                    _hintMessage!,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
