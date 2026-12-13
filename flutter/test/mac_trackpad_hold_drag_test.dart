import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_controller.dart';
import 'package:flutter_hbb/mobile/gestures/mac_virtual_mouse_overlay.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordingSink implements MacGestureActionSink {
  _RecordingSink({List<String>? eventLog}) : eventLog = eventLog ?? [];

  @override
  bool isCanvasLocked = false;

  Completer<void>? downGate;
  Completer<void>? moveGate;
  Completer<void>? absoluteGate;
  Completer<void>? upGate;
  bool canPosition = true;
  bool closed = false;
  Offset cursor = Offset.zero;
  final downPositions = <Offset>[];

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
  bool isInRemoteRect(Offset localPosition) => true;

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
    if (moveGate != null) {
      await moveGate!.future;
      eventLog.add('moveComplete');
    }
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
    if (closed) return;
    mouseEvents.add(('up', button));
    eventLog.add('up:${button.name}');
    if (upGate != null) await upGate!.future;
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
    cursorMovesTo.clear();
    cursorDeltas.clear();
    mouseEvents.clear();
    eventLog.clear();
    haptics.clear();
    hints.clear();
  }
}

class _DockTrackpadSink extends Fake implements FfiMacGestureActionSink {
  final native = _RecordingSink();
  late final _moves = MacPerFrameInputCoalescer(
    onEmitDeltaMove: (delta, touch) =>
        native.moveCursorByDelta(delta, isTouchMode: touch),
    onEmitTrackpadScroll: (_, __) {},
  );

  @override
  Future<void> moveCursorByDelta(Offset delta, {required bool isTouchMode}) =>
      _moves.enqueueDeltaMove(delta, isTouchMode: isTouchMode);

  @override
  Future<void>? flushCursorMoves() =>
      _moves.hasCursorMotion ? _moves.flush() : null;

  @override
  void discardPendingCursorMove() => _moves.discardPendingCursorMove();

  @override
  Future<void> mouseDown(MouseButtons button) => native.mouseDown(button);

