import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart' show ever;
import 'package:flutter_hbb/common.dart' as common;
import 'package:flutter_hbb/common/widgets/dialog.dart'
    show showConnEndAuditDialogCloseCanceled;
import 'package:flutter_hbb/common/widgets/overlay.dart';
import 'package:flutter_hbb/common/widgets/remote_input.dart'
    show RawKeyFocusScope;
import 'package:flutter_hbb/consts.dart'
    show kMsgboxTextWaitingForImage, kOptionAllowAskForNoteAtEndOfConnection;
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:uuid/uuid.dart';
import 'package:flutter_hbb/mobile/mobile_adaptive_connect.dart';
import 'package:flutter_hbb/mobile/mobile_power_keepalive.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart' show stateGlobal;
import 'package:flutter_test/flutter_test.dart';

class _AdaptiveFakeBinding extends Fake implements RustdeskImpl {
  bool showQualityMonitor = true;
  int sentKeyEvents = 0;
  bool allowAuditNote = false;
  String auditServer = '';
  String auditGuid = '';
  String lastAuditNote = '';
  bool willCloseSession = true;
  Completer<String>? pendingApiServer;
  final Map<String, String> localOptions = <String, String>{};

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
  String mainGetLocalOption({required String key, dynamic hint}) {
    if (key == kOptionAllowAskForNoteAtEndOfConnection) {
      return allowAuditNote ? 'Y' : '';
    }
    return localOptions[key] ?? '';
  }

  @override
  Future<void> mainSetLocalOption({
    required String key,
    required String value,
    dynamic hint,
  }) async {
    localOptions[key] = value;
  }

  @override
  String sessionGetAuditServerSync({
    required UuidValue sessionId,
    required String typ,
    dynamic hint,
  }) =>
      auditServer;

  @override
  String sessionGetAuditGuid({
    required UuidValue sessionId,
    dynamic hint,
  }) =>
      auditGuid;

  @override
  String sessionGetLastAuditNote({
    required UuidValue sessionId,
    dynamic hint,
  }) =>
      lastAuditNote;

  @override
  bool willSessionCloseCloseSession({
    required UuidValue sessionId,
    dynamic hint,
  }) =>
      willCloseSession;

  @override
  bool mainIsOptionFixed({required String key, dynamic hint}) => false;

  @override
  Future<String> mainGetApiServer({dynamic hint}) async =>
      pendingApiServer != null ? await pendingApiServer!.future : '';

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

  @override
  Future<void> mainLoadRecentPeers({dynamic hint}) async {}

  @override
  bool isSupportMultiUiSession({required String version, dynamic hint}) =>
      false;

  @override
  int peerGetSessionsCount({
    required String id,
    required int connType,
    dynamic hint,
  }) =>
      1;

  @override
  String sessionGetUseAllMyDisplaysForTheRemoteSession({
    required UuidValue sessionId,
    dynamic hint,
  }) =>
      '';

  @override
  Future<void> sessionOnWaitingForImageDialogShow({
    required UuidValue sessionId,
    dynamic hint,
  }) async {}

  @override
  Future<void> sessionSetSize({
    required UuidValue sessionId,
    required int display,
    required int width,
    required int height,
    dynamic hint,
  }) async {}

  @override
  Future<void> sessionInputOsPassword({
    required UuidValue sessionId,
    required String value,
    dynamic hint,
  }) async {}

  @override
  Future<void> sessionRefresh({
    required UuidValue sessionId,
    required int display,
    dynamic hint,
  }) async {}

  @override
  Future<void> sessionSwitchDisplay({
    required bool isDesktop,
    required UuidValue sessionId,
    required Int32List value,
    dynamic hint,
  }) async {}

  @override
  Future<String?> sessionGetOption({
    required UuidValue sessionId,
    required String arg,
    dynamic hint,
  }) async =>
      '';

  @override
  Future<void> sessionPeerOption({
    required UuidValue sessionId,
    required String name,
    required String value,
    dynamic hint,
  }) async {}

  @override
  String mainGetPeerOptionSync({
    required String id,
    required String key,
    dynamic hint,
  }) =>
      '';

  @override
  Future<void> sessionReconnect({
    required UuidValue sessionId,
    required bool forceRelay,
    dynamic hint,
  }) async {}

  @override
  Future<String?> sessionGetViewStyle({
    required UuidValue sessionId,
    dynamic hint,
  }) async =>
      null;

  @override
  Future<String?> sessionGetScrollStyle({
    required UuidValue sessionId,
    dynamic hint,
  }) async =>
      null;

  @override
  Future<int?> sessionGetEdgeScrollEdgeThickness({
    required UuidValue sessionId,
    dynamic hint,
  }) async =>
      100;

  @override
  Future<String?> sessionGetKeyboardMode({
    required UuidValue sessionId,
    dynamic hint,
  }) async =>
      'legacy';

  @override
  Future<void> sessionSetKeyboardMode({
    required UuidValue sessionId,
    required String value,
    dynamic hint,
  }) async {}

  @override
  bool sessionIsKeyboardModeSupported({
    required UuidValue sessionId,
    required String mode,
    dynamic hint,
  }) =>
      true;

  @override
  String mainGetInputSource({dynamic hint}) => 'Input source 2';

  @override
  Future<void> sessionSendMouse({
    required UuidValue sessionId,
    required String msg,
    dynamic hint,
  }) async {}

  @override
  Future<void> sessionInputKey({
    required UuidValue sessionId,
    required String name,
    required bool down,
    required bool press,
    required bool alt,
    required bool ctrl,
    required bool shift,
    required bool command,
    dynamic hint,
  }) async {
    sentKeyEvents++;
  }

  @override
  Future<void> sessionHandleFlutterKeyEvent({
    required UuidValue sessionId,
    required String character,
    required int usbHid,
    required int lockModes,
    required bool downOrUp,
    dynamic hint,
  }) async {
    sentKeyEvents++;
  }

  @override
  void sessionNextRgba({
    required UuidValue sessionId,
    required int display,
    dynamic hint,
  }) {}

  @override
  int versionToNumber({required String v, dynamic hint}) {
    final parts = v.split('.');
    var n = 0;
    for (final p in parts.take(3)) {
      n = n * 1000 + (int.tryParse(p) ?? 0);
    }
    return n;
  }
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

    test(
        'rejects delayed older-round upgrade event when activeRound advanced via connect_timing_stages',
        () {
      var reconnects = 0;
      final coordinator = AdaptiveP2pUpgradeCoordinator(
        peerId: 'mac-123',
        isSessionActive: () => true,
        isForceRelay: () => false,
        isForegrounded: () => true,
        hasFrame: () => true,
        hasActiveTransferOrVoice: () => false,
        hasOpenDialog: () => false,
        performSilentReconnect: () async => reconnects++,
        onInputGuardChanged: (_) {},
      );
      addTearDown(coordinator.dispose);

      // Round 1 connected, then an ordinary reconnect moved the session to Round 2
      // WITHOUT round 1 ever triggering an upgrade.
      coordinator.onConnectionReady(direct: false, round: 1);
      coordinator.onConnectionReady(direct: false, round: 2);
      expect(coordinator.activeRound, 2);

      // Delayed upgrade-ready event from stale round 1 MUST be rejected.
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
      expect(reconnects, 0);

      // Matching current round 2 IS accepted.
      expect(
        coordinator.handleUpgradeReadyEvent({
          'peer': 'mac-123',
          'direct_rtt_ms': '14',
          'relay_rtt_ms': '45',
          'transport': 'WebRTC',
          'round': '2',
        }),
        isTrue,
      );
      expect(reconnects, 1);
    });

    testWidgets(
        '4s guard timeout with PeerInfo/connection_ready but ZERO frames cancels handoff instead of unlocking over frozen frame',
        (tester) async {
      final guardHistory = <bool>[];
      var timedOutWithoutFrameCount = 0;

      final coordinator = AdaptiveP2pUpgradeCoordinator(
        peerId: 'mac-123',
        isSessionActive: () => true,
        isForceRelay: () => false,
        isForegrounded: () => true,
        hasFrame: () => true,
        hasActiveTransferOrVoice: () => false,
        hasOpenDialog: () => false,
        performSilentReconnect: () async {},
        onInputGuardChanged: guardHistory.add,
        onHandoffTimedOutWithoutFrame: () => timedOutWithoutFrameCount++,
        guardTimeout: const Duration(seconds: 4),
      );
      addTearDown(coordinator.dispose);

      expect(
        coordinator.handleUpgradeReadyEvent({
          'peer': 'mac-123',
          'direct_rtt_ms': '15',
          'relay_rtt_ms': '45',
          'transport': 'WebRTC',
          'round': '1',
        }),
        isTrue,
      );
      // Replacement round connects (PeerInfo/connect_timing_stages), but zero
      // video frames arrive before the 4s guard expires.
      coordinator.onConnectionReady(direct: true, round: 2);
      expect(coordinator.isUpgrading, isTrue);
      expect(coordinator.isInputGuarded, isTrue);

      await tester.pump(const Duration(seconds: 4));

      // Must NOT mark completed; must cancel handoff & trigger fallback recovery!
      expect(coordinator.state, AdaptiveP2pUpgradeState.idle);
      expect(coordinator.upgradedToDirect, isFalse);
      expect(coordinator.isInputGuarded, isFalse);
      expect(timedOutWithoutFrameCount, 1);
      expect(guardHistory, [true, false]);
    });

