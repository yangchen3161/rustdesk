import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_magnifier_overlay.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_controller.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_surface.dart';
import 'package:flutter_hbb/models/desktop_render_texture.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

class _RecordingSink implements MacGestureActionSink {
  _RecordingSink();

  Rect? remoteRect;

  @override
  bool isCanvasLocked = false;

  Offset cursor = Offset.zero;
  final List<Offset> cursorMovesTo = [];
  final List<Offset> cursorDeltas = [];
  final List<Offset> downPositions = [];
  final List<(String, MouseButtons)> mouseEvents = [];
  final List<MacHapticType> haptics = [];
  final List<String?> hints = [];
  int scaleCount = 0;

  @override
  void setCanvasLocked(bool locked) => isCanvasLocked = locked;

  @override
  bool isBlocked(Offset localPosition) => false;

  @override
  bool isInRemoteRect(Offset localPosition) =>
      remoteRect?.contains(localPosition) ?? true;

  @override
  Future<bool> moveCursorToLocal(Offset localPosition) async {
    cursorMovesTo.add(localPosition);
    cursor = localPosition;
    return true;
  }

  @override
  Future<void> moveCursorByDelta(
    Offset delta, {
    required bool isTouchMode,
  }) async {
    cursorDeltas.add(delta);
    cursor += delta;
  }

  @override
  Future<void> tapMouse(MouseButtons button) async {
    mouseEvents.add(('tap', button));
  }

  @override
  Future<void> mouseDown(MouseButtons button) async {
    downPositions.add(cursor);
    mouseEvents.add(('down', button));
  }

  @override
  Future<void> mouseUp(MouseButtons button) async {
    mouseEvents.add(('up', button));
  }

  @override
  void sendTrackpadScroll(int dx, int dy) {}

  @override
  void panCanvas(Offset delta) {}

  @override
  void scaleCanvas(double scaleFactor, Offset focalPoint) {
    scaleCount++;
  }

  @override
  void resetCanvas() {}

  @override
  Future<void> sendMacCombo(
    String vkName, {
    bool alt = false,
    bool ctrl = false,
    bool shift = false,
    bool command = false,
  }) async {}

  @override
  void triggerHaptic(MacHapticType type) => haptics.add(type);

  @override
  void showStatusHint(String? message, {bool transient = true}) =>
      hints.add(message);

  void clear() {
    cursorMovesTo.clear();
    cursorDeltas.clear();
    downPositions.clear();
    mouseEvents.clear();
    haptics.clear();
    hints.clear();
    scaleCount = 0;
  }
}

class _FakeDisplay extends Fake implements Display {
  @override
  final int width;
  @override
  final int height;
  @override
  final double scale = 1.0;

  _FakeDisplay(this.width, this.height);
}

class _FakePeerInfo extends Fake implements PeerInfo {
  final List<Display> _displays;
  _FakePeerInfo(this._displays);

  @override
  String get platform => kPeerPlatformMacOS;

  @override
  List<Display> getCurDisplays() => _displays;
}

class _FakeFfiModel extends ChangeNotifier implements FfiModel {
  @override
  final PeerInfo pi;

  @override
  final Rect? rect;

  @override
  final bool isPeerLinux = false;

