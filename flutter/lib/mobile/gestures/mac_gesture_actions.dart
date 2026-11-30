import 'dart:async';

import 'package:flutter/services.dart';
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

/// High-level semantic macOS shortcuts that work against stock RustDesk macOS servers.
class MacShortcutDispatcher {
  final MacGestureActionSink sink;

  const MacShortcutDispatcher(this.sink);

  Future<void> missionControl() {
    sink.triggerHaptic(MacHapticType.medium);
    sink.showStatusHint('Mission Control');
    return sink.sendMacCombo('VK_UP', ctrl: true);
  }

  Future<void> appExpose() {
    sink.triggerHaptic(MacHapticType.medium);
    sink.showStatusHint('App Exposé');
    return sink.sendMacCombo('VK_DOWN', ctrl: true);
  }

  Future<void> showDesktop() {
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('显示桌面');
    return sink.sendMacCombo('VK_F11');
  }

  Future<void> switchSpaceLeft() {
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('← 上一桌面');
    return sink.sendMacCombo('VK_LEFT', ctrl: true);
  }

  Future<void> switchSpaceRight() {
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('下一桌面 →');
    return sink.sendMacCombo('VK_RIGHT', ctrl: true);
  }

  Future<void> navigateBack({bool useCmdBracket = true}) {
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('← 后退');
    if (useCmdBracket) {
      return sink.sendMacCombo('VK_LBRACKET', command: true);
    }
    return sink.tapMouse(MouseButtons.back);
  }

  Future<void> navigateForward({bool useCmdBracket = true}) {
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('前进 →');
    if (useCmdBracket) {
      return sink.sendMacCombo('VK_RBRACKET', command: true);
    }
    return sink.tapMouse(MouseButtons.forward);
  }

  Future<void> zoomIn() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint('放大页面');
    return sink.sendMacCombo('VK_PLUS', command: true);
  }

  Future<void> zoomOut() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint('缩小页面');
    return sink.sendMacCombo('VK_MINUS', command: true);
  }

  Future<void> zoomReset() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint('重置缩放');
    return sink.sendMacCombo('VK_0', command: true);
  }

  Future<void> spotlight() {
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('Spotlight');
    return sink.sendMacCombo('VK_SPACE', command: true);
  }

  Future<void> switchApp() {
    sink.triggerHaptic(MacHapticType.light);
    sink.showStatusHint('切换应用');
    return sink.sendMacCombo('VK_TAB', command: true);
  }

  Future<void> copy() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint('复制 ⌘C');
    return sink.sendMacCombo('VK_C', command: true);
  }

  Future<void> paste() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint('粘贴 ⌘V');
    return sink.sendMacCombo('VK_V', command: true);
  }

  Future<void> undo() {
    sink.triggerHaptic(MacHapticType.selection);
    sink.showStatusHint('撤销 ⌘Z');
    return sink.sendMacCombo('VK_Z', command: true);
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
