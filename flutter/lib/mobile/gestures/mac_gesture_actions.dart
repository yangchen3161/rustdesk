import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';

enum MacHapticType {
  light,
  medium,
  selection,
}

/// Abstraction over remote input & canvas operations so the gesture controller
/// and floating capsule can be unit-tested without FFI/native bindings.
abstract class MacGestureActionSink {
  bool get isCanvasLocked;
  void setCanvasLocked(bool locked);

  bool isBlocked(Offset localPosition);
  bool isInRemoteRect(Offset localPosition);

  Future<bool> moveCursorToLocal(Offset localPosition);
  Future<void> moveCursorByDelta(Offset delta, {required bool isTouchMode});

  Future<void> tapMouse(MouseButtons button);
  Future<void> mouseDown(MouseButtons button);
  Future<void> mouseUp(MouseButtons button);

  void sendTrackpadScroll(int dx, int dy);

  void panCanvas(Offset delta);
  void scaleCanvas(double scaleFactor, Offset focalPoint);
  void resetCanvas();

  Future<void> sendMacCombo(
    String vkName, {
    bool alt = false,
    bool ctrl = false,
    bool shift = false,
    bool command = false,
  });

  void triggerHaptic(MacHapticType type);
  void showStatusHint(String? message, {bool transient = true});
}

/// High-level semantic desktop shortcuts that automatically adapt to macOS,
/// Windows, and Linux stock RustDesk servers.
class MacShortcutDispatcher {
  final MacGestureActionSink sink;
  final String peerPlatform;

  const MacShortcutDispatcher(
    this.sink, {
    this.peerPlatform = kPeerPlatformMacOS,
  });

  RemoteDesktopPlatform get _platform => resolveDesktopPlatform(peerPlatform);
  bool get _isMac => _platform == RemoteDesktopPlatform.macos;

  Future<void> missionControl() {
    sink.triggerHaptic(MacHapticType.medium);
    switch (_platform) {
      case RemoteDesktopPlatform.macos:
        sink.showStatusHint('Mission Control');
        return sink.sendMacCombo('VK_UP', ctrl: true);
      case RemoteDesktopPlatform.windows:
        sink.showStatusHint('任务视图');
        return sink.sendMacCombo('VK_TAB', command: true);
      case RemoteDesktopPlatform.linux:
        sink.showStatusHint('窗口概览');
        return sink.sendMacCombo('Meta');
    }
  }

  Future<void> appExpose() {
    sink.triggerHaptic(MacHapticType.medium);
    switch (_platform) {
      case RemoteDesktopPlatform.macos:
        sink.showStatusHint('App Exposé');
        return sink.sendMacCombo('VK_DOWN', ctrl: true);
      case RemoteDesktopPlatform.windows:
      case RemoteDesktopPlatform.linux:
        sink.showStatusHint('切换窗口');
        return sink.sendMacCombo('VK_TAB', alt: true);
    }
  }

  Future<void> showDesktop() {
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('显示桌面');
    switch (_platform) {
      case RemoteDesktopPlatform.macos:
        return sink.sendMacCombo('VK_F11');
      case RemoteDesktopPlatform.windows:
        return sink.sendMacCombo('VK_D', command: true);
      case RemoteDesktopPlatform.linux:
        return sink.sendMacCombo('VK_D', ctrl: true, alt: true);
    }
  }

  /// Toggles macOS automatic Dock hide/show (`Option + Command + D`).
  /// No-op on non-macOS peers.
  Future<void> toggleDock() {
    if (peerPlatform != kPeerPlatformMacOS) return Future<void>.value();
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('程序坞 ⌥⌘D');
    return sink.sendMacCombo('VK_D', alt: true, command: true);
  }