  _FakeFfiModel({
    required this.pi,
    required this.rect,
  });

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeCanvasModel extends ChangeNotifier implements CanvasModel {
  @override
  double x;
  @override
  double y;
  @override
  double scale;

  _FakeCanvasModel({
    required this.x,
    required this.y,
    required this.scale,
  });

  @override
  double getAdjustY() => 0.0;

  @override
  bool get locked => false;

  @override
  Size get liveViewportSize => const Size(390, 700);

  @override
  int getDisplayWidth() => 1920;

  @override
  int getDisplayHeight() => 1080;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeCursorModel extends ChangeNotifier implements CursorModel {
  @override
  double x;
  @override
  double y;

  _FakeCursorModel({required this.x, required this.y});

  @override
  bool shouldBlock(double localX, double localY) => false;

  @override
  bool isInRemoteRect(Offset localPosition) => true;

  @override
  Future<bool> move(double localX, double localY) async {
    x = localX;
    y = localY;
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeInputModel extends Fake implements InputModel {
  final List<(String, MouseButtons)> mouseCalls = [];

  @override
  Future<void> runRemotePointerSequence(Future<void> Function() action) =>
      action();

  @override
  Future<void> sendMouse(String type, MouseButtons button) async {
    mouseCalls.add((type, button));
  }

  @override
  Future<void> moveMouse(double x, double y, {bool touchMove = false}) async {}
}

class _FakeImageModel extends ChangeNotifier implements ImageModel {
  @override
  bool useTextureRender;
  @override
  bool hasTextureFrame;
  @override
  ui.Image? image;

  _FakeImageModel({
    required this.useTextureRender,
    required this.hasTextureFrame,
    this.image,
  });

  @override
  bool get hasFrame => (useTextureRender && hasTextureFrame) || image != null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeTextureModel extends Fake implements TextureModel {
  @override
  final RxInt mobileTextureId;

  _FakeTextureModel(int id) : mobileTextureId = id.obs;
}

class _FakeFFI extends Fake implements FFI {
  @override
  final FfiModel ffiModel;
  @override
  final CanvasModel canvasModel;
  @override
  final CursorModel cursorModel;
  @override
  final ImageModel imageModel;
  @override
  final TextureModel textureModel;
  @override
  final InputModel inputModel;

  _FakeFFI({
    required this.ffiModel,
    required this.canvasModel,
    required this.cursorModel,
    required this.imageModel,
    required this.textureModel,
    InputModel? inputModel,
  }) : inputModel = inputModel ?? _FakeInputModel();
}

PointerDownEvent _down(int pointer, Offset pos, int ms) => PointerDownEvent(
      pointer: pointer,
      position: pos,
      timeStamp: Duration(milliseconds: ms),
      kind: PointerDeviceKind.touch,
    );

PointerMoveEvent _move(int pointer, Offset pos, int ms) => PointerMoveEvent(
      pointer: pointer,
      position: pos,
      timeStamp: Duration(milliseconds: ms),
      kind: PointerDeviceKind.touch,
    );

PointerUpEvent _up(int pointer, Offset pos, int ms) => PointerUpEvent(
      pointer: pointer,
      position: pos,
      timeStamp: Duration(milliseconds: ms),
      kind: PointerDeviceKind.touch,
    );

PointerCancelEvent _cancel(int pointer, Offset pos, int ms) =>
    PointerCancelEvent(
      pointer: pointer,
      position: pos,
      timeStamp: Duration(milliseconds: ms),
      kind: PointerDeviceKind.touch,
    );

Future<ui.Image> _createDummyImage(int width, int height) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = const Color(0xFF1E293B),
  );
  final picture = recorder.endRecording();
  return picture.toImage(width, height);
}

void main() {
  group('Two-stage magnifier gesture state machine (Scheme A · 1.0s dwell)',
      () {
    testWidgets(
      'quick tap and quick swipe never flash magnifier',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            enableDirectTouchMagnifier: true,
          ),
        );
        try {
          // Quick tap (< 200ms)
          controller.handlePointerDown(_down(1, const Offset(150, 200), 0));
          await tester.pump(const Duration(milliseconds: 120));
          expect(bus.magnifier, isNull);
          controller.handlePointerUp(_up(1, const Offset(150, 200), 120));
          await tester.pump(const Duration(milliseconds: 40));
          expect(bus.magnifier, isNull);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // Quick swipe well outside double-tap window (< 200ms hold)
          sink.clear();
          controller.handlePointerDown(_down(2, const Offset(150, 200), 800));
          await tester.pump(const Duration(milliseconds: 80));
          controller.handlePointerMove(_move(2, const Offset(200, 200), 880));
          await tester.pump(const Duration(milliseconds: 400));
          expect(bus.magnifier, isNull);
          controller.handlePointerUp(_up(2, const Offset(200, 200), 1280));
        } finally {
          controller.dispose();
        }
      },
    );

    testWidgets(
      'directTouch: hold 200ms opens white magnifier, slide locates cursor, 1.0s steady dwell locks blue selection without progress ring',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            enableDirectTouchMagnifier: true,
          ),
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(120, 200), 0));
          await tester.pump(const Duration(milliseconds: 199));
          expect(bus.magnifier, isNull);

          // At 200ms -> Stage 1 white magnifier immediately opens!
          await tester.pump(const Duration(milliseconds: 1));
          expect(controller.phase, MacGesturePhase.magnifierPreview);
          expect(bus.magnifier?.mode, MacMagnifierMode.locating);
          expect(bus.magnifier?.anchorLocalPos, const Offset(120, 200));
          expect(bus.magnifier?.rightClickReady, isFalse);
          expect(sink.mouseEvents, isEmpty);

          // Slide >= 6px enters Stage 1 cursor locating (left button still NOT pressed).
          controller.handlePointerMove(_move(1, const Offset(136, 200), 230));
          expect(controller.phase, MacGesturePhase.magnifierLocating);
          expect(bus.magnifier?.mode, MacMagnifierMode.locating);
          expect(controller.isLeftButtonHeld, isFalse);
          await tester.pump();
          expect(sink.mouseEvents, isEmpty);

