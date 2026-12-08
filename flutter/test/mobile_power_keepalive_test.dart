import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/mobile_power_keepalive.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
      [0],
    );
    expect(
      resolveActiveMobileDisplays(
        isPeerInfoSet: true,
        waitingForFirstImage: false,
        currentDisplay: -2,
        displayCount: 0,
      ),
      [0],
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
      setAndroidBackgrounded: (bg, {required timeout}) {
        androidBgCalls.add((bg, timeout));
      },
      endAndroidSession: (token) {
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
      refreshVideo: () => events.add('refreshVideo'),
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
      endAndroidSession: (_) {},
      now: tester.binding.clock.now,
    );

    coordinator.attachSession(
      token: 'tok-muted',
      sessionId: 'sess-muted',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: resumedDisplays.add,
      refreshVideo: () => refreshCalls++,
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
      refreshVideo: () {},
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
      setAndroidBackgrounded: (bg, {required timeout}) {
        androidBgCalls.add((bg, timeout));
      },
      endAndroidSession: (_) {},
      now: tester.binding.clock.now,
    );

    coordinator.attachSession(
      token: 'tok-dup',
      sessionId: 'sess-dup',
      getActiveDisplays: () => [0],
      pauseVideo: () => pauseCount++,
      resumeVideo: (_) {},
      refreshVideo: () {},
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
      'pre-first-frame backgrounding skips video pause and audio mute while still arming 30s timeout',
      (tester) async {
    var pauseCount = 0;
    var resumeCount = 0;
    var refreshCount = 0;
    var audioCheckCount = 0;
    var timeoutCount = 0;
    final androidEnded = <String>[];

    final coordinator = MobilePowerKeepaliveCoordinator(
      setAndroidBackgrounded: (_, {required timeout}) {},
      endAndroidSession: androidEnded.add,
      now: tester.binding.clock.now,
    );

    coordinator.attachSession(
      token: 'tok-pre',
      sessionId: 'sess-pre',
      getActiveDisplays: () => const <int>[],
      pauseVideo: () => pauseCount++,
      resumeVideo: (_) => resumeCount++,
      refreshVideo: () => refreshCount++,
      getAudioDisabled: () {
        audioCheckCount++;
        return false;
      },
      toggleAudio: () {},
      onTimeoutDisconnect: () => timeoutCount++,
    );

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();

    expect(pauseCount, 0);
    expect(audioCheckCount, 0);
    expect(coordinator.isVideoPaused('tok-pre'), isFalse);

    // Resume before 30s does not call resumeVideo or refreshVideo.
    await tester.pump(const Duration(seconds: 5));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(resumeCount, 0);
    expect(refreshCount, 0);
    expect(timeoutCount, 0);

    // Background again and let 30s elapse -> still times out cleanly.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 30));
    expect(timeoutCount, 1);
    expect(androidEnded, ['tok-pre']);

    coordinator.detachSession('tok-pre');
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
      endAndroidSession: androidEnded.add,
      now: tester.binding.clock.now,
    );

    coordinator.attachSession(
      token: 'tok-expire',
      sessionId: 'sess-expire',
      getActiveDisplays: () => [0, 1],
      pauseVideo: () => pauseCount++,
      resumeVideo: (_) => resumeCount++,
      refreshVideo: () => refreshCount++,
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

    // Returning to foreground after timeout must NOT restore video or unmute audio.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(resumeCount, 0);
    expect(refreshCount, 0);
    expect(audioToggleCount, 1);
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
      endAndroidSession: (_) {},
      now: tester.binding.clock.now,
    );

    customCoordinator.attachSession(
      token: 'tok-10s',
      sessionId: 'sess-10s',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: (_) {},
      refreshVideo: () {},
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
      endAndroidSession: (_) {},
      now: tester.binding.clock.now,
    );

    dynamicCoordinator.attachSession(
      token: 'tok-lock',
      sessionId: 'sess-lock',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: (_) {},
      refreshVideo: () {},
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
      endAndroidSession: (_) {},
      now: tester.binding.clock.now,
    );
    shortCoordinator.attachSession(
      token: 'tok-short',
      sessionId: 'sess-short',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: (_) {},
      refreshVideo: () {},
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
      endAndroidSession: zeroEnded.add,
      now: tester.binding.clock.now,
    );

    zeroCoordinator.attachSession(
      token: 'tok-zero',
      sessionId: 'sess-zero',
      getActiveDisplays: () => [0],
      pauseVideo: () => zeroPauseCount++,
      resumeVideo: (_) {},
      refreshVideo: () {},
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
      endAndroidSession: (_) {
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
      refreshVideo: () {},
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
      endAndroidSession: androidEnded.add,
      now: tester.binding.clock.now,
    );

    coordinator.attachSession(
      token: 'tok-detach',
      sessionId: 'sess-detach',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: (_) => resumeCalls++,
      refreshVideo: () => refreshCalls++,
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
      endAndroidSession: (_) {},
      now: tester.binding.clock.now,
    );

    coordinator.attachSession(
      token: 'tok-race',
      sessionId: 'sess-race',
      getActiveDisplays: () => [0],
      pauseVideo: () {},
      resumeVideo: (_) {},
      refreshVideo: () {},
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

  testWidgets('non-mobile desktop platforms skip background pause and timeout',
      (tester) async {
    var pauseCalls = 0;
    var timeoutCalls = 0;
    final coordinator = MobilePowerKeepaliveCoordinator(
      setAndroidBackgrounded: (_, {required timeout}) {
        fail('desktop platform must not notify Android');
      },
      endAndroidSession: (_) {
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
      refreshVideo: () {},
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