  Future<void> switchSpaceLeft() {
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('← 上一桌面');
    switch (_platform) {
      case RemoteDesktopPlatform.macos:
        return sink.sendMacCombo('VK_LEFT', ctrl: true);
      case RemoteDesktopPlatform.windows:
        return sink.sendMacCombo('VK_LEFT', ctrl: true, command: true);
      case RemoteDesktopPlatform.linux:
        return sink.sendMacCombo('VK_LEFT', ctrl: true, alt: true);
    }
  }

  Future<void> switchSpaceRight() {
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('下一桌面 →');
    switch (_platform) {
      case RemoteDesktopPlatform.macos:
        return sink.sendMacCombo('VK_RIGHT', ctrl: true);
      case RemoteDesktopPlatform.windows:
        return sink.sendMacCombo('VK_RIGHT', ctrl: true, command: true);
      case RemoteDesktopPlatform.linux:
        return sink.sendMacCombo('VK_RIGHT', ctrl: true, alt: true);
    }
  }

  Future<void> navigateBack({bool useCmdBracket = true}) {
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('← 后退');
    if (_isMac) {
      if (useCmdBracket) {
        return sink.sendMacCombo('VK_LBRACKET', command: true);
      }
      return sink.tapMouse(MouseButtons.back);
    }
    return sink.sendMacCombo('VK_LEFT', alt: true);
  }

  Future<void> navigateForward({bool useCmdBracket = true}) {
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('前进 →');
    if (_isMac) {
      if (useCmdBracket) {
        return sink.sendMacCombo('VK_RBRACKET', command: true);
      }
      return sink.tapMouse(MouseButtons.forward);
    }
    return sink.sendMacCombo('VK_RIGHT', alt: true);
  }

  Future<void> zoomIn() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint('放大页面');
    return sink.sendMacCombo('VK_PLUS', command: _isMac, ctrl: !_isMac);
  }

  Future<void> zoomOut() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint('缩小页面');
    return sink.sendMacCombo('VK_MINUS', command: _isMac, ctrl: !_isMac);
  }

  Future<void> zoomReset() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint('重置缩放');
    return sink.sendMacCombo('VK_0', command: _isMac, ctrl: !_isMac);
  }

  Future<void> spotlight() {
    sink.triggerHaptic(MacHapticType.light);
    switch (_platform) {
      case RemoteDesktopPlatform.macos:
        sink.showStatusHint('Spotlight');
        return sink.sendMacCombo('VK_SPACE', command: true);
      case RemoteDesktopPlatform.windows:
        sink.showStatusHint('搜索');
        return sink.sendMacCombo('VK_S', command: true);
      case RemoteDesktopPlatform.linux:
        sink.showStatusHint('应用概览');
        return sink.sendMacCombo('Meta');
    }
  }

  Future<void> switchApp() {
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('切换应用');
    if (_isMac) {
      return sink.sendMacCombo('VK_TAB', command: true);
    }
    return sink.sendMacCombo('VK_TAB', alt: true);
  }

  bool get isMac => _isMac;

  Future<void> copy() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint(_isMac ? '复制 ⌘C' : '复制 Ctrl+C');
    return sink.sendMacCombo('VK_C', command: _isMac, ctrl: !_isMac);
  }

  Future<void> cut() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint(_isMac ? '剪切 ⌘X' : '剪切 Ctrl+X');
    return sink.sendMacCombo('VK_X', command: _isMac, ctrl: !_isMac);
  }

  Future<void> paste() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint(_isMac ? '粘贴 ⌘V' : '粘贴 Ctrl+V');
    return sink.sendMacCombo('VK_V', command: _isMac, ctrl: !_isMac);
  }

  Future<void> undo() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint(_isMac ? '撤销 ⌘Z' : '撤销 Ctrl+Z');
    return sink.sendMacCombo('VK_Z', command: _isMac, ctrl: !_isMac);
  }

  Future<void> selectAll() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint(_isMac ? '全选 ⌘A' : '全选 Ctrl+A');
    return sink.sendMacCombo('VK_A', command: _isMac, ctrl: !_isMac);
  }
}

/// A failed native call still releases the next input waiting for its turn.
class MacInputQueue {
  Future<void>? _tail;

