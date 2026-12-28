import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_key_repeat.dart';
import 'package:flutter_hbb/mobile/gestures/mac_keyboard_panel.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _TestSink implements MacGestureActionSink {
  _TestSink({this.nextDispatch});

  Future<void>? nextDispatch;

  @override
  bool isCanvasLocked = false;

  final List<String> combos = [];
  final List<MacHapticType> haptics = [];

  @override
  void setCanvasLocked(bool locked) => isCanvasLocked = locked;

  @override
  bool isBlocked(Offset localPosition) => false;

  @override
  bool isInRemoteRect(Offset localPosition) => true;

  @override
  Future<bool> moveCursorToLocal(Offset localPosition) async => true;

  @override
  Future<void> moveCursorByDelta(Offset delta,
      {required bool isTouchMode}) async {}

  @override
  Future<void> tapMouse(MouseButtons button) async {}

  @override
  Future<void> mouseDown(MouseButtons button) async {}

  @override
  Future<void> mouseUp(MouseButtons button) async {}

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
  }) async {
    final mods = <String>[
      if (ctrl) 'Ctrl',
      if (alt) 'Alt',
      if (shift) 'Shift',
      if (command) 'Cmd',
    ];
    combos.add(mods.isEmpty ? vkName : '${mods.join('+')}+$vkName');
    final pending = nextDispatch;
    nextDispatch = null;
    if (pending != null) await pending;
  }

  @override
  void triggerHaptic(MacHapticType type) => haptics.add(type);

  @override
  void showStatusHint(String? message, {bool transient = true}) {}
}

Widget _buildPanelHarness({
  required _TestSink sink,
  MacKeyboardTab activeTab = MacKeyboardTab.pcKeyboard,
  MacVirtualKeyboardController? controller,
  ValueChanged<MacKeyboardTab>? onSelectTab,
}) {
  return MaterialApp(
    home: Scaffold(
      bottomNavigationBar: MacKeyboardPanel(
        activeTab: activeTab,
        sink: sink,
        controller: controller,
        onSelectTab: onSelectTab ?? (_) {},
        onClose: () {},
      ),
    ),
  );
}

void _configurePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Future<void> _swipeToPage2(WidgetTester tester) async {
  // Drag across PageView starting from a non-repeatable letter row at center.
  await tester.drag(find.byType(PageView), const Offset(-320, 0));
  await tester.pumpAndSettle();
}

Material _buttonMaterial(WidgetTester tester, String vkName) {
  final buttonFinder = find.byKey(ValueKey('mac-kb-repeat-$vkName'));
  return tester.widget<Material>(
    find.descendant(of: buttonFinder, matching: find.byType(Material)),
  );
}

