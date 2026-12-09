import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' as common;
import 'package:flutter_hbb/consts.dart'
    show kMsgboxTextWaitingForImage, kOptionAllowAskForNoteAtEndOfConnection, kOptionTouchMode;
import 'package:flutter_hbb/generated_bridge.dart' hide Display;
import 'package:flutter_hbb/mobile/mobile_background_keepalive.dart';
import 'package:flutter_hbb/mobile/mobile_network_readiness.dart';
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_hbb/models/desktop_render_texture.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' show Rx;
import 'package:uuid/uuid.dart';

class _Binding extends Fake implements RustdeskImpl {
  final reconnects = <(common.SessionID, bool)>[];
  final refreshedDisplays = <int>[];
  Completer<String?>? pendingTouchMode;

  @override
  Future<void> sessionReconnect(
      {required common.SessionID sessionId,
      required bool forceRelay,
      dynamic hint}) async {
    reconnects.add((sessionId, forceRelay));
  }

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  Future<void> sessionRefresh(
      {required common.SessionID sessionId, required int display, dynamic hint}) async {
    refreshedDisplays.add(display);
  }

  @override
  Future<void> sessionOnWaitingForImageDialogShow(
      {required common.SessionID sessionId, dynamic hint}) async {}
  @override
  Future<void> sessionInputOsPassword(
      {required common.SessionID sessionId, required String value, dynamic hint}) async {}

  @override
  bool isDisableAccount({dynamic hint}) => true;
  @override
  Future<void> mainLoadRecentPeers({dynamic hint}) async {}
  @override
  bool isSupportMultiUiSession({required String version, dynamic hint}) => true;
  @override
  int peerGetSessionsCount({required String id, required int connType, dynamic hint}) => 1;
  @override
  String mainGetLocalOption({required String key, dynamic hint}) {
    if (key == kOptionTouchMode && pendingTouchMode != null) return '';
    return key == kOptionAllowAskForNoteAtEndOfConnection ? 'N' : 'Y';
  }
  @override
  Future<String?> sessionGetOption(
      {required common.SessionID sessionId, required String arg, dynamic hint}) {
    expect(arg, kOptionTouchMode);
    return pendingTouchMode!.future;
  }
  @override
  Future<bool?> sessionGetRemember(
      {required common.SessionID sessionId, dynamic hint}) async => false;
  @override
  int versionToNumber({required String v, dynamic hint}) => 1;
  @override
  bool sessionGetToggleOptionSync(
      {required common.SessionID sessionId, required String arg, dynamic hint}) => false;
  @override
  String? sessionGetUseAllMyDisplaysForTheRemoteSession(
      {required common.SessionID sessionId, dynamic hint}) => '';
}

class _Input extends Fake implements InputModel {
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

  // The test VM has a desktop keyboard and no remote canvas.
  @override
  Future<void> checkDesktopKeyboardMode() async {}
  @override
  Future<void> updateCurDisplay(common.SessionID sessionId,
      {updateCursorPos = false}) async {}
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
  Future<void> updateViewStyle({refreshMousePos = true, notify = true}) async {}
  @override
  Future<void> updateScrollStyle() async {}
  @override
  Future<void> initializeEdgeScrollEdgeThickness() async {}
}

class _Cursor extends Fake implements CursorModel {
  VoidCallback? onInitialize;

  @override
  void updateDisplayOrigin(double x, double y, {updateCursorPos = true}) {
    onInitialize?.call();
  }
}

class _Dialogs extends common.OverlayDialogManager {
  final loading = <String>[];
  final tags = <String?>[];

  @override
  void dismissAll() {
    tags.clear();
    super.dismissAll();
  }

  @override
  Future<T?> show<T>(common.DialogBuilder builder,
      {bool clickMaskDismiss = false,
      bool backDismiss = false,
      String? tag,
      bool useAnimation = true,
      bool forceGlobal = false}) async {
    tags.add(tag);
    return null;
  }

