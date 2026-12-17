import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../common.dart' show SessionID;
import '../consts.dart';
import '../models/platform_model.dart' show bind;
import 'android_session_keepalive.dart';

/// Unified bounded background keepalive window for iOS and Android sessions.
const Duration kDefaultBackgroundKeepaliveDuration = Duration(seconds: 30);

/// Shorter bounded background keepalive cap when the device screen locks/turns off.
const Duration kScreenLockedKeepaliveDuration = Duration(seconds: 10);

typedef ActiveDisplaysGetter = List<int> Function();
typedef PauseVideoCallback = FutureOr<void> Function();
typedef ResumeVideoCallback = FutureOr<void> Function(List<int> displays);
typedef RefreshVideoCallback = FutureOr<void> Function(List<int> displays);
typedef AudioDisabledGetter = FutureOr<bool?> Function();
typedef ToggleAudioCallback = FutureOr<void> Function();
typedef BackgroundTimeoutCallback = FutureOr<void> Function();
typedef SetAndroidBackgroundedCallback = FutureOr<void> Function(
  bool backgrounded, {
  required Duration timeout,
});
typedef EndAndroidSessionCallback = FutureOr<void> Function(String token,
    [String? successorToken]);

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
    return const <int>[];
  }
  if (currentDisplay >= 0 && currentDisplay < displayCount) {
    return <int>[currentDisplay];
  }
  return const <int>[];
}

/// LoginConfigHandler::initialize uses the first server component and strips
/// the relay suffix from the ID portion before loading PeerConfig.
String canonicalKeepalivePeerConfigId(String rawId) {
  final parts = rawId.split('@');
  var id = parts.first;
  if (id.endsWith('/r') || id.endsWith(r'\r')) {
    id = id.substring(0, id.length - 2);
  }
  return parts.length == 1 ? id : '$id@${parts[1].split('?').first}';
}

List<int> resolveMobileRestoreDisplays({
  required bool isPeerInfoSet,
  required int currentDisplay,
  required int displayCount,
  required List<int> savedDisplays,
}) {
  if (!isPeerInfoSet || displayCount == 0) return const [];
  final selected = resolveActiveMobileDisplays(
      isPeerInfoSet: true,
      waitingForFirstImage: false,
      currentDisplay: currentDisplay,
      displayCount: displayCount);
  if (selected.isNotEmpty) return selected;
  final valid = savedDisplays.where((d) => d >= 0 && d < displayCount).toList();
  return valid.isEmpty ? [0] : valid;
}

/// Converts display indices to the [Int32List] payload required by
/// `bind.sessionSwitchDisplay`.
Int32List encodeMobileDisplayList(List<int> displays) =>
    displays.isEmpty ? Int32List(0) : Int32List.fromList(displays);

/// The marker survives process death. Recovery runs synchronously before the
/// native session opens and caches the peer's audio preference.
class KeepalivePeerAudio {
  KeepalivePeerAudio({
    required String peerId,
    required this.hasPendingKeepaliveMuteMarker,
    required this.markKeepaliveMute,
    required this.clearKeepaliveMute,
    required this.restoreClosedPeerAudio,
    required this.restoreLivePeerAudio,
    required this.isLivePeer,
  }) : peerId = canonicalKeepalivePeerConfigId(peerId);