  bool get isBusy => _tail != null;
  Future<void> get drained => _tail ?? Future<void>.value();

  Future<T> run<T>(FutureOr<T> Function() send) async {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    try {
      if (previous != null) await previous;
      return await send();
    } finally {
      if (identical(_tail, done.future)) _tail = null;
      done.complete();
    }
  }
}

/// Coalesces high-frequency (120–240 Hz) pointer delta moves and trackpad
/// scroll deltas to at most one FFI dispatch per display frame, while allowing
/// [flush] to wait for the emitted cursor movement before clicks/keys.
class MacPerFrameInputCoalescer {
  final FutureOr<void> Function(Offset delta, bool isTouchMode) onEmitDeltaMove;
  final void Function(int dx, int dy) onEmitTrackpadScroll;
  final void Function(int rawDelta, int sentDelta)? onStats;
  final void Function(VoidCallback flush)? scheduleFlush;

  Offset _pendingDelta = Offset.zero;
  Completer<void>? _pendingMove;
  final _moves = MacInputQueue();
  int _cursorGeneration = 0;
  bool _pendingDeltaTouchMode = false;
  int _pendingScrollDx = 0;
  int _pendingScrollDy = 0;
  bool _flushScheduled = false;

  int rawEventCount = 0;
  int sentEventCount = 0;

  bool get hasCursorMotion => _pendingMove != null || _moves.isBusy;

  void discardPendingCursorMove() {
    _cursorGeneration++;
    _pendingDelta = Offset.zero;
    _pendingMove?.complete();
    _pendingMove = null;
  }

  MacPerFrameInputCoalescer({
    required this.onEmitDeltaMove,
    required this.onEmitTrackpadScroll,
    this.onStats,
    this.scheduleFlush,
  });

  Future<void> enqueueDeltaMove(Offset delta, {required bool isTouchMode}) {
    if (delta == Offset.zero) return Future<void>.value();
    rawEventCount++;
    onStats?.call(1, 0);
    if (_pendingMove != null && _pendingDeltaTouchMode != isTouchMode) {
      flush();
    }
    _pendingDelta += delta;
    _pendingDeltaTouchMode = isTouchMode;
    final batch = _pendingMove ??= Completer<void>();
    _ensureScheduled();
    return batch.future;
  }

  void enqueueTrackpadScroll(int dx, int dy) {
    if (dx == 0 && dy == 0) return;
    rawEventCount++;
    onStats?.call(1, 0);
    // Keep pure single-axis scrolls strictly single-axis across orthogonal axis
    // transitions within the same display frame instead of coalescing into a
    // diagonal `(dx != 0, dy != 0)` wire event.
    final incomingSingleAxis = (dx == 0) != (dy == 0);
    final orthogonalToPending = incomingSingleAxis &&
        ((dx != 0 && _pendingScrollDx == 0 && _pendingScrollDy != 0) ||
            (dy != 0 && _pendingScrollDy == 0 && _pendingScrollDx != 0));
    if (orthogonalToPending) {
      final prevDx = _pendingScrollDx;
      final prevDy = _pendingScrollDy;
      _pendingScrollDx = 0;
      _pendingScrollDy = 0;
      onEmitTrackpadScroll(prevDx, prevDy);
      sentEventCount++;
      onStats?.call(0, 1);
    }
    _pendingScrollDx += dx;
    _pendingScrollDy += dy;
    _ensureScheduled();
  }

  void _ensureScheduled() {
    if (_flushScheduled) return;
    _flushScheduled = true;
    final scheduler = scheduleFlush;
    if (scheduler != null) {
      scheduler(flush);
      return;
    }
    SchedulerBinding.instance.addPostFrameCallback((_) => flush());
    SchedulerBinding.instance.scheduleFrame();
  }

