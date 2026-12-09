import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/kapi_pure_sso_dialog.dart'
    hide formatLoginOptionsError;
import 'package:flutter_hbb/common/widgets/login.dart'
    show formatLoginOptionsError;
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/mobile/widgets/mobile_sso_action.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/user_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' show ClientException;
import 'package:flutter_test/flutter_test.dart';

class _FakeFfi extends Fake implements FFI {}

class _SsoTestBinding extends Fake implements RustdeskImpl {
  final Map<String, String> local = <String, String>{};
  final List<String> calls = <String>[];
  Completer<void>? cancelCompleter;

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      local[key] ?? '';

  @override
  Future<void> mainSetLocalOption({
    required String key,
    required String value,
    dynamic hint,
  }) async {
    calls.add('setLocal:$key=$value');
    local[key] = value;
  }

  @override
  Future<void> mainAccountAuthCancel({dynamic hint}) async {
    calls.add('cancel');
    if (cancelCompleter != null) {
      await cancelCompleter!.future;
    }
  }

  @override
  Future<void> mainAccountAuth({
    required String op,
    required bool rememberMe,
    dynamic hint,
  }) {
    calls.add('auth:$op:$rememberMe');
    return Future<void>.value();
  }
}

Widget _wrapMobile(
  Widget child, {
  Brightness brightness = Brightness.light,
}) {
  return MaterialApp(
    themeAnimationDuration: Duration.zero,
    theme: ThemeData(brightness: brightness),
    home: child,
  );
}

