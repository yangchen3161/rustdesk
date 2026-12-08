import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../consts.dart';
import 'android_session_keepalive.dart';

/// Unified bounded background keepalive window for iOS and Android sessions.
const Duration kDefaultBackgroundKeepaliveDuration = Duration(seconds: 30);

/// Shorter bounded background keepalive cap when the device screen locks/turns off.
const Duration kScreenLockedKeepaliveDuration = Duration(seconds: 10);

typedef ActiveDisplaysGetter = List<int> Function();
typedef PauseVideoCallback = FutureOr<void> Function();
typedef ResumeVideoCallback = FutureOr<void> Function(List<int> displays);
typedef RefreshVideoCallback = FutureOr<void> Function();
typedef AudioDisabledGetter = FutureOr<bool?> Function();
typedef ToggleAudioCallback = FutureOr<void> Function();
typedef BackgroundTimeoutCallback = FutureOr<void> Function();
typedef SetAndroidBackgroundedCallback = FutureOr<void> Function(
  bool backgrounded, {
  required Duration timeout,
});
typedef EndAndroidSessionCallback = FutureOr<void> Function(String token);

/// Resolves the concrete remote display indices currently active for a mobile
/// session, returning an empty list before the first frame arrives so we never
/// unsubscribe displays prematurely.
List<int> resolveActiveMobileDisplays({
  required bool isPeerInfoSet,
  required bool waitingForFirstImage,
  required int currentDisplay,
  required int displayCount,
}) {
  if (!isPeerInfoSet || waitingForFirstImage) {
    return const <int>[];
  }
  if (currentDisplay == kAllDisplayValue) {
    if (displayCount > 0) {
      return List<int>.generate(displayCount, (i) => i, growable: false);
    }
    return const <int>[0];
  }
  if (currentDisplay >= 0) {
    return <int>[currentDisplay];
  }
  return const <int>[0];
}

/// Converts display indices to the [Int32List] payload required by
/// `bind.sessionSwitchDisplay`.
Int32List encodeMobileDisplayList(List<int> displays) =>
    displays.isEmpty ? Int32List(0) : Int32List.fromList(displays);

class _ManagedSession {
  _ManagedSession({
    required this.token,
    required this.sessionId,
    required this.getActiveDisplays,
    required this.pauseVideo,
    required this.resumeVideo,
    required this.refreshVideo,
    required this.getAudioDisabled,
    required this.toggleAudio,
    required this.onTimeoutDisconnect,
    this.keepaliveDurationOverride,
  });

  final String token;
  final String sessionId;
  final ActiveDisplaysGetter getActiveDisplays;
  final PauseVideoCallback pauseVideo;
  final ResumeVideoCallback resumeVideo;
  final RefreshVideoCallback refreshVideo;
  final AudioDisabledGetter getAudioDisabled;
  final ToggleAudioCallback toggleAudio;
  final BackgroundTimeoutCallback onTimeoutDisconnect;
  final Duration? keepaliveDurationOverride;

  List<int>? pausedDisplays;
  bool mutedAudioByKeepalive = false;
  bool timedOutInBackground = false;
  bool detached = false;
  int lifecycleEpoch = 0;
  Timer? backgroundTimer;
  DateTime? timeoutDeadline;

  Duration? effectiveDuration(Duration? defaultDuration) {
    final duration = keepaliveDurationOverride ?? defaultDuration;
    if (duration == null) return null;
    return duration < Duration.zero ? Duration.zero : duration;
  }

  void cancelTimer() {
    backgroundTimer?.cancel();
    backgroundTimer = null;
    timeoutDeadline = null;
  }
}

class _LifecycleObserver with WidgetsBindingObserver {
  _LifecycleObserver(this._coordinator);

  final MobilePowerKeepaliveCoordinator _coordinator;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _coordinator.handleAppLifecycleState(state);
  }
}

