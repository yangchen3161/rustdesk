import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' as common;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/common/shared_state.dart' show CurrentDisplayState;
import 'package:flutter_hbb/generated_bridge.dart'
    show RustdeskImpl, EventToUI;
import 'package:uuid/uuid.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart'
    show shouldMigratePeerToDefaultMute, ensureSessionPeerDefaultAudioMuted;
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/mobile/mobile_power_keepalive.dart';
import 'package:flutter_test/flutter_test.dart';

class _SessionBinding extends Fake implements RustdeskImpl {
  int sessionCloses = 0;
  final streams = <StreamController<EventToUI>>[];

  @override
  String sessionGetConnSessionId(
          {required UuidValue sessionId, dynamic hint}) =>
      '1';

  @override
  String sessionAddSync(
          {required UuidValue sessionId,
          required String id,
          required bool isFileTransfer,
          required bool isViewCamera,
          required bool isPortForward,
          required bool isRdp,
          required bool isTerminal,
          required String switchUuid,
          required bool forceRelay,
          required String password,
          required bool isSharedPassword,
          String? connToken,
          required String loginMethod,
          dynamic hint}) =>
      '';
  @override
  Stream<EventToUI> sessionStart(
      {required UuidValue sessionId, required String id, dynamic hint}) {
    return streams.isEmpty ? const Stream.empty() : streams.removeAt(0).stream;
  }

  @override
  Future<bool> sessionGetToggleOption(
          {required UuidValue sessionId, required String arg, dynamic hint}) async =>
      false;

  @override
  Future<int?> sessionGetTrackpadSpeed(
          {required UuidValue sessionId, dynamic hint}) async =>
      null;
  @override
  bool mainGetUseTextureRender({dynamic hint}) => false;
  @override
  bool mainHasGpuTextureRender({dynamic hint}) => false;

  @override
  Future<void> sessionClose(
      {required UuidValue sessionId, dynamic hint}) async {
    sessionCloses++;
  }

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  bool isDisableAb({dynamic hint}) => true;
  @override
  bool isDisableGroupPanel({dynamic hint}) => true;
  @override
  bool isDisableAccount({dynamic hint}) => true;
  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';
  @override
  Future<String?> sessionGetViewStyle(
          {required UuidValue sessionId, dynamic hint}) async =>
      null;
  @override
  Future<String?> sessionGetScrollStyle(
          {required UuidValue sessionId, dynamic hint}) async =>
      null;
  @override
  Future<int?> sessionGetEdgeScrollEdgeThickness(
          {required UuidValue sessionId, dynamic hint}) async =>
      null;
  @override
  Future<void> sessionSetSize(
      {required UuidValue sessionId,
      required int display,
      required int width,
      required int height,
      dynamic hint}) async {}
  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';

  @override
  Future<void> mainSetOption(
      {required String key, required String value, dynamic hint}) async {}
}

class _PeerAudioBinding extends _SessionBinding {
  final markers = <String, String>{};
  final liveWrites = <String>[];
  final repairedPeers = <String>[];
  final closedMarkerWrites = <String>[];
  String? livePeer;
  bool muted = false;
  final toggles = <bool>[];
  final markStarted = Completer<void>();
  Completer<void>? finishMark;

  @override
  Future<void> sessionSetFlutterOption(
      {required UuidValue sessionId,
      required String k,
      required String v,
      dynamic hint}) async {
    liveWrites.add(v);
    if (v.isNotEmpty) {
      if (!markStarted.isCompleted) markStarted.complete();
      await finishMark?.future;
    }
    if (v.startsWith('clear:')) {
      if (v == 'clear:$livePeer') markers.remove(livePeer);
    } else if (livePeer != null) {
      markers[livePeer!] = v;
    }
  }

  @override
  bool sessionGetToggleOptionSync(
          {required UuidValue sessionId, required String arg, dynamic hint}) =>
      muted;
  @override
  Future<void> sessionToggleOption(
      {required UuidValue sessionId,
      required String value,
      dynamic hint}) async {
    muted = !muted;
    toggles.add(muted);
  }

  @override
  String sessionGetConnSessionId(
          {required UuidValue sessionId, dynamic hint}) =>
      livePeer == null ? '' : '1';
  @override
  String mainGetPeerFlutterOptionSync(
          {required String id, required String k, dynamic hint}) =>
      markers[id] ?? '';
  @override
  void mainSetPeerFlutterOptionSync(
      {required String id,
      required String k,
      required String v,
      dynamic hint}) {
    closedMarkerWrites.add(id);
    markers[id] = v;
  }

  @override
  bool mainSetPeerOptionSync(
      {required String id,
      required String key,
      required String value,
      dynamic hint}) {
    repairedPeers.add(id);
    muted = false;
    return true;
  }
}

class _MigrationBinding extends _SessionBinding {
  final initStarted = Completer<void>();
  final finishInit = Completer<void>();
  final options = <String, String>{};

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      options[key] ?? '';
  @override
  String mainGetUserDefaultOption({required String key, dynamic hint}) => 'Y';
  @override
  Future<void> mainSetLocalOption(
      {required String key, required String value, dynamic hint}) async {
    if (key == kOptionMacDefaultMuteInit) {
      initStarted.complete();
      await finishInit.future;
    }
    options[key] = value;
  }
}

final _sessionId = UuidValue('00000000-0000-0000-0000-000000000000');