  @override
  String showLoading(String text,
      {bool clickMaskDismiss = false,
      bool showCancel = true,
      VoidCallback? onCancel,
      String? tag}) {
    expectSync(showCancel, isTrue);
    expectSync(onCancel, isNotNull);
    loading.add(text);
    return 'loading';
  }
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
  final _Input inputModel = _Input();
  @override
  final _Frames imageModel = _Frames();
  @override
  late final textureModel = TextureModel(WeakReference(this));
  @override
  final _Canvas canvasModel = _Canvas();
  @override
  final _Cursor cursorModel = _Cursor();
  @override
  final connType = ConnType.defaultConn;
  @override
  final chatModel = _Chat();
  @override
  late final elevationModel = ElevationModel(WeakReference(this));
  @override
  late final ffiModel = _MobileModel(this);
  @override
  late final qualityMonitorModel = QualityMonitorModel(WeakReference(this));
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;

  test('only transient errors on a resumed mobile session with a frame qualify',
      () {
    bool qualifies(String text,
            {String type = 'error',
            String title = 'Connection Error',
            bool mobile = true,
            bool frame = true,
            bool backgrounded = false,
            bool resumed = true}) =>
        shouldUseSilentResumeReconnect(
            isMobile: mobile,
            hasFrame: frame,
            isBackgrounded: backgrounded,
            withinResumeWindow: resumed,
            type: type,
            title: title,
            text: text);

    for (final text in [
      'Reset by the peer',
      'Connection reset by peer (os error 54)',
      'Timeout',
      'Connection timed out',
      'Broken pipe',
      'Unexpected EOF',
      'Network is down',
    ]) {
      expect(qualifies(text), isTrue, reason: text);
    }
    expect(qualifies('', type: 'restarting-show', title: 'Connecting...'), isTrue);
    expect(qualifies('', type: 'restarting-show', title: 'Restarting remote device'),
        isFalse);
    for (final text in [
      'Authentication timeout',
      'Password reset by peer',
      '2FA timeout',
      'Permission denied: broken pipe',
      'Connection rejected: EOF',
      'Unknown error',
    ]) {
      expect(qualifies(text), isFalse, reason: text);
    }
    expect(qualifies('Timeout', type: 'input-password'), isFalse);
    expect(qualifies('Timeout', mobile: false), isFalse);
    expect(qualifies('Timeout', frame: false), isFalse);
    expect(qualifies('Timeout', resumed: false), isFalse);
    expect(qualifies('Timeout', resumed: false, backgrounded: true), isTrue);
    expect(qualifies('2FA timeout', resumed: false, backgrounded: true), isFalse);
  });