    testWidgets(
        'IgnorePointer bound to coordinator.isInputGuarded blocks touch taps during silent handoff and re-enables after real frame',
        (tester) async {
      var canvasTaps = 0;
      final guarded = ValueNotifier<bool>(false);
      addTearDown(guarded.dispose);

      final coordinator = AdaptiveP2pUpgradeCoordinator(
        peerId: 'mac-123',
        isSessionActive: () => true,
        isForceRelay: () => false,
        isForegrounded: () => true,
        hasFrame: () => true,
        hasActiveTransferOrVoice: () => false,
        hasOpenDialog: () => false,
        performSilentReconnect: () async {},
        onInputGuardChanged: (g) => guarded.value = g,
      );
      addTearDown(coordinator.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<bool>(
              valueListenable: guarded,
              builder: (_, isGuarded, __) => IgnorePointer(
                ignoring: isGuarded,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => canvasTaps++,
                  child: const SizedBox.expand(child: Text('RemoteCanvas')),
                ),
              ),
            ),
          ),
        ),
      );

      // Before upgrade: canvas receives taps normally.
      await tester.tap(find.text('RemoteCanvas'));
      expect(canvasTaps, 1);

      // Start silent P2P upgrade: touch taps on canvas MUST be blocked.
      expect(
        coordinator.handleUpgradeReadyEvent({
          'peer': 'mac-123',
          'direct_rtt_ms': '12',
          'relay_rtt_ms': '45',
          'transport': 'WebRTC',
          'round': '1',
        }),
        isTrue,
      );
      await tester.pump();
      await tester.tap(find.text('RemoteCanvas'), warnIfMissed: false);
      expect(canvasTaps, 1);

      // Once replacement round connects AND delivers a real frame, taps resume.
      coordinator.onConnectionReady(direct: true, round: 2);
      coordinator.onVideoFrameRendered();
      await tester.pump();
      await tester.tap(find.text('RemoteCanvas'));
      expect(canvasTaps, 2);
    });
  });

  group('Regression: first-frame waiting/recovery, diagnostic preservation, and round-bound telemetry',
      () {
    testWidgets(
        'arms 9s recovery even when waiting dialog fires before pi.isSet and re-arms on later ordinary reconnects',
        (tester) async {
      var piIsSet = false;
      var hasFrame = false;
      var waitingDialogVisible = true;
      var relayRecoveries = 0;
      var diagnostics = 0;

      final ctrl = FirstFrameTimeoutRecoveryController(
        timeout: const Duration(seconds: 9),
        isSessionActive: () => true,
        hasFrame: () => hasFrame,
        // Mirrors remote_page.dart: does NOT gate on piIsSet!
        isBlockedByAuthOrPermission: () => !waitingDialogVisible,
        onTriggerRelayRecovery: () async => relayRecoveries++,
        onShowDiagnostic: (_, __) => diagnostics++,
        onManualRetry: () {},
        onCancelSession: () {},
      );
      addTearDown(ctrl.dispose);

      // Waiting dialog fires while pi.isSet is still false -> MUST arm 9s timer.
      expect(piIsSet, isFalse);
      ctrl.onWaitingForImageShown();
      expect(ctrl.phase, FirstFrameRecoveryPhase.waitingInitial);
      expect(ctrl.hasActiveTimer, isTrue);

      await tester.pump(const Duration(seconds: 9));
      expect(relayRecoveries, 1);
      expect(ctrl.phase, FirstFrameRecoveryPhase.recoveringRelay);

      // Frame arrives during recovery -> completes round 1.
      piIsSet = true;
      hasFrame = true;
      waitingDialogVisible = false;
      ctrl.onFirstFrameArrived();
      expect(ctrl.phase, FirstFrameRecoveryPhase.completed);

      // Later ordinary reconnect clears the frame & shows waiting dialog again.
      hasFrame = false;
      waitingDialogVisible = true;
      ctrl.onWaitingForImageShown();
      expect(ctrl.phase, FirstFrameRecoveryPhase.waitingInitial);
      expect(ctrl.hasActiveTimer, isTrue);

      // Must get full 9s recovery + 18s diagnostic again!
      await tester.pump(const Duration(seconds: 9));
      expect(relayRecoveries, 2);
      expect(ctrl.phase, FirstFrameRecoveryPhase.recoveringRelay);

      await tester.pump(const Duration(seconds: 9));
      expect(diagnostics, 1);
      expect(ctrl.phase, FirstFrameRecoveryPhase.diagnosticShown);
    });

    testWidgets(
        'late PeerInfo and waiting-for-image at 19s do NOT erase 18s diagnostic dialog until Retry or real frame',
        (tester) async {
      platformFFI.setBindingForTesting(_AdaptiveFakeBinding());
      final ffi = FFI(null);
      final overlayKeyState = common.OverlayKeyState();
      ffi.dialogManager.setOverlayState(overlayKeyState);

      await tester.pumpWidget(
        MaterialApp(
          home: Overlay(
            key: overlayKeyState.key,
            initialEntries: [
              OverlayEntry(
                builder: (_) => const Scaffold(body: SizedBox.expand()),
              ),
            ],
          ),
        ),
      );
      await tester.pump();

      var diagnosticActive = false;
      final diagTag = firstFrameDiagnosticDialogTag(ffi.sessionId);
      ffi.ffiModel.isFirstFrameDiagnosticActive = () => diagnosticActive;

      // Simulate 18s diagnostic Retry/Cancel dialog shown under its dedicated tag.
      diagnosticActive = true;
      ffi.dialogManager.show(
        (setState, close, context) => common.CustomAlertDialog(
          title: const Text(kFirstFrameDiagnosticTitle),
          content: const Text(kFirstFrameDiagnosticMessage),
          actions: [
            TextButton(onPressed: close, child: const Text('取消')),
            ElevatedButton(onPressed: close, child: const Text('重试')),
          ],
        ),
        tag: diagTag,
      );
      await tester.pumpAndSettle();
      expect(find.text(kFirstFrameDiagnosticTitle), findsOneWidget);
      expect(ffi.dialogManager.existing(diagTag), isTrue);

      // At 19s, slow recovery delivers PeerInfo + waiting-for-image with NO frame yet.
      await ffi.ffiModel.handlePeerInfo(
        {
          'version': '1.5.3',
          'username': 'alice',
          'hostname': 'mac-office',
          'platform': 'Mac OS',
          'sas_enabled': 'false',
          'current_display': '0',
          'displays': jsonEncode([
            {
              'x': 0,
              'y': 0,
              'width': 1920,
              'height': 1080,
              'cursor_embedded': false,
              'scale': 1.0,
            }
          ]),
          'features': jsonEncode({'privacy_mode': false}),
          'resolutions': jsonEncode({'resolutions': []}),
        },
        'peer-diag',
        false,
      );
      ffi.ffiModel.showConnectedWaitingForImage(
        ffi.dialogManager,
        ffi.sessionId,
        'success',
        'Successful',
        kMsgboxTextWaitingForImage,
      );
      await tester.pump();

      // Diagnostic dialog MUST still be visible and NOT replaced by waiting spinner!
      expect(ffi.dialogManager.existing(diagTag), isTrue);
      expect(
        ffi.dialogManager.existing('${ffi.sessionId}-waiting-for-image'),
        isFalse,
      );
      expect(find.text(kFirstFrameDiagnosticTitle), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);

      // When a real frame finally arrives, onEvent2UIRgba dismisses the diagnostic dialog.
      diagnosticActive = false;
      ffi.ffiModel.waitForFirstImage.value = true;
      await ffi.onEvent2UIRgba();
      await tester.pumpAndSettle();
      expect(ffi.dialogManager.existing(diagTag), isFalse);
      expect(find.text(kFirstFrameDiagnosticTitle), findsNothing);
    });

    test(
        'MobileConnectStageMetrics and QualityMonitorModel never mix round-1 totalConnectMs with round-2 stages',
        () {
      platformFFI.setBindingForTesting(_AdaptiveFakeBinding());
      final ffi = FFI(null);
      final qm = ffi.qualityMonitorModel;

      // Round 1 stages + first-frame stopwatch total = 1500ms.
      qm.updateConnectTimingStages({
        'round': '1',
        'prep_ms': '10',
        'signaling_ms': '100',
        'transport_ms': '90',
        'auth_ms': '50',
        'direct': 'false',
      });
      qm.recordFirstFrameConnectMs(1500, round: 1);
      expect(
        qm.data.connectStages!.computeFirstFrameMs(
          totalConnectMs: qm.data.firstFrameConnectMs,
          totalConnectRound: qm.data.firstFrameConnectRound,
        ),
        1250,
      );

      // Direct cross-round check: round 2 stages MUST NOT subtract round 1 totalConnectMs.
      final round2Stages = MobileConnectStageMetrics.tryParse({
        'round': '2',
        'prep_ms': '0',
        'signaling_ms': '200',
        'transport_ms': '300',
        'auth_ms': '100',
        'direct': 'true',
      })!;
      expect(
        round2Stages.computeFirstFrameMs(
          totalConnectMs: 400,
          totalConnectRound: 1,
        ),
        isNull,
      );
      expect(
        round2Stages.formatCompact(totalConnectMs: 400, totalConnectRound: 1),
        'sig 200 / tr 300 / auth 100',
      );

      // Updating QualityMonitorModel with round 2 stages automatically clears stale round 1 total.
      qm.updateConnectTimingStages({
        'round': '2',
        'prep_ms': '0',
        'signaling_ms': '200',
        'transport_ms': '300',
        'auth_ms': '100',
        'direct': 'true',
      });
      expect(qm.currentStageRound, 2);
      expect(qm.data.firstFrameConnectMs, isNull);
      expect(qm.data.firstFrameConnectRound, isNull);

      // Rust-reported exact per-round `first_frame_ms` is used directly when present.
      qm.updateConnectTimingStages({
        'round': '2',
        'prep_ms': '0',
        'signaling_ms': '200',
        'transport_ms': '300',
        'auth_ms': '100',
        'first_frame_ms': '340',
        'direct': 'true',
      });
      expect(qm.data.connectStages!.firstFrameMs, 340);
      expect(
        qm.data.connectStages!.formatCompact(),
        'sig 200 / tr 300 / img 340',
      );
    });

    testWidgets(
        'pre-decode timing event and layout-only notifyFrameLayoutChanged do NOT unlock handoff; real decoded frame DOES',
        (tester) async {
      platformFFI.setBindingForTesting(_AdaptiveFakeBinding());
      final ffi = FFI(null);
      final imageModel = ffi.imageModel;

      // Render an initial Round-1 RGBA frame so _image is preserved across
      // silent reconnect (hasFrame == true, seq == 1).
      final r1Recorder = ui.PictureRecorder();
      Canvas(r1Recorder).drawRect(const Rect.fromLTWH(0, 0, 2, 2), Paint());
      final r1Image = await r1Recorder.endRecording().toImage(2, 2);
      await imageModel.update(r1Image);
      expect(imageModel.hasFrame, isTrue);
      expect(imageModel.renderedFrameSeq, 1);

      final coordinator = AdaptiveP2pUpgradeCoordinator(
        peerId: 'mac-123',
        isSessionActive: () => true,
        isForceRelay: () => false,
        isForegrounded: () => true,
        hasFrame: () => imageModel.hasFrame,
        hasActiveTransferOrVoice: () => false,
        hasOpenDialog: () => false,
        performSilentReconnect: () async {},
        onInputGuardChanged: (_) {},
        getRenderedFrameSeq: () => imageModel.renderedFrameSeq,
      );
      addTearDown(coordinator.dispose);

      // Listen just like remote_page.dart does.
      void onImageChange() {
        if (imageModel.hasFrame) {
          coordinator.onVideoFrameRendered(
            renderedFrameSeq: imageModel.renderedFrameSeq,
          );
        }
      }

      imageModel.addListener(onImageChange);
      addTearDown(() => imageModel.removeListener(onImageChange));

      // Trigger silent handoff from Round 1 -> Round 2.
      expect(
        coordinator.handleUpgradeReadyEvent({
          'peer': 'mac-123',
          'direct_rtt_ms': '15',
          'relay_rtt_ms': '45',
          'transport': 'WebRTC',
          'round': '1',
        }),
        isTrue,
      );
      expect(coordinator.isInputGuarded, isTrue);

      // Replacement round connects (including pre-decode `first_frame_ms`),
      // PeerInfo triggers a layout-only notification, and Android emits a
      // gpuTexture:false fallback signal while stale r1Image is still on screen.
      // None of these is a new decoded frame, so handoff MUST remain guarded!
      coordinator.onConnectionReady(direct: true, round: 2);
      imageModel.notifyFrameLayoutChanged();
      await imageModel.onTextureFrame(0, gpuTexture: false);
      expect(imageModel.renderedFrameSeq, 1);
      expect(coordinator.isUpgrading, isTrue);
      expect(coordinator.isInputGuarded, isTrue);

      // Now a real decoded RGBA ui.Image lands in ImageModel.update ->
      // renderedFrameSeq advances to 2 and completes the handoff cleanly!
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.drawRect(const Rect.fromLTWH(0, 0, 2, 2), Paint());
      final picture = recorder.endRecording();
      final decodedImage = await picture.toImage(2, 2);
      addTearDown(decodedImage.dispose);
      await imageModel.update(decodedImage);

      expect(imageModel.renderedFrameSeq, 2);
      expect(coordinator.state, AdaptiveP2pUpgradeState.completed);
      expect(coordinator.isInputGuarded, isFalse);
    });

    testWidgets(
        'physical Bluetooth keyboard KeyDownEvent is blocked during handoff guard and resumes after unlock',
        (tester) async {
      final fake = _AdaptiveFakeBinding();
      platformFFI.setBindingForTesting(fake);
      stateGlobal.getInputSource(force: true);
      final ffi = FFI(null);
      final guarded = ValueNotifier<bool>(false);
      final focusNode = FocusNode();
      addTearDown(guarded.dispose);
      addTearDown(focusNode.dispose);

      final coordinator = AdaptiveP2pUpgradeCoordinator(
        peerId: 'mac-123',
        isSessionActive: () => true,
        isForceRelay: () => false,
        isForegrounded: () => true,
        hasFrame: () => true,
        hasActiveTransferOrVoice: () => false,
        hasOpenDialog: () => false,
        performSilentReconnect: () async {},
        onInputGuardChanged: (isGuarded) {
          ffi.inputModel.adaptiveHandoffInputGuarded = isGuarded;
          ffi.inputModel.keyboardInputAllowed = !isGuarded;
          guarded.value = isGuarded;
          if (isGuarded) {
            FocusManager.instance.primaryFocus?.unfocus();
          } else {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!guarded.value) {
                focusNode.requestFocus();
              }
            });
          }
        },
      );
      addTearDown(coordinator.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<bool>(
              valueListenable: guarded,
              builder: (_, isGuarded, __) => Focus(
                descendantsAreFocusable: !isGuarded,
                skipTraversal: isGuarded,
                onKeyEvent: (_, __) => isGuarded
                    ? KeyEventResult.handled
                    : KeyEventResult.ignored,
                child: IgnorePointer(
                  ignoring: isGuarded,
                  child: RawKeyFocusScope(
                    focusNode: focusNode,
                    inputModel: ffi.inputModel,
                    child: const SizedBox.expand(child: Text('RemoteSurface')),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      focusNode.requestFocus();
      await tester.pump();

      // Enter guarded handoff state: physical keyboard events MUST be blocked
      // both at the Focus wrapper AND directly at InputModel.handleKeyEvent.
      expect(
        coordinator.handleUpgradeReadyEvent({
          'peer': 'mac-123',
          'direct_rtt_ms': '14',
          'relay_rtt_ms': '45',
          'transport': 'WebRTC',
          'round': '1',
        }),
        isTrue,
      );
      await tester.pump();
      expect(ffi.inputModel.adaptiveHandoffInputGuarded, isTrue);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      // Direct InputModel call (simulating a lingering focused descendant)
      // must also be swallowed while guarded.
      final directResult = ffi.inputModel.handleKeyEvent(
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.keyA,
          logicalKey: LogicalKeyboardKey.keyA,
          timeStamp: Duration(milliseconds: 10),
        ),
      );
      expect(directResult, KeyEventResult.handled);
      expect(fake.sentKeyEvents, 0);

      // Once replacement round connects + renders frame, guard releases and
      // keyboard input resumes cleanly.
      coordinator.onConnectionReady(direct: true, round: 2);
      coordinator.onVideoFrameRendered();
      await tester.pump();
      await tester.pump();
      expect(ffi.inputModel.adaptiveHandoffInputGuarded, isFalse);
      expect(focusNode.hasFocus, isTrue);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      expect(fake.sentKeyEvents, greaterThan(0));
    });

    test(
        'onReconnectStarted invalidates queued stale older-round upgrade events before replacement timing arrives',
        () {
      var reconnects = 0;
      final coordinator = AdaptiveP2pUpgradeCoordinator(
        peerId: 'mac-123',
        isSessionActive: () => true,
        isForceRelay: () => false,
        isForegrounded: () => true,
        hasFrame: () => true,
        hasActiveTransferOrVoice: () => false,
        hasOpenDialog: () => false,
        performSilentReconnect: () async => reconnects++,
        onInputGuardChanged: (_) {},
      );
      addTearDown(coordinator.dispose);

      // Round 1 is active, then an ordinary reconnect starts BEFORE Round 2's
      // connect_timing_stages has arrived.
      coordinator.onConnectionReady(direct: false, round: 1);
      coordinator.onReconnectStarted();

      // Queued stale round-1 upgrade event arriving during reconnect MUST fail!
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
      expect(reconnects, 0);

      // Even a premature round-2 event before round-2 connect_timing_stages is blocked.
      expect(
        coordinator.handleUpgradeReadyEvent({
          'peer': 'mac-123',
          'direct_rtt_ms': '14',
          'relay_rtt_ms': '45',
          'transport': 'WebRTC',
          'round': '2',
        }),
        isFalse,
      );
      expect(reconnects, 0);

      // Once Round 2's connect_timing_stages arrives, stale round-1 is still
      // rejected, while fresh round-2 IS accepted.
      coordinator.onConnectionReady(direct: false, round: 2);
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
      expect(
        coordinator.handleUpgradeReadyEvent({
          'peer': 'mac-123',
          'direct_rtt_ms': '14',
          'relay_rtt_ms': '45',
          'transport': 'WebRTC',
          'round': '2',
        }),
        isTrue,
      );
      expect(reconnects, 1);
    });

    testWidgets(
        'Bluetooth modifier KeyUp during handoff guard clears cached ctrl so post-unlock tap is not Ctrl-click',
        (tester) async {
      final fake = _AdaptiveFakeBinding();
      platformFFI.setBindingForTesting(fake);
      final ffi = FFI(null);
      final input = ffi.inputModel;

      // Press Control while unguarded.
      input.ctrl = true;
      input.adaptiveHandoffInputGuarded = true;

      // Releasing Control during handoff must clear cached ctrl without sending key event.
      final res = input.handleKeyEvent(
        const KeyUpEvent(
          physicalKey: PhysicalKeyboardKey.controlLeft,
          logicalKey: LogicalKeyboardKey.controlLeft,
          timeStamp: Duration(milliseconds: 50),
        ),
      );
      expect(res, KeyEventResult.handled);
      expect(input.ctrl, isFalse);
      expect(fake.sentKeyEvents, 0);

      // Same cleanup for RawKeyUpEvent path (handleRawKeyEvent).
      input.alt = true;
      final rawRes = input.handleRawKeyEvent(
        // ignore: deprecated_member_use
        const RawKeyUpEvent(
          data: _FakeRawKeyEventData(
            logicalKey: LogicalKeyboardKey.altLeft,
            physicalKey: PhysicalKeyboardKey.altLeft,
          ),
        ),
      );
      expect(rawRes, KeyEventResult.handled);
      expect(input.alt, isFalse);
      expect(fake.sentKeyEvents, 0);
    });

    testWidgets(
        'remote-restart silent reconnect triggers onSilentReconnectStarted and cancels active handoff guard timer',
        (tester) async {
      final fake = _AdaptiveFakeBinding();
      platformFFI.setBindingForTesting(fake);
      final ffi = FFI(null);
      var timeoutFired = 0;
      var reconnects = 0;
      final coordinator = AdaptiveP2pUpgradeCoordinator(
        peerId: 'mac-123',
        guardTimeout: const Duration(seconds: 4),
        isSessionActive: () => true,
        isForceRelay: () => false,
        isForegrounded: () => true,
        hasFrame: () => true,
        hasActiveTransferOrVoice: () => false,
        hasOpenDialog: () => false,
        performSilentReconnect: () async => reconnects++,
        onInputGuardChanged: (_) {},
        onHandoffTimedOutWithoutFrame: () => timeoutFired++,
      );
      addTearDown(coordinator.dispose);

      ffi.ffiModel.onSilentReconnectStarted = () {
        ffi.imageModel.advanceDecodeEpoch();
        coordinator.onReconnectStarted();
      };

      // Start an active handoff in Round 1.
      coordinator.onConnectionReady(direct: false, round: 1);
      expect(
        coordinator.handleUpgradeReadyEvent({
          'peer': 'mac-123',
          'direct_rtt_ms': '10',
          'relay_rtt_ms': '45',
          'transport': 'WebRTC',
          'round': '1',
        }),
        isTrue,
      );
      expect(coordinator.isUpgrading, isTrue);

      // Remote host sends a silent 'restarting' control event (model.dart:940).
      ffi.ffiModel.handleMsgBox(
        {
          'type': 'restarting',
          'title': 'Restarting',
          'text': 'Connection in progress',
          'link': '',
        },
        ffi.sessionId,
        'mac-123',
      );

      // Active handoff must be cancelled immediately (no 4s frame-clearing timeout!)
      // and queued round-1 upgrade must be rejected.
      expect(coordinator.isUpgrading, isFalse);
      ffi.ffiModel.resetRestartReconnectState();
      await tester.pump(const Duration(seconds: 5));
      expect(timeoutFired, 0);
      expect(
        coordinator.handleUpgradeReadyEvent({
          'peer': 'mac-123',
          'direct_rtt_ms': '10',
          'relay_rtt_ms': '45',
          'transport': 'WebRTC',
          'round': '1',
        }),
        isFalse,
      );
    });

    testWidgets(
        'ImageModel.advanceDecodeEpoch discards in-flight RGBA decode from departing round',
        (tester) async {
      final fake = _AdaptiveFakeBinding();
      platformFFI.setBindingForTesting(fake);
      final ffi = FFI(null);
      ffi.id = 'mac-123';
      ffi.ffiModel.pi.displays.add(
        Display()
          ..width = 2
          ..height = 2,
      );
      final seqBefore = ffi.imageModel.renderedFrameSeq;
      final pixels = Uint8List(2 * 2 * 4);

      // Start an async RGBA decode for round 1 via onRgba inside runAsync, then
      // immediately advance decode epoch while decodeImageFromPixels is in flight
      // (as happens when a silent reconnect / new round begins before decode finishes).
      await tester.runAsync(() async {
        final decodeFut = ffi.imageModel.onRgba(0, pixels);
        ffi.imageModel.advanceDecodeEpoch();
        await decodeFut;
      });

      expect(ffi.imageModel.renderedFrameSeq, seqBefore);
      expect(ffi.imageModel.hasFrame, isFalse);

      // A subsequent decode in the new epoch succeeds and advances renderedFrameSeq.
      await tester.runAsync(() async {
        await ffi.imageModel.onRgba(0, pixels);
      });
      expect(ffi.imageModel.renderedFrameSeq, greaterThan(seqBefore));
      expect(ffi.imageModel.hasFrame, isTrue);
    });

    testWidgets(
        'waitForFirstImage production listener preserves in-flight current-round first RGBA decode',
        (tester) async {
      final fake = _AdaptiveFakeBinding();
      platformFFI.setBindingForTesting(fake);
      final ffi = FFI(null);
      ffi.id = 'mac-123';
      ffi.ffiModel.pi.displays.add(
        Display()
          ..width = 2
          ..height = 2,
      );
      final stopwatch = Stopwatch();
      var beginRoundCalls = 0;
      final worker = ever<bool>(ffi.ffiModel.waitForFirstImage, (waiting) {
        handleMobileWaitForFirstImageChanged(
          waiting: waiting,
          firstFrameRecovery: null,
          adaptiveP2pUpgrade: null,
          connectStopwatch: stopwatch,
          onBeginConnectRound: () => beginRoundCalls++,
          waitForImageDialogShow: ffi.ffiModel.waitForImageDialogShow.value,
          hasFrame: ffi.imageModel.hasFrame,
        );
      });
      addTearDown(worker.dispose);

      final seqBefore = ffi.imageModel.renderedFrameSeq;
      final pixels = Uint8List(2 * 2 * 4);

      // Simulate onEvent2UIRgba clearing waitForFirstImage, starting onRgba,
      // and handlePeerInfo resuming to set waitForFirstImage=true while the
      // current round's first RGBA frame is still decoding in flight.
      ffi.ffiModel.waitForFirstImage.value = false;
      await tester.runAsync(() async {
        final decodeFut = ffi.imageModel.onRgba(0, pixels);
        ffi.ffiModel.waitForFirstImage.value = true;
        await decodeFut;
      });

      expect(beginRoundCalls, 1);
      expect(ffi.imageModel.renderedFrameSeq, greaterThan(seqBefore));
      expect(ffi.imageModel.hasFrame, isTrue);
    });

    testWidgets(
        'ordinary FfiModel.reconnect advances decode epoch and discards departing-round RGBA decode',
        (tester) async {
      final fake = _AdaptiveFakeBinding();
      platformFFI.setBindingForTesting(fake);
      final ffi = FFI(null);
      final overlayKeyState = common.OverlayKeyState();
      ffi.dialogManager.setOverlayState(overlayKeyState);
      await tester.pumpWidget(
        MaterialApp(
          home: Overlay(
            key: overlayKeyState.key,
            initialEntries: [
              OverlayEntry(builder: (_) => const SizedBox.shrink()),
            ],
          ),
        ),
      );
      ffi.id = 'mac-123';
      ffi.ffiModel.pi.displays.add(
        Display()
          ..width = 2
          ..height = 2,
      );
      final seqBefore = ffi.imageModel.renderedFrameSeq;
      final pixels = Uint8List(2 * 2 * 4);

      await tester.runAsync(() async {
        final decodeFut = ffi.imageModel.onRgba(0, pixels);
        ffi.ffiModel.reconnect(ffi.dialogManager, ffi.sessionId, false);
        await decodeFut;
      });
      ffi.dialogManager.dismissAll();

      expect(ffi.imageModel.renderedFrameSeq, seqBefore);
      expect(ffi.imageModel.hasFrame, isFalse);
    });
  });

  group('KeepaliveResumeReconnectController', () {
    test(
        'suspends quietly on background timeout, ignores inactive peeks, and reconnects once on resumed',
        () {
      var active = true;
      var reconnects = 0;
      final controller = KeepaliveResumeReconnectController(
        isSessionActive: () => active,
        onReconnect: () {
          reconnects++;
          return true;
        },
        observeAppLifecycle: false,
      );

      controller.didChangeAppLifecycleState(AppLifecycleState.paused);
      final immediate = controller.onKeepaliveTimedOut();
      expect(immediate, isFalse);
      expect(controller.isSuspendedInBackground, isTrue);
      expect(reconnects, 0);

      // App-switcher peek (`inactive`) or `hidden` must not trigger background work.
      controller.didChangeAppLifecycleState(AppLifecycleState.hidden);
      controller.didChangeAppLifecycleState(AppLifecycleState.inactive);
      controller.didChangeAppLifecycleState(AppLifecycleState.paused);
      expect(reconnects, 0);
      expect(controller.isSuspendedInBackground, isTrue);

      // Returning to foreground triggers reconnect exactly once.
      controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(reconnects, 1);
      expect(controller.hasTriggeredReconnect, isTrue);
      expect(controller.reconnectTriggerCount, 1);

      // Repeated resumed or duplicate timeout calls are no-ops.
      controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(controller.onKeepaliveTimedOut(), isFalse);
      expect(reconnects, 1);

      controller.dispose();
    });

    test(
        'reconnects immediately when keepalive expiry is reconciled already in foreground',
        () {
      var reconnects = 0;
      final controller = KeepaliveResumeReconnectController(
        isSessionActive: () => true,
        onReconnect: () {
          reconnects++;
          return true;
        },
        observeAppLifecycle: false,
      );

      // App entered background, Dart was frozen past 30s, then resumed before
      // MobilePowerKeepalive reconciled the expired deadline/native token.
      controller.didChangeAppLifecycleState(AppLifecycleState.paused);
      controller.didChangeAppLifecycleState(AppLifecycleState.resumed);

      final immediate = controller.onKeepaliveTimedOut();
      expect(immediate, isTrue);
      expect(reconnects, 1);
      expect(controller.hasTriggeredReconnect, isTrue);

      // Duplicate timeout notifications cannot re-trigger.
      expect(controller.onKeepaliveTimedOut(), isFalse);
      expect(reconnects, 1);

      controller.dispose();
    });

    test(
        'stays suspended and retries on later resume when onReconnect yields (returns false)',
        () {
      var allowReconnect = false;
      var attempts = 0;
      final controller = KeepaliveResumeReconnectController(
        isSessionActive: () => true,
        onReconnect: () {
          attempts++;
          return allowReconnect;
        },
        observeAppLifecycle: false,
      );

      controller.didChangeAppLifecycleState(AppLifecycleState.paused);
      expect(controller.onKeepaliveTimedOut(), isFalse);

      // First resume yields (e.g. covered by an unowned route): must NOT burn
      // state to `reconnecting`.
      controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(attempts, 1);
      expect(controller.isSuspendedInBackground, isTrue);
      expect(controller.hasTriggeredReconnect, isFalse);

      // Subsequent resume after route becomes current succeeds.
      allowReconnect = true;
      controller.didChangeAppLifecycleState(AppLifecycleState.paused);
      controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(attempts, 2);
      expect(controller.hasTriggeredReconnect, isTrue);
      expect(controller.reconnectTriggerCount, 1);

      controller.dispose();
    });

    test(
        'handles reverse async race where user backgrounds again right before onKeepaliveTimedOut runs',
        () {
      var reconnects = 0;
      final controller = KeepaliveResumeReconnectController(
        isSessionActive: () => true,
        onReconnect: () {
          reconnects++;
          return true;
        },
        observeAppLifecycle: false,
      );

      controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
      // User locks phone again while sessionClose is awaiting.
      controller.didChangeAppLifecycleState(AppLifecycleState.paused);
      expect(controller.onKeepaliveTimedOut(), isFalse);
      expect(controller.isSuspendedInBackground, isTrue);
      expect(reconnects, 0);

      controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(reconnects, 1);
      controller.dispose();
    });

    test('never reconnects after dispose or when session becomes inactive', () {
      var active = true;
      var reconnects = 0;
      final controller = KeepaliveResumeReconnectController(
        isSessionActive: () => active,
        onReconnect: () {
          reconnects++;
          return true;
        },
        observeAppLifecycle: false,
      );

      controller.didChangeAppLifecycleState(AppLifecycleState.paused);
      expect(controller.onKeepaliveTimedOut(), isFalse);

      active = false;
      controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(reconnects, 0);

      active = true;
      controller.dispose();
      controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(controller.onKeepaliveTimedOut(), isFalse);
      expect(reconnects, 0);
    });

    testWidgets(
      'integrates with MobilePowerKeepalive across repeated >30s background cycles without infinite expiry loop',
      (tester) async {
        var now = DateTime(2026, 12, 8, 12, 0, 0);
        final keepalive = MobilePowerKeepaliveCoordinator(
          keepaliveDuration: const Duration(seconds: 30),
          now: () => now,
          bindLifecycleObserver: false,
          setAndroidBackgrounded: (_, {required timeout}) async {},
          endAndroidSession: (_, [__]) async {},
          reconcileExpiredNativeTokens: () async => const <String>{},
        );

        final closedTokens = <String>[];
        final reconnectedFromTokens = <String>[];
        KeepaliveResumeReconnectController? activeController;
        var activeToken = '';

        void attachCycle(String token) {
          activeToken = token;
          late final KeepaliveResumeReconnectController ctrl;
          ctrl = KeepaliveResumeReconnectController(
            isSessionActive: () =>
                activeToken == token && keepalive.isCurrentOwner(token),
            onReconnect: () {
              reconnectedFromTokens.add(token);
              ctrl.dispose();
              // Departing RemotePage.dispose() detaches the timed-out token
              // BEFORE the replacement RemotePage attaches its fresh token.
              keepalive.detachSession(token, closed: true);
              attachCycle('token-${reconnectedFromTokens.length + 1}');
              return true;
            },
            observeAppLifecycle: false,
          );
          activeController = ctrl;
          keepalive.attachSession(
            token: token,
            sessionId: 'mobile-const-session',
            getActiveDisplays: () => const [0],
            pauseVideo: () async {},
            resumeVideo: (_) async {},
            refreshVideo: (_) async {},
            getAudioDisabled: () async => true,
            toggleAudio: () async {},
            onTimeoutDisconnect: () async {
              closedTokens.add(token);
              ctrl.onKeepaliveTimedOut();
            },
          );
        }

        attachCycle('token-1');

        // Cycle 1: background > 30s -> disconnects in background, zero reconnects yet.
        keepalive.handleAppLifecycleState(AppLifecycleState.paused);
        activeController!.didChangeAppLifecycleState(AppLifecycleState.paused);
        now = now.add(const Duration(seconds: 31));
        await tester.pump(const Duration(seconds: 31));

        expect(closedTokens, ['token-1']);
        expect(reconnectedFromTokens, isEmpty);
        expect(activeController!.isSuspendedInBackground, isTrue);

        // Return to foreground -> auto-reconnects to fresh token-2 (no instant re-expire!).
        keepalive.handleAppLifecycleState(AppLifecycleState.resumed);
        activeController!.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await tester.pump();

        expect(reconnectedFromTokens, ['token-1']);
        expect(activeToken, 'token-2');
        expect(closedTokens, ['token-1']);
        expect(keepalive.isCurrentOwner('token-2'), isTrue);

        // Cycle 2: background > 30s again -> cleanly disconnects token-2 and
        // auto-reconnects to token-3 on foreground return.
        keepalive.handleAppLifecycleState(AppLifecycleState.paused);
        activeController!.didChangeAppLifecycleState(AppLifecycleState.paused);
        now = now.add(const Duration(seconds: 31));
        await tester.pump(const Duration(seconds: 31));

        expect(closedTokens, ['token-1', 'token-2']);
        expect(reconnectedFromTokens, ['token-1']);

        keepalive.handleAppLifecycleState(AppLifecycleState.resumed);
        activeController!.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await tester.pump();

        expect(reconnectedFromTokens, ['token-1', 'token-2']);
        expect(activeToken, 'token-3');
        expect(closedTokens, ['token-1', 'token-2']);

        activeController?.dispose();
        keepalive.detachSession(activeToken, closed: true);
      },
      variant: const TargetPlatformVariant(<TargetPlatform>{
        TargetPlatform.iOS,
        TargetPlatform.android,
      }),
    );
  });

  group('KeepaliveReconnectBridgePage', () {
    testWidgets(
        'waits for departing page full async teardown before mounting replacement without flashing home',
        (tester) async {
      final events = <String>[];
      final teardownCompleter = Completer<bool>();
      var aborted = false;
      final navKey = GlobalKey<NavigatorState>();

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          routes: {
            '/': (_) => const Scaffold(body: Text('HOME_SCREEN')),
          },
        ),
      );

      navKey.currentState!.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => _MockDepartingRemotePage(
            onDisposeStarted: () => events.add('old_dispose_start'),
            teardownCompleter: teardownCompleter,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('OLD_REMOTE'), findsOneWidget);

      final oldRoute = ModalRoute.of(tester.element(find.text('OLD_REMOTE')))!;
      navKey.currentState!.replace<void>(
        oldRoute: oldRoute,
        newRoute: PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
            waitForTeardown: teardownCompleter.future,
            buildTarget: () {
              events.add('new_target_built');
              return const Scaffold(body: Text('NEW_REMOTE'));
            },
            onCancel: () => navKey.currentState!.popUntil(
              ModalRoute.withName('/'),
            ),
            onAborted: () => aborted = true,
          ),
        ),
      );

      // Frame 1: bridge is visible, old page is disposing, home never flashes,
      // and new target must NOT mount before async teardown finishes.
      await tester.pump();
      expect(find.text(kKeepaliveResumeReconnectingText), findsOneWidget);
      expect(find.text('HOME_SCREEN'), findsNothing);
      expect(find.text('NEW_REMOTE'), findsNothing);
      expect(events, ['old_dispose_start']);

      // Complete async teardown (simulating GPU texture & FFI.close completion).
      events.add('old_dispose_done');
      teardownCompleter.complete(true);
      await tester.pump();
      await tester.pump();

      expect(find.text('NEW_REMOTE'), findsOneWidget);
      expect(find.text('HOME_SCREEN'), findsNothing);
      expect(aborted, isFalse);
      expect(
        events,
        ['old_dispose_start', 'old_dispose_done', 'new_target_built'],
      );
    });

    testWidgets(
        'holds target launch if app backgrounds or enters inactive right before target build frame',
        (tester) async {
      final teardownCompleter = Completer<bool>();
      final navKey = GlobalKey<NavigatorState>();
      var targetBuilt = 0;

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          routes: {
            '/': (_) => const Scaffold(body: Text('HOME_SCREEN')),
          },
        ),
      );

      navKey.currentState!.push<void>(
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
            waitForTeardown: teardownCompleter.future,
            buildTarget: () {
              targetBuilt++;
              return const Scaffold(body: Text('NEW_REMOTE'));
            },
            onCancel: () =>
                navKey.currentState!.popUntil(ModalRoute.withName('/')),
          ),
        ),
      );
      await tester.pump();
      expect(find.text(kKeepaliveResumeReconnectingText), findsOneWidget);

      // Teardown completes while resumed, scheduling the target launch frame;
      // before that frame renders, the user pulls down the notification shade
      // (`inactive`). build() must re-check foreground eligibility synchronously
      // and hold mounting the replacement until `resumed` returns.
      teardownCompleter.complete(true);
      await Future<void>.microtask(() {});
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      await tester.pump();

      expect(targetBuilt, 0);
      expect(find.text('NEW_REMOTE'), findsNothing);

      // Also holds through `paused`.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(targetBuilt, 0);

      // User returns to foreground -> now replacement mounts synchronously in build().
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump();

      expect(targetBuilt, 1);
      expect(find.text('NEW_REMOTE'), findsOneWidget);
    });

    testWidgets(
        'user tapping cancel returns to home and never mounts replacement after late teardown',
        (tester) async {
      final teardownCompleter = Completer<bool>();
      final navKey = GlobalKey<NavigatorState>();
      var targetBuilt = 0;
      var cancelCalls = 0;
      var abortedCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          routes: {
            '/': (_) => const Scaffold(body: Text('HOME_SCREEN')),
          },
        ),
      );

      navKey.currentState!.push<void>(
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
            waitForTeardown: teardownCompleter.future,
            buildTarget: () {
              targetBuilt++;
              return const Scaffold(body: Text('NEW_REMOTE'));
            },
            onCancel: () {
              cancelCalls++;
              navKey.currentState!.popUntil(ModalRoute.withName('/'));
            },
            onAborted: () => abortedCalls++,
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(cancelCalls, 1);
      expect(abortedCalls, 1);
      expect(find.text('HOME_SCREEN'), findsOneWidget);

      // Late teardown completion must not resurrect the remote page.
      teardownCompleter.complete(true);
      await tester.pump();
      expect(targetBuilt, 0);
      expect(find.text('HOME_SCREEN'), findsOneWidget);
    });

    testWidgets(
        'system back (maybePop) on bridge cancels cleanly and never launches replacement',
        (tester) async {
      final teardownCompleter = Completer<bool>();
      final navKey = GlobalKey<NavigatorState>();
      var targetBuilt = 0;
      var cancelCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          routes: {
            '/': (_) => const Scaffold(body: Text('HOME_SCREEN')),
          },
        ),
      );

      navKey.currentState!.push<void>(
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
            waitForTeardown: teardownCompleter.future,
            buildTarget: () {
              targetBuilt++;
              return const Scaffold(body: Text('NEW_REMOTE'));
            },
            onCancel: () {
              cancelCalls++;
              navKey.currentState!.popUntil(ModalRoute.withName('/'));
            },
          ),
        ),
      );
      await tester.pump();

      await navKey.currentState!.maybePop();
      await tester.pumpAndSettle();

      expect(cancelCalls, 1);
      expect(find.text('HOME_SCREEN'), findsOneWidget);

      teardownCompleter.complete(true);
      await tester.pump();
      expect(targetBuilt, 0);
    });

    testWidgets(
        'removes itself without launching target or calling onAborted when superseded by a newer session',
        (tester) async {
      final teardownCompleter = Completer<bool>();
      final navKey = GlobalKey<NavigatorState>();
      var superseded = false;
      var targetBuilt = 0;
      var abortedCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          routes: {
            '/': (_) => const Scaffold(body: Text('HOME_SCREEN')),
          },
        ),
      );

      navKey.currentState!.push<void>(
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
            waitForTeardown: teardownCompleter.future,
            isSuperseded: () => superseded,
            buildTarget: () {
              targetBuilt++;
              return const Scaffold(body: Text('NEW_REMOTE'));
            },
            onCancel: () {},
            onAborted: () => abortedCalls++,
          ),
        ),
      );
      await tester.pump();

      superseded = true;
      teardownCompleter.complete(true);
      await tester.pump();
      await tester.pump();

      expect(targetBuilt, 0);
      expect(abortedCalls, 0);
      expect(find.text('HOME_SCREEN'), findsOneWidget);
    });

    testWidgets(
        'pops owned modal sheet above remote route but never pops another pushed PageRoute (Peer B)',
        (tester) async {
      final teardownCompleter = Completer<bool>();
      final navKey = GlobalKey<NavigatorState>();

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          routes: {
            '/': (_) => const Scaffold(body: Text('HOME_SCREEN')),
          },
        ),
      );

      navKey.currentState!.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => _MockDepartingRemotePage(
            onDisposeStarted: () {},
            teardownCompleter: teardownCompleter,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final remoteCtx = tester.element(find.text('OLD_REMOTE'));
      final remoteRoute = ModalRoute.of(remoteCtx)!;
      final nav = remoteRoute.navigator!;

      // Scenario 1: Explicit deep-link connection pushes Peer B PageRoute on top
      // of expired Peer A BEFORE Peer B's first frame bumps mobileStartEpoch.
      nav.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('PEER_B_REMOTE')),
        ),
      );
      expect(remoteRoute.isCurrent, isFalse);
      nav.popUntil((r) => identical(r, remoteRoute) || r is! PopupRoute);
      expect(remoteRoute.isCurrent, isFalse);
      await tester.pumpAndSettle();
      expect(find.text('PEER_B_REMOTE'), findsOneWidget);

      // Pop Peer B so we can verify owned PopupRoute dismissal next.
      nav.pop();
      await tester.pumpAndSettle();
      expect(remoteRoute.isCurrent, isTrue);

      // Scenario 2: Owned ModalBottomSheet (PopupRoute) above Peer A IS popped.
      unawaited(
        showModalBottomSheet<void>(
          context: remoteCtx,
          builder: (_) => const SizedBox(
            height: 120,
            child: Center(child: Text('ACTION_DRAWER')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('ACTION_DRAWER'), findsOneWidget);
      expect(remoteRoute.isCurrent, isFalse);

      nav.popUntil((r) => identical(r, remoteRoute) || r is! PopupRoute);
      expect(remoteRoute.isCurrent, isTrue);
      nav.replace<void>(
        oldRoute: remoteRoute,
        newRoute: PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
            waitForTeardown: teardownCompleter.future,
            buildTarget: () => const Scaffold(body: Text('NEW_REMOTE')),
            onCancel: () => nav.popUntil(ModalRoute.withName('/')),
          ),
        ),
      );

      await tester.pump();
      teardownCompleter.complete(true);
      await tester.pumpAndSettle();

      expect(find.text('ACTION_DRAWER'), findsNothing);
      expect(find.text('NEW_REMOTE'), findsOneWidget);
    });

    testWidgets(
        'never launches target when teardown fails, rejects, or exceeds teardownTimeout',
        (tester) async {
      final navKey = GlobalKey<NavigatorState>();
      var targetBuilt = 0;
      var cancelCalls = 0;
      var abortedCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          routes: {
            '/': (_) => const Scaffold(body: Text('HOME_SCREEN')),
          },
        ),
      );

      // Case 1: teardownTimeout expires while teardown is still in flight.
      // Default failure path removes ONLY the bridge route synchronously (never
      // invoking global popUntil) and fires onAborted.
      final stuckCompleter = Completer<bool>();
      navKey.currentState!.push<void>(
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
            waitForTeardown: stuckCompleter.future,
            teardownTimeout: const Duration(milliseconds: 50),
            buildTarget: () {
              targetBuilt++;
              return const Scaffold(body: Text('NEW_REMOTE'));
            },
            onCancel: () {
              cancelCalls++;
              navKey.currentState!.popUntil(ModalRoute.withName('/'));
            },
            onAborted: () => abortedCalls++,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pumpAndSettle();
      expect(targetBuilt, 0);
      expect(cancelCalls, 0);
      expect(abortedCalls, 1);
      expect(find.text('HOME_SCREEN'), findsOneWidget);

      // Case 2: teardown completes with `false` (aborted/incomplete).
      navKey.currentState!.push<void>(
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
            waitForTeardown: Future<bool>.value(false),
            buildTarget: () {
              targetBuilt++;
              return const Scaffold(body: Text('NEW_REMOTE'));
            },
            onCancel: () => cancelCalls++,
            onAborted: () => abortedCalls++,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(targetBuilt, 0);
      expect(cancelCalls, 0);
      expect(abortedCalls, 2);
      expect(find.text('HOME_SCREEN'), findsOneWidget);

      // Case 3: teardown future completes with an error.
      final errorCompleter = Completer<bool>();
      navKey.currentState!.push<void>(
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
            waitForTeardown: errorCompleter.future,
            buildTarget: () {
              targetBuilt++;
              return const Scaffold(body: Text('NEW_REMOTE'));
            },
            onCancel: () => cancelCalls++,
            onAborted: () => abortedCalls++,
          ),
        ),
      );
      await tester.pump();
      errorCompleter.completeError(StateError('dispose failed'));
      await tester.pumpAndSettle();
      expect(targetBuilt, 0);
      expect(cancelCalls, 0);
      expect(abortedCalls, 3);
      expect(find.text('HOME_SCREEN'), findsOneWidget);
    });

    testWidgets(
        're-evaluates and launches target automatically when a covering route dismisses after successful teardown',
        (tester) async {
      final teardownCompleter = Completer<bool>();
      final navKey = GlobalKey<NavigatorState>();
      var targetBuilt = 0;

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          routes: {
            '/': (_) => const Scaffold(body: Text('HOME_SCREEN')),
          },
        ),
      );

      navKey.currentState!.push<void>(
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
            waitForTeardown: teardownCompleter.future,
            buildTarget: () {
              targetBuilt++;
              return const Scaffold(body: Text('NEW_REMOTE'));
            },
            onCancel: () {},
          ),
        ),
      );
      await tester.pump();

      // Cover the bridge with a temporary route, complete teardown while covered.
      navKey.currentState!.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('TEMP_COVER')),
        ),
      );
      await tester.pumpAndSettle();
      teardownCompleter.complete(true);
      await tester.pump();
      await tester.pump();
      expect(targetBuilt, 0);
      expect(find.text('TEMP_COVER'), findsOneWidget);

      // Dismiss the covering route while still foregrounded: bridge must
      // automatically launch NEW_REMOTE without waiting for another app resume.
      navKey.currentState!.pop();
      await tester.pumpAndSettle();
      expect(targetBuilt, 1);
      expect(find.text('NEW_REMOTE'), findsOneWidget);
    });

    testWidgets(
        'default teardown failure clears an expired remote page underneath back to home while keeping any Peer C pushed after untouched',
        (tester) async {
      final stuckCompleter = Completer<bool>();
      final navKey = GlobalKey<NavigatorState>();
      var targetBuilt = 0;
      var cancelCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          routes: {
            '/': (_) => const Scaffold(body: Text('HOME_SCREEN')),
          },
        ),
      );

      // Push an expired Peer A route underneath Peer B's bridge.
      navKey.currentState!.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('EXPIRED_PEER_A')),
        ),
      );
      await tester.pumpAndSettle();

      navKey.currentState!.push<void>(
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
            waitForTeardown: stuckCompleter.future,
            teardownTimeout: const Duration(milliseconds: 50),
            buildTarget: () {
              targetBuilt++;
              return const Scaffold(body: Text('PEER_B_REPLACEMENT'));
            },
            onCancel: () => cancelCalls++,
          ),
        ),
      );
      await tester.pump();

      // Timeout fires while B's bridge is current -> synchronously pops back to
      // Home, clearing both B's bridge and expired Peer A underneath.
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pumpAndSettle();
      expect(targetBuilt, 0);
      expect(cancelCalls, 0);
      expect(find.text('EXPIRED_PEER_A'), findsNothing);
      expect(find.text('HOME_SCREEN'), findsOneWidget);

      // Now verify Peer C pushed immediately after timeout is never popped.
      final stuckCompleter2 = Completer<bool>();
      navKey.currentState!.push<void>(
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
            waitForTeardown: stuckCompleter2.future,
            teardownTimeout: const Duration(milliseconds: 50),
            buildTarget: () {
              targetBuilt++;
              return const Scaffold(body: Text('PEER_B_REPLACEMENT'));
            },
            onCancel: () => cancelCalls++,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      navKey.currentState!.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('PEER_C_REMOTE')),
        ),
      );
      await tester.pumpAndSettle();

      expect(targetBuilt, 0);
      expect(cancelCalls, 0);
      expect(find.text('PEER_C_REMOTE'), findsOneWidget);
    });

    testWidgets(
        'bridge covered by newly pushed Peer B removes only itself on timeout without popping Peer B',
        (tester) async {
      final stuckCompleter = Completer<bool>();
      final navKey = GlobalKey<NavigatorState>();
      var targetBuilt = 0;
      var cancelCalls = 0;
      var abortedCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          routes: {
            '/': (_) => const Scaffold(body: Text('HOME_SCREEN')),
          },
        ),
      );

      navKey.currentState!.push<void>(
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
            waitForTeardown: stuckCompleter.future,
            teardownTimeout: const Duration(milliseconds: 50),
            isSuperseded: () => false,
            buildTarget: () {
              targetBuilt++;
              return const Scaffold(body: Text('PEER_A_REPLACEMENT'));
            },
            onCancel: () {
              cancelCalls++;
              navKey.currentState!.popUntil(ModalRoute.withName('/'));
            },
            onAborted: () => abortedCalls++,
          ),
        ),
      );
      await tester.pump();

      // Push Peer B on top of A's bridge BEFORE Peer B's initState advances
      // mobileStartEpoch (so isSuperseded() is still false!).
      navKey.currentState!.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('PEER_B_REMOTE')),
        ),
      );

      // Let A's teardown timeout expire while Peer B is covering A's bridge.
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pumpAndSettle();

      expect(targetBuilt, 0);
      expect(cancelCalls, 0);
      expect(abortedCalls, 0);
      expect(find.text('PEER_B_REMOTE'), findsOneWidget);
    });
  });

  group('Keepalive expiry resource cleanup helpers', () {
    testWidgets(
      'releaseIosBackgroundKeepaliveSession invokes endSession on iOS, returns false on PlatformException, and is a no-op on Android',
      (tester) async {
        const channel =
            MethodChannel('com.orbilume.lumedesk/background_keepalive');
        final calls = <MethodCall>[];
        var shouldFail = false;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            calls.add(call);
            if (shouldFail) {
              throw PlatformException(code: 'failed', message: 'boom');
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
        });

        final ok = await releaseIosBackgroundKeepaliveSession('sid-42');
        expect(ok, isTrue);
        if (defaultTargetPlatform == TargetPlatform.iOS) {
          expect(calls, hasLength(1));
          expect(calls.single.method, 'endSession');
          expect(calls.single.arguments, {'sessionId': 'sid-42'});

          shouldFail = true;
          final failed = await releaseIosBackgroundKeepaliveSession('sid-42');
          expect(failed, isFalse);
        } else {
          expect(calls, isEmpty);
        }
      },
      variant: const TargetPlatformVariant(<TargetPlatform>{
        TargetPlatform.iOS,
        TargetPlatform.android,
      }),
    );

    testWidgets(
        'FfiModel.cancelPendingReconnectTimer stops a scheduled showMsgBox retry timer',
        (tester) async {
      final ffi = FFI(null);
      final overlayKeyState = common.OverlayKeyState();
      ffi.dialogManager.setOverlayState(overlayKeyState);
      await tester.pumpWidget(
        MaterialApp(
          home: Overlay(
            key: overlayKeyState.key,
            initialEntries: [
              OverlayEntry(builder: (_) => const SizedBox.shrink()),
            ],
          ),
        ),
      );

      // Schedule a 1s retry timer via showMsgBox(hasRetry: true).
      await ffi.ffiModel.showMsgBox(
        ffi.sessionId,
        'error',
        'Connection Error',
        'timeout',
        '',
        true,
        ffi.dialogManager,
      );
      ffi.dialogManager.dismissAll();

      // Canceling the model retry timer at keepalive expiry ensures no
      // background reconnect timer fires or recreates a Connecting dialog.
      ffi.ffiModel.cancelPendingReconnectTimer();
      await tester.pump(const Duration(seconds: 5));
      expect(find.byType(common.CustomAlertDialog), findsNothing);
    });

    test(
        'resolvePreservedAuditGuid always prefers opening session GUID over later live session GUID',
        () {
      expect(
        resolvePreservedAuditGuid(
          initialGuid: 'guid-session-A',
          liveGuid: 'guid-session-B',
        ),
        'guid-session-A',
      );
      expect(
        resolvePreservedAuditGuid(
          initialGuid: 'guid-session-A',
          liveGuid: '',
        ),
        'guid-session-A',
      );
      expect(
        resolvePreservedAuditGuid(
          initialGuid: '',
          liveGuid: 'guid-session-B',
        ),
        'guid-session-B',
      );
    });

    testWidgets(
        'showConnEndAuditDialogCloseCanceled claims action before async note save so Escape cannot trigger a second reconnect',
        (tester) async {
      final fake = bind as _AdaptiveFakeBinding;
      fake.allowAuditNote = true;
      fake.auditServer = 'https://audit.example.com';
      fake.auditGuid = 'guid-live-1';
      fake.lastAuditNote = '';
      addTearDown(() {
        fake.allowAuditNote = false;
        fake.auditServer = '';
        fake.auditGuid = '';
        fake.lastAuditNote = '';
        fake.pendingApiServer = null;
      });

      final ffi = FFI(null);
      final overlayKeyState = common.OverlayKeyState();
      ffi.dialogManager.setOverlayState(overlayKeyState);
      await tester.pumpWidget(
        MaterialApp(
          home: Overlay(
            key: overlayKeyState.key,
            initialEntries: [
              OverlayEntry(builder: (_) => const SizedBox.shrink()),
            ],
          ),
        ),
      );

      final reconnectOverrides = <bool?>[];
      ffi.ffiModel.onAuditDialogCanceledWhileClosed = ({bool? forceRelay}) {
        reconnectOverrides.add(forceRelay);
      };

      // Case 1: relay-hint2 opens -> user enters a note -> keepalive closes
      // session -> user taps "Connect via relay" while note save is pending ->
      // pressing Escape during pending save must NOT fire a competing reconnect.
      final apiCompleter = Completer<String>();
      fake.pendingApiServer = apiCompleter;
      final relayFuture = showConnEndAuditDialogCloseCanceled(
        ffi: ffi,
        type: 'relay-hint2',
        title: 'Connection Error',
        text: 'direct failed',
      );
      await tester.pumpAndSettle();
      expect(
        ffi.dialogManager.existing(connEndAuditDialogTag(ffi.sessionId)),
        isTrue,
      );

      await tester.enterText(find.byType(TextField), 'ticket #123');
      ffi.closed = true;
      fake.auditGuid = 'guid-other-session-B';

      await tester.tap(find.text('Connect via relay'));
      // Activate Retry in the same frame BEFORE pump rebuilds the buttons:
      // synchronous claim guard must prevent Retry from firing forceRelay: false.
      await tester.tap(find.text('Retry'));
      await tester.pump();
      // Escape while save is still awaiting must also be ignored.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(reconnectOverrides, isEmpty);

      apiCompleter.complete('');
      await tester.pumpAndSettle();
      expect(await relayFuture, isTrue);
      expect(reconnectOverrides, [true]);

      // Case 2: relay-hint opens -> keepalive closes session -> user cancels
      // via Escape -> callback fires once so the closed page does not strand.
      fake.pendingApiServer = null;
      fake.auditGuid = 'guid-live-2';
      ffi.closed = false;
      final escFuture = showConnEndAuditDialogCloseCanceled(
        ffi: ffi,
        type: 'relay-hint',
        title: 'Connection Error',
        text: 'direct failed',
      );
      await tester.pumpAndSettle();
      ffi.closed = true;
      fake.auditGuid = '';

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(await escFuture, isTrue);
      expect(reconnectOverrides, [true, null]);

      // Case 3: Peer A has an open relay-hint2 audit dialog; Peer B starts
      // (advancing mobileStartEpoch) and calls dismissAll(). Peer A's audit
      // dialog must return `true` (close canceled) so Peer A's caller never
      // invokes closeConnection() and pops Peer B to Home.
      fake.auditGuid = 'guid-live-3';
      ffi.closed = false;
      final supersededFuture = showConnEndAuditDialogCloseCanceled(
        ffi: ffi,
        type: 'relay-hint2',
        title: 'Connection Error',
        text: 'direct failed',
      );
      await tester.pumpAndSettle();
      ffi.closed = true;
      // Simulate Peer B starting and dismissing dialogs on the shared manager.
      ffi.mobileReset();
      ffi.dialogManager.dismissAll();
      await tester.pumpAndSettle();
      expect(await supersededFuture, isTrue);
      expect(reconnectOverrides, [true, null]);
    });
  });
}

class _MockDepartingRemotePage extends StatefulWidget {
  const _MockDepartingRemotePage({
    required this.onDisposeStarted,
    required this.teardownCompleter,
  });

  final VoidCallback onDisposeStarted;
  final Completer<bool> teardownCompleter;

  @override
  State<_MockDepartingRemotePage> createState() =>
      _MockDepartingRemotePageState();
}

class _MockDepartingRemotePageState extends State<_MockDepartingRemotePage> {
  @override
  void dispose() {
    widget.onDisposeStarted();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return const Scaffold(body: Text('OLD_REMOTE'));
  }
}

// ignore: deprecated_member_use
class _FakeRawKeyEventData extends RawKeyEventData {
  const _FakeRawKeyEventData({
    required this.logicalKey,
    required this.physicalKey,
  });

  @override
  final LogicalKeyboardKey logicalKey;

  @override
  final PhysicalKeyboardKey physicalKey;

  @override
  String get keyLabel => '';

  @override
  // ignore: deprecated_member_use
  bool isModifierPressed(ModifierKey key, {KeyboardSide side = KeyboardSide.any}) =>
      false;

  @override
  // ignore: deprecated_member_use
  KeyboardSide? getModifierSide(ModifierKey key) => null;
}
