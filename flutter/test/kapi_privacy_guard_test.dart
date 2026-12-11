import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' as common;
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/mobile/gestures/mac_bottom_dock.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/models/kapi_privacy_guard.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

class _NoopMacSink extends Fake implements MacGestureActionSink {
  @override
  bool get isCanvasLocked => false;

  @override
  void triggerHaptic(MacHapticType type) {}
}

class _TranslateFakeBinding extends Fake implements RustdeskImpl {
  @override
  String translate({required String name, required String locale, hint}) {
    const zh = {
      'Password Required': '需要密码',
      'verify_rustdesk_password_tip': '验证 RustDesk 密码',
      'Password': '密码',
      'Enter your password': '请输入密码',
      'Remember password': '记住密码',
      'Wrong Password': '密码错误',
      'Empty Password': '密码不能为空',
      'Cancel': '取消',
      'OK': '确认',
      'Login': '登录',
    };
    return zh[name] ?? name;
  }

  @override
  String mainGetLocalOption({required String key, hint}) => '';

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  Future<String> mainGetOption({required String key, dynamic hint}) async => '';

  @override
  Future<bool> optionSynced({dynamic hint}) async => true;

  @override
  bool mainIsOptionFixed({required String key, dynamic hint}) => false;

  @override
  bool isDisableAb({dynamic hint}) => true;

  @override
  bool isDisableGroupPanel({dynamic hint}) => true;

  @override
  bool isDisableAccount({dynamic hint}) => true;

  @override
  Future<void> mainLoadRecentPeers({dynamic hint}) async {}
}