  Future<void> flush() {
    _flushScheduled = false;
    var sent = 0;
    final batch = _pendingMove;
    if (batch != null) {
      final delta = _pendingDelta;
      final touchMode = _pendingDeltaTouchMode;
      _pendingDelta = Offset.zero;
      _pendingMove = null;
      if (delta != Offset.zero) {
        final generation = _cursorGeneration;
        batch.complete(_moves.run<void>(() {
          if (generation == _cursorGeneration) {
            return onEmitDeltaMove(delta, touchMode);
          }
        }));
        sent++;
      } else {
        batch.complete();
      }
    }
    if (_pendingScrollDx != 0 || _pendingScrollDy != 0) {
      final dx = _pendingScrollDx;
      final dy = _pendingScrollDy;
      _pendingScrollDx = 0;
      _pendingScrollDy = 0;
      onEmitTrackpadScroll(dx, dy);
      sent++;
    }
    if (sent > 0) {
      sentEventCount += sent;
      onStats?.call(0, sent);
    }
    return _moves.drained;
  }
}

class FfiMacGestureActionSink implements MacGestureActionSink {
  final FFI ffi;
  final void Function(String? message, {bool transient})? onHint;

  /// Serializes remote pointer sequences with the mobile IME FIFO queue so
  /// all pointer/hold/tap paths share the single lock order:
  /// `ime.queue` (outer) -> `MacTouchFeedbackBus._input` (inner).
  Future<void> runSerializedWithIme(Future<void> Function() action) =>
      ffi.inputModel.runRemotePointerSequence(action);
  late final MacPerFrameInputCoalescer _coalescer;

  FfiMacGestureActionSink(this.ffi, {this.onHint}) {
    _coalescer = MacPerFrameInputCoalescer(
      onEmitDeltaMove: _moveCursor,
      onEmitTrackpadScroll: (dx, dy) {
        ffi.inputModel.sendTrackpadScroll(dx, dy);
      },
      onStats: (rawDelta, sentDelta) {
        ffi.qualityMonitorModel.recordInputCoalesce(rawDelta, sentDelta);
      },
    );
  }

  Future<void> _moveCursor(Offset delta, bool isTouchMode) async {
    final cursor = ffi.cursorModel;
    if (isTouchMode) {
      await cursor.updatePan(delta, Offset.zero, true);
      return;
    }
    // updatePan's trackpad branch detaches moveMouse. Keep its edge pan and
    // display bounds, but send the new cursor position through the awaited API.
    final display = ffi.ffiModel.rect;
    if (!ffi.imageModel.hasFrame || display == null) return;
    final canvas = ffi.canvasModel;
    final visible = cursor.getVisibleRect();
    final rawPosition = cursor.offset;
    final origin = rawPosition - Offset(cursor.x, cursor.y);
    final position = CursorModel.sanitizeRemoteCursorPosition(
      rawPosition,
      display,
      visibleCenter: visible.center,
      peerPlatform: ffi.ffiModel.pi.platform,
    );

    (double, bool) constrainAxis(double step, double pos, double visibleStart,
        double visibleEnd, double displayStart, double displayExtent) {
      if (step == 0) return (0, false);
      final forward = step > 0;
      final edge = forward ? visibleEnd : visibleStart;
      final displayEdge = forward ? displayStart + displayExtent : displayStart;
      final room = displayEdge - edge.roundToDouble();
      final center = (visibleStart + visibleEnd) / 2;
      final pan = forward
          ? pos + step > center && room > 0
          : pos + step < center && room < 0;
      final limit = pan ? room : edge - pos;
      return (forward ? math.min(step, limit) : math.max(step, limit), pan);
    }

    final (dx, panX) = constrainAxis(delta.dx / canvas.scale, position.dx,
        visible.left, visible.right, origin.dx, display.width);
    final (dy, panY) = constrainAxis(delta.dy / canvas.scale, position.dy,
        visible.top, visible.bottom, origin.dy, display.height);
    if (dx == 0 && dy == 0 && position == rawPosition) return;
    final target = InputModel.getPointInRemoteRect(
        false, ffi.ffiModel.pi.platform, kPointerEventKindMouse,
        kMouseEventTypeDefault, position.dx + dx, position.dy + dy, display);
    if (target == null) return;
    cursor.moveLocal(canvas.x + (target.x - origin.dx) * canvas.scale,
        canvas.y + (target.y - origin.dy) * canvas.scale);
    if (panX && target.x != position.dx) {
      canvas.panX((position.dx - target.x) * canvas.scale);
    }
    if (panY && target.y != position.dy) {
      canvas.panY((position.dy - target.y) * canvas.scale);
    }
    await ffi.inputModel.moveMouse(target.x, target.y);
  }