/// Coordinates power-aware background keepalive across iOS and Android:
/// - Pauses remote video streaming (unsubscribing display capture on the peer)
///   and mutes remote audio only if audio was enabled when entering background.
/// - Notifies Android's native `OutgoingSessionService` to arm its bounded
///   watchdog timer and screen-off cap.
/// - Restores subscribed displays, requests an IDR keyframe, and unmutes audio
///   (if muted by us) when returning to foreground before the timeout expires.
/// - Ends native keepalive and disconnects cleanly once the bounded keepalive
///   window expires in background.
class MobilePowerKeepaliveCoordinator {
  MobilePowerKeepaliveCoordinator({
    this.keepaliveDuration = kDefaultBackgroundKeepaliveDuration,
    SetAndroidBackgroundedCallback? setAndroidBackgrounded,
    EndAndroidSessionCallback? endAndroidSession,
    DateTime Function()? now,
    bool bindLifecycleObserver = true,
  })  : _setAndroidBackgrounded = setAndroidBackgrounded ??
            ((bool backgrounded, {required Duration timeout}) =>
                AndroidSessionKeepalive.setAppBackgrounded(
                  backgrounded,
                  timeout: timeout,
                )),
        _endAndroidSession =
            endAndroidSession ?? AndroidSessionKeepalive.endSession,
        _now = now ?? DateTime.now,
        _bindLifecycleObserver = bindLifecycleObserver {
    _observer = _LifecycleObserver(this);
  }

  final SetAndroidBackgroundedCallback _setAndroidBackgrounded;
  final EndAndroidSessionCallback _endAndroidSession;
  final DateTime Function() _now;
  final bool _bindLifecycleObserver;

  late final _LifecycleObserver _observer;
  final Map<String, _ManagedSession> _sessions = <String, _ManagedSession>{};

  Duration? keepaliveDuration;
  bool _observerAttached = false;
  bool _isBackgrounded = false;
  bool _androidNotifiedBackgrounded = false;

  bool get isEnabled => keepaliveDuration != null;
  bool get isBackgrounded => _isBackgrounded;
  bool get hasAttachedSessions => _sessions.isNotEmpty;
  bool get isObserverAttached => _observerAttached;

  bool isVideoPaused(String token) =>
      _sessions[token]?.pausedDisplays != null;

  bool isAudioMutedByKeepalive(String token) =>
      _sessions[token]?.mutedAudioByKeepalive == true;

  bool didTimeoutInBackground(String token) =>
      _sessions[token]?.timedOutInBackground == true;

  bool get _isMobilePlatform =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  void attachSession({
    required String token,
    required String sessionId,
    required ActiveDisplaysGetter getActiveDisplays,
    required PauseVideoCallback pauseVideo,
    required ResumeVideoCallback resumeVideo,
    required RefreshVideoCallback refreshVideo,
    required AudioDisabledGetter getAudioDisabled,
    required ToggleAudioCallback toggleAudio,
    required BackgroundTimeoutCallback onTimeoutDisconnect,
    Duration? keepaliveDuration,
  }) {
    final existing = _sessions.remove(token);
    if (existing != null) {
      existing.detached = true;
      existing.cancelTimer();
    }
    _sessions[token] = _ManagedSession(
      token: token,
      sessionId: sessionId,
      getActiveDisplays: getActiveDisplays,
      pauseVideo: pauseVideo,
      resumeVideo: resumeVideo,
      refreshVideo: refreshVideo,
      getAudioDisabled: getAudioDisabled,
      toggleAudio: toggleAudio,
      onTimeoutDisconnect: onTimeoutDisconnect,
      keepaliveDurationOverride: keepaliveDuration,
    );
    _syncObserver();
  }

  void detachSession(String token) {
    final removed = _sessions.remove(token);
    if (removed == null) return;
    removed.detached = true;
    removed.lifecycleEpoch++;
    removed.cancelTimer();
    removed.pausedDisplays = null;
    removed.mutedAudioByKeepalive = false;
    if (_sessions.isEmpty) {
      _isBackgrounded = false;
      _androidNotifiedBackgrounded = false;
    }
    _syncObserver();
  }