          // Moving > 6px resets the 1.0s dwell timer so user can glide freely.
          await tester.pump(const Duration(milliseconds: 600));
          controller.handlePointerMove(_move(1, const Offset(160, 200), 830));
          await tester.pump(const Duration(milliseconds: 990));
          expect(controller.phase, MacGesturePhase.magnifierLocating);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.magnifier?.mode, MacMagnifierMode.locating);

          // Small 3px thumb tremor (<= 6px slop) does NOT reset the 1.0s timer.
          controller.handlePointerMove(_move(1, const Offset(163, 200), 1820));
          await tester.pump(const Duration(milliseconds: 10));

          // At exactly 1000ms steady -> silently promotes with haptic to Stage 2 BLUE selecting!
          expect(controller.phase, MacGesturePhase.dragging);
          expect(controller.isLeftButtonHeld, isTrue);
          expect(bus.magnifier?.mode, MacMagnifierMode.selecting);
          expect(bus.magnifier?.anchorLocalPos, const Offset(163, 200));
          expect(sink.haptics.last, MacHapticType.medium);
          await tester.pump();
          expect(sink.downPositions, [const Offset(163, 200)]);
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);

          // Continue dragging to select text.
          controller.handlePointerMove(_move(1, const Offset(240, 200), 1860));
          await tester.pump();
          expect(sink.cursorMovesTo.last, const Offset(240, 200));
          expect(bus.magnifier?.anchorLocalPos, const Offset(240, 200));

          // Lift releases left button ONCE and hides magnifier.
          controller.handlePointerUp(_up(1, const Offset(240, 200), 1890));
          await tester.pump(const Duration(milliseconds: 40));
          expect(controller.phase, MacGesturePhase.idle);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.magnifier, isNull);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );
        } finally {
          controller.dispose();
        }
      },
    );

    testWidgets(
      'directTouch: lifting in Stage 1 locating emits precision left click at positioned spot',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            enableDirectTouchMagnifier: true,
          ),
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(100, 100), 0));
          await tester.pump(const Duration(milliseconds: 210));
          controller.handlePointerMove(_move(1, const Offset(142, 118), 240));
          expect(controller.phase, MacGesturePhase.magnifierLocating);
          await tester.pump(const Duration(milliseconds: 100));

          // Lift before 1.0s dwell -> precision left click at (142, 118)!
          controller.handlePointerUp(_up(1, const Offset(142, 118), 340));
          await tester.pump(const Duration(milliseconds: 50));
          expect(bus.magnifier, isNull);
          expect(sink.cursor, const Offset(142, 118));
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );
        } finally {
          controller.dispose();
        }
      },
    );

    testWidgets(
      'two-hand instant selection: 2nd finger tap during locating promotes immediately and supports both lift orders',
      (tester) async {
        for (final auxLiftsFirst in [true, false]) {
          final sink = _RecordingSink();
          final bus = MacTouchFeedbackBus();
          final controller = MacTouchGestureController(
            sink: sink,
            feedback: bus,
            configProvider: () => const MacGestureConfig(
              preset: MacGesturePreset.directTouchScroll,
              enableDirectTouchMagnifier: true,
            ),
          );
          try {
            controller.handlePointerDown(_down(1, const Offset(100, 200), 0));
            await tester.pump(const Duration(milliseconds: 210));
            controller.handlePointerMove(_move(1, const Offset(130, 200), 230));
            expect(controller.phase, MacGesturePhase.magnifierLocating);

            // 2nd finger taps canvas -> 0ms instant promotion to Stage 2 BLUE!
            controller.handlePointerDown(_down(2, const Offset(60, 420), 250));
            expect(controller.phase, MacGesturePhase.dragging);
            expect(controller.isLeftButtonHeld, isTrue);
            expect(bus.magnifier?.mode, MacMagnifierMode.selecting);
            await tester.pump();
            expect(sink.mouseEvents, [('down', MouseButtons.left)]);

            // Primary finger continues selecting even while aux finger is still down.
            controller.handlePointerMove(_move(1, const Offset(180, 200), 270));
            await tester.pump();
            expect(sink.cursorMovesTo.last, const Offset(180, 200));

            if (auxLiftsFirst) {
              // Canceling or lifting aux pointer must NOT interrupt finger 1's active drag!
              controller.handlePointerCancel(_cancel(2, const Offset(60, 420), 290));
              expect(controller.phase, MacGesturePhase.dragging);
              expect(controller.isLeftButtonHeld, isTrue);

              controller
                  .handlePointerMove(_move(1, const Offset(220, 200), 310));
              await tester.pump();
              expect(sink.cursorMovesTo.last, const Offset(220, 200));

              controller.handlePointerUp(_up(1, const Offset(220, 200), 330));
            } else {
              // Primary finger lifts first -> immediately releases left hold!
              controller.handlePointerUp(_up(1, const Offset(180, 200), 290));
              await tester.pump();
              expect(controller.isLeftButtonHeld, isFalse);
              expect(bus.magnifier, isNull);
              expect(
                sink.mouseEvents,
                [('down', MouseButtons.left), ('up', MouseButtons.left)],
              );
              controller.handlePointerUp(_up(2, const Offset(60, 420), 310));
            }
            await tester.pump(const Duration(milliseconds: 40));
            expect(controller.phase, MacGesturePhase.idle);
            expect(controller.isLeftButtonHeld, isFalse);
            expect(bus.magnifier, isNull);
            expect(
              sink.mouseEvents,
              [('down', MouseButtons.left), ('up', MouseButtons.left)],
            );
          } finally {
            controller.dispose();
          }
        }
      },
    );

    testWidgets(
      'slow 2-finger pinch during magnifierPreview still zooms and dismisses magnifier (zero conflict)',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            enableDirectTouchMagnifier: true,
          ),
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(140, 220), 0));
          await tester.pump(const Duration(milliseconds: 220));
          expect(controller.phase, MacGesturePhase.magnifierPreview);
          expect(bus.magnifier, isNotNull);

          // 2nd finger lands BEFORE finger 1 moves -> normal 2-finger pinch!
          controller.handlePointerDown(_down(2, const Offset(240, 220), 230));
          expect(controller.phase, MacGesturePhase.twoFingerUndecided);
          expect(bus.magnifier, isNull);
          expect(controller.isLeftButtonHeld, isFalse);

          controller.handlePointerMove(_move(1, const Offset(100, 220), 250));
          controller.handlePointerMove(_move(2, const Offset(280, 220), 250));
          expect(controller.phase, MacGesturePhase.twoFingerCanvas);
          expect(sink.scaleCount, greaterThan(0));
          expect(sink.mouseEvents, isEmpty);

          controller.handlePointerUp(_up(2, const Offset(280, 220), 270));
          controller.handlePointerUp(_up(1, const Offset(100, 220), 280));
        } finally {
          controller.dispose();
        }
      },
    );

    testWidgets(
      'double-tap & hold drag immediately activates Stage 2 blue magnifier',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            enableDirectTouchMagnifier: true,
          ),
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(150, 200), 0));
          controller.handlePointerUp(_up(1, const Offset(150, 200), 40));
          await tester.pump(const Duration(milliseconds: 60));
          sink.clear();

          controller.handlePointerDown(_down(2, const Offset(152, 200), 100));
          controller.handlePointerMove(_move(2, const Offset(190, 200), 120));
          expect(controller.phase, MacGesturePhase.dragging);
          expect(bus.magnifier?.mode, MacMagnifierMode.selecting);
          expect(bus.magnifier?.anchorLocalPos, const Offset(190, 200));

          controller.handlePointerUp(_up(2, const Offset(190, 200), 160));
          await tester.pump(const Duration(milliseconds: 40));
          expect(bus.magnifier, isNull);
        } finally {
          controller.dispose();
        }
      },
    );

    testWidgets(
      'B6 regression: pre-200ms thumb roll (<16px) + tiny digitizer jitter at 210ms preserves 420ms right-click',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            enableDirectTouchMagnifier: true,
          ),
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(150, 200), 0));
          // 8px natural thumb roll before 200ms stays under kTouchSlop (16px).
          controller.handlePointerMove(_move(1, const Offset(158, 200), 120));
          await tester.pump(const Duration(milliseconds: 210));
          expect(controller.phase, MacGesturePhase.magnifierPreview);

          // Tiny 1px digitizer jitter at 215ms must NOT cancel right-click arming.
          controller.handlePointerMove(_move(1, const Offset(159, 200), 215));
          expect(controller.phase, MacGesturePhase.magnifierPreview);

          await tester.pump(const Duration(milliseconds: 220));
          expect(controller.phase, MacGesturePhase.longPressArmed);
          controller.handlePointerUp(_up(1, const Offset(159, 200), 440));
          await tester.pump(const Duration(milliseconds: 40));
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.right), ('up', MouseButtons.right)],
          );
          expect(bus.magnifier, isNull);
        } finally {
          controller.dispose();
        }
      },
    );

    testWidgets(
      'B2 & B3 regression: pressing/releasing virtual Left during locating emits no stray deselecting click and clears blue magnifier immediately',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            enableDirectTouchMagnifier: true,
          ),
        );
        try {
          // 1. Virtual Left pressed & released during locating -> lifting canvas finger must NOT click.
          controller.handlePointerDown(_down(1, const Offset(100, 200), 0));
          await tester.pump(const Duration(milliseconds: 210));
          controller.handlePointerMove(_move(1, const Offset(130, 200), 230));
          expect(controller.phase, MacGesturePhase.magnifierLocating);
          await tester.pump();
          sink.clear();

          bus.acquireLeftHold(MacLeftHolder.virtualLeft, sink);
          await tester.pump();
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);
          bus.releaseLeftHold(MacLeftHolder.virtualLeft, sink);
          await tester.pump();
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          controller.handlePointerUp(_up(1, const Offset(130, 200), 350));
          await tester.pump(const Duration(milliseconds: 50));
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // 2. Virtual Left held while canvas finger touches & moves, then Virtual Left releases
          // while canvas finger stays down -> BLUE magnifier clears immediately!
          sink.clear();
          bus.acquireLeftHold(MacLeftHolder.virtualLeft, sink);
          await tester.pump();
          controller.handlePointerDown(_down(2, const Offset(150, 220), 500));
          expect(bus.magnifier?.mode, MacMagnifierMode.selecting);

          bus.releaseLeftHold(MacLeftHolder.virtualLeft, sink);
          await tester.pump();
          expect(bus.magnifier, isNull);

          controller.handlePointerMove(_move(2, const Offset(180, 220), 540));
          expect(bus.magnifier, isNull);
          controller.handlePointerUp(_up(2, const Offset(180, 220), 560));
          await tester.pump();
        } finally {
          controller.dispose();
        }
      },
    );

    testWidgets(
      'B4 regression: primary lifting before aux finger clears aux ID so subsequent 2-finger pinch works and 3rd finger clears drag halo',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            enableDirectTouchMagnifier: true,
          ),
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(100, 200), 0));
          await tester.pump(const Duration(milliseconds: 210));
          controller.handlePointerMove(_move(1, const Offset(130, 200), 230));
          controller.handlePointerDown(_down(2, const Offset(60, 420), 250));
          expect(controller.phase, MacGesturePhase.dragging);

          // Primary finger 1 lifts FIRST while aux finger 2 stays down.
          controller.handlePointerUp(_up(1, const Offset(130, 200), 280));
          await tester.pump();
          expect(controller.isLeftButtonHeld, isFalse);

          // Now finger 3 lands while finger 2 is still down -> clean 2-finger pinch!
          controller.handlePointerDown(_down(3, const Offset(220, 420), 300));
          expect(controller.phase, MacGesturePhase.twoFingerUndecided);
          controller.handlePointerMove(_move(2, const Offset(20, 420), 320));
          controller.handlePointerMove(_move(3, const Offset(260, 420), 320));
          expect(controller.phase, MacGesturePhase.twoFingerCanvas);
          expect(sink.scaleCount, greaterThan(0));
          controller.handlePointerUp(_up(3, const Offset(260, 420), 340));
          controller.handlePointerUp(_up(2, const Offset(20, 420), 350));

          // 3rd finger landing during 2-finger promoted drag clears drag halo cleanly.
          sink.clear();
          controller.handlePointerDown(_down(4, const Offset(100, 200), 600));
          await tester.pump(const Duration(milliseconds: 210));
          controller.handlePointerMove(_move(4, const Offset(130, 200), 830));
          controller.handlePointerDown(_down(5, const Offset(60, 420), 850));
          expect(bus.dragPosition, isNotNull);

          controller.handlePointerDown(_down(6, const Offset(200, 300), 870));
          expect(controller.phase, MacGesturePhase.threeFingerTracking);
          expect(bus.dragPosition, isNull);
          expect(bus.magnifier, isNull);
          expect(controller.isLeftButtonHeld, isFalse);
          controller.handlePointerUp(_up(6, const Offset(200, 300), 900));
          controller.handlePointerUp(_up(5, const Offset(60, 420), 910));
          controller.handlePointerUp(_up(4, const Offset(130, 200), 920));
          await tester.pump();
        } finally {
          controller.dispose();
        }
      },
    );

    testWidgets(
      'R2-B1 regression: enhancedTrackpad single-finger cursorMoving lift keeps reticle lingering until idle fade delay',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.enhancedTrackpad,
          ),
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(100, 100), 0));
          controller.handlePointerMove(_move(1, const Offset(140, 100), 30));
          expect(controller.phase, MacGesturePhase.cursorMoving);
          expect(bus.reticleVisible, isTrue);

          controller.handlePointerUp(_up(1, const Offset(140, 100), 50));
          await tester.pump(const Duration(milliseconds: 500));
          // Must STILL linger during kReticleIdleFadeDelay (1400ms)!
          expect(bus.reticleVisible, isTrue);

          await tester.pump(const Duration(milliseconds: 1000));
          expect(bus.reticleVisible, isFalse);
        } finally {
          controller.dispose();
        }
      },
    );
  });

  group('Magnifier geometry & placement math', () {
    test('computeMagnifierZoom scales smoothly across zoom levels', () {
      expect(computeMagnifierZoom(canvasScale: 0.2), closeTo(2.4, 0.001));
      expect(computeMagnifierZoom(canvasScale: 0.4), closeTo(2.4, 0.001));
      expect(computeMagnifierZoom(canvasScale: 2.0), closeTo(1.6, 0.001));
      expect(computeMagnifierZoom(canvasScale: 4.0), closeTo(1.4, 0.001));
    });

    test('computeMagnifierPlacement flips below near top edge and sideways on short landscape',
        () {
      // Standard portrait center -> floats above finger
      final above = computeMagnifierPlacement(
        anchorPos: const Offset(195, 360),
        viewportSize: const Size(390, 700),
        safePadding: const EdgeInsets.only(top: 32, bottom: 20),
        isDirectTouch: true,
        isLandscape: false,
      );
      expect(above.pointerSide, MacMagnifierPointerSide.bottom);
      expect(above.rect.bottom, lessThan(360));

      // Near top menu bar -> flips below finger
      final below = computeMagnifierPlacement(
        anchorPos: const Offset(195, 65),
        viewportSize: const Size(390, 700),
        safePadding: const EdgeInsets.only(top: 32, bottom: 20),
        isDirectTouch: true,
        isLandscape: false,
      );
      expect(below.pointerSide, MacMagnifierPointerSide.top);
      expect(below.rect.top, greaterThan(65));

      // Short landscape viewport where mid-height leaves room neither above nor below
      final sideways = computeMagnifierPlacement(
        anchorPos: const Offset(360, 110),
        viewportSize: const Size(680, 210),
        safePadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
        isDirectTouch: true,
        isLandscape: true,
      );
      expect(sideways.pointerSide, MacMagnifierPointerSide.right);
      expect(sideways.rect.right, lessThan(360));

      // Avoids overlapping virtual mouse pill
      const vmRect = Rect.fromLTWH(160, 190, 216, 46);
      final avoided = computeMagnifierPlacement(
        anchorPos: const Offset(220, 340),
        viewportSize: const Size(390, 700),
        safePadding: EdgeInsets.zero,
        isDirectTouch: true,
        isLandscape: false,
        avoidRects: const [vmRect],
      );
      expect(avoided.rect.overlaps(vmRect), isFalse);
    });
  });

  group('MacMagnifierOverlay widget rendering', () {
    testWidgets(
      'renders native GPU Texture centered on focal point in Stage 1 and switches cleanly to Stage 2 blue tag with zero progress indicator',
      (tester) async {
        final store = MacGestureConfigStore.instance;
        final saved = store.config;
        await store.update(const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
          enableDirectTouchMagnifier: true,
        ));
        addTearDown(() => store.update(saved));
        final bus = MacTouchFeedbackBus();
        final ffi = _FakeFFI(
          ffiModel: _FakeFfiModel(
            pi: _FakePeerInfo([_FakeDisplay(1920, 1080)]),
            rect: const Rect.fromLTWH(0, 0, 1920, 1080),
          ),
          canvasModel: _FakeCanvasModel(x: 0, y: 120, scale: 0.2),
          cursorModel: _FakeCursorModel(x: 960, y: 540),
          imageModel: _FakeImageModel(
            useTextureRender: true,
            hasTextureFrame: true,
          ),
          textureModel: _FakeTextureModel(42),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: SizedBox(
              width: 390,
              height: 700,
              child: MacMagnifierOverlay(ffi: ffi, bus: bus),
            ),
          ),
        );

        // Idle -> hidden
        expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);

        // Stage 1 locating -> white loupe + native Texture(42), NO progress indicator
        bus.updateMagnifier(const MacMagnifierState(
          mode: MacMagnifierMode.locating,
          anchorLocalPos: Offset(192, 228),
          isDirectTouch: true,
        ));
        await tester.pump();

        expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('mac-magnifier-texture-42')),
          findsOneWidget,
        );
        expect(find.text('定位光标 · 2.4x'), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.byType(LinearProgressIndicator), findsNothing);

        // Stage 2 selecting -> blue loupe tag (while left hold is active)
        bus.acquireLeftHold(MacLeftHolder.canvasDrag, null);
        bus.updateMagnifier(const MacMagnifierState(
          mode: MacMagnifierMode.selecting,
          anchorLocalPos: Offset(230, 228),
          isDirectTouch: true,
        ));
        await tester.pump();
        expect(find.text('选字中 · 2.4x'), findsOneWidget);

        // Releasing left hold automatically hides Stage 2 selecting magnifier (B3)
        bus.releaseLeftHold(MacLeftHolder.canvasDrag, null);
        await tester.pump();
        expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);
      },
    );

    testWidgets(
      'B5 regression: rebuilds on first GPU frame arrival and never paints a disposed ui.Image when textureId < 0 falls back to software',
      (tester) async {
        final store = MacGestureConfigStore.instance;
        final saved = store.config;
        await store.update(const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
          enableDirectTouchMagnifier: true,
        ));
        addTearDown(() => store.update(saved));
        final img1 = await _createDummyImage(640, 360);
        final img2 = await _createDummyImage(640, 360);
        addTearDown(img2.dispose);

        final imageModel = _FakeImageModel(
          useTextureRender: true,
          hasTextureFrame: false,
          image: null,
        );
        final textureModel = _FakeTextureModel(-1);
        final bus = MacTouchFeedbackBus();
        final ffi = _FakeFFI(
          ffiModel: _FakeFfiModel(
            pi: _FakePeerInfo([_FakeDisplay(640, 360)]),
            rect: const Rect.fromLTWH(0, 0, 640, 360),
          ),
          canvasModel: _FakeCanvasModel(x: 0, y: 100, scale: 0.5),
          cursorModel: _FakeCursorModel(x: 320, y: 180),
          imageModel: imageModel,
          textureModel: textureModel,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: SizedBox(
              width: 390,
              height: 700,
              child: MacMagnifierOverlay(ffi: ffi, bus: bus),
            ),
          ),
        );

        // Activate magnifier BEFORE first frame arrives -> hidden safely.
        bus.updateMagnifier(const MacMagnifierState(
          mode: MacMagnifierMode.locating,
          anchorLocalPos: Offset(160, 200),
          isDirectTouch: true,
        ));
        await tester.pump();
        expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);

        // Software fallback frame arrives while useTextureRender && hasTextureFrame == true, tid == -1
        imageModel.hasTextureFrame = true;
        imageModel.image = img1;
        imageModel.notifyListeners();
        await tester.pump();
        expect(
          find.byKey(const ValueKey('mac-magnifier-software-canvas')),
          findsOneWidget,
        );

        // Replace and dispose img1 -> overlay MUST rebuild to img2 without painting disposed img1!
        imageModel.image = img2;
        img1.dispose();
        imageModel.notifyListeners();
        await tester.pump();
        expect(
          find.byKey(const ValueKey('mac-magnifier-software-canvas')),
          findsOneWidget,
        );

        // Now GPU texture becomes valid -> switches cleanly to Texture(77)
        textureModel.mobileTextureId.value = 77;
        await tester.pump();
        expect(
          find.byKey(const ValueKey('mac-magnifier-texture-77')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'falls back to software ui.Image painter when texture render is off and suppresses virtualLeft quick-tap flash (<150ms)',
      (tester) async {
        final store = MacGestureConfigStore.instance;
        final saved = store.config;
        await store.update(const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
          enableDirectTouchMagnifier: true,
        ));
        addTearDown(() => store.update(saved));
        final img = await _createDummyImage(640, 360);
        addTearDown(img.dispose);

        final bus = MacTouchFeedbackBus();
        final ffi = _FakeFFI(
          ffiModel: _FakeFfiModel(
            pi: _FakePeerInfo([_FakeDisplay(640, 360)]),
            rect: const Rect.fromLTWH(0, 0, 640, 360),
          ),
          canvasModel: _FakeCanvasModel(x: 0, y: 100, scale: 0.5),
          cursorModel: _FakeCursorModel(x: 320, y: 180),
          imageModel: _FakeImageModel(
            useTextureRender: false,
            hasTextureFrame: false,
            image: img,
          ),
          textureModel: _FakeTextureModel(-1),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: SizedBox(
              width: 390,
              height: 700,
              child: MacMagnifierOverlay(ffi: ffi, bus: bus),
            ),
          ),
        );

        // Virtual mouse quick tap (< 150ms) does NOT flash magnifier
        bus.setVirtualLeftButtonHeld(true);
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);
        bus.setVirtualLeftButtonHeld(false);
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);

        // Sustained virtual mouse Left hold (>= 150ms) reveals software-sampled blue magnifier
        bus.setVirtualLeftButtonHeld(true);
        await tester.pump(const Duration(milliseconds: 160));
        expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('mac-magnifier-software-canvas')),
          findsOneWidget,
        );
        expect(find.text('选字中 · 2.4x'), findsOneWidget);

        bus.setVirtualLeftButtonHeld(false);
        await tester.pump();
        expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);
      },
    );

    testWidgets(
      'enhancedTrackpad suppresses magnifier overlay during long-press drag, tap-drag, and virtual Left hold',
      (tester) async {
        final store = MacGestureConfigStore.instance;
        final saved = store.config;
        await store.update(const MacGestureConfig(
          preset: MacGesturePreset.enhancedTrackpad,
          autoCopyOnMagnifierSelectMacOs: true,
        ));
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => store.config,
        );
        final ffi = _FakeFFI(
          ffiModel: _FakeFfiModel(
            pi: _FakePeerInfo([_FakeDisplay(1920, 1080)]),
            rect: const Rect.fromLTWH(0, 0, 1920, 1080),
          ),
          canvasModel: _FakeCanvasModel(x: 0, y: 120, scale: 0.2),
          cursorModel: _FakeCursorModel(x: 960, y: 540),
          imageModel: _FakeImageModel(
            useTextureRender: true,
            hasTextureFrame: true,
          ),
          textureModel: _FakeTextureModel(42),
        );
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: SizedBox(
                width: 390,
                height: 700,
                child: MacMagnifierOverlay(
                  ffi: ffi,
                  bus: bus,
                  configStore: store,
                ),
              ),
            ),
          );

          // 1. Long-press + slide drags freely immediately with no magnifier or selection pill.
          controller.handlePointerDown(_down(1, const Offset(150, 200), 0));
          await tester.pump(const Duration(milliseconds: 250));
          expect(bus.magnifier, isNull);
          expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);

          await tester.pump(const Duration(milliseconds: 200));
          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(bus.magnifier, isNull);

          controller.handlePointerMove(_move(1, const Offset(175, 210), 470));
          await tester.pump();
          expect(controller.phase, MacGesturePhase.dragging);
          expect(controller.isLeftButtonHeld, isTrue);
          expect(bus.magnifier, isNull);
          expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);

          controller.handlePointerUp(_up(1, const Offset(175, 210), 500));
          await tester.pump(const Duration(milliseconds: 100));
          expect(bus.selectionMenu, isNull);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // 2. Tap-and-drag drags freely with no magnifier.
          sink.clear();
          controller.handlePointerDown(_down(2, const Offset(150, 200), 800));
          controller.handlePointerUp(_up(2, const Offset(150, 200), 840));
          await tester.pump(const Duration(milliseconds: 40));
          controller.handlePointerDown(_down(3, const Offset(152, 200), 900));
          controller.handlePointerMove(_move(3, const Offset(190, 210), 930));
          await tester.pump();
          expect(controller.phase, MacGesturePhase.dragging);
          expect(bus.magnifier, isNull);
          expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);
          controller.handlePointerUp(_up(3, const Offset(190, 210), 960));
          await tester.pump(const Duration(milliseconds: 40));

          // 3. Sustained virtual Left hold in trackpad mode does NOT pop up magnifier.
          bus.setVirtualLeftButtonHeld(true);
          await tester.pump(const Duration(milliseconds: 250));
          expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);
          controller.handlePointerDown(_down(4, const Offset(150, 200), 1300));
          controller.handlePointerMove(_move(4, const Offset(200, 200), 1340));
          await tester.pump();
          expect(bus.magnifier, isNull);
          expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);
          controller.handlePointerUp(_up(4, const Offset(200, 200), 1370));
          bus.setVirtualLeftButtonHeld(false);
          await tester.pump(const Duration(milliseconds: 1500));
        } finally {
          controller.dispose();
          bus.resetAll();
          await store.update(saved);
        }
      },
    );

    testWidgets(
      'directTouchScroll default (enableDirectTouchMagnifier: false) drags windows immediately on long-press and suppresses magnifier overlay',
      (tester) async {
        const defaults = MacGestureConfig();
        expect(defaults.enableDirectTouchMagnifier, isFalse);
        final enabled = defaults.copyWith(enableDirectTouchMagnifier: true);
        expect(enabled.enableDirectTouchMagnifier, isTrue);
        expect(
          MacGestureConfig.fromJson(enabled.toJson())
              .enableDirectTouchMagnifier,
          isTrue,
        );
        expect(
          MacGestureConfig.fromJson(const {'preset': 'directTouchScroll'})
              .enableDirectTouchMagnifier,
          isFalse,
        );

        final store = MacGestureConfigStore.instance;
        final saved = store.config;
        await store.update(const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
          autoCopyOnMagnifierSelectMacOs: true,
        ));
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => store.config,
        );
        final ffi = _FakeFFI(
          ffiModel: _FakeFfiModel(
            pi: _FakePeerInfo([_FakeDisplay(1920, 1080)]),
            rect: const Rect.fromLTWH(0, 0, 1920, 1080),
          ),
          canvasModel: _FakeCanvasModel(x: 0, y: 120, scale: 0.2),
          cursorModel: _FakeCursorModel(x: 960, y: 540),
          imageModel: _FakeImageModel(
            useTextureRender: true,
            hasTextureFrame: true,
          ),
          textureModel: _FakeTextureModel(42),
        );
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: SizedBox(
                width: 390,
                height: 700,
                child: MacMagnifierOverlay(
                  ffi: ffi,
                  bus: bus,
                  configStore: store,
                ),
              ),
            ),
          );

          // 1. Long-press + slide drags window immediately anchored at titlebar (150, 200) with no magnifier or selection pill.
          controller.handlePointerDown(_down(1, const Offset(150, 200), 0));
          await tester.pump(const Duration(milliseconds: 250));
          expect(controller.phase, MacGesturePhase.singlePending);
          expect(bus.magnifier, isNull);
          expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);

          await tester.pump(const Duration(milliseconds: 200));
          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(bus.magnifier, isNull);
          expect(sink.hints.last, '松手右键 · 拖动左键拖拽');
          expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);
          sink.clear();

          controller.handlePointerMove(_move(1, const Offset(175, 210), 470));
          await tester.pump();
          expect(controller.phase, MacGesturePhase.dragging);
          expect(controller.isLeftButtonHeld, isTrue);
          expect(bus.magnifier, isNull);
          expect(sink.hints.last, '拖拽中');
          expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);
          expect(sink.downPositions, [const Offset(150, 200)]);
          expect(
            sink.cursorMovesTo,
            [const Offset(150, 200), const Offset(175, 210)],
          );
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);

          controller.handlePointerMove(_move(1, const Offset(230, 260), 500));
          await tester.pump();
          expect(bus.magnifier, isNull);
          expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);
          expect(sink.cursorMovesTo.last, const Offset(230, 260));

          controller.handlePointerUp(_up(1, const Offset(230, 260), 530));
          await tester.pump(const Duration(milliseconds: 100));
          expect(bus.selectionMenu, isNull);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // 2. Double-tap-and-drag drags freely with no magnifier.
          sink.clear();
          controller.handlePointerDown(_down(2, const Offset(150, 200), 800));
          controller.handlePointerUp(_up(2, const Offset(150, 200), 840));
          await tester.pump(const Duration(milliseconds: 40));
          controller.handlePointerDown(_down(3, const Offset(152, 200), 900));
          controller.handlePointerMove(_move(3, const Offset(190, 210), 930));
          await tester.pump();
          expect(controller.phase, MacGesturePhase.dragging);
          expect(bus.magnifier, isNull);
          expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);
          controller.handlePointerUp(_up(3, const Offset(190, 210), 960));
          await tester.pump(const Duration(milliseconds: 40));

          // 3. Sustained virtual Left hold in default direct-touch mode does NOT pop up magnifier.
          bus.setVirtualLeftButtonHeld(true);
          await tester.pump(const Duration(milliseconds: 250));
          expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);
          controller.handlePointerDown(_down(4, const Offset(150, 200), 1300));
          controller.handlePointerMove(_move(4, const Offset(200, 200), 1340));
          await tester.pump();
          expect(bus.magnifier, isNull);
          expect(find.byKey(const ValueKey('mac-magnifier-loupe')), findsNothing);
          controller.handlePointerUp(_up(4, const Offset(200, 200), 1370));
          bus.setVirtualLeftButtonHeld(false);
          await tester.pump(const Duration(milliseconds: 1500));
        } finally {
          controller.dispose();
          bus.resetAll();
          await store.update(saved);
        }
      },
    );

    testWidgets(
      'mid-gesture enableDirectTouchMagnifier true -> false hides loupe and quick-select button, unblocks hints, and blocks dwell promotion',
      (tester) async {
        final store = MacGestureConfigStore.instance;
        final saved = store.config;
        await store.update(const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
          enableDirectTouchMagnifier: true,
        ));
        final bus = MacTouchFeedbackBus();
        final inputModel = _FakeInputModel();
        final ffi = _FakeFFI(
          ffiModel: _FakeFfiModel(
            pi: _FakePeerInfo([_FakeDisplay(1920, 1080)]),
            rect: const Rect.fromLTWH(0, 0, 1920, 1080),
          ),
          canvasModel: _FakeCanvasModel(x: 0, y: 120, scale: 0.2),
          cursorModel: _FakeCursorModel(x: 960, y: 540),
          imageModel: _FakeImageModel(
            useTextureRender: true,
            hasTextureFrame: true,
          ),
          textureModel: _FakeTextureModel(42),
          inputModel: inputModel,
        );
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: SizedBox(
                width: 390,
                height: 700,
                child: MacTouchGestureSurface(
                  ffi: ffi,
                  configStore: store,
                  feedbackBus: bus,
                  child: const ColoredBox(color: Colors.black),
                ),
              ),
            ),
          );

          // 1. Hold 450ms in magnifier-enabled mode -> loupe & quick-select visible,
          //    status hint suppressed while loupe is visible.
          final armedFinger = await tester.startGesture(const Offset(180, 240));
          await tester.pump(const Duration(milliseconds: 450));
          expect(
            find.byKey(const ValueKey('mac-magnifier-loupe')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('mac-magnifier-quick-select-btn')),
            findsOneWidget,
          );
          expect(find.text('松手右键 · 滑动定位光标'), findsNothing);

          // Disable magnifier while armed -> loupe & quick-select hide immediately
          // and status hint is no longer stuck suppressed.
          await store.update(
            store.config.copyWith(enableDirectTouchMagnifier: false),
          );
          await tester.pump();
          expect(
            find.byKey(const ValueKey('mac-magnifier-loupe')),
            findsNothing,
          );
          expect(
            find.byKey(const ValueKey('mac-magnifier-quick-select-btn')),
            findsNothing,
          );
          expect(find.text('松手右键 · 滑动定位光标'), findsOneWidget);
          await armedFinger.cancel();
          await tester.pump();

          // 2. Re-enable magnifier, enter active magnifierLocating, then disable
          //    mid-locating -> loupe & quick-select hide immediately and 1.0s dwell
          //    never promotes to an invisible left-button selection drag.
          inputModel.mouseCalls.clear();
          await store.update(
            store.config.copyWith(enableDirectTouchMagnifier: true),
          );
          await tester.pump();

          final finger = await tester.startGesture(const Offset(180, 240));
          await tester.pump(const Duration(milliseconds: 220));
          await finger.moveTo(const Offset(210, 240));
          await tester.pump();
          expect(
            find.byKey(const ValueKey('mac-magnifier-loupe')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('mac-magnifier-quick-select-btn')),
            findsOneWidget,
          );

          await store.update(
            store.config.copyWith(enableDirectTouchMagnifier: false),
          );
          await tester.pump();
          expect(
            find.byKey(const ValueKey('mac-magnifier-loupe')),
            findsNothing,
          );
          expect(
            find.byKey(const ValueKey('mac-magnifier-quick-select-btn')),
            findsNothing,
          );

          await finger.moveTo(const Offset(225, 240));
          await tester.pump(
            MacTouchGestureController.kMagnifierDwellSelectTimeout +
                const Duration(milliseconds: 100),
          );
          expect(bus.magnifier, isNull);
          expect(bus.leftButtonHeld, isFalse);
          expect(inputModel.mouseCalls, isEmpty);
          expect(
            find.byKey(const ValueKey('mac-magnifier-loupe')),
            findsNothing,
          );
          expect(
            find.byKey(const ValueKey('mac-magnifier-quick-select-btn')),
            findsNothing,
          );

          await finger.cancel();
          await tester.pump(const Duration(milliseconds: 100));
          expect(bus.selectionMenu, isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          bus.resetAll();
          await store.update(saved);
        }
      },
    );
  });
}