  Future<void>? flushCursorMoves() {
    final waitForMove = _coalescer.hasCursorMotion;
    final flushed = _coalescer.flush();
    return waitForMove ? flushed : null;
  }

  void discardPendingCursorMove() => _coalescer.discardPendingCursorMove();

  Future<void> sendLeftUp() =>
      ffi.inputModel.sendMouse('up', MouseButtons.left);

  @override
  bool get isCanvasLocked => ffi.canvasModel.locked;

  @override
  void setCanvasLocked(bool locked) => ffi.canvasModel.setLocked(locked);

  @override
  bool isBlocked(Offset localPosition) =>
      ffi.cursorModel.shouldBlock(localPosition.dx, localPosition.dy);

  @override
  bool isInRemoteRect(Offset localPosition) =>
      ffi.cursorModel.isInRemoteRect(localPosition);

  @override
  Future<bool> moveCursorToLocal(Offset localPosition) async {
    final moves = flushCursorMoves();
    if (moves != null) await moves;
    return ffi.cursorModel.move(localPosition.dx, localPosition.dy);
  }

  @override
  Future<void> moveCursorByDelta(Offset delta, {required bool isTouchMode}) {
    return _coalescer.enqueueDeltaMove(delta, isTouchMode: isTouchMode);
  }

  @override
  Future<void> tapMouse(MouseButtons button) async {
    await _coalescer.flush();
    return ffi.inputModel.tap(button);
  }

  @override
  Future<void> mouseDown(MouseButtons button) async {
    final moves = flushCursorMoves();
    if (moves != null) await moves;
    return ffi.inputModel.sendMouse('down', button);
  }

  @override
  Future<void> mouseUp(MouseButtons button) async {
    await _coalescer.flush();
    return ffi.inputModel.sendMouse('up', button);
  }

  @override
  void sendTrackpadScroll(int dx, int dy) =>
      _coalescer.enqueueTrackpadScroll(dx, dy);

  @override
  void panCanvas(Offset delta) {
    ffi.canvasModel.panClamped(delta);
  }

  @override
  void scaleCanvas(double scaleFactor, Offset focalPoint) =>
      ffi.canvasModel.scaleClamped(scaleFactor, focalPoint);

  @override
  void resetCanvas() => ffi.canvasModel.reset();

  @override
  Future<void> sendMacCombo(
    String vkName, {
    bool alt = false,
    bool ctrl = false,
    bool shift = false,
    bool command = false,
  }) async {
    await _coalescer.flush();
    return ffi.inputModel.sendKeyCombo(
      vkName,
      alt: alt,
      ctrl: ctrl,
      shift: shift,
      command: command,
    );
  }

  @override
  void triggerHaptic(MacHapticType type) {
    if (!MacGestureConfigStore.instance.config.hapticsEnabled) {
      return;
    }
    switch (type) {
      case MacHapticType.light:
        unawaited(HapticFeedback.lightImpact());
        break;
      case MacHapticType.medium:
        unawaited(HapticFeedback.mediumImpact());
        break;
      case MacHapticType.selection:
        unawaited(HapticFeedback.selectionClick());
        break;
    }
  }

  @override
  void showStatusHint(String? message, {bool transient = true}) {
    onHint?.call(message, transient: transient);
  }
}
