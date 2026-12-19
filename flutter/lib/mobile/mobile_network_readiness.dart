import 'dart:async';
import 'dart:io' show InternetAddress;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Immutable snapshot of OS network path readiness reported by native
/// `NWPathMonitor` (iOS) or `ConnectivityManager` (Android).
@immutable
class NetworkPathSnapshot {
  const NetworkPathSnapshot({
    required this.satisfied,
    this.localReachable = true,
    this.monitorId = 0,
    required this.interfaceType,
    required this.epoch,
  });

  /// Safe non-blocking default used on unsupported platforms, before native
  /// initialization completes, or when the platform channel is unavailable.
  static const NetworkPathSnapshot initial = NetworkPathSnapshot(
    satisfied: true,
    interfaceType: 'unknown',
    epoch: 0,
  );

  final bool satisfied;
  final bool localReachable;
  final int monitorId;
  final String interfaceType;
  final int epoch;

  static NetworkPathSnapshot? fromPlatformMap(Object? raw) {
    if (raw is! Map) return null;
    final satisfied = raw['satisfied'];
    if (satisfied is! bool) return null;
    final rawInterface = raw['interface'];
    final rawEpoch = raw['epoch'];
    final monitorId = raw['monitorId'];
    final parsedEpoch = rawEpoch is int
        ? rawEpoch
        : (rawEpoch is num ? rawEpoch.toInt() : 0);
    return NetworkPathSnapshot(
      satisfied: satisfied,
      localReachable: raw['localReachable'] != false,
      monitorId: monitorId is int ? monitorId : 0,
      interfaceType:
          rawInterface is String && rawInterface.isNotEmpty ? rawInterface : 'unknown',
      epoch: parsedEpoch,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is NetworkPathSnapshot &&
      other.satisfied == satisfied &&
      other.localReachable == localReachable &&
      other.monitorId == monitorId &&
      other.interfaceType == interfaceType &&
      other.epoch == epoch;

  @override
  int get hashCode =>
      Object.hash(satisfied, localReachable, monitorId, interfaceType, epoch);

  @override
  String toString() =>
      'NetworkPathSnapshot(satisfied: $satisfied, interfaceType: $interfaceType, epoch: $epoch)';
}

/// `session_get_common` key queried before proactive mobile network handover
/// to guarantee non-auto-login (click-to-accept / 2FA) sessions fail closed.
const String kSessionCommonKeyCanSilentHandoverReconnect =
    'can_silent_handover_reconnect';

/// Returns true when an OS network path transition indicates that existing
/// TCP/Relay/KCP sockets were severed and an active mobile remote session
/// should trigger a silent reconnect immediately instead of waiting for silence
/// detection (e.g. Wi-Fi <-> 5G interface switch or offline -> online recovery).
///
/// Same-interface `satisfied: false -> true` bounces while [previous.localReachable]
/// remained true (e.g. Android `NET_CAPABILITY_VALIDATED` captive-portal flapping
/// on Chinese/corporate Wi-Fi, or isolated LAN Wi-Fi) intentionally return false
/// so live sockets are never torn down unnecessarily.
bool shouldTriggerImmediateNetworkHandover({
  required NetworkPathSnapshot previous,
  required NetworkPathSnapshot current,
}) {
  if (!current.satisfied) return false;
  if (!previous.satisfied) {
    if (previous.localReachable &&
        previous.interfaceType != 'unknown' &&
        previous.interfaceType == current.interfaceType) {
      return false;
    }
    return true;
  }
  if (previous.interfaceType == 'unknown' ||
      current.interfaceType == 'unknown') {
    return false;
  }
  return previous.interfaceType != current.interfaceType;
}

/// Bridges native iOS/Android network path readiness to Dart.
class MobileNetworkReadiness {
  MobileNetworkReadiness._({MethodChannel? channel})
      : _channel = channel ?? defaultChannel;

  @visibleForTesting
  factory MobileNetworkReadiness.forTest({MethodChannel? channel}) =>
      MobileNetworkReadiness._(channel: channel);

  static const MethodChannel defaultChannel =
      MethodChannel('com.orbilume.lumedesk/network_readiness');

  static final MobileNetworkReadiness instance = MobileNetworkReadiness._();

  final MethodChannel _channel;
  final ValueNotifier<NetworkPathSnapshot> _snapshot =
      ValueNotifier<NetworkPathSnapshot>(NetworkPathSnapshot.initial);

  bool _handlerRegistered = false;
  Future<void>? _initFuture;

  static bool get isSupportedPlatform =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);

  ValueListenable<NetworkPathSnapshot> get snapshot => _snapshot;

  bool get isSatisfied => _snapshot.value.satisfied;

  String get interfaceType => _snapshot.value.interfaceType;

  int get networkEpoch => _snapshot.value.epoch;

  void addListener(VoidCallback listener) => _snapshot.addListener(listener);

  void removeListener(VoidCallback listener) => _snapshot.removeListener(listener);

  Future<void> ensureInitialized() {
    if (!isSupportedPlatform) return Future<void>.value();
    if (!_handlerRegistered) {
      _handlerRegistered = true;
      _channel.setMethodCallHandler(_handleMethodCall);
    }
    // A new page may attach to a different native monitor on the same engine.
    return _initFuture ??= _fetchInitialSnapshot().whenComplete(() {
      _initFuture = null;
    });
  }

  Future<void> _fetchInitialSnapshot() async {
    try {
      final raw = await _channel.invokeMethod<dynamic>('getSnapshot');
      final parsed = NetworkPathSnapshot.fromPlatformMap(raw);
      if (parsed != null) {
        _applyPlatformSnapshot(parsed);
      }
    } on MissingPluginException {
      // Older runners or tests without the native plugin remain non-blocking.
    } on PlatformException catch (error) {
      debugPrint('Network readiness getSnapshot failed: ${error.code}');
    }
  }

  Future<dynamic> _handleMethodCall(MethodCall call) async {
    if (call.method == 'onPathChanged') {
      final parsed = NetworkPathSnapshot.fromPlatformMap(call.arguments);
      if (parsed != null) {
        _applyPlatformSnapshot(parsed);
      }
    }
  }

  void _applyPlatformSnapshot(NetworkPathSnapshot next) {
    final current = _snapshot.value;
    // Ignore stale snapshots that resolve behind a newer onPathChanged event.
    if (next.monitorId < current.monitorId ||
        (next.monitorId == current.monitorId && next.epoch < current.epoch)) {
      return;
    }
    if (next == current) return;
    _snapshot.value = next;
  }

  @visibleForTesting
  void debugSetSnapshot(NetworkPathSnapshot next) {
    _snapshot.value = next;
  }

  @visibleForTesting
  void resetForTest() {
    if (_handlerRegistered) {
      _channel.setMethodCallHandler(null);
      _handlerRegistered = false;
    }
    _initFuture = null;
    _snapshot.value = NetworkPathSnapshot.initial;
  }
}

final RegExp _nonRetryableResumeErrorPattern = RegExp(
  r'auth|unauthorized|forbidden|password|passcode|login|credential|'
  r'2fa|(?:two|2)[ -]?factor|verification|permission|denied|reject|'
  r'not allowed|approval|wait-remote-accept|refused by the peer|'
  r'\boffline\b|not[ _-]?found|does not exist|peer[ _-]?not[ _-]?exist|'
  r'\bid[ _-]?(?:does[ _-])?not[ _-]?exist\b|'
  r'closed manually by (?:the peer|web console)|'
  r'kapi-taken-over|kapi-owner-takeover-confirm|kapi-occupied-by-other|'
  r'__kapi_taken_over__:|__kapi_occupied_owner_confirm__:|__kapi_occupied_by_other__:|'
  r'on-uac|on-foreground-elevated|wait-uac|elevation-error',
  caseSensitive: false,
);

/// Returns `true` for interactive prompts, auth/access denials, offline peers,
/// or missing peer IDs that must exit silent resume immediately with zero
/// retries.
bool isNonRetryableResumeError({
  required String? type,
  required String? title,
  required String? text,
}) {
  final combined = '${type ?? ''} ${title ?? ''} ${text ?? ''}';
  return _nonRetryableResumeErrorPattern.hasMatch(combined);
}

// Keep the domain:port syntax in sync with hbb_common::is_domain_port_str.
final _directDomainPort = RegExp(
  r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z-]{0,61}[a-z]:[0-9]{1,5}$',
);

