import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/kapi_remote_auto_unlock_dialog.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_bottom_dock.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/kapi_privacy_guard.dart';
import 'package:flutter_test/flutter_test.dart';

class _NoopMacSink implements MacGestureActionSink {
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
  }) async {}

  @override
  void triggerHaptic(MacHapticType type) {}

  @override
  void showStatusHint(String? message, {bool transient = true}) {}
}

void main() {
  group('KapiRemoteAutoUnlock model & formatters', () {
    test('parses state and enroll response events accurately', () {
      final state = KapiRemoteAutoUnlockState.fromEvent(const {
        'supported': 'true',
        'screen_locked': 'true',
        'auto_unlock_configured': 'false',
        'is_prelogin': 'false',
        'os_username': 'miyongpeng',
        'prompt_recommended': 'true',
        'prompt_reason': kKapiRemoteAutoUnlockPromptNotConfigured,
      });
      expect(state.supported, isTrue);
      expect(state.screenLocked, isTrue);
      expect(state.autoUnlockConfigured, isFalse);
      expect(state.isPrelogin, isFalse);
      expect(state.osUsername, 'miyongpeng');
      expect(state.promptRecommended, isTrue);
      expect(state.promptReason, kKapiRemoteAutoUnlockPromptNotConfigured);

      final result = KapiRemoteAutoUnlockEnrollResult.fromEvent(const {
        'request_id': 'req-42',
        'ok': 'true',
        'error_code': '',
        'saved_to_host': 'true',
        'unlocked': 'true',
        'screen_locked': 'false',
        'auto_unlock_configured': 'true',
      });
      expect(result.requestId, 'req-42');
      expect(result.ok, isTrue);
      expect(result.savedToHost, isTrue);
      expect(result.unlocked, isTrue);
      expect(result.screenLocked, isFalse);
      expect(result.autoUnlockConfigured, isTrue);
    });

    test('encodes enroll payload JSON without dropping fields', () {
      final raw = encodeKapiRemoteAutoUnlockEnrollPayload(
        requestId: 'r1',
        username: 'alice',
        password: 'p@ss!',
        saveToHost: true,
        unlockNow: true,
      );
      final map = jsonDecode(raw) as Map<String, dynamic>;
      expect(map['request_id'], 'r1');
      expect(map['username'], 'alice');
      expect(map['password'], 'p@ss!');
      expect(map['save_to_host'], isTrue);
      expect(map['unlock_now'], isTrue);
    });

    test('formats error and success copy cleanly', () {
      expect(
        formatKapiRemoteAutoUnlockError(
          kErrRemoteUnlockWrongPassword,
          isZh: true,
        ),
        contains('密码不正确'),
      );
      expect(
        formatKapiRemoteAutoUnlockError(
          kErrRemoteUnlockCooldownActive,
          isZh: true,
        ),
        contains('30 秒'),
      );
      expect(
        formatKapiRemoteAutoUnlockError(
          kErrRemoteUnlockUnlockTimeout,
          isZh: true,
          savedToHost: true,
        ),
        contains('免密已同步保存'),
      );
      expect(
        formatKapiRemoteAutoUnlockSuccessToast(
          const KapiRemoteAutoUnlockEnrollResult(
            requestId: 'r1',
            ok: true,
            errorCode: '',
            savedToHost: true,
            unlocked: true,
            screenLocked: false,
            autoUnlockConfigured: true,
          ),
          isZh: true,
        ),
        contains('已解锁并同步保存免密'),
      );
      expect(
        formatKapiRemoteAutoUnlockSuccessToast(
          const KapiRemoteAutoUnlockEnrollResult(
            requestId: 'r2',
            ok: true,
            errorCode: '',
            savedToHost: true,
            unlocked: false,
            screenLocked: false,
            autoUnlockConfigured: true,
          ),
          isZh: true,
        ),
        contains('已同步保存免密'),
      );
    });
  });

  group('KapiRemoteAutoUnlockDialog widget', () {
    testWidgets('locked macOS host unlocks & saves by default and supports one-shot toggle',
        (tester) async {
      String? submittedUser;
      String? submittedPwd;
      bool? submittedSave;
      bool? submittedUnlock;
      KapiRemoteAutoUnlockEnrollResult? dialogResult;

      const state = KapiRemoteAutoUnlockState(
        supported: true,
        screenLocked: true,
        autoUnlockConfigured: false,
        isPrelogin: false,
        osUsername: 'miyongpeng',
        promptRecommended: true,
        promptReason: kKapiRemoteAutoUnlockPromptNotConfigured,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  dialogResult = await showKapiRemoteAutoUnlockDialog(
                    context,
                    initialState: state,
                    peerPlatform: kPeerPlatformMacOS,
                    isZh: true,
                    peerName: 'MacBook-Pro',
                    onSubmit: ({
                      required username,
                      required password,
                      required saveToHost,
                      required unlockNow,
                    }) async {
                      submittedUser = username;
                      submittedPwd = password;
                      submittedSave = saveToHost;
                      submittedUnlock = unlockNow;
                      return const KapiRemoteAutoUnlockEnrollResult(
                        requestId: 'r1',
                        ok: true,
                        errorCode: '',
                        savedToHost: false,
                        unlocked: true,
                        screenLocked: false,
                        autoUnlockConfigured: false,
                      );
                    },
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('kapi_remote_auto_unlock_dialog')), findsOneWidget);
      expect(find.text('解锁远程电脑'), findsOneWidget);
      expect(find.text('当前账号'), findsOneWidget);
      expect(find.text('解锁并保存免密'), findsOneWidget);

      // Toggle off "save passwordless" -> CTA switches to "仅本次解锁".
      await tester.tap(find.byKey(const Key('kapi_remote_unlock_save_checkbox')));
      await tester.pumpAndSettle();
      expect(find.text('仅本次解锁'), findsOneWidget);

      // Enter password and submit.
      await tester.enterText(
        find.byKey(const Key('kapi_remote_unlock_password_input')),
        'correct-horse',
      );
      await tester.tap(find.byKey(const Key('kapi_remote_unlock_submit_btn')));
      await tester.pumpAndSettle();

      expect(submittedUser, 'miyongpeng');
      expect(submittedPwd, 'correct-horse');
      expect(submittedSave, isFalse);
      expect(submittedUnlock, isTrue);
      expect(dialogResult?.ok, isTrue);
      expect(find.byKey(const Key('kapi_remote_auto_unlock_dialog')), findsNothing);
    });

    testWidgets('shows inline error on wrong password and allows retry', (tester) async {
      int attempts = 0;
      const state = KapiRemoteAutoUnlockState(
        supported: true,
        screenLocked: true,
        autoUnlockConfigured: true,
        isPrelogin: false,
        osUsername: 'miyongpeng',
        promptRecommended: true,
        promptReason: kKapiRemoteAutoUnlockPromptSavedPasswordFailed,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KapiRemoteAutoUnlockDialog(
              initialState: state,
              peerPlatform: kPeerPlatformMacOS,
              isZh: true,
              onSubmit: ({
                required username,
                required password,
                required saveToHost,
                required unlockNow,
              }) async {
                attempts++;
                return const KapiRemoteAutoUnlockEnrollResult(
                  requestId: 'r-err',
                  ok: false,
                  errorCode: kErrRemoteUnlockWrongPassword,
                  savedToHost: false,
                  unlocked: false,
                  screenLocked: true,
                  autoUnlockConfigured: true,
                );
              },
            ),
          ),
        ),
      );

      expect(find.text('更新锁屏免密并解锁'), findsOneWidget);

      // Submitting empty password shows client validation without calling host.
      await tester.tap(find.byKey(const Key('kapi_remote_unlock_submit_btn')));
      await tester.pumpAndSettle();
      expect(attempts, 0);
      expect(find.byKey(const Key('kapi_remote_unlock_error')), findsOneWidget);

      // Enter wrong password -> server error rendered inline.
      await tester.enterText(
        find.byKey(const Key('kapi_remote_unlock_password_input')),
        'wrong-pass',
      );
      await tester.tap(find.byKey(const Key('kapi_remote_unlock_submit_btn')));
      await tester.pumpAndSettle();
      expect(attempts, 1);
      expect(find.textContaining('密码不正确'), findsOneWidget);
    });

    testWidgets('unlocked host forces saveToHost=true and unlockNow=false', (tester) async {
      bool? submittedSave;
      bool? submittedUnlock;
      const state = KapiRemoteAutoUnlockState(
        supported: true,
        screenLocked: false,
        autoUnlockConfigured: false,
        isPrelogin: false,
        osUsername: 'miyongpeng',
        promptRecommended: false,
        promptReason: '',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KapiRemoteAutoUnlockDialog(
              initialState: state,
              peerPlatform: kPeerPlatformMacOS,
              isZh: true,
              onSubmit: ({
                required username,
                required password,
                required saveToHost,
                required unlockNow,
              }) async {
                submittedSave = saveToHost;
                submittedUnlock = unlockNow;
                return const KapiRemoteAutoUnlockEnrollResult(
                  requestId: 'r-pre',
                  ok: true,
                  errorCode: '',
                  savedToHost: true,
                  unlocked: false,
                  screenLocked: false,
                  autoUnlockConfigured: true,
                );
              },
            ),
          ),
        ),
      );

      expect(find.text('远程配置锁屏免密'), findsOneWidget);
      expect(find.text('验证并保存免密'), findsOneWidget);

      // Tapping checkbox must NOT uncheck when screen is already unlocked.
      await tester.tap(find.byKey(const Key('kapi_remote_unlock_save_checkbox')));
      await tester.pumpAndSettle();
      expect(find.text('验证并保存免密'), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('kapi_remote_unlock_password_input')),
        'valid-pass',
      );
      await tester.tap(find.byKey(const Key('kapi_remote_unlock_submit_btn')));
      await tester.pumpAndSettle();
      expect(submittedSave, isTrue);
      expect(submittedUnlock, isFalse);
    });
  });

  group('Mobile Security drawer remote auto-unlock card', () {
    testWidgets('shows card when supported and invokes callback on tap',
        (tester) async {
      bool opened = false;
      const supportedLocked = KapiRemoteAutoUnlockState(
        supported: true,
        screenLocked: true,
        autoUnlockConfigured: false,
        isPrelogin: false,
        osUsername: 'miyongpeng',
        promptRecommended: true,
        promptReason: kKapiRemoteAutoUnlockPromptNotConfigured,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () {
                  showMacActionDrawer(
                    context: context,
                    sink: _NoopMacSink(),
                    initialPage: MacActionDrawerPage.security,
                    onToggleMute: () {},
                    onToggleLandscapeHandleSide: () {},
                    readRemoteAutoUnlockState: () => supportedLocked,
                    onOpenRemoteAutoUnlock: () => opened = true,
                  );
                },
                child: const Text('drawer'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('drawer'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('btn-remote-auto-unlock')), findsOneWidget);
      expect(find.text('当前锁屏 · 未开启'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn-remote-auto-unlock')));
      await tester.pumpAndSettle();
      expect(opened, isTrue);
    });

    testWidgets('hides card cleanly when host does not support remote auto-unlock',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () {
                  showMacActionDrawer(
                    context: context,
                    sink: _NoopMacSink(),
                    initialPage: MacActionDrawerPage.security,
                    onToggleMute: () {},
                    onToggleLandscapeHandleSide: () {},
                    readRemoteAutoUnlockState: () => null,
                    onOpenRemoteAutoUnlock: () {},
                  );
                },
                child: const Text('drawer'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('drawer'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('btn-remote-auto-unlock')), findsNothing);
      expect(find.byKey(const ValueKey('btn-lock-now')), findsOneWidget);
    });
  });

  group('Round-1 regression tests', () {
    test('insecure_session error copy and hasLiveState parsing', () {
      expect(
        formatKapiRemoteAutoUnlockError(
          kErrRemoteUnlockInsecureSession,
          isZh: true,
        ),
        contains('端到端加密'),
      );
      final synthetic = KapiRemoteAutoUnlockEnrollResult.fromEvent(const {
        'request_id': 'req-syn',
        'ok': 'false',
        'error_code': kErrRemoteUnlockSessionNotConnected,
        'saved_to_host': 'false',
        'unlocked': 'false',
        'screen_locked': 'false',
        'auto_unlock_configured': 'false',
        'has_live_state': 'false',
      });
      expect(synthetic.hasLiveState, isFalse);

      final live = KapiRemoteAutoUnlockEnrollResult.fromEvent(const {
        'request_id': 'req-live',
        'ok': 'false',
        'error_code': kErrRemoteUnlockWrongPassword,
        'saved_to_host': 'false',
        'unlocked': 'false',
        'screen_locked': 'true',
        'auto_unlock_configured': 'false',
        'has_live_state': 'true',
      });
      expect(live.hasLiveState, isTrue);
      expect(live.screenLocked, isTrue);
    });

    testWidgets(
        'partial success (savedToHost=true, screenLocked=true) flips retry to one-shot unlock',
        (tester) async {
      const state = KapiRemoteAutoUnlockState(
        supported: true,
        screenLocked: true,
        autoUnlockConfigured: false,
        isPrelogin: false,
        osUsername: 'miyongpeng',
        promptRecommended: true,
        promptReason: kKapiRemoteAutoUnlockPromptNotConfigured,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KapiRemoteAutoUnlockDialog(
              initialState: state,
              peerPlatform: kPeerPlatformMacOS,
              isZh: true,
              onSubmit: ({
                required username,
                required password,
                required saveToHost,
                required unlockNow,
              }) async {
                return const KapiRemoteAutoUnlockEnrollResult(
                  requestId: 'r-partial',
                  ok: false,
                  errorCode: kErrRemoteUnlockUnlockTimeout,
                  savedToHost: true,
                  unlocked: false,
                  screenLocked: true,
                  autoUnlockConfigured: true,
                  hasLiveState: true,
                );
              },
            ),
          ),
        ),
      );

      await tester.enterText(
        find.byKey(const Key('kapi_remote_unlock_password_input')),
        'valid-pass',
      );
      await tester.tap(find.byKey(const Key('kapi_remote_unlock_submit_btn')));
      await tester.pumpAndSettle();

      expect(find.textContaining('免密已同步保存'), findsOneWidget);
      // Checkbox flipped off so retry does not redundantly re-write Keychain.
      expect(find.text('仅本次解锁'), findsOneWidget);
    });

    testWidgets(
        'partial timeout where screen unlocked right after poll closes as success',
        (tester) async {
      KapiRemoteAutoUnlockEnrollResult? dialogResult;
      const state = KapiRemoteAutoUnlockState(
        supported: true,
        screenLocked: true,
        autoUnlockConfigured: false,
        isPrelogin: false,
        osUsername: 'miyongpeng',
        promptRecommended: true,
        promptReason: kKapiRemoteAutoUnlockPromptNotConfigured,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  dialogResult = await showKapiRemoteAutoUnlockDialog(
                    context,
                    initialState: state,
                    peerPlatform: kPeerPlatformMacOS,
                    isZh: true,
                    onSubmit: ({
                      required username,
                      required password,
                      required saveToHost,
                      required unlockNow,
                    }) async {
                      return const KapiRemoteAutoUnlockEnrollResult(
                        requestId: 'r-late-unlock',
                        ok: false,
                        errorCode: kErrRemoteUnlockUnlockTimeout,
                        savedToHost: true,
                        unlocked: false,
                        screenLocked: false,
                        autoUnlockConfigured: true,
                        hasLiveState: true,
                      );
                    },
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('kapi_remote_unlock_password_input')),
        'valid-pass',
      );
      await tester.tap(find.byKey(const Key('kapi_remote_unlock_submit_btn')));
      await tester.pumpAndSettle();

      expect(dialogResult?.ok, isTrue);
      expect(dialogResult?.savedToHost, isTrue);
      expect(dialogResult?.unlocked, isTrue);
      expect(find.byKey(const Key('kapi_remote_auto_unlock_dialog')), findsNothing);
    });

    testWidgets('dialog fits 568x320 landscape viewport with zero overflow',
        (tester) async {
      tester.view.physicalSize = const Size(568, 320);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      const state = KapiRemoteAutoUnlockState(
        supported: true,
        screenLocked: true,
        autoUnlockConfigured: false,
        isPrelogin: false,
        osUsername: 'miyongpeng',
        promptRecommended: true,
        promptReason: kKapiRemoteAutoUnlockPromptNotConfigured,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KapiRemoteAutoUnlockDialog(
              initialState: state,
              peerPlatform: kPeerPlatformMacOS,
              isZh: true,
              peerName: 'MacBook-Pro-M4',
              onSubmit: ({
                required username,
                required password,
                required saveToHost,
                required unlockNow,
              }) async =>
                  const KapiRemoteAutoUnlockEnrollResult(
                requestId: 'r',
                ok: true,
                errorCode: '',
                savedToHost: true,
                unlocked: true,
                screenLocked: false,
                autoUnlockConfigured: true,
                hasLiveState: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_remote_auto_unlock_dialog')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Mobile lock-screen banner & tap advisor', () {
    test('KapiMobileLockTapAdvisor guides taps with cooldown and restores dismissed banner',
        () {
      final advisor = KapiMobileLockTapAdvisor(
        toastCooldown: const Duration(seconds: 3),
        queryCooldown: const Duration(milliseconds: 1500),
      );
      final t0 = DateTime(2026, 12, 14, 12, 0, 0);

      // Unlocked host -> noop.
      const unlocked = KapiRemoteAutoUnlockState(
        supported: true,
        screenLocked: false,
        autoUnlockConfigured: false,
        isPrelogin: false,
        osUsername: 'alice',
        promptRecommended: false,
        promptReason: '',
      );
      final dUnlocked = advisor.onTap(
        state: unlocked,
        isZh: true,
        bannerDismissed: true,
        now: t0,
      );
      expect(dUnlocked.shouldRestoreBanner, isFalse);
      expect(dUnlocked.toastMessage, isNull);
      expect(dUnlocked.shouldRefreshLockState, isFalse);

      // Locked host, banner previously dismissed -> restores banner + toast + query.
      const locked = KapiRemoteAutoUnlockState(
        supported: true,
        screenLocked: true,
        autoUnlockConfigured: false,
        isPrelogin: false,
        osUsername: 'alice',
        promptRecommended: false,
        promptReason: '',
      );
      final d1 = advisor.onTap(
        state: locked,
        isZh: true,
        bannerDismissed: true,
        now: t0,
      );
      expect(d1.shouldRestoreBanner, isTrue);
      expect(d1.toastMessage, contains('解锁电脑'));
      expect(d1.shouldRefreshLockState, isTrue);

      // Rapid second tap 500ms later -> suppresses duplicate toast & query.
      final d2 = advisor.onTap(
        state: locked,
        isZh: true,
        bannerDismissed: false,
        now: t0.add(const Duration(milliseconds: 500)),
      );
      expect(d2.shouldRestoreBanner, isFalse);
      expect(d2.toastMessage, isNull);
      expect(d2.shouldRefreshLockState, isFalse);

      // Tap after 2s -> refreshes lock state but still respects 3s toast cooldown.
      final d3 = advisor.onTap(
        state: locked,
        isZh: true,
        bannerDismissed: false,
        now: t0.add(const Duration(seconds: 2)),
      );
      expect(d3.toastMessage, isNull);
      expect(d3.shouldRefreshLockState, isTrue);

      // Tap after 3.5s on prelogin -> emits prelogin keyboard hint.
      const prelogin = KapiRemoteAutoUnlockState(
        supported: true,
        screenLocked: true,
        autoUnlockConfigured: false,
        isPrelogin: true,
        osUsername: 'alice',
        promptRecommended: false,
        promptReason: '',
      );
      final d4 = advisor.onTap(
        state: prelogin,
        isZh: true,
        bannerDismissed: false,
        now: t0.add(const Duration(milliseconds: 3500)),
      );
      expect(d4.toastMessage, contains('打开键盘'));
      expect(d4.shouldRefreshLockState, isTrue);
    });

    testWidgets('KapiMobileLockScreenBanner shows unlock + keyboard actions and handles dismiss',
        (tester) async {
      var unlockTapped = false;
      var keyboardTapped = false;
      var dismissed = false;

      const locked = KapiRemoteAutoUnlockState(
        supported: true,
        screenLocked: true,
        autoUnlockConfigured: false,
        isPrelogin: false,
        osUsername: 'alice',
        promptRecommended: false,
        promptReason: '',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: [
                KapiMobileLockScreenBanner(
                  state: locked,
                  isZh: true,
                  onUnlock: () => unlockTapped = true,
                  onOpenKeyboard: () => keyboardTapped = true,
                  onDismiss: () => dismissed = true,
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('kapi_mobile_lock_screen_banner')),
          findsOneWidget);
      expect(find.text('被控端已锁屏'), findsOneWidget);
      expect(find.text('解锁电脑'), findsOneWidget);
      expect(find.text('键盘'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kapi_mobile_lock_banner_unlock_btn')));
      await tester.tap(find.byKey(const Key('kapi_mobile_lock_banner_keyboard_btn')));
      await tester.tap(find.byKey(const Key('kapi_mobile_lock_banner_dismiss_btn')));
      await tester.pump();

      expect(unlockTapped, isTrue);
      expect(keyboardTapped, isTrue);
      expect(dismissed, isTrue);
    });

    testWidgets('KapiMobileLockScreenBanner prelogin mode omits unlock button and fits 320px width',
        (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      var keyboardTapped = false;
      const prelogin = KapiRemoteAutoUnlockState(
        supported: true,
        screenLocked: true,
        autoUnlockConfigured: false,
        isPrelogin: true,
        osUsername: 'alice',
        promptRecommended: false,
        promptReason: '',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: [
                KapiMobileLockScreenBanner(
                  state: prelogin,
                  isZh: true,
                  onUnlock: null,
                  onOpenKeyboard: () => keyboardTapped = true,
                  onDismiss: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('重启后待登录'), findsOneWidget);
      expect(find.byKey(const Key('kapi_mobile_lock_banner_unlock_btn')),
          findsNothing);
      expect(find.text('打开键盘'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_mobile_lock_banner_keyboard_btn')));
      expect(keyboardTapped, isTrue);
      expect(tester.takeException(), isNull);
    });
  });
}
