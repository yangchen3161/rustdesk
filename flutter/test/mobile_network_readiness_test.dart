import 'dart:async';
import 'dart:convert';
import 'dart:math' show Point;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' as common;
import 'package:flutter_hbb/common/widgets/remote_input.dart';
import 'package:flutter_hbb/consts.dart'
    show kOptionAllowAskForNoteAtEndOfConnection, kOptionTouchMode;
import 'package:flutter_hbb/generated_bridge.dart' hide Display;
import 'package:uuid/uuid.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_virtual_mouse_overlay.dart';
import 'package:flutter_hbb/mobile/mobile_network_readiness.dart';
import 'package:flutter_hbb/mobile/pages/remote_page.dart'
    show ImagePaint, SilentResumeStatusBanner, SilentResumeTouchBarrier;
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_hbb/models/desktop_render_texture.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/image.dart' show ImagePainter;
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:get/get.dart' show Obx, Rx;
import 'package:uuid/uuid.dart';

class _Binding extends Fake implements RustdeskImpl {
  final reconnects = <(common.SessionID, bool)>[];
  final switchedDisplays = <List<int>>[];

  final inputs = <String>[];
  final gpuRegistrations = <(int, int)>[];
  final refreshedDisplays = <int>[];
  final nextRgbaDisplays = <int>[];
  final displayUpdates = <String>[];

  @override
  void sessionRegisterGpuTexture({
    required common.SessionID sessionId,
    required int display,
    required int ptr,
    dynamic hint,
  }) {
    gpuRegistrations.add((display, ptr));
  }

  @override
  Future<void> sessionSendPointer({
    required common.SessionID sessionId,
    required String msg,
    dynamic hint,
  }) async {
    inputs.add(jsonDecode(msg)['v']['t'] as String);
  }

  @override
  Future<void> sessionSendMouse({
    required common.SessionID sessionId,
    required String msg,
    dynamic hint,
  }) async {
    inputs.add(jsonDecode(msg)['type'] as String);
  }

  @override
  Future<void> sessionReconnect({
    required common.SessionID sessionId,
    required bool forceRelay,
    dynamic hint,
  }) async {
    reconnects.add((sessionId, forceRelay));
  }

  @override
  Future<void> sessionSwitchDisplay({
    required bool isDesktop,
    required common.SessionID sessionId,
    required Int32List value,
    dynamic hint,
  }) async {
    switchedDisplays.add(value.toList());
  }

  @override
  String translate({
    required String name,
    required String locale,
    dynamic hint,
  }) =>
      name;

  @override
  Future<void> sessionSetSize({
    required common.SessionID sessionId,
    required int display,
    required int width,
    required int height,
    dynamic hint,
  }) async {
    displayUpdates.add('size $display ${width}x$height');
  }

  @override
  Future<void> sessionRefresh({
    required common.SessionID sessionId,
    required int display,
    dynamic hint,
  }) async {
    refreshedDisplays.add(display);
    displayUpdates.add('refresh $display');
  }

  @override
  void sessionNextRgba({
    required common.SessionID sessionId,
    required int display,
    dynamic hint,
  }) {
    nextRgbaDisplays.add(display);
  }

  @override
  Future<void> sessionOnWaitingForImageDialogShow({
    required common.SessionID sessionId,
    dynamic hint,
  }) async {}

  @override
  Future<void> sessionInputOsPassword({
    required common.SessionID sessionId,
    required String value,
    dynamic hint,
  }) async {}

  @override
  bool isDisableAccount({dynamic hint}) => true;

  @override
  Future<void> mainLoadRecentPeers({dynamic hint}) async {}

  @override
  bool isSupportMultiUiSession({required String version, dynamic hint}) => true;

  @override
  int peerGetSessionsCount({
    required String id,
    required int connType,
    dynamic hint,
  }) =>
      1;

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      key == kOptionAllowAskForNoteAtEndOfConnection
          ? 'N'
          : (key == kOptionTouchMode ? 'Y' : 'Y');

  @override
  Future<bool?> sessionGetRemember({
    required common.SessionID sessionId,
    dynamic hint,
  }) async =>
      false;

  @override
  int versionToNumber({required String v, dynamic hint}) => 1;

  @override
  bool sessionGetToggleOptionSync({
    required common.SessionID sessionId,
    required String arg,
    dynamic hint,
  }) =>
      false;

  @override
  String? sessionGetUseAllMyDisplaysForTheRemoteSession({
    required common.SessionID sessionId,
    dynamic hint,
  }) =>
      '';
}

class _Input extends InputModel {
  _Input(FFI session) : super(WeakReference(session));

  @override
  Point handlePointerDevicePos(
          String kind, double x, double y, bool isMove, String evtType,
          {bool onExit = false,
          int buttons = 1,
          bool moveCanvas = true,
          bool edgeScroll = false}) =>
      Point(x, y);

  @override
  bool get useEdgeScroll => false;

  final mouseEvents = <(String, MouseButtons)>[];
  @override
  bool get keyboardPerm => true;
  @override
  bool get isViewCamera => false;
  @override
  Future<void> sendMouse(String type, MouseButtons button) async {
    mouseEvents.add((type, button));
  }

  @override
  bool setRelativeMouseMode(bool enabled) => true;

  @override
  Future<void> updateKeyboardMode() async {}
}

class _Chat extends Fake implements ChatModel {
  @override
  final voiceCallStatus = Rx(VoiceCallStatus.notStarted);
}

class _MobileModel extends FfiModel {
  _MobileModel(FFI session) : super(WeakReference(session));

  @override
  Future<void> checkDesktopKeyboardMode() async {}

  @override
  Future<void> updateCurDisplay(
    common.SessionID sessionId, {
    updateCursorPos = false,
  }) async {}
}

class _Frames extends Fake implements ImageModel {
  @override
  bool hasFrame = true;

  @override
  void clearImage() {
    hasFrame = false;
  }
}

class _Canvas extends Fake implements CanvasModel {
  @override
  bool get locked => false;
  @override
  Future<void> updateViewStyle({refreshMousePos = true, notify = true}) async {}

  @override
  Future<void> updateScrollStyle() async {}

  @override
  Future<void> initializeEdgeScrollEdgeThickness() async {}
}

class _Cursor extends Fake implements CursorModel {
  @override
  bool get lastIsBlocked => false;
  @override
  Rect? get keyHelpToolsRectToAdjustCanvas => null;
  @override
  bool get gotMouseControl => true;
  @override
  bool get isPeerControlProtected => false;
  @override
  bool isInRemoteRect(Offset offset) => true;
  @override
  Future<bool> move(double x, double y) async => true;

  @override
  void updateDisplayOrigin(double x, double y, {updateCursorPos = true}) {}
}

class _Dialogs extends common.OverlayDialogManager {
  final loading = <String>[];
  VoidCallback? cancelLoading;
  final tags = <String?>[];

  @override
  void dismissAll() {
    tags.clear();
    super.dismissAll();
  }

  @override
  Future<T?> show<T>(
    common.DialogBuilder builder, {
    bool clickMaskDismiss = false,
    bool backDismiss = false,
    String? tag,
    bool useAnimation = true,
    bool forceGlobal = false,
  }) async {
    tags.add(tag);
    return null;
  }

  @override
  String showLoading(
    String text, {
    bool clickMaskDismiss = false,
    bool showCancel = true,
    VoidCallback? onCancel,
    String? tag,
  }) {
    loading.add(text);
    cancelLoading = showCancel ? onCancel : null;
    return 'loading';
  }
}

class _LanPeers extends Fake implements Peers {
  @override
  final peers = <Peer>[];
}

