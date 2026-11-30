import 'dart:async';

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

class FfiMacGestureActionSink implements MacGestureActionSink {
  final FFI ffi;
  final void Function(String? message, {bool transient})? onHint;

  FfiMacGestureActionSink(this.ffi, {this.onHint});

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
  Future<bool> moveCursorToLocal(Offset localPosition) =>
      ffi.cursorModel.move(localPosition.dx, localPosition.dy);

  @override
  Future<void> moveCursorByDelta(Offset delta, {required bool isTouchMode}) =>
      ffi.cursorModel.updatePan(delta, Offset.zero, isTouchMode);

  @override
  Future<void> tapMouse(MouseButtons button) => ffi.inputModel.tap(button);

  @override
  Future<void> mouseDown(MouseButtons button) =>
      ffi.inputModel.sendMouse('down', button);

  @override
  Future<void> mouseUp(MouseButtons button) =>
      ffi.inputModel.sendMouse('up', button);

  @override
  void sendTrackpadScroll(int dx, int dy) =>
      ffi.inputModel.sendTrackpadScroll(dx, dy);

  @override
  void panCanvas(Offset delta) {
    ffi.canvasModel.panX(delta.dx);
    ffi.canvasModel.panY(delta.dy);
  }

  @override
  void scaleCanvas(double scaleFactor, Offset focalPoint) =>
      ffi.canvasModel.updateScale(scaleFactor, focalPoint);

  @override
  void resetCanvas() => ffi.canvasModel.reset();

  @override
  Future<void> sendMacCombo(
    String vkName, {
    bool alt = false,
    bool ctrl = false,
    bool shift = false,
    bool command = false,
  }) =>
      ffi.inputModel.sendKeyCombo(
        vkName,
        alt: alt,
        ctrl: ctrl,
        shift: shift,
        command: command,
      );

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
