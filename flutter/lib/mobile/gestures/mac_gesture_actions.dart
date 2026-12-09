import 'dart:async';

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

  Future<void> copy() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint(_isMac ? '复制 ⌘C' : '复制 Ctrl+C');
    return sink.sendMacCombo('VK_C', command: _isMac, ctrl: !_isMac);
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
}

/// Coalesces high-frequency (120–240 Hz) pointer delta moves and trackpad
/// scroll deltas to at most one FFI dispatch per display frame, while allowing
/// synchronous [flush] before clicks/keys to guarantee strict event ordering.
class MacPerFrameInputCoalescer {
  final void Function(Offset delta, bool isTouchMode) onEmitDeltaMove;
  final void Function(int dx, int dy) onEmitTrackpadScroll;
  final void Function(int rawDelta, int sentDelta)? onStats;
  final void Function(VoidCallback flush)? scheduleFlush;

  Offset _pendingDelta = Offset.zero;
  bool _hasPendingDelta = false;
  bool _pendingDeltaTouchMode = false;
  int _pendingScrollDx = 0;
  int _pendingScrollDy = 0;
  bool _flushScheduled = false;

  int rawEventCount = 0;
  int sentEventCount = 0;

  MacPerFrameInputCoalescer({
    required this.onEmitDeltaMove,
    required this.onEmitTrackpadScroll,
    this.onStats,
    this.scheduleFlush,
  });

  void enqueueDeltaMove(Offset delta, {required bool isTouchMode}) {
    if (delta == Offset.zero) return;
    rawEventCount++;
    onStats?.call(1, 0);
    if (_hasPendingDelta && _pendingDeltaTouchMode != isTouchMode) {
      flush();
    }
    _pendingDelta += delta;
    _pendingDeltaTouchMode = isTouchMode;
    _hasPendingDelta = true;
    _ensureScheduled();
  }

  void enqueueTrackpadScroll(int dx, int dy) {
    if (dx == 0 && dy == 0) return;
    rawEventCount++;
    onStats?.call(1, 0);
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

  void flush() {
    _flushScheduled = false;
    var sent = 0;
    if (_hasPendingDelta) {
      final delta = _pendingDelta;
      final touchMode = _pendingDeltaTouchMode;
      _pendingDelta = Offset.zero;
      _hasPendingDelta = false;
      if (delta != Offset.zero) {
        onEmitDeltaMove(delta, touchMode);
        sent++;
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
  }
}

class FfiMacGestureActionSink implements MacGestureActionSink {
  final FFI ffi;
  final void Function(String? message, {bool transient})? onHint;
  late final MacPerFrameInputCoalescer _coalescer;

  FfiMacGestureActionSink(this.ffi, {this.onHint}) {
    _coalescer = MacPerFrameInputCoalescer(
      onEmitDeltaMove: (delta, isTouchMode) {
        unawaited(ffi.cursorModel.updatePan(delta, Offset.zero, isTouchMode));
      },
      onEmitTrackpadScroll: (dx, dy) {
        ffi.inputModel.sendTrackpadScroll(dx, dy);
      },
      onStats: (rawDelta, sentDelta) {
        ffi.qualityMonitorModel.recordInputCoalesce(rawDelta, sentDelta);
      },
    );
  }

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
  Future<bool> moveCursorToLocal(Offset localPosition) {
    _coalescer.flush();
    return ffi.cursorModel.move(localPosition.dx, localPosition.dy);
  }

  @override
  Future<void> moveCursorByDelta(Offset delta, {required bool isTouchMode}) {
    _coalescer.enqueueDeltaMove(delta, isTouchMode: isTouchMode);
    return Future<void>.value();
  }

  @override
  Future<void> tapMouse(MouseButtons button) {
    _coalescer.flush();
    return ffi.inputModel.tap(button);
  }

  @override
  Future<void> mouseDown(MouseButtons button) {
    _coalescer.flush();
    return ffi.inputModel.sendMouse('down', button);
  }

  @override
  Future<void> mouseUp(MouseButtons button) {
    _coalescer.flush();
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
  }) {
    _coalescer.flush();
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
