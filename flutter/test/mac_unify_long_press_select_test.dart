import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_bottom_dock.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_controller.dart';
import 'package:flutter_hbb/mobile/gestures/mac_virtual_mouse_overlay.dart';
import 'package:flutter_hbb/mobile/widgets/gesture_help.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordingSink implements MacGestureActionSink {
  _RecordingSink({this.remoteRect, List<String>? eventLog})
      : eventLog = eventLog ?? [];

  Rect? remoteRect;

  @override
  bool isCanvasLocked = false;

  Completer<void>? downGate;
  Completer<void>? absoluteGate;
  bool canPosition = true;
  Offset cursor = Offset.zero;
  final List<Offset> downPositions = [];
  final List<Offset> cursorMovesTo = [];
  final List<Offset> cursorDeltas = [];
  final List<(String, MouseButtons)> mouseEvents = [];
  final List<String> eventLog;
  final List<MacHapticType> haptics = [];
  final List<String?> hints = [];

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
    eventLog.add('moveTo');
    if (absoluteGate != null) await absoluteGate!.future;
    if (!canPosition) return false;
    cursor = localPosition;
    return true;
  }

  @override
  Future<void> moveCursorByDelta(
    Offset delta, {
    required bool isTouchMode,
  }) async {
    cursorDeltas.add(delta);
    eventLog.add('moveDelta');
    cursor += delta;
  }

  @override
  Future<void> tapMouse(MouseButtons button) async {
    mouseEvents.add(('tap', button));
    eventLog.add('tap:${button.name}');
  }

  @override
  Future<void> mouseDown(MouseButtons button) async {
    downPositions.add(cursor);
    mouseEvents.add(('down', button));
    eventLog.add('down:${button.name}');
    if (downGate != null) {
      await downGate!.future;
      eventLog.add('downComplete');
    }
  }

  @override
  Future<void> mouseUp(MouseButtons button) async {
    mouseEvents.add(('up', button));
    eventLog.add('up:${button.name}');
  }

  @override
  void sendTrackpadScroll(int dx, int dy) {}

  @override
  void panCanvas(Offset delta) {}

  @override
  void scaleCanvas(double scaleFactor, Offset focalPoint) {}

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
    downPositions.clear();
    cursorMovesTo.clear();
    cursorDeltas.clear();
    mouseEvents.clear();
    eventLog.clear();
    haptics.clear();
    hints.clear();
  }
}