/// RustDesk IDs (including IDs qualified with a rendezvous server) use the
/// internet path. Direct TCP endpoints and local names can use isolated Wi-Fi.
bool isDirectIpOrLanPeer(String peerId) {
  final target = peerId.trim().toLowerCase();
  if (target.contains('@') || target.isEmpty) return false;
  if (_directDomainPort.hasMatch(target)) return true;
  // Bare IPv6 literals have no URI brackets.
  if (target.contains(':') && InternetAddress.tryParse(target) != null) {
    return true;
  }
  final uri = Uri.tryParse('//$target');
  if (uri == null ||
      uri.host.isEmpty ||
      uri.path.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    return false;
  }
  final host = uri.host.replaceFirst(RegExp(r'\.$'), '');
  return host == 'localhost' ||
      host.endsWith('.local') ||
      host.endsWith('.lan') ||
      host.endsWith('.home.arpa') ||
      (host.contains('.') || host.contains(':')) &&
          InternetAddress.tryParse(host) != null;
}

/// Coordinates network-readiness gating and bounded multi-step backoff retries
/// (`200ms -> 500ms -> 1000ms`) inside the 4-second silent resume grace window.
class SilentResumeRetryPolicy {
  SilentResumeRetryPolicy({MobileNetworkReadiness? readiness})
      : _readiness = readiness ?? MobileNetworkReadiness.instance;