  factory KeepalivePeerAudio.forSession(String rawId, SessionID sessionId,
      {required String Function() currentPeerId}) {
    final id = canonicalKeepalivePeerConfigId(rawId);
    const marker = 'mobile-keepalive-temp-muted';
    bool isLivePeer() =>
        id.isNotEmpty &&
        canonicalKeepalivePeerConfigId(currentPeerId()) == id &&
        bind.sessionGetConnSessionId(sessionId: sessionId).isNotEmpty;
    return KeepalivePeerAudio(
      peerId: rawId,
      isLivePeer: isLivePeer,
      hasPendingKeepaliveMuteMarker: () {
        if (id.isEmpty) return false;
        final stored = bind.mainGetPeerFlutterOptionSync(id: id, k: marker);
        return stored == id || stored == '1';
      },
      markKeepaliveMute: () async {
        if (isLivePeer()) {
          await bind.sessionSetFlutterOption(
              sessionId: sessionId, k: marker, v: id);
        }
      },
      clearKeepaliveMute: () async {
        if (isLivePeer()) {
          await bind.sessionSetFlutterOption(
              sessionId: sessionId, k: marker, v: 'clear:$id');
        }
      },
      restoreLivePeerAudio: () async {
        if (bind.sessionGetToggleOptionSync(
            sessionId: sessionId, arg: 'disable-audio')) {
          await bind.sessionToggleOption(
              sessionId: sessionId, value: 'disable-audio');
        }
      },
      restoreClosedPeerAudio: () {
        bind.mainSetPeerOptionSync(id: id, key: 'disable-audio', value: '');
        bind.mainSetPeerFlutterOptionSync(id: id, k: marker, v: '');
      },
    );
  }

  final String peerId;
  final bool Function() isLivePeer;
  final bool Function() hasPendingKeepaliveMuteMarker;
  final FutureOr<void> Function() markKeepaliveMute;
  final FutureOr<void> Function() clearKeepaliveMute;
  final FutureOr<void> Function() restoreLivePeerAudio;
  final VoidCallback restoreClosedPeerAudio;

  void recoverIfClosed() {
    if (!isLivePeer() && hasPendingKeepaliveMuteMarker()) {
      restoreClosedPeerAudio();
    }
  }

  Future<void> restore({bool unmute = true}) async {
    if (!hasPendingKeepaliveMuteMarker()) return;
    try {
      if (isLivePeer()) {
        if (unmute) await restoreLivePeerAudio();
        if (isLivePeer()) await clearKeepaliveMute();
      }
    } finally {
      // The native watchdog can close the session during either live write.
      recoverIfClosed();
    }
  }
}

bool _canMute() => true;

// A replacement page inherits both the preference and any native write in flight.
class _KeepaliveAudio {
  bool muted = false;
  Future<void>? pending;

  Future<void> setMuted(
      bool value, bool Function() allowed, ToggleAudioCallback toggle,
      {KeepalivePeerAudio? markBeforeMute}) async {
    while (pending != null) {
      await pending;
    }
    if (muted == value || !allowed()) return;
    Future<void> writePreference() async {
      if (markBeforeMute != null) {
        await markBeforeMute.markKeepaliveMute();
        if (!allowed() ||
            !markBeforeMute.isLivePeer() ||
            !markBeforeMute.hasPendingKeepaliveMuteMarker()) {
          await markBeforeMute.restore(unmute: false);
          return;
        }
      }
      try {
        await toggle();
        muted = value;
      } catch (_) {
        await markBeforeMute?.restore();
        rethrow;
      }
    }

    final write = writePreference().catchError((Object error) {
      debugPrint('MobilePowerKeepalive toggleAudio failed: $error');
    });
    pending = write;
    try {
      await write;
    } finally {
      pending = null;
    }
  }
}

const Duration _kInheritKeepaliveDuration = Duration(microseconds: -1);

class _ManagedSession {
  _ManagedSession({
    required this.token,
    required this.sessionId,
    required this.getActiveDisplays,
    required this.getRestoreDisplays,
    required this.pauseVideo,
    required this.resumeVideo,
    required this.refreshVideo,
    required this.getAudioDisabled,
    required this.toggleAudio,
    required this.canMuteAudio,
    required this.peerAudio,
    required this.onTimeoutDisconnect,
    this.hasKeepaliveDurationOverride = false,
    this.keepaliveDurationOverride,
  });