  void handleAppLifecycleState(AppLifecycleState state) {
    if (_sessions.isEmpty) return;
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        _onEnterBackground();
        break;
      case AppLifecycleState.resumed:
        _onReturnForeground();
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  /// Caps any active background keepalive timers to at most [maxRemaining]
  /// (defaults to [kScreenLockedKeepaliveDuration] = 10s), never extending an
  /// already-shorter deadline.
  void notifyScreenLocked({
    Duration maxRemaining = kScreenLockedKeepaliveDuration,
  }) {
    if (!_isMobilePlatform || !_isBackgrounded) return;
    final capped = maxRemaining < Duration.zero ? Duration.zero : maxRemaining;
    final now = _now();
    var anyShortened = false;
    Duration? maxAndroidRemaining;

    for (final session in _sessions.values.toList(growable: false)) {
      if (session.detached || session.timedOutInBackground) continue;
      final deadline = session.timeoutDeadline;
      if (deadline == null) continue;
      final remaining = deadline.difference(now);
      if (remaining > capped) {
        anyShortened = true;
        if (capped <= Duration.zero) {
          _expireSession(session);
        } else {
          _scheduleSessionTimeout(session, capped);
          if (maxAndroidRemaining == null || capped > maxAndroidRemaining) {
            maxAndroidRemaining = capped;
          }
        }
      } else if (remaining > Duration.zero) {
        if (maxAndroidRemaining == null || remaining > maxAndroidRemaining) {
          maxAndroidRemaining = remaining;
        }
      }
    }

    if (anyShortened && maxAndroidRemaining != null) {
      _androidNotifiedBackgrounded = true;
      final timeout = maxAndroidRemaining;
      unawaited(_safeCall(
        () => _setAndroidBackgrounded(true, timeout: timeout),
      ));
    }
  }

  void _onEnterBackground() {
    if (!_isMobilePlatform) return;
    if (_isBackgrounded) return;

    final activeSessions = _sessions.values.toList(growable: false);
    if (activeSessions.isEmpty) return;

    Duration? maxAndroidTimeout;
    var anyEnabled = false;

    for (final session in activeSessions) {
      final duration = session.effectiveDuration(keepaliveDuration);
      if (duration == null) continue;
      anyEnabled = true;
      if (duration > Duration.zero &&
          (maxAndroidTimeout == null || duration > maxAndroidTimeout)) {
        maxAndroidTimeout = duration;
      }
    }

    if (!anyEnabled) return;
    _isBackgrounded = true;

    if (maxAndroidTimeout != null) {
      _androidNotifiedBackgrounded = true;
      final timeout = maxAndroidTimeout;
      unawaited(_safeCall(
        () => _setAndroidBackgrounded(true, timeout: timeout),
      ));
    }

    for (final session in activeSessions) {
      if (session.detached) continue;
      final duration = session.effectiveDuration(keepaliveDuration);
      if (duration == null) continue;
      session.lifecycleEpoch++;
      if (duration <= Duration.zero) {
        _pauseSessionMedia(session, checkAudio: false);
        _expireSession(session);
      } else {
        _pauseSessionMedia(session, checkAudio: true);
        _scheduleSessionTimeout(session, duration);
      }
    }
  }

  void _onReturnForeground() {
    if (!_isBackgrounded) return;
    _isBackgrounded = false;

    if (_androidNotifiedBackgrounded) {
      _androidNotifiedBackgrounded = false;
      final defaultTimeout =
          keepaliveDuration ?? kDefaultBackgroundKeepaliveDuration;
      unawaited(_safeCall(
        () => _setAndroidBackgrounded(false, timeout: defaultTimeout),
      ));
    }

    final activeSessions = _sessions.values.toList(growable: false);
    for (final session in activeSessions) {
      if (session.detached) continue;
      session.cancelTimer();
      session.lifecycleEpoch++;

      if (session.timedOutInBackground) {
        session.pausedDisplays = null;
        session.mutedAudioByKeepalive = false;
        continue;
      }

      final savedDisplays = session.pausedDisplays;
      session.pausedDisplays = null;
      if (savedDisplays != null && savedDisplays.isNotEmpty) {
        unawaited(
          _restoreSessionVideo(session, savedDisplays, session.lifecycleEpoch),
        );
      }

      if (session.mutedAudioByKeepalive) {
        session.mutedAudioByKeepalive = false;
        unawaited(_safeCall(session.toggleAudio));
      }
    }
  }

  void _pauseSessionMedia(
    _ManagedSession session, {
    required bool checkAudio,
  }) {
    if (session.detached || session.timedOutInBackground) return;
    final displays = _safeGetDisplays(session);
    if (displays.isEmpty) {
      return;
    }
    session.pausedDisplays = List<int>.unmodifiable(displays);
    unawaited(_safeCall(session.pauseVideo));

    if (!checkAudio) return;
    final epoch = session.lifecycleEpoch;
    unawaited(_muteAudioIfEnabled(session, epoch));
  }

  List<int> _safeGetDisplays(_ManagedSession session) {
    try {
      return session.getActiveDisplays();
    } catch (e) {
      debugPrint('MobilePowerKeepalive getActiveDisplays failed: $e');
      return const <int>[];
    }
  }

  Future<void> _muteAudioIfEnabled(_ManagedSession session, int epoch) async {
    final bool? audioDisabled;
    try {
      audioDisabled = await session.getAudioDisabled();
    } catch (e) {
      debugPrint('MobilePowerKeepalive getAudioDisabled failed: $e');
      return;
    }
    if (session.detached ||
        session.timedOutInBackground ||
        session.lifecycleEpoch != epoch ||
        !_isBackgrounded ||
        session.mutedAudioByKeepalive) {
      return;
    }
    if (audioDisabled == false) {
      session.mutedAudioByKeepalive = true;
      await _safeCall(session.toggleAudio);
    }
  }

  Future<void> _restoreSessionVideo(
    _ManagedSession session,
    List<int> savedDisplays,
    int epoch,
  ) async {
    await _safeCall(() => session.resumeVideo(savedDisplays));
    if (session.detached ||
        session.timedOutInBackground ||
        session.lifecycleEpoch != epoch) {
      return;
    }
    await _safeCall(session.refreshVideo);
  }

  void _scheduleSessionTimeout(_ManagedSession session, Duration duration) {
    session.cancelTimer();
    if (session.detached || session.timedOutInBackground) return;
    session.timeoutDeadline = _now().add(duration);
    session.backgroundTimer = Timer(duration, () {
      session.backgroundTimer = null;
      session.timeoutDeadline = null;
      _expireSession(session);
    });
  }

  void _expireSession(_ManagedSession session) {
    if (session.detached || session.timedOutInBackground) return;
    session.cancelTimer();
    session.timedOutInBackground = true;
    session.lifecycleEpoch++;
    unawaited(_safeCall(() => _endAndroidSession(session.token)));
    unawaited(_safeCall(session.onTimeoutDisconnect));
  }

  void _syncObserver() {
    if (!_bindLifecycleObserver) return;
    final needed = _sessions.isNotEmpty;
    if (needed == _observerAttached) return;
    _observerAttached = needed;
    if (needed) {
      WidgetsBinding.instance.addObserver(_observer);
    } else {
      WidgetsBinding.instance.removeObserver(_observer);
    }
  }

  Future<void> _safeCall(FutureOr<void> Function() action) async {
    try {
      final result = action();
      if (result is Future) {
        await result;
      }
    } catch (e) {
      debugPrint('MobilePowerKeepalive callback failed: $e');
    }
  }

  @visibleForTesting
  void resetForTest({
    Duration? keepaliveDuration = kDefaultBackgroundKeepaliveDuration,
  }) {
    for (final session in _sessions.values.toList(growable: false)) {
      session.detached = true;
      session.lifecycleEpoch++;
      session.cancelTimer();
    }
    _sessions.clear();
    _isBackgrounded = false;
    _androidNotifiedBackgrounded = false;
    this.keepaliveDuration = keepaliveDuration;
    _syncObserver();
  }
}

class MobilePowerKeepalive {
  MobilePowerKeepalive._();

  static final MobilePowerKeepaliveCoordinator instance =
      MobilePowerKeepaliveCoordinator();
}
