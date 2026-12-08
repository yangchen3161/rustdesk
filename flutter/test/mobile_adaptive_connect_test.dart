import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' as common;
import 'package:flutter_hbb/common/widgets/overlay.dart';
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl, UuidValue;
import 'package:flutter_hbb/mobile/mobile_adaptive_connect.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _AdaptiveFakeBinding extends Fake implements RustdeskImpl {
  bool showQualityMonitor = true;

  @override
  Future<bool> sessionGetToggleOption({
    required UuidValue sessionId,
    required String arg,
    dynamic hint,
  }) async {
    if (arg == 'show-quality-monitor') return showQualityMonitor;
    return false;
  }

  @override
  bool sessionGetToggleOptionSync({
    required UuidValue sessionId,
    required String arg,
    dynamic hint,
  }) =>
      false;

  @override
  String translate({
    required String name,
    required String locale,
    dynamic hint,
  }) =>
      name;

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';

  @override
  Future<String> mainGetOption({required String key, dynamic hint}) async => '';

  @override
  Future<bool> optionSynced({dynamic hint}) async => true;

  @override
  bool isDisableAb({dynamic hint}) => true;

  @override
  bool isDisableGroupPanel({dynamic hint}) => true;

  @override
  bool isDisableAccount({dynamic hint}) => true;
}