void main() {
  group('macKeyRepeatProfileFor allowlist', () {
    test('VK_BACK uses two-stage accelerated profile (400ms / 75ms / 1200ms -> 45ms)',
        () {
      final profile = macKeyRepeatProfileFor('VK_BACK');
      expect(profile, isNotNull);
      expect(profile!.initialDelay, const Duration(milliseconds: 400));
      expect(profile.repeatInterval, const Duration(milliseconds: 75));
      expect(profile.acceleratedAfter, const Duration(milliseconds: 1200));
      expect(profile.acceleratedInterval, const Duration(milliseconds: 45));
      expect(profile.hasAcceleration, isTrue);
      expect(
        profile.intervalForHoldDuration(const Duration(milliseconds: 1199)),
        const Duration(milliseconds: 75),
      );
      expect(
        profile.intervalForHoldDuration(const Duration(milliseconds: 1200)),
        const Duration(milliseconds: 45),
      );
    });

    test('Delete, Space, and Arrow keys use single-stage 400ms -> 75ms steady profile',
        () {
      const steadyKeys = [
        'VK_DELETE',
        'VK_SPACE',
        'VK_LEFT',
        'VK_UP',
        'VK_DOWN',
        'VK_RIGHT',
      ];
      for (final vkName in steadyKeys) {
        final profile = macKeyRepeatProfileFor(vkName);
        expect(profile, isNotNull, reason: '$vkName must be repeatable');
        expect(profile!.initialDelay, const Duration(milliseconds: 400));
        expect(profile.repeatInterval, const Duration(milliseconds: 75));
        expect(profile.acceleratedAfter, isNull);
        expect(profile.acceleratedInterval, isNull);
        expect(profile.hasAcceleration, isFalse);
        expect(
          profile.intervalForHoldDuration(const Duration(milliseconds: 5000)),
          const Duration(milliseconds: 75),
        );
      }
    });

    test('Enter (VK_RETURN) and all other non-allowlisted keys return null', () {
      const nonRepeatableKeys = [
        'VK_RETURN',
        'VK_A',
        'VK_Z',
        'VK_0',
        'VK_1',
        'VK_MINUS',
        'VK_PLUS',
        'VK_SLASH',
        '.',
        '`',
        'VK_TAB',
        'VK_ESCAPE',
        'VK_F1',
        'VK_F12',
        'VK_INSERT',
        'VK_HOME',
        'VK_END',
        'VK_PRIOR',
        'VK_NEXT',
        'VK_CAPITAL',
        'VK_SNAPSHOT',
        'VK_SCROLL',
        'VK_PAUSE',
        'VK_CONTROL',
        'VK_SHIFT',
        'VK_MENU',
        'VK_LWIN',
        '',
      ];
      for (final vkName in nonRepeatableKeys) {
        expect(
          macKeyRepeatProfileFor(vkName),
          isNull,
          reason: '$vkName must NOT be repeatable',
        );
      }
    });

    test('MacKeyRepeatProfile value equality and hashCode', () {
      const p1 = MacKeyRepeatProfile(
        initialDelay: Duration(milliseconds: 400),
        repeatInterval: Duration(milliseconds: 75),
        acceleratedAfter: Duration(milliseconds: 1200),
        acceleratedInterval: Duration(milliseconds: 45),
      );
      expect(p1, equals(kMacBackspaceRepeatProfile));
      expect(p1.hashCode, equals(kMacBackspaceRepeatProfile.hashCode));
      expect(p1, isNot(equals(kMacSteadyKeyRepeatProfile)));
    });
  });

  group('MacKeyRepeatController deterministic timing', () {
    testWidgets('short tap (< 400ms) fires exactly once with zero repeats',
        (tester) async {
      final controller = MacKeyRepeatController();
      addTearDown(controller.dispose);

      final events = <bool>[];
      controller.start(
        profile: kMacBackspaceRepeatProfile,
        onFire: events.add,
      );
      expect(events, [false]);
      expect(controller.isActive, isTrue);

      await tester.pump(const Duration(milliseconds: 200));
      expect(events, [false]);

      controller.cancel();
      expect(controller.isActive, isFalse);

      await tester.pump(const Duration(milliseconds: 1000));
      expect(events, [false]);
    });

    testWidgets(
        'VK_BACK holds cleanly through 399ms, 400ms, 75ms stage 1, and accelerates to 45ms after 1200ms',
        (tester) async {
      var elapsedMs = 0;
      final controller = MacKeyRepeatController(
        elapsedClock: () => Duration(milliseconds: elapsedMs),
      );
      addTearDown(controller.dispose);

      final firedAtMs = <int>[];
      final isRepeatFlags = <bool>[];

      controller.start(
        profile: kMacBackspaceRepeatProfile,
        onFire: (isRepeat) {
          firedAtMs.add(elapsedMs);
          isRepeatFlags.add(isRepeat);
        },
      );

      // Immediate press #1 at t = 0ms.
      expect(firedAtMs, [0]);
      expect(isRepeatFlags, [false]);

      // Advance to 399ms: still only press #1.
      for (var i = 0; i < 399; i++) {
        elapsedMs++;
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(firedAtMs, [0]);

      // At exactly 400ms: press #2 (first repeat).
      elapsedMs++;
      await tester.pump(const Duration(milliseconds: 1));
      expect(firedAtMs, [0, 400]);
      expect(isRepeatFlags, [false, true]);

      // Continue advancing millisecond-by-millisecond up to 1600ms.
      for (var i = 400; i < 1600; i++) {
        elapsedMs++;
        await tester.pump(const Duration(milliseconds: 1));
      }

      controller.cancel();

      // Verify exact timestamps:
      // Stage 1 (75ms intervals): 400, 475, 550, 625, 700, 775, 850, 925, 1000, 1075, 1150, 1225
      // Once elapsed >= 1200ms (at 1225ms), Stage 2 switches cleanly to 45ms intervals:
      // 1270, 1315, 1360, 1405, 1450, 1495, 1540, 1585.
      expect(
        firedAtMs,
        [
          0,
          400,
          475,
          550,
          625,
          700,
          775,
          850,
          925,
          1000,
          1075,
          1150,
          1225,
          1270,
          1315,
          1360,
          1405,
          1450,
          1495,
          1540,
          1585,
        ],
      );
      expect(isRepeatFlags.first, isFalse);
      expect(isRepeatFlags.skip(1).every((f) => f), isTrue);
    });

    testWidgets('a delayed first Backspace tick uses the actual hold duration',
        (tester) async {
      var elapsed = Duration.zero;
      final controller = MacKeyRepeatController(elapsedClock: () => elapsed);
      final fires = <bool>[];
      controller.start(profile: kMacBackspaceRepeatProfile, onFire: fires.add);
      elapsed = const Duration(milliseconds: 1300);
      await tester.pump(const Duration(milliseconds: 400));
      expect(fires, [false, true]);
      await tester.pump(const Duration(milliseconds: 44));
      expect(fires, [false, true]);
      await tester.pump(const Duration(milliseconds: 1));
      expect(fires, [false, true, true]);
      controller.dispose();
    });

    testWidgets(
        'steady profile (VK_LEFT) stays strictly 75ms over 2000ms hold without acceleration',
        (tester) async {
      final controller = MacKeyRepeatController();
      addTearDown(controller.dispose);

      final firedAtMs = <int>[];
      var elapsedMs = 0;

      controller.start(
        profile: macKeyRepeatProfileFor('VK_LEFT')!,
        onFire: (_) => firedAtMs.add(elapsedMs),
      );

      for (var i = 0; i < 2000; i++) {
        elapsedMs++;
        await tester.pump(const Duration(milliseconds: 1));
      }

      controller.cancel();

      // 0ms, 400ms, then 475, 550, ..., 1975ms (21 more ticks) => 23 total.
      expect(firedAtMs.length, 23);
      expect(firedAtMs.first, 0);
      expect(firedAtMs[1], 400);
      for (var i = 2; i < firedAtMs.length; i++) {
        expect(
          firedAtMs[i] - firedAtMs[i - 1],
          75,
          reason: 'interval #$i must remain strictly 75ms',
        );
      }
    });

    testWidgets(
        're-entrant cancel inside onFire stops immediately with zero leaked timers',
        (tester) async {
      final controller = MacKeyRepeatController();
      addTearDown(controller.dispose);

      var count = 0;
      controller.start(
        profile: kMacBackspaceRepeatProfile,
        onFire: (_) {
          count++;
          controller.cancel();
        },
      );
      expect(count, 1);
      expect(controller.isActive, isFalse);

      await tester.pump(const Duration(seconds: 2));
      expect(count, 1);

      // Re-entrant cancel on repeat tick #2.
      var repeatCount = 0;
      controller.start(
        profile: kMacSteadyKeyRepeatProfile,
        onFire: (isRepeat) {
          repeatCount++;
          if (isRepeat) {
            controller.cancel();
          }
        },
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(repeatCount, 2);
      expect(controller.isActive, isFalse);

      await tester.pump(const Duration(seconds: 2));
      expect(repeatCount, 2);
    });
  });

  group('MacKeyboardPanel repeat behavior & anti-stuck-key guarantees', () {
    testWidgets('a pending Backspace shortcut queues no repeats across release',
        (tester) async {
      _configurePhoneViewport(tester);
      final first = Completer<void>();
      final sink = _TestSink(nextDispatch: first.future);
      await tester.pumpWidget(_buildPanelHarness(sink: sink));
      final hold = await tester.startGesture(tester.getCenter(find.text('⌫')));
      await tester.pump(const Duration(milliseconds: 1500));
      expect(sink.combos, ['VK_BACK']);
      await hold.up();
      first.complete();
      await tester.pump(const Duration(milliseconds: 500));
      expect(sink.combos, ['VK_BACK']);
    });

    for (final (label, vkName) in [('▶', 'VK_RIGHT'), ('F1', 'VK_F1')]) {
      testWidgets('held Left skips its repeat while $vkName is pending',
          (tester) async {
        _configurePhoneViewport(tester);
        final sink = _TestSink();
        await tester.pumpWidget(_buildPanelHarness(sink: sink));
        await _swipeToPage2(tester);
        await tester.tap(find.byKey(const ValueKey('mac-kb-combo-toggle')));
        await tester.tap(find.text('Control'));
        await tester.tap(find.text('Shift'));
        await tester.pump();

        final left = await tester.startGesture(tester.getCenter(find.text('◀')));
        await tester.pump(const Duration(milliseconds: 350));
        final pending = Completer<void>();
        sink.nextDispatch = pending.future;
        await tester.tap(find.text(label));
        final expected = ['Ctrl+Shift+VK_LEFT', 'Ctrl+Shift+$vkName'];
        expect(sink.combos, expected);
        await tester.pump(const Duration(milliseconds: 60));
        await left.up();
        pending.complete();
        await tester.pump(const Duration(milliseconds: 500));
        expect(sink.combos, expected);
      });
    }

    testWidgets('secondary mouse button leaves Backspace idle', (tester) async {
      _configurePhoneViewport(tester);
      final sink = _TestSink();
      await tester.pumpWidget(_buildPanelHarness(sink: sink));
      final hold = await tester.startGesture(
        tester.getCenter(find.text('⌫')),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pump(const Duration(milliseconds: 550));
      expect(_buttonMaterial(tester, 'VK_BACK').color, const Color(0xFF2D313C));
      await hold.up();
      expect(sink.combos, isEmpty);
    });

    testWidgets('Tab reaches Backspace and Space for single keyboard activation',
        (tester) async {
      _configurePhoneViewport(tester);
      final sink = _TestSink();
      await tester.pumpWidget(_buildPanelHarness(sink: sink));
      for (final (previous, label, key) in [
        ('L', '⌫', LogicalKeyboardKey.enter),
        ('L', '⌫', LogicalKeyboardKey.numpadEnter),
        ('M', 'Space', LogicalKeyboardKey.space),
      ]) {
        Focus.of(tester.element(find.text(previous))).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(Focus.of(tester.element(find.text(label))).hasPrimaryFocus, isTrue);
        await tester.sendKeyDownEvent(key);
        await tester.sendKeyRepeatEvent(key);
        await tester.sendKeyRepeatEvent(key);
        await tester.pump(const Duration(milliseconds: 600));
        await tester.sendKeyUpEvent(key);
        expect(sink.combos, [label == '⌫' ? 'VK_BACK' : 'VK_SPACE']);
        sink.combos.clear();
      }
    });

    testWidgets(
        'VK_RETURN (Enter) held for 2000ms fires strictly once on release and NEVER repeats',
        (tester) async {
      _configurePhoneViewport(tester);
      final sink = _TestSink();
      await tester.pumpWidget(_buildPanelHarness(sink: sink));

      final enterCenter = tester.getCenter(find.text('Enter'));
      final gesture = await tester.startGesture(enterCenter);

      // Hold Enter for 2000ms — must NOT fire or repeat during hold.
      await tester.pump(const Duration(milliseconds: 2000));
      expect(sink.combos, isEmpty);

      // Release Enter — fires single-tap once.
      await gesture.up();
      await tester.pump();
      expect(sink.combos, ['VK_RETURN']);
      expect(sink.haptics, [MacHapticType.selection]);

      // Waiting longer produces no extra fires.
      await tester.pump(const Duration(milliseconds: 1000));
      expect(sink.combos, ['VK_RETURN']);
    });

    testWidgets(
        'Backspace press #1 emits haptic, repeat ticks suppress haptics, and visual highlight tracks hold',
        (tester) async {
      _configurePhoneViewport(tester);
      final sink = _TestSink();
      await tester.pumpWidget(_buildPanelHarness(sink: sink));

      expect(_buttonMaterial(tester, 'VK_BACK').color, const Color(0xFF2D313C));

      final backCenter = tester.getCenter(find.text('⌫'));
      final gesture = await tester.startGesture(backCenter);
      await tester.pump();

      // Press #1 fires immediately with haptic and pressed visual highlight.
      expect(sink.combos, ['VK_BACK']);
      expect(sink.haptics, [MacHapticType.selection]);
      expect(
        _buttonMaterial(tester, 'VK_BACK').color,
        kMacKeyRepeatPressedColor,
      );

      // Hold through Stage 1 into Stage 2 (1500ms total).
      await tester.pump(const Duration(milliseconds: 1500));
      expect(sink.combos.length, greaterThan(15));
      expect(sink.combos.every((c) => c == 'VK_BACK'), isTrue);
      // Haptic must ONLY have fired once on press #1!
      expect(sink.haptics.length, 1);

      await gesture.up();
      await tester.pump();

      // Resting color restored and no further fires.
      expect(_buttonMaterial(tester, 'VK_BACK').color, const Color(0xFF2D313C));
      final countAfterUp = sink.combos.length;
      await tester.pump(const Duration(milliseconds: 500));
      expect(sink.combos.length, countAfterUp);
    });

    testWidgets('PointerCancelEvent mid-repeat immediately stops repeat & resets highlight',
        (tester) async {
      _configurePhoneViewport(tester);
      final sink = _TestSink();
      await tester.pumpWidget(_buildPanelHarness(sink: sink));

      final gesture = await tester.startGesture(tester.getCenter(find.text('⌫')));
      await tester.pump(const Duration(milliseconds: 550));
      final countBeforeCancel = sink.combos.length;
      expect(countBeforeCancel, greaterThanOrEqualTo(3));
      expect(
        _buttonMaterial(tester, 'VK_BACK').color,
        kMacKeyRepeatPressedColor,
      );

      await gesture.cancel();
      await tester.pump();

      expect(_buttonMaterial(tester, 'VK_BACK').color, const Color(0xFF2D313C));
      await tester.pump(const Duration(milliseconds: 1000));
      expect(sink.combos.length, countBeforeCancel);
    });

    testWidgets(
        'small thumb jitter keeps repeating while sliding outside hit-slop cancels immediately',
        (tester) async {
      _configurePhoneViewport(tester);
      final sink = _TestSink();
      await tester.pumpWidget(_buildPanelHarness(sink: sink));

      final backFinder = find.byKey(const ValueKey('mac-kb-repeat-VK_BACK'));
      final backRect = tester.getRect(backFinder);
      final gesture = await tester.startGesture(backRect.center);

      // Small tremor (4px) within bounds keeps repeating cleanly.
      await tester.pump(const Duration(milliseconds: 400));
      expect(sink.combos.length, 2);
      await gesture.moveBy(const Offset(0, -4));
      await tester.pump(const Duration(milliseconds: 150));
      expect(sink.combos.length, 4);

      // Slightly outside edge (8px <= 12px hitSlop) still keeps repeating.
      final drift = backRect.topCenter - const Offset(0, 8);
      expect(backRect.center.dy - drift.dy, greaterThan(kTouchSlop));
      await gesture.moveTo(drift);
      await tester.pump(const Duration(milliseconds: 75));
      expect(sink.combos.length, 5);

      // Slide past hitSlop (> 12px outside edge) -> cancels immediately.
      await gesture.moveTo(Offset(backRect.center.dx, backRect.top - 13));
      await tester.pump();
      final countAfterSlideOut = sink.combos.length;
      expect(_buttonMaterial(tester, 'VK_BACK').color, const Color(0xFF2D313C));

      // Moving back inside without lifting does NOT resume stuck repeat.
      await gesture.moveTo(backRect.center);
      await tester.pump(const Duration(milliseconds: 600));
      expect(sink.combos.length, countAfterSlideOut);

      await gesture.up();
      await tester.pump();
    });

    testWidgets(
        'AppLifecycleState paused and inactive immediately cancel active repeat',
        (tester) async {
      _configurePhoneViewport(tester);
      addTearDown(() {
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      });
      final sink = _TestSink();
      await tester.pumpWidget(_buildPanelHarness(sink: sink));

      // Test AppLifecycleState.paused.
      final g1 = await tester.startGesture(tester.getCenter(find.text('⌫')));
      await tester.pump(const Duration(milliseconds: 550));
      final countBeforePause = sink.combos.length;
      expect(countBeforePause, greaterThanOrEqualTo(3));

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(_buttonMaterial(tester, 'VK_BACK').color, const Color(0xFF2D313C));

      await tester.pump(const Duration(milliseconds: 1000));
      expect(sink.combos.length, countBeforePause);
      await g1.up();
      await tester.pump();

      // Resume and test AppLifecycleState.inactive.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      final g2 = await tester.startGesture(tester.getCenter(find.text('Space')));
      await tester.pump(const Duration(milliseconds: 475));
      final countBeforeInactive = sink.combos.length;
      expect(countBeforeInactive, greaterThan(countBeforePause + 1));

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(
        _buttonMaterial(tester, 'VK_SPACE').color,
        const Color(0xFF2D313C),
      );

      await tester.pump(const Duration(milliseconds: 1000));
      expect(sink.combos.length, countBeforeInactive);
      await g2.up();
      await tester.pump();
    });

    testWidgets(
        'switching MacKeyboardTab.pcKeyboard -> ime mid-repeat stops fires with zero pending timers',
        (tester) async {
      _configurePhoneViewport(tester);
      final sink = _TestSink();
      var activeTab = MacKeyboardTab.pcKeyboard;
      late StateSetter setHostState;

      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return Scaffold(
                bottomNavigationBar: MacKeyboardPanel(
                  activeTab: activeTab,
                  sink: sink,
                  onSelectTab: (tab) => setState(() => activeTab = tab),
                  onClose: () {},
                ),
              );
            },
          ),
        ),
      );

      final gesture = await tester.startGesture(tester.getCenter(find.text('⌫')));
      await tester.pump(const Duration(milliseconds: 550));
      final countBeforeSwitch = sink.combos.length;
      expect(countBeforeSwitch, greaterThanOrEqualTo(3));

      setHostState(() => activeTab = MacKeyboardTab.ime);
      await tester.pump();

      await tester.pump(const Duration(milliseconds: 1000));
      expect(sink.combos.length, countBeforeSwitch);

      await gesture.up();
      await tester.pump();
    });

    testWidgets(
        'unmounting MacKeyboardPanel mid-repeat stops fires cleanly with zero pending timers',
        (tester) async {
      _configurePhoneViewport(tester);
      final sink = _TestSink();
      await tester.pumpWidget(_buildPanelHarness(sink: sink));

      final gesture = await tester.startGesture(tester.getCenter(find.text('⌫')));
      await tester.pump(const Duration(milliseconds: 475));
      final countBeforeUnmount = sink.combos.length;
      expect(countBeforeUnmount, greaterThanOrEqualTo(2));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1000));
      expect(sink.combos.length, countBeforeUnmount);

      await gesture.up();
      await tester.pump();
    });

    testWidgets(
        'didUpdateWidget changing vkName or disabling repeat cancels active repeat immediately',
        (tester) async {
      final fired = <(String, bool)>[];
      var vkName = 'VK_BACK';
      var repeatEnabled = true;
      late StateSetter setHostState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                setHostState = setState;
                return Center(
                  child: SizedBox(
                    width: 80,
                    height: 44,
                    child: MacRepeatableKeyButton(
                      vkName: vkName,
                      profile: macKeyRepeatProfileFor(vkName)!,
                      repeatEnabled: repeatEnabled,
                      onFire: (isRepeat) => fired.add((vkName, isRepeat)),
                      child: const Center(child: Text('Key')),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );

      // 1. Changing vkName mid-hold cancels active repeat.
      final g1 = await tester.startGesture(tester.getCenter(find.text('Key')));
      await tester.pump(const Duration(milliseconds: 475));
      final countBeforeRename = fired.length;
      expect(countBeforeRename, 3);

      setHostState(() => vkName = 'VK_LEFT');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(fired.length, countBeforeRename);
      await g1.up();
      await tester.pump();

      // 2. Disabling repeatEnabled mid-hold cancels active repeat.
      final g2 = await tester.startGesture(tester.getCenter(find.text('Key')));
      await tester.pump(const Duration(milliseconds: 475));
      final countBeforeDisable = fired.length;
      expect(countBeforeDisable, countBeforeRename + 3);

      setHostState(() => repeatEnabled = false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(fired.length, countBeforeDisable);
      await g2.up();
      await tester.pump();
    });

    testWidgets(
        'multi-touch: second pointer down/up on same key does not duplicate or cancel active repeat',
        (tester) async {
      _configurePhoneViewport(tester);
      final sink = _TestSink();
      await tester.pumpWidget(_buildPanelHarness(sink: sink));

      final backCenter = tester.getCenter(find.text('⌫'));
      final finger1 = await tester.startGesture(backCenter, pointer: 10);
      await tester.pump(const Duration(milliseconds: 400));
      expect(sink.combos.length, 2);

      // Second finger touches down and lifts on the same key while finger 1 holds.
      final finger2 = await tester.startGesture(
        backCenter + const Offset(2, 0),
        pointer: 11,
      );
      await tester.pump();
      // Must NOT duplicate press #1 or cancel finger 1!
      expect(sink.combos.length, 2);

      await finger2.up();
      await tester.pump(const Duration(milliseconds: 150));
      // Finger 1 must STILL be repeating smoothly (2 more ticks at 475ms & 550ms).
      expect(sink.combos.length, 4);

      await finger1.up();
      await tester.pump();
      final finalCount = sink.combos.length;
      await tester.pump(const Duration(milliseconds: 500));
      expect(sink.combos.length, finalCount);
    });

    testWidgets(
        'PageView cancels Space on the first horizontal drag inside its bounds',
        (tester) async {
      _configurePhoneViewport(tester);
      final sink = _TestSink();
      await tester.pumpWidget(_buildPanelHarness(sink: sink));

      final spaceCenter = tester.getCenter(find.text('Space'));
      final gesture = await tester.startGesture(spaceCenter);
      await tester.pump();
      // Press #1 fires on pointer down.
      expect(sink.combos, ['VK_SPACE']);

      const move = Offset(-24, 0);
      final space = find.byKey(const ValueKey('mac-kb-repeat-VK_SPACE'));
      expect(tester.getRect(space).contains(spaceCenter + move), isTrue);
      await gesture.moveBy(move);
      await tester.pump(const Duration(milliseconds: 1000));

      // Holding mid-swipe must NOT trigger any repeat fires.
      expect(sink.combos, ['VK_SPACE']);

      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets(
        'Page 2 arrow & Del keys repeat steadily, respecting single-key vs locked combo modifiers',
        (tester) async {
      _configurePhoneViewport(tester);
      final sink = _TestSink();
      await tester.pumpWidget(_buildPanelHarness(sink: sink));
      await _swipeToPage2(tester);

      // 1. Single-key mode (comboMode unchecked): tapping Shift sends standalone
      //    VK_SHIFT without latching, so holding ◀ sends plain VK_LEFT repeats.
      await tester.tap(find.text('Shift'));
      await tester.pump();

      final leftCenter = tester.getCenter(find.text('◀'));
      final g1 = await tester.startGesture(leftCenter);
      await tester.pump(const Duration(milliseconds: 550));
      await g1.up();
      await tester.pump();

      expect(sink.combos, ['VK_SHIFT', 'VK_LEFT', 'VK_LEFT', 'VK_LEFT', 'VK_LEFT']);

      // 2. Locked combo mode + Shift + hold ◀: all ticks preserve Shift+VK_LEFT.
      sink.combos.clear();
      sink.haptics.clear();
      await tester.tap(find.byKey(const ValueKey('mac-kb-combo-toggle')));
      await tester.pump();
      await tester.tap(find.text('Shift'));
      await tester.pump();
      sink.haptics.clear();

      final g2 = await tester.startGesture(leftCenter);
      await tester.pump(const Duration(milliseconds: 550));
      await g2.up();
      await tester.pump();

      expect(
        sink.combos,
        ['Shift+VK_LEFT', 'Shift+VK_LEFT', 'Shift+VK_LEFT', 'Shift+VK_LEFT'],
      );
      expect(sink.haptics, [MacHapticType.selection]);

      // 3. Del key repeats steadily without acceleration.
      sink.combos.clear();
      await tester.tap(find.byKey(const ValueKey('mac-kb-combo-toggle')));
      await tester.pump();

      final delCenter = tester.getCenter(find.text('Del'));
      final g3 = await tester.startGesture(delCenter);
      await tester.pump(const Duration(milliseconds: 475));
      await g3.up();
      await tester.pump();

      expect(sink.combos, ['VK_DELETE', 'VK_DELETE', 'VK_DELETE']);
    });
  });
}