  @override
  Future<void> sendLeftUp() => native.mouseUp(MouseButtons.left);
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

Future<void> _withVirtualMouse(
  WidgetTester tester,
  MacTouchFeedbackBus bus,
  _RecordingSink sink,
  Future<void> Function(Offset left, Offset right) exercise, {
  Duration pulse = const Duration(milliseconds: 25),
}) async {
  final store = MacGestureConfigStore.instance;
  final saved = store.config;
  await store.update(saved.copyWith(showVirtualMouseButtons: true));
  try {
    await tester.pumpWidget(MaterialApp(
      home: MacVirtualMouseOverlay(
          sink: sink, feedback: bus, configStore: store, clickPulseDuration: pulse),
    ));
    await exercise(
      tester.getCenter(find.byKey(const ValueKey('virtual-mouse-left-btn'))),
      tester.getCenter(find.byKey(const ValueKey('virtual-mouse-right-btn'))),
    );
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    bus.resetAll();
    await store.update(saved);
  }
}

void main() {
  group('Enhanced trackpad long-press drag', () {
    testWidgets(
      'quick single-finger slide moves cursor normally without mouse button events',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus.instance..resetAll();
        final controller = MacTouchGestureController(
          sink: sink,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.enhancedTrackpad,
          ),
          feedback: bus,
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(100, 200), 0));
          controller.handlePointerMove(_move(1, const Offset(124, 200), 16));
          expect(controller.phase, MacGesturePhase.cursorMoving);
          controller.handlePointerMove(_move(1, const Offset(160, 210), 32));
          controller.handlePointerUp(_up(1, const Offset(160, 210), 48));
          await tester.pump(const Duration(milliseconds: 500));

          expect(sink.mouseEvents, isEmpty);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(sink.cursorDeltas, hasLength(2));
          expect(sink.cursorDeltas.first.dx, greaterThan(20.0));
          await tester.pump(const Duration(milliseconds: 1500));
        } finally {
          controller.dispose();
          bus.resetAll();
        }
      },
    );

    testWidgets(
      'long press with small thumb jitter (<12px) triggers pulsed right click only',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus.instance..resetAll();
        final controller = MacTouchGestureController(
          sink: sink,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.enhancedTrackpad,
            precisionAutoClickOnRelease: true,
          ),
          feedback: bus,
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(150, 150), 0));
          await tester.pump(const Duration(milliseconds: 450));

          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(bus.holdArmed, isTrue);
          expect(sink.hints.last, '松手右键 · 滑动定位光标');
          expect(sink.mouseEvents, isEmpty);

          // 9px jitter stays below kPrecisionMoveSlop (12px).
          controller.handlePointerMove(_move(1, const Offset(159, 150), 460));
          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(sink.mouseEvents, isEmpty);

          controller.handlePointerUp(_up(1, const Offset(159, 150), 470));
          await tester.pump(const Duration(milliseconds: 40));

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
          bus.resetAll();
        }
      },
    );

    testWidgets(
      'long press and drag holds left button without prior tap, accelerates cursor, and ignores precisionAutoClickOnRelease',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus.instance..resetAll();
        const cfg = MacGestureConfig(
          preset: MacGesturePreset.enhancedTrackpad,
          precisionAutoClickOnRelease: true,
        );
        final controller = MacTouchGestureController(
          sink: sink,
          configProvider: () => cfg,
          feedback: bus,
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(150, 150), 0));
          await tester.pump(const Duration(milliseconds: 450));

          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(sink.hints.last, '松手右键 · 滑动定位光标');
          expect(sink.mouseEvents, isEmpty);

          // Small steps under 12px remain armed without pressing left button.
          controller.handlePointerMove(_move(1, const Offset(155, 150), 460));
          controller.handlePointerMove(_move(1, const Offset(160, 150), 470));
          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(sink.mouseEvents, isEmpty);
          expect(sink.cursorDeltas, isEmpty);

          // Crossing 12px enters Stage 1 white magnifier locating (0.65x fine gain).
          controller.handlePointerMove(_move(1, const Offset(166, 150), 480));
          expect(controller.phase, MacGesturePhase.magnifierLocating);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.holdOrigin, isNull);
          expect(bus.holdArmed, isFalse);
          expect(bus.reticleVisible, isTrue);
          expect(bus.magnifier?.mode, MacMagnifierMode.locating);
          await tester.pump();
          expect(sink.mouseEvents, isEmpty);
          expect(sink.cursorDeltas, hasLength(1));
          sink.clear();

          // Holding steady 1.0s promotes silently to Stage 2 blue dragging.
          await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
          expect(controller.phase, MacGesturePhase.dragging);
          expect(controller.isLeftButtonHeld, isTrue);
          expect(bus.dragPosition, const Offset(166, 150));
          expect(bus.magnifier?.mode, MacMagnifierMode.selecting);
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);
          await tester.pump();

          // Subsequent drag moves stay in dragging with accelerated deltas.
          controller.handlePointerMove(_move(1, const Offset(196, 154), 1000));
          controller.handlePointerMove(_move(1, const Offset(226, 160), 1016));
          expect(controller.phase, MacGesturePhase.dragging);
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);
          await tester.pump();
          expect(sink.cursorDeltas, hasLength(2));
          expect(
            sink.cursorDeltas[0].dx,
            greaterThanOrEqualTo(30.0 * 0.75 * cfg.trackpadSensitivity - 0.01),
          );
          expect(
            sink.cursorDeltas[1].dx,
            greaterThanOrEqualTo(30.0 * 0.75 * cfg.trackpadSensitivity - 0.01),
          );

          // Lifting sends mouseUp(left) ONCE and never fires precision auto-click.
          controller.handlePointerUp(_up(1, const Offset(226, 160), 1030));
          await tester.pump(const Duration(milliseconds: 80));

          expect(controller.phase, MacGesturePhase.idle);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.dragPosition, isNull);
          expect(bus.magnifier, isNull);
          expect(sink.hints.last, isNull);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );
          expect(
            sink.eventLog,
            ['down:left', 'moveDelta', 'moveDelta', 'up:left'],
          );

          // Reticle auto-fades cleanly after idle delay.
          await tester.pump(const Duration(milliseconds: 1500));
          expect(bus.reticleVisible, isFalse);
        } finally {
          controller.dispose();
          bus.resetAll();
        }
      },
    );

    testWidgets(
      'long-press drag releases left button cleanly on cancel, 2nd finger interruption, and dispose',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus.instance..resetAll();
        var controller = MacTouchGestureController(
          sink: sink,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.enhancedTrackpad,
          ),
          feedback: bus,
        );
        try {
          // 1. Interrupted by handlePointerCancel
          controller.handlePointerDown(_down(1, const Offset(120, 120), 0));
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(1, const Offset(140, 120), 470));
          await tester.pump();
          sink.clear();
          final canceledDown = sink.downGate = Completer<void>();
          await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
          expect(controller.phase, MacGesturePhase.dragging);
          expect(controller.isLeftButtonHeld, isTrue);
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);

          controller.handlePointerCancel(_cancel(1, const Offset(140, 120), 990));
          expect(controller.phase, MacGesturePhase.idle);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.dragPosition, isNull);
          expect(sink.hints.last, isNull);
          expect(sink.eventLog, ['down:left']);
          canceledDown.complete();
          await tester.pump();
          sink.downGate = null;
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // 2. Interrupted by a second finger landing mid-drag
          sink.clear();
          controller.handlePointerDown(_down(2, const Offset(120, 120), 1100));
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(2, const Offset(145, 120), 1570));
          await tester.pump();
          sink.clear();
          await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
          expect(controller.phase, MacGesturePhase.dragging);
          expect(controller.isLeftButtonHeld, isTrue);

          controller.handlePointerDown(_down(3, const Offset(200, 120), 2085));
          expect(controller.isLeftButtonHeld, isFalse);
          expect(controller.phase, MacGesturePhase.twoFingerUndecided);
          expect(bus.dragPosition, isNull);
          expect(sink.hints.last, isNull);
          await tester.pump();
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // Lifting both fingers after interruption does not emit stray clicks.
          controller.handlePointerUp(_up(3, const Offset(200, 120), 2105));
          controller.handlePointerMove(_move(2, const Offset(148, 120), 2120));
          controller.handlePointerUp(_up(2, const Offset(148, 120), 2135));
          await tester.pump(const Duration(milliseconds: 50));
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // 3. Interrupted by dispose() while dragging
          sink.clear();
          controller.handlePointerDown(_down(4, const Offset(120, 120), 2600));
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(4, const Offset(145, 120), 3070));
          await tester.pump();
          sink.clear();
          final pendingDown = sink.downGate = Completer<void>();
          await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
          expect(controller.isLeftButtonHeld, isTrue);
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);

          controller.dispose();
          await tester.pump();
          expect(sink.eventLog, ['down:left']);
          pendingDown.complete();
          await tester.pump();
          sink.downGate = null;
          expect(sink.eventLog, ['down:left', 'downComplete', 'up:left']);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(
            sink.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)],
          );

          // 4. Respects external virtualLeftButtonHeld ownership without premature release
          sink.clear();
          controller = MacTouchGestureController(
            sink: sink,
            configProvider: () => const MacGestureConfig(
              preset: MacGesturePreset.enhancedTrackpad,
            ),
            feedback: bus,
          );
          bus.setVirtualLeftButtonHeld(true);
          controller.handlePointerDown(_down(5, const Offset(100, 100), 2200));
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(5, const Offset(140, 100), 2660));
          controller.handlePointerUp(_up(5, const Offset(140, 100), 2680));
          expect(controller.isLeftButtonHeld, isFalse);
          expect(sink.mouseEvents, isEmpty);
          expect(sink.cursorDeltas, isNotEmpty);

          // Even if virtualLeftButtonHeld engages while longPressArmed, never double-down/up
          sink.clear();
          bus.setVirtualLeftButtonHeld(false);
          controller.handlePointerDown(_down(6, const Offset(100, 100), 2800));
          await tester.pump(const Duration(milliseconds: 450));
          expect(controller.phase, MacGesturePhase.longPressArmed);
          bus.setVirtualLeftButtonHeld(true);
          controller.handlePointerMove(_move(6, const Offset(130, 100), 3270));
          controller.handlePointerUp(_up(6, const Offset(130, 100), 3290));
          expect(controller.isLeftButtonHeld, isFalse);
          expect(sink.mouseEvents, isEmpty);
          expect(sink.cursorDeltas, isNotEmpty);

          await tester.pump(const Duration(milliseconds: 1500));
        } finally {
          controller.dispose();
          bus.resetAll();
        }
      },
    );

    for (final tapAndDrag in [false, true]) {
      testWidgets(
          'delayed down and move finish before ${tapAndDrag ? "tap-drag" : "hold-drag"} release',
          (tester) async {
        final sink = _RecordingSink();
        final controller = MacTouchGestureController(
          sink: sink,
          configProvider: () =>
              const MacGestureConfig(preset: MacGesturePreset.enhancedTrackpad),
          clickPulseDuration: Duration.zero,
        );
        addTearDown(controller.dispose);
        const start = Offset(100, 100);
        if (tapAndDrag) {
          controller.handlePointerDown(_down(1, start, 0));
          controller.handlePointerUp(_up(1, start, 10));
          await tester.pump();
          sink.clear();
        }
        controller.handlePointerDown(_down(2, start, 100));
        if (!tapAndDrag) {
          await tester.pump(const Duration(milliseconds: 450));
          controller.handlePointerMove(_move(2, const Offset(120, 100), 550));
          await tester.pump();
          sink.clear();
          final down = sink.downGate = Completer<void>();
          final move = sink.moveGate = Completer<void>();
          await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
          controller.handlePointerMove(_move(2, const Offset(145, 110), 1060));
          controller.handlePointerUp(_up(2, const Offset(145, 110), 1061));
          await tester.pump();
          expect(sink.eventLog, ['down:left']);

          down.complete();
          await tester.pump();
          expect(sink.eventLog, ['down:left', 'downComplete', 'moveDelta']);
          expect(sink.cursorDeltas.single.dx, greaterThan(20));
          expect(sink.cursorDeltas.single.dy, greaterThan(0));

          move.complete();
          await tester.pump();
          expect(sink.eventLog, [
            'down:left',
            'downComplete',
            'moveDelta',
            'moveComplete',
            'up:left'
          ]);
        } else {
          final down = sink.downGate = Completer<void>();
          final move = sink.moveGate = Completer<void>();
          controller.handlePointerMove(_move(2, const Offset(120, 100), 110));
          controller.handlePointerMove(_move(2, const Offset(130, 110), 111));
          controller.handlePointerUp(_up(2, const Offset(130, 110), 112));
          await tester.pump();
          expect(sink.eventLog, ['down:left']);

          down.complete();
          await tester.pump();
          expect(sink.eventLog, ['down:left', 'downComplete', 'moveDelta']);
          expect(sink.cursorDeltas.single.dx, greaterThan(20));
          expect(sink.cursorDeltas.single.dy, greaterThan(0));

          move.complete();
          await tester.pump();
          expect(sink.eventLog, [
            'down:left',
            'downComplete',
            'moveDelta',
            'moveComplete',
            'up:left'
          ]);
        }
      });
    }

    for (final lifted in [false, true]) {
      testWidgets(
          'dispose submits left up before session close (lifted: $lifted)',
          (tester) async {
        final sink = _RecordingSink();
        final controller = MacTouchGestureController(
          sink: sink,
          configProvider: () =>
              const MacGestureConfig(preset: MacGesturePreset.enhancedTrackpad),
        );
        controller.handlePointerDown(_down(1, const Offset(100, 100), 0));
        await tester.pump(const Duration(milliseconds: 450));
        controller.handlePointerMove(_move(1, const Offset(120, 100), 460));
        await tester.pump();
        sink.clear();
        final move = sink.moveGate = Completer<void>();
        await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
        controller.handlePointerMove(_move(1, const Offset(140, 100), 970));
        await tester.pump();
        expect(sink.eventLog, ['down:left', 'moveDelta']);
        controller.handlePointerMove(_move(1, const Offset(150, 100), 980));
        if (lifted) {
          controller.handlePointerUp(_up(1, const Offset(150, 100), 981));
        }
        controller.dispose();
        sink.closed = true;
        expect(sink.eventLog, ['down:left', 'moveDelta', 'up:left']);
        move.complete();
        await tester.pump();
        expect(sink.eventLog,
            ['down:left', 'moveDelta', 'up:left', 'moveComplete']);
      });
    }

    testWidgets(
        'new direct contact pre-hovers only after the old trackpad release',
        (tester) async {
      var preset = MacGesturePreset.enhancedTrackpad;
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => MacGestureConfig(preset: preset),
      );
      addTearDown(controller.dispose);
      const next = Offset(300, 100);
      controller.handlePointerDown(_down(1, const Offset(100, 100), 0));
      await tester.pump(const Duration(milliseconds: 450));
      controller.handlePointerMove(_move(1, const Offset(120, 100), 460));
      await tester.pump();
      sink.clear();
      final down = sink.downGate = Completer<void>();
      final up = sink.upGate = Completer<void>();
      await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
      preset = MacGesturePreset.directTouchScroll;
      controller.handlePointerMove(_move(1, const Offset(120, 101), 970));
      controller.handlePointerUp(_up(1, const Offset(120, 101), 980));
      controller.handlePointerDown(_down(2, next, 990));
      expect(sink.eventLog, ['down:left']);
      down.complete();
      await tester.pump();
      expect(
          sink.eventLog, ['down:left', 'downComplete', 'moveDelta', 'up:left']);
      expect(sink.cursorDeltas.single.dy, greaterThan(0));
      up.complete();
      await tester.pump();
      expect(sink.eventLog,
          ['down:left', 'downComplete', 'moveDelta', 'up:left', 'moveTo']);
      expect(sink.cursorMovesTo, [next]);
      controller.handlePointerCancel(_cancel(2, next, 500));
    });

    testWidgets('direct long press right-clicks at its queued position',
        (tester) async {
      var preset = MacGesturePreset.enhancedTrackpad;
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => MacGestureConfig(preset: preset),
        clickPulseDuration: Duration.zero,
      );
      addTearDown(controller.dispose);
      final up = sink.upGate = Completer<void>();
      const target = Offset(300, 100);
      controller.handlePointerDown(_down(1, const Offset(100, 100), 0));
      await tester.pump(const Duration(milliseconds: 420));
      controller.handlePointerMove(_move(1, const Offset(120, 100), 430));
      await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
      controller.handlePointerUp(_up(1, const Offset(120, 100), 940));
      await tester.pump();
      expect(sink.eventLog.last, 'up:left');
      sink.clear();

      preset = MacGesturePreset.directTouchScroll;
      controller.handlePointerDown(_down(2, target, 450));
      await tester.pump(const Duration(milliseconds: 420));
      controller.handlePointerUp(_up(2, target, 870));
      expect(sink.eventLog, isEmpty);
      final positioned = sink.absoluteGate = Completer<void>();
      up.complete();
      await tester.pump();
      expect(sink.cursorMovesTo, [target]);
      expect(sink.mouseEvents, isEmpty);
      positioned.complete();
      await tester.pump();
      expect(sink.mouseEvents,
          [('down', MouseButtons.right), ('up', MouseButtons.right)]);
      expect(sink.downPositions.last, target);
    });

    testWidgets(
        'same-packet direct long-press move and lift drags from armed origin',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            precisionAutoClickOnRelease: true),
        clickPulseDuration: Duration.zero,
      );
      addTearDown(controller.dispose);
      controller.handlePointerDown(_down(1, const Offset(100, 50), 0));
      await tester.pump(const Duration(milliseconds: 450));
      controller.handlePointerMove(_move(1, const Offset(112, 50), 460));
      await tester.pump();
      sink.clear();
      final originGate = sink.absoluteGate = Completer<void>();
      final downGate = sink.downGate = Completer<void>();
      await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
      controller.handlePointerMove(_move(1, const Offset(120, 50), 970));
      controller.handlePointerUp(_up(1, const Offset(120, 50), 970));
      await tester.pump();
      expect(sink.cursorMovesTo, [const Offset(112, 50)]);
      expect(sink.mouseEvents, isEmpty);
      sink.absoluteGate = null;
      originGate.complete();
      await tester.pump();
      expect(sink.mouseEvents, [('down', MouseButtons.left)]);
      expect(sink.downPositions.last, const Offset(112, 50));
      downGate.complete();
      await tester.pump();
      expect(sink.cursorMovesTo, [const Offset(112, 50), const Offset(120, 50)]);
      expect(sink.cursor, const Offset(120, 50));
      expect(sink.mouseEvents,
          [('down', MouseButtons.left), ('up', MouseButtons.left)]);
    });

    testWidgets(
        'a canceled virtual Left preserves an active direct long-press drag',
        (tester) async {
      final bus = MacTouchFeedbackBus();
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        feedback: bus,
        configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            precisionAutoClickOnRelease: true),
        clickPulseDuration: Duration.zero,
      );
      addTearDown(controller.dispose);
      controller.handlePointerDown(_down(1, const Offset(100, 100), 0));
      await tester.pump(const Duration(milliseconds: 450));
      controller.handlePointerMove(_move(1, const Offset(120, 100), 460));
      await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
      await tester.pump();
      expect(sink.cursor, const Offset(120, 100));
      expect(sink.mouseEvents, [('down', MouseButtons.left)]);

      bus.acquireLeftHold(MacLeftHolder.virtualLeft, sink);
      controller.handlePointerMove(_move(1, const Offset(180, 100), 970));
      bus.cancelLeftHold(MacLeftHolder.virtualLeft, sink);
      controller.handlePointerUp(_up(1, const Offset(180, 100), 970));
      await tester.pump(const Duration(milliseconds: 250));
      expect(sink.cursor, const Offset(180, 100));
      expect(sink.downPositions.last, const Offset(120, 100));
      expect(sink.mouseEvents,
          [('down', MouseButtons.left), ('up', MouseButtons.left)]);
    });

    testWidgets('canceling both pointers discards queued direct long-press motion',
        (tester) async {
      final bus = MacTouchFeedbackBus();
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        feedback: bus,
        configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            precisionAutoClickOnRelease: true),
      );
      addTearDown(controller.dispose);
      controller.handlePointerDown(_down(1, const Offset(100, 100), 0));
      await tester.pump(const Duration(milliseconds: 450));
      sink.clear();

      final down = sink.downGate = Completer<void>();
      bus.acquireLeftHold(MacLeftHolder.virtualLeft, sink);
      await tester.pump();
      controller.handlePointerMove(_move(1, const Offset(180, 100), 470));
      bus.cancelLeftHold(MacLeftHolder.virtualLeft, sink);
      controller.handlePointerCancel(_cancel(1, const Offset(180, 100), 470));
      down.complete();
      await tester.pump();
      expect(sink.eventLog, ['down:left', 'downComplete', 'up:left']);
      expect(sink.cursor, const Offset(100, 100));
    });

    for (final liftEarly in [false, true]) {
      testWidgets(
          'corrected direct tap finishes before a drag (early lift: $liftEarly)',
          (tester) async {
        final sink = _RecordingSink();
        final controller = MacTouchGestureController(
          sink: sink,
          configProvider: () =>
              const MacGestureConfig(preset: MacGesturePreset.directTouchScroll),
        );
        addTearDown(controller.dispose);
        const tap = Offset(100, 100);
        const origin = Offset(105, 100);
        const end = Offset(130, 100);
        controller.handlePointerDown(_down(1, tap, 0));
        await tester.pump();
        final correction = sink.absoluteGate = Completer<void>();
        controller.handlePointerUp(_up(1, origin, 10));
        controller.handlePointerDown(_down(2, origin, 15));
        controller.handlePointerMove(_move(2, end, 20));
        if (liftEarly) controller.handlePointerUp(_up(2, end, 21));
        expect(sink.cursorMovesTo, [tap, origin]);

        correction.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 11));
        expect(sink.eventLog, ['moveTo', 'moveTo']);
        await tester.pump(const Duration(milliseconds: 1));
        expect(sink.mouseEvents, [('down', MouseButtons.left)]);
        if (!liftEarly) controller.handlePointerUp(_up(2, end, 32));
        await tester.pump(const Duration(milliseconds: 25));
        expect(sink.eventLog, [
          'moveTo', 'moveTo', 'down:left', 'up:left',
          'moveTo', 'moveTo', 'down:left', 'moveTo', 'up:left',
        ]);
        expect(sink.downPositions, [origin, origin]);
        expect(sink.cursor, end);
      });
    }

    for (final cancel in [false, true]) {
      testWidgets(
          'direct drag behind a pending tap release: ${cancel ? "cancel" : "lift"}',
          (tester) async {
        final sink = _RecordingSink();
        final controller = MacTouchGestureController(
          sink: sink,
          configProvider: () =>
              const MacGestureConfig(preset: MacGesturePreset.directTouchScroll),
          clickPulseDuration: Duration.zero,
        );
        addTearDown(controller.dispose);
        final up = sink.upGate = Completer<void>();
        const tap = Offset(100, 100);
        const origin = Offset(105, 100);
        const end = Offset(130, 100);
        controller.handlePointerDown(_down(1, tap, 0));
        controller.handlePointerUp(_up(1, tap, 10));
        await tester.pump();
        expect(sink.eventLog.last, 'up:left');
        sink.clear();

        controller.handlePointerDown(_down(2, origin, 30));
        controller.handlePointerMove(_move(2, end, 40));
        if (cancel) {
          controller.handlePointerCancel(_cancel(2, end, 41));
        } else {
          controller.handlePointerUp(_up(2, end, 41));
        }
        expect(sink.eventLog, isEmpty);
        up.complete();
        await tester.pump();
        if (cancel) {
          expect(sink.mouseEvents, isEmpty);
          expect(sink.cursorMovesTo, [origin]); // Only the finger-down pre-hover.
        } else {
          expect(sink.downPositions, [tap, origin]);
          expect(sink.eventLog, containsAllInOrder(
              ['moveTo', 'down:left', 'moveTo', 'up:left']));
          expect(sink.mouseEvents,
              [('down', MouseButtons.left), ('up', MouseButtons.left)]);
          expect(sink.cursor, end);
        }
      });
    }

    for (final virtualLiftsFirst in [true, false]) {
      testWidgets(
          'virtual Left survives a queued drag cancel (virtual lifts first: $virtualLiftsFirst)',
          (tester) async {
        final bus = MacTouchFeedbackBus();
        final canvas = _RecordingSink();
        final virtual = _RecordingSink(eventLog: canvas.eventLog);
        final controller = MacTouchGestureController(
          sink: canvas,
          feedback: bus,
          configProvider: () =>
              const MacGestureConfig(preset: MacGesturePreset.directTouchScroll),
          clickPulseDuration: Duration.zero,
        );
        addTearDown(controller.dispose);
        const origin = Offset(100, 100);
        const end = Offset(125, 100);
        final previousUp = canvas.upGate = Completer<void>();
        controller.handlePointerDown(_down(1, origin, 0));
        controller.handlePointerUp(_up(1, origin, 10));
        await tester.pump();
        expect(canvas.eventLog.last, 'up:left');
        canvas.clear();

        controller.handlePointerDown(_down(2, origin, 20));
        controller.handlePointerMove(_move(2, end, 30));
        bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
        void liftVirtual() => bus.releaseLeftHold(
            MacLeftHolder.virtualLeft, virtual,
            minHoldDuration: const Duration(milliseconds: 25));
        if (virtualLiftsFirst) liftVirtual();
        controller.handlePointerCancel(_cancel(2, end, 31));
        if (!virtualLiftsFirst) liftVirtual();
        previousUp.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 24));
        expect(canvas.eventLog, ['moveTo', 'down:left']);
        expect(canvas.cursorMovesTo, [origin]); // Pre-hover precedes virtual down.
        expect(canvas.mouseEvents, isEmpty);
        await tester.pump(const Duration(milliseconds: 1));
        expect(virtual.mouseEvents,
            [('down', MouseButtons.left), ('up', MouseButtons.left)]);
      });
    }

    testWidgets(
        'cancel during canvas positioning transfers the press to virtual Left',
        (tester) async {
      final bus = MacTouchFeedbackBus();
      final canvas = _RecordingSink();
      final virtual = _RecordingSink();
      final positioning = canvas.absoluteGate = Completer<void>();
      const origin = Offset(100, 100);
      bus.acquireLeftHold(MacLeftHolder.canvasDrag, canvas, dragOrigin: origin);
      bus.moveHeldCursorToLocal(canvas, const Offset(125, 100));
      expect(canvas.cursorMovesTo, [origin]);
      bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
      bus.releaseLeftHold(MacLeftHolder.canvasDrag, canvas, cancelUnstarted: true);
      bus.releaseLeftHold(MacLeftHolder.virtualLeft, virtual);
      positioning.complete();
      await tester.pump();
      expect(canvas.cursorMovesTo, [origin]);
      expect(canvas.mouseEvents, isEmpty);
      expect(virtual.mouseEvents,
          [('down', MouseButtons.left), ('up', MouseButtons.left)]);
    });

    for (final virtualState in ['absent', 'lifted', 'canceled']) {
      testWidgets(
          'failed drag positioning with a normally lifted canvas (virtual Left $virtualState)',
          (tester) async {
        final bus = MacTouchFeedbackBus();
        final canvas = _RecordingSink()..canPosition = false;
        final virtual = _RecordingSink();
        const origin = Offset(100, 100);
        bus.acquireLeftHold(MacLeftHolder.canvasDrag, canvas, dragOrigin: origin);
        bus.moveHeldCursorToLocal(canvas, const Offset(125, 100));
        if (virtualState != 'absent') {
          bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
          if (virtualState == 'canceled') {
            bus.forceReleaseLeftHold(MacLeftHolder.virtualLeft, virtual);
          } else {
            bus.releaseLeftHold(MacLeftHolder.virtualLeft, virtual);
          }
        }
        bus.releaseLeftHold(MacLeftHolder.canvasDrag, canvas);
        await tester.pump();
        expect(canvas.cursorMovesTo, [origin]);
        expect(canvas.mouseEvents, isEmpty);
        expect(
          virtual.mouseEvents,
          virtualState == 'lifted'
              ? [('down', MouseButtons.left), ('up', MouseButtons.left)]
              : isEmpty,
        );
      });
    }

    group('direct drag origin', () {
      const origin = Offset(105, 100);
      const end = Offset(130, 100);
      late MacTouchFeedbackBus bus;
      late _RecordingSink canvas;
      late _RecordingSink virtual;
      late MacTouchGestureController controller;

      setUp(() {
        bus = MacTouchFeedbackBus();
        canvas = _RecordingSink();
        virtual = _RecordingSink();
        controller = MacTouchGestureController(
          sink: canvas,
          feedback: bus,
          configProvider: () =>
              const MacGestureConfig(preset: MacGesturePreset.directTouchScroll),
          clickPulseDuration: Duration.zero,
        );
      });
      tearDown(() => controller.dispose());

      Future<void> secondTapDown(WidgetTester tester) async {
        const tap = Offset(100, 100);
        controller.handlePointerDown(_down(1, tap, 0));
        controller.handlePointerUp(_up(1, tap, 10));
        controller.handlePointerDown(_down(2, origin, 20));
        await tester.pump(); // Finish the tap and the second contact's pre-hover.
        canvas.clear();
      }

      void tapVirtualLeft() {
        bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
        bus.releaseLeftHold(MacLeftHolder.virtualLeft, virtual,
            minHoldDuration: const Duration(milliseconds: 25));
      }

      testWidgets('canvas drag survives a same-packet virtual Left cancel',
          (tester) async {
        await secondTapDown(tester);
        bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
        controller.handlePointerMove(_move(2, end, 30));
        bus.cancelLeftHold(MacLeftHolder.virtualLeft, virtual);
        await tester.pump();
        controller.handlePointerUp(_up(2, end, 40));
        await tester.pump();
        expect(canvas.cursorMovesTo, [origin, end]);
        expect(canvas.downPositions.last, origin);
        expect(canvas.eventLog, ['moveTo', 'down:left', 'moveTo', 'up:left']);
        expect(virtual.eventLog, isEmpty);
      });

      testWidgets('a shared drag honors the pulse of the first holder to lift',
          (tester) async {
        await secondTapDown(tester);
        bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
        controller.handlePointerMove(_move(2, end, 30));
        await tester.pump();
        expect(canvas.cursorMovesTo, [origin, end]);
        bus.releaseLeftHold(MacLeftHolder.virtualLeft, virtual,
            minHoldDuration: const Duration(milliseconds: 25));
        await tester.pump(const Duration(milliseconds: 5));
        controller.handlePointerUp(_up(2, end, 35));
        await tester.pump(const Duration(milliseconds: 19));
        expect(virtual.eventLog, ['down:left']);
        await tester.pump(const Duration(milliseconds: 1));
        expect(virtual.eventLog, ['down:left', 'up:left']);
      });

      testWidgets('queued relative motion follows its virtual Left pointer',
          (tester) async {
        for (final cancel in [true, false]) {
          canvas.clear();
          final down = canvas.downGate = Completer<void>();
          bus.acquireLeftHold(MacLeftHolder.virtualLeft, canvas);
          await tester.pump();
          controller.handlePointerDown(_down(1, origin, 0));
          controller.handlePointerMove(_move(1, end, 10));
          if (cancel) {
            controller.handlePointerCancel(_cancel(1, end, 11));
            bus.cancelLeftHold(MacLeftHolder.virtualLeft, canvas);
          } else {
            controller.handlePointerUp(_up(1, end, 11));
            bus.releaseLeftHold(MacLeftHolder.virtualLeft, canvas);
          }
          expect(canvas.eventLog, ['down:left']);
          down.complete();
          await tester.pump();
          expect(canvas.eventLog, [
            'down:left',
            'downComplete',
            if (!cancel) 'moveDelta',
            'up:left',
          ]);
        }
        bus.resetAll();
      });

      testWidgets(
          'queued virtual taps keep their position before the next canvas tap',
          (tester) async {
        await secondTapDown(tester);
        canvas.downPositions.clear();
        final gate = canvas.absoluteGate = Completer<void>();
        controller.handlePointerMove(_move(2, end, 30));
        for (var i = 0; i < 2; i++) {
          bus.acquireLeftHold(MacLeftHolder.virtualLeft, canvas);
          bus.releaseLeftHold(MacLeftHolder.virtualLeft, canvas,
              minHoldDuration: const Duration(milliseconds: 25));
        }
        controller.handlePointerUp(_up(2, end, 40));
        const next = Offset(300, 100);
        controller.handlePointerDown(_down(3, next, 50));
        controller.handlePointerUp(_up(3, next, 60));
        canvas.canPosition = false;
        gate.complete();
        await tester.pump();
        canvas.canPosition = true;
        await tester.pump(const Duration(milliseconds: 50));
        expect(canvas.downPositions, [origin, origin, next]);
        expect(canvas.mouseEvents, [
          for (var i = 0; i < 3; i++) ...[
            ('down', MouseButtons.left),
            ('up', MouseButtons.left)
          ],
        ]);
      });

      for (final accepted in [false, true]) {
        testWidgets(
            'virtual taps across canvas positioning (accepted: $accepted)',
            (tester) async {
          await secondTapDown(tester);
          bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
          await tester.pump();
          canvas.canPosition = accepted;
          final gate = canvas.absoluteGate = Completer<void>();
          controller.handlePointerMove(_move(2, end, 30));
          void liftVirtual() =>
              bus.releaseLeftHold(MacLeftHolder.virtualLeft, virtual,
                  minHoldDuration: const Duration(milliseconds: 25));
          liftVirtual();
          await tester.pump(const Duration(milliseconds: 100));
          bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
          gate.complete();
          await tester.pump();
          liftVirtual();
          await tester.pump(const Duration(milliseconds: 25));
          expect(
              virtual.eventLog,
              accepted
                  ? ['down:left']
                  : ['down:left', 'up:left', 'down:left', 'up:left']);
          controller.handlePointerUp(_up(2, end, 160));
          await tester.pump();
          expect(canvas.mouseEvents, isEmpty);
          if (accepted) expect(virtual.eventLog, ['down:left', 'up:left']);
        });
      }

      for (final teardown in [false, true]) {
        testWidgets(
            'pending canvas origin with virtual ${teardown ? "teardown" : "pointer cancel"}',
            (tester) async {
          await secondTapDown(tester);
          canvas.canPosition = false;
          final gate = canvas.absoluteGate = Completer<void>();
          controller.handlePointerMove(_move(2, end, 30));
          tapVirtualLeft();
          if (teardown) {
            tapVirtualLeft();
            bus.forceReleaseLeftHold(MacLeftHolder.virtualLeft);
            controller.handlePointerUp(_up(2, end, 40));
          } else {
            bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
            controller.handlePointerUp(_up(2, end, 40));
            bus.cancelLeftHold(MacLeftHolder.virtualLeft, virtual);
          }
          gate.complete();
          await tester.pump(const Duration(milliseconds: 50));
          expect(
              virtual.eventLog, teardown ? isEmpty : ['down:left', 'up:left']);
          expect(canvas.mouseEvents, isEmpty);
        });
      }

      for (final cancelSecond in [false, true]) {
        testWidgets('rejected origin preserves first virtual tap (cancel second: $cancelSecond)',
            (tester) async {
          await _withVirtualMouse(tester, bus, virtual, (left, _) async {
            await secondTapDown(tester);
            canvas.canPosition = false;
            final originGate = canvas.absoluteGate = Completer<void>();
            controller.handlePointerMove(_move(2, end, 30));
            final send = tester.binding.handlePointerEvent;
            send(_down(3, left, 30));
            send(_up(3, left, 31));
            await tester.pump(const Duration(milliseconds: 100));
            send(_down(4, left, 130));
            expect(virtual.eventLog, isEmpty);
            originGate.complete();
            await tester.pump();
            send(cancelSecond ? _cancel(4, left, 131) : _up(4, left, 131));
            await tester.pump(const Duration(milliseconds: 24));
            expect(virtual.eventLog, ['down:left']);
            await tester.pump(const Duration(milliseconds: 1));
            final events = ['down:left', 'up:left', if (!cancelSecond) 'down:left'];
            expect(virtual.eventLog, events);
            await tester.pump(const Duration(milliseconds: 24));
            expect(virtual.eventLog, events);
            await tester.pump(const Duration(milliseconds: 1));
            expect(virtual.eventLog, [...events, if (!cancelSecond) 'up:left']);
            controller.handlePointerUp(_up(2, end, 180));
            expect(canvas.mouseEvents, isEmpty);
          });
        });
      }

      for (final canvasLifted in [false, true]) {
        testWidgets('rejected origin replays completed taps (canvas lifted: $canvasLifted)',
            (tester) async {
          await secondTapDown(tester);
          canvas.canPosition = false;
          final gate = canvas.absoluteGate = Completer<void>();
          controller.handlePointerMove(_move(2, end, 30));
          tapVirtualLeft();
          bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
          bus.releaseLeftHold(MacLeftHolder.virtualLeft, virtual,
              minHoldDuration: const Duration(milliseconds: 10));
          if (canvasLifted) controller.handlePointerUp(_up(2, end, 40));
          gate.complete();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 24));
          expect(virtual.eventLog, ['down:left']);
          await tester.pump(const Duration(milliseconds: 1));
          expect(virtual.eventLog, ['down:left', 'up:left', 'down:left']);
          await tester.pump(const Duration(milliseconds: 9));
          expect(virtual.eventLog.last, 'down:left');
          await tester.pump(const Duration(milliseconds: 1));
          expect(virtual.eventLog, ['down:left', 'up:left', 'down:left', 'up:left']);
          if (!canvasLifted) controller.handlePointerUp(_up(2, end, 70));
          expect(canvas.mouseEvents, isEmpty);
        });
      }

      testWidgets('rejected canvas cannot commit a canceled virtual press',
          (tester) async {
        await secondTapDown(tester);
        canvas.canPosition = false;
        controller.handlePointerMove(_move(2, end, 30));
        await tester.pump();
        controller.handlePointerMove(_move(2, const Offset(140, 100), 40));
        bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
        bus.forceReleaseLeftHold(MacLeftHolder.virtualLeft, virtual);
        controller.handlePointerUp(_up(2, const Offset(140, 100), 40));
        await tester.pump();
        expect(canvas.cursorMovesTo, [origin]);
        expect(canvas.mouseEvents, isEmpty);
        expect(virtual.mouseEvents, isEmpty);
      });

      for (final liftBeforeRejection in [false, true]) {
        testWidgets(
            'two virtual taps complete before canvas lift (first lift before rejection: $liftBeforeRejection)',
            (tester) async {
          await secondTapDown(tester);
          canvas.canPosition = false;
          final positioning = canvas.absoluteGate = Completer<void>();
          controller.handlePointerMove(_move(2, end, 30));
          if (liftBeforeRejection) tapVirtualLeft();
          positioning.complete();
          await tester.pump();
          if (!liftBeforeRejection) tapVirtualLeft();
          await tester.pump(const Duration(milliseconds: 24));
          expect(virtual.eventLog, ['down:left']);
          await tester.pump(const Duration(milliseconds: 1));
          expect(virtual.eventLog, ['down:left', 'up:left']);

          controller.handlePointerMove(_move(2, const Offset(140, 100), 60));
          await tester.pump(const Duration(milliseconds: 75));
          tapVirtualLeft();
          await tester.pump(const Duration(milliseconds: 25));
          final clicks = ['down:left', 'up:left', 'down:left', 'up:left'];
          expect(virtual.eventLog, clicks);
          controller.handlePointerUp(_up(2, const Offset(140, 100), 160));
          await tester.pump();
          expect(virtual.eventLog, clicks);
          expect(canvas.cursorMovesTo, [origin]);
          expect(canvas.mouseEvents, isEmpty);
        });
      }

      testWidgets('virtual-first release completes when the canvas origin fails',
          (tester) async {
        await secondTapDown(tester);
        bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
        await tester.pump(const Duration(milliseconds: 25));
        canvas.canPosition = false;
        final positioning = canvas.absoluteGate = Completer<void>();
        controller.handlePointerMove(_move(2, end, 30));
        bus.releaseLeftHold(MacLeftHolder.virtualLeft, virtual,
            minHoldDuration: const Duration(milliseconds: 25));
        expect(virtual.eventLog, ['down:left']);
        positioning.complete();
        await tester.pump();
        expect(virtual.eventLog, ['down:left', 'up:left']);
        controller.handlePointerUp(_up(2, end, 40));
        await tester.pump();
        expect(virtual.eventLog, ['down:left', 'up:left']);
        expect(canvas.cursorMovesTo, [origin]);
      });

      for (final release in ['virtual first', 'canvas first', 'teardown']) {
        testWidgets('virtual Left joins after rejection ($release)', (tester) async {
          await secondTapDown(tester);
          canvas.canPosition = false;
          controller.handlePointerMove(_move(2, end, 30));
          await tester.pump();
          expect(canvas.cursorMovesTo, [origin]);
          final down = release == 'teardown' ? Completer<void>() : null;
          virtual.downGate = down;
          bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
          canvas.canPosition = true;
          controller.handlePointerMove(_move(2, const Offset(140, 100), 31));
          await tester.pump();
          expect(virtual.eventLog, ['down:left']);
          expect(canvas.cursorMovesTo, [origin]);

          void liftVirtual() => bus.releaseLeftHold(
              MacLeftHolder.virtualLeft, virtual,
              minHoldDuration: const Duration(milliseconds: 25));
          if (release == 'virtual first') liftVirtual();
          controller.handlePointerCancel(_cancel(2, end, 32));
          if (down != null) {
            bus.forceReleaseLeftHold(MacLeftHolder.virtualLeft, virtual);
            await tester.pump();
            expect(virtual.eventLog, ['down:left']);
            down.complete();
            await tester.pump();
            expect(virtual.eventLog, ['down:left', 'downComplete', 'up:left']);
          } else {
            if (release == 'canvas first') liftVirtual();
            await tester.pump(const Duration(milliseconds: 24));
            expect(virtual.eventLog, ['down:left']);
            await tester.pump(const Duration(milliseconds: 1));
            expect(virtual.eventLog, ['down:left', 'up:left']);
          }
          expect(canvas.mouseEvents, isEmpty);
        });
      }

      for (final (positioned, cancel) in [
        (false, false), (false, true), (true, true),
      ]) {
        testWidgets(
            'virtual Left owns press (positioned: $positioned, cancel: $cancel)',
            (tester) async {
          await secondTapDown(tester);
          bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
          await tester.pump();
          canvas.canPosition = positioned;
          final gate = canvas.absoluteGate = Completer<void>();
          controller.handlePointerMove(_move(2, end, 30));
          expect(canvas.cursorMovesTo, [origin]);
          if (cancel) {
            controller.handlePointerCancel(_cancel(2, end, 30));
          } else {
            controller.handlePointerUp(_up(2, end, 30));
          }
          bus.releaseLeftHold(MacLeftHolder.virtualLeft, virtual);
          gate.complete();
          await tester.pump();
          expect(canvas.cursorMovesTo, [origin]);
          expect(canvas.mouseEvents, isEmpty);
          expect(virtual.eventLog, ['down:left', 'up:left']);
        });
      }

      testWidgets('origin skipped before down stays canceled after an external hold joins',
          (tester) async {
        canvas.canPosition = false;
        bus.acquireLeftHold(MacLeftHolder.canvasDrag, canvas, dragOrigin: origin);
        bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
        bus.releaseLeftHold(MacLeftHolder.canvasDrag, canvas, cancelUnstarted: true);
        bus.acquireLeftHold(MacLeftHolder.canvasDrag, canvas, dragOrigin: end);
        bus.forceReleaseLeftHold(MacLeftHolder.virtualLeft, virtual);
        await tester.pump();
        expect(canvas.cursorMovesTo, [origin, end]);

        bus.setVirtualLeftButtonHeld(true);
        canvas.canPosition = true;
        bus.moveHeldCursorToLocal(canvas, end);
        await tester.pump();
        expect(canvas.cursorMovesTo, [origin, end]);
        bus.releaseLeftHold(MacLeftHolder.canvasDrag, canvas, cancelUnstarted: true);

        bus.acquireLeftHold(MacLeftHolder.canvasDrag, canvas);
        bus.moveHeldCursor(canvas, const Offset(3, 0));
        await tester.pump();
        expect(canvas.cursorDeltas, [const Offset(3, 0)]);
        bus.releaseLeftHold(MacLeftHolder.canvasDrag, canvas);
        bus.setVirtualLeftButtonHeld(false);
        await tester.pump();
        expect(canvas.mouseEvents, isEmpty);
      });
    });

    testWidgets(
        'virtual Left keeps cursor motion and the next canvas drag after cancel',
        (tester) async {
      final bus = MacTouchFeedbackBus();
      final virtual = _RecordingSink();
      final canvas = _RecordingSink();
      final down = virtual.downGate = Completer<void>();
      bus.acquireLeftHold(MacLeftHolder.virtualLeft, virtual);
      bus.acquireLeftHold(MacLeftHolder.canvasDrag, canvas,
          dragOrigin: const Offset(100, 100));
      bus.moveHeldCursorToLocal(canvas, const Offset(125, 100));
      bus.moveHeldCursor(canvas, const Offset(10, 0));
      bus.releaseLeftHold(MacLeftHolder.canvasDrag, canvas, cancelUnstarted: true);
      bus.moveHeldCursor(canvas, const Offset(3, 0));
      const next = Offset(200, 100);
      const end = Offset(225, 100);
      bus.acquireLeftHold(MacLeftHolder.canvasDrag, canvas, dragOrigin: next);
      bus.moveHeldCursorToLocal(canvas, end);
      bus.releaseLeftHold(MacLeftHolder.canvasDrag, canvas);
      bus.releaseLeftHold(MacLeftHolder.virtualLeft, virtual);
      down.complete();
      await tester.pump();
      expect(canvas.cursorDeltas, [const Offset(3, 0)]);
      expect(canvas.cursorMovesTo, [next, end]);
      expect(virtual.mouseEvents,
          [('down', MouseButtons.left), ('up', MouseButtons.left)]);
      expect(canvas.mouseEvents, isEmpty);
    });

    for (final stallMove in [false, true]) {
      testWidgets(
          'direct drag keeps the latest absolute target during a stalled ${stallMove ? "move" : "down"}',
          (tester) async {
        final sink = _RecordingSink();
        final controller = MacTouchGestureController(
          sink: sink,
          configProvider: () => const MacGestureConfig(
              preset: MacGesturePreset.directTouchScroll),
          clickPulseDuration: Duration.zero,
        );
        addTearDown(controller.dispose);
        const start = Offset(100, 100);
        controller.handlePointerDown(_down(1, start, 0));
        controller.handlePointerUp(_up(1, start, 10));
        await tester.pump();
        final down = sink.downGate = Completer<void>();
        controller.handlePointerDown(_down(2, start, 30));
        controller.handlePointerMove(_move(2, const Offset(120, 100), 40));
        await tester.pump();
        expect(sink.eventLog.last, 'down:left');
        sink.clear();
        final blocked =
            stallMove ? (sink.absoluteGate = Completer<void>()) : down;
        if (stallMove) {
          down.complete();
          await tester.pump();
        }
        final expected = [if (stallMove) const Offset(120, 100)];
        for (var i = 1; i <= 40; i++) {
          controller
              .handlePointerMove(_move(2, Offset(120.0 + i, 100), 40 + i));
        }
        controller.handlePointerUp(_up(2, const Offset(160, 100), 81));
        expect(sink.cursorMovesTo, expected);
        expect(sink.mouseEvents, isEmpty);
        blocked.complete();
        await tester.pump();
        expect(sink.cursorMovesTo, [...expected, const Offset(160, 100)]);
        expect(sink.eventLog.last, 'up:left');
        expect(sink.mouseEvents, [('up', MouseButtons.left)]);
      });
    }

    testWidgets(
        'a lifted virtual Left keeps its native pulse and queues the next canvas tap',
        (tester) async {
      final bus = MacTouchFeedbackBus();
      final drag = _RecordingSink();
      final overlay = _RecordingSink();
      final canvas = _RecordingSink(eventLog: overlay.eventLog);
      final controller = MacTouchGestureController(
        sink: canvas,
        configProvider: () =>
            const MacGestureConfig(preset: MacGesturePreset.directTouchScroll),
        feedback: bus,
        clickPulseDuration: Duration.zero,
      );
      addTearDown(controller.dispose);
      final store = MacGestureConfigStore.instance;
      final saved = store.config;
      await store.update(saved.copyWith(showVirtualMouseButtons: true));
      try {
        await tester.pumpWidget(MaterialApp(
            home: MacVirtualMouseOverlay(
          sink: overlay,
          feedback: bus,
          configStore: store,
        )));
        final up = drag.upGate = Completer<void>();
        bus.acquireLeftHold(MacLeftHolder.canvasDrag, drag);
        bus.releaseLeftHold(MacLeftHolder.canvasDrag, drag);
        final down = overlay.downGate = Completer<void>();
        await tester.tap(find.byKey(const ValueKey('virtual-mouse-left-btn')));
        expect(bus.virtualLeftButtonHeld, isFalse);
        await tester.pump(const Duration(milliseconds: 40));
        const target = Offset(300, 100);
        controller.handlePointerDown(_down(1, target, 40));
        controller.handlePointerUp(_up(1, target, 41));
        expect(canvas.cursorMovesTo, isEmpty);
        expect(overlay.mouseEvents, isEmpty);
        up.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 30));
        expect(overlay.eventLog, ['down:left']);
        down.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 24));
        expect(overlay.eventLog, ['down:left', 'downComplete']);
        await tester.pump(const Duration(milliseconds: 1));
        expect(overlay.eventLog, [
          'down:left',
          'downComplete',
          'up:left',
          'moveTo',
          'down:left',
          'up:left',
        ]);
        expect(canvas.downPositions, [target]);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        bus.resetAll();
        await store.update(saved);
      }
    });

    testWidgets('canvas teardown releases before a later virtual Left press',
        (tester) async {
      for (final liftEarly in [true, false]) {
        final bus = MacTouchFeedbackBus();
        final sink = _RecordingSink();
        final move = sink.moveGate = Completer<void>();
        bus.acquireLeftHold(MacLeftHolder.canvasDrag, sink);
        bus.moveHeldCursor(sink, const Offset(10, 0));
        await tester.pump();
        bus.releaseLeftHold(MacLeftHolder.canvasDrag, sink);
        bus.acquireLeftHold(MacLeftHolder.virtualLeft, sink);
        void liftVirtual() =>
            bus.releaseLeftHold(MacLeftHolder.virtualLeft, sink,
                minHoldDuration: const Duration(milliseconds: 25));
        if (liftEarly) liftVirtual();
        expect(sink.eventLog, ['down:left', 'moveDelta']);
        bus.forceReleaseLeftHold(MacLeftHolder.canvasDrag, sink);
        expect(sink.eventLog, ['down:left', 'moveDelta', 'up:left']);
        await tester.pump(const Duration(milliseconds: 100));
        move.complete();
        await tester.pump();
        final events = [
          'down:left', 'moveDelta', 'up:left', 'moveComplete', 'down:left'
        ];
        expect(sink.eventLog, events);
        if (!liftEarly) liftVirtual();
        await tester.pump(const Duration(milliseconds: 24));
        expect(sink.eventLog, events);
        await tester.pump(const Duration(milliseconds: 1));
        expect(sink.eventLog, [...events, 'up:left']);
      }
    });

    testWidgets(
        'canvas disposal honors the pulse deadline during a stalled move',
        (tester) async {
      for (final disableOverlay in [false, true]) {
        final bus = MacTouchFeedbackBus();
        final sink = _DockTrackpadSink();
        final move = sink.native.moveGate = Completer<void>();
        bus.acquireLeftHold(MacLeftHolder.virtualLeft, sink);
        bus.acquireLeftHold(MacLeftHolder.canvasDrag, sink);
        bus.releaseLeftHold(MacLeftHolder.virtualLeft, sink,
            minHoldDuration: const Duration(milliseconds: 25));
        bus.moveHeldCursor(sink, const Offset(5, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 5));
        bus.forceReleaseLeftHold(MacLeftHolder.canvasDrag, sink);
        await tester.pump(Duration(milliseconds: disableOverlay ? 5 : 19));
        expect(sink.native.eventLog, ['down:left', 'moveDelta']);
        if (disableOverlay) {
          bus.forceReleaseLeftHold(MacLeftHolder.virtualLeft, sink);
        } else {
          await tester.pump(const Duration(milliseconds: 1));
        }
        expect(sink.native.eventLog, ['down:left', 'moveDelta', 'up:left']);
        await tester.pump(Duration(milliseconds: disableOverlay ? 90 : 75));
        move.complete();
        await tester.pump();
        expect(sink.native.eventLog,
            ['down:left', 'moveDelta', 'up:left', 'moveComplete']);
      }
    });

    testWidgets('canvas disposal preserves the final dock drag move under Left',
        (tester) async {
      final bus = MacTouchFeedbackBus();
      final sink = _DockTrackpadSink();
      bus.acquireLeftHold(MacLeftHolder.virtualLeft, sink);
      await tester.pump(const Duration(milliseconds: 30));
      final move = sink.native.moveGate = Completer<void>();
      unawaited(sink.moveCursorByDelta(const Offset(5, 0), isTouchMode: false));
      await tester.pump();
      unawaited(sink.moveCursorByDelta(const Offset(10, 0), isTouchMode: false));
      bus.releaseLeftHold(MacLeftHolder.virtualLeft, sink,
          minHoldDuration: const Duration(milliseconds: 25));
      bus.forceReleaseLeftHold(MacLeftHolder.canvasDrag, sink);
      move.complete();
      await tester.pump();
      expect(sink.native.cursorDeltas,
          [const Offset(5, 0), const Offset(10, 0)]);
      expect(sink.native.eventLog, [
        'down:left',
        'moveDelta',
        'moveComplete',
        'moveDelta',
        'moveComplete',
        'up:left',
      ]);
    });

    testWidgets(
        'disposing before direct long-press origin finishes never leaves a stuck press',
        (tester) async {
      final bus = MacTouchFeedbackBus();
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        feedback: bus,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
          precisionAutoClickOnRelease: true,
        ),
        clickPulseDuration: Duration.zero,
      );
      controller.handlePointerDown(_down(1, const Offset(100, 100), 0));
      await tester.pump(const Duration(milliseconds: 450));
      controller.handlePointerMove(_move(1, const Offset(120, 100), 460));
      await tester.pump();
      sink.clear();
      final anchor = sink.absoluteGate = Completer<void>();
      await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
      controller.handlePointerUp(_up(1, const Offset(120, 100), 970));
      controller.dispose();
      anchor.complete();
      await tester.pump();
      expect(sink.mouseEvents, isEmpty);
      expect(bus.leftButtonHeld, isFalse);
      bus.resetAll();
    });

    testWidgets('only the owner can interrupt a shared native click pulse',
        (tester) async {
      for (final teardownHolder in MacLeftHolder.values) {
        for (final canvasLifted in [true, false]) {
          final bus = MacTouchFeedbackBus();
          final sink = _RecordingSink();
          bus.acquireLeftHold(MacLeftHolder.virtualLeft, sink);
          bus.acquireLeftHold(MacLeftHolder.canvasDrag, sink);
          bus.releaseLeftHold(MacLeftHolder.virtualLeft, sink,
              minHoldDuration: const Duration(milliseconds: 25));
          await tester.pump(const Duration(milliseconds: 5));
          if (canvasLifted) {
            bus.releaseLeftHold(MacLeftHolder.canvasDrag, sink);
            await tester.pump();
          }
          expect(sink.eventLog, ['down:left']);
          bus.forceReleaseLeftHold(teardownHolder, sink);
          final overlayDisabled = teardownHolder == MacLeftHolder.virtualLeft;
          final expected = ['down:left', if (overlayDisabled) 'up:left'];
          if (canvasLifted) expect(sink.eventLog, expected);
          if (!canvasLifted && overlayDisabled) {
            expect(sink.eventLog, ['down:left']);
            bus.releaseLeftHold(MacLeftHolder.canvasDrag, sink);
          }
          await tester.pump();
          expect(sink.eventLog, expected);
          await tester.pump(const Duration(milliseconds: 19));
          expect(sink.eventLog, expected);
          await tester.pump(const Duration(milliseconds: 1));
          expect(sink.eventLog, ['down:left', 'up:left']);
        }
      }
    });

    testWidgets(
        'only virtual Left teardown interrupts its pending native pulse',
        (tester) async {
      final bus = MacTouchFeedbackBus();
      final sink = _RecordingSink();
      bus.acquireLeftHold(MacLeftHolder.virtualLeft, sink);
      bus.releaseLeftHold(MacLeftHolder.virtualLeft, sink,
          minHoldDuration: const Duration(milliseconds: 25));
      await tester.pump(const Duration(milliseconds: 5));
      bus.forceReleaseLeftHold(MacLeftHolder.canvasDrag);
      await tester.pump(const Duration(milliseconds: 5));
      expect(sink.eventLog, ['down:left']);
      final up = sink.upGate = Completer<void>();
      bus.forceReleaseLeftHold(MacLeftHolder.virtualLeft);
      expect(sink.eventLog, ['down:left', 'up:left']);
      bus.acquireLeftHold(MacLeftHolder.canvasDrag, sink);
      bus.releaseLeftHold(MacLeftHolder.canvasDrag, sink);
      await tester.pump(const Duration(milliseconds: 25));
      expect(sink.eventLog, ['down:left', 'up:left']);
      up.complete();
      await tester.pump();
      expect(sink.eventLog, ['down:left', 'up:left', 'down:left', 'up:left']);
    });

    testWidgets(
        'a pending Right pulse preserves button order across the next packet',
        (tester) async {
      final sink = _RecordingSink();
      await _withVirtualMouse(tester, MacTouchFeedbackBus(), sink,
          (left, right) async {
        final send = tester.binding.handlePointerEvent;
        send(_down(1, right, 0));
        send(_up(1, right, 0));
        await tester.pump(const Duration(milliseconds: 5));
        send(_down(2, right, 5));
        send(_down(3, left, 5));
        await tester.pump();
        expect(sink.eventLog, ['down:right']);
        await tester.pump(const Duration(milliseconds: 20));
        expect(sink.eventLog,
            ['down:right', 'up:right', 'down:right', 'down:left']);
        send(_up(2, right, 25));
        await tester.pump(const Duration(milliseconds: 25));
        sink.clear();
        send(_down(4, right, 50));
        send(_up(4, right, 50));
        await tester.pump(const Duration(milliseconds: 25));
        expect(sink.eventLog, ['down:right', 'up:right']);
        send(_up(3, left, 75));
        await tester.pump();
        expect(sink.eventLog.last, 'up:left');
      });
    });

    for (final button in [MouseButtons.left, MouseButtons.right]) {
      testWidgets('virtual ${button.name} pointer cancel preserves the preceding tap',
          (tester) async {
        final sink = _RecordingSink();
        await _withVirtualMouse(tester, MacTouchFeedbackBus(), sink, (left, right) async {
          final pos = button == MouseButtons.left ? left : right;
          final send = tester.binding.handlePointerEvent;
          send(_down(1, pos, 0));
          send(_up(1, pos, 0));
          send(_down(2, pos, 0));
          send(_cancel(2, pos, 0));
          await tester.pump(const Duration(milliseconds: 24));
          expect(sink.mouseEvents, [('down', button)]);
          await tester.pump(const Duration(milliseconds: 1));
          expect(sink.mouseEvents, [('down', button), ('up', button)]);
        });
      });

      testWidgets('virtual ${button.name} down is dispatched first in its packet',
          (tester) async {
        final sink = _RecordingSink();
        await _withVirtualMouse(tester, MacTouchFeedbackBus(), sink, (left, right) async {
          final leftFirst = button == MouseButtons.left;
          final first = leftFirst ? left : right;
          final second = leftFirst ? right : left;
          final send = tester.binding.handlePointerEvent;
          send(_down(1, first, 0));
          send(_down(2, second, 0));
          await tester.pump();
          expect(sink.mouseEvents,
              [('down', button), ('down', leftFirst ? MouseButtons.right : MouseButtons.left)]);
          send(_up(1, first, 1));
          send(_up(2, second, 1));
          await tester.pump(const Duration(milliseconds: 25));
        });
      });
    }

    for (final ms in [0, 25]) {
      testWidgets('virtual Right holds for ${ms}ms from native down completion',
          (tester) async {
        final sink = _RecordingSink();
        await _withVirtualMouse(tester, MacTouchFeedbackBus(), sink, (_, right) async {
          final send = tester.binding.handlePointerEvent;
          send(_down(1, right, 0));
          send(_cancel(1, right, 0));
          await tester.pump();
          expect(sink.eventLog, isEmpty);
          final down = sink.downGate = Completer<void>();
          send(_down(2, right, 5));
          send(_up(2, right, 5));
          await tester.pump(const Duration(milliseconds: 100));
          expect(sink.eventLog, ['down:right']);
          down.complete();
          await tester.pump();
          if (ms > 0) {
            await tester.pump(Duration(milliseconds: ms - 1));
            expect(sink.eventLog, ['down:right', 'downComplete']);
            await tester.pump(const Duration(milliseconds: 1));
          }
          expect(sink.eventLog, ['down:right', 'downComplete', 'up:right']);
        }, pulse: Duration(milliseconds: ms));
      });
    }

    for (final dispose in [true, false]) {
      testWidgets('overlay teardown releases virtual Right (dispose: $dispose)',
          (tester) async {
        final sink = _RecordingSink();
        await _withVirtualMouse(tester, MacTouchFeedbackBus(), sink, (_, right) async {
          final send = tester.binding.handlePointerEvent;
          send(_down(1, right, 0));
          await tester.pump();
          if (dispose) {
            await tester.pumpWidget(const SizedBox.shrink());
            send(_cancel(1, right, 1));
          } else {
            send(_up(1, right, 1));
            await tester.pump();
            send(_down(2, right, 1)); // Queued behind the first pulse.
            tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
            send(_cancel(2, right, 1));
            tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          }
          expect(sink.eventLog, ['down:right', 'up:right']);
          await tester.pump(const Duration(milliseconds: 50));
          expect(sink.eventLog, ['down:right', 'up:right']);
        });
      });
    }

    testWidgets('a release flush waits for both the in-flight and final frame',
        (tester) async {
      final first = Completer<void>();
      final last = Completer<void>();
      final sent = <Offset>[];
      final coalescer = MacPerFrameInputCoalescer(
        onEmitDeltaMove: (delta, _) {
          sent.add(delta);
          return sent.length == 1 ? first.future : last.future;
        },
        onEmitTrackpadScroll: (_, __) {},
      );
      final firstMove =
          coalescer.enqueueDeltaMove(const Offset(5, 0), isTouchMode: false);
      await tester.pump();
      final lastMove =
          coalescer.enqueueDeltaMove(const Offset(0, 8), isTouchMode: false);
      var released = false;
      final release = coalescer.flush().then((_) => released = true);
      await tester.pump();
      expect(sent, [const Offset(5, 0)]);
      expect(released, isFalse);
      first.complete();
      await firstMove;
      await tester.pump();
      expect(sent, [const Offset(5, 0), const Offset(0, 8)]);
      expect(released, isFalse);
      last.complete();
      await lastMove;
      await release;
      expect(released, isTrue);
    });

    for (final order in [
      'canvas up first',
      'overlay up first',
      'overlay down first'
    ]) {
      testWidgets('virtual Left and canvas share one native hold: $order',
          (tester) async {
        final sink = _RecordingSink();
        final overlaySink = _RecordingSink(eventLog: sink.eventLog);
        final bus = MacTouchFeedbackBus.instance..resetAll();
        final store = MacGestureConfigStore.instance;
        final saved = store.config;
        await store.update(const MacGestureConfig(
          preset: MacGesturePreset.enhancedTrackpad,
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
                  clickPulseDuration: Duration.zero),
            ],
          )));
          final left = tester
              .getCenter(find.byKey(const ValueKey('virtual-mouse-left-btn')));
          final overlayFirst = order == 'overlay down first';
          TestGesture? overlay;
          Completer<void>? down;
          if (overlayFirst) {
            down = sink.downGate = overlaySink.downGate = Completer<void>();
            overlay = await tester.startGesture(left);
          }
          final canvas = await tester.startGesture(const Offset(100, 100));
          await tester.pump(const Duration(milliseconds: 450));
          await canvas.moveBy(const Offset(20, 0));
          if (!overlayFirst) {
            await tester.pump();
            sink.clear();
            down = sink.downGate = overlaySink.downGate = Completer<void>();
            await tester.pump(
                MacTouchGestureController.kMagnifierDwellSelectTimeout);
            await canvas.moveBy(const Offset(20, 0));
          }
          overlay ??= await tester.startGesture(left);
          expect(bus.virtualLeftButtonHeld, isTrue);
          expect(sink.eventLog, ['down:left']);

          if (order == 'canvas up first') {
            await canvas.up();
            controller.dispose();
            bus.resetAll();
            expect(bus.virtualLeftButtonHeld, isTrue);
          } else {
            await overlay.up();
          }
          await tester.pump();
          expect(sink.eventLog, ['down:left']);
          down!.complete();
          await tester.pump();
          if (overlayFirst) {
            expect(sink.eventLog,
                ['down:left', 'downComplete', 'moveDelta', 'up:left']);
          } else {
            expect(sink.eventLog, ['down:left', 'downComplete', 'moveDelta']);
          }
          if (order == 'canvas up first') {
            await overlay.up();
          } else {
            await canvas.up();
          }
          await tester.pump();
          expect(bus.virtualLeftButtonHeld, isFalse);
          expect(sink.eventLog,
              ['down:left', 'downComplete', 'moveDelta', 'up:left']);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          controller.dispose();
          bus.resetAll();
          await store.update(saved);
        }
      });
    }

    testWidgets(
      'directTouchScroll unifies long-press drag with left-button hold and ignores precisionAutoClickOnRelease',
      (tester) async {
        final sink = _RecordingSink();
        final bus = MacTouchFeedbackBus.instance..resetAll();
        final controller = MacTouchGestureController(
          sink: sink,
          configProvider: () => const MacGestureConfig(
            preset: MacGesturePreset.directTouchScroll,
            precisionAutoClickOnRelease: true,
          ),
          feedback: bus,
        );
        try {
          controller.handlePointerDown(_down(1, const Offset(150, 200), 0));
          await tester.pump(const Duration(milliseconds: 450));

          expect(controller.phase, MacGesturePhase.longPressArmed);
          expect(sink.hints.last, '松手右键 · 滑动定位光标');
          sink.clear();

          controller.handlePointerMove(_move(1, const Offset(170, 200), 470));
          expect(controller.phase, MacGesturePhase.magnifierLocating);
          expect(controller.isLeftButtonHeld, isFalse);
          expect(bus.holdOrigin, isNull);
          expect(bus.magnifier?.mode, MacMagnifierMode.locating);
          await tester.pump();
          sink.clear();

          await tester.pump(MacTouchGestureController.kMagnifierDwellSelectTimeout);
          expect(controller.phase, MacGesturePhase.dragging);
          expect(controller.isLeftButtonHeld, isTrue);
          expect(bus.dragPosition, const Offset(170, 200));
          expect(bus.magnifier?.mode, MacMagnifierMode.selecting);
          await tester.pump();
          expect(sink.cursorMovesTo, [const Offset(170, 200)]);
          expect(sink.downPositions.last, const Offset(170, 200));
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);
          expect(sink.cursorDeltas, isEmpty);

          controller.handlePointerMove(_move(1, const Offset(190, 200), 990));
          await tester.pump();
          expect(sink.cursorMovesTo.last, const Offset(190, 200));
          expect(sink.mouseEvents, [('down', MouseButtons.left)]);

          controller.handlePointerUp(_up(1, const Offset(190, 200), 1010));
          await tester.pump(const Duration(milliseconds: 50));
          expect(controller.phase, MacGesturePhase.idle);
          expect(controller.isLeftButtonHeld, isFalse);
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
          bus.resetAll();
        }
      },
    );
  });
}