void main() {
  setUp(() {
    kapiPureSsoTranslateOverride = (key) => key == 'Login' ? '登录' : key;
  });

  tearDown(() {
    kapiPureSsoTranslateOverride = null;
  });

  group('KapiDesk branding helpers', () {
    test('replaces default RustDesk brand with KapiDesk and keeps custom names',
        () {
      expect(resolveKapiDisplayBrandName(null), 'KapiDesk');
      expect(resolveKapiDisplayBrandName(''), 'KapiDesk');
      expect(resolveKapiDisplayBrandName('RustDesk'), 'KapiDesk');
      expect(resolveKapiDisplayBrandName('rustdesk'), 'KapiDesk');
      expect(resolveKapiDisplayBrandName('CustomCorp'), 'CustomCorp');

      expect(
        kapiBrandizePrompt('验证 RustDesk 密码'),
        '验证 KapiDesk 密码',
      );
      expect(
        kapiBrandizePrompt('Verify RustDesk password'),
        'Verify KapiDesk password',
      );
      expect(
        kapiBrandizePrompt('验证 RustDesk 密码', brandName: 'CustomCorp'),
        '验证 CustomCorp 密码',
      );
    });
  });

  group('KapiPureSsoDialog', () {
    test('bootstraps api-server only for uu.kapi.work when blank', () {
      expect(
        computeKapiSsoApiServerDefault(
          currentIdServer: 'uu.kapi.work',
          currentApiServer: '',
        ),
        kKapiSsoDefaultApiServer,
      );
      expect(
        computeKapiSsoApiServerDefault(
          currentIdServer: 'https://UU.KAPI.WORK:21116/',
          currentApiServer: '',
        ),
        kKapiSsoDefaultApiServer,
      );
      expect(
        computeKapiSsoApiServerDefault(
          currentIdServer: 'uu.kapi.work',
          currentApiServer: 'https://custom-api.local',
        ),
        isNull,
      );
      expect(
        computeKapiSsoApiServerDefault(
          currentIdServer: 'other.example.com',
          currentApiServer: '',
        ),
        isNull,
      );
    });

    test('parses OIDC options and formats ZH/EN button labels', () {
      final list = parseKapiPureSsoProviders([
        {'name': 'kapi-sso', 'display_name': '公司 SSO'},
        {'name': 'kapi-sso', 'display_name': 'dup'},
        'gitlab',
      ]);
      expect(list.length, 2);
      expect(list[0].op, 'kapi-sso');
      expect(formatKapiPureSsoLabel(list[0], isZh: true), '使用公司 SSO 登录');
      expect(formatKapiPureSsoLabel(list[0], isZh: false),
          'Continue with 公司 SSO');
      expect(list[1].op, 'gitlab');
      expect(list[1].displayName, 'Gitlab');

      final zhDefault = parseKapiPureSsoProviders(['kapi-sso'], isZh: true);
      expect(zhDefault.single.displayName, '公司 SSO');
      final enDefault = parseKapiPureSsoProviders(['kapi-sso'], isZh: false);
      expect(enDefault.single.displayName, 'Company SSO');
    });

    test('re-login always overwrites an existing stale access_token', () async {
      final binding = _SsoTestBinding()
        ..local['access_token'] = 'stale-expired-token';
      platformFFI.setBindingForTesting(binding);
      final userModel = UserModel(WeakReference(_FakeFfi()));

      final ok = await completeKapiPureSsoAuthBody(
        {
          'type': HttpType.kAuthResTypeToken,
          'access_token': 'fresh-sso-token',
          'user': {
            'name': 'alice',
            'display_name': 'Alice',
          },
        },
        userModel: userModel,
      );

      expect(ok, isTrue);
      expect(binding.local['access_token'], 'fresh-sso-token');
      expect(userModel.userName.value, 'alice');
      expect(userModel.displayName.value, 'Alice');

      final badStatus = await completeKapiPureSsoAuthBody(
        {
          'type': 'tfa',
          'access_token': '',
        },
        userModel: userModel,
      );
      expect(badStatus, isFalse);
      expect(binding.local['access_token'], 'fresh-sso-token');
    });

    test(
        'startKapiPureSsoBackendAuth triggers Web synchronously without cancel and cancels before native auth',
        () async {
      final webBinding = _SsoTestBinding();
      platformFFI.setBindingForTesting(webBinding);

      final webFuture = startKapiPureSsoBackendAuth(
        op: 'kapi-sso',
        webOverride: true,
      );
      // Must invoke mainAccountAuth synchronously during the user gesture.
      expect(webBinding.calls, ['auth:kapi-sso:true']);
      await webFuture;
      expect(webBinding.calls, ['auth:kapi-sso:true']);

      final nativeBinding = _SsoTestBinding()
        ..cancelCompleter = Completer<void>();
      platformFFI.setBindingForTesting(nativeBinding);

      final nativeFuture = startKapiPureSsoBackendAuth(
        op: 'kapi-sso',
        webOverride: false,
      );
      expect(nativeBinding.calls, ['cancel']);
      nativeBinding.cancelCompleter!.complete();
      await nativeFuture;
      expect(nativeBinding.calls, ['cancel', 'auth:kapi-sso:true']);

      final abortedBinding = _SsoTestBinding();
      platformFFI.setBindingForTesting(abortedBinding);
      await startKapiPureSsoBackendAuth(
        op: 'kapi-sso',
        webOverride: false,
        shouldContinue: () => false,
      );
      expect(abortedBinding.calls, ['cancel']);
    });

    test('localizes SSO error messages for ZH and EN UI and redacts URL secrets',
        () {
      final hasCjk = RegExp(r'[\u4e00-\u9fff]');

      expect(kapiPureSsoNoProvidersError(isZh: true), '未获取到公司 SSO 登录项，请稍后重试');
      expect(kapiPureSsoNoProvidersError(isZh: false), isNotEmpty);
      expect(hasCjk.hasMatch(kapiPureSsoNoProvidersError(isZh: false)), isFalse);

      expect(kapiPureSsoInvalidStatusError(isZh: true), 'SSO 登录返回状态异常');
      expect(kapiPureSsoInvalidStatusError(isZh: false), isNotEmpty);
      expect(
          hasCjk.hasMatch(kapiPureSsoInvalidStatusError(isZh: false)), isFalse);

      final redacted = formatLoginOptionsError(
        ClientException(
          'Request to https://user:pass@uu.kapi.work/api/login-options?token=secret failed',
          Uri.parse('https://user:pass@uu.kapi.work/api/login-options?token=secret'),
        ),
      );
      expect(redacted, contains('https://uu.kapi.work'));
      expect(redacted, isNot(contains('pass')));
      expect(redacted, isNot(contains('secret')));
    });

    testWidgets('renders clean English UI strings when locale is non-ZH',
        (tester) async {
      kapiPureSsoTranslateOverride = (key) => key;
      const provider = KapiPureSsoProvider(
        op: 'kapi-sso',
        displayName: 'Company SSO',
      );

      await tester.pumpWidget(
        _wrapMobile(
          Scaffold(
            body: Center(
              child: KapiPureSsoDialogContent(
                isLoadingOptions: false,
                providers: const [provider],
                activeOp: 'kapi-sso',
                authUrl: 'https://sso.kapi.work/login',
                errorMessage: kapiPureSsoInvalidStatusError(isZh: false),
                onSelectProvider: (_) {},
                onCancelAuth: () {},
                onRetryLoad: () {},
                onOpenAuthUrl: (_) {},
                onCopyAuthUrl: (_) {},
                onClose: () {},
              ),
            ),
          ),
        ),
      );

      expect(find.byType(TextField), findsNothing);
      expect(find.text('Login'), findsOneWidget);
      expect(find.text('Waiting for browser SSO…'), findsOneWidget);
      expect(find.text('Open browser'), findsOneWidget);
      expect(find.text('Copy link'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
      expect(find.text('Skip for now'), findsOneWidget);
      expect(
        find.text(kapiPureSsoInvalidStatusError(isZh: false)),
        findsOneWidget,
      );
    });

    testWidgets(
        'renders pure Company SSO dialog with zero TextFields in Light/Dark themes and supports waiting/cancel/error',
        (tester) async {
      KapiPureSsoProvider? selected;
      var canceled = false;
      var retried = false;
      var openedUrl = '';
      var copiedUrl = '';
      var closed = false;

      const provider = KapiPureSsoProvider(
        op: 'kapi-sso',
        displayName: '公司 SSO',
      );

      await tester.pumpWidget(
        _wrapMobile(
          Scaffold(
            body: Center(
              child: KapiPureSsoDialogContent(
                isLoadingOptions: false,
                providers: const [provider],
                onSelectProvider: (p) => selected = p,
                onCancelAuth: () => canceled = true,
                onRetryLoad: () => retried = true,
                onOpenAuthUrl: (u) => openedUrl = u,
                onCopyAuthUrl: (u) => copiedUrl = u,
                onClose: () => closed = true,
              ),
            ),
          ),
        ),
      );

      expect(find.byType(TextField), findsNothing);
      expect(find.text('使用公司 SSO 登录'), findsOneWidget);
      expect(find.text('暂不登录'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kapi_pure_sso_primary_btn')));
      expect(selected?.op, 'kapi-sso');

      await tester.tap(find.byKey(const Key('kapi_pure_sso_skip_btn')));
      expect(closed, isTrue);

      // Waiting state in dark theme
      await tester.pumpWidget(
        _wrapMobile(
          Scaffold(
            body: Center(
              child: KapiPureSsoDialogContent(
                isLoadingOptions: false,
                providers: const [provider],
                activeOp: 'kapi-sso',
                authUrl: 'https://sso.kapi.work/login',
                onSelectProvider: (_) {},
                onCancelAuth: () => canceled = true,
                onRetryLoad: () {},
                onOpenAuthUrl: (u) => openedUrl = u,
                onCopyAuthUrl: (u) => copiedUrl = u,
                onClose: () {},
              ),
            ),
          ),
          brightness: Brightness.dark,
        ),
      );

      expect(find.byType(TextField), findsNothing);
      expect(find.text('正在等待浏览器 SSO 授权…'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_pure_sso_open_browser_btn')));
      expect(openedUrl, 'https://sso.kapi.work/login');
      await tester.tap(find.byKey(const Key('kapi_pure_sso_copy_url_btn')));
      expect(copiedUrl, 'https://sso.kapi.work/login');
      await tester.tap(find.byKey(const Key('kapi_pure_sso_cancel_auth_btn')));
      expect(canceled, isTrue);

      // Error state shows retry and still zero password inputs.
      await tester.pumpWidget(
        _wrapMobile(
          Scaffold(
            body: Center(
              child: KapiPureSsoDialogContent(
                isLoadingOptions: false,
                providers: const [],
                errorMessage: 'Network unavailable',
                onSelectProvider: (_) {},
                onCancelAuth: () {},
                onRetryLoad: () => retried = true,
                onClose: () {},
              ),
            ),
          ),
        ),
      );

      expect(find.byType(TextField), findsNothing);
      expect(find.byKey(const Key('kapi_pure_sso_error_box')), findsOneWidget);
      await tester.tap(find.byKey(const Key('kapi_pure_sso_retry_btn')));
      expect(retried, isTrue);
    });
  });

  group('MobileAppBarSsoButton', () {
    testWidgets(
        'renders SSO login pill when logged out and account sheet with logout when logged in',
        (tester) async {
      var loginTapped = false;
      var logoutTapped = false;

      await tester.pumpWidget(
        _wrapMobile(
          Scaffold(
            appBar: AppBar(
              title: const Text('连接'),
              actions: [
                MobileAppBarSsoButton(
                  isLoggedIn: false,
                  displayName: '',
                  onLogin: () => loginTapped = true,
                  onLogout: () => logoutTapped = true,
                ),
              ],
            ),
            body: const SizedBox.shrink(),
          ),
        ),
      );

      expect(find.byKey(const Key('mobile_home_sso_login_btn')), findsOneWidget);
      expect(find.text('SSO 登录'), findsOneWidget);
      await tester.tap(find.byKey(const Key('mobile_home_sso_login_btn')));
      expect(loginTapped, isTrue);

      // Logged-in pill opens minimal bottom sheet with Logout action.
      await tester.pumpWidget(
        _wrapMobile(
          Scaffold(
            appBar: AppBar(
              title: const Text('连接'),
              actions: [
                MobileAppBarSsoButton(
                  isLoggedIn: true,
                  displayName: 'miyongpeng',
                  onLogin: () {},
                  onLogout: () => logoutTapped = true,
                ),
              ],
            ),
            body: const SizedBox.shrink(),
          ),
        ),
      );

      expect(find.byKey(const Key('mobile_home_sso_user_btn')), findsOneWidget);
      expect(find.byKey(const Key('mobile_home_sso_login_btn')), findsNothing);
      await tester.tap(find.byKey(const Key('mobile_home_sso_user_btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('mobile_sso_account_sheet')), findsOneWidget);
      expect(find.text('公司 SSO'), findsOneWidget);
      await tester.tap(find.byKey(const Key('mobile_sso_sheet_logout_btn')));
      await tester.pumpAndSettle();
      expect(logoutTapped, isTrue);
    });
  });
}
