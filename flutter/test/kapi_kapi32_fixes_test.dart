import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_connection_dialogs.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_macos_service_health.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_remote_control_center.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:get/get.dart';

class _FakeFfiModel extends Fake implements FfiModel {
  @override
  final PeerInfo pi = PeerInfo();
}

class _FakeQualityModel extends QualityMonitorModel {
  _FakeQualityModel(FFI ffi) : super(WeakReference(ffi));
  @override
  ({String label, bool isDirect})? get connectionRoute =>
      (label: 'P2P 直连', isDirect: true);
}

class _FakeFullscreenFfi extends Fake implements FFI {
  @override
  bool closed = false;

  @override
  late final FfiModel ffiModel = _FakeFfiModel();

  @override
  late final QualityMonitorModel qualityMonitorModel = _FakeQualityModel(this);
}

void main() {
  setUp(() {
    kapiTranslateOverride = (key) => key == 'Login' ? '登录' : key;
    kapiMacDesktopUiOverride = true;
  });

  tearDown(() {
    kapiTranslateOverride = null;
    kapiMacDesktopUiOverride = null;
  });

  group('KapiDesk kapi.32 desktop dialogs, fullscreen bar & service health', () {
    testWidgets('KapiMinimalLoadingCard renders concise single-card UI without legacy icon',
        (tester) async {
      var cancelled = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KapiMinimalLoadingCard(
              text: '已连接，等待画面...',
              showCancel: true,
              onCancel: () => cancelled = true,
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('kapi_minimal_loading_dialog')), findsOneWidget);
      expect(find.text('已连接，等待画面...'), findsOneWidget);
      expect(find.byIcon(Icons.check_circle), findsNothing);
      await tester.tap(find.byKey(const Key('kapi_minimal_loading_cancel_btn')));
      expect(cancelled, isTrue);
    });

    testWidgets('KapiMinimalStatusDialog renders concise actions without legacy Material chrome',
        (tester) async {
      var retried = false;
      var closed = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KapiMinimalStatusDialog(
              icon: Icons.wifi_off_rounded,
              title: '连接中断',
              message: '对端离线',
              actions: [
                KapiStatusDialogAction(
                  key: const Key('close_btn'),
                  label: '关闭',
                  onPressed: () => closed = true,
                ),
                KapiStatusDialogAction(
                  key: const Key('retry_btn'),
                  label: '重试',
                  primary: true,
                  onPressed: () => retried = true,
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('kapi_minimal_status_dialog')), findsOneWidget);
      expect(find.text('连接中断'), findsOneWidget);
      expect(find.text('对端离线'), findsOneWidget);
      await tester.tap(find.byKey(const Key('retry_btn')));
      await tester.tap(find.byKey(const Key('close_btn')));
      expect(retried, isTrue);
      expect(closed, isTrue);
    });

    testWidgets(
        'KapiMinimalStatusDialog scrolls long messages + renders clickable URLs without overflow on compact windows',
        (tester) async {
      tester.view.physicalSize = const Size(520, 280);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final longMsg = List.generate(
        18,
        (i) => '错误明细第 $i 行：请访问 https://123.kapi.work/help 排查连接。',
      ).join('\n');

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KapiMinimalStatusDialog(
              icon: Icons.error_outline_rounded,
              title: '连接失败',
              message: longMsg,
              actions: [
                KapiStatusDialogAction(
                  key: const Key('ok_long_btn'),
                  label: '确定',
                  primary: true,
                  onPressed: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      expect(find.byType(SelectableText), findsOneWidget);
      expect(find.byKey(const Key('ok_long_btn')), findsOneWidget);
    });

    testWidgets(
        'KapiRemoteFullscreenBar auto-hides, reveals on macOS hover zone below menu bar, and has zero overflow',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const peerId = 'kapi32-fs-bar-test';
      CurrentDisplayState.init(peerId);
      PrivacyModeState.init(peerId);
      addTearDown(() {
        Get.delete<CurrentDisplayState>(tag: peerId, force: true);
        Get.delete<PrivacyModeState>(tag: peerId, force: true);
      });

      final ffi = _FakeFullscreenFfi();
      ffi.ffiModel.pi.displays.addAll([
        Display()
          ..width = 2560
          ..height = 1440,
        Display()
          ..width = 1920
          ..height = 1080,
      ]);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: Stack(
              children: [
                KapiRemoteFullscreenBar(
                  peerId: peerId,
                  ffi: ffi,
                  startedAt: DateTime.now(),
                  onExitFullscreen: () {},
                  onCloseSession: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('kapi_fullscreen_floating_capsule')),
          findsOneWidget);
      expect(find.byKey(const Key('kapi_fullscreen_hover_trigger')),
          findsOneWidget);

      // Verify auto-hide kicks in after 1.6s when unhovered
      await tester.pump(const Duration(milliseconds: 1700));
      await tester.pump(const Duration(milliseconds: 220));
      final hiddenTop = tester
          .getTopLeft(find.byKey(const Key('kapi_fullscreen_floating_capsule')))
          .dy;
      expect(hiddenTop, lessThan(0),
          reason: 'Fullscreen bar should slide off-screen when auto-hidden');

      // Verify macOS hover zone extends below 28px native menu bar (e.g. y=32)
      final triggerBox = tester
          .getRect(find.byKey(const Key('kapi_fullscreen_hover_trigger')));
      expect(triggerBox.height, greaterThanOrEqualTo(16));
      final hoverY = triggerBox.top + triggerBox.height - 4;
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset(triggerBox.center.dx, hoverY));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 220));

      final revealedTop = tester
          .getTopLeft(find.byKey(const Key('kapi_fullscreen_floating_capsule')))
          .dy;
      expect(revealedTop, greaterThan(0),
          reason: 'Hovering hot-zone must smoothly reveal floating capsule');
      await gesture.removePointer();
    });

    test('inspectKapiMacDaemonState flags legacy plists inside Phase 2 bundle', () {
      const bundle = '/Applications/KapiDesk.app';
      final files = <String, String>{
        '$bundle/Contents/MacOS/kapidesk-agent': 'bin',
        '$bundle/Contents/MacOS/kapidesk-daemon': 'bin',
        '$bundle/Contents/MacOS/service': 'bin',
        '$bundle/Contents/MacOS/RustDesk': 'bin',
        kMacLaunchDaemonPlistPath:
            '<plist><dict><key>ProgramArguments</key><array><string>$bundle/Contents/MacOS/service</string></array></dict></plist>',
        kMacLaunchAgentPlistPath:
            '<plist><dict><key>ProgramArguments</key><array><string>$bundle/Contents/MacOS/RustDesk</string><string>--server</string></array></dict></plist>',
      };

      final state = inspectKapiMacDaemonState(
        daemonInstalled: false,
        currentAppBundlePath: bundle,
        fileExists: (p) => files.containsKey(p),
        readFile: (p) => files[p],
      );
      expect(state, KapiMacDaemonState.legacyTarget);
      expect(state.isLegacyOrBroken, isTrue);
    });

    test('buildKapiDisplayTabItems includes All Displays tab when toggled on-demand', () {
      final displays = [
        Display()
          ..width = 2560
          ..height = 1440,
        Display()
          ..width = 1920
          ..height = 1080,
      ];
      final defaultTabs = buildKapiDisplayTabItems(
        displays: displays,
        currentDisplay: 0,
        hiddenDisplays: const {},
        showAllDisplaysTab: false,
        isSupportMultiDisplay: true,
        isMultiDevice: false,
        isZh: true,
      );
      expect(defaultTabs.length, 2);
      expect(defaultTabs.any((t) => t.isAllDisplays), isFalse);

      final tiledTabs = buildKapiDisplayTabItems(
        displays: displays,
        currentDisplay: kAllDisplayValue,
        hiddenDisplays: const {},
        showAllDisplaysTab: true,
        isSupportMultiDisplay: true,
        isMultiDevice: false,
        isZh: true,
      );
      expect(tiledTabs.length, 3);
      expect(tiledTabs.last.isAllDisplays, isTrue);
      expect(tiledTabs.last.isActive, isTrue);
    });
  });
}