void main() {
  setUpAll(() {
    platformFFI.setBindingForTesting(_TranslateFakeBinding());
  });

  group('KapiPrivacyGuard model & settings card', () {
    testWidgets(
        'defaults Auto Privacy Guard ON with wallpaper & hotkey, skips Keychain reads when turned OFF, picks/resets custom wallpaper, and verifies/clears Keychain password',
        (tester) async {
      final options = <String, String>{};
      var keychainHasPassword = false;
      var keychainReads = 0;
      String? storedPassword;
      String? pickedWallpaper = '/Users/me/Pictures/office-bg.png';

      final bindings = KapiPrivacyGuardBindings(
        getOptionSync: (key) {
          if (key == kOptionKapiAutoUnlockPasswordSet) {
            keychainReads++;
            return keychainHasPassword ? 'Y' : '';
          }
          if (key == kOptionKapiAutoUnlockPassword) {
            return '';
          }
          return options[key] ?? '';
        },
        setOption: (key, value) async {
          if (key == kOptionKapiAutoUnlockPassword) {
            if (value.isEmpty) {
              keychainHasPassword = false;
              storedPassword = null;
              options[kOptionKapiAutoUnlockEnabled] = '';
              return;
            }
            if (value != 'correct-mac-pw') {
              throw Exception('Invalid macOS login password');
            }
            keychainHasPassword = true;
            storedPassword = value;
            return;
          }
          if (key == kOptionKapiAutoUnlockEnabled &&
              value == 'Y' &&
              !keychainHasPassword) {
            throw Exception('Auto-unlock password not configured');
          }
          options[key] = value;
        },
        pickWallpaperPath: () async => pickedWallpaper,
      );

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => SingleChildScrollView(
              child: KapiPrivacyGuardCard(
                isZh: true,
                locked: false,
                showAutoUnlockControls: true,
                bindings: bindings,
                onChanged: () => setState(() {}),
              ),
            ),
          ),
        ),
      ));

      // Auto Privacy Guard defaults ON -> wallpaper preset gallery, hotkey, and auto-unlock are visible.
      expect(find.byKey(const Key('desktop_safety_privacy_guard')),
          findsOneWidget);
      expect(find.byKey(const Key('desktop_safety_mode_wallpaper')),
          findsOneWidget);
      for (final preset in kKapiPrivacyBuiltInWallpaperPresets) {
        expect(find.byKey(Key('desktop_safety_preset_$preset')), findsOneWidget);
      }
      expect(find.text('默认守护'), findsOneWidget);
      expect(find.text('咔皮值班'), findsOneWidget);
      expect(find.text('翻页时钟'), findsOneWidget);
      expect(find.text('⌃⌥⌘P'), findsOneWidget);
      expect(
          find.byKey(const Key('desktop_safety_auto_unlock')), findsOneWidget);
      expect(find.byKey(const Key('desktop_safety_auto_unlock_box')),
          findsOneWidget);
      expect(find.text('未配置本机密码'), findsOneWidget);
      // Lock-screen auto-unlock box is promoted above the wallpaper gallery so
      // users see it immediately without scrolling.
      final autoUnlockY = tester
          .getTopLeft(find.byKey(const Key('desktop_safety_auto_unlock_box')))
          .dy;
      final wallpaperModeY = tester
          .getTopLeft(find.byKey(const Key('desktop_safety_mode_wallpaper')))
          .dy;
      expect(autoUnlockY, lessThan(wallpaperModeY));

      // Select a built-in vector preset (e.g. capy).
      await tester.tap(find.byKey(const Key('desktop_safety_preset_capy')));
      await tester.pumpAndSettle();
      expect(options[kOptionKapiPrivacyWallpaperPreset],
          kKapiPrivacyWallpaperPresetCapy);

      // Pick a custom wallpaper image -> sets path + custom preset and displays thumbnail tile.
      await tester.ensureVisible(
          find.byKey(const Key('desktop_safety_wallpaper_pick_btn')));
      await tester
          .tap(find.byKey(const Key('desktop_safety_wallpaper_pick_btn')));
      await tester.pumpAndSettle();
      expect(options[kOptionKapiPrivacyWallpaperPath],
          '/Users/me/Pictures/office-bg.png');
      expect(options[kOptionKapiPrivacyWallpaperPreset],
          kKapiPrivacyWallpaperPresetCustom);
      expect(find.byKey(const Key('desktop_safety_preset_custom')),
          findsOneWidget);
      expect(find.text('office-bg.png'), findsOneWidget);
      expect(find.byKey(const Key('desktop_safety_wallpaper_reset_btn')),
          findsOneWidget);

      // Reset custom wallpaper -> clears path and reverts preset to default.
      await tester.ensureVisible(
          find.byKey(const Key('desktop_safety_wallpaper_reset_btn')));
      await tester
          .tap(find.byKey(const Key('desktop_safety_wallpaper_reset_btn')));
      await tester.pumpAndSettle();
      expect(options[kOptionKapiPrivacyWallpaperPath], '');
      expect(options[kOptionKapiPrivacyWallpaperPreset],
          kKapiPrivacyWallpaperPresetDefault);
      expect(find.byKey(const Key('desktop_safety_preset_custom')),
          findsNothing);

      // Switch shield style to pure black screen -> hides wallpaper gallery.
      await tester.ensureVisible(
          find.byKey(const Key('desktop_safety_mode_black')));
      await tester.tap(find.byKey(const Key('desktop_safety_mode_black')));
      await tester.pumpAndSettle();
      expect(options[kOptionKapiPrivacyDisplayMode],
          kKapiPrivacyDisplayModeBlack);
      expect(find.byKey(const Key('desktop_safety_wallpaper_row')),
          findsNothing);

      // Switch back to wallpaper gallery.
      await tester.tap(find.byKey(const Key('desktop_safety_mode_wallpaper')));
      await tester.pumpAndSettle();
      expect(options[kOptionKapiPrivacyDisplayMode],
          kKapiPrivacyDisplayModeWallpaper);
      expect(find.byKey(const Key('desktop_safety_wallpaper_row')),
          findsOneWidget);

      // Change exit hotkey preset.
      await tester.ensureVisible(
          find.byKey(const Key('desktop_safety_exit_hotkey_dropdown')));
      await tester
          .tap(find.byKey(const Key('desktop_safety_exit_hotkey_dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('⌃⌥⌘X').last);
      await tester.pumpAndSettle();
      expect(options[kOptionKapiPrivacyExitHotkey],
          kKapiPrivacyExitHotkeyCtrlOptCmdX);

      // Turning Auto Privacy Guard OFF writes 'N', hides sub-controls, and stops Keychain reads.
      final readsBeforeOff = keychainReads;
      await tester.ensureVisible(
          find.byKey(const Key('desktop_safety_privacy_guard')));
      await tester.tap(find.byKey(const Key('desktop_safety_privacy_guard')));
      await tester.pumpAndSettle();
      expect(options[kOptionKapiPrivacyGuard], 'N');
      expect(find.byKey(const Key('desktop_safety_auto_unlock')), findsNothing);
      expect(find.byKey(const Key('desktop_safety_wallpaper_row')),
          findsNothing);
      expect(keychainReads, readsBeforeOff);

      // Turn Auto Privacy Guard back ON -> writes 'Y' and restores sub-controls.
      await tester.tap(find.byKey(const Key('desktop_safety_privacy_guard')));
      await tester.pumpAndSettle();
      expect(options[kOptionKapiPrivacyGuard], 'Y');
      expect(
          find.byKey(const Key('desktop_safety_auto_unlock')), findsOneWidget);

      // Enabling auto-unlock without Keychain password opens setup dialog immediately.
      await tester
          .ensureVisible(find.byKey(const Key('desktop_safety_auto_unlock')));
      await tester.tap(find.byKey(const Key('desktop_safety_auto_unlock')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_auto_unlock_password_dialog')),
          findsOneWidget);

      // Wrong password shows inline error and keeps dialog open without saving.
      await tester.enterText(
          find.byKey(const Key('kapi_auto_unlock_password_input')), 'wrong-pw');
      await tester
          .tap(find.byKey(const Key('kapi_auto_unlock_password_save_btn')));
      await tester.pumpAndSettle();
      expect(find.text('Mac 登录密码不正确，请重新输入'), findsOneWidget);
      expect(keychainHasPassword, isFalse);

      // Correct password verifies, saves to Keychain, closes dialog, and turns ON auto-unlock.
      await tester.enterText(
          find.byKey(const Key('kapi_auto_unlock_password_input')),
          'correct-mac-pw');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('kapi_auto_unlock_password_dialog')),
          findsNothing);
      expect(keychainHasPassword, isTrue);
      expect(storedPassword, 'correct-mac-pw');
      expect(options[kOptionKapiAutoUnlockEnabled], 'Y');
      expect(find.text('已存入本机钥匙串'), findsOneWidget);

      // Clearing removes Keychain password and disables auto-unlock cleanly.
      await tester.ensureVisible(
          find.byKey(const Key('desktop_safety_auto_unlock_clear_btn')));
      await tester
          .tap(find.byKey(const Key('desktop_safety_auto_unlock_clear_btn')));
      await tester.pumpAndSettle();
      expect(keychainHasPassword, isFalse);
      expect(storedPassword, isNull);
      expect(options[kOptionKapiAutoUnlockEnabled], '');
      expect(find.text('未配置本机密码'), findsOneWidget);
    });

    testWidgets(
        'KapiPrivacyGuardCard disables all interactive controls when locked',
        (tester) async {
      var setCalls = 0;
      var pickCalls = 0;
      final bindings = KapiPrivacyGuardBindings(
        getOptionSync: (key) => key == kOptionKapiPrivacyWallpaperPath
            ? '/tmp/bg.png'
            : (key == kOptionKapiPrivacyWallpaperPreset
                ? kKapiPrivacyWallpaperPresetCustom
                : (key == kOptionKapiPrivacyDisplayMode
                    ? kKapiPrivacyDisplayModeWallpaper
                    : (key == kOptionKapiPrivacyExitHotkey
                        ? kKapiPrivacyExitHotkeyCtrlOptCmdP
                        : 'Y'))),
        setOption: (_, __) async => setCalls++,
        pickWallpaperPath: () async {
          pickCalls++;
          return '/tmp/other.png';
        },
      );
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: KapiPrivacyGuardCard(
              isZh: true,
              locked: true,
              showAutoUnlockControls: true,
              bindings: bindings,
            ),
          ),
        ),
      ));
      for (final key in const [
        Key('desktop_safety_privacy_guard'),
        Key('desktop_safety_mode_black'),
        Key('desktop_safety_preset_clock'),
        Key('desktop_safety_preset_custom'),
        Key('desktop_safety_wallpaper_pick_btn'),
        Key('desktop_safety_wallpaper_reset_btn'),
        Key('desktop_safety_auto_unlock'),
        Key('desktop_safety_auto_unlock_config_btn'),
        Key('desktop_safety_auto_unlock_clear_btn'),
      ]) {
        await tester.ensureVisible(find.byKey(key));
        await tester.tap(find.byKey(key));
      }
      await tester.pumpAndSettle();
      final hotkeyDropdown = tester.widget<DropdownButton<String>>(
        find.byKey(const Key('desktop_safety_exit_hotkey_dropdown')),
      );
      expect(hotkeyDropdown.onChanged, isNull);
      expect(setCalls, 0);
      expect(pickCalls, 0);
      expect(find.byKey(const Key('kapi_auto_unlock_password_dialog')),
          findsNothing);
    });

    test('getKapiPrivacyWallpaperPreset legacy fallback and English labels', () {
      KapiPrivacyGuardBindings fakeBindings(Map<String, String> map) =>
          KapiPrivacyGuardBindings(
            getOptionSync: (k) => map[k] ?? '',
            setOption: (_, __) async {},
          );

      expect(getKapiPrivacyWallpaperPreset(bindings: fakeBindings({})),
          kKapiPrivacyWallpaperPresetDefault);
      expect(
          getKapiPrivacyWallpaperPreset(
            bindings: fakeBindings({
              kOptionKapiPrivacyWallpaperPath: '/tmp/legacy.png',
            }),
          ),
          kKapiPrivacyWallpaperPresetCustom);
      expect(
          getKapiPrivacyWallpaperPreset(
            bindings: fakeBindings({
              kOptionKapiPrivacyWallpaperPreset:
                  kKapiPrivacyWallpaperPresetCustom,
            }),
          ),
          kKapiPrivacyWallpaperPresetDefault);
      expect(
          getKapiPrivacyWallpaperPreset(
            bindings: fakeBindings({
              kOptionKapiPrivacyWallpaperPreset: 'unknown-preset',
            }),
          ),
          kKapiPrivacyWallpaperPresetDefault);

      expect(
          formatKapiWallpaperPresetLabel(kKapiPrivacyWallpaperPresetDefault,
              isZh: false),
          'Default');
      expect(
          formatKapiWallpaperPresetLabel(kKapiPrivacyWallpaperPresetUpdate,
              isZh: false),
          'Updating');
      expect(
          formatKapiWallpaperPresetLabel(kKapiPrivacyWallpaperPresetTerminal,
              isZh: false),
          'Build Log');
      expect(
          formatKapiWallpaperPresetLabel(kKapiPrivacyWallpaperPresetCapy,
              isZh: false),
          'Capy Duty');
      expect(
          formatKapiWallpaperPresetLabel(kKapiPrivacyWallpaperPresetClock,
              isZh: false),
          'Flip Clock');
      expect(
          formatKapiWallpaperPresetLabel(kKapiPrivacyWallpaperPresetAurora,
              isZh: false),
          'Aurora');
      expect(
          formatKapiWallpaperPresetLabel(kKapiPrivacyWallpaperPresetCustom,
              isZh: false),
          'Local Image');

      expect(
          formatKapiRemoteToastMessage(kKapiAutoUnlockFailedToastCode,
              isZh: true),
          contains('自动解锁未生效'));
      expect(
          formatKapiRemoteToastMessage(kKapiAutoUnlockFailedToastCode,
              isZh: false),
          contains('Auto-unlock failed'));
      expect(
          formatKapiRemoteToastMessage(kKapiAutoUnlockCooldownToastCode,
              isZh: true),
          contains('冷却'));
      expect(
          formatKapiRemoteToastMessage(kKapiAutoUnlockCooldownToastCode,
              isZh: false),
          contains('cooling down'));
      expect(formatKapiRemoteToastMessage('unknown', isZh: true), isEmpty);
    });

    testWidgets(
        'clearing saved custom image preserves active built-in preset and rolls back partial write errors',
        (tester) async {
      final options = <String, String>{
        kOptionKapiPrivacyWallpaperPath: '/Users/me/Pictures/old.png',
        kOptionKapiPrivacyWallpaperPreset: kKapiPrivacyWallpaperPresetCapy,
      };
      var failPresetWrite = true;
      String? lastError;

      final bindings = KapiPrivacyGuardBindings(
        getOptionSync: (key) => options[key] ?? '',
        setOption: (key, value) async {
          if (key == kOptionKapiPrivacyWallpaperPreset && failPresetWrite) {
            throw Exception('host is unavailable');
          }
          options[key] = value;
        },
        pickWallpaperPath: () async => '/Users/me/Pictures/new.png',
      );

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => SingleChildScrollView(
              child: KapiPrivacyGuardCard(
                isZh: true,
                locked: false,
                showAutoUnlockControls: true,
                bindings: bindings,
                onChanged: () => setState(() {}),
                onError: (msg) => lastError = msg,
              ),
            ),
          ),
        ),
      ));

      // Picking a new image when preset write fails rolls back path to old.png and reports error.
      await tester.ensureVisible(
          find.byKey(const Key('desktop_safety_wallpaper_pick_btn')));
      await tester
          .tap(find.byKey(const Key('desktop_safety_wallpaper_pick_btn')));
      await tester.pumpAndSettle();
      expect(options[kOptionKapiPrivacyWallpaperPath],
          '/Users/me/Pictures/old.png');
      expect(options[kOptionKapiPrivacyWallpaperPreset],
          kKapiPrivacyWallpaperPresetCapy);
      expect(lastError, '服务暂不可用，设置未生效');

      // Clearing saved custom image while built-in preset 'capy' is selected keeps 'capy'.
      failPresetWrite = false;
      await tester.ensureVisible(
          find.byKey(const Key('desktop_safety_wallpaper_reset_btn')));
      await tester
          .tap(find.byKey(const Key('desktop_safety_wallpaper_reset_btn')));
      await tester.pumpAndSettle();
      expect(options[kOptionKapiPrivacyWallpaperPath], '');
      expect(options[kOptionKapiPrivacyWallpaperPreset],
          kKapiPrivacyWallpaperPresetCapy);
      expect(find.byKey(const Key('desktop_safety_preset_custom')),
          findsNothing);
    });

    testWidgets(
        'MacActionDrawer exposes top 1-tap 解除防窥 / 开启防窥 function button',
        (tester) async {
      var toggleCalls = 0;
      final sink = _NoopMacSink();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () => showMacActionDrawer(
                context: context,
                sink: sink,
                sessionState: const MacActionDrawerSessionState(
                  supportsPrivacyMode: true,
                  isPrivacyModeOn: true,
                ),
                onToggleMute: () {},
                onToggleLandscapeHandleSide: () {},
                onOpenDisplayOptions: () {},
                onOpenMoreActions: () {},
                onTogglePrivacyMode: () => toggleCalls++,
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('drawer-quick-privacy')), findsOneWidget);
      expect(find.text('解除防窥'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('drawer-quick-privacy')));
      await tester.pumpAndSettle();
      expect(toggleCalls, 1);
      expect(find.text('开启防窥'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('drawer-quick-privacy')));
      await tester.pumpAndSettle();
      expect(toggleCalls, 2);
      expect(find.text('解除防窥'), findsOneWidget);
    });

    testWidgets(
        'MacActionDrawer tracks live privacy state without optimistic inversion and respects view-only',
        (tester) async {
      final privacyOn = ValueNotifier<bool>(true);
      final viewOnly = ValueNotifier<bool>(false);
      addTearDown(privacyOn.dispose);
      addTearDown(viewOnly.dispose);
      var toggleCalls = 0;
      final sink = _NoopMacSink();

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () => showMacActionDrawer(
                context: context,
                sink: sink,
                monitorListenable: viewOnly,
                privacyListenable: privacyOn,
                readPrivacyModeOn: () => privacyOn.value,
                readSupportsPrivacyMode: () => true,
                readViewOnly: () => viewOnly.value,
                sessionState: const MacActionDrawerSessionState(
                  supportsPrivacyMode: true,
                  isPrivacyModeOn: true,
                ),
                onToggleMute: () {},
                onToggleLandscapeHandleSide: () {},
                onOpenDisplayOptions: () {},
                onOpenMoreActions: () {},
                onTogglePrivacyMode: () => toggleCalls++,
              ),
              child: const Text('OpenLive'),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('OpenLive'));
      await tester.pumpAndSettle();
      expect(find.text('解除防窥'), findsOneWidget);

      // Simulate shared-session denial: tapping triggers request, host keeps privacy ON,
      // UI MUST remain 解除防窥 instead of optimistically flipping to 开启防窥.
      await tester.tap(find.byKey(const ValueKey('drawer-quick-privacy')));
      await tester.pumpAndSettle();
      expect(toggleCalls, 1);
      expect(find.text('解除防窥'), findsOneWidget);

      // Simulate host local hotkey exit (OffByPeer): drawer updates live to 开启防窥.
      privacyOn.value = false;
      await tester.pumpAndSettle();
      expect(find.text('开启防窥'), findsOneWidget);

      // Simulate view-only mode: tap is disabled and does not invoke callback.
      viewOnly.value = true;
      await tester.pumpAndSettle();
      expect(find.text('仅观看'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('drawer-quick-privacy')));
      await tester.pumpAndSettle();
      expect(toggleCalls, 1);
    });

    test('formatKapiAutoUnlockError maps native error codes and non-password errors cleanly',
        () {
      expect(
        formatKapiAutoUnlockError(Exception('Invalid macOS login password'),
            isZh: true),
        'Mac 登录密码不正确，请重新输入',
      );
      expect(
        formatKapiAutoUnlockError(Exception('Invalid macOS login password'),
            isZh: false),
        'Incorrect macOS login password',
      );
      expect(
        formatKapiAutoUnlockError(
            Exception('Failed to store password in macOS Keychain'),
            isZh: true),
        '写入本机钥匙串失败，请检查系统权限',
      );
      expect(
        formatKapiAutoUnlockError(
            Exception('The host is unavailable; security settings were not changed'),
            isZh: true,
            isPasswordVerification: false),
        '服务暂不可用，设置未生效',
      );
      expect(
        formatKapiAutoUnlockError(
            Exception('unexpected ipc error'),
            isZh: true,
            isPasswordVerification: false),
        '设置更新失败，请重试',
      );
    });
  });

  group('Seamless password prompt UX', () {
    test('defaults remember password to true and formats inline wrong-password errors without RustDesk leaks',
        () {
      expect(kKapiDefaultRememberPassword, isTrue);
      expect(
        resolveKapiWrongPasswordError(
          'Wrong Password',
          'Do you want to enter again?',
          translateFn: (k) => k == 'Wrong Password' ? '密码错误' : k,
          brandName: 'KapiDesk',
        ),
        '密码错误',
      );
      expect(
        resolveKapiWrongPasswordError(
          'Verify RustDesk Password',
          '',
          translateFn: (k) => k,
          brandName: 'KapiDesk',
        ),
        'Verify KapiDesk Password',
      );
    });

    testWidgets(
        'KapiConnectPasswordDialog shows inline wrong-password error, retains focus across first keystroke, submits once with remember=true, and disposes cleanly on external unmount',
        (tester) async {
      final submissions = <(String, bool)>[];

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: buildKapiConnectPasswordAlertDialog(
            requirePassword: true,
            initialPasswordError: '密码错误',
            brandName: 'KapiDesk',
            onCancel: () {},
            onSubmit: ({
              required String osUsername,
              required String osPassword,
              required String password,
              required bool rememberPassword,
            }) {
              submissions.add((password, rememberPassword));
            },
          ),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 80));

      // Shows branded prompt (no RustDesk leak) + inline wrong-password error + Remember checked by default.
      expect(find.text('验证 KapiDesk 密码'), findsOneWidget);
      expect(find.text('密码错误'), findsOneWidget);
      final checkbox = tester.widget<CheckboxListTile>(
          find.byType(CheckboxListTile));
      expect(checkbox.value, isTrue);

      // Submitting empty shows inline error without calling onSubmit.
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(find.text('密码不能为空'), findsOneWidget);
      expect(submissions, isEmpty);

      // Typing first character clears inline error WITHOUT losing focus (FocusScopeNode stays intact).
      final textFieldFinder = find.byType(TextField);
      await tester.tap(textFieldFinder);
      await tester.pump();
      await tester.enterText(textFieldFinder, 'a');
      await tester.pump();
      expect(find.text('密码不能为空'), findsNothing);
      final editable =
          tester.widget<EditableText>(find.byType(EditableText));
      expect(editable.focusNode.hasFocus, isTrue);

      // Rebuilding the outer builder (e.g. OS theme switch in OverlayDialogManager)
      // must preserve typed text and keep the OK submit callback working.
      await tester.enterText(textFieldFinder, 'secret-123');
      await tester.pump();
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: buildKapiConnectPasswordAlertDialog(
            requirePassword: true,
            initialPasswordError: '密码错误',
            brandName: 'KapiDesk',
            onCancel: () {},
            onSubmit: ({
              required String osUsername,
              required String osPassword,
              required String password,
              required bool rememberPassword,
            }) {
              submissions.add((password, rememberPassword));
            },
          ),
        ),
      ));
      await tester.pump();
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'secret-123',
      );
      expect(find.text('密码错误'), findsNothing);

      // OK button + Done + Enter submits exactly ONCE (one-shot guard prevents duplicate submit).
      await tester.tap(find.text('确认'));
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(submissions, [('secret-123', true)]);

      // External unmount disposes controllers and notifiers with zero errors.
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'handleMsgBox kapi-toast displays non-blocking toast without interrupting silentResumeReconnecting',
        (tester) async {
      final prevIsTest = common.isTest;
      common.isTest = true;
      addTearDown(() => common.isTest = prevIsTest);

      final sessionId = const Uuid().v4obj();
      final ffi = FFI(sessionId);
      ffi.ffiModel.silentResumeReconnecting.value = true;
      await tester.pumpWidget(MaterialApp(
        navigatorKey: common.globalKey,
        theme: common.MyTheme.lightTheme,
        home: const Scaffold(body: SizedBox.shrink()),
      ));

      ffi.ffiModel.handleMsgBox(
        {
          'type': 'kapi-toast',
          'title': '',
          'text': kKapiAutoUnlockFailedToastCode,
          'link': '',
        },
        sessionId,
        'mac-123',
      );
      await tester.pump();

      expect(ffi.ffiModel.silentResumeReconnecting.value, isTrue);
      expect(find.text('自动解锁未生效，请手动输入密码'), findsOneWidget);

      await tester.pump(const Duration(seconds: 4));
      expect(find.text('自动解锁未生效，请手动输入密码'), findsNothing);
      expect(ffi.ffiModel.silentResumeReconnecting.value, isTrue);
    });

    test('isKapiPrivacyLockOnExitEnabled defaults to OFF and persists Y/N',
        () async {
      final opts = <String, String>{};
      final bindings = KapiPrivacyGuardBindings(
        getOptionSync: (k) => opts[k] ?? '',
        setOption: (k, v) async => opts[k] = v,
      );

      expect(isKapiPrivacyLockOnExitEnabled(bindings: bindings), isFalse);
      await setKapiPrivacyLockOnExitEnabled(true, bindings: bindings);
      expect(opts[kOptionKapiPrivacyLockOnExit], 'Y');
      expect(isKapiPrivacyLockOnExitEnabled(bindings: bindings), isTrue);

      await setKapiPrivacyLockOnExitEnabled(false, bindings: bindings);
      expect(opts[kOptionKapiPrivacyLockOnExit], 'N');
      expect(isKapiPrivacyLockOnExitEnabled(bindings: bindings), isFalse);
    });

    testWidgets(
        'KapiPrivacyGuardCard toggles privacy lock-on-exit checkbox (default off) and hides it when guard is off',
        (tester) async {
      final opts = <String, String>{};
      final bindings = KapiPrivacyGuardBindings(
        getOptionSync: (k) => opts[k] ?? '',
        setOption: (k, v) async => opts[k] = v,
      );

      late StateSetter hostSetState;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              hostSetState = setState;
              return SingleChildScrollView(
                child: KapiPrivacyGuardCard(
                  isZh: true,
                  locked: false,
                  showAutoUnlockControls: true,
                  bindings: bindings,
                  onChanged: () => hostSetState(() {}),
                ),
              );
            },
          ),
        ),
      ));

      final lockTile =
          find.byKey(const Key('desktop_safety_privacy_lock_on_exit'));
      expect(lockTile, findsOneWidget);
      expect(tester.widget<CheckboxListTile>(lockTile).value, isFalse);
      expect(find.text('防窥退出时自动锁屏'), findsOneWidget);
      expect(find.textContaining('直接撤除防窥画面并恢复桌面'), findsOneWidget);

      await tester.tap(lockTile);
      await tester.pumpAndSettle();
      expect(opts[kOptionKapiPrivacyLockOnExit], 'Y');
      expect(tester.widget<CheckboxListTile>(lockTile).value, isTrue);

      await tester.tap(lockTile);
      await tester.pumpAndSettle();
      expect(opts[kOptionKapiPrivacyLockOnExit], 'N');
      expect(tester.widget<CheckboxListTile>(lockTile).value, isFalse);

      // Disabling Auto Privacy Guard hides lock-on-exit child toggle.
      await tester.tap(find.byKey(const Key('desktop_safety_privacy_guard')));
      await tester.pumpAndSettle();
      expect(lockTile, findsNothing);
    });
  });
}