class _Session extends Fake implements FFI {
  @override
  String id = 'peer';
  @override
  final sessionId = const Uuid().v4obj();
  @override
  bool closed = false;
  @override
  final _Dialogs dialogManager = _Dialogs();
  @override
  late final _Input inputModel = _Input(this);
  @override
  late final textureModel = TextureModel(WeakReference(this));
  @override
  final lanPeersModel = _LanPeers();
  @override
  ImageModel imageModel = _Frames();
  @override
  final _Canvas canvasModel = _Canvas();
  @override
  final _Cursor cursorModel = _Cursor();
  @override
  final connType = ConnType.defaultConn;
  @override
  final _Chat chatModel = _Chat();
  @override
  late final elevationModel = ElevationModel(WeakReference(this));
  @override
  late final ffiModel = _MobileModel(this);
  @override
  late final qualityMonitorModel = QualityMonitorModel(WeakReference(this));
  final onEvent2UIRgbaCalls = <(EventToUI?, bool)>[];

  @override
  Future<void> onEvent2UIRgba([EventToUI? nativeFrame]) async {
    onEvent2UIRgbaCalls.add((nativeFrame, imageModel.image != null));
    ffiModel.waitForFirstImage.value = false;
    ffiModel.waitForImageDialogShow.value = false;
  }
}