void main() {
  setUp(() {
    final wasTest = common.isTest;
    common.isTest = true;
    addTearDown(() => common.isTest = wasTest);
  });
  tearDown(() {
    MobilePowerKeepalive.instance.resetForTest();
  });

  test(
      'resolveActiveMobileDisplays handles pre-first-frame, single, and all displays',
      () {
    expect(
      resolveActiveMobileDisplays(
        isPeerInfoSet: false,
        waitingForFirstImage: false,
        currentDisplay: 0,
        displayCount: 2,
      ),
      isEmpty,
    );
    expect(
      resolveActiveMobileDisplays(
        isPeerInfoSet: true,
        waitingForFirstImage: true,
        currentDisplay: 0,
        displayCount: 2,
      ),
      isEmpty,
    );
    expect(
      resolveActiveMobileDisplays(
        isPeerInfoSet: true,
        waitingForFirstImage: false,
        currentDisplay: 1,
        displayCount: 2,
      ),
      [1],
    );
    expect(
      resolveActiveMobileDisplays(
        isPeerInfoSet: true,
        waitingForFirstImage: false,
        currentDisplay: kAllDisplayValue,
        displayCount: 3,
      ),
      [0, 1, 2],
    );
    expect(
      resolveActiveMobileDisplays(
        isPeerInfoSet: true,
        waitingForFirstImage: false,
        currentDisplay: kAllDisplayValue,
        displayCount: 0,
      ),
      isEmpty,
    );
    expect(
      resolveActiveMobileDisplays(
        isPeerInfoSet: true,
        waitingForFirstImage: false,
        currentDisplay: -2,
        displayCount: 0,
      ),
      isEmpty,
    );
    expect(encodeMobileDisplayList(const <int>[]), isEmpty);
    expect(encodeMobileDisplayList([1, 2]), [1, 2]);
  });

  testWidgets(
      'background pauses video, mutes enabled audio, notifies Android, and foreground resume restores everything within 30s',
      (tester) async {
    final events = <String>[];
    final androidBgCalls = <(bool, Duration)>[];
    final androidEndedTokens = <String>[];
    var audioDisabled = false;
    var timeoutCalls = 0;

    final coordinator = MobilePowerKeepaliveCoordinator(
      reconcileExpiredNativeTokens: () async => {},
      setAndroidBackgrounded: (bg, {required timeout}) {
        androidBgCalls.add((bg, timeout));
      },
      endAndroidSession: (token, [successor]) {
        androidEndedTokens.add(token);
      },
      now: tester.binding.clock.now,
    );

    coordinator.attachSession(
      token: 'tok-1',
      sessionId: 'sess-1',
      getActiveDisplays: () => [2],
      pauseVideo: () => events.add('pauseVideo'),
      resumeVideo: (displays) => events.add('resumeVideo:$displays'),
      refreshVideo: (_) => events.add('refreshVideo'),
      getAudioDisabled: () async => audioDisabled,
      toggleAudio: () async {
        audioDisabled = !audioDisabled;
        events.add('toggleAudio:$audioDisabled');
      },
      onTimeoutDisconnect: () => timeoutCalls++,
    );

    expect(coordinator.isObserverAttached, isTrue);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();

    expect(coordinator.isBackgrounded, isTrue);
    expect(coordinator.isVideoPaused('tok-1'), isTrue);
    expect(coordinator.isAudioMutedByKeepalive('tok-1'), isTrue);
    expect(audioDisabled, isTrue);
    expect(events, ['pauseVideo', 'toggleAudio:true']);
    expect(androidBgCalls, [(true, kDefaultBackgroundKeepaliveDuration)]);
    expect(timeoutCalls, 0);

    // Stay in background for 20s (< 30s) then return to foreground.
    await tester.pump(const Duration(seconds: 20));
    expect(timeoutCalls, 0);
    expect(androidEndedTokens, isEmpty);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();

    expect(coordinator.isBackgrounded, isFalse);
    expect(coordinator.isVideoPaused('tok-1'), isFalse);
    expect(coordinator.isAudioMutedByKeepalive('tok-1'), isFalse);
    expect(audioDisabled, isFalse);
    expect(events, [
      'pauseVideo',
      'toggleAudio:true',
      'resumeVideo:[2]',
      'toggleAudio:false',
      'refreshVideo',
    ]);
    expect(androidBgCalls, [
      (true, kDefaultBackgroundKeepaliveDuration),
      (false, kDefaultBackgroundKeepaliveDuration),
    ]);

    // Timer was cancelled: waiting past 30s must NOT trigger disconnect.
    await tester.pump(const Duration(seconds: 40));
    expect(timeoutCalls, 0);
    expect(androidEndedTokens, isEmpty);

    coordinator.detachSession('tok-1');
    expect(coordinator.isObserverAttached, isFalse);
  },
      variant: const TargetPlatformVariant(
          <TargetPlatform>{TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets(
      'user-already-muted audio and missing session audio state stay untouched across background and resume',
      (tester) async {
    var toggleCalls = 0;
    final resumedDisplays = <List<int>>[];
    var refreshCalls = 0;

    final coordinator = MobilePowerKeepaliveCoordinator(
      setAndroidBackgrounded: (_, {required timeout}) {},
      endAndroidSession: (_, [successor]) {},
      now: tester.binding.clock.now,
    );

    coordinator.attachSession(
      token: 'tok-muted',
      sessionId: 'sess-muted',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: resumedDisplays.add,
      refreshVideo: (_) => refreshCalls++,
      getAudioDisabled: () async => true,
      toggleAudio: () => toggleCalls++,
      onTimeoutDisconnect: () {},
    );
    coordinator.attachSession(
      token: 'tok-missing',
      sessionId: 'sess-missing',
      getActiveDisplays: () => [1],
      pauseVideo: () {},
      resumeVideo: (_) {},
      refreshVideo: (_) {},
      getAudioDisabled: () async => null,
      toggleAudio: () => toggleCalls++,
      onTimeoutDisconnect: () {},
    );

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    expect(toggleCalls, 0);
    expect(coordinator.isAudioMutedByKeepalive('tok-muted'), isFalse);
    expect(coordinator.isAudioMutedByKeepalive('tok-missing'), isFalse);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(toggleCalls, 0);
    expect(resumedDisplays, [
      [0]
    ]);
    expect(refreshCalls, 1);

    coordinator.detachSession('tok-muted');
    coordinator.detachSession('tok-missing');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
      'duplicate paused and hidden transitions do not double-pause or double-toggle audio',
      (tester) async {
    var pauseCount = 0;
    var audioToggleCount = 0;
    final androidBgCalls = <(bool, Duration)>[];

    final coordinator = MobilePowerKeepaliveCoordinator(
      reconcileExpiredNativeTokens: () async => {},
      setAndroidBackgrounded: (bg, {required timeout}) {
        androidBgCalls.add((bg, timeout));
      },
      endAndroidSession: (_, [successor]) {},
      now: tester.binding.clock.now,
    );

    coordinator.attachSession(
      token: 'tok-dup',
      sessionId: 'sess-dup',
      getActiveDisplays: () => [0],
      pauseVideo: () => pauseCount++,
      resumeVideo: (_) {},
      refreshVideo: (_) {},
      getAudioDisabled: () async => false,
      toggleAudio: () => audioToggleCount++,
      onTimeoutDisconnect: () {},
    );

    // Typical Flutter 3.13+ sequence: inactive -> hidden -> paused -> hidden -> inactive -> resumed
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();

    expect(pauseCount, 1);
    expect(audioToggleCount, 1);
    expect(androidBgCalls, [(true, kDefaultBackgroundKeepaliveDuration)]);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(audioToggleCount, 2);
    expect(androidBgCalls, [
      (true, kDefaultBackgroundKeepaliveDuration),
      (false, kDefaultBackgroundKeepaliveDuration),
    ]);

    coordinator.detachSession('tok-dup');
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets(
      'peer info and first image arriving in background keep the original deadline',
      (tester) async {
    var peerReady = false;
    var hasImage = false;
    var audioDisabled = false;
    var pauses = 0;
    final audioAtDisconnect = <bool>[];
    final coordinator = MobilePowerKeepaliveCoordinator(
      now: tester.binding.clock.now,
    );
    coordinator.attachSession(
      token: 'tok-pre',
      sessionId: 'sess-pre',
      getActiveDisplays: () => hasImage ? [0] : [],
      pauseVideo: () => pauses++,
      resumeVideo: (_) {},
      refreshVideo: (_) {},
      getAudioDisabled: () => peerReady ? audioDisabled : null,
      toggleAudio: () {
        audioDisabled = !audioDisabled;
      },
      onTimeoutDisconnect: () => audioAtDisconnect.add(audioDisabled),
    );
    coordinator.handleAppLifecycleState(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 12));
    expect(pauses, 0);
    expect(audioDisabled, isFalse);
    peerReady = true;
    coordinator.notifySessionReady('tok-pre');
    await tester.pump();
    expect(audioDisabled, isTrue);
    expect(pauses, 0);
    hasImage = true;
    coordinator.notifySessionReady('tok-pre');
    await tester.pump();
    expect(pauses, 1);
    expect(audioDisabled, isTrue);
    await tester.pump(const Duration(seconds: 18));
    expect(audioAtDisconnect, [false]);
    await coordinator.detachSession('tok-pre');
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets(
      '30s background expiration disconnects, ends Android keepalive, and skips restore on subsequent resume',
      (tester) async {
    var pauseCount = 0;
    var resumeCount = 0;
    var refreshCount = 0;
    var audioToggleCount = 0;
    var timeoutCount = 0;
    final androidEnded = <String>[];

    final coordinator = MobilePowerKeepaliveCoordinator(
      setAndroidBackgrounded: (_, {required timeout}) {},
      endAndroidSession: (token, [successor]) => androidEnded.add(token),
      now: tester.binding.clock.now,
    );

    coordinator.attachSession(
      token: 'tok-expire',
      sessionId: 'sess-expire',
      getActiveDisplays: () => [0, 1],
      pauseVideo: () => pauseCount++,
      resumeVideo: (_) => resumeCount++,
      refreshVideo: (_) => refreshCount++,
      getAudioDisabled: () async => false,
      toggleAudio: () => audioToggleCount++,
      onTimeoutDisconnect: () => timeoutCount++,
    );

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(pauseCount, 1);
    expect(audioToggleCount, 1);

    // At 29s still alive.
    await tester.pump(const Duration(seconds: 29));
    expect(timeoutCount, 0);
    expect(androidEnded, isEmpty);
    expect(coordinator.didTimeoutInBackground('tok-expire'), isFalse);

    // At 30s expires cleanly.
    await tester.pump(const Duration(seconds: 1));
    expect(timeoutCount, 1);
    expect(androidEnded, ['tok-expire']);
    expect(coordinator.didTimeoutInBackground('tok-expire'), isTrue);

    // Returning to foreground after timeout leaves media and the restored preference alone.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(resumeCount, 0);
    expect(refreshCount, 0);
    expect(audioToggleCount, 2);
    expect(timeoutCount, 1);

    coordinator.detachSession('tok-expire');
  },
      variant: const TargetPlatformVariant(
          <TargetPlatform>{TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets(
      'lock-screen 10s cap and custom shorter timeout fire at exact 10s boundary and never extend shorter deadlines',
      (tester) async {
    var customTimeoutCount = 0;
    final customCoordinator = MobilePowerKeepaliveCoordinator(
      keepaliveDuration: kScreenLockedKeepaliveDuration,
      setAndroidBackgrounded: (_, {required timeout}) {},
      endAndroidSession: (_, [successor]) {},
      now: tester.binding.clock.now,
    );

    customCoordinator.attachSession(
      token: 'tok-10s',
      sessionId: 'sess-10s',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: (_) {},
      refreshVideo: (_) {},
      getAudioDisabled: () async => true,
      toggleAudio: () {},
      onTimeoutDisconnect: () => customTimeoutCount++,
    );

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 9));
    expect(customTimeoutCount, 0);
    await tester.pump(const Duration(seconds: 1));
    expect(customTimeoutCount, 1);
    customCoordinator.detachSession('tok-10s');

    // Dynamic notifyScreenLocked() caps an active 30s timer down to 10s.
    var dynamicTimeoutCount = 0;
    final androidBgCalls = <(bool, Duration)>[];
    final dynamicCoordinator = MobilePowerKeepaliveCoordinator(
      setAndroidBackgrounded: (bg, {required timeout}) {
        androidBgCalls.add((bg, timeout));
      },
      endAndroidSession: (_, [successor]) {},
      now: tester.binding.clock.now,
    );

    dynamicCoordinator.attachSession(
      token: 'tok-lock',
      sessionId: 'sess-lock',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: (_) {},
      refreshVideo: (_) {},
      getAudioDisabled: () async => true,
      toggleAudio: () {},
      onTimeoutDisconnect: () => dynamicTimeoutCount++,
    );

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 5));
    expect(dynamicTimeoutCount, 0);

    // 25s remaining -> screen lock caps remaining to 10s.
    dynamicCoordinator.notifyScreenLocked();
    expect(androidBgCalls.last, (true, kScreenLockedKeepaliveDuration));

    await tester.pump(const Duration(seconds: 9));
    expect(dynamicTimeoutCount, 0);
    await tester.pump(const Duration(seconds: 1));
    expect(dynamicTimeoutCount, 1);
    dynamicCoordinator.detachSession('tok-lock');

    // Screen lock when only 5s remain must NOT extend deadline to 10s.
    var shortTimeoutCount = 0;
    final shortCoordinator = MobilePowerKeepaliveCoordinator(
      setAndroidBackgrounded: (_, {required timeout}) {},
      endAndroidSession: (_, [successor]) {},
      now: tester.binding.clock.now,
    );
    shortCoordinator.attachSession(
      token: 'tok-short',
      sessionId: 'sess-short',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: (_) {},
      refreshVideo: (_) {},
      getAudioDisabled: () async => true,
      toggleAudio: () {},
      onTimeoutDisconnect: () => shortTimeoutCount++,
    );
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 25));
    shortCoordinator.notifyScreenLocked();
    await tester.pump(const Duration(seconds: 5));
    expect(shortTimeoutCount, 1);
    shortCoordinator.detachSession('tok-short');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
      'Duration.zero disconnects immediately on background and null disables keepalive',
      (tester) async {
    var zeroPauseCount = 0;
    var zeroTimeoutCount = 0;
    final zeroEnded = <String>[];
    final zeroBgCalls = <(bool, Duration)>[];

    final zeroCoordinator = MobilePowerKeepaliveCoordinator(
      keepaliveDuration: Duration.zero,
      setAndroidBackgrounded: (bg, {required timeout}) {
        zeroBgCalls.add((bg, timeout));
      },
      endAndroidSession: (token, [successor]) => zeroEnded.add(token),
      now: tester.binding.clock.now,
    );

    zeroCoordinator.attachSession(
      token: 'tok-zero',
      sessionId: 'sess-zero',
      getActiveDisplays: () => [0],
      pauseVideo: () => zeroPauseCount++,
      resumeVideo: (_) {},
      refreshVideo: (_) {},
      getAudioDisabled: () async => false,
      toggleAudio: () {},
      onTimeoutDisconnect: () => zeroTimeoutCount++,
    );

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(zeroPauseCount, 1);
    expect(zeroTimeoutCount, 1);
    expect(zeroEnded, ['tok-zero']);
    expect(zeroBgCalls, isEmpty);
    zeroCoordinator.detachSession('tok-zero');

    // Disabled (keepaliveDuration: null) skips pause and timeout completely.
    var disabledPauseCount = 0;
    var disabledTimeoutCount = 0;
    final disabledCoordinator = MobilePowerKeepaliveCoordinator(
      keepaliveDuration: null,
      setAndroidBackgrounded: (_, {required timeout}) {
        fail('disabled coordinator must not notify Android');
      },
      endAndroidSession: (_, [successor]) {
        fail('disabled coordinator must not end Android session');
      },
      now: tester.binding.clock.now,
    );

    disabledCoordinator.attachSession(
      token: 'tok-off',
      sessionId: 'sess-off',
      getActiveDisplays: () => [0],
      pauseVideo: () => disabledPauseCount++,
      resumeVideo: (_) {},
      refreshVideo: (_) {},
      getAudioDisabled: () async => false,
      toggleAudio: () {},
      onTimeoutDisconnect: () => disabledTimeoutCount++,
    );

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 60));
    expect(disabledPauseCount, 0);
    expect(disabledTimeoutCount, 0);
    disabledCoordinator.detachSession('tok-off');
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets(
      'detachSession cancels timer, removes observer, and blocks in-flight async FFI callbacks',
      (tester) async {
    final audioCompleter = Completer<bool?>();
    var toggleCalls = 0;
    var resumeCalls = 0;
    var refreshCalls = 0;
    var timeoutCalls = 0;
    final androidEnded = <String>[];

    final coordinator = MobilePowerKeepaliveCoordinator(
      setAndroidBackgrounded: (_, {required timeout}) {},
      endAndroidSession: (token, [successor]) => androidEnded.add(token),
      now: tester.binding.clock.now,
    );

    coordinator.attachSession(
      token: 'tok-detach',
      sessionId: 'sess-detach',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: (_) => resumeCalls++,
      refreshVideo: (_) => refreshCalls++,
      getAudioDisabled: () => audioCompleter.future,
      toggleAudio: () => toggleCalls++,
      onTimeoutDisconnect: () => timeoutCalls++,
    );

    expect(coordinator.isObserverAttached, isTrue);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();

    // Detach while audio check is still in flight and 30s timer is pending.
    coordinator.detachSession('tok-detach');
    expect(coordinator.isObserverAttached, isFalse);
    expect(coordinator.hasAttachedSessions, isFalse);

    // Late audio reply must NOT toggle audio on the detached session.
    audioCompleter.complete(false);
    await tester.pump();
    expect(toggleCalls, 0);

    // Advancing past 30s must NOT trigger timeout disconnect or endAndroidSession.
    await tester.pump(const Duration(seconds: 40));
    expect(timeoutCalls, 0);
    expect(androidEnded, isEmpty);

    // Subsequent resume must NOT call resumeVideo/refreshVideo.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(resumeCalls, 0);
    expect(refreshCalls, 0);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets(
      'foreground resume arriving before async audio check finishes never mutes audio after resume',
      (tester) async {
    final audioCompleter = Completer<bool?>();
    var toggleCalls = 0;

    final coordinator = MobilePowerKeepaliveCoordinator(
      setAndroidBackgrounded: (_, {required timeout}) {},
      endAndroidSession: (_, [successor]) {},
      now: tester.binding.clock.now,
    );

    coordinator.attachSession(
      token: 'tok-race',
      sessionId: 'sess-race',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: (_) {},
      refreshVideo: (_) {},
      getAudioDisabled: () => audioCompleter.future,
      toggleAudio: () => toggleCalls++,
      onTimeoutDisconnect: () {},
    );

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();

    audioCompleter.complete(false);
    await tester.pump();

    expect(toggleCalls, 0);
    expect(coordinator.isAudioMutedByKeepalive('tok-race'), isFalse);

    coordinator.detachSession('tok-race');
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  for (final nativeExpiry in [false, true]) {
    testWidgets(
        nativeExpiry
            ? 'unlock at 11s waits for native expiry before restoring'
            : 'resume at 31s expires before an overdue Dart timer runs',
        (tester) async {
      var now = DateTime.utc(2026);
      final nativeReply = Completer<Set<String>>();
      final ended = <String>[];
      final audioAtDisconnect = <bool>[];
      var audioDisabled = false;
      var restores = 0;
      final coordinator = MobilePowerKeepaliveCoordinator(
        now: () => now,
        setAndroidBackgrounded: (_, {required timeout}) {},
        reconcileExpiredNativeTokens: () => nativeReply.future,
        endAndroidSession: (token, [successor]) => ended.add(token),
      );
      coordinator.attachSession(
        token: 'owner',
        sessionId: 'session',
        getActiveDisplays: () => [0],
        pauseVideo: () {},
        resumeVideo: (_) => restores++,
        refreshVideo: (_) => restores++,
        getAudioDisabled: () => audioDisabled,
        toggleAudio: () async {
          await Future<void>.value();
          audioDisabled = !audioDisabled;
        },
        onTimeoutDisconnect: () => audioAtDisconnect.add(audioDisabled),
      );
      coordinator.handleAppLifecycleState(AppLifecycleState.paused);
      await tester.pump();
      expect(audioDisabled, isTrue);
      now = now.add(Duration(seconds: nativeExpiry ? 11 : 31));
      coordinator.handleAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(restores, 0);
      if (nativeExpiry) expect(audioAtDisconnect, isEmpty);
      nativeReply.complete(nativeExpiry ? {'owner'} : {});
      await tester.pump();
      expect(restores, 0);
      expect(ended, ['owner']);
      expect(audioAtDisconnect, [false]);
      await coordinator.detachSession('owner');
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  testWidgets(
      'overlapping pages share one mute and only the new owner disconnects',
      (tester) async {
    final toggles = <String>[];
    final closed = <String>[];
    var audioDisabled = false;
    final coordinator =
        MobilePowerKeepaliveCoordinator(now: tester.binding.clock.now);
    void attach(String token) => coordinator.attachSession(
          token: token,
          sessionId: 'shared',
          getActiveDisplays: () => [0],
          pauseVideo: () {},
          resumeVideo: (_) {},
          refreshVideo: (_) {},
          getAudioDisabled: () => audioDisabled,
          toggleAudio: () {
            toggles.add(token);
            audioDisabled = !audioDisabled;
          },
          onTimeoutDisconnect: () => closed.add(token),
        );
    attach('old');
    coordinator.handleAppLifecycleState(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 10));
    attach('new');
    await coordinator.detachSession('old');
    await tester.pump();
    expect(toggles, ['old']);
    expect(audioDisabled, isTrue);
    await tester.pump(const Duration(seconds: 20));
    expect(toggles, ['old', 'new']);
    expect(audioDisabled, isFalse);
    expect(closed, ['new']);
    await coordinator.detachSession('new');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('display follow re-pauses capture and resume and refresh agree',
      (tester) async {
    final events = <String>[];
    var display = 0;
    final coordinator = MobilePowerKeepaliveCoordinator();
    coordinator.attachSession(
      token: 'page',
      sessionId: 'session',
      getActiveDisplays: () => [display],
      pauseVideo: () => events.add('pause'),
      resumeVideo: (d) => events.add('resume $d'),
      refreshVideo: (d) => events.add('refresh $d'),
      getAudioDisabled: () => true,
      toggleAudio: () {},
      onTimeoutDisconnect: () {},
    );
    coordinator.handleAppLifecycleState(AppLifecycleState.paused);
    display = 1;
    coordinator.notifyDisplayChanged('page', [display]);
    display = 2;
    coordinator.handleAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(events, ['pause', 'pause', 'resume [2]', 'refresh [2]']);
    await coordinator.detachSession('page');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('detach restores the peer audio preference after a pending mute',
      (tester) async {
    var audioDisabled = false;
    final write = Completer<void>();
    final coordinator = MobilePowerKeepaliveCoordinator();
    coordinator.attachSession(
      token: 'page',
      sessionId: 'session',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: (_) {},
      refreshVideo: (_) {},
      getAudioDisabled: () => audioDisabled,
      toggleAudio: () async {
        await write.future;
        audioDisabled = !audioDisabled;
      },
      onTimeoutDisconnect: () => fail('detached page disconnected'),
    );
    coordinator.handleAppLifecycleState(AppLifecycleState.paused);
    await tester.pump();
    final detached = coordinator.detachSession('page');
    write.complete();
    await detached;
    expect(audioDisabled, isFalse);
    expect(coordinator.hasAttachedSessions, isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('disposing a muted page restores its preference before close',
      (tester) async {
    var audioDisabled = false;
    final restored = Completer<void>();
    final coordinator = MobilePowerKeepaliveCoordinator();
    coordinator.attachSession(
      token: 'page',
      sessionId: 'session',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: (_) {},
      refreshVideo: (_) {},
      getAudioDisabled: () => audioDisabled,
      toggleAudio: () async {
        if (audioDisabled) await restored.future;
        audioDisabled = !audioDisabled;
      },
      onTimeoutDisconnect: () => fail('detached session timed out'),
    );
    coordinator.handleAppLifecycleState(AppLifecycleState.paused);
    await tester.pump();
    expect(audioDisabled, isTrue);
    final detaching = coordinator.detachSession('page');
    expect(detaching, isNotNull);
    restored.complete();
    await detaching;
    expect(audioDisabled, isFalse);
    expect(coordinator.hasAttachedSessions, isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  test('keepalive uses the same config IDs as Rust', () {
    for (final entry in {
      '123456': '123456',
      '123456/r': '123456',
      r'123456\r': '123456',
      '123@server?key=secret': '123@server',
      '123/r@server?key=secret': '123@server',
      'id@first@second': 'id@first',
      'plain?key=x': 'plain?key=x',
    }.entries) {
      expect(canonicalKeepalivePeerConfigId(entry.key), entry.value);
    }
  });

  for (final samePeer in [true, false]) {
    testWidgets('native expiry across handoff (same peer: $samePeer)',
        (tester) async {
      final reply = Completer<Set<String>>();
      final events = <String>[];
      final coordinator = MobilePowerKeepaliveCoordinator(
        reconcileExpiredNativeTokens: () => reply.future,
        now: tester.binding.clock.now,
      );
      final binding = _PeerAudioBinding()..livePeer = '123@server';
      platformFFI.setBindingForTesting(binding);
      void attach(String token, String rawId) => coordinator.attachSession(
            token: token,
            sessionId: 'shared',
            getActiveDisplays: () => [0],
            peerAudio: KeepalivePeerAudio.forSession(rawId, _sessionId,
                currentPeerId: () => rawId),
            pauseVideo: () {},
            resumeVideo: (_) => events.add('resume $token'),
            refreshVideo: (_) => events.add('refresh $token'),
            getAudioDisabled: () => true,
            toggleAudio: () {},
            onTimeoutDisconnect: () => events.add('disconnect $token'),
          );
      attach('A', '123/r@server?key=old');
      coordinator.handleAppLifecycleState(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 11));
      coordinator.handleAppLifecycleState(AppLifecycleState.resumed);
      attach('B', samePeer ? '123@server?key=new' : '456@server');
      reply.complete({'A'});
      await tester.pump();
      expect(events, samePeer ? ['disconnect B'] : isEmpty);
      expect(coordinator.didTimeoutInBackground('B'), samePeer);
      await coordinator.detachSession('B');
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  for (final samePeer in [true, false]) {
    testWidgets(
        samePeer
            ? 'same peer inherits the screen-off deadline at nine seconds'
            : 'different peer gets a full deadline at 29 seconds',
        (tester) async {
      final native = <String>[];
      final coordinator = MobilePowerKeepaliveCoordinator(
        now: tester.binding.clock.now,
        endAndroidSession: (token, [successor]) => native
            .add(successor == null ? 'end $token' : '$token to $successor'),
        setAndroidBackgrounded: (bg, {required timeout}) =>
            native.add('arm ${timeout.inSeconds}'),
      );
      final ended = <String>[];
      platformFFI.setBindingForTesting(_SessionBinding());
      void attach(String token, String peer) => coordinator.attachSession(
          token: token,
          sessionId: 'shared',
          getActiveDisplays: () => [],
          pauseVideo: () {},
          resumeVideo: (_) {},
          refreshVideo: (_) {},
          getAudioDisabled: () => true,
          toggleAudio: () {},
          peerAudio: KeepalivePeerAudio.forSession(peer, _sessionId,
              currentPeerId: () => peer),
          onTimeoutDisconnect: () => ended.add(token));
      attach('A', 'first');
      coordinator.handleAppLifecycleState(AppLifecycleState.paused);
      if (samePeer) coordinator.notifyScreenLocked();
      await tester.pump(Duration(seconds: samePeer ? 9 : 29));
      attach('B', samePeer ? 'first' : 'second');
      expect(
          native,
          samePeer
              ? ['arm 30', 'arm 10', 'A to B']
              : ['arm 30', 'end A', 'arm 30']);
      expect(ended, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      if (!samePeer) {
        expect(ended, isEmpty);
        await tester.pump(const Duration(seconds: 29));
      }
      expect(ended, ['B']);
      await coordinator.detachSession('B');
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  for (final killed in [false, true]) {
    testWidgets(
        killed
            ? 'next process repairs a marked peer before opening'
            : 'closed-session detach repairs the stored peer preference',
        (tester) async {
      var muted = false;
      var marked = false;
      var live = false;
      final markerAtToggle = <bool>[];
      final peer = KeepalivePeerAudio(
        peerId: 'peer',
        isLivePeer: () => live,
        restoreLivePeerAudio: () => muted = false,
        hasPendingKeepaliveMuteMarker: () => marked,
        markKeepaliveMute: () => marked = true,
        clearKeepaliveMute: () => marked = false,
        restoreClosedPeerAudio: () {
          muted = false;
          marked = false;
        },
      );
      var coordinator = MobilePowerKeepaliveCoordinator();
      void attach() => coordinator.attachSession(
            token: 'page',
            sessionId: 'session',
            peerAudio: peer,
            getActiveDisplays: () => [],
            pauseVideo: () {},
            resumeVideo: (_) {},
            refreshVideo: (_) {},
            getAudioDisabled: () => muted,
            toggleAudio: () {
              markerAtToggle.add(marked);
              muted = !muted;
            },
            onTimeoutDisconnect: () {},
          );
      attach();
      live = true;
      coordinator.handleAppLifecycleState(AppLifecycleState.paused);
      await tester.pump();
      expect(muted && marked, isTrue);
      live = false;
      if (killed) {
        coordinator.resetForTest(); // Discard Dart state without detaching.
        coordinator = MobilePowerKeepaliveCoordinator();
        attach();
        expect(muted, isFalse);
        expect(marked, isFalse);
      }
      await coordinator.detachSession('page', closed: true);
      expect(muted, isFalse);
      expect(marked, isFalse);
      expect(markerAtToggle, [true]);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  for (final resumeDuringMark in [true, false]) {
    testWidgets(
        'live marker is locked before mute (resume during write: $resumeDuringMark)',
        (tester) async {
      final binding = _PeerAudioBinding()
        ..livePeer = '123@server'
        ..finishMark = Completer<void>();
      platformFFI.setBindingForTesting(binding);
      final peer = KeepalivePeerAudio.forSession(
          '123/r@server?key=private', _sessionId,
          currentPeerId: () => '123@server');
      final coordinator = MobilePowerKeepaliveCoordinator(
        reconcileExpiredNativeTokens: () async => {},
      );
      coordinator.attachSession(
          token: 'A',
          sessionId: 'shared',
          getActiveDisplays: () => [],
          pauseVideo: () {},
          resumeVideo: (_) {},
          refreshVideo: (_) {},
          peerAudio: peer,
          getAudioDisabled: () => binding.muted,
          toggleAudio: () => binding.sessionToggleOption(
              sessionId: _sessionId, value: 'disable-audio'),
          onTimeoutDisconnect: () {});
      coordinator.handleAppLifecycleState(AppLifecycleState.paused);
      await binding.markStarted.future;
      expect(binding.toggles, isEmpty);
      if (resumeDuringMark) {
        coordinator.handleAppLifecycleState(AppLifecycleState.resumed);
      }
      binding.finishMark!.complete();
      await tester.pump();
      if (!resumeDuringMark) {
        expect(binding.muted, isTrue);
        expect(binding.markers['123@server'], '123@server');
        coordinator.handleAppLifecycleState(AppLifecycleState.resumed);
        await tester.pump();
      }
      expect(binding.toggles, resumeDuringMark ? isEmpty : [true, false]);
      expect(binding.liveWrites, ['123@server', 'clear:123@server']);
      expect(binding.markers, isEmpty);
      expect(binding.closedMarkerWrites, isEmpty);
      expect(binding.repairedPeers, isEmpty);
      await coordinator.detachSession('A');
      binding.livePeer = null;
      binding.markers['123@server'] = resumeDuringMark ? '1' : '123@server';
      binding.muted = true;
      peer.recoverIfClosed();
      expect(binding.repairedPeers, ['123@server']);
      expect(binding.closedMarkerWrites, ['123@server']);
      expect(binding.muted, isFalse);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  test('a delayed marker for A cannot claim B’s audio', () async {
    final binding = _PeerAudioBinding()
      ..livePeer = 'A'
      ..finishMark = Completer<void>();
    platformFFI.setBindingForTesting(binding);
    KeepalivePeerAudio peer(String id) =>
        KeepalivePeerAudio.forSession(id, _sessionId,
            currentPeerId: () => binding.livePeer ?? '');
    final a = peer('A');
    final b = peer('B');
    final writing = a.markKeepaliveMute();
    await binding.markStarted.future;
    binding.livePeer = 'B';
    binding.muted = true; // B was muted by its user.
    binding.finishMark!.complete();
    await writing;
    // Even a binding that writes A's queued value into B's config cannot
    // authorize Dart to restore B. Rust rejects that write at the lock as well.
    expect(binding.markers['B'], 'A');
    expect(b.hasPendingKeepaliveMuteMarker(), isFalse);
    await a.markKeepaliveMute();
    await b.restore();
    binding.livePeer = null;
    b.recoverIfClosed();
    expect(binding.liveWrites, ['A']);
    expect(binding.toggles, isEmpty);
    expect(binding.repairedPeers, isEmpty);
    expect(binding.muted, isTrue);
  });

  test('a queued live marker clear cannot erase the replacement peer’s mute',
      () async {
    final binding = _PeerAudioBinding()
      ..livePeer = 'A'
      ..finishMark = Completer<void>();
    platformFFI.setBindingForTesting(binding);
    final a = KeepalivePeerAudio.forSession('A', _sessionId,
        currentPeerId: () => binding.livePeer ?? '');
    final clearing = a.clearKeepaliveMute();
    await binding.markStarted.future;
    binding.livePeer = 'B';
    binding.markers['B'] = 'B';
    binding.finishMark!.complete();
    await clearing;
    expect(binding.liveWrites, ['clear:A']);
    expect(binding.markers['B'], 'B');
  });

  test('first-frame migration cannot toggle or record a superseded peer',
      () async {
    final binding = _MigrationBinding();
    platformFFI.setBindingForTesting(binding);
    var owner = 'A';
    final toggled = <String>[];
    final migration = ensureSessionPeerDefaultAudioMuted(
      peerId: 'A',
      currentlyMuted: false,
      isStillActive: () => owner == 'A',
      verifyMuted: () => toggled.isNotEmpty,
      toggleDisableAudio: () async => toggled.add(owner),
    );
    await binding.initStarted.future;
    owner = 'B';
    binding.finishInit.complete();
    expect(await migration, isFalse);
    expect(toggled, isEmpty);
    expect(binding.options[kOptionMacAudioMigratedPeers], isNull);
  });

  testWidgets('timeout and silent native mute both leave migration pending',
      (tester) async {
    final binding = _MigrationBinding()
      ..options[kOptionMacDefaultMuteInit] = 'Y';
    platformFFI.setBindingForTesting(binding);
    final coordinator = MobilePowerKeepaliveCoordinator();
    coordinator.attachSession(
        token: 'A',
        sessionId: 'shared',
        getActiveDisplays: () => [],
        pauseVideo: () {},
        resumeVideo: (_) {},
        refreshVideo: (_) {},
        getAudioDisabled: () => true,
        toggleAudio: () {},
        onTimeoutDisconnect: () {});
    var attempts = 0;
    Future<bool> migrate() => ensureSessionPeerDefaultAudioMuted(
        peerId: 'A',
        currentlyMuted: false,
        isStillActive: () => coordinator.isSessionActiveForAudio('A'),
        verifyMuted: () => false,
        toggleDisableAudio: () async {
          attempts++;
        });
    expect(await migrate(), isFalse);
    expect(attempts, 1);
    coordinator.handleAppLifecycleState(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 30));
    expect(coordinator.isCurrentOwner('A'), isTrue);
    expect(await migrate(), isFalse);
    expect(attempts, 1);
    expect(binding.options[kOptionMacAudioMigratedPeers], isNull);
    await coordinator.detachSession('A');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('pending first-frame migration owns the default mute',
      (tester) async {
    var migrationComplete = false;
    var muted = false;
    final coordinator = MobilePowerKeepaliveCoordinator();
    coordinator.attachSession(
      token: 'page',
      sessionId: 'session',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: (_) {},
      refreshVideo: (_) {},
      canMuteAudio: () => migrationComplete,
      getAudioDisabled: () => muted,
      toggleAudio: () => fail('keepalive toggled the migrated preference'),
      onTimeoutDisconnect: () {},
    );
    coordinator.handleAppLifecycleState(AppLifecycleState.paused);
    await tester.pump();
    expect(muted, isFalse);
    muted = shouldMigratePeerToDefaultMute(
        peerId: 'peer',
        migratedPeersCsv: '',
        currentUserDefault: 'Y',
        currentlyMuted: muted);
    migrationComplete = true;
    coordinator.notifySessionReady('page');
    await tester.pump();
    coordinator.handleAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(muted, isTrue);
    await coordinator.detachSession('page');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
      'empty monitor list retains the restore until display zero returns',
      (tester) async {
    var displays = [1];
    final resumed = <List<int>>[];
    final coordinator = MobilePowerKeepaliveCoordinator();
    coordinator.attachSession(
      token: 'page',
      sessionId: 'session',
      getActiveDisplays: () => displays,
      pauseVideo: () {},
      resumeVideo: resumed.add,
      refreshVideo: resumed.add,
      getAudioDisabled: () => true,
      toggleAudio: () {},
      onTimeoutDisconnect: () {},
    );
    coordinator.handleAppLifecycleState(AppLifecycleState.paused);
    displays = [];
    coordinator.handleAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(resumed, isEmpty);
    expect(coordinator.isVideoPaused('page'), isTrue);
    displays = [0];
    coordinator.notifyDisplayChanged('page', displays);
    await tester.pump();
    expect(resumed, [
      [0],
      [0]
    ]);
    expect(coordinator.isVideoPaused('page'), isFalse);
    await coordinator.detachSession('page');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('replacement waiting for its first frame restores valid capture',
      (tester) async {
    final coordinator = MobilePowerKeepaliveCoordinator();
    var selected = 1;
    var count = 2;
    var waiting = false;
    final resumed = <List<int>>[];
    void attach(String token) => coordinator.attachSession(
        token: token,
        sessionId: 'shared',
        getActiveDisplays: () => resolveActiveMobileDisplays(
            isPeerInfoSet: true,
            waitingForFirstImage: waiting,
            currentDisplay: selected,
            displayCount: count),
        getRestoreDisplays: (saved) => resolveMobileRestoreDisplays(
            isPeerInfoSet: true,
            currentDisplay: selected,
            displayCount: count,
            savedDisplays: saved),
        pauseVideo: () {},
        resumeVideo: resumed.add,
        refreshVideo: resumed.add,
        getAudioDisabled: () => true,
        toggleAudio: () {},
        onTimeoutDisconnect: () {});
    attach('A');
    coordinator.handleAppLifecycleState(AppLifecycleState.paused);
    waiting = true;
    count = 1;
    selected = 0;
    attach('B');
    coordinator.handleAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(resumed, [
      [0],
      [0]
    ]);
    await coordinator.detachSession('B');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
      'unplug and first-frame reconnect defer automatic capture while paused',
      (tester) async {
    platformFFI.setBindingForTesting(_SessionBinding());
    await tester.pumpWidget(
        MaterialApp(navigatorKey: common.globalKey, home: const SizedBox()));
    final ffi = FFI(null)..id = 'peer';
    final model = ffi.ffiModel;
    final deferred = <int>[];
    model.pauseFollowedDisplay = (display) {
      deferred.add(display);
      return true;
    };
    model.pi.isSupportMultiUiSession = true;
    model.pi.currentDisplay = 2;
    await model
        .handleSyncPeerInfo({'displays': '[{},{}]'}, ffi.sessionId, ffi.id);
    expect(model.pi.currentDisplay, 0);
    model.pendingMonitorRestore = 1;
    model.waitForFirstImage.value = true;
    model.waitForImageDialogShow.value = false;
    await ffi.onEvent2UIRgba();
    expect(deferred, [0, 1]);
    expect(model.pi.currentDisplay, 1);
  });

  testWidgets(
      'queued and late close events cannot shut down the replacement stream',
      (tester) async {
    final wasMobile = common.isMobile;
    common.isMobile = true;
    addTearDown(() => common.isMobile = wasMobile);
    final first = StreamController<EventToUI>(sync: true);
    final second = StreamController<EventToUI>(sync: true);
    final binding = _SessionBinding()..streams.addAll([first, second]);
    platformFFI.setBindingForTesting(binding);
    final ffi = FFI(null)..start('A');
    await tester.pump(const Duration(seconds: 1));
    first.add(const EventToUI.event('close')); // Already queued for dispatch.
    ffi.start('B');
    CurrentDisplayState.init('B');
    addTearDown(() => CurrentDisplayState.delete('B'));
    await tester.pump(const Duration(seconds: 1));
    first.add(const EventToUI.event('close'));
    var frames = 0;
    ffi.imageModel.addListener(() => frames++);
    second.add(const EventToUI.texture(0, false));
    await tester.pump();
    expect(ffi.closed, isFalse);
    expect(frames, 1);
    unawaited(first.close());
    unawaited(second.close());
    await tester.pump();
  });

  for (final afterTexture in [false, true]) {
    testWidgets(
        'replacement during ${afterTexture ? "image" : "texture"} disposal keeps its models and session',
        (tester) async {
      final wasMobile = common.isMobile;
      common.isMobile = true;
      addTearDown(() => common.isMobile = wasMobile);
      final binding = _SessionBinding();
      platformFFI.setBindingForTesting(binding);
      final ffi = FFI(null)..start('old');
      final closing = ffi.close();
      if (afterTexture) await Future<void>.value();
      ffi.start('replacement',
          isViewCamera: afterTexture, isFileTransfer: !afterTexture);
      ffi.cursorModel.gotMouseControl = false;
      ffi.canvasModel.update(1, 2, 3);
      ffi.ffiModel.lastUserDisplay = 1;
      ffi.imageModel.addCallbackOnFirstImage((_) {});
      await closing;
      expect(binding.sessionCloses, 0);
      expect(ffi.cursorModel.gotMouseControl, isFalse);
      expect(ffi.canvasModel.scale, 3);
      expect(ffi.closed, isFalse);
      expect(ffi.id, 'replacement');
      expect(ffi.ffiModel.lastUserDisplay, 1);
      expect(ffi.imageModel.callbacksOnFirstImage, hasLength(1));
      await tester.pump(const Duration(seconds: 1));
    });
  }

  testWidgets('non-mobile desktop platforms skip background pause and timeout',
      (tester) async {
    var pauseCalls = 0;
    var timeoutCalls = 0;
    final coordinator = MobilePowerKeepaliveCoordinator(
      setAndroidBackgrounded: (_, {required timeout}) {
        fail('desktop platform must not notify Android');
      },
      endAndroidSession: (_, [successor]) {
        fail('desktop platform must not end Android session');
      },
      now: tester.binding.clock.now,
    );

    coordinator.attachSession(
      token: 'tok-desktop',
      sessionId: 'sess-desktop',
      getActiveDisplays: () => [0],
      pauseVideo: () => pauseCalls++,
      resumeVideo: (_) {},
      refreshVideo: (_) {},
      getAudioDisabled: () async => false,
      toggleAudio: () {},
      onTimeoutDisconnect: () => timeoutCalls++,
    );

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 60));

    expect(pauseCalls, 0);
    expect(timeoutCalls, 0);
    expect(coordinator.isBackgrounded, isFalse);

    coordinator.detachSession('tok-desktop');
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}