  test('iOS keepalive channel handles registration and platform errors', () async {
    const channel = MethodChannel('com.orbilume.lumedesk/background_keepalive');
    final calls = <MethodCall>[];
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
    });
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await MobileBackgroundKeepalive.beginSession('one');
    await MobileBackgroundKeepalive.endSession('one');
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await MobileBackgroundKeepalive.beginSession('two');
    await MobileBackgroundKeepalive.endSession('two');
    expect(calls.map((c) => c.method), ['beginSession', 'endSession']);
    expect(calls.map((c) => c.arguments), [
      {'sessionId': 'one'},
      {'sessionId': 'one'},
    ]);

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    messenger.setMockMethodCallHandler(channel, null);
    await MobileBackgroundKeepalive.beginSession('one');
    messenger.setMockMethodCallHandler(
        channel, (_) async => throw PlatformException(code: 'busy'));
    await MobileBackgroundKeepalive.endSession('one');
  });

  group('silent mobile reconnect', () {
    const peerInfo = {
      'name': 'peer_info',
      'username': 'peer', 'hostname': 'host', 'platform': 'Linux',
      'version': '1.5.3', 'current_display': '0', 'features': '{}',
      'displays': '[{"width":800,"height":600}]', 'resolutions': '[]',
    };
    const disconnect = {
      'name': 'msgbox',
      'type': 'restarting-show',
      'title': 'Connecting...',
      'text': 'Connection in progress. Please wait.',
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
        common.isMobile = wasMobile;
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

    testWidgets('clearing an image invalidates pending RGBA decode and layout',
        (tester) async {
      model.pi.displays.add(Display()
        ..width = 1
        ..height = 1);
      final images = ImageModel(WeakReference(session));
      final rgba = Uint8List.fromList([0, 0, 0, 255]);
      await tester.runAsync(() async {
        final pending = images.decodeAndUpdate(0, rgba);
        images.clearImage();
        await pending;
        expect(images.hasFrame, isFalse);
        expect(images.image, isNull);

        session.cursorModel.onInitialize = images.clearImage;
        await images.decodeAndUpdate(0, rgba);
        expect(images.hasFrame, isFalse);
        expect(images.image, isNull);

        session.cursorModel.onInitialize = null;
        await images.decodeAndUpdate(0, rgba);
        expect(images.hasFrame, isTrue);
        expect(images.image?.width, 1);
        images.image!.dispose();
        images.clearImage();
      });
    });

    testWidgets('background disconnect gets four visible seconds after resume',
        (tester) async {
      model.markMobileBackgrounded();
      await event(disconnect);
      await tester.pump(const Duration(minutes: 1));
      expect(model.silentResumeReconnecting.value, isTrue);
      expect(session.imageModel.hasFrame, isTrue);
      expect(session.dialogManager.loading, isEmpty);
      model.markMobileForegroundResumed();
      await tester.pump(const Duration(seconds: 3));
      // Suspending a second time pauses escalation on the same attempt.
      model.markMobileBackgrounded();
      await tester.pump(const Duration(seconds: 5));
      expect(model.silentResumeReconnecting.value, isTrue);
      model.markMobileForegroundResumed();
      await tester.pump(const Duration(seconds: 3));
      await event({'name': 'connection_ready'});
      expect(session.imageModel.hasFrame, isTrue);
      expect(session.dialogManager.loading, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      expect(model.silentResumeReconnecting.value, isFalse);
      expect(model.waitForFirstImage.value, isTrue);
      expect(session.imageModel.hasFrame, isFalse);
      expect(session.dialogManager.loading, ['Connecting...']);
      expect(binding.reconnects, [(session.sessionId, false)]);
    });

    testWidgets('a failed replacement surfaces its connection error after retry exhaustion',
        (tester) async {
      model.markMobileForegroundResumed();
      await event(disconnect);
      const err = {
        'name': 'msgbox', 'type': 'error', 'title': 'Connection Error',
        'text': 'Reset by the peer', 'link': '',
      };
      for (final delay in SilentResumeRetryPolicy.retryDelays) {
        await event(err);
        expect(model.silentResumeReconnecting.value, isTrue);
        await tester.pump(delay);
      }
      await event(err);
      expect(model.silentResumeReconnecting.value, isFalse);
      expect(model.waitForFirstImage.value, isTrue);
      expect(session.imageModel.hasFrame, isFalse);
      await tester.pump(const Duration(seconds: 5));
      expect(session.dialogManager.tags,
          ['${session.sessionId}-error-Connection Error-Reset by the peer-']);
      expect(session.dialogManager.loading, isEmpty);
      expect(binding.reconnects, List.filled(4, (session.sessionId, false)));
    });

    testWidgets('restarting-show starts the normal reconnect after retry exhaustion',
        (tester) async {
      model.markMobileForegroundResumed();
      await event(disconnect);
      for (final delay in SilentResumeRetryPolicy.retryDelays) {
        await event(disconnect);
        expect(model.silentResumeReconnecting.value, isTrue);
        await tester.pump(delay);
      }
      await event(disconnect);
      expect(model.silentResumeReconnecting.value, isFalse);
      expect(model.waitForFirstImage.value, isTrue);
      expect(session.imageModel.hasFrame, isFalse);
      await tester.pump(const Duration(seconds: 5));
      expect(session.dialogManager.loading, ['Connecting...']);
      expect(binding.reconnects, List.filled(5, (session.sessionId, false)));
    });

    for (final (label, prompt) in [
      ('password', {'name': 'msgbox', 'type': 'input-password'}),
      ('2FA', {'name': 'msgbox', 'type': 'input-2fa'}),
      ('Windows session chooser', {
        'name': 'set_multiple_windows_session',
        'windows_sessions': '[{"sid":"1","name":"Console"},{"sid":"2","name":"RDP"}]',
      }),
    ]) {
      testWidgets('$label survives the silent reconnect deadline', (tester) async {
        model.markMobileForegroundResumed();
        await event(disconnect);
        await event(prompt);
        await tester.pump();
        expect(model.silentResumeReconnecting.value, isFalse);
        expect(session.imageModel.hasFrame, isFalse);
        expect(model.waitForFirstImage.value, isTrue);
        expect(session.dialogManager.tags, hasLength(1));
        await tester.pump(const Duration(seconds: 5));
        expect(session.dialogManager.tags, [null]);
        expect(session.dialogManager.loading, isEmpty);
        expect(binding.reconnects, [(session.sessionId, false)]);
      });
    }

    testWidgets('authenticated session waits for video and refreshes the display',
        (tester) async {
      model.markMobileForegroundResumed();
      await event(disconnect);
      await model.handlePeerInfo(peerInfo, 'peer', true);
      expect(model.onVideoFrame(const EventToUI.rgba(0)), isFalse);
      await model.handlePeerInfo(peerInfo, 'peer', false);
      await event({
        'name': 'msgbox', 'type': 'custom-nook-nocancel-hasclose',
        'title': 'Connected', 'text': kMsgboxTextWaitingForImage,
      });
      await tester.pump(const Duration(seconds: 3));
      expect(model.silentResumeReconnecting.value, isTrue);
      expect(session.imageModel.hasFrame, isTrue);
      expect(session.dialogManager.tags, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      expect(model.silentResumeReconnecting.value, isFalse);
      expect(model.waitForFirstImage.value, isTrue);
      expect(session.imageModel.hasFrame, isFalse);
      expect(session.dialogManager.tags, ['${session.sessionId}-waiting-for-image']);
      expect(session.dialogManager.loading, isEmpty);
      await tester.pump(const Duration(milliseconds: 1500));
      expect(binding.refreshedDisplays, [0]);
      expect(binding.reconnects, [(session.sessionId, false)]);
      model.clear();
    });

    testWidgets('queued resume RGBA waits for peer display geometry', (tester) async {
      model.markMobileForegroundResumed();
      await event(disconnect);
      final option = Completer<String?>();
      binding.pendingTouchMode = option;
      const frame = EventToUI.rgba(0);
      final queuedFrame = event(peerInfo).then((_) {
        final rect = model.pi.getDisplayRect(0);
        return (rect?.width, rect?.height, model.onVideoFrame(frame));
      });

      await tester.pump();
      expect(model.pi.displays, isEmpty);
      expect(model.onVideoFrame(frame), isFalse);
      expect(model.silentResumeReconnecting.value, isTrue);
      option.complete('Y');
      expect(await queuedFrame, (800.0, 600.0, true));
      expect(model.silentResumeReconnecting.value, isFalse);
    });

    for (final (label, frame, inBackground) in [
      ('RGBA', const EventToUI.rgba(0), false),
      ('GPU texture', const EventToUI.texture(0, true), false),
      ('iOS PixelBuffer', const EventToUI.texture(0, false), true),
    ]) {
      testWidgets('$label recovers a reconnect only after peer info',
          (tester) async {
        model.markMobileBackgrounded();
        if (!inBackground) model.markMobileForegroundResumed();
        await event(disconnect);
        expect(model.onVideoFrame(frame), isFalse);
        expect(model.silentResumeReconnecting.value, isTrue);
        await event({'name': 'connection_ready'});
        expect(model.onVideoFrame(frame), isFalse);
        expect(model.silentResumeReconnecting.value, isTrue);
        await event(peerInfo);
        expect(model.onVideoFrame(null), isFalse);
        expect(model.silentResumeReconnecting.value, isTrue);
        expect(model.onVideoFrame(frame), isTrue);
        expect(model.silentResumeReconnecting.value, isFalse);
        if (inBackground) model.markMobileForegroundResumed();
        await tester.pump(const Duration(seconds: 5));
        expect(session.imageModel.hasFrame, isTrue);
        expect(session.dialogManager.loading, isEmpty);
        expect(session.dialogManager.tags, isEmpty);
        expect(binding.reconnects, [(session.sessionId, false)]);
      });
    }
  });
}
