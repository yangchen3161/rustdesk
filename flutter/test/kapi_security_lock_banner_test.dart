import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('KapiSecurityLockBanner', () {
    testWidgets(
        'renders prominent locked card, prevents double-click during auth, unlocks, and supports re-lock',
        (tester) async {
      var locked = true;
      var authCalls = 0;
      final authCompleter = Completer<bool>();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => KapiSecurityLockBanner(
                locked: locked,
                showUnlockedBar: true,
                isZh: true,
                onAuthenticate: () {
                  authCalls++;
                  return authCompleter.future;
                },
                onUnlocked: () => setState(() => locked = false),
                onRelock: () => setState(() => locked = true),
              ),
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('desktop_safety_lock_banner')), findsOneWidget);
      expect(find.text('安全设置已锁定'), findsOneWidget);
      final unlockBtn = find.byKey(const Key('desktop_safety_unlock_btn'));
      expect(unlockBtn, findsOneWidget);
      expect(find.text('解锁设置'), findsOneWidget);

      // First tap enters authenticating state; second tap while pending is ignored.
      await tester.tap(unlockBtn);
      await tester.pump();
      expect(authCalls, 1);
      expect(find.text('验证中…'), findsOneWidget);

      await tester.tap(unlockBtn, warnIfMissed: false);
      await tester.pump();
      expect(authCalls, 1);

      // Auth succeeds -> transitions to compact unlocked confirmation bar with re-lock.
      authCompleter.complete(true);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('desktop_safety_lock_banner')), findsNothing);
      expect(find.byKey(const Key('desktop_safety_unlocked_bar')), findsOneWidget);
      expect(find.text('安全设置已解锁，可直接修改下方配置'), findsOneWidget);

      // Re-lock transitions back to the locked amber card.
      await tester.tap(find.byKey(const Key('desktop_safety_relock_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('desktop_safety_lock_banner')), findsOneWidget);
      expect(find.byKey(const Key('desktop_safety_unlocked_bar')), findsNothing);
    });

    testWidgets('stays locked when authentication returns false', (tester) async {
      var unlockedCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KapiSecurityLockBanner(
              locked: true,
              showUnlockedBar: true,
              isZh: false,
              onAuthenticate: () async => false,
              onUnlocked: () => unlockedCount++,
            ),
          ),
        ),
      );

      expect(find.text('Security settings are locked'), findsOneWidget);
      await tester.tap(find.byKey(const Key('desktop_safety_unlock_btn')));
      await tester.pumpAndSettle();

      expect(unlockedCount, 0);
      expect(find.byKey(const Key('desktop_safety_lock_banner')), findsOneWidget);
      expect(find.text('Unlock'), findsOneWidget);
    });

    testWidgets('renders cleanly across light/dark themes and narrow widths without overflow',
        (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        for (final width in [440.0, 580.0, 900.0]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(brightness: brightness),
              home: Scaffold(
                body: SizedBox(
                  width: width,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      KapiSecurityLockBanner(
                        locked: true,
                        highlighted: width == 440.0,
                        isZh: true,
                        onUnlocked: () {},
                      ),
                      const SizedBox(height: 8),
                      KapiSecurityLockBanner(
                        locked: false,
                        showUnlockedBar: true,
                        isZh: true,
                        onUnlocked: () {},
                        onRelock: () {},
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
        }
      }
    });

    testWidgets(
        'caps banner width to 540px even under tight full-width parent constraints (Container / ListView)',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 900,
              height: 400,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: double.infinity,
                    child: KapiSecurityLockBanner(
                      locked: true,
                      isZh: true,
                      onUnlocked: () {},
                    ),
                  ),
                  const SizedBox(height: 12),
                  Expanded(
                    child: ListView(
                      children: [
                        KapiSecurityLockBanner(
                          locked: false,
                          showUnlockedBar: true,
                          isZh: true,
                          onUnlocked: () {},
                          onRelock: () {},
                        ),
                      ],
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

      final lockedSize =
          tester.getSize(find.byKey(const Key('desktop_safety_lock_banner')));
      expect(lockedSize.width, 540.0);

      final unlockedSize =
          tester.getSize(find.byKey(const Key('desktop_safety_unlocked_bar')));
      expect(unlockedSize.width, 540.0);
    });
  });

  group('KapiSafetyLayout locked-tap callback', () {
    testWidgets(
        'tapping locked primary content notifies onLockedTap without firing child button, while advanced toggle stays interactive',
        (tester) async {
      var lockedTapCount = 0;
      var primaryPressed = 0;
      var expanded = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => KapiSafetyLayout(
                locked: true,
                lockBanner: const SizedBox.shrink(),
                onLockedTap: () => lockedTapCount++,
                primaryChildren: [
                  ElevatedButton(
                    key: const Key('primary_dummy_btn'),
                    onPressed: () => primaryPressed++,
                    child: const Text('Primary Action'),
                  ),
                ],
                advancedTitle: '高级安全设置',
                advancedExpanded: expanded,
                onToggleAdvanced: () => setState(() => expanded = !expanded),
                advancedChildrenBuilder: () => const [
                  Text('Advanced Item'),
                ],
              ),
            ),
          ),
        ),
      );

      await tester.tap(
        find.byKey(const Key('primary_dummy_btn')),
        warnIfMissed: false,
      );
      await tester.pump();
      expect(primaryPressed, 0);
      expect(lockedTapCount, 1);

      // Toggling advanced section while locked stays interactive and does NOT trigger onLockedTap.
      await tester.tap(find.byKey(const Key('desktop_safety_advanced_toggle')));
      await tester.pumpAndSettle();
      expect(expanded, isTrue);
      expect(find.text('Advanced Item'), findsOneWidget);
      expect(lockedTapCount, 1);
    });
  });
}
