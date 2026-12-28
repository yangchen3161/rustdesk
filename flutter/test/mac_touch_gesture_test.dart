import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' as common;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_bottom_dock.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_capsule.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_keyboard_panel.dart';
import 'package:flutter_hbb/mobile/gestures/mac_perf_capsule.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_controller.dart';
import 'package:flutter_hbb/mobile/gestures/mac_virtual_mouse_overlay.dart';
import 'package:flutter_hbb/mobile/pages/remote_page.dart' show buildMobileCanvasViewport;
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/utils/image.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

class _RecordingSink implements MacGestureActionSink {
  @override
  bool isCanvasLocked = false;

  final List<Offset> cursorMovesTo = [];
  final List<Offset> cursorDeltas = [];
  final List<(String, MouseButtons)> mouseEvents = [];
  final List<(int, int)> trackpadScrolls = [];
  final List<Offset> canvasPans = [];
  final List<double> canvasScales = [];
  final List<Offset> canvasScaleFocals = [];
  final List<String> combos = [];
  final List<MacHapticType> haptics = [];
  final List<String?> hints = [];
  int resetCount = 0;
  bool Function(Offset)? inRemoteRectPredicate;
  bool Function(Offset)? blockedPredicate;

  @override
  void setCanvasLocked(bool locked) => isCanvasLocked = locked;

  @override
  bool isBlocked(Offset localPosition) =>
      blockedPredicate?.call(localPosition) ?? false;

  @override
  bool isInRemoteRect(Offset localPosition) =>
      inRemoteRectPredicate?.call(localPosition) ?? true;

  @override
  Future<bool> moveCursorToLocal(Offset localPosition) async {
    cursorMovesTo.add(localPosition);
    return true;
  }

  @override
  Future<void> moveCursorByDelta(Offset delta,
      {required bool isTouchMode}) async {
    cursorDeltas.add(delta);
  }

  @override
  Future<void> tapMouse(MouseButtons button) async {
    mouseEvents.add(('tap', button));
  }

  @override
  Future<void> mouseDown(MouseButtons button) async {
    mouseEvents.add(('down', button));
  }

  @override
  Future<void> mouseUp(MouseButtons button) async {
    mouseEvents.add(('up', button));
  }

  @override
  void sendTrackpadScroll(int dx, int dy) {
    trackpadScrolls.add((dx, dy));
  }

  @override
  void panCanvas(Offset delta) {
    canvasPans.add(delta);
  }

  @override
  void scaleCanvas(double scaleFactor, Offset focalPoint) {
    canvasScales.add(scaleFactor);
    canvasScaleFocals.add(focalPoint);
  }

  @override
  void resetCanvas() {
    resetCount++;
  }

  @override
  Future<void> sendMacCombo(
    String vkName, {
    bool alt = false,
    bool ctrl = false,
    bool shift = false,
    bool command = false,
  }) async {
    final mods = <String>[
      if (ctrl) 'Ctrl',
      if (alt) 'Alt',
      if (shift) 'Shift',
      if (command) 'Cmd',
    ];
    combos.add(mods.isEmpty ? vkName : '${mods.join('+')}+$vkName');
  }

  @override
  void triggerHaptic(MacHapticType type) => haptics.add(type);

  @override
  void showStatusHint(String? message, {bool transient = true}) =>
      hints.add(message);
}

class _FixedInsetCanvasModel extends CanvasModel {
  _FixedInsetCanvasModel(super.parent,
      {required this.fullSize, required this.insetBottom});

  final Size fullSize;
  final double insetBottom;

  @override
  Size getSize({bool ignoreBottomInset = false}) {
    return Size(
      fullSize.width,
      ignoreBottomInset ? fullSize.height : fullSize.height - insetBottom,
    );
  }
}

class _CanvasSession extends Fake implements FFI {
  _CanvasSession(double displayHeight, {CanvasModel Function(FFI)? buildCanvas}) {
    ffiModel = _CanvasPeer(this, displayHeight)
      ..pi.platform = kPeerPlatformMacOS;
    canvasModel = buildCanvas != null
        ? buildCanvas(this)
        : CanvasModel(WeakReference(this));
  }

  @override
  final common.SessionID sessionId = const Uuid().v4obj();
  @override
  late final FfiModel ffiModel;
  @override
  final ImageModel imageModel = _ReadyFrame();
  @override
  late final cursorModel = CursorModel(WeakReference(this));
  @override
  late final CanvasModel canvasModel;
}

class _CanvasPeer extends FfiModel {
  _CanvasPeer(FFI session, double height)
      : rect = Rect.fromLTWH(0, 0, 390, height),
        super(WeakReference(session));
  @override
  final Rect rect;
}