  static const List<Duration> retryDelays = [
    Duration(milliseconds: 200),
    Duration(milliseconds: 500),
    Duration(milliseconds: 1000),
  ];

  static const Duration escalationWindow = Duration(seconds: 4);

  final MobileNetworkReadiness _readiness;

  int _attemptCount = 0;
  bool _hasDispatchedAttempt = false;
  bool _initialDispatchPending = false;
  bool _requireInternetValidation = true;
  bool _deferredUntilForeground = false;
  Timer? _retryTimer;
  VoidCallback? _pendingAction;
  NetworkPathSnapshot? _armedPath;

  bool get hasDispatchedAttempt => _hasDispatchedAttempt;

  int get attemptCount => _attemptCount;

  int get maxRetries => retryDelays.length;

  bool get hasRetriesRemaining => _attemptCount < maxRetries;

  bool get hasPendingAttempt => _pendingAction != null;

  bool get waitingForNetwork =>
      hasPendingAttempt && _retryTimer == null && !_deferredUntilForeground;

  bool get _pathReady {
    final path = _readiness.snapshot.value;
    return path.satisfied ||
        (!_requireInternetValidation && path.localReachable);
  }

  void beginInitialAttempt(VoidCallback onReconnect,
      {bool requireInternetValidation = true}) {
    reset();
    _requireInternetValidation = requireInternetValidation;
    _initialDispatchPending = true;
    _pendingAction = onReconnect;
    _dispatchWhenReady();
  }

  bool scheduleRetry(VoidCallback onReconnect, {bool allowInBackground = true}) {
    if (hasPendingAttempt) return true;
    if (!hasRetriesRemaining) return false;
    _pendingAction = onReconnect;
    if (!allowInBackground) {
      _deferredUntilForeground = true;
    } else {
      _listenForPathChange();
      if (_pathReady) {
        _retryTimer = Timer(retryDelays[_attemptCount], _firePendingAction);
      }
    }
    return true;
  }

  void deferRetriesWhileBackgrounded() {
    if (!hasPendingAttempt || _initialDispatchPending) return;
    _stopBackoff();
    _deferredUntilForeground = true;
  }

  void resumeDeferredRetry() {
    if (!_deferredUntilForeground) return;
    _deferredUntilForeground = false;
    _dispatchWhenReady();
  }

  void _dispatchWhenReady() {
    if (_pathReady) {
      _firePendingAction();
    } else {
      _listenForPathChange();
    }
  }

  void _listenForPathChange() {
    _armedPath = _readiness.snapshot.value;
    _readiness.addListener(_onReadinessChanged);
  }

  void _stopBackoff() {
    _retryTimer?.cancel();
    _retryTimer = null;
    if (_armedPath != null) {
      _readiness.removeListener(_onReadinessChanged);
      _armedPath = null;
    }
  }

  void disarmPendingAttempt() {
    _stopBackoff();
    _initialDispatchPending = false;
    _deferredUntilForeground = false;
    _pendingAction = null;
  }

  void reset() {
    disarmPendingAttempt();
    _attemptCount = 0;
    _hasDispatchedAttempt = false;
  }

  void _onReadinessChanged() {
    if (!_pathReady) {
      _retryTimer?.cancel();
      _retryTimer = null;
      return;
    }
    final path = _readiness.snapshot.value;
    if (waitingForNetwork ||
        path.epoch != _armedPath?.epoch ||
        path.monitorId != _armedPath?.monitorId) {
      _firePendingAction();
    }
  }

  void _firePendingAction() {
    final action = _pendingAction;
    if (action == null) return;
    if (!_initialDispatchPending) _attemptCount++;
    disarmPendingAttempt();
    _hasDispatchedAttempt = true;
    action();
  }
}