  final String token;
  final String sessionId;
  final ActiveDisplaysGetter getActiveDisplays;
  final List<int> Function(List<int>)? getRestoreDisplays;
  final PauseVideoCallback pauseVideo;
  final ResumeVideoCallback resumeVideo;
  final RefreshVideoCallback refreshVideo;
  final AudioDisabledGetter getAudioDisabled;
  final ToggleAudioCallback toggleAudio;
  final bool Function() canMuteAudio;
  final KeepalivePeerAudio? peerAudio;
  final retiredTokens = <String>{};

  Future<void> restoreAudio({bool closed = false}) async {
    final peer = peerAudio;
    if (peer != null) {
      await peer.restore();
    } else if (!closed) {
      await toggleAudio();
    }
  }

  final BackgroundTimeoutCallback onTimeoutDisconnect;
  bool hasKeepaliveDurationOverride;
  Duration? keepaliveDurationOverride;

  List<int>? pausedDisplays;
  _KeepaliveAudio audio = _KeepaliveAudio();
  bool timedOutInBackground = false;
  bool detached = false;
  Future<void>? detachRestore;
  int lifecycleEpoch = 0;
  Timer? backgroundTimer;
  DateTime? timeoutDeadline;

  Duration? effectiveDuration(Duration? defaultDuration) {
    final duration = hasKeepaliveDurationOverride
        ? keepaliveDurationOverride
        : defaultDuration;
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
    Future<Set<String>> Function()? reconcileExpiredNativeTokens,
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
        _reconcileExpiredNativeTokens = reconcileExpiredNativeTokens ??
            AndroidSessionKeepalive.consumeExpiredSessions,
        _now = now ?? DateTime.now,
        _bindLifecycleObserver = bindLifecycleObserver {
    _observer = _LifecycleObserver(this);
  }

  final SetAndroidBackgroundedCallback _setAndroidBackgrounded;
  final EndAndroidSessionCallback _endAndroidSession;
  final Future<Set<String>> Function() _reconcileExpiredNativeTokens;
  final DateTime Function() _now;
  final bool _bindLifecycleObserver;

  late final _LifecycleObserver _observer;
  final Map<String, _ManagedSession> _sessions = <String, _ManagedSession>{};

  final Map<String, String> _ownerBySessionId = {};
  Future<Set<String>>? _foregroundCheck;

  Duration? keepaliveDuration;
  bool _observerAttached = false;
  bool _isBackgrounded = false;
  bool _androidNotifiedBackgrounded = false;

  bool get isEnabled => keepaliveDuration != null;
  bool get isBackgrounded => _isBackgrounded;
  bool get hasAttachedSessions => _sessions.isNotEmpty;
  bool get isObserverAttached => _observerAttached;

  bool isCurrentOwner(String token) {
    final session = _sessions[token];
    return session != null &&
        !session.detached &&
        _ownerBySessionId[session.sessionId] == token;
  }

  bool isSessionActiveForAudio(String token) =>
      isCurrentOwner(token) && !didTimeoutInBackground(token);

  Future<void>? pendingDetachRestore(String sessionId) =>
      _sessions[_ownerBySessionId[sessionId]]?.detachRestore;

  bool hasLiveOwner(String sessionId) =>
      _sessions[_ownerBySessionId[sessionId]]?.detached == false;

  bool isVideoPaused(String token) => _sessions[token]?.pausedDisplays != null;

  bool isAudioMutedByKeepalive(String token) =>
      _sessions[token]?.audio.muted == true;

  bool didTimeoutInBackground(String token) =>
      _sessions[token]?.timedOutInBackground == true;

  /// Updates the active keepalive timeout window for [token] at runtime (e.g.
  /// when the user switches between 30s / 3m / continuous in the Action Drawer).
  /// Passing `null` explicitly disables the background timeout (continuous).
  void updateSessionKeepaliveDuration(String token, Duration? duration) {
    final session = _sessions[token];
    if (session == null || session.detached) return;
    session.hasKeepaliveDurationOverride = true;
    session.keepaliveDurationOverride = duration;
    if (_isBackgrounded && !session.timedOutInBackground) {
      final effective = session.effectiveDuration(keepaliveDuration);
      if (effective == null) {
        session.cancelTimer();
        _androidNotifiedBackgrounded = false;
        unawaited(_safeCall(() => _setAndroidBackgrounded(false,
            timeout:
                keepaliveDuration ?? kDefaultBackgroundKeepaliveDuration)));
      } else if (effective <= Duration.zero) {
        _expireSession(session);
      } else {
        _scheduleSessionTimeout(session, effective);
        _androidNotifiedBackgrounded = true;
        unawaited(_safeCall(
          () => _setAndroidBackgrounded(true, timeout: effective),
        ));
      }
    }
  }

  bool get _isMobilePlatform =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  void attachSession({
    required String token,
    required String sessionId,
    required ActiveDisplaysGetter getActiveDisplays,
    List<int> Function(List<int>)? getRestoreDisplays,
    required PauseVideoCallback pauseVideo,
    required ResumeVideoCallback resumeVideo,
    required RefreshVideoCallback refreshVideo,
    required AudioDisabledGetter getAudioDisabled,
    required ToggleAudioCallback toggleAudio,
    required BackgroundTimeoutCallback onTimeoutDisconnect,
    Duration? keepaliveDuration = _kInheritKeepaliveDuration,
    KeepalivePeerAudio? peerAudio,
    bool Function() canMuteAudio = _canMute,
  }) {
    final previous = _sessions[_ownerBySessionId[sessionId]];
    final hasOverride = keepaliveDuration != _kInheritKeepaliveDuration;
    final session = _ManagedSession(
      token: token,
      sessionId: sessionId,
      getActiveDisplays: getActiveDisplays,
      getRestoreDisplays: getRestoreDisplays,
      pauseVideo: pauseVideo,
      resumeVideo: resumeVideo,
      refreshVideo: refreshVideo,
      getAudioDisabled: getAudioDisabled,
      toggleAudio: toggleAudio,
      canMuteAudio: canMuteAudio,
      peerAudio: peerAudio,
      onTimeoutDisconnect: onTimeoutDisconnect,
      hasKeepaliveDurationOverride: hasOverride,
      keepaliveDurationOverride: hasOverride ? keepaliveDuration : null,
    );
    final samePeer =
        previous != null && previous.peerAudio?.peerId == peerAudio?.peerId;
    final deadline = samePeer ? previous.timeoutDeadline : null;
    final expiring =
        samePeer && !previous.detached && previous.timedOutInBackground;
    peerAudio?.recoverIfClosed();
    if (previous != null) {
      previous.detached = true;
      previous.cancelTimer();
      if (samePeer) {
        session.retiredTokens.addAll(previous.retiredTokens);
        if (previous.token != token) session.retiredTokens.add(previous.token);
        session.audio = previous.audio;
        session.pausedDisplays = previous.pausedDisplays;
      } else {
        unawaited(previous.audio.setMuted(
            false, () => true, () => previous.restoreAudio(closed: true)));
      }
      _sessions.remove(previous.token);
      if (previous.token != token) {
        // Android may have observed SCREEN_OFF while Dart was suspended. Let
        // the service transfer its absolute deadline only for the same peer.
        unawaited(_safeCall(
            () => _endAndroidSession(previous.token, samePeer ? token : null)));
      }
    }
    _sessions[token] = session;
    _ownerBySessionId[sessionId] = token;
    _syncObserver();
    if (expiring) {
      unawaited(_expireSession(session));
      return;
    }
    if (_isBackgrounded) {
      final duration = deadline?.difference(_now()) ??
          session.effectiveDuration(this.keepaliveDuration);
      if (duration != null) {
        if (previous != null && !samePeer && duration > Duration.zero) {
          _androidNotifiedBackgrounded = true;
          unawaited(_safeCall(
              () => _setAndroidBackgrounded(true, timeout: duration)));
        }
        _backgroundSession(session, duration);
      }
    } else if (_bindLifecycleObserver) {
      final state = WidgetsBinding.instance.lifecycleState;
      if (state == AppLifecycleState.hidden ||
          state == AppLifecycleState.paused) {
        _onEnterBackground();
      }
    }
    if (previous != null && !_isBackgrounded && _foregroundCheck == null) {
      _restoreForegroundMedia(session);
    }
  }

  Future<void>? detachSession(String token, {bool closed = false}) {
    final session = _sessions[token];
    if (session == null || !isCurrentOwner(token)) return null;
    session.detached = true;
    session.lifecycleEpoch++;
    session.cancelTimer();
    if (session.audio.muted || session.audio.pending != null) {
      return session.detachRestore = session.audio
          .setMuted(false, () => identical(_sessions[token], session),
              () => session.restoreAudio(closed: closed))
          .whenComplete(() => _removeDetached(session));
    }
    _removeDetached(session);
    return null;
  }

  void _removeDetached(_ManagedSession session) {
    final token = session.token;
    if (!identical(_sessions[token], session)) return;
    _sessions.remove(token);
    _ownerBySessionId.remove(session.sessionId);
    if (_sessions.isEmpty) {
      _foregroundCheck = null;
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
        unawaited(_onForegroundResumed());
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
    _foregroundCheck = null;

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
      _backgroundSession(session, duration);
    }
  }

  void _backgroundSession(_ManagedSession session, Duration duration) {
    session.lifecycleEpoch++;
    if (duration <= Duration.zero) {
      _pauseSessionMedia(session, checkAudio: false);
      _expireSession(session);
      return;
    }
    _scheduleSessionTimeout(session, duration);
    notifySessionReady(session.token);
  }

  Future<void> _onForegroundResumed() async {
    // Android can deliver SCREEN_OFF to the service while Dart is suspended
    // before its first background lifecycle notification.
    final nativeOnly = !_isBackgrounded;
    if (nativeOnly && _foregroundCheck != null) return;
    if (nativeOnly &&
        (kIsWeb ||
            defaultTargetPlatform != TargetPlatform.android ||
            !_sessions.values
                .any((s) => s.effectiveDuration(keepaliveDuration) != null))) {
      return;
    }
    _isBackgrounded = false;
    for (final session in _sessions.values.toList()) {
      final deadline = session.timeoutDeadline;
      if (deadline != null && !_now().isBefore(deadline)) {
        _expireSession(session);
      } else {
        session.cancelTimer();
        session.lifecycleEpoch++;
      }
    }

    final returningTokens = {
      for (final session in _sessions.values) ...[
        session.token,
        ...session.retiredTokens
      ],
    };
    if (_androidNotifiedBackgrounded || nativeOnly) {
      _androidNotifiedBackgrounded = false;
      // The channel is FIFO. Enqueue cancellation and consumption in one turn
      // before a start-denied reply can retry the same token.
      unawaited(_safeCall(() => _setAndroidBackgrounded(false,
          timeout: keepaliveDuration ?? kDefaultBackgroundKeepaliveDuration)));
    }
    final check = _foregroundCheck = Future.sync(_reconcileExpiredNativeTokens);
    Set<String> expired;
    try {
      expired = await check;
    } catch (e) {
      debugPrint('MobilePowerKeepalive native expiry check failed: $e');
      expired = returningTokens;
    }
    final stillForeground = identical(_foregroundCheck, check);
    if (stillForeground) _foregroundCheck = null;
    for (final session in _sessions.values.toList()) {
      final nativeExpired = expired.contains(session.token) ||
          session.retiredTokens.any(expired.contains);
      if (stillForeground) session.retiredTokens.clear();
      if (nativeExpired) {
        _expireSession(session);
        continue;
      }
      if (stillForeground &&
          !session.detached &&
          !session.timedOutInBackground) {
        _restoreForegroundMedia(session);
      }
    }
  }

  void _restoreForegroundMedia(_ManagedSession session) {
    _resumePausedVideo(session);
    unawaited(session.audio.setMuted(
        false,
        () => isCurrentOwner(session.token) && !_isBackgrounded,
        session.restoreAudio));
  }

  void _resumePausedVideo(_ManagedSession session) {
    final saved = session.pausedDisplays;
    if (saved == null ||
        session.detached ||
        session.timedOutInBackground ||
        _isBackgrounded ||
        _foregroundCheck != null) return;
    final current =
        session.getRestoreDisplays?.call(saved) ?? _safeGetDisplays(session);
    if (current.isEmpty) return;
    session.pausedDisplays = null;
    unawaited(_restoreSessionVideo(
        session, List<int>.unmodifiable(current), session.lifecycleEpoch));
  }

  void notifySessionReady(String token) {
    final session = _sessions[token];
    if (session == null || session.detached || session.timedOutInBackground) {
      return;
    }
    if (!_isBackgrounded) {
      _resumePausedVideo(session);
      return;
    }
    if (session.timeoutDeadline == null) return;
    if (!_now().isBefore(session.timeoutDeadline!)) {
      _expireSession(session);
      return;
    }
    _pauseSessionMedia(session, checkAudio: true);
  }

  bool notifyDisplayChanged(String token, List<int> displays) {
    final session = _sessions[token];
    if (session == null || session.detached || session.pausedDisplays == null) {
      return false;
    }
    if (!session.timedOutInBackground) {
      if (displays.isNotEmpty) {
        session.pausedDisplays = List<int>.unmodifiable(displays);
      }
      if (_isBackgrounded) {
        unawaited(_safeCall(session.pauseVideo));
      } else {
        // The display event handler updates pi.currentDisplay before returning.
        scheduleMicrotask(() => _resumePausedVideo(session));
      }
    }
    return true;
  }

  void _pauseSessionMedia(
    _ManagedSession session, {
    required bool checkAudio,
  }) {
    if (session.detached || session.timedOutInBackground) return;
    if (session.pausedDisplays == null) {
      final displays = _safeGetDisplays(session);
      if (displays.isNotEmpty) {
        session.pausedDisplays = List<int>.unmodifiable(displays);
        unawaited(_safeCall(session.pauseVideo));
      }
    }
    if (checkAudio && session.canMuteAudio()) {
      unawaited(_muteAudioIfEnabled(session, session.lifecycleEpoch));
    }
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
    if (session.audio.pending != null) await session.audio.pending;
    if (session.audio.muted ||
        session.detached ||
        session.timedOutInBackground ||
        session.lifecycleEpoch != epoch ||
        !_isBackgrounded) return;
    final bool? audioDisabled;
    try {
      audioDisabled = await session.getAudioDisabled();
    } catch (e) {
      debugPrint('MobilePowerKeepalive getAudioDisabled failed: $e');
      return;
    }
    if (audioDisabled == false) {
      await session.audio.setMuted(
          true,
          () =>
              !session.detached &&
              !session.timedOutInBackground &&
              session.lifecycleEpoch == epoch &&
              _isBackgrounded &&
              session.canMuteAudio(),
          session.toggleAudio,
          markBeforeMute: session.peerAudio);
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
    await _safeCall(() => session.refreshVideo(savedDisplays));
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

  Future<void> _expireSession(_ManagedSession session) async {
    if (session.detached || session.timedOutInBackground) return;
    session.cancelTimer();
    session.timedOutInBackground = true;
    session.lifecycleEpoch++;
    unawaited(_safeCall(() => _endAndroidSession(session.token)));
    await session.audio.setMuted(
        false, () => isCurrentOwner(session.token), session.restoreAudio);
    if (isCurrentOwner(session.token)) {
      await _safeCall(session.onTimeoutDisconnect);
    }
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
    _ownerBySessionId.clear();
    _foregroundCheck = null;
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
