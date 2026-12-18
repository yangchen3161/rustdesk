import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_magnifier_overlay.dart';
import 'package:flutter_hbb/mobile/gestures/mac_selection_action_pill.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_controller.dart';
import 'package:flutter_hbb/models/model.dart';

/// Wraps the remote canvas with the zero-latency [MacTouchGestureController]
/// and renders touch feedback, the HD two-stage magnifier, and transient status pills.
class MacTouchGestureSurface extends StatefulWidget {
  final Widget child;
  final FFI ffi;
  final MacGestureConfigStore? configStore;
  final MacTouchFeedbackBus? feedbackBus;
  final VoidCallback? onSingleTap;

  const MacTouchGestureSurface({
    super.key,
    required this.child,
    required this.ffi,
    this.configStore,
    this.feedbackBus,
    this.onSingleTap,
  });

  @override
  State<MacTouchGestureSurface> createState() => _MacTouchGestureSurfaceState();
}

class _MacTouchGestureSurfaceState extends State<MacTouchGestureSurface>
    with WidgetsBindingObserver {
  late final MacTouchGestureController _controller;
  late final FfiMacGestureActionSink _sink;
  late Listenable _overlayListenable;
  String? _hintMessage;
  Timer? _hintTimer;

  MacGestureConfigStore get _store =>
      widget.configStore ?? MacGestureConfigStore.instance;
  MacTouchFeedbackBus get _bus =>
      widget.feedbackBus ?? MacTouchFeedbackBus.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _overlayListenable = Listenable.merge([_bus, _store]);
    _sink = FfiMacGestureActionSink(
      widget.ffi,
      onHint: _handleStatusHint,
    );
    _controller = MacTouchGestureController(
      sink: _sink,
      runTapSequence: widget.ffi.inputModel.runRemotePointerSequence,
      configProvider: () => _store.config,
      peerPlatformProvider: () => widget.ffi.ffiModel.pi.platform,
      feedback: _bus,
      onSingleTap: widget.onSingleTap,
      viewportSizeProvider: () => widget.ffi.canvasModel.liveViewportSize,
      isCanvasZoomedProvider: () {
        final canvas = widget.ffi.canvasModel;
        final vp = canvas.liveViewportSize;
        if (vp.isEmpty) return false;
        final w = canvas.getDisplayWidth() * canvas.scale;
        final h = canvas.getDisplayHeight() * canvas.scale;
        return w > vp.width + 2.0 || h > vp.height + 2.0;
      },
    );
  }

  @override
  void didUpdateWidget(covariant MacTouchGestureSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldBus = oldWidget.feedbackBus ?? MacTouchFeedbackBus.instance;
    final oldStore = oldWidget.configStore ?? MacGestureConfigStore.instance;
    if (!identical(oldBus, _bus) || !identical(oldStore, _store)) {
      _overlayListenable = Listenable.merge([_bus, _store]);
    }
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
    _bus.resetAll();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final safePad = MediaQuery.paddingOf(context);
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
            bus: _bus,
            configStore: _store,
          ),
        ),
        RepaintBoundary(
          child: MacMagnifierOverlay(
            ffi: widget.ffi,
            bus: _bus,
            configStore: _store,
          ),
        ),
        ListenableBuilder(
          listenable: _overlayListenable,
          builder: (context, _) {
            final mag = _store.config.isDirectTouchMagnifierActive
                ? _bus.magnifier
                : null;
            final selectionMenu = _bus.selectionMenu;
            final showQuickSelect = mag != null &&
                !mag.isSelecting &&
                !_bus.virtualLeftButtonHeld;
            final showSelectionPill = selectionMenu != null && mag == null;
            final showHint = _hintMessage != null && mag == null;
            Offset resolveSelectionAnchor(MacSelectionActionMenuState menu) {
              if (menu.anchorLocalPos != null) return menu.anchorLocalPos!;
              final c = widget.ffi.canvasModel;
              final cursor = widget.ffi.cursorModel;
              return computeRemoteCursorScreenPos(
                cursorX: cursor.x,
                cursorY: cursor.y,
                canvasX: c.x,
                canvasY: c.y,
                canvasScale: c.scale,
                adjustY: c.getAdjustY(),
              );
            }
            return Stack(
              fit: StackFit.expand,
              children: [
                if (showSelectionPill)
                  MacSelectionActionPill(
                    menu: selectionMenu,
                    resolvedAnchor: resolveSelectionAnchor(selectionMenu),
                    onCopy: () => unawaited(_controller.triggerSelectionCopy()),
                    onPaste: () =>
                        unawaited(_controller.triggerSelectionPaste()),
                    onCut: () => unawaited(_controller.triggerSelectionCut()),
                    onRightClick: () => unawaited(
                      _controller.triggerSelectionRightClick(
                        selectionMenu.selectionMidpoint,
                      ),
                    ),
                    onAutoDismiss: _bus.clearSelectionMenu,
                  ),
                if (showQuickSelect)
                  Positioned(
                    left: safePad.left + 16,
                    bottom: safePad.bottom + 18,
                    child: Listener(
                      key: const ValueKey('mac-magnifier-quick-select-btn'),
                      behavior: HitTestBehavior.opaque,
                      onPointerDown: (_) =>
                          _controller.promoteMagnifierToSelection(),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 9,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xE6181E2C),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: const Color(0x995CC8FF),
                            width: 1.3,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withOpacity(0.42),
                              blurRadius: 16,
                              offset: const Offset(0, 6),
                            ),
                          ],
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: const [
                            Icon(
                              Icons.text_fields_rounded,
                              size: 15,
                              color: Color(0xFF5CC8FF),
                            ),
                            SizedBox(width: 6),
                            Text(
                              '开始选字',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                decoration: TextDecoration.none,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                if (showHint)
                  Positioned(
                    top: 14,
                    left: 0,
                    right: 0,
                    child: IgnorePointer(
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 6),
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
          },
        ),
      ],
    );
  }
}
