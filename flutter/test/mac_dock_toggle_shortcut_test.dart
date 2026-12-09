import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_bottom_dock.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _DockShortcutRecordingSink implements MacGestureActionSink {
  final combos = <String>[];
  final hints = <String?>[];
  final haptics = <MacHapticType>[];

  @override
  bool get isCanvasLocked => false;

  @override
  void setCanvasLocked(bool locked) {}

  @override
  bool isBlocked(Offset localPosition) => false;

  @override
  bool isInRemoteRect(Offset localPosition) => true;

  @override
  Future<bool> moveCursorToLocal(Offset localPosition) async => true;

  @override
  Future<void> moveCursorByDelta(Offset delta, {required bool isTouchMode}) async {}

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
    final parts = <String>[
      if (ctrl) 'Ctrl',
      if (alt) 'Alt',
      if (shift) 'Shift',
      if (command) 'Cmd',
      vkName,
    ];
    combos.add(parts.join('+'));
  }

  @override
  void triggerHaptic(MacHapticType type) => haptics.add(type);

  @override
  void showStatusHint(String? message, {bool transient = true}) =>
      hints.add(message);
}

void main() {
  group('MacShortcutDispatcher.toggleDock', () {
    test('sends Option+Command+D with haptic and hint on macOS peer', () async {
      final sink = _DockShortcutRecordingSink();
      final dispatcher = MacShortcutDispatcher(
        sink,
        peerPlatform: kPeerPlatformMacOS,
      );

      await dispatcher.toggleDock();

      expect(sink.combos, ['Alt+Cmd+VK_D']);
      expect(sink.haptics, [MacHapticType.light]);
      expect(sink.hints, ['程序坞 ⌥⌘D']);
    });

    test('is a safe no-op on non-macOS peers (Windows, Linux, Android, empty)',
        () async {
      for (final platform in [
        kPeerPlatformWindows,
        kPeerPlatformLinux,
        kPeerPlatformAndroid,
        '',
      ]) {
        final sink = _DockShortcutRecordingSink();
        final dispatcher = MacShortcutDispatcher(sink, peerPlatform: platform);

        await dispatcher.toggleDock();

        expect(sink.combos, isEmpty);
        expect(sink.haptics, isEmpty);
        expect(sink.hints, isEmpty);
      }
    });
  });

  group('showMacActionDrawer Dock toggle shortcut', () {
    testWidgets('shows 程序坞 on macOS peer, closes drawer, and sends Alt+Cmd+VK_D',
        (tester) async {
      final sink = _DockShortcutRecordingSink();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () {
                  showMacActionDrawer(
                    context: context,
                    sink: sink,
                    sessionState: const MacActionDrawerSessionState(
                      peerPlatform: kPeerPlatformMacOS,
                    ),
                    initialPage: MacActionDrawerPage.shortcuts,
                    onToggleMute: () {},
                    onToggleLandscapeHandleSide: () {},
                    onOpenDisplayOptions: () {},
                    onOpenMoreActions: () {},
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('drawer-page-shortcuts')), findsOneWidget);
      final dockBtn = find.text('程序坞');
      expect(dockBtn, findsOneWidget);

      await tester.tap(dockBtn);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('drawer-page-shortcuts')), findsNothing);
      expect(sink.combos, ['Alt+Cmd+VK_D']);
      expect(sink.hints, ['程序坞 ⌥⌘D']);
    });

    testWidgets('hides 程序坞 on non-macOS peers (Windows, Linux, Android, empty)',
        (tester) async {
      for (final platform in [
        kPeerPlatformWindows,
        kPeerPlatformLinux,
        kPeerPlatformAndroid,
        '',
      ]) {
        final sink = _DockShortcutRecordingSink();

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () {
                    showMacActionDrawer(
                      context: context,
                      sink: sink,
                      sessionState: MacActionDrawerSessionState(
                        peerPlatform: platform,
                      ),
                      initialPage: MacActionDrawerPage.shortcuts,
                      onToggleMute: () {},
                      onToggleLandscapeHandleSide: () {},
                      onOpenDisplayOptions: () {},
                      onOpenMoreActions: () {},
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        expect(
            find.byKey(const ValueKey('drawer-page-shortcuts')), findsOneWidget);
        expect(find.text('程序坞'), findsNothing);

        Navigator.of(tester.element(find.byKey(const ValueKey('drawer-page-shortcuts')))).pop();
        await tester.pumpAndSettle();
      }
    });
  });
}