class _ReadyFrame extends Fake implements ImageModel {
  @override
  bool get hasFrame => true;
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

PointerCancelEvent _cancel(int pointer, Offset pos, int ms) => PointerCancelEvent(
      pointer: pointer,
      position: pos,
      timeStamp: Duration(milliseconds: ms),
      kind: PointerDeviceKind.touch,
    );

void main() {
  group('MacGestureConfig & MacBackNavigationGuard', () {
    test('activates by default for all desktop peers (Mac/Win/Linux) and skips Android',
        () {
      const cfg = MacGestureConfig();
      expect(cfg.isEffectiveForPeer(kPeerPlatformMacOS), isTrue);
      expect(cfg.isEffectiveForPeer(kPeerPlatformWindows), isTrue);
      expect(cfg.isEffectiveForPeer(kPeerPlatformLinux), isTrue);
      expect(cfg.isEffectiveForPeer(kPeerPlatformAndroid), isFalse);
      expect(cfg.isEffectiveForPeer(''), isFalse);
      expect(cfg.enableThreeFingerSwipeDown, isFalse);

      final roundTripped = MacGestureConfig.fromJson(cfg
          .copyWith(
            enabledOverride: false,
            preset: MacGesturePreset.enhancedTrackpad,
            directTouchLayout:
                DirectTouchScrollLayout.singleFingerScrollTwoFingerPan,
            naturalScroll: false,
            enableThreeFingerSwipeDown: true,
          )
          .toJson());
      expect(roundTripped.isEffectiveForPeer(kPeerPlatformMacOS), isFalse);
      expect(roundTripped.isEffectiveForPeer(kPeerPlatformWindows), isFalse);
      expect(roundTripped.preset, MacGesturePreset.enhancedTrackpad);
      expect(
        roundTripped.directTouchLayout,
        DirectTouchScrollLayout.singleFingerScrollTwoFingerPan,
      );
      expect(roundTripped.naturalScroll, isFalse);
      expect(roundTripped.enableThreeFingerSwipeDown, isTrue);
    });

    test('maps first Android back swipe to Mac back and rapid second to exit',
        () {
      final guard = MacBackNavigationGuard(
        exitConfirmWindow: const Duration(milliseconds: 1800),
      );
      final t0 = DateTime(2026, 1, 1, 12, 0, 0);
      expect(guard.onSystemBack(now: t0), MacBackDecision.navigateMacBack);
      expect(
        guard.onSystemBack(now: t0.add(const Duration(milliseconds: 700))),
        MacBackDecision.allowSessionClose,
      );
      // After consuming exit, next press starts fresh.
      expect(
        guard.onSystemBack(now: t0.add(const Duration(milliseconds: 1000))),
        MacBackDecision.navigateMacBack,
      );
      // After window expires, stays on Mac back.
      expect(
        guard.onSystemBack(now: t0.add(const Duration(milliseconds: 3500))),
        MacBackDecision.navigateMacBack,
      );
    });
  });

  group('Direct touch scroll preset', () {
    testWidgets(
        'single-finger tap pre-hovers on down, absorbs 12px thumb jitter, and emits pulsed click',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        controller.handlePointerDown(_down(1, const Offset(120, 200), 0));
        // Pre-hover fires immediately on finger down.
        expect(sink.cursorMovesTo, [const Offset(120, 200)]);

        // 12px finger-pad jitter must stay within kTouchSlop (16px) and still click.
        controller.handlePointerMove(_move(1, const Offset(132, 200), 25));
        controller.handlePointerUp(_up(1, const Offset(132, 200), 60));
        await tester.pump(const Duration(milliseconds: 50));

        expect(sink.trackpadScrolls, isEmpty);
        expect(sink.cursorMovesTo.last, const Offset(132, 200));
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.left), ('up', MouseButtons.left)],
        );
      } finally {
        controller.dispose();
      }
    });

    testWidgets(
        'single-finger swipe pans canvas smoothly without scrolling remote content',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        controller.handlePointerDown(_down(1, const Offset(200, 400), 0));
        controller.handlePointerMove(_move(1, const Offset(200, 380), 16));
        controller.handlePointerMove(_move(1, const Offset(220, 350), 32));
        controller.handlePointerUp(_up(1, const Offset(220, 350), 48));

        expect(sink.canvasPans, isNotEmpty);
        expect(sink.trackpadScrolls, isEmpty);
        expect(sink.mouseEvents, isEmpty);

        // Locked canvas ignores single-finger panning.
        sink.isCanvasLocked = true;
        sink.canvasPans.clear();
        controller.handlePointerDown(_down(2, const Offset(200, 400), 100));
        controller.handlePointerMove(_move(2, const Offset(230, 360), 120));
        controller.handlePointerUp(_up(2, const Offset(230, 360), 140));
        expect(sink.canvasPans, isEmpty);
      } finally {
        controller.dispose();
      }
    });

    testWidgets(
        'two-finger parallel swipe scrolls smoothly with inertia, stops on touch, and never pans or zooms',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        controller.handlePointerDown(_down(1, const Offset(160, 400), 0));
        controller.handlePointerDown(_down(2, const Offset(240, 400), 8));
        controller.handlePointerMove(_move(1, const Offset(160, 375), 24));
        controller.handlePointerMove(_move(2, const Offset(240, 375), 24));
        controller.handlePointerMove(_move(1, const Offset(160, 330), 40));
        controller.handlePointerMove(_move(2, const Offset(240, 330), 40));
        controller.handlePointerMove(_move(1, const Offset(160, 280), 56));
        controller.handlePointerMove(_move(2, const Offset(240, 280), 56));
        controller.handlePointerUp(_up(1, const Offset(160, 280), 60));
        controller.handlePointerUp(_up(2, const Offset(240, 280), 64));

        expect(sink.trackpadScrolls, isNotEmpty);
        expect(sink.trackpadScrolls.every((e) => e.$2 < 0), isTrue);
        expect(sink.canvasPans, isEmpty);
        expect(sink.canvasScales, isEmpty);
        expect(controller.isFlingActive, isTrue);

        final countBeforeFling = sink.trackpadScrolls.length;
        await tester.pump(const Duration(milliseconds: 80));
        expect(sink.trackpadScrolls.length, greaterThan(countBeforeFling));

        // Touching again halts fling immediately.
        controller.handlePointerDown(_down(3, const Offset(200, 300), 150));
        expect(controller.isFlingActive, isFalse);
        controller.handlePointerCancel(_cancel(3, const Offset(200, 300), 160));
      } finally {
        controller.dispose();
      }
    });

    testWidgets(
        'tap-and-drag holds left button and releases cleanly on cancel',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        // First quick tap
        controller.handlePointerDown(_down(1, const Offset(100, 100), 0));
        controller.handlePointerUp(_up(1, const Offset(100, 100), 40));
        await tester.pump(const Duration(milliseconds: 40));
        sink.mouseEvents.clear();

        // Second tap held & dragged within window
        controller.handlePointerDown(_down(2, const Offset(102, 101), 120));
        controller.handlePointerMove(_move(2, const Offset(130, 101), 150));
        await tester.pump();
        expect(controller.isLeftButtonHeld, isTrue);
        expect(sink.mouseEvents, [('down', MouseButtons.left)]);

        controller.handlePointerCancel(_cancel(2, const Offset(130, 101), 170));
        expect(controller.isLeftButtonHeld, isFalse);
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.left), ('up', MouseButtons.left)],
        );
      } finally {
        controller.dispose();
      }
    });

    testWidgets(
        'long press triggers right click on lift, left-button drag on move',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        // Long press -> slight 9px thumb shift on lift still triggers pulsed right click
        controller.handlePointerDown(_down(1, const Offset(150, 150), 0));
        await tester.pump(const Duration(milliseconds: 450));
        controller.handlePointerMove(_move(1, const Offset(159, 150), 455));
        controller.handlePointerUp(_up(1, const Offset(159, 150), 460));
        await tester.pump(const Duration(milliseconds: 40));
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.right), ('up', MouseButtons.right)],
        );

        sink.mouseEvents.clear();
        sink.cursorMovesTo.clear();
        sink.cursorDeltas.clear();

        // Long press -> move => immediate left-button drag/selection (no 1.0s dwell)
        controller.handlePointerDown(_down(2, const Offset(150, 150), 600));
        await tester.pump(const Duration(milliseconds: 450));
        controller.handlePointerMove(_move(2, const Offset(170, 150), 1060));
        await tester.pump();
        controller.handlePointerMove(_move(2, const Offset(190, 150), 1080));
        controller.handlePointerUp(_up(2, const Offset(190, 150), 1100));
        await tester.pump();

        expect(
          sink.mouseEvents,
          [('down', MouseButtons.left), ('up', MouseButtons.left)],
        );
        expect(sink.cursorDeltas, isEmpty);
        expect(
          sink.cursorMovesTo,
          containsAllInOrder(
            [const Offset(150, 150), const Offset(170, 150), const Offset(190, 150)],
          ),
        );
      } finally {
        controller.dispose();
      }
    });

    testWidgets(
        'two-finger pinch zooms canvas unlocked and sends Cmd +/- when locked',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        // Unlocked: pure zoom around initial midpoint without panning canvas.
        controller.handlePointerDown(_down(1, const Offset(100, 200), 0));
        controller.handlePointerDown(_down(2, const Offset(200, 200), 10));
        // Slight asymmetric spread (midpoint shifts by +5,+4) must still never pan.
        controller.handlePointerMove(_move(1, const Offset(75, 204), 30));
        controller.handlePointerMove(_move(2, const Offset(235, 204), 30));
        controller.handlePointerUp(_up(1, const Offset(75, 204), 60));
        controller.handlePointerUp(_up(2, const Offset(235, 204), 75));

        expect(sink.canvasScales, isNotEmpty);
        expect(sink.canvasPans, isEmpty);
        expect(sink.trackpadScrolls, isEmpty);
        // Scale anchor stays locked to initial midpoint (150, 200).
        expect(
          sink.canvasScaleFocals.every((pt) => pt == const Offset(150, 200)),
          isTrue,
        );
        expect(sink.combos, isEmpty);
        // Async finger lift must not emit a stray left tap.
        await tester.pump();
        expect(sink.mouseEvents, isEmpty);

        // Locked: translates pinch into remote Cmd + '+'
        sink.isCanvasLocked = true;
        sink.canvasScales.clear();
        controller.handlePointerDown(_down(3, const Offset(100, 200), 200));
        controller.handlePointerDown(_down(4, const Offset(200, 200), 210));
        controller.handlePointerMove(_move(3, const Offset(80, 200), 230));
        controller.handlePointerMove(_move(4, const Offset(220, 200), 230));
        controller.handlePointerUp(_up(3, const Offset(80, 200), 250));
        controller.handlePointerUp(_up(4, const Offset(220, 200), 260));

        expect(sink.canvasScales, isEmpty);
        expect(sink.combos, contains('Cmd+VK_PLUS'));
      } finally {
        controller.dispose();
      }
    });

    testWidgets('two-finger quick tap triggers right click', (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        controller.handlePointerDown(_down(1, const Offset(100, 200), 0));
        controller.handlePointerDown(_down(2, const Offset(160, 200), 15));
        controller.handlePointerUp(_up(1, const Offset(100, 200), 80));
        controller.handlePointerUp(_up(2, const Offset(160, 200), 90));
        await tester.pump(const Duration(milliseconds: 50));

        expect(
          sink.mouseEvents,
          [('down', MouseButtons.right), ('up', MouseButtons.right)],
        );
      } finally {
        controller.dispose();
      }
    });

    testWidgets(
        'two-finger right click survives staggered landing, finger-pad roll, staggered lift, bounce, and edge letterbox',
        (tester) async {
      final sink = _RecordingSink();
      var inRectMinX = 0.0;
      final edgeSink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        // 1. Staggered landing: finger 1 lands 40ms early and shifts 20px
        // (>16px kTouchSlop, <=32px stagger slop) before finger 2 lands.
        controller.handlePointerDown(_down(1, const Offset(100, 200), 0));
        controller.handlePointerMove(_move(1, const Offset(120, 200), 25));
        controller.handlePointerDown(_down(2, const Offset(180, 200), 40));
        controller.handlePointerUp(_up(1, const Offset(120, 200), 110));
        controller.handlePointerUp(_up(2, const Offset(180, 200), 130));
        await tester.pump(const Duration(milliseconds: 60));
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.right), ('up', MouseButtons.right)],
        );
        sink.mouseEvents.clear();

        // 2. Sustained single-finger pan (80px) before 2nd finger drops must
        // stay suppressed (no accidental right click).
        controller.handlePointerDown(_down(3, const Offset(100, 200), 200));
        controller.handlePointerMove(_move(3, const Offset(180, 200), 420));
        controller.handlePointerDown(_down(4, const Offset(220, 200), 440));
        controller.handlePointerUp(_up(3, const Offset(180, 200), 500));
        controller.handlePointerUp(_up(4, const Offset(220, 200), 510));
        await tester.pump(const Duration(milliseconds: 60));
        expect(sink.mouseEvents, isEmpty);

        // 3. Natural 18px same-direction finger-pad roll during a 2-finger tap
        // must stay undecided (<22px tap slop) and trigger right click, not scroll.
        controller.handlePointerDown(_down(5, const Offset(100, 200), 600));
        controller.handlePointerDown(_down(6, const Offset(160, 200), 615));
        controller.handlePointerMove(_move(5, const Offset(100, 218), 660));
        controller.handlePointerMove(_move(6, const Offset(160, 218), 665));
        controller.handlePointerUp(_up(5, const Offset(100, 218), 720));
        controller.handlePointerUp(_up(6, const Offset(160, 218), 735));
        await tester.pump(const Duration(milliseconds: 60));
        expect(sink.trackpadScrolls, isEmpty);
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.right), ('up', MouseButtons.right)],
        );
        sink.mouseEvents.clear();

        // 4. Staggered lift: 2nd finger lifts at 90ms overlap, 1st finger lifts
        // at 430ms with minor drift -> still triggers right click.
        controller.handlePointerDown(_down(7, const Offset(100, 200), 800));
        controller.handlePointerDown(_down(8, const Offset(160, 200), 810));
        controller.handlePointerUp(_up(8, const Offset(160, 200), 900));
        controller.handlePointerMove(_move(7, const Offset(106, 204), 1050));
        controller.handlePointerUp(_up(7, const Offset(106, 204), 1240));
        await tester.pump(const Duration(milliseconds: 60));
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.right), ('up', MouseButtons.right)],
        );
        sink.mouseEvents.clear();

        // 5. Post-lift drag guard: if remaining finger drags 50px after 2nd
        // finger lifts, suppress right click.
        controller.handlePointerDown(_down(9, const Offset(100, 200), 1400));
        controller.handlePointerDown(_down(10, const Offset(160, 200), 1410));
        controller.handlePointerUp(_up(10, const Offset(160, 200), 1480));
        controller.handlePointerMove(_move(9, const Offset(150, 200), 1560));
        controller.handlePointerUp(_up(9, const Offset(150, 200), 1600));
        await tester.pump(const Duration(milliseconds: 60));
        expect(sink.mouseEvents, isEmpty);

        // 6. Brief 2nd-finger bounce (2 -> 1 -> 2) preserves right click.
        controller.handlePointerDown(_down(11, const Offset(100, 200), 1800));
        controller.handlePointerDown(_down(12, const Offset(160, 200), 1815));
        controller.handlePointerUp(_up(12, const Offset(160, 200), 1845));
        controller.handlePointerDown(_down(13, const Offset(160, 200), 1865));
        controller.handlePointerUp(_up(11, const Offset(100, 200), 1920));
        controller.handlePointerUp(_up(13, const Offset(160, 200), 1930));
        await tester.pump(const Duration(milliseconds: 60));
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.right), ('up', MouseButtons.right)],
        );
      } finally {
        controller.dispose();
      }

      // 7. Edge letterbox fallback: finger 1 inside remote rect, finger 2 in
      // letterbox -> midpoint outside rect falls back cleanly to finger 1.
      edgeSink.inRemoteRectPredicate = (pos) => pos.dx >= inRectMinX;
      inRectMinX = 10.0;
      final edgeController = MacTouchGestureController(
        sink: edgeSink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        edgeController.handlePointerDown(_down(21, const Offset(20, 200), 0));
        edgeController.handlePointerDown(_down(22, const Offset(-30, 200), 15));
        edgeController.handlePointerUp(_up(21, const Offset(20, 200), 75));
        edgeController.handlePointerUp(_up(22, const Offset(-30, 200), 85));
        await tester.pump(const Duration(milliseconds: 60));
        expect(
          edgeSink.mouseEvents,
          [('down', MouseButtons.right), ('up', MouseButtons.right)],
        );
        expect(edgeSink.cursorMovesTo.last, const Offset(20, 200));
      } finally {
        edgeController.dispose();
      }

      // 8. Negative guards from review:
      // (a) Bounce after 120px post-lift drag must NOT fire right click.
      // (b) Bounce after 1.5s stationary 2-finger hold must NOT fire right click.
      // (c) Partial PointerCancel on finger 2 must NOT fire right click on finger 1 up.
      // (d) Two-finger tap while Virtual Left button is held must NOT fire right click or jump cursor.
      final guardSink = _RecordingSink();
      final bus = MacTouchFeedbackBus();
      final guardController = MacTouchGestureController(
        sink: guardSink,
        feedback: bus,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        // (a) Drag 120px after F2 lift, then F3 touches down and both lift.
        guardController.handlePointerDown(_down(31, const Offset(100, 200), 0));
        guardController.handlePointerDown(_down(32, const Offset(160, 200), 10));
        guardController.handlePointerUp(_up(32, const Offset(160, 200), 50));
        guardController.handlePointerMove(_move(31, const Offset(220, 200), 200));
        guardController.handlePointerDown(_down(33, const Offset(280, 200), 220));
        guardController.handlePointerUp(_up(31, const Offset(220, 200), 260));
        guardController.handlePointerUp(_up(33, const Offset(280, 200), 270));
        await tester.pump(const Duration(milliseconds: 60));
        expect(guardSink.mouseEvents, isEmpty);

        // (b) 1.5s stationary 2-finger hold + brief bounce lift/retouch.
        guardController.handlePointerDown(_down(41, const Offset(100, 200), 1000));
        guardController.handlePointerDown(_down(42, const Offset(160, 200), 1010));
        guardController.handlePointerUp(_up(42, const Offset(160, 200), 2500));
        guardController.handlePointerDown(_down(43, const Offset(160, 200), 2530));
        guardController.handlePointerUp(_up(41, const Offset(100, 200), 2570));
        guardController.handlePointerUp(_up(43, const Offset(160, 200), 2580));
        await tester.pump(const Duration(milliseconds: 60));
        expect(guardSink.mouseEvents, isEmpty);

        // (c) Partial PointerCancel on finger 2 -> lifting finger 1 emits nothing.
        guardController.handlePointerDown(_down(51, const Offset(100, 200), 3000));
        guardController.handlePointerDown(_down(52, const Offset(160, 200), 3015));
        guardController.handlePointerCancel(
          const PointerCancelEvent(
            pointer: 52,
            position: Offset(160, 200),
            timeStamp: Duration(milliseconds: 3040),
            kind: PointerDeviceKind.touch,
          ),
        );
        guardController.handlePointerUp(_up(51, const Offset(100, 200), 3080));
        await tester.pump(const Duration(milliseconds: 60));
        expect(guardSink.mouseEvents, isEmpty);

        // (d) Virtual Left held -> 2-finger tap emits zero right clicks and zero cursor jumps.
        bus.acquireLeftHold(MacLeftHolder.virtualLeft, guardSink);
        await tester.pump(const Duration(milliseconds: 10));
        guardSink.mouseEvents.clear();
        guardSink.cursorMovesTo.clear();
        guardController.handlePointerDown(_down(61, const Offset(100, 200), 4000));
        guardController.handlePointerDown(_down(62, const Offset(160, 200), 4020));
        guardController.handlePointerUp(_up(61, const Offset(100, 200), 4080));
        guardController.handlePointerUp(_up(62, const Offset(160, 200), 4090));
        await tester.pump(const Duration(milliseconds: 60));
        expect(guardSink.mouseEvents, isEmpty);
        expect(guardSink.cursorMovesTo, isEmpty);
        bus.forceReleaseLeftHold(MacLeftHolder.virtualLeft, guardSink);
      } finally {
        guardController.dispose();
        bus.dispose();
      }
    });

    testWidgets('three-finger gestures map Mac shortcuts and guard swipe-down',
        (tester) async {
      final sink = _RecordingSink();
      var config = const MacGestureConfig(
        preset: MacGesturePreset.directTouchScroll,
      );
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => config,
      );
      try {
        // Three-finger swipe right -> previous desktop (Ctrl+VK_LEFT)
        controller.handlePointerDown(_down(1, const Offset(100, 200), 0));
        controller.handlePointerDown(_down(2, const Offset(130, 200), 5));
        controller.handlePointerDown(_down(3, const Offset(160, 200), 10));
        controller.handlePointerMove(_move(1, const Offset(170, 200), 40));
        controller.handlePointerMove(_move(2, const Offset(200, 200), 40));
        controller.handlePointerMove(_move(3, const Offset(230, 200), 40));
        controller.handlePointerUp(_up(1, const Offset(170, 200), 60));
        controller.handlePointerUp(_up(2, const Offset(200, 200), 65));
        controller.handlePointerUp(_up(3, const Offset(230, 200), 70));
        expect(sink.combos, ['Ctrl+VK_LEFT']);

        // Three-finger swipe down is disabled by default (OEM screenshot guard)
        sink.combos.clear();
        controller.handlePointerDown(_down(4, const Offset(100, 200), 100));
        controller.handlePointerDown(_down(5, const Offset(130, 200), 105));
        controller.handlePointerDown(_down(6, const Offset(160, 200), 110));
        controller.handlePointerMove(_move(4, const Offset(100, 270), 140));
        controller.handlePointerMove(_move(5, const Offset(130, 270), 140));
        controller.handlePointerMove(_move(6, const Offset(160, 270), 140));
        controller.handlePointerUp(_up(4, const Offset(100, 270), 160));
        controller.handlePointerUp(_up(5, const Offset(130, 270), 165));
        controller.handlePointerUp(_up(6, const Offset(160, 270), 170));
        expect(sink.combos, isEmpty);

        // Explicitly enabling three-finger swipe down triggers App Exposé
        config = config.copyWith(enableThreeFingerSwipeDown: true);
        controller.handlePointerDown(_down(7, const Offset(100, 200), 200));
        controller.handlePointerDown(_down(8, const Offset(130, 200), 205));
        controller.handlePointerDown(_down(9, const Offset(160, 200), 210));
        controller.handlePointerMove(_move(7, const Offset(100, 270), 240));
        controller.handlePointerMove(_move(8, const Offset(130, 270), 240));
        controller.handlePointerMove(_move(9, const Offset(160, 270), 240));
        controller.handlePointerUp(_up(7, const Offset(100, 270), 260));
        controller.handlePointerUp(_up(8, const Offset(130, 270), 265));
        controller.handlePointerUp(_up(9, const Offset(160, 270), 270));
        expect(sink.combos, ['Ctrl+VK_DOWN']);
      } finally {
        controller.dispose();
      }
    });
  });

  group('Enhanced trackpad preset & capsule swipe classifier', () {
    test('nonlinear acceleration scales fast cursor swipes higher than slow',
        () {
      final slow = MacTouchGestureController.computeCursorGain(40, 1.0);
      final fast = MacTouchGestureController.computeCursorGain(1500, 1.0);
      expect(slow, lessThan(1.0));
      expect(fast, greaterThan(2.0));
    });

    testWidgets(
        'two-finger parallel drag scrolls smoothly in enhanced trackpad mode',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.enhancedTrackpad,
        ),
      );
      try {
        controller.handlePointerDown(_down(1, const Offset(120, 300), 0));
        controller.handlePointerDown(_down(2, const Offset(180, 300), 10));
        controller.handlePointerMove(_move(1, const Offset(120, 270), 30));
        controller.handlePointerMove(_move(2, const Offset(180, 270), 30));
        controller.handlePointerMove(_move(1, const Offset(120, 230), 50));
        controller.handlePointerMove(_move(2, const Offset(180, 230), 50));
        controller.handlePointerUp(_up(1, const Offset(120, 230), 70));
        controller.handlePointerUp(_up(2, const Offset(180, 230), 75));

        expect(sink.trackpadScrolls, isNotEmpty);
        expect(sink.canvasScales, isEmpty);
      } finally {
        controller.dispose();
      }
    });

    test('classifyCapsuleSwipe identifies all 4 directions and deadzone', () {
      expect(classifyCapsuleSwipe(const Offset(10, 10)),
          CapsuleSwipeDirection.none);
      expect(classifyCapsuleSwipe(const Offset(-45, 8)),
          CapsuleSwipeDirection.left);
      expect(classifyCapsuleSwipe(const Offset(45, -10)),
          CapsuleSwipeDirection.right);
      expect(classifyCapsuleSwipe(const Offset(5, -40)),
          CapsuleSwipeDirection.up);
      expect(classifyCapsuleSwipe(const Offset(-6, 40)),
          CapsuleSwipeDirection.down);
    });

    testWidgets(
        'expanding stack keeps zero-intrinsic-size CustomPaint canvas full-screen',
        (tester) async {
      const canvasKey = ValueKey('remote-canvas-container');
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 390,
              height: 500,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Container(
                    key: canvasKey,
                    child: Stack(
                      children: [
                        CustomPaint(painter: _NoopPainter()),
                      ],
                    ),
                  ),
                  const Positioned.fill(
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: SizedBox(width: 100, height: 32),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      expect(tester.getSize(find.byKey(canvasKey)), const Size(390, 500));
    });

    testWidgets(
        'cursorless touch emits ripples and unified long-press drag halo',
        (tester) async {
      final sink = _RecordingSink();
      final bus = MacTouchFeedbackBus.instance..resetAll();
      var config = const MacGestureConfig(
        preset: MacGesturePreset.directTouchScroll,
        cursorVisibility: MacCursorVisibilityMode.smartAuto,
        precisionAutoClickOnRelease: true,
      );
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => config,
        feedback: bus,
      );
      try {
        expect(config.shouldHideLegacyArrow, isTrue);

        // Single-finger tap emits leftTap ripple and keeps reticle hidden.
        controller.handlePointerDown(_down(1, const Offset(180, 300), 0));
        expect(bus.holdOrigin, const Offset(180, 300));
        controller.handlePointerUp(_up(1, const Offset(180, 300), 50));
        await tester.pump(const Duration(milliseconds: 40));
        expect(bus.ripples, hasLength(1));
        expect(bus.ripples.last.kind, MacTouchRippleKind.leftTap);
        expect(bus.reticleVisible, isFalse);

        // Long press -> move immediately enters direct drag halo with left button
        // held (no magnifier), and releases once on lift.
        sink.cursorMovesTo.clear();
        sink.mouseEvents.clear();
        controller.handlePointerDown(_down(2, const Offset(200, 300), 600));
        await tester.pump(const Duration(milliseconds: 450));
        expect(bus.holdArmed, isTrue);
        expect(bus.magnifier, isNull);

        controller.handlePointerMove(_move(2, const Offset(215, 300), 1070));
        expect(bus.holdOrigin, isNull);
        expect(bus.magnifier, isNull);
        expect(bus.reticleVisible, isFalse);
        expect(bus.dragPosition, const Offset(215, 300));
        await tester.pump();
        expect(
          sink.cursorMovesTo,
          containsAllInOrder([const Offset(200, 300), const Offset(215, 300)]),
        );
        expect(sink.mouseEvents, [('down', MouseButtons.left)]);

        controller.handlePointerUp(_up(2, const Offset(215, 300), 1100));
        await tester.pump(const Duration(milliseconds: 40));
        expect(bus.dragPosition, isNull);
        expect(bus.magnifier, isNull);
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.left), ('up', MouseButtons.left)],
        );

        // Cursor screen coordinate math matches CursorPaint mapping.
        expect(
          computeRemoteCursorScreenPos(
            cursorX: 100,
            cursorY: 50,
            canvasX: 10,
            canvasY: 20,
            canvasScale: 2.0,
            adjustY: 5,
          ),
          const Offset(210, 125),
        );
      } finally {
        controller.dispose();
        bus.resetAll();
      }
    });

    test(
        'computeKeyboardAvoidanceOffsetY preserves viewport when visible and shifts vertically only when covered',
        () {
      // 1. Cursor already inside visible band [28, 360 - 48 = 312]: untouched.
      expect(
        computeKeyboardAvoidanceOffsetY(
          currentCanvasY: 50,
          cursorY: 200,
          scale: 0.6,
          visibleHeight: 360,
          displayHeight: 900,
        ),
        50,
      );

      // 2. Cursor covered by soft keyboard (650 * 0.6 + 50 = 440 > 312):
      // lift cursor to 312 => desiredY = 312 - 390 = -78.
      expect(
        computeKeyboardAvoidanceOffsetY(
          currentCanvasY: 50,
          cursorY: 650,
          scale: 0.6,
          visibleHeight: 360,
          displayHeight: 900,
        ),
        closeTo(-78, 0.001),
      );

      // 3. Cursor at very bottom (890 * 0.6 = 534): clamped to visibleHeight - scaledDisplayHeight (-180)
      // so the bottom edge never leaves empty black space above the keyboard.
      expect(
        computeKeyboardAvoidanceOffsetY(
          currentCanvasY: 0,
          cursorY: 890,
          scale: 0.6,
          visibleHeight: 360,
          displayHeight: 900,
        ),
        closeTo(-180, 0.001),
      );

      // 4. Cursor tucked under top toolbar (20 * 0.6 - 50 = -38 < 28):
      // nudge down, clamped at 0 so top edge doesn't detach from top bar.
      expect(
        computeKeyboardAvoidanceOffsetY(
          currentCanvasY: -50,
          cursorY: 20,
          scale: 0.6,
          visibleHeight: 360,
          displayHeight: 900,
        ),
        closeTo(0, 0.001),
      );

      // 5. Unzoomed remote screen shorter than visibleHeight (900 * 0.27 = 243 <= 360):
      // centered at y=260 before keyboard -> bottom is 503 > 360. Even if cursor is near top,
      // lifts entire frame to 360 - 243 = 117 so the whole remote screen clears the keyboard bar.
      expect(
        computeKeyboardAvoidanceOffsetY(
          currentCanvasY: 260,
          cursorY: 100,
          scale: 0.27,
          visibleHeight: 360,
          displayHeight: 900,
        ),
        closeTo(117, 0.001),
      );

      // 6. Tight landscape viewport above keyboard shrinks margins gracefully.
      expect(
        computeKeyboardAvoidanceOffsetY(
          currentCanvasY: 0,
          cursorY: 100,
          scale: 0.5,
          visibleHeight: 100,
          displayHeight: 900,
        ),
        0,
      );
    });

    test('formatConnectionRoute maps direct/relay and protocols cleanly', () {
      expect(
        formatConnectionRoute(direct: null, streamType: ''),
        isNull,
      );
      expect(
        formatConnectionRoute(direct: true, streamType: 'IPv6'),
        (label: 'P2P (IPv6+UDP)', isDirect: true),
      );
      expect(
        formatConnectionRoute(direct: true, streamType: 'UDP'),
        (label: 'P2P (IPv4+UDP)', isDirect: true),
      );
      expect(
        formatConnectionRoute(direct: true, streamType: 'TCP'),
        (label: 'P2P (TCP)', isDirect: true),
      );
      expect(
        formatConnectionRoute(direct: false, streamType: 'Relay'),
        (label: 'Relay (TCP)', isDirect: false),
      );
      expect(
        formatConnectionRoute(direct: true, streamType: 'WebRTC'),
        (label: 'P2P (WebRTC)', isDirect: true),
      );
      expect(
        formatConnectionRoute(direct: true, streamType: ''),
        (label: 'P2P', isDirect: true),
      );
      expect(
        formatConnectionRoute(direct: false, streamType: ''),
        (label: 'Relay', isDirect: false),
      );
    });

    testWidgets(
        'MediaQuery.orientationOf stays portrait when soft keyboard shrinks Scaffold body height below width',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      Orientation? observedMediaOrientation;
      Orientation? observedLayoutOrientation;

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(390, 844),
              viewInsets: EdgeInsets.only(bottom: 480),
            ),
            child: Scaffold(
              body: SafeArea(
                child: Builder(
                  builder: (ctx) {
                    observedMediaOrientation = MediaQuery.orientationOf(ctx);
                    return OrientationBuilder(
                      builder: (_, layoutOrientation) {
                        observedLayoutOrientation = layoutOrientation;
                        return const SizedBox.expand();
                      },
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );

      // Layout-based OrientationBuilder falsely flips to landscape (390 > 364),
      // while MediaQuery.orientationOf stays portrait and avoids resetting zoom/pan.
      expect(observedLayoutOrientation, Orientation.landscape);
      expect(observedMediaOrientation, Orientation.portrait);
    });
  });

  group('Orientation-adaptive dock & landscape edge handle', () {
    test('shouldUsePortraitDock & nextForcedOrientationLock map orientations',
        () {
      expect(shouldUsePortraitDock(Orientation.portrait), isTrue);
      expect(shouldUsePortraitDock(Orientation.landscape), isFalse);
      expect(
        nextForcedOrientationLock(Orientation.portrait),
        MacOrientationLock.landscape,
      );
      expect(
        nextForcedOrientationLock(Orientation.landscape),
        MacOrientationLock.portrait,
      );
    });

    testWidgets(
        'MacPortraitBottomDock exposes unified 4-button order 所有窗口·显示器·键盘·操作 and swipe Space switch',
        (tester) async {
      final sink = _RecordingSink();
      var monitorsTapped = 0;
      var keyboardTapped = 0;
      var actionsTapped = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: MacPortraitBottomDock(
              sink: sink,
              isKeyboardOpen: false,
              onOpenMonitors: () => monitorsTapped++,
              onToggleKeyboard: () => keyboardTapped++,
              onOpenActions: () => actionsTapped++,
            ),
          ),
        ),
      );

      // Exit remote control, file transfer, and rotation live inside the action drawer;
      // main dock exposes the exact 4-button order: 所有窗口 · 显示器 · 键盘 · 操作.
      expect(find.text('退出远控'), findsNothing);
      expect(find.text('传文件'), findsNothing);
      expect(find.text('旋转'), findsNothing);
      final allWindowsBtn =
          find.byKey(const ValueKey('portrait-dock-all-windows-btn'));
      expect(allWindowsBtn, findsOneWidget);
      expect(find.text('所有窗口'), findsOneWidget);
      expect(find.text('显示器'), findsOneWidget);
      expect(find.text('键盘'), findsOneWidget);
      expect(find.text('操作'), findsOneWidget);

      await tester.tap(allWindowsBtn);
      await tester.pump();
      expect(sink.combos.last, 'Ctrl+VK_UP');

      await tester.tap(find.text('显示器'));
      await tester.pump();
      expect(monitorsTapped, 1);

      await tester.tap(find.text('键盘'));
      await tester.pump();
      expect(keyboardTapped, 1);

      await tester.tap(find.text('操作'));
      await tester.pump();
      expect(actionsTapped, 1);

      // Verify exact left-to-right button order: 所有窗口 · 显示器 · 键盘 · 操作.
      final winX = tester.getCenter(find.text('所有窗口')).dx;
      final monX = tester.getCenter(find.text('显示器')).dx;
      final kbX = tester.getCenter(find.text('键盘')).dx;
      final actX = tester.getCenter(find.text('操作')).dx;
      expect(winX, lessThan(monX));
      expect(monX, lessThan(kbX));
      expect(kbX, lessThan(actX));

      // Swipe right on the top gesture strip switches to the previous Space.
      final dockRect = tester.getRect(find.byType(MacPortraitBottomDock));
      final stripY = dockRect.top + 8;
      final gesture = await tester.startGesture(Offset(dockRect.center.dx - 50, stripY));
      await gesture.moveTo(Offset(dockRect.center.dx + 30, stripY));
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 50));
      expect(sink.combos.last, 'Ctrl+VK_LEFT');
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets(
        'MacLandscapeEdgeHandle stays persistently expanded as slim vertical side dock matching portrait 4-button order',
        (tester) async {
      tester.view.physicalSize = const Size(844, 390);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final sink = _RecordingSink();
      var kbCount = 0;
      var actionCount = 0;
      var monitorCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              fit: StackFit.expand,
              children: [
                MacLandscapeEdgeHandle(
                  sink: sink,
                  onToggleKeyboard: () => kbCount++,
                  onOpenActions: () => actionCount++,
                  onOpenMonitors: () => monitorCount++,
                ),
              ],
            ),
          ),
        ),
      );

      // Expanded persistently by default as a slim 52pt vertical side dock.
      final railFinder = find.byKey(const ValueKey('landscape-edge-quick-rail'));
      expect(railFinder, findsOneWidget);
      final railRect = tester.getRect(railFinder);
      expect(railRect.width, closeTo(52.0, 0.5));
      expect(railRect.height, greaterThan(railRect.width));
      expect(find.byKey(const ValueKey('landscape-edge-dismiss-scrim')),
          findsNothing);

      // Top-to-bottom order matches portrait bottom dock 1:1: 所有窗口 · 显示器 · 键盘 · 操作.
      expect(find.text('所有窗口'), findsOneWidget);
      expect(find.text('显示器'), findsOneWidget);
      expect(find.text('键盘'), findsOneWidget);
      expect(find.text('操作'), findsOneWidget);
      expect(find.text('传文件'), findsNothing);
      expect(find.text('旋转'), findsNothing);
      expect(tester.getCenter(find.text('所有窗口')).dy,
          lessThan(tester.getCenter(find.text('显示器')).dy));
      expect(tester.getCenter(find.text('显示器')).dy,
          lessThan(tester.getCenter(find.text('键盘')).dy));
      expect(tester.getCenter(find.text('键盘')).dy,
          lessThan(tester.getCenter(find.text('操作')).dy));

      // Tapping buttons triggers actions and keeps the persistent side dock open.
      await tester.tap(find.text('所有窗口'));
      await tester.pump();
      expect(sink.combos.last, 'Ctrl+VK_UP');
      expect(railFinder, findsOneWidget);

      await tester.tap(find.text('显示器'));
      await tester.pump();
      expect(monitorCount, 1);
      expect(railFinder, findsOneWidget);

      await tester.tap(find.text('键盘'));
      await tester.pump();
      expect(kbCount, 1);
      expect(railFinder, findsOneWidget);

      await tester.tap(find.text('操作'));
      await tester.pump();
      expect(actionCount, 1);
      expect(railFinder, findsOneWidget);

      // Tapping top handle collapses to slim 26x62 edge pill; tapping again re-expands.
      final handleFinder =
          find.byKey(const ValueKey('landscape-edge-handle-pill'));
      await tester.tap(handleFinder);
      await tester.pump();
      expect(railFinder, findsNothing);
      final pillRect = tester.getRect(handleFinder);
      expect(pillRect.width, closeTo(26.0, 0.5));
      expect(pillRect.height, closeTo(62.0, 0.5));

      await tester.tap(handleFinder);
      await tester.pump();
      expect(railFinder, findsOneWidget);

      // Advance past 3s idle dim timer cleanly before teardown.
      await tester.pump(const Duration(seconds: 4));
    });
  });

  group('Unified dual-tab Mac keyboard panel', () {
    test('MacVirtualKeyboardController handles one-shot vs sticky combo mode',
        () async {
      final sink = _RecordingSink();
      final ctrl = MacVirtualKeyboardController();

      // One-shot modifier: Cmd + C sends combo and auto-clears Cmd.
      ctrl.toggleCommand();
      await ctrl.dispatchKey(sink, 'VK_C');
      expect(sink.combos, ['Cmd+VK_C']);
      expect(ctrl.command, isFalse);

      // Sticky combo mode: Cmd + Shift persists across multiple keys.
      ctrl.toggleComboMode();
      ctrl.toggleCommand();
      ctrl.toggleShift();
      await ctrl.dispatchKey(sink, 'VK_Z');
      await ctrl.dispatchKey(sink, 'VK_P');
      expect(sink.combos, ['Cmd+VK_C', 'Shift+Cmd+VK_Z', 'Shift+Cmd+VK_P']);
      expect(ctrl.command, isTrue);
      expect(ctrl.shift, isTrue);

      // Disabling combo mode clears latched modifiers.
      ctrl.toggleComboMode();
      expect(ctrl.hasAnyModifier, isFalse);
    });

    testWidgets(
        'MacKeyboardPanel switches tabs, closes via X, and dispatches Page 1 & Page 2 Mac keys',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final sink = _RecordingSink();
      var activeTab = MacKeyboardTab.ime;
      var closeCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (ctx, setHostState) {
              return Scaffold(
                bottomNavigationBar: MacKeyboardPanel(
                  activeTab: activeTab,
                  sink: sink,
                  onSelectTab: (tab) => setHostState(() => activeTab = tab),
                  onClose: () => closeCount++,
                ),
              );
            },
          ),
        ),
      );

      // In IME tab, only the header bar shows (no PC key grid yet).
      expect(find.text('输入法'), findsOneWidget);
      expect(find.text('电脑键盘'), findsOneWidget);
      expect(find.text('组合键模式'), findsNothing);

      // Switch to PC keyboard tab.
      await tester.tap(find.text('电脑键盘'));
      await tester.pumpAndSettle();
      expect(find.text('组合键模式'), findsOneWidget);
      expect(find.text('⌘'), findsOneWidget);
      expect(find.text('Q'), findsOneWidget);

      // With 组合键模式 unchecked (default), tapping ⌘ sends standalone Meta
      // without latching, so tapping C afterwards sends plain VK_C.
      await tester.tap(find.text('⌘'));
      await tester.pump();
      await tester.tap(find.text('C'));
      await tester.pump();
      expect(sink.combos, ['Meta', 'VK_C']);

      // Checking 组合键模式 latches modifiers for combos until unchecked.
      await tester.tap(find.byKey(const ValueKey('mac-kb-combo-toggle')));
      await tester.pump();
      await tester.tap(find.text('⌘'));
      await tester.pump();
      await tester.tap(find.text('C'));
      await tester.pump();
      expect(sink.combos, ['Meta', 'VK_C', 'Cmd+VK_C']);

      // Unchecking 组合键模式 releases latched modifiers.
      await tester.tap(find.byKey(const ValueKey('mac-kb-combo-toggle')));
      await tester.pump();

      // Swipe left on PageView to Page 2 (Esc / F1-F12 / inverted-T arrows).
      await tester.drag(find.byType(PageView), const Offset(-320, 0));
      await tester.pumpAndSettle();
      expect(find.text('Esc'), findsOneWidget);
      expect(find.text('F11'), findsOneWidget);
      expect(find.text('▲'), findsOneWidget);

      await tester.tap(find.text('Esc'));
      await tester.pump();
      await tester.tap(find.text('▲'));
      await tester.pump();
      expect(sink.combos, ['Meta', 'VK_C', 'Cmd+VK_C', 'VK_ESCAPE', 'VK_UP']);

      // Close via header X button.
      await tester.tap(find.byKey(const ValueKey('mac-keyboard-close-btn')));
      await tester.pump();
      expect(closeCount, 1);
    });

    testWidgets(
        'PC keyboard modifier keys stay single-key in portrait and landscape unless combo mode is checked',
        (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      for (final viewport in const [Size(390, 844), Size(844, 390)]) {
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1.0;

        final sink = _RecordingSink();
        final ctrl = MacVirtualKeyboardController();

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: MacKeyboardPanel(
                  activeTab: MacKeyboardTab.pcKeyboard,
                  controller: ctrl,
                  sink: sink,
                  peerPlatform: kPeerPlatformMacOS,
                  onSelectTab: (_) {},
                  onClose: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(ctrl.comboMode, isFalse);
        await tester.tap(find.text('Control'));
        await tester.tap(find.text('Shift'));
        await tester.tap(find.text('Option'));
        await tester.tap(find.text('⌘'));
        await tester.tap(find.text('A'));
        await tester.pump();

        expect(ctrl.hasAnyModifier, isFalse);
        expect(
          sink.combos,
          ['VK_CONTROL', 'VK_SHIFT', 'VK_MENU', 'Meta', 'VK_A'],
        );

        // Checking combo mode enables latching across modifiers.
        sink.combos.clear();
        await tester.tap(find.byKey(const ValueKey('mac-kb-combo-toggle')));
        await tester.pump();
        expect(ctrl.comboMode, isTrue);

        await tester.tap(find.text('Shift'));
        await tester.tap(find.text('⌘'));
        await tester.pump();
        expect(sink.combos, isEmpty);
        expect(ctrl.shift, isTrue);
        expect(ctrl.command, isTrue);

        await tester.tap(find.text('A'));
        await tester.pump();
        expect(sink.combos, ['Shift+Cmd+VK_A']);
        expect(ctrl.shift, isTrue);
        expect(ctrl.command, isTrue);

        // Unchecking combo mode releases all latched modifiers.
        await tester.tap(find.byKey(const ValueKey('mac-kb-combo-toggle')));
        await tester.pump();
        expect(ctrl.comboMode, isFalse);
        expect(ctrl.hasAnyModifier, isFalse);

        await tester.pumpWidget(const SizedBox.shrink());
        ctrl.dispose();
      }
    });

    testWidgets(
        'MacKeyboardPanel inside Scaffold body rises directly above soft keyboard inset',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final sink = _RecordingSink();
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(390, 844),
              viewInsets: EdgeInsets.only(bottom: 340),
            ),
            child: Scaffold(
              body: Column(
                children: [
                  const Expanded(child: SizedBox.expand()),
                  MacKeyboardPanel(
                    activeTab: MacKeyboardTab.ime,
                    sink: sink,
                    onSelectTab: (_) {},
                    onClose: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      final panelRect = tester.getRect(find.byType(MacKeyboardPanel));
      // Panel bottom must align flush with the top edge of the 340px IME (844 - 340 = 504).
      expect(panelRect.bottom, closeTo(504, 0.5));
      expect(panelRect.height, closeTo(36.0, 0.5));
      expect(MacKeyboardPanel.kHeaderHeight, 36.0);
      expect(MacKeyboardPanel.headerHeightFor(Orientation.portrait), 36.0);
      expect(MacKeyboardPanel.headerHeightFor(Orientation.landscape), 32.0);
      expect(find.byIcon(Icons.keyboard_hide_rounded), findsOneWidget);
      expect(find.byIcon(Icons.close_rounded), findsNothing);
      final tabText = tester.widget<Text>(find.text('输入法'));
      expect(tabText.style?.fontSize, 14.0);
      final closeRect =
          tester.getRect(find.byKey(const ValueKey('mac-keyboard-close-btn')));
      expect(closeRect.height, closeTo(36.0, 0.5));
      expect(closeRect.width, closeTo(40.0, 0.5));
    });

    for (final landscape in [false, true]) {
      testWidgets(
          'PC keyboard keeps the home inset inside the Scaffold body '
          'in ${landscape ? "landscape" : "portrait"}', (tester) async {
        final size = landscape ? const Size(844, 390) : const Size(390, 844);
        final bottom = landscape ? 21.0 : 34.0;
        final side = landscape ? 59.0 : 0.0;
        final padding = EdgeInsets.fromLTRB(side, 0, side, bottom);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var tab = MacKeyboardTab.ime;
        final sink = _RecordingSink();
        await tester.pumpWidget(MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(
                size: size, padding: padding, viewPadding: padding),
            child: StatefulBuilder(builder: (context, setState) {
              final inset = MacKeyboardPanel.bottomSafeInsetOf(context);
              return Scaffold(
                bottomNavigationBar: const Offstage(),
                body: Column(children: [
                  const Expanded(child: SizedBox.expand()),
                  MacKeyboardPanel(
                    activeTab: tab,
                    bottomSafeInset: inset,
                    sink: sink,
                    onSelectTab: (value) => setState(() => tab = value),
                    onClose: () {},
                  ),
                ]),
              );
            }),
          ),
        ));

        final panel = find.byType(MacKeyboardPanel);
        expect(MediaQuery.viewPaddingOf(tester.element(panel)).bottom, 0);
        final headerHeight = landscape ? 32.0 : 36.0;
        expect(tester.getSize(panel), Size(size.width, headerHeight));
        final close = tester
            .getRect(find.byKey(const ValueKey('mac-keyboard-close-btn')));
        expect(close.size, Size(40, headerHeight));
        expect(close.right, lessThanOrEqualTo(size.width - side));

        await tester.tap(find.text('电脑键盘'));
        await tester.pumpAndSettle();
        final rect = tester.getRect(panel);
        if (landscape) {
          final expectedHeight = MacKeyboardPanel.estimatedPcKeyboardHeight(
            Orientation.landscape,
            bottomSafeInset: bottom,
            viewportHeight: size.height,
          );
          final expectedBottomPad =
              MacKeyboardPanel.landscapeBottomPaddingFor(bottom);
          expect(rect.height, closeTo(expectedHeight, 0.5));
          expect(rect.bottom, closeTo(size.height, 0.5));
          final cardRect = tester.getRect(
            find.byKey(const ValueKey('mac-kb-landscape-floating-card')),
          );
          expect(cardRect.width,
              lessThanOrEqualTo(MacKeyboardPanel.kLandscapePcMaxWidth));
          expect(cardRect.left, greaterThanOrEqualTo(side));
          expect(cardRect.right, lessThanOrEqualTo(size.width - side));
          expect(tester.getBottomRight(find.byType(PageView)).dy,
              lessThanOrEqualTo(size.height - expectedBottomPad + 0.5));
        } else {
          expect(rect.bottomRight, Offset(size.width, size.height));
          expect(rect.width, size.width);
          expect(rect.height - headerHeight - 278, bottom);
          expect(tester.getBottomRight(find.byType(PageView)).dy,
              lessThanOrEqualTo(size.height - bottom));
          expect(
              MacKeyboardPanel.estimatedPcKeyboardHeight(
                MediaQuery.orientationOf(tester.element(panel)),
                bottomSafeInset: bottom,
              ),
              rect.height);
        }
      });
    }

    testWidgets(
        'MacKeyboardPanel in PC tab stays anchored to screen bottom while IME inset is still dismissing',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final sink = _RecordingSink();
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(390, 844),
              // Residual IME inset during dismissal animation.
              viewInsets: EdgeInsets.only(bottom: 340),
            ),
            child: Scaffold(
              resizeToAvoidBottomInset: false,
              body: Column(
                children: [
                  const Expanded(child: SizedBox.expand()),
                  MacKeyboardPanel(
                    activeTab: MacKeyboardTab.pcKeyboard,
                    sink: sink,
                    onSelectTab: (_) {},
                    onClose: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      final panelRect = tester.getRect(find.byType(MacKeyboardPanel));
      expect(panelRect.bottom, closeTo(844, 0.5));
      expect(
        panelRect.height,
        closeTo(
          MacKeyboardPanel.estimatedPcKeyboardHeight(Orientation.portrait),
          1.0,
        ),
      );
    });
  });

  group('Mobile keyboard canvas viewport', () {
    setUp(() {
      final wasMobile = common.isMobile;
      common.isMobile = true;
      addTearDown(() => common.isMobile = wasMobile);
    });

    for (final tab in MacKeyboardTab.values) {
      testWidgets(
          'widening the open ${tab.name} viewport reveals the left edge',
          (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(350, 800);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final session = _CanvasSession(900);
        final canvas = session.canvasModel;
        var panelOpen = false;
        Future<void> layout() => tester.pumpWidget(MaterialApp(
              home: Scaffold(
                body: Column(children: [
                  Expanded(
                    child: buildMobileCanvasViewport(
                      canvas: canvas,
                      isKeyboardPanelOpen: () => panelOpen,
                      builder: (_) => const SizedBox.expand(),
                    ),
                  ),
                  if (panelOpen)
                    MacKeyboardPanel(
                      activeTab: tab,
                      sink: _RecordingSink(),
                      onSelectTab: (_) {},
                      onClose: () {},
                    ),
                ]),
              ),
            ));
        await layout();
        canvas.panClamped(const Offset(-40, 0));
        canvas.saveMobileOffsetBeforeSoftKeyboard();
        canvas.isMobileCanvasChanged = false;
        panelOpen = true;
        await layout();
        expect(canvas.x, -40);

        tester.view.physicalSize = const Size(410, 800);
        await tester.pump();
        expect(canvas.x, 0);
        expect(canvas.isMobileCanvasChanged, isFalse);
      });
    }

    testWidgets('PC focus waits for its layout even when the frame is late',
        (tester) async {
      final session = _CanvasSession(900);
      final canvas = session.canvasModel;
      session.cursorModel.moveLocal(0, 600);
      canvas.updateMobileViewportSize(const Size(390, 730));
      canvas.focusAfterPcKeyboardLayout(
        isPcKeyboardOpen: () => true,
        estimatedPanelHeight: 230,
      );
      await tester.pumpWidget(
        Center(
            child: SizedBox(
          width: 390,
          height: 500,
          child: LayoutBuilder(builder: (_, constraints) {
            canvas.updateMobileViewportSize(constraints.biggest);
            return const SizedBox.expand();
          }),
        )),
        duration: const Duration(milliseconds: 60),
      );
      await tester.pump(Duration.zero);
      expect(canvas.y, -148);
    });

    testWidgets('IME to PC preserves a pan inside the smaller PC viewport',
        (tester) async {
      final session = _CanvasSession(600);
      final canvas = session.canvasModel;
      canvas.updateMobileViewportSize(const Size(390, 550));
      canvas.setMobileBottomOverscroll(88);
      canvas.panClamped(const Offset(0, -130));
      canvas.setMobileBottomOverscroll(0, clampNow: false);
      canvas.focusAfterPcKeyboardLayout(
        isPcKeyboardOpen: () => true,
        estimatedPanelHeight: 90,
      );
      canvas.updateMobileViewportSize(const Size(390, 460));
      await tester.pump();
      await tester.pump(Duration.zero);
      expect(canvas.y, -130);
    });

    testWidgets(
        'queued IME focus preserves a manual lift for the candidate row',
        (tester) async {
      final session = _CanvasSession(380);
      final canvas = session.canvasModel;
      canvas.updateMobileViewportSize(const Size(390, 420));
      canvas.setMobileBottomOverscroll(88);
      canvas.mobileFocusCanvasCursor(
        delay: const Duration(milliseconds: 35),
        skipIfUserChanged: true,
      );
      canvas.panClamped(const Offset(0, -48));
      await tester.pump(const Duration(milliseconds: 40));
      expect(canvas.y, -48);
    });

    testWidgets(
        'mobileFocusCanvasCursor subtracts landscape overlay height without double-subtracting viewInsets',
        (tester) async {
      final session = _CanvasSession(390);
      final canvas = session.canvasModel;
      // Full-height landscape viewport (overlay mode: LayoutBuilder sees full 390pt).
      canvas.updateMobileViewportSize(const Size(844, 390));
      session.cursorModel.moveLocal(200, 320);
      canvas.mobileFocusCanvasCursor(
        extraBottomInset: 32,
        overlayBottomHeight: 222,
        ignoreSystemBottomInset: true,
        delay: Duration.zero,
      );
      await tester.pump(Duration.zero);
      // visibleHeight = 390 - 222 = 168; cursor at y=320 must lift cleanly above y=168.
      expect(canvas.y, lessThan(-150));

      // Fallback path (empty _liveViewportSize) with active 190pt IME viewInset must
      // NOT double-subtract viewInsets.bottom (otherwise visibleHeight would collapse to 0).
      final fallbackSession = _CanvasSession(
        390,
        buildCanvas: (s) => _FixedInsetCanvasModel(
          WeakReference(s),
          fullSize: const Size(844, 390),
          insetBottom: 190,
        ),
      );
      final fallbackCanvas = fallbackSession.canvasModel;
      expect(fallbackCanvas.getSize(ignoreBottomInset: false).height, 200.0);
      expect(fallbackCanvas.getSize(ignoreBottomInset: true).height, 390.0);
      fallbackSession.cursorModel.moveLocal(200, 320);
      fallbackCanvas.mobileFocusCanvasCursor(
        extraBottomInset: 32,
        overlayBottomHeight: 222,
        ignoreSystemBottomInset: false,
        delay: Duration.zero,
      );
      await tester.pump(Duration.zero);
      expect(fallbackCanvas.y, closeTo(-200.0, 0.5));

      // Bottom-most row cursor (y=388 on 390pt display) lifts 28pt clear above
      // the 160pt floating keyboard instead of clamping flush at 0px (-160).
      final bottomRowSession = _CanvasSession(390);
      final bottomRowCanvas = bottomRowSession.canvasModel;
      bottomRowCanvas.updateMobileViewportSize(const Size(844, 390));
      bottomRowSession.cursorModel.moveLocal(200, 388);
      bottomRowCanvas.mobileFocusCanvasCursor(
        extraBottomInset: 160,
        overlayBottomHeight: 160,
        ignoreSystemBottomInset: true,
        delay: Duration.zero,
      );
      await tester.pump(Duration.zero);
      // visibleHeight=230, lowerBound=230-390-28=-188 -> bottom edge at y=202 (28pt above keyboard top 230).
      expect(bottomRowCanvas.y, closeTo(-188.0, 0.5));
    });

    testWidgets('cursor focus repairs the left edge and clears the legacy toolbar',
        (tester) async {
      final session = _CanvasSession(900);
      final canvas = session.canvasModel;
      canvas.updateMobileViewportSize(const Size(350, 300));
      canvas.panClamped(const Offset(-40, 0));
      canvas.updateMobileViewportSize(const Size(410, 300));
      session.cursorModel.moveLocal(0, 240);
      session.cursorModel.keyHelpToolsVisibilityChanged(
        const Rect.fromLTWH(0, 0, 390, 96),
        true,
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(canvas.x, 0);
      expect(canvas.getAdjustY() + canvas.y + session.cursorModel.y, 252);
    });
  });

  group('Cross-platform desktop adaptation (Windows & Linux)', () {
    test('MacShortcutDispatcher adapts desktop shortcuts for Windows and Linux',
        () async {
      final winSink = _RecordingSink();
      final win = MacShortcutDispatcher(
        winSink,
        peerPlatform: kPeerPlatformWindows,
      );
      await win.missionControl();
      await win.showDesktop();
      await win.switchSpaceLeft();
      await win.switchSpaceRight();
      await win.navigateBack();
      await win.copy();
      await win.spotlight();
      expect(winSink.combos, [
        'Cmd+VK_TAB',
        'Cmd+VK_D',
        'Ctrl+Cmd+VK_LEFT',
        'Ctrl+Cmd+VK_RIGHT',
        'Alt+VK_LEFT',
        'Ctrl+VK_C',
        'Cmd+VK_S',
      ]);

      final linuxSink = _RecordingSink();
      final linux = MacShortcutDispatcher(
        linuxSink,
        peerPlatform: kPeerPlatformLinux,
      );
      await linux.missionControl();
      await linux.showDesktop();
      await linux.switchSpaceLeft();
      await linux.navigateForward();
      await linux.paste();
      await linux.zoomIn();
      expect(linuxSink.combos, [
        'Meta',
        'Ctrl+Alt+VK_D',
        'Ctrl+Alt+VK_LEFT',
        'Alt+VK_RIGHT',
        'Ctrl+VK_V',
        'Ctrl+VK_PLUS',
      ]);
    });

    testWidgets(
        'scroll scaling adapts to Windows high-precision units and Linux notch accumulation',
        (tester) async {
      // Windows: ~3.2x pixel delta via two-finger parallel scroll.
      final winSink = _RecordingSink();
      final winCtrl = MacTouchGestureController(
        sink: winSink,
        configProvider: () => const MacGestureConfig(),
        peerPlatformProvider: () => kPeerPlatformWindows,
      );
      try {
        winCtrl.handlePointerDown(_down(1, const Offset(100, 300), 0));
        winCtrl.handlePointerDown(_down(2, const Offset(180, 300), 10));
        winCtrl.handlePointerMove(_move(1, const Offset(100, 260), 400));
        winCtrl.handlePointerMove(_move(2, const Offset(180, 260), 400));
        winCtrl.handlePointerUp(_up(1, const Offset(100, 260), 420));
        winCtrl.handlePointerUp(_up(2, const Offset(180, 260), 430));
        final totalWinY =
            winSink.trackpadScrolls.fold<int>(0, (sum, e) => sum + e.$2);
        // -40px * 3.2 = -128
        expect(totalWinY, -128);
      } finally {
        winCtrl.dispose();
      }

      // Linux: 1 notch per ~22px (no runaway 40-notch jump on a 44px drag).
      final linuxSink = _RecordingSink();
      final linuxCtrl = MacTouchGestureController(
        sink: linuxSink,
        configProvider: () => const MacGestureConfig(),
        peerPlatformProvider: () => kPeerPlatformLinux,
      );
      try {
        linuxCtrl.handlePointerDown(_down(3, const Offset(100, 300), 500));
        linuxCtrl.handlePointerDown(_down(4, const Offset(180, 300), 510));
        linuxCtrl.handlePointerMove(_move(3, const Offset(100, 256), 900));
        linuxCtrl.handlePointerMove(_move(4, const Offset(180, 256), 900));
        linuxCtrl.handlePointerUp(_up(3, const Offset(100, 256), 920));
        linuxCtrl.handlePointerUp(_up(4, const Offset(180, 256), 930));
        final totalLinuxY =
            linuxSink.trackpadScrolls.fold<int>(0, (sum, e) => sum + e.$2);
        // -44px / 22 = -2 notches
        expect(totalLinuxY, -2);
      } finally {
        linuxCtrl.dispose();
      }
    });

    test(
        'clampCanvasPanOffset locks unzoomed axes and clamps zoomed panning within bounds',
        () {
      // Unzoomed portrait (390x244 inside 390x760): both X and Y stay locked.
      expect(
        clampCanvasPanOffset(
          currentOffset: const Offset(0, 258),
          delta: const Offset(-40, -60),
          viewportSize: const Size(390, 760),
          scaledDisplaySize: const Size(390, 244),
        ),
        const Offset(0, 258),
      );

      // Zoomed horizontally & vertically (780x900 inside 390x760): clamps to [-390, 0] x [-140, 0].
      expect(
        clampCanvasPanOffset(
          currentOffset: const Offset(-350, -100),
          delta: const Offset(-80, -80),
          viewportSize: const Size(390, 760),
          scaledDisplaySize: const Size(780, 900),
        ),
        const Offset(-390, -140),
      );

      // After zooming back out to fit inside viewport, clampCanvasAfterScale recenters cleanly.
      expect(
        clampCanvasAfterScale(
          currentOffset: const Offset(-120, -40),
          viewportSize: const Size(390, 760),
          scaledDisplaySize: const Size(390, 244),
        ),
        const Offset(0, 258),
      );
    });

    test('widening a panned viewport brings a fitting frame back on screen',
        () {
      const display = Size(390, 600);
      final offset = clampCanvasPanOffset(
        currentOffset: Offset.zero,
        delta: const Offset(-40, 0),
        viewportSize: const Size(350, 600),
        scaledDisplaySize: display,
      );
      expect(offset.dx, -40);
      expect(
          clampMobileCanvasOffset(
            currentOffset: offset,
            viewportSize: const Size(410, 600),
            scaledDisplaySize: display,
          ).dx,
          0);
    });

    test(
        'mobileKeyboardBottomOverscroll and IME bottomOverscroll unlock bounded pan and snap back cleanly',
        () {
      // Overscroll is strictly 0 when keyboard is closed or in PC keyboard mode.
      expect(
        mobileKeyboardBottomOverscroll(
          isKeyboardPanelOpen: false,
          isImeTab: true,
          isLandscape: false,
        ),
        0.0,
      );
      expect(
        mobileKeyboardBottomOverscroll(
          isKeyboardPanelOpen: true,
          isImeTab: false,
          isLandscape: false,
        ),
        0.0,
      );
      expect(
        mobileKeyboardBottomOverscroll(
          isKeyboardPanelOpen: true,
          isImeTab: true,
          isLandscape: false,
        ),
        88.0,
      );
      expect(
        mobileKeyboardBottomOverscroll(
          isKeyboardPanelOpen: true,
          isImeTab: true,
          isLandscape: true,
        ),
        72.0,
      );
      expect(
        mobileKeyboardBottomOverscroll(
          isKeyboardPanelOpen: true,
          isImeTab: false,
          isLandscape: true,
          landscapeOverlayHeight: 160.0,
        ),
        160.0 + kMobileLandscapeKeyboardBottomClearance,
      );
      expect(
        mobileKeyboardBottomOverscroll(
          isKeyboardPanelOpen: true,
          isImeTab: true,
          isLandscape: true,
          landscapeOverlayHeight: 222.0,
        ),
        294.0,
      );

      // Zoomed portrait IME: allows up to 88px extra upward pull beyond normal -180 bound.
      expect(
        clampCanvasPanOffset(
          currentOffset: const Offset(-100, -180),
          delta: const Offset(0, -120),
          viewportSize: const Size(390, 420),
          scaledDisplaySize: const Size(780, 600),
          bottomOverscroll: 88.0,
        ),
        const Offset(-100, -268),
      );

      // Zoomed landscape IME: allows up to 72px extra upward pull.
      expect(
        clampCanvasPanOffset(
          currentOffset: const Offset(0, -250),
          delta: const Offset(0, -100),
          viewportSize: const Size(750, 140),
          scaledDisplaySize: const Size(620, 390),
          bottomOverscroll: 72.0,
        ),
        const Offset(0, -322),
      );

      // Unzoomed near-fit frame unlocks vertical panning into overscroll band [-48, 40].
      expect(
        clampCanvasPanOffset(
          currentOffset: const Offset(0, 40),
          delta: const Offset(0, -120),
          viewportSize: const Size(390, 420),
          scaledDisplaySize: const Size(390, 380),
          bottomOverscroll: 88.0,
        ),
        const Offset(0, -48),
      );

      // Unzoomed small portrait frame unlocks smooth upward lift without jumping.
      expect(
        clampCanvasPanOffset(
          currentOffset: const Offset(0, 216),
          delta: const Offset(0, -60),
          viewportSize: const Size(390, 460),
          scaledDisplaySize: const Size(390, 244),
          bottomOverscroll: 88.0,
        ),
        const Offset(0, 156),
      );

      // Switching IME -> PC keyboard or closing keyboard snaps overscroll cleanly back to 0 void.
      expect(
        clampMobileCanvasOffset(
          currentOffset: const Offset(-100, -268),
          viewportSize: const Size(390, 420),
          scaledDisplaySize: const Size(780, 600),
          bottomOverscroll: 0.0,
        ),
        const Offset(-100, -180),
      );
      expect(
        clampMobileCanvasOffset(
          currentOffset: const Offset(0, -48),
          viewportSize: const Size(390, 420),
          scaledDisplaySize: const Size(390, 380),
          bottomOverscroll: 0.0,
        ),
        const Offset(0, 0),
      );
      expect(
        clampMobileCanvasOffset(
          currentOffset: const Offset(0, -48),
          viewportSize: const Size(390, 760),
          scaledDisplaySize: const Size(390, 244),
          bottomOverscroll: 0.0,
          recenterUnzoomed: true,
        ),
        const Offset(0, 258),
      );
    });

    testWidgets(
        'MacKeyboardPanel renders OS-specific modifier key labels for Windows and Linux',
        (tester) async {
      final sink = _RecordingSink();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MacKeyboardPanel(
              activeTab: MacKeyboardTab.pcKeyboard,
              sink: sink,
              peerPlatform: kPeerPlatformWindows,
              onSelectTab: (_) {},
              onClose: () {},
            ),
          ),
        ),
      );
      expect(find.text('Ctrl'), findsOneWidget);
      expect(find.text('Alt'), findsOneWidget);
      expect(find.text('Win'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MacKeyboardPanel(
              activeTab: MacKeyboardTab.pcKeyboard,
              sink: sink,
              peerPlatform: kPeerPlatformLinux,
              onSelectTab: (_) {},
              onClose: () {},
            ),
          ),
        ),
      );
      expect(find.text('Ctrl'), findsOneWidget);
      expect(find.text('Alt'), findsOneWidget);
      expect(find.text('Super'), findsOneWidget);
    });
  });

  group('Strict two-finger intent separation & dual direct-touch modes', () {
    test(
        'classifyTwoFingerIntent rejects one-finger head start and slight spread during parallel drag',
        () {
      // 1. One-finger head start (finger 2 hasn't moved yet): stay undecided instead of false pinch.
      expect(
        classifyTwoFingerIntent(
          d1: const Offset(0, -18),
          d2: Offset.zero,
          initialSpan: 100,
          currentSpan: 112,
          totalFocalDist: 9,
        ),
        TwoFingerIntent.undecided,
      );

      // 2. Parallel drag with natural 14px finger spread: lock cleanly to parallelDrag (never pinch).
      expect(
        classifyTwoFingerIntent(
          d1: const Offset(-7, -30),
          d2: const Offset(7, -30),
          initialSpan: 100,
          currentSpan: 114,
          totalFocalDist: 30,
        ),
        TwoFingerIntent.parallelDrag,
      );

      // 3. Regular diverging pinch: lock cleanly to pinch.
      expect(
        classifyTwoFingerIntent(
          d1: const Offset(-16, -4),
          d2: const Offset(16, 4),
          initialSpan: 100,
          currentSpan: 133,
          totalFocalDist: 2,
        ),
        TwoFingerIntent.pinch,
      );

      // 4. Anchored-finger wide spread (one finger still, other pulls 36px away): lock to pinch.
      expect(
        classifyTwoFingerIntent(
          d1: Offset.zero,
          d2: const Offset(36, 0),
          initialSpan: 100,
          currentSpan: 136,
          totalFocalDist: 18,
        ),
        TwoFingerIntent.pinch,
      );

      // 5. Same-direction horizontal swipe with speed difference must never false-pinch.
      expect(
        classifyTwoFingerIntent(
          d1: const Offset(8, 0),
          d2: const Offset(34, 0),
          initialSpan: 80,
          currentSpan: 106,
          totalFocalDist: 21,
        ),
        TwoFingerIntent.parallelDrag,
      );

      // 6. One-finger-lead same-direction swipe (slower finger also moving +X) stays undecided, not pinch.
      expect(
        classifyTwoFingerIntent(
          d1: const Offset(3, 0),
          d2: const Offset(35, 0),
          initialSpan: 80,
          currentSpan: 112,
          totalFocalDist: 19,
        ),
        TwoFingerIntent.undecided,
      );
    });

    testWidgets(
        'two-finger differential horizontal swipe and 120Hz vertical scroll lock scroll axis without false zoom',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
        ),
      );
      try {
        // Horizontal two-finger swipe with speed difference & slight Y drift.
        controller.handlePointerDown(_down(1, const Offset(100, 300), 0));
        controller.handlePointerDown(_down(2, const Offset(180, 300), 8));
        controller.handlePointerMove(_move(1, const Offset(108, 303), 24));
        controller.handlePointerMove(_move(2, const Offset(214, 304), 24));
        controller.handlePointerMove(_move(1, const Offset(130, 308), 40));
        controller.handlePointerMove(_move(2, const Offset(240, 310), 40));
        controller.handlePointerUp(_up(1, const Offset(130, 308), 48));
        controller.handlePointerUp(_up(2, const Offset(240, 310), 52));
        await tester.pump(const Duration(milliseconds: 64));

        expect(sink.canvasScales, isEmpty);
        expect(sink.trackpadScrolls, isNotEmpty);
        expect(sink.trackpadScrolls.every((e) => e.$1 > 0 && e.$2 == 0), isTrue);
        controller.stopFling();

        // 120Hz micro-delta vertical scroll with diagonal jitter stays locked to Y.
        sink.trackpadScrolls.clear();
        sink.canvasScales.clear();
        controller.handlePointerDown(_down(3, const Offset(150, 400), 200));
        controller.handlePointerDown(_down(4, const Offset(230, 400), 208));
        var x1 = 150.0;
        var x2 = 230.0;
        var y = 400.0;
        for (var i = 1; i <= 25; i++) {
          x1 += 0.4;
          x2 += 0.4;
          y -= 1.2;
          controller.handlePointerMove(_move(3, Offset(x1, y), 208 + i * 8));
          controller.handlePointerMove(_move(4, Offset(x2, y), 208 + i * 8));
        }
        controller.handlePointerUp(_up(3, Offset(x1, y), 420));
        controller.handlePointerUp(_up(4, Offset(x2, y), 424));
        await tester.pump(const Duration(milliseconds: 64));

        expect(sink.canvasScales, isEmpty);
        expect(sink.trackpadScrolls, isNotEmpty);
        expect(sink.trackpadScrolls.every((e) => e.$1 == 0 && e.$2 < 0), isTrue);
      } finally {
        controller.dispose();
      }
    });

    testWidgets(
        'singleFingerScrollTwoFingerPan mode separates 1F scroll, 2F pure pan, and 2F pure zoom',
        (tester) async {
      final sink = _RecordingSink();
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => const MacGestureConfig(
          preset: MacGesturePreset.directTouchScroll,
          directTouchLayout:
              DirectTouchScrollLayout.singleFingerScrollTwoFingerPan,
        ),
      );
      try {
        // 1-finger swipe scrolls remote content with inertia and never pans canvas.
        controller.handlePointerDown(_down(1, const Offset(200, 400), 0));
        controller.handlePointerMove(_move(1, const Offset(200, 360), 16));
        controller.handlePointerMove(_move(1, const Offset(200, 300), 32));
        controller.handlePointerUp(_up(1, const Offset(200, 300), 40));
        expect(sink.trackpadScrolls, isNotEmpty);
        expect(sink.canvasPans, isEmpty);
        expect(controller.isFlingActive, isTrue);
        controller.stopFling();

        // 2-finger parallel swipe (with slight natural 10px spread) pans canvas ONLY (zero zoom, zero scroll).
        sink.trackpadScrolls.clear();
        sink.canvasPans.clear();
        sink.canvasScales.clear();
        controller.handlePointerDown(_down(2, const Offset(150, 300), 100));
        controller.handlePointerDown(_down(3, const Offset(250, 300), 108));
        controller.handlePointerMove(_move(2, const Offset(145, 270), 124));
        controller.handlePointerMove(_move(3, const Offset(255, 270), 124));
        controller.handlePointerMove(_move(2, const Offset(144, 230), 140));
        controller.handlePointerMove(_move(3, const Offset(256, 230), 140));
        controller.handlePointerUp(_up(2, const Offset(144, 230), 156));
        controller.handlePointerUp(_up(3, const Offset(256, 230), 162));
        expect(sink.canvasPans, isNotEmpty);
        expect(sink.canvasScales, isEmpty);
        expect(sink.trackpadScrolls, isEmpty);

        // 2-finger pinch zooms in place ONLY (zero pan, zero scroll).
        sink.canvasPans.clear();
        sink.canvasScales.clear();
        controller.handlePointerDown(_down(4, const Offset(120, 300), 200));
        controller.handlePointerDown(_down(5, const Offset(220, 300), 208));
        controller.handlePointerMove(_move(4, const Offset(95, 300), 224));
        controller.handlePointerMove(_move(5, const Offset(245, 300), 224));
        controller.handlePointerUp(_up(4, const Offset(95, 300), 240));
        controller.handlePointerUp(_up(5, const Offset(245, 300), 246));
        expect(sink.canvasScales, isNotEmpty);
        expect(sink.canvasPans, isEmpty);
        expect(sink.trackpadScrolls, isEmpty);
      } finally {
        controller.dispose();
      }
    });

    testWidgets(
        'action drawer shows two-tier touch scroll layout selector and 4 single-row submenu entries',
        (tester) async {
      tester.view.physicalSize = const Size(400, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final sink = _RecordingSink();
      final store = MacGestureConfigStore.instance;
      await store.update(const MacGestureConfig(
        preset: MacGesturePreset.directTouchScroll,
        directTouchLayout:
            DirectTouchScrollLayout.singleFingerPanTwoFingerScroll,
      ));

      var lockNowCalls = 0;
      final viewOnlyValues = <bool>[];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => TextButton(
                onPressed: () => showMacActionDrawer(
                  context: ctx,
                  sink: sink,
                  sessionState: const MacActionDrawerSessionState(
                    peerPlatform: kPeerPlatformMacOS,
                    peerVersion: '1.5.3',
                    isMuted: true,
                  ),
                  onToggleMute: () {},
                  onToggleLandscapeHandleSide: () {},
                  onLockNow: () => lockNowCalls++,
                  onSetViewOnly: (v) => viewOnlyValues.add(v),
                  configStore: store,
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      // Disconnect & rotate are on the outer dock, so they are omitted from the drawer;
      // audio card starts in muted state ("已静音") and all 4 Level-2 menu entries show.
      expect(find.text('退出远控'), findsNothing);
      expect(find.text('旋转屏幕'), findsNothing);
      expect(find.text('已静音'), findsOneWidget);
      expect(
          find.byKey(const ValueKey('drawer-touch-control-zone')), findsOneWidget);
      expect(find.text('触控板与鼠标操控'), findsOneWidget);
      expect(find.byKey(const ValueKey('drawer-entry-display')), findsOneWidget);
      expect(find.byKey(const ValueKey('drawer-entry-security')), findsOneWidget);
      expect(
          find.byKey(const ValueKey('drawer-entry-shortcuts')), findsOneWidget);
      expect(find.byKey(const ValueKey('drawer-entry-more')), findsOneWidget);

      // Portrait drawer height is strictly capped at <= 50% of screen height (860 * 0.50 = 430).
      final rootShellRect =
          tester.getRect(find.byKey(const ValueKey('mac-action-drawer-shell')));
      expect(rootShellRect.height, lessThanOrEqualTo(430.5));

      // All 4 category cards are laid out as a 2x2 grid fully visible without scrolling.
      final dispRect =
          tester.getRect(find.byKey(const ValueKey('drawer-entry-display')));
      final secRect =
          tester.getRect(find.byKey(const ValueKey('drawer-entry-security')));
      final shortRect =
          tester.getRect(find.byKey(const ValueKey('drawer-entry-shortcuts')));
      final moreRect =
          tester.getRect(find.byKey(const ValueKey('drawer-entry-more')));
      expect(dispRect.top, closeTo(secRect.top, 1.0));
      expect(dispRect.right, lessThan(secRect.left));
      expect(shortRect.top, greaterThan(dispRect.bottom));
      expect(shortRect.top, closeTo(moreRect.top, 1.0));
      expect(moreRect.bottom, lessThanOrEqualTo(rootShellRect.bottom));

      // All promoted touch/mouse controls and the 2x2 category grid fit cleanly
      // inside the 50% portrait cap without requiring scrolling on single-monitor peers.
      expect(find.byKey(const ValueKey('drawer-scroll-more-hint')), findsNothing);
      expect(
        find.byKey(const ValueKey('switch-virtual-mouse-buttons')),
        findsOneWidget,
      );

      // In direct touch mode, second-tier sub-row is directly visible inside the
      // elevated 触控板与鼠标操控 card.
      final directTouchRow =
          find.byKey(const ValueKey('direct-touch-layout-row'));
      expect(directTouchRow, findsOneWidget);
      await tester.ensureVisible(directTouchRow);
      await tester.pumpAndSettle();
      expect(find.text('单指移屏 · 双指滚动'), findsOneWidget);
      expect(find.text('单指滚动 · 双指移屏'), findsOneWidget);

      // Tap second sub-mode and verify config updates.
      await tester.tap(find.text('单指滚动 · 双指移屏'));
      await tester.pump();
      expect(
        store.config.directTouchLayout,
        DirectTouchScrollLayout.singleFingerScrollTwoFingerPan,
      );

      // Switching to enhanced trackpad hides the direct-touch sub-row.
      final trackpadTab = find.text('增强妙控板');
      await tester.ensureVisible(trackpadTab);
      await tester.pumpAndSettle();
      await tester.tap(trackpadTab);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('direct-touch-layout-row')), findsNothing);

      // Navigate into "安全" Level-2 subpage and verify streamlined KapiDesk
      // controls (one-tap lock + view-only; legacy auto-unlock/auto-lock/OS-password removed)
      // while remaining strictly within the 50% portrait height cap.
      final securityEntry = find.byKey(const ValueKey('drawer-entry-security'));
      await tester.ensureVisible(securityEntry);
      await tester.pumpAndSettle();
      await tester.tap(securityEntry);
      await tester.pumpAndSettle();
      expect(
        tester
            .getRect(find.byKey(const ValueKey('mac-action-drawer-shell')))
            .height,
        lessThanOrEqualTo(430.5),
      );
      expect(find.byKey(const ValueKey('btn-lock-now')), findsOneWidget);
      expect(find.byKey(const ValueKey('switch-view-only')), findsOneWidget);
      expect(find.byKey(const ValueKey('switch-auto-unlock')), findsNothing);
      expect(find.byKey(const ValueKey('switch-auto-lock')), findsNothing);
      expect(find.byKey(const ValueKey('row-os-password')), findsNothing);
      expect(find.byKey(const ValueKey('btn-unlock-now')), findsNothing);
      expect(find.text('远程开始，自动解锁'), findsNothing);
      expect(find.text('远程结束，自动锁屏'), findsNothing);

      // Toggling view-only updates local state cleanly.
      await tester.tap(find.byKey(const ValueKey('switch-view-only')));
      await tester.pump();
      expect(viewOnlyValues, [true]);

      // Dragging slightly or triggering a route rebuild must NOT reset the
      // drawer back to Level-1 root or wipe local toggle state.
      await tester.drag(
        find.byKey(const ValueKey('drawer-page-security')),
        const Offset(0, -24),
      );
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(400, 840);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('drawer-page-security')), findsOneWidget);
      expect(find.byKey(const ValueKey('drawer-page-root')), findsNothing);

      // Returning to Level-1 shows the concise root cards without explanatory subtitles,
      // and re-entering Security preserves the toggled View Only state.
      await tester.tap(find.byKey(const ValueKey('drawer-back-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('drawer-page-root')), findsOneWidget);
      expect(find.byKey(const ValueKey('drawer-entry-security')), findsOneWidget);

      // Re-entering Security preserves View Only and tapping "立即锁屏" triggers lock callback & closes drawer.
      await tester.tap(find.byKey(const ValueKey('drawer-entry-security')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Switch>(find.byKey(const ValueKey('switch-view-only'))).value,
        isTrue,
      );
      await tester.tap(find.byKey(const ValueKey('btn-lock-now')));
      await tester.pumpAndSettle();
      expect(lockNowCalls, 1);

      // Reset store to defaults so other tests are unaffected.
      await store.update(const MacGestureConfig());
    });

    testWidgets(
        'showMacActionDrawer opens right-side half-screen drawer in landscape and hides scroll hint at bottom',
        (tester) async {
      tester.view.physicalSize = const Size(844, 390);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final sink = _RecordingSink();
      final store = MacGestureConfigStore.instance;
      await store.update(const MacGestureConfig());

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showMacActionDrawer(
                  context: ctx,
                  sink: sink,
                  sessionState: const MacActionDrawerSessionState(
                    peerPlatform: kPeerPlatformMacOS,
                    peerVersion: '1.5.3',
                  ),
                  onToggleMute: () {},
                  onToggleLandscapeHandleSide: () {},
                  onOpenDisplayOptions: () {},
                  onOpenMoreActions: () {},
                  configStore: store,
                ),
                child: const Text('OpenLandscape'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OpenLandscape'));
      await tester.pumpAndSettle();

      // Right-aligned half-screen drawer: width <= 50% (422), >= 280, full height 390.
      final shellRect =
          tester.getRect(find.byKey(const ValueKey('mac-action-drawer-shell')));
      expect(shellRect.right, closeTo(844.0, 0.5));
      expect(shellRect.height, closeTo(390.0, 0.5));
      expect(shellRect.width, greaterThanOrEqualTo(280.0));
      expect(shellRect.width, lessThanOrEqualTo(844.0 * 0.50 + 0.5));
      expect(find.byKey(const ValueKey('drawer-close-btn')), findsOneWidget);

      // Root overflows 390pt height, so scroll-more hint shows; scrolling to bottom hides it.
      expect(find.byKey(const ValueKey('drawer-scroll-more-hint')), findsOneWidget);
      final virtualMouseSwitch =
          find.byKey(const ValueKey('switch-virtual-mouse-buttons'));
      await tester.ensureVisible(virtualMouseSwitch);
      await tester.pumpAndSettle();
      // Scroll all the way to bottom to confirm hint disappears when remaining <= 8.
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, -300),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('drawer-scroll-more-hint')), findsNothing);

      // Subpage navigation shows back button and keeps landscape side-drawer width.
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, 300),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('drawer-entry-display')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('drawer-page-display')), findsOneWidget);
      expect(find.byKey(const ValueKey('drawer-back-btn')), findsOneWidget);

      // Close button dismisses the landscape drawer cleanly.
      await tester.tap(find.byKey(const ValueKey('drawer-close-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('mac-action-drawer-shell')), findsNothing);
    });

    testWidgets(
        'showMacActionDrawer in portrait shrink-wraps non-overflowing subpages and hides scroll hint',
        (tester) async {
      // Tall portrait viewport (50% = 600pt) where short subpage fits without overflow.
      tester.view.physicalSize = const Size(400, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final sink = _RecordingSink();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showMacActionDrawer(
                  context: ctx,
                  sink: sink,
                  initialPage: MacActionDrawerPage.security,
                  sessionState: const MacActionDrawerSessionState(
                    peerPlatform: kPeerPlatformMacOS,
                    peerVersion: '1.5.3',
                  ),
                  onToggleMute: () {},
                  onToggleLandscapeHandleSide: () {},
                  onOpenDisplayOptions: () {},
                  onOpenMoreActions: () {},
                ),
                child: const Text('OpenShort'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OpenShort'));
      await tester.pumpAndSettle();

      final shellRect =
          tester.getRect(find.byKey(const ValueKey('mac-action-drawer-shell')));
      expect(shellRect.height, lessThan(600.0));
      expect(find.byKey(const ValueKey('drawer-scroll-more-hint')), findsNothing);
    });

    Future<void> openDrawer(WidgetTester tester, Size size) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      showMacActionDrawer(
        context: tester.element(find.byType(Scaffold)),
        sink: _RecordingSink(),
        sessionState: const MacActionDrawerSessionState(
          peerVersion: '1.5.3',
          monitors: MacActionDrawerMonitorSnapshot(
            displays: [
              MacActionDrawerDisplayItem(
                  index: 0,
                  width: 3024,
                  height: 1964,
                  scale: 2,
                  originalWidth: 3024,
                  originalHeight: 1964),
              MacActionDrawerDisplayItem(index: 1, width: 1920, height: 1080),
            ],
            resolutions: [
              RemoteResolutionPair(1512, 982),
              RemoteResolutionPair(3024, 1964)
            ],
          ),
        ),
        onToggleMute: () {},
        onToggleLandscapeHandleSide: () {},
        onOpenDisplayOptions: () {},
        onOpenMoreActions: () {},
      );
      await tester.pumpAndSettle();
    }

    Future<void> tapDrawerControl(WidgetTester tester, String key) async {
      final control = find.byKey(ValueKey(key));
      await tester.ensureVisible(control);
      await tester.pumpAndSettle();
      await tester.tap(control);
      await tester.pumpAndSettle();
    }

    testWidgets(
        'portrait grabber follows a slow drag and dismisses after a pause',
        (tester) async {
      await openDrawer(tester, const Size(390, 800));
      final shell = find.byKey(const ValueKey('mac-action-drawer-shell'));
      final rect = tester.getRect(shell);
      expect(rect.height, 400);
      final grabber = rect.topCenter + const Offset(0, 10);
      final cancelled = await tester.startGesture(grabber);
      await cancelled.moveBy(const Offset(0, 150));
      await tester.pump();
      await cancelled.cancel();
      await tester.pumpAndSettle();
      expect(tester.getRect(shell), rect);

      final drag = await tester.startGesture(grabber);
      for (var step = 1; step <= 5; step++) {
        await drag.moveBy(const Offset(0, 50),
            timeStamp: Duration(milliseconds: step * 250));
        await tester.pump(const Duration(milliseconds: 250));
      }
      expect(tester.getTopLeft(shell).dy, rect.top + 250);
      await tester.pump(const Duration(milliseconds: 500));
      await drag.up(timeStamp: const Duration(milliseconds: 1750));
      await tester.pumpAndSettle();
      expect(shell, findsNothing);
    });

    testWidgets('flinging the portrait Security title dismisses the drawer',
        (tester) async {
      await openDrawer(tester, const Size(390, 800));
      await tapDrawerControl(tester, 'drawer-entry-security');
      await tester.fling(find.text('安全'), const Offset(0, 60), 600);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('mac-action-drawer-shell')), findsNothing);
    });

    for (final size in [const Size(844, 390), const Size(390, 844)]) {
      testWidgets('open Security keeps its edits across rotation from $size',
          (tester) async {
        await openDrawer(tester, size);
        await tapDrawerControl(tester, 'drawer-entry-security');
        await tapDrawerControl(tester, 'switch-view-only');

        tester.view.physicalSize = Size(size.height, size.width);
        await tester.pumpAndSettle();
        final shell = tester
            .getRect(find.byKey(const ValueKey('mac-action-drawer-shell')));
        if (size.width > size.height) {
          expect(shell.bottomRight, const Offset(390, 844));
          expect(shell.width, 390);
          expect(shell.height, lessThanOrEqualTo(422));
        } else {
          expect(shell.bottomRight, const Offset(844, 390));
          expect(shell.height, 390);
          expect(shell.width, inInclusiveRange(280, 422));
        }
        expect(
            find.byKey(const ValueKey('drawer-page-security')), findsOneWidget);
        expect(
            tester
                .widget<Switch>(find.byKey(const ValueKey('switch-view-only')))
                .value,
            isTrue);
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('mac-action-drawer-shell')),
            findsNothing);
      });
    }

    for (final size in [const Size(568, 320), const Size(320, 568)]) {
      testWidgets('all action drawer pages fit the narrow $size viewport',
          (tester) async {
        await openDrawer(tester, size);
        expect(tester.takeException(), isNull, reason: 'root');
        for (final page in [
          'security',
          'display',
          'shortcuts',
          'more'
        ]) {
          await tapDrawerControl(tester, 'drawer-entry-$page');
          expect(find.byKey(ValueKey('drawer-page-$page')), findsOneWidget);
          if (page == 'security') {
            expect(find.byKey(const ValueKey('btn-lock-now')), findsOneWidget);
          }
          expect(tester.takeException(), isNull, reason: page);
          await tapDrawerControl(tester, 'drawer-back-btn');
        }
      });
    }

    test('security helper detects safe OSLogin peers and formats summaries',
        () {
      expect(isSafeOsLoginPeer(kPeerPlatformMacOS, '1.5.3'), isTrue);
      expect(isSafeOsLoginPeer(kPeerPlatformWindows, '1.5.1'), isTrue);
      expect(isSafeOsLoginPeer(kPeerPlatformMacOS, '1.5.0'), isFalse);
      expect(isSafeOsLoginPeer(kPeerPlatformLinux, '1.5.3'), isFalse);
      expect(
        formatSecurityDrawerSummary(isPrivacyOn: false, isViewOnly: false),
        '锁屏 · 仅观看',
      );
      expect(
        formatSecurityDrawerSummary(isPrivacyOn: true, isViewOnly: false),
        '防窥保护中',
      );
      expect(
        formatSecurityDrawerSummary(isPrivacyOn: false, isViewOnly: true),
        '仅观看中',
      );
      expect(
        formatSecurityDrawerSummary(isPrivacyOn: true, isViewOnly: true),
        '防窥中 · 仅观看',
      );
    });

    test('default-mute helpers initialize once and migrate existing peers once',
        () {
      expect(
        shouldInitializeDefaultMute(initFlag: '', currentUserDefault: ''),
        isTrue,
      );
      expect(
        shouldInitializeDefaultMute(initFlag: 'Y', currentUserDefault: ''),
        isFalse,
      );
      expect(
        shouldInitializeDefaultMute(initFlag: '', currentUserDefault: 'N'),
        isFalse,
      );

      expect(
        shouldMigratePeerToDefaultMute(
          peerId: '123456',
          migratedPeersCsv: '',
          currentUserDefault: 'Y',
          currentlyMuted: false,
        ),
        isTrue,
      );
      expect(
        shouldMigratePeerToDefaultMute(
          peerId: '123456',
          migratedPeersCsv: '',
          currentUserDefault: 'Y',
          currentlyMuted: true,
        ),
        isFalse,
      );
      final updated = addMigratedAudioPeerId('', '123456');
      expect(
        shouldMigratePeerToDefaultMute(
          peerId: '123456',
          migratedPeersCsv: updated,
          currentUserDefault: 'Y',
          currentlyMuted: false,
        ),
        isFalse,
      );
      expect(
        shouldMigratePeerToDefaultMute(
          peerId: '789012',
          migratedPeersCsv: updated,
          currentUserDefault: '',
          currentlyMuted: false,
        ),
        isFalse,
      );
    });

    test('resolveRemoteImageFilterQuality uses crisp none at 1:1 physical Retina',
        () {
      // iPhone 3x Retina original 1:1 physical mode (scale = 1/3, dpr = 3.0)
      expect(
        resolveRemoteImageFilterQuality(
          scale: 1.0 / 3.0,
          devicePixelRatio: 3.0,
          isMobilePlatform: true,
        ),
        FilterQuality.none,
      );
      // Scaled mobile rendering uses bilinear (low) to avoid per-frame mipmap rebuilds
      expect(
        resolveRemoteImageFilterQuality(
          scale: 0.6,
          devicePixelRatio: 3.0,
          isMobilePlatform: true,
        ),
        FilterQuality.low,
      );
      // Desktop 1:1 stays crisp none; web stays high
      expect(
        resolveRemoteImageFilterQuality(
          scale: 1.0,
          devicePixelRatio: 1.0,
          isMobilePlatform: false,
        ),
        FilterQuality.none,
      );
      expect(
        resolveRemoteImageFilterQuality(
          scale: 0.5,
          devicePixelRatio: 2.0,
          isWebPlatform: true,
        ),
        FilterQuality.high,
      );
    });

    test('MacPerFrameInputCoalescer merges high-rate moves & scrolls losslessly',
        () {
      final emittedMoves = <(Offset, bool)>[];
      final emittedScrolls = <(int, int)>[];
      VoidCallback? pendingFlush;

      final coalescer = MacPerFrameInputCoalescer(
        onEmitDeltaMove: (d, touch) => emittedMoves.add((d, touch)),
        onEmitTrackpadScroll: (dx, dy) => emittedScrolls.add((dx, dy)),
        scheduleFlush: (cb) => pendingFlush = cb,
      );

      for (var i = 0; i < 10; i++) {
        coalescer.enqueueDeltaMove(const Offset(2.0, -1.5), isTouchMode: false);
        coalescer.enqueueTrackpadScroll(1, -3);
      }

      // Nothing emitted until frame flush; only 1 callback scheduled.
      expect(emittedMoves, isEmpty);
      expect(emittedScrolls, isEmpty);
      expect(pendingFlush, isNotNull);

      pendingFlush!();

      expect(emittedMoves, [(const Offset(20.0, -15.0), false)]);
      expect(emittedScrolls, [(10, -30)]);
      expect(coalescer.rawEventCount, 20);
      expect(coalescer.sentEventCount, 2);
    });
  });

  group('Monitor switcher & macOS Retina resolution picker', () {
    const mbp14Modes = [
      RemoteResolutionPair(3024, 1964),
      RemoteResolutionPair(2704, 1756),
      RemoteResolutionPair(2560, 1600),
      RemoteResolutionPair(1920, 1200),
      RemoteResolutionPair(1800, 1169),
      RemoteResolutionPair(1512, 982),
      RemoteResolutionPair(1352, 878),
      RemoteResolutionPair(1280, 800),
      RemoteResolutionPair(960, 600),
    ];

    test('resolveEffectiveDisplayResolution maps macOS Retina 2x to logical mode',
        () {
      final retina = resolveEffectiveDisplayResolution(
        width: 3024,
        height: 1964,
        scale: 2.0,
        peerPlatform: kPeerPlatformMacOS,
        supportedResolutions: mbp14Modes,
      );
      expect(retina.width, 1512);
      expect(retina.height, 982);
      expect(retina.isHiDpi, isTrue);
      expect(retina.key, '1512x982');

      final physical1x = resolveEffectiveDisplayResolution(
        width: 3024,
        height: 1964,
        scale: 1.0,
        peerPlatform: kPeerPlatformMacOS,
        supportedResolutions: mbp14Modes,
      );
      expect(physical1x.width, 3024);
      expect(physical1x.height, 1964);
      expect(physical1x.isHiDpi, isFalse);

      final win = resolveEffectiveDisplayResolution(
        width: 2560,
        height: 1440,
        scale: 1.0,
        peerPlatform: kPeerPlatformWindows,
      );
      expect(win.width, 2560);
      expect(win.height, 1440);
      expect(win.isHiDpi, isFalse);
    });

    test('classifyResolutionOptions separates macOS HiDPI vs 1x physical modes',
        () {
      final current = resolveEffectiveDisplayResolution(
        width: 3024,
        height: 1964,
        scale: 2.0,
        peerPlatform: kPeerPlatformMacOS,
        supportedResolutions: mbp14Modes,
      );
      final opts = classifyResolutionOptions(
        resolutions: mbp14Modes,
        peerPlatform: kPeerPlatformMacOS,
        current: current,
        originalWidth: 1512,
        originalHeight: 982,
      );

      final byKey = {for (final o in opts) o.key: o};
      expect(byKey['1512x982']!.isCurrent, isTrue);
      expect(byKey['1512x982']!.isOriginal, isTrue);
      expect(byKey['1512x982']!.isHiDpi, isTrue);
      expect(byKey['1800x1169']!.isHiDpi, isTrue);
      expect(byKey['1280x800']!.isHiDpi, isTrue);

      // 3024x1964 is the 1x physical counterpart and must NOT be selected.
      expect(byKey['3024x1964']!.isCurrent, isFalse);
      expect(byKey['3024x1964']!.isPhysical1x, isTrue);
      expect(byKey['2560x1600']!.isPhysical1x, isTrue);
      expect(byKey['1920x1200']!.isPhysical1x, isTrue);

      // Windows modes stay unsplit.
      final winOpts = classifyResolutionOptions(
        resolutions: const [
          RemoteResolutionPair(2560, 1440),
          RemoteResolutionPair(1920, 1080),
          RemoteResolutionPair(1280, 720),
        ],
        peerPlatform: kPeerPlatformWindows,
        current: const EffectiveDisplayResolution(
          width: 1920,
          height: 1080,
          physicalWidth: 1920,
          physicalHeight: 1080,
          scale: 1.0,
          isHiDpi: false,
        ),
      );
      expect(winOpts.every((o) => !o.isHiDpi && !o.isPhysical1x), isTrue);
      expect(winOpts.singleWhere((o) => o.isCurrent).key, '1920x1080');

      // Non-HiDPI 1x macOS external monitor (e.g. 2560x1440 @ 1x with 1280x720)
      // must NOT be falsely split or labeled Retina HiDPI.
      final mac1xOpts = classifyResolutionOptions(
        resolutions: const [
          RemoteResolutionPair(2560, 1440),
          RemoteResolutionPair(1920, 1080),
          RemoteResolutionPair(1280, 720),
        ],
        peerPlatform: kPeerPlatformMacOS,
        current: const EffectiveDisplayResolution(
          width: 2560,
          height: 1440,
          physicalWidth: 2560,
          physicalHeight: 1440,
          scale: 1.0,
          isHiDpi: false,
        ),
        originalWidth: 2560,
        originalHeight: 1440,
      );
      expect(mac1xOpts.every((o) => !o.isHiDpi && !o.isPhysical1x), isTrue);
      expect(mac1xOpts.singleWhere((o) => o.isCurrent).key, '2560x1440');
    });

    testWidgets(
        'MacLandscapeEdgeHandle exposes 显示器 button with MultiDisplayIcon replacing 窗口',
        (tester) async {
      final sink = _RecordingSink();
      var monitorsCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              fit: StackFit.expand,
              children: [
                MacLandscapeEdgeHandle(
                  sink: sink,
                  onToggleKeyboard: () {},
                  onOpenActions: () {},
                  onOpenMonitors: () => monitorsCount++,
                  onToggleRotation: () {},
                ),
              ],
            ),
          ),
        ),
      );

      // Persistent side dock immediately exposes 显示器 without needing an expand tap.
      expect(find.text('显示器'), findsOneWidget);
      expect(find.byType(MultiDisplayIcon), findsOneWidget);
      expect(find.text('窗口'), findsNothing);

      await tester.tap(find.text('显示器'));
      await tester.pump();
      expect(monitorsCount, 1);

      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets(
        'showMacActionDrawer exposes shallow multi-monitor switcher and Retina resolution picker',
        (tester) async {
      final sink = _RecordingSink();
      int? switchedTo;
      (int, int, int)? changedRes;

      const snapshot = MacActionDrawerMonitorSnapshot(
        displays: [
          MacActionDrawerDisplayItem(
            index: 0,
            width: 3024,
            height: 1964,
            scale: 2.0,
            originalWidth: 1512,
            originalHeight: 982,
          ),
          MacActionDrawerDisplayItem(
            index: 1,
            width: 2560,
            height: 1440,
            scale: 1.0,
            originalWidth: 2560,
            originalHeight: 1440,
          ),
        ],
        currentDisplay: 0,
        resolutions: mbp14Modes,
        canSwitchDisplay: true,
        canChangeResolution: true,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showMacActionDrawer(
                  context: ctx,
                  sink: sink,
                  sessionState: const MacActionDrawerSessionState(
                    peerPlatform: kPeerPlatformMacOS,
                    peerVersion: '1.5.3',
                    monitors: snapshot,
                  ),
                  onToggleMute: () {},
                  onToggleLandscapeHandleSide: () {},
                  onOpenDisplayOptions: () {},
                  onOpenMoreActions: () {},
                  onSwitchDisplay: (i) => switchedTo = i,
                  onChangeResolution: (d, w, h) => changedRes = (d, w, h),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      // Root top row removes useless 锁画布/复位视野, keeps 显示桌面, and keeps Level-1 multi-display switcher.
      expect(find.text('锁画布'), findsNothing);
      expect(find.text('复位视野'), findsNothing);
      expect(find.text('显示桌面'), findsOneWidget);
      expect(find.byKey(const ValueKey('drawer-root-monitor-switcher')),
          findsOneWidget);

      // 1-tap monitor switch right from root page.
      await tester.tap(find.text('显示器 2'));
      await tester.pumpAndSettle();
      expect(switchedTo, 1);

      // Open monitors & resolution subpage via 显示 -> 显示器分辨率.
      await tester.tap(find.byKey(const ValueKey('drawer-entry-display')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('显示器分辨率'));
      await tester.tap(find.text('显示器分辨率'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('drawer-page-monitors')), findsOneWidget);
      expect(find.text('Retina HiDPI'), findsOneWidget);
      expect(find.text('1x 物理分辨率'), findsOneWidget);

      // 1512x982 is marked current (checkmark), tapping 1280x800 fires change.
      final res1280 = find.byKey(const ValueKey('drawer-res-1280x800'));
      await tester.ensureVisible(res1280);
      await tester.tap(res1280);
      await tester.pumpAndSettle();
      expect(changedRes, (0, 1280, 800));
    });
  });

  group('Optional floating virtual mouse buttons', () {
    testWidgets(
        'hidden by default, supports left-hold drag selection and force-releases on toggle-off',
        (tester) async {
      final sink = _RecordingSink();
      final store = MacGestureConfigStore.instance;
      final bus = MacTouchFeedbackBus.instance..resetAll();
      await store.update(const MacGestureConfig());
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => store.config,
        feedback: bus,
      );

      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 700,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    MacVirtualMouseOverlay(
                      sink: sink,
                      configStore: store,
                      feedback: bus,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        // Off by default.
        expect(find.byKey(const ValueKey('virtual-mouse-overlay')), findsNothing);

        // Turn on virtual mouse buttons.
        await store.update(
          store.config.copyWith(showVirtualMouseButtons: true),
        );
        await tester.pump();
        expect(find.byKey(const ValueKey('virtual-mouse-overlay')), findsOneWidget);

        // Right button tap sends pulsed right click (down + up).
        final rightBtn = find.byKey(const ValueKey('virtual-mouse-right-btn'));
        await tester.tap(rightBtn);
        await tester.pump(const Duration(milliseconds: 40));
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.right), ('up', MouseButtons.right)],
        );
        sink.mouseEvents.clear();

        // Hold virtual Left button while dragging canvas in directTouchScroll mode:
        // cursor glides relatively without panning or jumping.
        final leftBtn = find.byKey(const ValueKey('virtual-mouse-left-btn'));
        final leftGesture = await tester.startGesture(tester.getCenter(leftBtn));
        await tester.pump();
        expect(bus.virtualLeftButtonHeld, isTrue);
        expect(sink.mouseEvents, [('down', MouseButtons.left)]);

        controller.handlePointerDown(_down(10, const Offset(100, 200), 0));
        controller.handlePointerMove(_move(10, const Offset(140, 200), 16));
        controller.handlePointerUp(_up(10, const Offset(140, 200), 32));
        expect(sink.cursorMovesTo, isEmpty);
        expect(sink.canvasPans, isEmpty);
        expect(sink.cursorDeltas, isNotEmpty);

        // Toggling off while held must force-release left button cleanly.
        await store.update(
          store.config.copyWith(showVirtualMouseButtons: false),
        );
        await tester.pump();
        expect(bus.virtualLeftButtonHeld, isFalse);
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.left), ('up', MouseButtons.left)],
        );
        expect(find.byKey(const ValueKey('virtual-mouse-overlay')), findsNothing);

        await leftGesture.up();
        await tester.pump();
      } finally {
        controller.dispose();
        bus.resetAll();
        await store.update(const MacGestureConfig());
      }
    });

    test(
        'resolveMacMapShortcutHidSequence routes macOS Option, Shift, Ctrl, Cmd combos and special keys to Map HID sequence',
        () {
      // Ctrl + Arrow (Spaces / Mission Control)
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_LEFT',
          alt: false,
          ctrl: true,
          shift: false,
          command: false,
        ),
        const [(0xE0, true), (0x50, true), (0x50, false), (0xE0, false)],
      );
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_RIGHT',
          alt: false,
          ctrl: true,
          shift: false,
          command: false,
        ),
        const [(0xE0, true), (0x4F, true), (0x4F, false), (0xE0, false)],
      );

      // Option + letter / digit / symbol / arrow / backspace / space / Cmd+D
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_A',
          alt: true,
          ctrl: false,
          shift: false,
          command: false,
        ),
        const [(0xE2, true), (0x04, true), (0x04, false), (0xE2, false)],
      );
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_LEFT',
          alt: true,
          ctrl: false,
          shift: false,
          command: false,
        ),
        const [(0xE2, true), (0x50, true), (0x50, false), (0xE2, false)],
      );
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_BACK',
          alt: true,
          ctrl: false,
          shift: false,
          command: false,
        ),
        const [(0xE2, true), (0x2A, true), (0x2A, false), (0xE2, false)],
      );
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_D',
          alt: true,
          ctrl: false,
          shift: false,
          command: true,
        ),
        const [
          (0xE2, true),
          (0xE3, true),
          (0x07, true),
          (0x07, false),
          (0xE3, false),
          (0xE2, false),
        ],
      );

      // Shift + letter / digit / symbol (previously ignored by Legacy en.key_sequence)
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_MINUS',
          alt: false,
          ctrl: false,
          shift: true,
          command: false,
        ),
        const [(0xE1, true), (0x2D, true), (0x2D, false), (0xE1, false)],
      );
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_1',
          alt: false,
          ctrl: false,
          shift: true,
          command: false,
        ),
        const [(0xE1, true), (0x1E, true), (0x1E, false), (0xE1, false)],
      );
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: '`',
          alt: false,
          ctrl: false,
          shift: true,
          command: false,
        ),
        const [(0xE1, true), (0x35, true), (0x35, false), (0xE1, false)],
      );

      // Cmd + C uses real hardware Command + KeyC in Map mode
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_C',
          alt: false,
          ctrl: false,
          shift: false,
          command: true,
        ),
        const [(0xE3, true), (0x06, true), (0x06, false), (0xE3, false)],
      );

      // Unmodified special/F/nav keys (dropped or stripped in Legacy enigo) use Map mode
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_INSERT',
          alt: false,
          ctrl: false,
          shift: false,
          command: false,
        ),
        const [(0x49, true), (0x49, false)],
      );
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_SCROLL',
          alt: false,
          ctrl: false,
          shift: false,
          command: false,
        ),
        const [(0x69, true), (0x69, false)],
      );
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_PAUSE',
          alt: false,
          ctrl: false,
          shift: false,
          command: false,
        ),
        const [(0x6A, true), (0x6A, false)],
      );

      // Standalone modifiers also use Map mode so macOS receives genuine
      // hardware FlagsChanged down+up (e.g. Shift IME toggle, Option/Command tap).
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_CONTROL',
          alt: false,
          ctrl: false,
          shift: false,
          command: false,
        ),
        const [(0xE0, true), (0xE0, false)],
      );
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_SHIFT',
          alt: false,
          ctrl: false,
          shift: false,
          command: false,
        ),
        const [(0xE1, true), (0xE1, false)],
      );
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_MENU',
          alt: false,
          ctrl: false,
          shift: false,
          command: false,
        ),
        const [(0xE2, true), (0xE2, false)],
      );
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'Meta',
          alt: false,
          ctrl: false,
          shift: false,
          command: false,
        ),
        const [(0xE3, true), (0xE3, false)],
      );

      // Plain unmodified ASCII keys stay on Legacy (so macOS Chinese IME does not hijack them)
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformMacOS,
          vkName: 'VK_C',
          alt: false,
          ctrl: false,
          shift: false,
          command: false,
        ),
        isNull,
      );

      // Non-macOS peers keep the legacy path (with Shift char resolution).
      expect(
        resolveMacMapShortcutHidSequence(
          peerPlatform: kPeerPlatformWindows,
          vkName: 'VK_LEFT',
          alt: false,
          ctrl: true,
          shift: false,
          command: true,
        ),
        isNull,
      );
      expect(resolveLegacyShiftedKeyName('VK_A'), 'A');
      expect(resolveLegacyShiftedKeyName('VK_MINUS'), '_');
      expect(resolveLegacyShiftedKeyName('VK_1'), '!');
      expect(resolveLegacyShiftedKeyName('.'), '>');
      expect(resolveLegacyShiftedKeyName('`'), '~');
      expect(resolveLegacyShiftedKeyName('VK_TAB'), isNull);
    });

    test('MacVirtualKeyboardController notifies listeners and consumes one-shot modifiers for mouse clicks', () {
      final ctrl = MacVirtualKeyboardController();
      var notifications = 0;
      ctrl.addListener(() => notifications++);

      ctrl.toggleOption();
      expect(ctrl.activeModifiers,
          (alt: true, ctrl: false, shift: false, command: false));
      expect(notifications, 1);

      // One-shot consume returns active modifiers and clears them immediately.
      final consumed = ctrl.consumeModifiersForAction();
      expect(consumed.alt, isTrue);
      expect(ctrl.hasAnyModifier, isFalse);
      expect(notifications, 2);

      // Combo mode keeps modifiers latched across clicks.
      ctrl.toggleComboMode();
      ctrl.toggleOption();
      final latched = ctrl.consumeModifiersForAction();
      expect(latched.alt, isTrue);
      expect(ctrl.option, isTrue);

      ctrl.dispose();
    });

    test('computeVirtualMouseScrollSample maps 4 directions, deadzone, axis-lock, and nonlinear speed', () {
      // Within deadzone -> zero scroll
      final dead = computeVirtualMouseScrollSample(const Offset(4, 6));
      expect(dead.direction, VirtualMouseScrollDir.none);
      expect(dead.speedTier, 0);
      expect(dead.scrollDeltaPx, Offset.zero);

      // Push DOWN with diagonal offset -> strictly pure vertical (dx == 0, never combined!)
      final downSlow = computeVirtualMouseScrollSample(const Offset(18, 26));
      final downFast = computeVirtualMouseScrollSample(const Offset(30, 62));
      expect(downSlow.direction, VirtualMouseScrollDir.down);
      expect(downSlow.scrollDeltaPx.dx, 0.0);
      expect(downSlow.scrollDeltaPx.dy, lessThan(0));
      expect(downSlow.puckOffset.dx, 0.0);
      expect(downFast.direction, VirtualMouseScrollDir.down);
      expect(downFast.speedTier, 3);
      expect(downFast.scrollDeltaPx.dx, 0.0);
      expect(downFast.puckOffset.dx, 0.0);
      expect(downFast.scrollDeltaPx.dy.abs(), greaterThan(downSlow.scrollDeltaPx.dy.abs() * 2.5));

      // Push UP with diagonal offset -> strictly pure vertical (dx == 0)
      final up = computeVirtualMouseScrollSample(const Offset(-25, -48));
      expect(up.direction, VirtualMouseScrollDir.up);
      expect(up.scrollDeltaPx.dx, 0.0);
      expect(up.scrollDeltaPx.dy, greaterThan(0));
      expect(up.puckOffset.dx, 0.0);

      // Push RIGHT with diagonal offset -> strictly pure horizontal (dy == 0)
      final right = computeVirtualMouseScrollSample(const Offset(52, 28));
      expect(right.direction, VirtualMouseScrollDir.right);
      expect(right.scrollDeltaPx.dx, lessThan(0));
      expect(right.scrollDeltaPx.dy, 0.0);
      expect(right.puckOffset.dy, 0.0);

      // Push LEFT with diagonal offset -> strictly pure horizontal (dy == 0)
      final left = computeVirtualMouseScrollSample(const Offset(-52, -28));
      expect(left.direction, VirtualMouseScrollDir.left);
      expect(left.scrollDeltaPx.dx, greaterThan(0));
      expect(left.scrollDeltaPx.dy, 0.0);
      expect(left.puckOffset.dy, 0.0);

      // Edge anti-clipping keeps cross inside viewport
      final clamped = clampScrollCrossCenter(
        const Offset(380, 385),
        const Size(400, 400),
      );
      expect(clamped.dx, lessThanOrEqualTo(400 - 94 - 10));
      expect(clamped.dy, lessThanOrEqualTo(400 - 94 - 10));
    });

    testWidgets(
        'MacVirtualMouseOverlay middle short tap clicks wheel and long-press/drag scrolls 4 ways cleanly',
        (tester) async {
      final sink = _RecordingSink();
      final bus = MacTouchFeedbackBus();
      final store = MacGestureConfigStore.instance;
      await store.update(const MacGestureConfig(showVirtualMouseButtons: true));
      try {
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 800,
              height: 400,
              child: MacVirtualMouseOverlay(
                sink: sink,
                configStore: store,
                feedback: bus,
                clickPulseDuration: const Duration(milliseconds: 20),
                scrollLongPressDuration: const Duration(milliseconds: 160),
              ),
            ),
          ),
        ));

        final middleBtn = find.byKey(const ValueKey('virtual-mouse-middle-btn'));
        expect(middleBtn, findsOneWidget);
        expect(find.byKey(const ValueKey('virtual-mouse-scroll-pad')), findsNothing);

        // 1) Short tap on middle wheel -> atomic MouseButtons.wheel click, no scroll pad.
        await tester.tap(middleBtn);
        await tester.pump(const Duration(milliseconds: 40));
        expect(find.byKey(const ValueKey('virtual-mouse-scroll-pad')), findsNothing);
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.wheel), ('up', MouseButtons.wheel)],
        );
        expect(sink.trackpadScrolls, isEmpty);
        sink.mouseEvents.clear();

        // 2) Long-press on middle wheel -> expands 4-way scroll pad & scrolls DOWN then RIGHT.
        final center = tester.getCenter(middleBtn);
        final g = await tester.startGesture(center);
        await tester.pump(const Duration(milliseconds: 180));
        expect(find.byKey(const ValueKey('virtual-mouse-scroll-pad')), findsOneWidget);
        expect(sink.mouseEvents, isEmpty);

        // Slide down-diagonal -> emits strictly pure vertical (dx == 0, dy < 0)
        await g.moveTo(center + const Offset(18, 48));
        await tester.pump(const Duration(milliseconds: 70));
        expect(sink.trackpadScrolls, isNotEmpty);
        expect(
          sink.trackpadScrolls.every((e) => e.$1 == 0 && e.$2 < 0),
          isTrue,
        );
        sink.trackpadScrolls.clear();

        // Slide right-diagonal -> emits strictly pure horizontal (dx < 0, dy == 0)
        await g.moveTo(center + const Offset(52, 18));
        await tester.pump(const Duration(milliseconds: 70));
        expect(sink.trackpadScrolls, isNotEmpty);
        expect(
          sink.trackpadScrolls.every((e) => e.$1 < 0 && e.$2 == 0),
          isTrue,
        );

        // Release -> collapses scroll pad, halts periodic scrolling, and never emits middle click.
        await g.up();
        await tester.pump();
        expect(find.byKey(const ValueKey('virtual-mouse-scroll-pad')), findsNothing);
        expect(sink.mouseEvents, isEmpty);
        final countAtRelease = sink.trackpadScrolls.length;
        await tester.pump(const Duration(milliseconds: 80));
        expect(sink.trackpadScrolls.length, countAtRelease);
      } finally {
        bus.resetAll();
        await store.update(const MacGestureConfig());
      }
    });

    testWidgets(
        'MacLandscapeEdgeHandle exposes 所有窗口 while landscape action drawer keeps 退出远控 and highlighted 触控板与鼠标操控 zone',
        (tester) async {
      final sink = _RecordingSink();
      final store = MacGestureConfigStore.instance;
      await store.update(const MacGestureConfig());
      addTearDown(() => store.update(const MacGestureConfig()));
      var drawerDisconnects = 0;

      // Landscape viewport
      tester.view.physicalSize = const Size(844, 390);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Stack(
              children: [
                MacLandscapeEdgeHandle(
                  sink: sink,
                  configStore: store,
                  onToggleKeyboard: () {},
                  onOpenActions: () {
                    showMacActionDrawer(
                      context: context,
                      sink: sink,
                      configStore: store,
                      onToggleMute: () {},
                      onToggleLandscapeHandleSide: () {},
                      onOpenDisplayOptions: () {},
                      onOpenMoreActions: () {},
                      onDisconnect: () => drawerDisconnects++,
                    );
                  },
                  onToggleRotation: () {},
                ),
              ],
            ),
          ),
        ),
      ));

      // Persistent landscape side dock immediately exposes 所有窗口 (Mission Control) and does NOT expose 退出远控
      expect(find.byKey(const ValueKey('landscape-edge-disconnect-btn')),
          findsNothing);
      expect(find.text('退出远控'), findsNothing);
      final railAllWindows =
          find.byKey(const ValueKey('landscape-edge-all-windows-btn'));
      expect(railAllWindows, findsOneWidget);
      await tester.tap(railAllWindows);
      await tester.pumpAndSettle();
      expect(sink.combos.last, 'Ctrl+VK_UP');

      // Persistent dock stays open -> tap 操作 directly to open landscape side drawer
      await tester.tap(find.text('操作'));
      await tester.pumpAndSettle();

      // Highlighted Touchpad & Mouse zone contains the virtual mouse switch directly
      expect(
        find.byKey(const ValueKey('drawer-touch-control-zone')),
        findsOneWidget,
      );
      expect(find.text('触控板与鼠标操控'), findsOneWidget);
      expect(find.text('悬浮虚拟鼠标'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('switch-virtual-mouse-buttons')),
        findsOneWidget,
      );

      // Landscape drawer pinned footer also exposes 退出远控
      final drawerExit =
          find.byKey(const ValueKey('drawer-landscape-disconnect-btn'));
      expect(drawerExit, findsOneWidget);
      await tester.tap(drawerExit);
      await tester.pumpAndSettle();
      expect(drawerDisconnects, 1);
    });

    testWidgets(
      'Portrait action drawer pins full-width 退出远控 bar matching landscape without exceeding 50% height cap',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final sink = _RecordingSink();
        int drawerDisconnects = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      showMacActionDrawer(
                        context: context,
                        sink: sink,
                        onToggleMute: () {},
                        onToggleLandscapeHandleSide: () {},
                        onDisconnect: () => drawerDisconnects++,
                      );
                    },
                    child: const Text('open-portrait'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('open-portrait'));
        await tester.pumpAndSettle();

        final shellRect =
            tester.getRect(find.byKey(const ValueKey('mac-action-drawer-shell')));
        expect(shellRect.height, lessThanOrEqualTo(844 * 0.50 + 0.5));

        final exitFinder =
            find.byKey(const ValueKey('drawer-portrait-disconnect-btn'));
        expect(exitFinder, findsOneWidget);
        expect(find.text('退出远控'), findsOneWidget);
        final exitRect = tester.getRect(exitFinder);
        // Full-width centered bottom bar matching landscape drawer footer.
        expect(exitRect.left, closeTo(shellRect.left + 14, 1.0));
        expect(exitRect.right, closeTo(shellRect.right - 14, 1.0));
        expect((exitRect.center.dx - shellRect.center.dx).abs(),
            lessThanOrEqualTo(1.0));
        expect(exitRect.bottom, lessThanOrEqualTo(shellRect.bottom));
        expect(exitRect.top, greaterThan(shellRect.center.dy));

        await tester.tap(exitFinder);
        await tester.pumpAndSettle();
        expect(drawerDisconnects, 1);
        expect(exitFinder, findsNothing);
      },
    );

    test('MacPerFrameInputCoalescer keeps orthogonal single-axis scrolls strictly separated', () {
      final emitted = <(int, int)>[];
      void Function()? pendingFlush;
      final coalescer = MacPerFrameInputCoalescer(
        onEmitDeltaMove: (_, __) async {},
        onEmitTrackpadScroll: (dx, dy) => emitted.add((dx, dy)),
        scheduleFlush: (fn) => pendingFlush = fn,
      );

      // Same-axis events still coalesce
      coalescer.enqueueTrackpadScroll(0, -6);
      coalescer.enqueueTrackpadScroll(0, -8);
      // Orthogonal switch flushes pending vertical cleanly before buffering horizontal
      coalescer.enqueueTrackpadScroll(-10, 0);
      coalescer.enqueueTrackpadScroll(-5, 0);
      pendingFlush?.call();

      expect(emitted, [(0, -14), (-15, 0)]);
      expect(emitted.every((e) => e.$1 == 0 || e.$2 == 0), isTrue);
    });

    testWidgets(
        'MacVirtualMouseOverlay tears down active 4-way scroll when viewport shrinks below pill height',
        (tester) async {
      final sink = _RecordingSink();
      final bus = MacTouchFeedbackBus();
      final store = MacGestureConfigStore.instance;
      await store.update(const MacGestureConfig(showVirtualMouseButtons: true));
      final viewportHeight = ValueNotifier<double>(400.0);

      try {
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<double>(
              valueListenable: viewportHeight,
              builder: (context, h, _) => SizedBox(
                width: 800,
                height: h,
                child: MacVirtualMouseOverlay(
                  sink: sink,
                  configStore: store,
                  feedback: bus,
                  scrollLongPressDuration: const Duration(milliseconds: 120),
                ),
              ),
            ),
          ),
        ));

        final middleBtn = find.byKey(const ValueKey('virtual-mouse-middle-btn'));
        final center = tester.getCenter(middleBtn);
        final g = await tester.startGesture(center);
        await tester.pump(const Duration(milliseconds: 150));
        await g.moveTo(center + const Offset(0, 48));
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.byKey(const ValueKey('virtual-mouse-scroll-pad')), findsOneWidget);
        expect(sink.trackpadScrolls, isNotEmpty);

        // Shrink viewport below pill height while scrolling -> must stop timers immediately.
        viewportHeight.value = 30.0;
        await tester.pump();
        final countAfterShrink = sink.trackpadScrolls.length;
        await tester.pump(const Duration(milliseconds: 100));
        expect(sink.trackpadScrolls.length, countAfterShrink);

        await g.up();
        // Expand viewport back -> middle button must remain responsive (not stuck).
        viewportHeight.value = 400.0;
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('virtual-mouse-middle-btn')));
        await tester.pump(const Duration(milliseconds: 40));
        expect(
          sink.mouseEvents,
          [('down', MouseButtons.wheel), ('up', MouseButtons.wheel)],
        );
      } finally {
        viewportHeight.dispose();
        bus.resetAll();
        await store.update(const MacGestureConfig());
      }
    });

    testWidgets(
        'MacKeyboardPanel landscape dual-label number/grave keys render without overflow and clearModifiers(notify: false) is silent',
        (tester) async {
      tester.view.physicalSize = const Size(844, 390);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final sink = _RecordingSink();
      final ctrl = MacVirtualKeyboardController();
      var notifications = 0;
      ctrl.addListener(() => notifications++);
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: MacKeyboardPanel(
              activeTab: MacKeyboardTab.pcKeyboard,
              sink: sink,
              controller: ctrl,
              onSelectTab: (_) {},
              onClose: () {},
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      ctrl.toggleShift();
      await tester.pumpAndSettle();
      expect(find.text('!'), findsOneWidget);
      expect(find.text(')'), findsOneWidget);
      expect(tester.takeException(), isNull);

      final countBeforeSilentClear = notifications;
      ctrl.clearModifiers(notify: false);
      expect(ctrl.hasAnyModifier, isFalse);
      expect(notifications, countBeforeSilentClear);
    });

    testWidgets(
        'landscape floating PC keyboard is compact, translucent, passes side taps through, and toggles opacity/pages cleanly',
        (tester) async {
      tester.view.physicalSize = const Size(844, 390);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final sink = _RecordingSink();
      var canvasSideTaps = 0;
      var activeTab = MacKeyboardTab.pcKeyboard;
      var floatingAtTop = false;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          resizeToAvoidBottomInset: false,
          body: StatefulBuilder(
            builder: (context, setState) => Stack(
              fit: StackFit.expand,
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => canvasSideTaps++,
                  child: const SizedBox.expand(),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  top: floatingAtTop ? 0 : null,
                  bottom: floatingAtTop ? null : 0,
                  child: MacKeyboardPanel(
                    activeTab: activeTab,
                    showImeShortcutBar: true,
                    landscapeFloatingAtTop: floatingAtTop,
                    onToggleLandscapeFloatingPosition: () =>
                        setState(() => floatingAtTop = !floatingAtTop),
                    sink: sink,
                    onSelectTab: (t) => setState(() => activeTab = t),
                    onClose: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final cardFinder =
          find.byKey(const ValueKey('mac-kb-landscape-floating-card'));
      final cardRect = tester.getRect(cardFinder);
      expect(cardRect.width, closeTo(MacKeyboardPanel.kLandscapePcMaxWidth, 0.5));
      expect(cardRect.height, lessThan(170.0));
      expect(tester.widget<Material>(cardFinder).color, const Color(0xB8101218));

      // Tapping the exposed remote canvas beside the centered floating keyboard passes through.
      await tester.tapAt(Offset(20, cardRect.center.dy));
      await tester.pump();
      expect(canvasSideTaps, 1);

      // Toggle bottom -> top dock so remote desktop bottom-most row is 100% uncovered.
      await tester.tap(find.byKey(const ValueKey('mac-kb-position-toggle')));
      await tester.pumpAndSettle();
      final topCardRect = tester.getRect(cardFinder);
      expect(topCardRect.top, lessThan(12.0));
      expect(topCardRect.bottom, lessThan(200.0));
      // Toggle back to bottom dock.
      await tester.tap(find.byKey(const ValueKey('mac-kb-position-toggle')));
      await tester.pumpAndSettle();
      expect(tester.getRect(cardFinder).bottom, greaterThan(350.0));

      // Toggle translucent -> solid -> translucent.
      await tester.tap(find.byKey(const ValueKey('mac-kb-opacity-toggle')));
      await tester.pump();
      expect(tester.widget<Material>(cardFinder).color, const Color(0xF5101218));

      // Toggle Page 1 (typing) -> Page 2 (function keys) via single-row top bar.
      expect(find.text('功能键'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('mac-kb-page-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('主键盘'), findsOneWidget);
      expect(find.text('F1'), findsOneWidget);

      // Switching to landscape IME merges tabs + shortcuts into a single 32pt strip.
      await tester.tap(find.text('输入法'));
      await tester.pumpAndSettle();
      expect(
        MacKeyboardPanel.imePanelHeightFor(
          Orientation.landscape,
          showShortcutBar: true,
        ),
        32.0,
      );
      expect(tester.getSize(find.byType(MacKeyboardPanel)).height, closeTo(32.0, 0.5));
      expect(find.byKey(const ValueKey('mac-ime-shortcut-bar')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'MacKeyboardPanel rotation across portrait <-> landscape preserves Page 2 & modifiers via GlobalKey without deadlocking toggle, and fits 568x320',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final sink = _RecordingSink();
      final ctrl = MacVirtualKeyboardController();
      addTearDown(ctrl.dispose);
      final panelKey = GlobalKey();
      var size = const Size(390, 844);
      var padding = const EdgeInsets.only(bottom: 34);
      var activeTab = MacKeyboardTab.pcKeyboard;
      late StateSetter outerSetState;

      await tester.pumpWidget(MaterialApp(
        home: StatefulBuilder(builder: (context, setState) {
          outerSetState = setState;
          final isLandscape = size.width > size.height;
          final panel = MacKeyboardPanel(
            key: panelKey,
            activeTab: activeTab,
            controller: ctrl,
            showImeShortcutBar: true,
            bottomSafeInset: padding.bottom,
            sink: sink,
            onSelectTab: (t) => setState(() => activeTab = t),
            onClose: () {},
          );
          return MediaQuery(
            data: MediaQueryData(
              size: size,
              padding: padding,
              viewPadding: padding,
            ),
            child: Scaffold(
              resizeToAvoidBottomInset: false,
              body: Column(
                children: [
                  Expanded(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        const SizedBox.expand(),
                        if (isLandscape)
                          Positioned(left: 0, right: 0, bottom: 0, child: panel),
                      ],
                    ),
                  ),
                  if (!isLandscape) panel,
                ],
              ),
            ),
          );
        }),
      ));
      await tester.pumpAndSettle();

      // In portrait: latch Shift + Command and swipe to Page 2 (F1-F12).
      ctrl.toggleShift();
      ctrl.toggleCommand();
      await tester.drag(find.byType(PageView), const Offset(-320, 0));
      await tester.pumpAndSettle();
      expect(find.text('F1'), findsOneWidget);

      // Rotate to narrow landscape (568x320 with safe insets): modifiers stay latched
      // (no silent wipe from unmount) and Page 2 stays synced so toggle is never deadlocked!
      tester.view.physicalSize = const Size(568, 320);
      outerSetState(() {
        size = const Size(568, 320);
        padding = const EdgeInsets.fromLTRB(44, 0, 44, 21);
      });
      await tester.pumpAndSettle();
      expect(ctrl.shift, isTrue);
      expect(ctrl.command, isTrue);
      expect(find.text('F1'), findsOneWidget);
      expect(find.text('主键盘'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Toggle back to Page 1 -> must switch cleanly to QWERTY and show '功能键'.
      await tester.tap(find.byKey(const ValueKey('mac-kb-page-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('功能键'), findsOneWidget);
      expect(find.text('Q'), findsOneWidget);

      // Switch to narrow 568x320 landscape IME bar -> zero overflow.
      await tester.tap(find.text('输入法'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('mac-ime-shortcut-bar')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'Portrait PC keyboard exposes 功能键/主键盘 toggle button and narrow 320x568/568x320 docks render with zero overflow',
        (tester) async {
      final sink = _RecordingSink();
      final ctrl = MacVirtualKeyboardController();

      // Narrow 320x568 portrait: 4-button MacPortraitBottomDock + portrait PC keyboard page toggle.
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: MacKeyboardPanel(
                activeTab: MacKeyboardTab.pcKeyboard,
                controller: ctrl,
                sink: sink,
                onSelectTab: (_) {},
                onClose: () {},
              ),
            ),
            bottomNavigationBar: MacPortraitBottomDock(
              sink: sink,
              isKeyboardOpen: true,
              onToggleKeyboard: () {},
              onOpenActions: () {},
              onOpenMonitors: () {},
              onOpenFileTransfer: () {},
              onToggleRotation: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('portrait-dock-all-windows-btn')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('portrait-dock-monitors-btn')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('portrait-dock-keyboard-btn')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('portrait-dock-actions-btn')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('mac-kb-page-toggle')), findsOneWidget);
      expect(find.text('功能键'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('mac-kb-page-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('主键盘'), findsOneWidget);
      expect(find.text('F1'), findsOneWidget);

      // Compact 568x320 landscape with SafeArea bottom=21: persistent 6-button
      // MacLandscapeEdgeHandle + MacPerfCapsule + long-press '单手触控板' badge
      // must all render cleanly with zero RenderFlex overflow.
      tester.view.physicalSize = const Size(568, 320);
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(568, 320),
              padding: EdgeInsets.fromLTRB(44, 0, 44, 21),
            ),
            child: Scaffold(
              body: Stack(
                fit: StackFit.expand,
                children: [
                  SafeArea(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        MacLandscapeEdgeHandle(
                          sink: sink,
                          dockOnLeft: false,
                          verticalRatio: 0.5,
                          onToggleKeyboard: () {},
                          onOpenActions: () {},
                          onOpenMonitors: () {},
                          onOpenFileTransfer: () {},
                          onToggleRotation: () {},
                        ),
                      ],
                    ),
                  ),
                  SafeArea(
                    bottom: false,
                    child: MacPerfCapsule(
                      metrics: const MacPerfCapsuleMetrics(
                        rttMs: 14,
                        fpsText: '60',
                        targetFps: 60,
                      ),
                      onSelectFps: (_) {},
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final capsuleRect =
          tester.getRect(find.byKey(const ValueKey('mac-perf-capsule-pill')));
      final railRect = tester
          .getRect(find.byKey(const ValueKey('landscape-edge-quick-rail')));
      expect(railRect.top, greaterThanOrEqualTo(capsuleRect.bottom));
      expect(railRect.bottom, lessThanOrEqualTo(320.0 - 21.0));
      expect(find.text('所有窗口'), findsOneWidget);

      // Long-press the top handle for 350ms to mount '单手触控板' badge -> zero overflow.
      final handleCenter = tester
          .getCenter(find.byKey(const ValueKey('landscape-edge-handle-pill')));
      final lp = await tester.startGesture(handleCenter);
      await tester.pump(const Duration(milliseconds: 360));
      expect(find.text('单手触控板'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await lp.up();
      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('onSingleTap notifies in both direct-touch and trackpad presets',
        (tester) async {
      final sink = _RecordingSink();
      var tapCount = 0;
      var preset = MacGesturePreset.directTouchScroll;
      final controller = MacTouchGestureController(
        sink: sink,
        configProvider: () => MacGestureConfig(preset: preset),
        onSingleTap: () => tapCount++,
      );
      try {
        // Direct touch single tap inside remote rect triggers onSingleTap.
        controller.handlePointerDown(_down(1, const Offset(120, 200), 0));
        controller.handlePointerUp(_up(1, const Offset(120, 200), 40));
        await tester.pump(const Duration(milliseconds: 40));
        expect(tapCount, 1);

        // Enhanced trackpad single tap also triggers onSingleTap.
        preset = MacGesturePreset.enhancedTrackpad;
        controller.handlePointerDown(_down(2, const Offset(140, 220), 200));
        controller.handlePointerUp(_up(2, const Offset(140, 220), 240));
        await tester.pump(const Duration(milliseconds: 40));
        expect(tapCount, 2);
      } finally {
        controller.dispose();
      }
    });

    test(
        'CursorModel.sanitizeRemoteCursorPosition anchors sentinel and clamps stale out-of-bounds coordinates',
        () {
      const shrunkDisplay = Rect.fromLTWH(0, 0, 1352, 878);

      // Uninitialized sentinel from CursorModel.clear() anchors to visible center.
      final fromSentinel = CursorModel.sanitizeRemoteCursorPosition(
        const Offset(-10000, -10000),
        shrunkDisplay,
        visibleCenter: const Offset(676, 439),
        peerPlatform: kPeerPlatformMacOS,
      );
      expect(fromSentinel, const Offset(676, 439));

      // Stale cursor from 3024x1964 after resolution shrinks to 1352x878 clamps inside display.
      final fromHigherRes = CursorModel.sanitizeRemoteCursorPosition(
        const Offset(2000, 1200),
        shrunkDisplay,
        visibleCenter: const Offset(676, 439),
        peerPlatform: kPeerPlatformMacOS,
      );
      expect(fromHigherRes, const Offset(1351, 877));
      expect(
        InputModel.getPointInRemoteRect(
          false,
          kPeerPlatformMacOS,
          kPointerEventKindMouse,
          kMouseEventTypeDefault,
          fromHigherRes.dx - 20,
          fromHigherRes.dy - 10,
          shrunkDisplay,
        ),
        isNotNull,
      );

      // Stale cursor from negative-origin secondary monitor (-1920, -98) clamps onto primary (0, 0).
      final fromSecondaryMonitor = CursorModel.sanitizeRemoteCursorPosition(
        const Offset(-960, 400),
        shrunkDisplay,
        visibleCenter: const Offset(676, 439),
        peerPlatform: kPeerPlatformMacOS,
      );
      expect(fromSecondaryMonitor, const Offset(0, 400));

      // In-bounds cursor stays untouched.
      final inBounds = CursorModel.sanitizeRemoteCursorPosition(
        const Offset(500, 300),
        shrunkDisplay,
        visibleCenter: const Offset(676, 439),
        peerPlatform: kPeerPlatformMacOS,
      );
      expect(inBounds, const Offset(500, 300));
    });

    test('CursorModel.clear resets both x and y sentinels and unblocks events',
        () {
      final ffi = _FakeCursorFfi();
      final cursor = CursorModel(WeakReference(ffi));
      cursor.moveLocal(200, 350);
      cursor.blockEvents = true;
      expect(cursor.shouldBlock(10, 10), isTrue);

      cursor.clear();
      expect(cursor.offset, const Offset(-10000, -10000));
      expect(cursor.shouldBlock(10, 10), isFalse);
    });
  });
}

class _FakeCursorFfi extends Fake implements FFI {
  @override
  final common.SessionID sessionId = const Uuid().v4obj();

  @override
  late final FfiModel ffiModel = FfiModel(WeakReference(this));

  @override
  late final CanvasModel canvasModel = CanvasModel(WeakReference(this));
}

class _NoopPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {}

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