void main() {
  late bool prevIsTest;
  setUpAll(() {
    prevIsTest = common.isTest;
    common.isTest = true;
  });
  tearDownAll(() {
    common.isTest = prevIsTest;
  });

  group('MobileConnectStageMetrics & 4-stage telemetry', () {
    test(
        'parses stringified and numeric event payloads and computes first_frame_ms',
        () {
      final parsed = MobileConnectStageMetrics.tryParse({
        'prep_ms': '12',
        'signaling_ms': '180',
        'transport_ms': '140',
        'auth_ms': '68',
        'mode': 'known_relay_fast',
        'transport': 'Relay',
        'direct': 'false',
      });
      expect(parsed, isNotNull);
      expect(parsed!.prepMs, 12);
      expect(parsed.signalingMs, 180);
      expect(parsed.transportMs, 140);
      expect(parsed.authMs, 68);
      expect(parsed.mode, 'known_relay_fast');
      expect(parsed.transport, 'Relay');
      expect(parsed.direct, isFalse);

      // 1000 - (12 + 180 + 140 + 68) = 600ms first-frame image time
      expect(parsed.computeFirstFrameMs(totalConnectMs: 1000), 600);
      expect(
        parsed.formatCompact(totalConnectMs: 1000),
        'sig 180 / tr 140 / img 600',
      );
      // Before first frame arrives, displays auth stage cleanly
      expect(parsed.formatCompact(), 'sig 180 / tr 140 / auth 68');
    });

    test('includes prep stage when prepMs >= 50 and clamps negative img diff to 0',
        () {
      final slowPrep = MobileConnectStageMetrics.tryParse({
        'prep_ms': 120,
        'signaling_ms': 200,
        'transport_ms': 150,
        'auth_ms': 80,
        'direct': true,
      });
      expect(slowPrep, isNotNull);
      expect(slowPrep!.direct, isTrue);
      expect(slowPrep.computeFirstFrameMs(totalConnectMs: 500), 0);
      expect(
        slowPrep.formatCompact(totalConnectMs: 950),
        'p 120 / sig 200 / tr 150 / img 400',
      );
      expect(
        slowPrep.formatDetailed(totalConnectMs: 950),
        contains('prep=120ms sig=200ms tr=150ms auth=80ms img=400ms'),
      );
    });

    test('rejects missing or negative stage values safely', () {
      expect(MobileConnectStageMetrics.tryParse({}), isNull);
      expect(
        MobileConnectStageMetrics.tryParse({
          'prep_ms': '-1',
          'signaling_ms': '10',
          'transport_ms': '20',
        }),
        isNull,
      );
      expect(
        MobileConnectStageMetrics.tryParse({
          'prep_ms': 'not-a-number',
          'signaling_ms': '10',
          'transport_ms': '20',
        }),
        isNull,
      );
    });
  });

  group('formatAdaptiveConnectionRoute', () {
    test('formats all P2P and Relay transport variants accurately', () {
      expect(
        formatAdaptiveConnectionRoute(direct: null, streamType: ''),
        isNull,
      );
      expect(
        formatAdaptiveConnectionRoute(direct: true, streamType: 'WebRTC'),
        (label: 'P2P (WebRTC)', isDirect: true),
      );
      expect(
        formatAdaptiveConnectionRoute(direct: true, streamType: 'WebRTC/IPv6'),
        (label: 'P2P (IPv6+WebRTC)', isDirect: true),
      );
      expect(
        formatAdaptiveConnectionRoute(direct: true, streamType: 'IPv6'),
        (label: 'P2P (IPv6+UDP)', isDirect: true),
      );
      expect(
        formatAdaptiveConnectionRoute(direct: true, streamType: 'UDP'),
        (label: 'P2P (IPv4+UDP)', isDirect: true),
      );
      expect(
        formatAdaptiveConnectionRoute(direct: true, streamType: 'TCP'),
        (label: 'P2P (TCP)', isDirect: true),
      );
      expect(
        formatAdaptiveConnectionRoute(direct: true, streamType: ''),
        (label: 'P2P', isDirect: true),
      );

      // Relay routes: TURN-UDP, TCP, WSS-443
      expect(
        formatAdaptiveConnectionRoute(direct: false, streamType: 'WebRTC'),
        (label: 'Relay (TURN-UDP)', isDirect: false),
      );
      expect(
        formatAdaptiveConnectionRoute(direct: false, streamType: 'WebRTC/IPv6'),
        (label: 'Relay (TURN-UDP)', isDirect: false),
      );
      expect(
        formatAdaptiveConnectionRoute(direct: false, streamType: 'TURN-UDP'),
        (label: 'Relay (TURN-UDP)', isDirect: false),
      );
      expect(
        formatAdaptiveConnectionRoute(direct: false, streamType: 'Relay'),
        (label: 'Relay (TCP)', isDirect: false),
      );
      expect(
        formatAdaptiveConnectionRoute(direct: false, streamType: 'WSS-443'),
        (label: 'Relay (WSS-443)', isDirect: false),
      );
      expect(
        formatAdaptiveConnectionRoute(direct: false, streamType: 'WebSocket'),
        (label: 'Relay (WSS-443)', isDirect: false),
      );
      expect(
        formatAdaptiveConnectionRoute(direct: false, streamType: ''),
        (label: 'Relay', isDirect: false),
      );
    });
  });

  group('QualityMonitor HUD widget integration', () {
    testWidgets('renders Connect ms, Stages breakdown, and 4-route Conn labels',
        (tester) async {
      platformFFI.setBindingForTesting(_AdaptiveFakeBinding());
      final ffi = FFI(null);
      await ffi.qualityMonitorModel.checkShowQualityMonitor(ffi.sessionId);
      final listener = ffi.ffiModel.startEventListener(ffi.sessionId, 'peer-1');

      await listener({
        'name': 'connection_ready',
        'secure': 'true',
        'direct': 'false',
        'stream_type': 'WSS-443',
      });
      await listener({
        'name': kAdaptiveConnectTimingEventName,
        'prep_ms': '5',
        'signaling_ms': '180',
        'transport_ms': '140',
        'auth_ms': '95',
        'mode': 'known_relay_fast',
        'transport': 'WSS-443',
        'direct': 'false',
      });
      ffi.qualityMonitorModel.recordFirstFrameConnectMs(1020);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: QualityMonitor(ffi.qualityMonitorModel),
          ),
        ),
      );

      expect(find.text('Conn'), findsOneWidget);
      expect(find.text('Relay (WSS-443)'), findsOneWidget);
      expect(find.text('Connect'), findsOneWidget);
      expect(find.text('1020ms'), findsOneWidget);
      expect(find.text('Stages'), findsOneWidget);
      expect(find.text('sig 180 / tr 140 / img 600'), findsOneWidget);

      // Transition to Relay (TURN-UDP)
      await listener({
        'name': 'connection_ready',
        'secure': 'true',
        'direct': 'false',
        'stream_type': 'WebRTC',
      });
      await tester.pump();
      expect(find.text('Relay (TURN-UDP)'), findsOneWidget);

      // Upgrade to P2P (WebRTC)
      await listener({
        'name': 'connection_ready',
        'secure': 'true',
        'direct': 'true',
        'stream_type': 'WebRTC',
      });
      await tester.pump();
      expect(find.text('P2P (WebRTC)'), findsOneWidget);

      // Reset clears stage telemetry cleanly
      ffi.qualityMonitorModel.resetSessionMetrics();
      expect(ffi.qualityMonitorModel.data.connectStages, isNull);
    });
  });

  group('FirstFrameTimeoutRecoveryController', () {
    testWidgets(
        '9s timeout triggers 1x reliable-relay recovery; another 9s shows diagnostic with Retry/Cancel',
        (tester) async {
      var active = true;
      var hasFrame = false;
      var blocked = false;
      var relayRecoveries = 0;
      var diagnosticShown = 0;
      var manualRetries = 0;
      var cancels = 0;
      VoidCallback? capturedRetry;
      VoidCallback? capturedCancel;

      final ctrl = FirstFrameTimeoutRecoveryController(
        timeout: const Duration(seconds: 9),
        isSessionActive: () => active,
        hasFrame: () => hasFrame,
        isBlockedByAuthOrPermission: () => blocked,
        onTriggerRelayRecovery: () async {
          relayRecoveries++;
        },
        onShowDiagnostic: (onRetry, onCancel) {
          diagnosticShown++;
          capturedRetry = onRetry;
          capturedCancel = onCancel;
        },
        onManualRetry: () => manualRetries++,
        onCancelSession: () => cancels++,
      );
      addTearDown(ctrl.dispose);

      ctrl.onWaitingForImageShown();
      expect(ctrl.phase, FirstFrameRecoveryPhase.waitingInitial);
      expect(ctrl.hasActiveTimer, isTrue);

      // Idempotent duplicate notifications do not stack timers
      ctrl.onWaitingForImageShown();

      await tester.pump(const Duration(seconds: 8));
      expect(relayRecoveries, 0);
      expect(diagnosticShown, 0);

      // At 9s: automatically triggers 1 bounded reliable-relay recovery
      await tester.pump(const Duration(seconds: 1));
      expect(relayRecoveries, 1);
      expect(ctrl.recoveryCount, 1);
      expect(ctrl.phase, FirstFrameRecoveryPhase.recoveringRelay);
      expect(diagnosticShown, 0);

      // Repeated waiting notification during recovery does NOT loop recoveries
      ctrl.onWaitingForImageShown();
      await tester.pump(const Duration(seconds: 8));
      expect(relayRecoveries, 1);
      expect(diagnosticShown, 0);

      // At 18s (second 9s window): stops looping and shows actionable diagnostic
      await tester.pump(const Duration(seconds: 1));
      expect(relayRecoveries, 1);
      expect(diagnosticShown, 1);
      expect(ctrl.phase, FirstFrameRecoveryPhase.diagnosticShown);
      expect(ctrl.hasActiveTimer, isFalse);

      // No further retries even after 60s
      await tester.pump(const Duration(seconds: 60));
      expect(relayRecoveries, 1);
      expect(diagnosticShown, 1);

      // One-tap Retry resets state and invokes manual retry
      expect(capturedRetry, isNotNull);
      capturedRetry!();
      expect(manualRetries, 1);
      expect(ctrl.phase, FirstFrameRecoveryPhase.idle);

      // Cancel callback invokes session close
      capturedCancel!();
      expect(cancels, 1);
    });

    testWidgets(
        'frame arrival before 9s or during recovery cancels timers cleanly',
        (tester) async {
      var hasFrame = false;
      var relayRecoveries = 0;
      var diagnostics = 0;
      var cancelledCount = 0;

      final ctrl = FirstFrameTimeoutRecoveryController(
        timeout: const Duration(seconds: 9),
        isSessionActive: () => true,
        hasFrame: () => hasFrame,
        isBlockedByAuthOrPermission: () => false,
        onTriggerRelayRecovery: () async => relayRecoveries++,
        onShowDiagnostic: (_, __) => diagnostics++,
        onManualRetry: () {},
        onCancelSession: () {},
        onRecoveryCancelled: () => cancelledCount++,
      );
      addTearDown(ctrl.dispose);

      // Case 1: frame arrives at 3s -> zero recovery
      ctrl.onWaitingForImageShown();
      await tester.pump(const Duration(seconds: 3));
      hasFrame = true;
      ctrl.onFirstFrameArrived();
      expect(ctrl.phase, FirstFrameRecoveryPhase.completed);
      expect(ctrl.hasActiveTimer, isFalse);
      expect(cancelledCount, 1);
      await tester.pump(const Duration(seconds: 30));
      expect(relayRecoveries, 0);
      expect(diagnostics, 0);

      // Case 2: frame arrives during recovery at 12s -> cancels diagnostic
      ctrl.resetForManualRetry();
      hasFrame = false;
      ctrl.onWaitingForImageShown();
      await tester.pump(const Duration(seconds: 9));
      expect(relayRecoveries, 1);
      expect(ctrl.phase, FirstFrameRecoveryPhase.recoveringRelay);

      await tester.pump(const Duration(seconds: 3));
      hasFrame = true;
      ctrl.onFirstFrameArrived();
      expect(ctrl.phase, FirstFrameRecoveryPhase.completed);
      expect(ctrl.hasActiveTimer, isFalse);

      await tester.pump(const Duration(seconds: 30));
      expect(diagnostics, 0);
    });

    testWidgets(
        'never fires when session is closed, disposed, or blocked by auth/approval/permission',
        (tester) async {
      var active = true;
      var blocked = true;
      var recoveries = 0;
      var diagnostics = 0;

      final ctrl = FirstFrameTimeoutRecoveryController(
        timeout: const Duration(seconds: 9),
        isSessionActive: () => active,
        hasFrame: () => false,
        isBlockedByAuthOrPermission: () => blocked,
        onTriggerRelayRecovery: () async => recoveries++,
        onShowDiagnostic: (_, __) => diagnostics++,
        onManualRetry: () {},
        onCancelSession: () {},
      );
      addTearDown(ctrl.dispose);

      // Blocked by password/approval/permission at entry
      ctrl.onWaitingForImageShown();
      await tester.pump(const Duration(seconds: 20));
      expect(recoveries, 0);
      expect(diagnostics, 0);

      // Starts waiting, then auth/permission prompt appears mid-wait
      blocked = false;
      ctrl.onWaitingForImageShown();
      await tester.pump(const Duration(seconds: 4));
      blocked = true;
      ctrl.onAuthOrPermissionPrompted();
      await tester.pump(const Duration(seconds: 20));
      expect(recoveries, 0);
      expect(diagnostics, 0);

      // Starts waiting, then session closes before 9s
      blocked = false;
      ctrl.onWaitingForImageShown();
      await tester.pump(const Duration(seconds: 5));
      active = false;
      await tester.pump(const Duration(seconds: 20));
      expect(recoveries, 0);
      expect(diagnostics, 0);
    });

    testWidgets(
        'FirstFrameDiagnosticDialog renders actionable host causes and Retry/Cancel buttons',
        (tester) async {
      var retried = false;
      var cancelled = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FirstFrameDiagnosticDialog(
              onRetry: () => retried = true,
              onCancel: () => cancelled = true,
            ),
          ),
        ),
      );

      expect(find.text(kFirstFrameDiagnosticTitle), findsOneWidget);
      expect(find.textContaining('息屏/盒盖'), findsOneWidget);
      expect(find.textContaining('录屏权限'), findsOneWidget);

      await tester.tap(find.text('重试'));
      expect(retried, isTrue);

      await tester.tap(find.text('取消'));
      expect(cancelled, isTrue);
    });
  });

  group('AdaptiveP2pUpgradeCoordinator', () {
    testWidgets(
        'performs silent frame-preserving handoff with input guard until post-reconnect frame',
        (tester) async {
      final guardHistory = <bool>[];
      var reconnectCalls = 0;
      var frameCleared = false;

      final coordinator = AdaptiveP2pUpgradeCoordinator(
        peerId: 'mac-123',
        isSessionActive: () => true,
        isForceRelay: () => false,
        isForegrounded: () => true,
        hasFrame: () => !frameCleared,
        hasActiveTransferOrVoice: () => false,
        hasOpenDialog: () => false,
        performSilentReconnect: () async {
          reconnectCalls++;
        },
        onInputGuardChanged: guardHistory.add,
      );
      addTearDown(coordinator.dispose);

      final accepted = coordinator.handleUpgradeReadyEvent({
        'peer': 'mac-123',
        'direct_rtt_ms': '14',
        'relay_rtt_ms': '45',
        'transport': 'WebRTC',
        'round': '1',
      });

      expect(accepted, isTrue);
      expect(reconnectCalls, 1);
      expect(frameCleared, isFalse);
      expect(coordinator.isUpgrading, isTrue);
      expect(coordinator.isInputGuarded, isTrue);
      expect(guardHistory, [true]);

      // Duplicate event for same round is ignored while upgrading
      expect(
        coordinator.handleUpgradeReadyEvent({
          'peer': 'mac-123',
          'direct_rtt_ms': '14',
          'relay_rtt_ms': '45',
          'transport': 'WebRTC',
          'round': '1',
        }),
        isFalse,
      );

      // Pre-reconnect stale video frame does NOT prematurely unlock guard
      coordinator.onVideoFrameRendered();
      expect(coordinator.isInputGuarded, isTrue);

      // Post-reconnect connection_ready + first P2P frame completes handoff
      coordinator.onConnectionReady(direct: true);
      coordinator.onVideoFrameRendered();
      expect(coordinator.state, AdaptiveP2pUpgradeState.completed);
      expect(coordinator.upgradedToDirect, isTrue);
      expect(coordinator.isInputGuarded, isFalse);
      expect(guardHistory, [true, false]);
    });

    test(
        'blocks when force-relay, backgrounded, file/voice active, dialog open, no frame, or stale/wrong peer',
        () {
      var active = true;
      var forceRelay = false;
      var foregrounded = true;
      var hasFrame = true;
      var busyTransferOrVoice = false;
      var openDialog = false;
      var reconnects = 0;

      final coordinator = AdaptiveP2pUpgradeCoordinator(
        peerId: 'mac-123',
        isSessionActive: () => active,
        isForceRelay: () => forceRelay,
        isForegrounded: () => foregrounded,
        hasFrame: () => hasFrame,
        hasActiveTransferOrVoice: () => busyTransferOrVoice,
        hasOpenDialog: () => openDialog,
        performSilentReconnect: () async => reconnects++,
        onInputGuardChanged: (_) {},
      );

      final validEvt = {
        'peer': 'mac-123',
        'direct_rtt_ms': '18',
        'relay_rtt_ms': '48',
        'transport': 'WebRTC',
        'round': '2',
      };

      // Force-relay guardrail: NEVER upgrades
      forceRelay = true;
      expect(coordinator.handleUpgradeReadyEvent(validEvt), isFalse);
      forceRelay = false;

      // Backgrounded guardrail
      foregrounded = false;
      expect(coordinator.handleUpgradeReadyEvent(validEvt), isFalse);
      foregrounded = true;

      // Active file transfer or voice call guardrail
      busyTransferOrVoice = true;
      expect(coordinator.handleUpgradeReadyEvent(validEvt), isFalse);
      busyTransferOrVoice = false;

      // Modal dialog open guardrail
      openDialog = true;
      expect(coordinator.handleUpgradeReadyEvent(validEvt), isFalse);
      openDialog = false;

      // No rendered frame guardrail
      hasFrame = false;
      expect(coordinator.handleUpgradeReadyEvent(validEvt), isFalse);
      hasFrame = true;

      // Session inactive guardrail
      active = false;
      expect(coordinator.handleUpgradeReadyEvent(validEvt), isFalse);
      active = true;

      // Wrong peer or invalid payload
      expect(
        coordinator.handleUpgradeReadyEvent({...validEvt, 'peer': 'other-mac'}),
        isFalse,
      );
      expect(
        coordinator.handleUpgradeReadyEvent({...validEvt, 'direct_rtt_ms': '0'}),
        isFalse,
      );
      expect(reconnects, 0);

      // Once all guards pass, round 2 is accepted (rejected attempts did not poison round tracking)
      expect(coordinator.handleUpgradeReadyEvent(validEvt), isTrue);
      expect(reconnects, 1);

      // Release via dialog/error interrupt -> resets to idle; stale round 1 & duplicate round 2 still rejected
      coordinator.onDialogOrErrorShown();
      expect(coordinator.state, AdaptiveP2pUpgradeState.idle);
      expect(coordinator.isInputGuarded, isFalse);
      expect(
        coordinator.handleUpgradeReadyEvent({...validEvt, 'round': '1'}),
        isFalse,
      );
      expect(coordinator.handleUpgradeReadyEvent(validEvt), isFalse);
      expect(reconnects, 1);

      coordinator.dispose();
    });

    testWidgets(
        'releases input guard cleanly on bounded timeout and honors lifecycle backgrounding',
        (tester) async {
      final guardHistory = <bool>[];
      final coordinator = AdaptiveP2pUpgradeCoordinator(
        peerId: 'mac-123',
        observeAppLifecycle: true,
        isSessionActive: () => true,
        isForceRelay: () => false,
        isForegrounded: () => true,
        hasFrame: () => true,
        hasActiveTransferOrVoice: () => false,
        hasOpenDialog: () => false,
        performSilentReconnect: () async {},
        onInputGuardChanged: guardHistory.add,
        guardTimeout: const Duration(seconds: 4),
      );
      addTearDown(coordinator.dispose);

      // Backgrounded via WidgetsBindingObserver blocks upgrade
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      expect(
        coordinator.handleUpgradeReadyEvent({
          'peer': 'mac-123',
          'direct_rtt_ms': '15',
          'relay_rtt_ms': '40',
          'transport': 'IPv6',
          'round': '1',
        }),
        isFalse,
      );

      // Resumed allows upgrade
      coordinator.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(
        coordinator.handleUpgradeReadyEvent({
          'peer': 'mac-123',
          'direct_rtt_ms': '15',
          'relay_rtt_ms': '40',
          'transport': 'IPv6',
          'round': '1',
        }),
        isTrue,
      );
      expect(coordinator.isInputGuarded, isTrue);

      // Failsafe timeout unlocks input after 4s even if no frame arrives
      await tester.pump(const Duration(seconds: 4));
      expect(coordinator.isInputGuarded, isFalse);
      expect(coordinator.state, AdaptiveP2pUpgradeState.idle);
      expect(guardHistory, [true, false]);
    });

    test('routes adaptive_p2p_upgrade_ready and connect_timing_stages through FfiModel event listener',
        () async {
      platformFFI.setBindingForTesting(_AdaptiveFakeBinding());

      final ffi = FFI(null);
      Map<String, dynamic>? receivedUpgrade;
      Map<String, dynamic>? receivedTiming;
      ffi.ffiModel.onAdaptiveP2pUpgradeReady = (evt) => receivedUpgrade = evt;
      ffi.ffiModel.onAdaptiveConnectTimingStages = (evt) => receivedTiming = evt;
      final listener = ffi.ffiModel.startEventListener(ffi.sessionId, 'mac-123');

      await listener({
        'name': kAdaptiveConnectTimingEventName,
        'prep_ms': '0',
        'signaling_ms': '110',
        'transport_ms': '85',
        'auth_ms': '40',
        'mode': 'known_relay_fast',
        'transport': 'Relay',
        'direct': 'false',
      });
      await listener({
        'name': kAdaptiveP2pUpgradeEventName,
        'peer': 'mac-123',
        'direct_rtt_ms': '19',
        'relay_rtt_ms': '52',
        'transport': 'WebRTC',
        'round': '3',
      });

      expect(receivedTiming, isNotNull);
      expect(ffi.qualityMonitorModel.data.connectStages?.signalingMs, 110);
      expect(receivedUpgrade, isNotNull);
      expect(receivedUpgrade!['direct_rtt_ms'], '19');
      expect(receivedUpgrade!['transport'], 'WebRTC');
    });
  });
}