Future<void> _pushPathChanged(
  TestDefaultBinaryMessenger messenger,
  Map<String, Object> payload,
) async {
  final encoded = const StandardMethodCodec()
      .encodeMethodCall(MethodCall('onPathChanged', payload));
  await messenger.handlePlatformMessage(
    MobileNetworkReadiness.defaultChannel.name,
    encoded,
    (_) {},
  );
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;

  group('MobileNetworkReadiness MethodChannel', () {
    setUp(() {
      MobileNetworkReadiness.instance.resetForTest();
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(
        MobileNetworkReadiness.defaultChannel,
        null,
      );
      debugDefaultTargetPlatformOverride = null;
      MobileNetworkReadiness.instance.resetForTest();
    });

    test('fetches getSnapshot, handles onPathChanged, and keeps monotonic epoch',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final getSnapshotCompleter = Completer<Map<String, Object>>();
      final calls = <String>[];
      messenger.setMockMethodCallHandler(
        MobileNetworkReadiness.defaultChannel,
        (call) {
          calls.add(call.method);
          if (call.method == 'getSnapshot') {
            return getSnapshotCompleter.future;
          }
          return Future<void>.value();
        },
      );

      final readiness = MobileNetworkReadiness.instance;
      expect(readiness.isSatisfied, isTrue);
      expect(readiness.interfaceType, 'unknown');
      expect(readiness.networkEpoch, 0);

      final observed = <NetworkPathSnapshot>[];
      void listener() => observed.add(readiness.snapshot.value);
      readiness.addListener(listener);
      addTearDown(() => readiness.removeListener(listener));

      final initFuture = readiness.ensureInitialized();
      expect(calls, ['getSnapshot']);

      // Simulate a newer native push arriving before getSnapshot resolves.
      await _pushPathChanged(messenger, {
        'satisfied': false,
        'interface': 'none',
        'epoch': 2,
      });
      expect(readiness.isSatisfied, isFalse);
      expect(readiness.interfaceType, 'none');
      expect(readiness.networkEpoch, 2);

      // Stale epoch 1 from getSnapshot must not regress epoch 2.
      getSnapshotCompleter.complete({
        'satisfied': true,
        'interface': 'wifi',
        'epoch': 1,
      });
      await initFuture;
      expect(readiness.isSatisfied, isFalse);
      expect(readiness.networkEpoch, 2);

      // Duplicate identical event should not notify listeners again.
      await _pushPathChanged(messenger, {
        'satisfied': false,
        'interface': 'none',
        'epoch': 2,
      });
      expect(observed, hasLength(1));

      // Transition to cellular bumps epoch and notifies listeners.
      await _pushPathChanged(messenger, {
        'satisfied': true,
        'interface': 'cellular',
        'epoch': 3,
      });
      expect(readiness.isSatisfied, isTrue);
      expect(readiness.interfaceType, 'cellular');
      expect(readiness.networkEpoch, 3);
      expect(observed, hasLength(2));
    });

    test('reattached monitor can restart its epoch and supersedes older updates',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final readiness = MobileNetworkReadiness.instance;
      final oldPath = {'monitorId': 41, 'epoch': 8, 'satisfied': false};
      var nativePath = oldPath;
      messenger.setMockMethodCallHandler(
        MobileNetworkReadiness.defaultChannel, (_) async => nativePath,
      );
      await readiness.ensureInitialized();
      expect(readiness.isSatisfied, isFalse);
      nativePath = {'monitorId': 42, 'epoch': 1, 'satisfied': true};
      await readiness.ensureInitialized();
      await _pushPathChanged(messenger, {...oldPath, 'epoch': 9});
      expect(readiness.isSatisfied, isTrue);
      expect(readiness.networkEpoch, 1);
    });

    test('gracefully falls back to satisfied=true on MissingPluginException and PlatformException',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      messenger.setMockMethodCallHandler(
        MobileNetworkReadiness.defaultChannel,
        null,
      );

      final readiness = MobileNetworkReadiness.instance;
      await readiness.ensureInitialized();
      expect(readiness.isSatisfied, isTrue);
      expect(readiness.interfaceType, 'unknown');
      expect(readiness.networkEpoch, 0);

      readiness.resetForTest();
      messenger.setMockMethodCallHandler(
        MobileNetworkReadiness.defaultChannel,
        (_) async => throw PlatformException(code: 'unavailable'),
      );
      await readiness.ensureInitialized();
      expect(readiness.isSatisfied, isTrue);
      expect(readiness.networkEpoch, 0);
    });
  });

  group('isNonRetryableResumeError', () {
    test('classifies auth, 2FA, denied, offline, and missing peer errors as non-retryable',
        () {
      for (final sample in [
        (type: 'input-password', title: '', text: ''),
        (type: 're-input-password', title: '', text: 'Wrong password'),
        (type: 'input-2fa', title: '', text: ''),
        (type: 'wait-remote-accept-nook', title: '', text: 'Waiting'),
        (type: 'error', title: 'Connection Error', text: 'Authentication failed'),
        (type: 'error', title: 'Connection Error', text: '2FA verification failed'),
        (type: 'error', title: 'Connection Error', text: 'Permission denied'),
        (type: 'error', title: 'Connection Error', text: 'Connection rejected'),
        (type: 'error', title: 'Connection Error', text: 'Approval required'),
        (type: 'error', title: 'Connection Error', text: 'Not allowed'),
        (type: 'error', title: 'Connection Error', text: 'Remote desktop is offline'),
        (type: 'error', title: 'Connection Error', text: 'Peer not found'),
        (type: 'error', title: 'Connection Error', text: 'Peer does not exist'),
        (type: 'error', title: 'Connection Error', text: 'ID not exist'),
        (type: 'error', title: 'Connection Error', text: 'ID does not exist'),
      ]) {
        expect(
          isNonRetryableResumeError(
            type: sample.type,
            title: sample.title,
            text: sample.text,
          ),
          isTrue,
          reason: '${sample.type} | ${sample.title} | ${sample.text}',
        );
      }

      for (final transient in [
        (type: 'restarting-show', title: 'Connecting...', text: 'Connection in progress.'),
        (type: 'error', title: 'Connection Error', text: 'Reset by the peer'),
        (type: 'error', title: 'Connection Error', text: 'Connection timed out'),
        (type: 'error', title: 'Connection Error', text: 'Broken pipe'),
        (type: 'error', title: 'Connection Error', text: 'Network is down'),
        (type: 'error', title: 'Connection Error', text: 'Unexpected EOF'),
      ]) {
        expect(
          isNonRetryableResumeError(
            type: transient.type,
            title: transient.title,
            text: transient.text,
          ),
          isFalse,
          reason: '${transient.type} | ${transient.title} | ${transient.text}',
        );
      }
    });
  });

  group('silent mobile reconnect readiness, backoff, and display restore', () {
    const disconnect = {
      'name': 'msgbox',
      'type': 'restarting-show',
      'title': 'Connecting...',
      'text': 'Connection in progress. Please wait.',
      'link': '',
    };
    const transientErr = {
      'name': 'msgbox',
      'type': 'error',
      'title': 'Connection Error',
      'text': 'Reset by the peer',
      'link': '',
    };

    late _Binding binding;
    late _Session session;
    late FfiModel model;
    late common.StreamEventHandler event;

    setUp(() {
      final wasMobile = common.isMobile;
      common.isMobile = true;
      MobileNetworkReadiness.instance.resetForTest();
      addTearDown(() {
        model.clear();
        common.isMobile = wasMobile;
        debugDefaultTargetPlatformOverride = null;
        messenger.setMockMethodCallHandler(
          MobileNetworkReadiness.defaultChannel,
          null,
        );
        MobileNetworkReadiness.instance.resetForTest();
      });
      binding = _Binding();
      platformFFI.setBindingForTesting(binding);
      session = _Session();
      model = session.ffiModel;
      event = model.startEventListener(session.sessionId, 'peer');
      model.waitForFirstImage.value = false;
      model.waitForImageDialogShow.value = false;
    });

    testWidgets(
      'holds sessionReconnect while unsatisfied and fires immediately on onPathChanged(satisfied: true)',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        messenger.setMockMethodCallHandler(
          MobileNetworkReadiness.defaultChannel,
          (call) async => {
            'satisfied': false,
            'interface': 'none',
            'epoch': 1,
          },
        );
        await MobileNetworkReadiness.instance.ensureInitialized();
        expect(MobileNetworkReadiness.instance.isSatisfied, isFalse);

        model.markMobileForegroundResumed();
        await event(disconnect);

        expect(model.silentResumeReconnecting.value, isTrue);
        expect(model.silentResumeRetryPolicy.waitingForNetwork, isTrue);
        expect(binding.reconnects, isEmpty);

        // Trailing disconnect from the dying socket is coalesced without firing.
        await event(transientErr);
        await event({'name': 'connection_ready'});
        expect(model.silentResumeRetryPolicy.attemptCount, 0);
        expect(binding.reconnects, isEmpty);

        // OS reports path ready -> sessionReconnect fires immediately!
        await _pushPathChanged(messenger, {
          'satisfied': true,
          'interface': 'wifi',
          'epoch': 2,
        });
        expect(model.silentResumeRetryPolicy.waitingForNetwork, isFalse);
        expect(binding.reconnects, [(session.sessionId, false)]);

        debugDefaultTargetPlatformOverride = null;
        model.clear();
      },
    );

    testWidgets('isolated Wi-Fi is ready for LAN addresses but public IDs wait',
        (tester) async {
      final readiness = MobileNetworkReadiness.instance;
      readiness.debugSetSnapshot(const NetworkPathSnapshot(
        satisfied: false, localReachable: true, interfaceType: 'wifi', epoch: 1,
      ));
      session.lanPeersModel.peers.add(Peer.fromJson({'id': '987654321'}));
      model.setConnectionType('987654321', true, true, 'TCP');
      const domain = 'desktop.office.example:21118';
      expect(isDirectIpOrLanPeer(domain), isTrue);
      expect(isDirectIpOrLanPeer('desktop.office.example'), isFalse);
      for (final peer in [
        domain,
        '987654321',
        '192.168.1.5:21118',
        'fe80::1',
        '[fd00::1]:21118',
        'desk.local',
      ]) {
        model.markMobileForegroundResumed();
        await model.startEventListener(session.sessionId, peer)(disconnect);
        expect(binding.reconnects, hasLength(1), reason: peer);
        model.clearSilentResumeReconnect();
        binding.reconnects.clear();
      }
      model.markMobileForegroundResumed();
      await model.startEventListener(session.sessionId, '123456789')(disconnect);
      expect(binding.reconnects, isEmpty);
      readiness.debugSetSnapshot(const NetworkPathSnapshot(
        satisfied: true, interfaceType: 'wifi', epoch: 2,
      ));
      expect(binding.reconnects, [(session.sessionId, false)]);
      model.clear();
    });

    testWidgets(
      'retries transient disconnects with exact 200ms -> 500ms -> 1000ms backoff and exhausts on 4th failure',
      (tester) async {
        MobileNetworkReadiness.instance.debugSetSnapshot(
          const NetworkPathSnapshot(
            satisfied: true,
            interfaceType: 'wifi',
            epoch: 1,
          ),
        );

        model.markMobileForegroundResumed();
        await event(disconnect);
        expect(binding.reconnects, hasLength(1));

        // Four notifications in 50ms share the first retry and its deadline.
        await event(transientErr);
        expect(model.silentResumeReconnecting.value, isTrue);
        await tester.pump(const Duration(milliseconds: 50));
        for (var i = 0; i < 3; i++) {
          await event(transientErr);
        }
        await tester.pump(const Duration(milliseconds: 149));
        expect(binding.reconnects, hasLength(1));
        await tester.pump(const Duration(milliseconds: 1));
        expect(binding.reconnects, hasLength(2));

        // Failure 2 -> 500ms backoff
        await event(transientErr);
        expect(model.silentResumeReconnecting.value, isTrue);
        expect(model.silentResumeRetryPolicy.attemptCount, 1);
        await tester.pump(const Duration(milliseconds: 499));
        expect(binding.reconnects, hasLength(2));
        await tester.pump(const Duration(milliseconds: 1));
        expect(binding.reconnects, hasLength(3));

        // Failure 3 -> 1000ms backoff
        await event(transientErr);
        expect(model.silentResumeReconnecting.value, isTrue);
        expect(model.silentResumeRetryPolicy.attemptCount, 2);
        await tester.pump(const Duration(milliseconds: 999));
        expect(binding.reconnects, hasLength(3));
        await tester.pump(const Duration(milliseconds: 1));
        expect(binding.reconnects, hasLength(4));

        // Failure 4 -> retry budget exhausted, exits immediately to error dialog
        await event(transientErr);
        expect(model.silentResumeReconnecting.value, isFalse);
        expect(model.waitForFirstImage.value, isTrue);
        expect(session.imageModel.hasFrame, isFalse);
        expect(session.dialogManager.tags,
            ['${session.sessionId}-error-Connection Error-Reset by the peer-']);
        expect(binding.reconnects, hasLength(4));

        await tester.pump(const Duration(seconds: 5));
        expect(binding.reconnects, hasLength(4));
      },
    );

    testWidgets('background pauses armed retries until foreground resume',
        (tester) async {
      model.markMobileForegroundResumed();
      await event(disconnect);
      await event(transientErr);
      await tester.pump(const Duration(milliseconds: 50));
      model.markMobileBackgrounded();
      await event(transientErr);
      await tester.pump(const Duration(seconds: 10));
      expect(binding.reconnects, hasLength(1));
      expect(model.silentResumeRetryPolicy.attemptCount, 0);
      expect(session.dialogManager.tags, isEmpty);
      expect(session.dialogManager.loading, isEmpty);
      model.markMobileForegroundResumed();
      expect(binding.reconnects, hasLength(2));
      expect(model.silentResumeRetryPolicy.attemptCount, 1);
      await tester.pump(const Duration(seconds: 4));
      expect(session.dialogManager.loading, ['Connecting...']);
      expect(binding.reconnects, hasLength(2));
    });

    testWidgets(
      'accelerates pending backoff immediately when network epoch advances to a new satisfied path',
      (tester) async {
        MobileNetworkReadiness.instance.debugSetSnapshot(
          const NetworkPathSnapshot(
            satisfied: true,
            interfaceType: 'wifi',
            epoch: 1,
          ),
        );

        model.markMobileForegroundResumed();
        await event(disconnect);
        expect(binding.reconnects, hasLength(1));

        // Failure 1 -> 200ms timer, fires normally
        await event(transientErr);
        await tester.pump(const Duration(milliseconds: 200));
        expect(binding.reconnects, hasLength(2));

        // Failure 2 -> 500ms timer starts
        await event(transientErr);
        await tester.pump(const Duration(milliseconds: 50));
        expect(binding.reconnects, hasLength(2));

        // Path switches Wi-Fi -> Cellular (epoch 1 -> 2): fires immediately!
        MobileNetworkReadiness.instance.debugSetSnapshot(
          const NetworkPathSnapshot(
            satisfied: true,
            interfaceType: 'cellular',
            epoch: 2,
          ),
        );
        expect(binding.reconnects, hasLength(3));

        // Advancing past the original 500ms timer does NOT duplicate reconnect.
        await tester.pump(const Duration(milliseconds: 600));
        expect(binding.reconnects, hasLength(3));

        model.clear();
      },
    );

    testWidgets(
      'pauses active backoff when network drops mid-delay and resumes when satisfied',
      (tester) async {
        MobileNetworkReadiness.instance.debugSetSnapshot(
          const NetworkPathSnapshot(
            satisfied: true,
            interfaceType: 'wifi',
            epoch: 1,
          ),
        );

        model.markMobileForegroundResumed();
        await event(disconnect);
        expect(binding.reconnects, hasLength(1));

        // Failure 1 starts 200ms timer
        await event(transientErr);
        await tester.pump(const Duration(milliseconds: 50));
        expect(binding.reconnects, hasLength(1));

        // Network drops at 50ms -> timer cancelled, waits for network
        MobileNetworkReadiness.instance.debugSetSnapshot(
          const NetworkPathSnapshot(
            satisfied: false,
            interfaceType: 'none',
            epoch: 2,
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));
        expect(binding.reconnects, hasLength(1));
        expect(model.silentResumeRetryPolicy.waitingForNetwork, isTrue);

        // Network recovers -> fires immediately
        MobileNetworkReadiness.instance.debugSetSnapshot(
          const NetworkPathSnapshot(
            satisfied: true,
            interfaceType: 'wifi',
            epoch: 3,
          ),
        );
        expect(binding.reconnects, hasLength(2));
        expect(model.silentResumeRetryPolicy.waitingForNetwork, isFalse);

        model.clear();
      },
    );

    for (final (label, errEvt) in [
      (
        'auth failure',
        {
          'name': 'msgbox',
          'type': 'error',
          'title': 'Connection Error',
          'text': 'Authentication failed',
          'link': '',
        },
      ),
      (
        'password prompt',
        {
          'name': 'msgbox',
          'type': 'input-password',
          'title': 'Password',
          'text': '',
          'link': '',
        },
      ),
      (
        '2FA prompt',
        {
          'name': 'msgbox',
          'type': 'input-2fa',
          'title': '2FA',
          'text': '',
          'link': '',
        },
      ),
      (
        'permission denied',
        {
          'name': 'msgbox',
          'type': 'error',
          'title': 'Connection Error',
          'text': 'Permission denied',
          'link': '',
        },
      ),
      (
        'peer offline',
        {
          'name': 'msgbox',
          'type': 'error',
          'title': 'Connection Error',
          'text': 'Remote desktop is offline',
          'link': '',
        },
      ),
      (
        'peer not found',
        {
          'name': 'msgbox',
          'type': 'error',
          'title': 'Connection Error',
          'text': 'Peer not found',
          'link': '',
        },
      ),
    ]) {
      testWidgets('exits silent resume immediately with zero retries on $label',
          (tester) async {
        model.markMobileForegroundResumed();
        await event(disconnect);
        expect(binding.reconnects, hasLength(1));

        await event(errEvt);
        expect(model.silentResumeReconnecting.value, isFalse);
        expect(model.waitForFirstImage.value, isTrue);
        expect(session.imageModel.hasFrame, isFalse);
        expect(model.silentResumeRetryPolicy.attemptCount, 0);

        await tester.pump(const Duration(seconds: 5));
        expect(binding.reconnects, hasLength(1));
        expect(session.dialogManager.tags, isNotEmpty);
      });
    }

    testWidgets(
      '4s foreground escalation shows Cancel and keeps the held attempt until online',
      (tester) async {
        MobileNetworkReadiness.instance.debugSetSnapshot(
          const NetworkPathSnapshot(
            satisfied: false,
            interfaceType: 'none',
            epoch: 1,
          ),
        );

        model.markMobileForegroundResumed();
        await event(disconnect);
        expect(model.silentResumeReconnecting.value, isTrue);
        expect(binding.reconnects, isEmpty);

        await tester.pump(const Duration(seconds: 3));
        expect(model.silentResumeReconnecting.value, isTrue);
        expect(session.dialogManager.loading, isEmpty);

        await tester.pump(const Duration(seconds: 1));
        expect(model.silentResumeReconnecting.value, isFalse);
        expect(model.waitForFirstImage.value, isTrue);
        expect(session.imageModel.hasFrame, isFalse);
        expect(session.dialogManager.loading, ['Connecting...']);
        expect(session.dialogManager.cancelLoading, common.closeConnection);
        expect(binding.reconnects, isEmpty);
        await event(transientErr);
        await event({'name': 'connection_ready'});
        for (final epoch in [2, 3]) {
          MobileNetworkReadiness.instance.debugSetSnapshot(NetworkPathSnapshot(
            satisfied: true, interfaceType: 'wifi', epoch: epoch,
          ));
        }
        expect(binding.reconnects, [(session.sessionId, false)]);
      },
    );

    testWidgets(
        'connection_ready disarms an escalated retry waiting for network',
        (tester) async {
      final readiness = MobileNetworkReadiness.instance;
      model.markMobileForegroundResumed();
      await event(disconnect);
      expect(binding.reconnects, [(session.sessionId, false)]);
      readiness.debugSetSnapshot(const NetworkPathSnapshot(
        satisfied: false,
        interfaceType: 'none',
        epoch: 1,
      ));
      await event(transientErr);
      await tester.pump(const Duration(seconds: 4));
      expect(model.silentResumeReconnecting.value, isFalse);
      expect(session.dialogManager.loading, ['Connecting...']);
      expect(model.silentResumeRetryPolicy.waitingForNetwork, isTrue);
      await event({'name': 'connection_ready'});
      readiness.debugSetSnapshot(const NetworkPathSnapshot(
        satisfied: true,
        interfaceType: 'wifi',
        epoch: 2,
      ));
      expect(binding.reconnects, [(session.sessionId, false)]);
    });

    testWidgets('disposing an escalated session cancels its offline wait',
        (tester) async {
      final readiness = MobileNetworkReadiness.instance;
      readiness.debugSetSnapshot(const NetworkPathSnapshot(
        satisfied: false, localReachable: false, interfaceType: 'none', epoch: 1,
      ));
      model.markMobileForegroundResumed();
      await event(disconnect);
      await tester.pump(const Duration(seconds: 4));
      expect(session.dialogManager.loading, ['Connecting...']);
      model.dispose();
      readiness.debugSetSnapshot(NetworkPathSnapshot.initial);
      expect(binding.reconnects, isEmpty);
    });

    testWidgets(
      'transient failure outside foreground resume window exits immediately with zero retries',
      (tester) async {
        model.markMobileForegroundResumed();
        await event(disconnect);
        expect(binding.reconnects, hasLength(1));

        // Simulate expired resume window while in foreground.
        model.markMobileForegroundResumed(window: Duration.zero);
        await event(transientErr);

        expect(model.silentResumeReconnecting.value, isFalse);
        expect(model.waitForFirstImage.value, isTrue);
        expect(session.imageModel.hasFrame, isFalse);
        expect(model.silentResumeRetryPolicy.attemptCount, 0);
        expect(session.dialogManager.tags,
            ['${session.sessionId}-error-Connection Error-Reset by the peer-']);
        await tester.pump(const Duration(seconds: 5));
        expect(binding.reconnects, hasLength(1));
      },
    );

    const twoDisplayPeerInfo = {
      'name': 'peer_info',
      'username': 'peer',
      'hostname': 'host',
      'platform': 'Linux',
      'version': '1.5.3',
      'current_display': '0',
      'features': '{}',
      'displays':
          '[{"width":1920,"height":1080},{"width":2560,"height":1440}]',
      'resolutions': '[]',
    };

    testWidgets('connection_ready disarms a retry while peer_info is delayed',
        (tester) async {
      model.markMobileForegroundResumed();
      await event(disconnect);
      await event(transientErr);
      await tester.pump(const Duration(milliseconds: 100));
      await event({'name': 'connection_ready'});
      await tester.pump(const Duration(milliseconds: 200));
      expect(binding.reconnects, [(session.sessionId, false)]);
      expect(model.onVideoFrame(const EventToUI.rgba(0)), isFalse);
      await event(twoDisplayPeerInfo);
      expect(model.onVideoFrame(const EventToUI.rgba(0)), isTrue);
    });

    const switchToDisplay1 = {
      'name': 'switch_display',
      'display': '1',
      'x': '0',
      'y': '0',
      'width': '2560',
      'height': '1440',
      'cursor_embedded': '0',
      'resolutions': '[]',
    };

    Future<void> beginDisplayRestore() async {
      model.pi.isSet.value = true;
      model.pi.currentDisplay = 1;
      model.markMobileForegroundResumed();
      await event(disconnect);
      await event(twoDisplayPeerInfo);
      expect(binding.switchedDisplays, [
        [1]
      ]);
    }

    for (final interruption in ['none', 'close', 'switch again', 'fallback']) {
      testWidgets(
          'Android GPU display restore during allocation: $interruption',
          (tester) async {
        const channel = MethodChannel('com.orbilume.lumedesk/video_texture');
        final replacement = Completer<Map<String, int>>();
        final disposed = <int>[];
        var created = 0;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'disposeTexture') {
            disposed.add(call.arguments['handle'] as int);
            return null;
          }
          expect(call.method, 'createTexture');
          created++;
          if (created == 2) return replacement.future;
          return {'textureId': 6 + created, 'handle': 41 + created};
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final textures = session.textureModel;
        final images = ImageModel(WeakReference(session));
        textures.updateCurrentDisplay(0);
        await tester.pump();
        await images.onMobileTextureEvent(const EventToUI_Texture(0, true));
        expect(binding.gpuRegistrations, [(0, 42)]);
        await beginDisplayRestore();
        expect(model.onVideoFrame(const EventToUI.texture(1, true)), isFalse);
        final switching = event(switchToDisplay1);
        await tester.pump();
        expect(created, 2);
        expect(binding.gpuRegistrations, [(0, 42), (0, 0)]);
        await tester.pump(const Duration(milliseconds: 50));
        expect(textures.mobileTextureId.value, 7);
        expect(disposed, isEmpty);
        if (interruption == 'close') {
          model.clearSilentResumeReconnect(leavingSession: true);
          await textures.onRemotePageDispose(true);
        } else if (interruption == 'switch again') {
          await textures.requestFreshMobileGpuFrame(0);
        }

        replacement.complete({'textureId': 8, 'handle': 43});
        await tester.pump();
        await switching;
        if (interruption == 'close') {
          expect(disposed, unorderedEquals([42, 43]));
          expect(binding.gpuRegistrations, [(0, 42), (0, 0)]);
          expect(textures.mobileTextureId.value, -1);
          expect(binding.refreshedDisplays, isEmpty);
        } else if (interruption == 'switch again') {
          expect(disposed, [43]);
          expect(binding.gpuRegistrations, [(0, 42), (0, 0), (0, 44)]);
          expect(textures.mobileTextureId.value, 7);
          expect(binding.refreshedDisplays, [0]);
          model.clearSilentResumeReconnect();
          await images.onMobileTextureEvent(const EventToUI_Texture(0, true));
          expect(textures.mobileTextureId.value, 9);
          expect(disposed, [43, 42]);
        } else {
          expect(disposed, isEmpty);
          expect(binding.gpuRegistrations, [(0, 42), (0, 0), (1, 43)]);
          expect(binding.refreshedDisplays, [1]);
          await images.onMobileTextureEvent(const EventToUI_Texture(0, true));
          expect(textures.mobileTextureId.value, 7);
          expect(model.onVideoFrame(const EventToUI.texture(0, true)), isFalse);
          expect(model.silentResumeReconnecting.value, isTrue);
          if (interruption == 'fallback') {
            await images.onMobileTextureEvent(const EventToUI_Texture(1, false));
            // Keep the retired GPU texture visible until a replacement frame
            // (software RGBA or recovered GPU texture) lands.
            expect(textures.mobileTextureId.value, 7);
            expect(disposed, isEmpty);
            expect(model.silentResumeReconnecting.value, isTrue);
          }
          await images.onMobileTextureEvent(const EventToUI_Texture(1, true));
          expect(textures.mobileTextureId.value, 8);
          expect(disposed, [42]);
          expect(model.onVideoFrame(const EventToUI.texture(1, true)), isTrue);
          expect(model.silentResumeReconnecting.value, isFalse);
        }
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));
    }

    testWidgets(
        'pending retry preserves the GPU-only frame across a stale fallback',
        (tester) async {
      final images = session.imageModel = ImageModel(WeakReference(session));
      await images.onMobileTextureEvent(const EventToUI_Texture(0, true));
      model.markMobileForegroundResumed();
      await event(disconnect);
      await event(transientErr);
      expect(model.silentResumeRetryPolicy.hasPendingAttempt, isTrue);
      await images.onMobileTextureEvent(const EventToUI_Texture(0, false));
      expect(images.hasTextureFrame, isTrue);
      expect(images.image, isNull);
      await event(transientErr);
      expect(model.silentResumeReconnecting.value, isTrue);
      expect(session.dialogManager.tags, isEmpty);
      model.clearSilentResumeReconnect();
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('a newer GPU frame discards an in-flight decoded image',
        (tester) async {
      final images = ImageModel(WeakReference(session));
      model.pi.displays.value = [
        Display()
          ..width = 1
          ..height = 1
      ];
      await tester.runAsync(() async {
        late ui.Image decoded;
        final previous = ui.Image.onCreate;
        ui.Image.onCreate = (image) {
          previous?.call(image);
          decoded = image;
        };
        try {
          final pending = images.decodeAndUpdate(0, Uint8List(4));
          await images.onMobileTextureEvent(const EventToUI_Texture(0, true));
          await pending;
          expect(images.hasTextureFrame, isTrue);
          expect(images.image, isNull);
          expect(decoded.debugDisposed, isTrue);
        } finally {
          ui.Image.onCreate = previous;
        }
      });
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets(
        'Android fallback paints decoded RGBA and waits for the restored display',
        (tester) async {
      final images = ImageModel(WeakReference(session))
        ..setUseTextureRender(true);
      final canvas = CanvasModel(WeakReference(session));
      session.textureModel.setMobileTextureId(7);
      await images.onMobileTextureEvent(const EventToUI_Texture(0, true));
      await beginDisplayRestore();
      await event(switchToDisplay1);
      expect(binding.refreshedDisplays, [1]);
      await tester.pumpWidget(Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: const MediaQueryData(),
            child: MultiProvider(providers: [
              ChangeNotifierProvider<ImageModel>.value(value: images),
              ChangeNotifierProvider<CanvasModel>.value(value: canvas),
              ChangeNotifierProvider<FfiModel>.value(value: model),
            ], child: ImagePaint(ffiModel: model)),
          )));
      expect(find.byType(Texture), findsOneWidget);
      expect(
          await images.onMobileTextureEvent(const EventToUI_Texture(1, false)),
          isFalse);
      // Texture remains active through fallback notification until decoded RGBA
      // is actually installed, preventing a blank-canvas flash.
      expect(images.hasTextureFrame, isTrue);
      await tester.pump();
      expect(find.byType(Texture), findsOneWidget);
      expect(model.onVideoFrame(const EventToUI.texture(1, false)), isFalse);
      expect(model.silentResumeReconnecting.value, isTrue);

      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(const Color(0xff00ff00), ui.BlendMode.src);
      final picture = recorder.endRecording();
      final rgba = picture.toImageSync(2, 2);
      picture.dispose();
      expect(model.onVideoFrame(const EventToUI.rgba(1)), isTrue);
      await images.update(rgba);
      await tester.pump();
      expect(images.hasTextureFrame, isFalse);
      expect(find.byType(Texture), findsNothing);
      final paint = tester.widget<CustomPaint>(find.byType(CustomPaint));
      expect((paint.painter as ImagePainter).image, same(rgba));
      // A decoded frame must also replace a stale GPU flag on its own.
      await images.onMobileTextureEvent(const EventToUI_Texture(1, true));
      expect(images.hasTextureFrame, isTrue);
      await images.update(rgba.clone());
      expect(images.hasTextureFrame, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      images.disposeImage();
      images.dispose();
      canvas.dispose();
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets(
        'failed decode preserves prior software frame while explicit update(null) still disposes on close',
        (tester) async {
      final images = ImageModel(WeakReference(session));
      final canvas = CanvasModel(WeakReference(session));
      model.pi.isSet.value = true;
      model.pi.displays.value = [
        Display()
          ..width = 2
          ..height = 2,
      ];
      model.pi.currentDisplay = 0;
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(const Color(0xff00aaff), ui.BlendMode.src);
      final picture = recorder.endRecording();
      final validFrame = picture.toImageSync(2, 2);
      picture.dispose();

      await images.update(validFrame);
      final seqAfterValid = images.softwareImageSeq;
      expect(images.image, same(validFrame));
      expect(validFrame.debugDisposed, isFalse);

      // Failed RGBA decode (undersized buffer -> null image) must keep validFrame.
      var notifications = 0;
      images.addListener(() => notifications++);
      await tester.runAsync(() async {
        await images.decodeAndUpdate(0, Uint8List(4));
      });
      expect(images.image, same(validFrame));
      expect(validFrame.debugDisposed, isFalse);
      expect(images.softwareImageSeq, seqAfterValid);
      expect(notifications, 0);

      // Explicit update(null) (used by FFI.close()) still releases the image.
      await images.update(null);
      expect(images.image, isNull);
      expect(validFrame.debugDisposed, isTrue);
      expect(images.softwareImageSeq, seqAfterValid);
      expect(notifications, 0);

      images.disposeImage();
      images.dispose();
      canvas.dispose();
    },
        variant: TargetPlatformVariant(
            {TargetPlatform.iOS, TargetPlatform.android}));

    testWidgets(
        'RGBA handler keeps waiting state and prior frame on failed decode, then dismisses after valid install',
        (tester) async {
      final images = session.imageModel = ImageModel(WeakReference(session));
      model.pi.isSet.value = true;
      model.pi.displays.value = [
        Display()
          ..width = 2
          ..height = 2,
      ];
      model.pi.currentDisplay = 0;
      model.waitForFirstImage.value = true;
      model.waitForImageDialogShow.value = true;
      binding.nextRgbaDisplays.clear();
      session.onEvent2UIRgbaCalls.clear();

      // 1. Corrupt/undersized RGBA buffer fails decodeImageFromPixels -> null.
      // Must NOT dismiss waiting state, yet must still request nextRgba.
      await tester.runAsync(() async {
        await FFI.handleRgbaFrameForTesting(
          session,
          const EventToUI_Rgba(0),
          Uint8List(4),
        );
      });
      expect(images.image, isNull);
      expect(images.softwareImageSeq, 0);
      expect(session.onEvent2UIRgbaCalls, isEmpty);
      expect(model.waitForFirstImage.value, isTrue);
      expect(model.waitForImageDialogShow.value, isTrue);
      expect(binding.nextRgbaDisplays, [0]);

      // 2. Valid 2x2 BGRA buffer installs ui.Image BEFORE onEvent2UIRgba runs.
      final validBytes = Uint8List(2 * 2 * 4)..fillRange(0, 16, 0xFF);
      await tester.runAsync(() async {
        await FFI.handleRgbaFrameForTesting(
          session,
          const EventToUI_Rgba(0),
          validBytes,
        );
      });
      expect(images.image, isNotNull);
      expect(images.softwareImageSeq, 1);
      expect(session.onEvent2UIRgbaCalls, hasLength(1));
      expect(session.onEvent2UIRgbaCalls.single.$2, isTrue);
      expect(model.waitForFirstImage.value, isFalse);
      expect(model.waitForImageDialogShow.value, isFalse);
      expect(binding.nextRgbaDisplays, [0, 0]);

      // 3. Subsequent failed decode keeps the previously installed valid frame
      // without triggering onEvent2UIRgba again.
      final installed = images.image!;
      await tester.runAsync(() async {
        await FFI.handleRgbaFrameForTesting(
          session,
          const EventToUI_Rgba(0),
          Uint8List(4),
        );
      });
      expect(images.image, same(installed));
      expect(installed.debugDisposed, isFalse);
      expect(images.softwareImageSeq, 1);
      expect(session.onEvent2UIRgbaCalls, hasLength(1));
      expect(binding.nextRgbaDisplays, [0, 0, 0]);

      images.disposeImage();
      images.dispose();
    },
        variant: TargetPlatformVariant(
            {TargetPlatform.iOS, TargetPlatform.android}));

    testWidgets(
      'restores previously active display 1 after multi-display silent reconnect',
      (tester) async {
        // Pre-disconnect state: connected on display 1 of 2.
        model.pi.isSet.value = true;
        model.pi.displays.value = [
          Display()
            ..width = 1920
            ..height = 1080,
          Display()
            ..width = 2560
            ..height = 1440,
        ];
        model.pi.currentDisplay = 1;

        model.markMobileForegroundResumed();
        await event(disconnect);
        expect(model.silentResumeReconnecting.value, isTrue);

        // Cached peer_info does not consume the saved display prematurely.
        await model.handlePeerInfo(twoDisplayPeerInfo, 'peer', true);
        expect(binding.switchedDisplays, isEmpty);

        // A trailing error from the old socket arms a retry before peer_info.
        await event(transientErr);
        // Live peer_info arrives with current_display=0; saved display 1 is restored.
        await model.handlePeerInfo(twoDisplayPeerInfo, 'peer', false);
        expect(model.pi.currentDisplay, 1);
        expect(binding.switchedDisplays, [
          [1]
        ]);

        await tester.pump(const Duration(milliseconds: 250));
        MobileNetworkReadiness.instance.debugSetSnapshot(const NetworkPathSnapshot(
          satisfied: true, interfaceType: 'wifi', epoch: 2,
        ));
        expect(binding.reconnects, [(session.sessionId, false)]);
        expect(model.onVideoFrame(const EventToUI.texture(0, true)), isFalse);
        expect(model.onVideoFrame(const EventToUI.rgba(0)), isFalse);
        expect(model.silentResumeReconnecting.value, isTrue);
        expect(model.onVideoFrame(const EventToUI.rgba(1)), isFalse);
        expect(model.onVideoFrame(const EventToUI.texture(1, true)), isFalse);
        await event(switchToDisplay1);
        expect(binding.displayUpdates, ['size 1 2560x1440', 'refresh 1']);
        expect(model.silentResumeReconnecting.value, isTrue);
        expect(model.onVideoFrame(const EventToUI.rgba(1)), isTrue);
        expect(model.silentResumeReconnecting.value, isFalse);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'skips display restore if reconnected peer only exposes a single display',
      (tester) async {
        const singleDisplayPeerInfo = {
          'name': 'peer_info',
          'username': 'peer',
          'hostname': 'host',
          'platform': 'Linux',
          'version': '1.5.3',
          'current_display': '0',
          'features': '{}',
          'displays': '[{"width":1920,"height":1080}]',
          'resolutions': '[]',
        };

        model.pi.isSet.value = true;
        model.pi.displays.value = [
          Display()
            ..width = 1920
            ..height = 1080,
          Display()
            ..width = 2560
            ..height = 1440,
        ];
        model.pi.currentDisplay = 1;

        model.markMobileForegroundResumed();
        await event(disconnect);
        await model.handlePeerInfo(singleDisplayPeerInfo, 'peer', false);

        expect(model.pi.currentDisplay, 0);
        expect(binding.switchedDisplays, isEmpty);

        model.clear();
      },
    );
  });

  group('canvas touch guard widget', () {
    late _Session session;
    late _Binding binding;
    setUp(() {
      final wasMobile = common.isMobile;
      common.isMobile = true;
      addTearDown(() => common.isMobile = wasMobile);
      session = _Session();
      binding = _Binding();
      platformFFI.setBindingForTesting(binding);
    });

    Widget canvas(Widget child) =>
        RawPointerMouseRegion(inputModel: session.inputModel, child: child);

    for (final peer in ['Android', 'Windows']) {
      testWidgets('interrupted trackpad pan ends once without a fling on $peer',
          (tester) async {
        session.ffiModel.pi.platform = peer;
        final counts = <int>[];
        final endCounts = <int>[];
        await tester.pumpWidget(canvas(GestureDetector(
          behavior: HitTestBehavior.opaque,
          onScaleUpdate: (d) => counts.add(d.pointerCount),
          onScaleEnd: (d) => endCounts.add(d.pointerCount),
          child: const SizedBox.expand(),
        )));
        final pad =
            await tester.createGesture(kind: PointerDeviceKind.trackpad);
        const point = Offset(80, 80);
        await pad.panZoomStart(point);
        await pad.panZoomUpdate(point, pan: const Offset(80, 0));
        final expected =
            peer == 'Android' ? ['pan_start', 'pan_update'] : ['trackpad'];
        expect(binding.inputs, expected);
        expect(counts, contains(2));
        session.ffiModel.silentResumeReconnecting.value = true;
        await pad.panZoomUpdate(point, pan: const Offset(160, 0));
        expect(binding.inputs, expected);
        await pad.panZoomEnd();
        expect(endCounts, [0]);
        await tester.pump(const Duration(seconds: 1));
        expect(binding.inputs,
            [...expected, peer == 'Android' ? 'pan_end' : 'scale']);

        session.ffiModel.silentResumeReconnecting.value = false;
        counts.clear();
        final finger = await tester.startGesture(point);
        await finger.moveBy(const Offset(80, 0));
        await finger.moveBy(const Offset(20, 0));
        await finger.up();
        expect(counts, isNotEmpty);
        expect(counts, everyElement(1));
        expect(endCounts, [0, 0]);
      });
    }

    testWidgets(
        'canvas sends no mouse or Android touch input before the barrier rebuilds',
        (tester) async {
      session.ffiModel.toggleTouchMode();
      session.ffiModel.pi.platform = 'Android';
      await tester.pumpWidget(MaterialApp(
          home: canvas(RawTouchGestureDetectorRegion(
        ffi: session,
        child: const ColoredBox(color: Colors.black),
      ))));
      const point = Offset(100, 100);
      final mouse =
          await tester.startGesture(point, kind: PointerDeviceKind.mouse);
      expect(binding.inputs, contains('down'));
      await mouse.up();
      final finger = await tester.startGesture(point);
      expect(session.inputModel.mouseEvents,
          contains(('down', MouseButtons.left)));
      await finger.cancel();
      await tester.pump(const Duration(milliseconds: 400));
      binding.inputs.clear();
      session.inputModel.mouseEvents.clear();

      session.ffiModel.silentResumeReconnecting.value = true;
      for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
        final blocked = await tester.startGesture(point, kind: kind);
        await blocked.up();
      }
      await tester.pump(const Duration(milliseconds: 400));
      expect(binding.inputs, isEmpty);
      expect(session.inputModel.mouseEvents, isEmpty);
    });

    for (final androidPeer in [true, false]) {
      testWidgets(
          'interrupted two-finger scale releases only its own left button (Android peer: $androidPeer)',
          (tester) async {
        session.ffiModel.toggleTouchMode();
        session.ffiModel.pi.platform = androidPeer ? 'Android' : 'Windows';
        final store = MacGestureConfigStore.instance;
        final previous = store.config;
        await store.update(previous.copyWith(enabledOverride: false));
        addTearDown(() => store.update(previous));
        await tester.pumpWidget(MaterialApp(
            home: canvas(RawTouchGestureDetectorRegion(
          ffi: session,
          child: const ColoredBox(color: Colors.black),
        ))));
        final first = await tester.startGesture(const Offset(100, 100));
        final second = await tester.startGesture(const Offset(200, 100));
        await second.moveBy(const Offset(60, 0));
        await second.moveBy(const Offset(30, 0));
        final events = session.inputModel.mouseEvents;
        expect(events, androidPeer ? [('down', MouseButtons.left)] : isEmpty);
        session.ffiModel.silentResumeReconnecting.value = true;
        await tester.idle();
        final expected = androidPeer
            ? [('down', MouseButtons.left), ('up', MouseButtons.left)]
            : [];
        expect(events, expected);
        await second.up();
        await first.up();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pumpWidget(const SizedBox.shrink());
        expect(events, expected);
      });
    }

    testWidgets(
        'silent resume releases both virtual buttons and blocks a fresh press before rebuild',
        (tester) async {
      final store = MacGestureConfigStore.instance;
      final previous = store.config;
      await store.update(previous.copyWith(showVirtualMouseButtons: true));
      addTearDown(() => store.update(previous));
      final silent = session.ffiModel.silentResumeReconnecting;
      var localTaps = 0;
      await tester.pumpWidget(MaterialApp(
          home: Stack(children: [
        SilentResumeInputGuard(
            ffi: session,
            child: MacVirtualMouseOverlay(
              sink: FfiMacGestureActionSink(session),
              silentResume: silent,
              clickPulseDuration: const Duration(seconds: 1),
            )),
        Positioned(
            left: 0,
            bottom: 0,
            child: TextButton(
                onPressed: () => localTaps++, child: const Text('Toolbar'))),
        Obx(() => silent.value
            ? SilentResumeStatusBanner(
                label: 'Connecting...',
                cancelTooltip: 'Cancel',
                onCancel: () => localTaps++,
              )
            : const SizedBox.shrink()),
      ])));
      final left = tester
          .getCenter(find.byKey(const ValueKey('virtual-mouse-left-btn')));
      final right = tester
          .getCenter(find.byKey(const ValueKey('virtual-mouse-right-btn')));
      final finger = await tester.startGesture(left);
      await tester.tapAt(right); // Right is still in its minimum pulse.
      final events = session.inputModel.mouseEvents;
      expect(
          events, [('down', MouseButtons.left), ('down', MouseButtons.right)]);
      silent.value = true;
      await Future<void>.value();
      await Future<void>.value();
      final released = [
        ('down', MouseButtons.left),
        ('down', MouseButtons.right),
        ('up', MouseButtons.left),
        ('up', MouseButtons.right)
      ];
      expect(events, released);
      await tester.tapAt(right);
      await finger.up();
      await tester.pump(const Duration(seconds: 2));
      expect(events, released);
      await tester.tap(find.text('Toolbar'));
      await tester.tap(find.byTooltip('Cancel'));
      expect(localTaps, 2);
    });

    testWidgets('a long press after an Android double-tap sends down and up',
        (tester) async {
      session.ffiModel.toggleTouchMode();
      session.ffiModel.pi.platform = 'Android';
      await tester.pumpWidget(MaterialApp(home: canvas(RawTouchGestureDetectorRegion(
        ffi: session, child: const ColoredBox(color: Colors.black),
      ))));
      const point = Offset(100, 100);
      await tester.tapAt(point);
      await tester.pump(const Duration(milliseconds: 75));
      await tester.tapAt(point);
      final events = session.inputModel.mouseEvents;
      final click = [('down', MouseButtons.left), ('up', MouseButtons.left)];
      expect(events, [('down', MouseButtons.left), ...click, ...click]);
      events.clear();
      final finger = await tester.startGesture(point);
      await tester.pump(const Duration(milliseconds: 600));
      expect(events, [click.first]);
      await finger.up();
      expect(events, click);
    });

    testWidgets('silent resume releases an established mouse hold-drag once',
        (tester) async {
      final reconnecting = session.ffiModel.silentResumeReconnecting;
      await tester.pumpWidget(MaterialApp(
          home: canvas(RawTouchGestureDetectorRegion(
        ffi: session,
        child: const ColoredBox(color: Colors.black),
      ))));
      const point = Offset(100, 100);
      await tester.tapAt(point);
      await tester.pump(const Duration(milliseconds: 75));
      final finger = await tester.startGesture(point);
      await tester.pump(const Duration(milliseconds: 310));
      final events = session.inputModel.mouseEvents;
      expect(events, [('down', MouseButtons.left)]);
      reconnecting.value = true;
      await tester.pump();
      expect(events, [('down', MouseButtons.left), ('up', MouseButtons.left)]);
      await finger.up();
      await tester.pumpWidget(const SizedBox.shrink());
      expect(events, [('down', MouseButtons.left), ('up', MouseButtons.left)]);
    });

    testWidgets(
      'blocks canvas taps while silentResumeReconnecting is true and keeps Cancel button tappable',
      (tester) async {
        final model = session.ffiModel;
        addTearDown(model.clear);

        var completedDrags = 0;
        var canvasTaps = 0;
        var cancelTaps = 0;
        var toolbarTaps = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Obx(
                () => Stack(
                  fit: StackFit.expand,
                  children: [
                    canvas(GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => canvasTaps++,
                      onPanEnd: (_) => completedDrags++,
                      child: const ColoredBox(
                        key: ValueKey('remote_canvas'),
                        color: Colors.black,
                        child: SizedBox.expand(),
                      ),
                    )),
                    if (model.silentResumeReconnecting.value)
                      const SilentResumeTouchBarrier(),
                    if (model.silentResumeReconnecting.value)
                      SilentResumeStatusBanner(
                        label: 'Connecting...',
                        cancelTooltip: 'Cancel',
                        onCancel: () => cancelTaps++,
                      ),
                    Positioned(
                      bottom: 0,
                      right: 0,
                      child: TextButton(
                          onPressed: () => toolbarTaps++,
                          child: const Text('Toolbar')),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        // Normal mode: canvas receives taps, banner is absent.
        expect(find.byTooltip('Cancel'), findsNothing);
        await tester.tap(find.byKey(const ValueKey('remote_canvas')));
        await tester.pump();
        expect(canvasTaps, 1);

        final center =
            tester.getCenter(find.byKey(const ValueKey('remote_canvas')));
        final toolbar =
            await tester.startGesture(tester.getCenter(find.text('Toolbar')));
        final finger = await tester.startGesture(center);
        // A down before activation still belongs to the old hit-test path.
        model.silentResumeReconnecting.value = true;
        // This hit test still sees the canvas before Obx rebuilds the stack.
        final lateFinger = await tester.startGesture(center);
        await lateFinger.up();
        await tester.pump();

        expect(find.byType(SilentResumeTouchBarrier), findsOneWidget);
        await finger.moveBy(const Offset(40, 0));
        await finger.up();
        await tester.pump();
        await toolbar.up();
        expect(toolbarTaps, 1);
        expect(completedDrags, 0);
        expect(canvasTaps, 1);

        await tester.tapAt(
          tester.getCenter(find.byKey(const ValueKey('remote_canvas'))),
        );
        await tester.pump();
        expect(canvasTaps, 1);

        expect(find.byTooltip('Cancel'), findsOneWidget);
        await tester.tap(find.byTooltip('Cancel'));
        await tester.pump();
        expect(cancelTaps, 1);

        // Silent resume cleared: canvas receives taps again.
        model.silentResumeReconnecting.value = false;
        await tester.pump();
        expect(find.byTooltip('Cancel'), findsNothing);
        await tester.tap(find.byKey(const ValueKey('remote_canvas')));
        await tester.pump();
        expect(canvasTaps, 2);
      },
    );

    test(
      'shouldTriggerImmediateNetworkHandover fires on interface switch or offline recovery, not startup or same-interface roam',
      () {
        const unknown0 = NetworkPathSnapshot(
          satisfied: true,
          interfaceType: 'unknown',
          epoch: 0,
        );
        const wifi1 = NetworkPathSnapshot(
          satisfied: true,
          interfaceType: 'wifi',
          epoch: 1,
        );
        const wifi2 = NetworkPathSnapshot(
          satisfied: true,
          interfaceType: 'wifi',
          epoch: 2,
        );
        const cell2 = NetworkPathSnapshot(
          satisfied: true,
          interfaceType: 'cellular',
          epoch: 2,
        );
        const offline2 = NetworkPathSnapshot(
          satisfied: false,
          interfaceType: 'none',
          epoch: 2,
        );
        const wifi3 = NetworkPathSnapshot(
          satisfied: true,
          interfaceType: 'wifi',
          epoch: 3,
        );

        expect(
          shouldTriggerImmediateNetworkHandover(
            previous: unknown0,
            current: wifi1,
          ),
          isFalse,
        );
        expect(
          shouldTriggerImmediateNetworkHandover(
            previous: wifi1,
            current: wifi2,
          ),
          isFalse,
        );
        expect(
          shouldTriggerImmediateNetworkHandover(
            previous: wifi1,
            current: cell2,
          ),
          isTrue,
        );
        expect(
          shouldTriggerImmediateNetworkHandover(
            previous: cell2,
            current: wifi3,
          ),
          isTrue,
        );
        expect(
          shouldTriggerImmediateNetworkHandover(
            previous: wifi1,
            current: offline2,
          ),
          isFalse,
        );
        // Real offline (localReachable: false) -> online triggers immediate handover.
        const fullOffline2 = NetworkPathSnapshot(
          satisfied: false,
          localReachable: false,
          interfaceType: 'none',
          epoch: 2,
        );
        expect(
          shouldTriggerImmediateNetworkHandover(
            previous: fullOffline2,
            current: wifi3,
          ),
          isTrue,
        );

        // Same-interface Android NET_CAPABILITY_VALIDATED flapping or isolated
        // LAN Wi-Fi (`localReachable == true`, `satisfied: false -> true` on the
        // same interface) must NOT tear down live sessions, while an actual
        // interface switch (`wifi -> cellular`) still triggers immediately.
        const lanOnlyWifi = NetworkPathSnapshot(
          satisfied: false,
          localReachable: true,
          interfaceType: 'wifi',
          epoch: 4,
        );
        const fullWifi = NetworkPathSnapshot(
          satisfied: true,
          localReachable: true,
          interfaceType: 'wifi',
          epoch: 5,
        );
        expect(
          shouldTriggerImmediateNetworkHandover(
            previous: lanOnlyWifi,
            current: fullWifi,
          ),
          isFalse,
        );
        expect(
          shouldTriggerImmediateNetworkHandover(
            previous: lanOnlyWifi,
            current: cell2,
          ),
          isTrue,
        );
      },
    );
  });
}