class _FakeVirtualMouseMode extends Fake implements VirtualMouseMode {
  @override
  bool get showVirtualMouse => false;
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

void main() {
  group('Unified long-press drag selection', () {
    for (final preset in MacGesturePreset.values) {
      testWidgets(
          '${preset.name}: long press + lift (<12px jitter) sends right click with unified hint',
          (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => MacGestureConfig(
            preset: preset,
            precisionAutoClickOnRelease: true,
          ),
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(150, 200), 0));
          await tester.pump(const Duration(milliseconds: 450));

          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(bus.holdArmed, isTrue);
          expect(
            sink.hints.last,
            preset == MacGesturePreset.directTouchScroll
                ? '松手右键 · 滑动定位光标'
                : '松手右键 · 拖动左键拖拽',
          );
          if (preset == MacGesturePreset.enhancedTrackpad) {
            expect(bus.magnifier, isNull);
          }
          expect(sink.mouseEvents, isEmpty);

          controller.handlePointerMove(_move(1, const Offset(159, 200), 460));
          expect(controller.phase, MacGesturePhase.longPressArmed);

          controller.handlePointerUp(_up(1, const Offset(159, 200), 470));
          await tester.pump(const Duration(milliseconds: 40));

          expect(controller.phase, MacGesturePhase.idle);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(sink.hints.last, '右键');
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.right), ('up', MouseButtons.right)],
          );
          expect(bus.ripples, hasLength(1));
          expect(bus.ripples.last.kind, MacTouchRippleKind.rightTap);
        } finally {
          controller.dispose();
        }
      });
    }

    testWidgets(
      'directTouchScroll long-press drag anchors at armedOrigin, holds left button, drags, and releases once',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            precisionAutoClickOnRelease: true,
          ),
        );
        try {
          // Slight 6px pre-arm drift stays under kTouchSlop (16px).
          controller.handlePointerDown(_down(1, const Offset(150, 200), 0));
          controller.handlePointerMove(_move(1, const Offset(156, 200), 100));
          await tester.pump(const Duration(milliseconds: 450));

          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(sink.hints.last, '松手右键 · 滑动定位光标');
          expect(sink.haptics.last, MacHapticType.medium);
          sink.clear();

          // Moving 10px from armedOrigin (156, 200) stays armed (<12px).
          controller.handlePointerMove(_move(1, const Offset(166, 200), 470));
          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(sink.mouseEvents, isEmpty);

          // Crossing >=12px enters Stage 1 white magnifier cursor-locating first.
          controller.handlePointerMove(_move(1, const Offset(175, 200), 490));
          expect(controller.phase, MacGesturePhase.magnifierLocating);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.holdOrigin, isNull);
          expect(bus.magnifier?.mode, MacMagnifierMode.locating);
          await tester.pump();
          expect(sink.mouseEvents, isEmpty);
          sink.clear();

          // Hold steady 1.0s promotes silently to Stage 2 blue dragging anchored at (175, 200).
          await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
          expect(controller.phase, MacGesturePhase.dragging);
          expect(controller.isLeftButtonHeld, isTrue);
          expect(bus.dragPosition, const Offset(175, 200));
          expect(bus.magnifier?.mode, MacMagnifierMode.selecting);
          expect(sink.haptics.last, MacHapticType.medium);
          await tester.pump();

          expect(sink.cursorMovesTo, [const Offset(175, 200)]);
          expect(sink.downPositions, [const Offset(175, 200)]);
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);
          expect(sink.cursorDeltas, isEmpty);

          // Continued drag moves directly to finger positions.
          controller.handlePointerMove(_move(1, const Offset(210, 220), 1010));
          await tester.pump();
          expect(bus.dragPosition, const Offset(210, 220));
          expect(sink.cursorMovesTo.last, const Offset(210, 220));

          // Lift releases left button ONCE and ignores precisionAutoClickOnRelease.
          controller.handlePointerUp(_up(1, const Offset(210, 220), 1030));
          await tester.pump(const Duration(milliseconds: 50));

          expect(controller.phase, MacGesturePhase.idle);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.leftButtonHeld, isFalse);
          expect(bus.dragPosition, isNull);
          expect(bus.magnifier, isNull);
          expect(sink.hints.last, isNull);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );
          expect(
            sink.eventLog,
            ['moveTo', 'down:left', 'moveTo', 'up:left'],
          );
        } finally {
          controller.dispose();
        }
      },
    );

    testWidgets(
      'directTouchScroll long-press drag starting in letterbox does not acquire a stuck left hold',
      (tester) async {
        final sink =
            _RecordingSink(remoteRect: const Rect.fromLTWH(50, 50, 300, 300));
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
          ),
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(20, 20), 0));
          await tester.pump(const Duration(milliseconds: 450));
          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(sink.cursorMovesTo, isEmpty);

          // Dragging >=12px from letterbox into remote rect must not press left.
          controller.handlePointerMove(_move(1, const Offset(80, 80), 470));
          await tester.pump();
          expect(controller.phase, MacGesturePhase.settled);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.leftButtonHeld, isFalse);
          expect(bus.holdOrigin, isNull);
          expect(bus.dragPosition, isNull);
          expect(sink.hints.last, isNull);
          expect(sink.mouseEvents, isEmpty);
          expect(sink.cursorMovesTo, isEmpty);

          // Subsequent move and lift stay completely clean.
          controller.handlePointerMove(_move(1, const Offset(120, 100), 490));
          controller.handlePointerUp(_up(1, const Offset(120, 100), 510));
          await tester.pump();
          expect(controller.phase, MacGesturePhase.idle);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.leftButtonHeld, isFalse);
          expect(sink.mouseEvents, isEmpty);
          expect(sink.cursorMovesTo, isEmpty);
        } finally {
          controller.dispose();
        }
      },
    );

    testWidgets(
      'directTouchScroll long-press dragging directly into letterbox does not emit stationary click',
      (tester) async {
        final sink =
            _RecordingSink(remoteRect: const Rect.fromLTWH(50, 50, 300, 300));
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
          ),
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(60, 100), 0));
          await tester.pump(const Duration(milliseconds: 450));
          expect(controller.phase, MacGesturePhase.longPressArmed);
          sink.clear();

          // Moving >=12px straight into letterbox (40, 100) hides magnifier and pauses dwell cleanly.
          controller.handlePointerMove(_move(1, const Offset(40, 100), 470));
          await tester.pump(const Duration(milliseconds: 600));
          expect(controller.phase, MacGesturePhase.magnifierLocating);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.leftButtonHeld, isFalse);
          expect(bus.dragPosition, isNull);
          expect(bus.magnifier, isNull);
          expect(sink.hints.last, isNull);
          expect(sink.mouseEvents, isEmpty);
          expect(sink.cursorMovesTo, isEmpty);

          // Lifting in letterbox must not emit left click or right click.
          controller.handlePointerUp(_up(1, const Offset(40, 100), 490));
          await tester.pump(const Duration(milliseconds: 40));
          expect(controller.phase, MacGesturePhase.idle);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(sink.mouseEvents, isEmpty);
        } finally {
          controller.dispose();
        }
      },
    );

    testWidgets(
      'directTouchScroll long-press drag clips out-of-rect moves while preserving active hold',
      (tester) async {
        final sink =
            _RecordingSink(remoteRect: const Rect.fromLTWH(50, 50, 300, 300));
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
          ),
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(60, 100), 0));
          await tester.pump(const Duration(milliseconds: 450));
          sink.clear();

          // First move enters Stage 1 locating at (90, 100); 1.0s dwell promotes to Stage 2 dragging.
          controller.handlePointerMove(_move(1, const Offset(90, 100), 470));
          await tester.pump();
          sink.clear();
          await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
          await tester.pump();
          expect(controller.phase, MacGesturePhase.dragging);
          expect(controller.isLeftButtonHeld, isTrue);
          expect(sink.cursorMovesTo, [const Offset(90, 100)]);
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);

          // Moving out into letterbox (40, 100) is clipped while hold remains active.
          controller.handlePointerMove(_move(1, const Offset(40, 100), 990));
          await tester.pump();
          expect(sink.cursorMovesTo, [const Offset(90, 100)]);

          // Returning inside remote rect updates cursor normally.
          controller.handlePointerMove(_move(1, const Offset(120, 100), 1010));
          await tester.pump();
          expect(
            sink.cursorMovesTo,
            [const Offset(90, 100), const Offset(120, 100)],
          );

          controller.handlePointerUp(_up(1, const Offset(120, 100), 520));
          await tester.pump();
          expect(controller.isLeftButtonHeld, isFalse);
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
      'directTouchScroll long-press drag cleans up if origin positioning fails asynchronously',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        final controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
          ),
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(120, 120), 0));
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(1, const Offset(150, 120), 470));
          await tester.pump();
          sink.clear();
          sink.canPosition = false;

          await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
          await tester.pump();
          expect(bus.canvasDragHeld, isFalse);
          expect(sink.mouseEvents, isEmpty);

          controller.handlePointerMove(_move(1, const Offset(180, 120), 990));
          controller.handlePointerUp(_up(1, const Offset(180, 120), 1010));
          await tester.pump();
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.leftButtonHeld, isFalse);
          expect(sink.mouseEvents, isEmpty);
          expect(sink.cursorMovesTo, [const Offset(150, 120)]);
        } finally {
          controller.dispose();
        }
      },
    );

    testWidgets(
      'directTouchScroll long-press drag handles cancel (unstarted & in-flight), 2nd finger, and dispose',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus();
        var controller = MacTouchGestureController(
          sink: sink,
          feedback: bus,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
          ),
        );
        try {
          // 1. Cancel while moveTo(origin) is in-flight skips mouseDown.
          controller.handlePointerDown(_down(1, const Offset(120, 120), 0));
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(1, const Offset(145, 120), 470));
          await tester.pump();
          sink.clear();
          final originGate = sink.absoluteGate = Completer<void>();
          await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
          expect(controller.phase, MacGesturePhase.dragging);
          controller.handlePointerCancel(_cancel(1, const Offset(145, 120), 980));
          sink.absoluteGate = null;
          originGate.complete();
          await tester.pump();
          expect(controller.phase, MacGesturePhase.idle);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.leftButtonHeld, isFalse);
          expect(sink.hints.last, isNull);
          expect(sink.mouseEvents, isEmpty);

          // 2. Cancel while mouseDown(left) is in-flight releases once cleanly.
          sink.clear();
          controller.handlePointerDown(_down(2, const Offset(120, 120), 1100));
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(2, const Offset(145, 120), 1570));
          await tester.pump();
          sink.clear();
          final downGate = sink.downGate = Completer<void>();
          await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
          await tester.pump();
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);
          controller.handlePointerCancel(_cancel(2, const Offset(145, 120), 2085));
          sink.downGate = null;
          downGate.complete();
          await tester.pump();
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.leftButtonHeld, isFalse);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // 3. Second finger landing mid-drag releases once and suppresses 2-finger tap.
          sink.clear();
          controller.handlePointerDown(_down(3, const Offset(120, 120), 2200));
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(3, const Offset(145, 120), 2670));
          await tester.pump();
          sink.clear();
          await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
          await tester.pump();
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);

          controller.handlePointerDown(_down(4, const Offset(200, 120), 3185));
          await tester.pump();
          expect(controller.isLeftButtonHeld, isFalse);
          expect(controller.phase, MacGesturePhase.twoFingerUndecided);
          expect(bus.dragPosition, isNull);
          expect(sink.hints.last, isNull);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          controller.handlePointerUp(_up(4, const Offset(200, 120), 3200));
          controller.handlePointerUp(_up(3, const Offset(145, 120), 3215));
          await tester.pump(const Duration(milliseconds: 50));
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // 4. dispose() mid-drag while downGate is in-flight releases once cleanly.
          sink.clear();
          controller.handlePointerDown(_down(5, const Offset(120, 120), 3500));
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(5, const Offset(145, 120), 3970));
          await tester.pump();
          sink.clear();
          final disposeDown = sink.downGate = Completer<void>();
          await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
          await tester.pump();
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);

          controller.dispose();
          await tester.pump();
          expect(sink.eventLog, ['moveTo', 'down:left']);
          sink.downGate = null;
          disposeDown.complete();
          await tester.pump();
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.leftButtonHeld, isFalse);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );
        } finally {
          controller.dispose();
        }
      },
    );

    for (final order in [
      'canvas up first',
      'overlay up first',
      'overlay down while armed',
    ]) {
      testWidgets(
        'directTouchScroll long-press drag shares single native left hold with virtual Left ($order)',
        (tester) async {
          final sink = _RecordingSink();
          final overlaySink = _RecordingSink(eventLog: sink.eventLog);
          final bus = MacTouchFeedbackBus();
          final store = MacGestureConfigStore.instance;
          final saved = store.config;
          await store.update(const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            showVirtualMouseButtons: true,
          ));
          final controller = MacTouchGestureController(
            sink: sink,
            configProvider: () => store.config,
            feedback: bus,
          );
          try {
            await tester.pumpWidget(MaterialApp(
              home: Stack(
                fit: StackFit.expand,
                children: [
                  Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: controller.handlePointerDown,
                    onPointerMove: controller.handlePointerMove,
                    onPointerUp: controller.handlePointerUp,
                  ),
                  MacVirtualMouseOverlay(
                    sink: overlaySink,
                    feedback: bus,
                    configStore: store,
                    clickPulseDuration: Duration.zero,
                  ),
                ],
              ),
            ));
            final left = tester.getCenter(
                find.byKey(const ValueKey('virtual-mouse-left-btn')));

            final canvas = await tester.startGesture(const Offset(120, 120));
            await tester.pump(const Duration(milliseconds: 450));
            expect(controller.phase, MacGesturePhase.longPressArmed);
            sink.clear();
            overlaySink.clear();

            TestGesture? overlay;
            if (order == 'overlay down while armed') {
              overlay = await tester.startGesture(left);
              await tester.pump();
              expect(bus.virtualLeftButtonHeld, isTrue);
            }

            await canvas.moveBy(const Offset(25, 0));
            if (order != 'overlay down while armed') {
              await tester.pump(
                  MacTouchGestureController.kMagnifierDwellSelectTimeout);
            }
            await tester.pump();
            expect(controller.phase, MacGesturePhase.dragging);

            overlay ??= await tester.startGesture(left);
            await tester.pump();
            expect(bus.virtualLeftButtonHeld, isTrue);

            // Exactly ONE native down across both holders.
            expect(
              sink.eventLog.where((e) => e == 'down:left').length,
              1,
            );
            expect(sink.eventLog.where((e) => e == 'up:left'), isEmpty);

            if (order == 'canvas up first') {
              await canvas.up();
              await tester.pump();
              expect(sink.eventLog.where((e) => e == 'up:left'), isEmpty);
              await overlay.up();
              await tester.pump();
            } else {
              await overlay.up();
              await tester.pump();
              expect(sink.eventLog.where((e) => e == 'up:left'), isEmpty);
              await canvas.up();
              await tester.pump();
            }

            expect(bus.leftButtonHeld, isFalse);
            expect(sink.eventLog.where((e) => e == 'down:left').length, 1);
            expect(sink.eventLog.where((e) => e == 'up:left').length, 1);
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            controller.dispose();
            bus.resetAll();
            await store.update(saved);
          }
        },
      );
    }

    testWidgets(
      'GestureHelp removes obsolete precision toggle and shows unified long-press drag legend in both modes',
      (tester) async {
        final store = MacGestureConfigStore.instance;
        final saved = store.config;
        try {
          for (final preset in MacGesturePreset.values) {
            await store.update(MacGestureConfig(preset: preset));
            await tester.pumpWidget(MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: GestureHelp(
                    touchMode: true,
                    onTouchModeChange: (_) {},
                    virtualMouseMode: _FakeVirtualMouseMode(),
                    peerPlatform: kPeerPlatformMacOS,
                  ),
                ),
              ),
            ));
            await tester.pumpAndSettle();

            expect(find.text('长按精准微调松手自动点击'), findsNothing);
            expect(find.text('右键 / 精准微调'), findsNothing);
            expect(find.text('长按抬手 / 拖动'), findsOneWidget);
            expect(find.text('右键 / 左键拖选'), findsOneWidget);
          }
        } finally {
          await store.update(saved);
        }
      },
    );

    testWidgets(
      'showMacActionDrawer More page removes obsolete precision toggle',
      (tester) async {
        final sink = _RecordingSink();
        final store = MacGestureConfigStore.instance;
        final saved = store.config;
        await store.update(const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ));
        try {
          await tester.pumpWidget(MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => TextButton(
                  onPressed: () => showMacActionDrawer(
                    context: ctx,
                    sink: sink,
                    sessionState: const MacActionDrawerSessionState(
                      peerPlatform: kPeerPlatformMacOS,
                      peerVersion: '1.5.3',
                    ),
                    initialPage: MacActionDrawerPage.more,
                    onToggleMute: () {},
                    onToggleLandscapeHandleSide: () {},
                    onOpenDisplayOptions: () {},
                    onOpenMoreActions: () {},
                    configStore: store,
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ));

          await tester.tap(find.text('open'));
          await tester.pumpAndSettle();

          expect(find.byKey(const ValueKey('drawer-page-more')), findsOneWidget);
          expect(find.text('长按精准微调松手自动点击'), findsNothing);
          expect(find.text('自然滚动方向'), findsOneWidget);
        } finally {
          await store.update(saved);
        }
      },
    );

    test(
      'MacGestureConfig preserves backward compatibility with persisted legacy precision JSON',
      () {
        const legacyJson = '''
{
  "preset": "directTouchScroll",
  "directTouchLayout": "singleFingerPanTwoFingerScroll",
  "cursorVisibility": "smartAuto",
  "precisionAutoClickOnRelease": true,
  "precisionCursorFactor": 0.25,
  "naturalScroll": false
}
''';
        final parsed = MacGestureConfig.fromJsonString(legacyJson);
        expect(parsed.preset, MacGesturePreset.directTouchScroll);
        expect(parsed.precisionAutoClickOnRelease, isTrue);
        expect(parsed.precisionCursorFactor, closeTo(0.25, 0.0001));
        expect(parsed.naturalScroll, isFalse);

        final roundTrip = MacGestureConfig.fromJson(parsed.toJson());
        expect(roundTrip, parsed);
      },
    );
  });
}
