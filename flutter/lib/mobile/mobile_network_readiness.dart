import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Immutable snapshot of OS network path readiness reported by native
/// `NWPathMonitor` (iOS) or `ConnectivityManager` (Android).
@immutable
class NetworkPathSnapshot {
  const NetworkPathSnapshot({
    required this.satisfied,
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
  final String interfaceType;
  final int epoch;

  static NetworkPathSnapshot? fromPlatformMap(Object? raw) {
    if (raw is! Map) return null;
    final satisfied = raw['satisfied'];
    if (satisfied is! bool) return null;
    final rawInterface = raw['interface'];
    final rawEpoch = raw['epoch'];
    final parsedEpoch = rawEpoch is int
        ? rawEpoch
        : (rawEpoch is num ? rawEpoch.toInt() : 0);
    return NetworkPathSnapshot(
      satisfied: satisfied,
      interfaceType:
          rawInterface is String && rawInterface.isNotEmpty ? rawInterface : 'unknown',
      epoch: parsedEpoch,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is NetworkPathSnapshot &&
      other.satisfied == satisfied &&
      other.interfaceType == interfaceType &&
      other.epoch == epoch;

  @override
  int get hashCode => Object.hash(satisfied, interfaceType, epoch);

  @override
  String toString() =>
      'NetworkPathSnapshot(satisfied: $satisfied, interfaceType: $interfaceType, epoch: $epoch)';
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
    return _initFuture ??= _fetchInitialSnapshot();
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
    if (next.epoch < current.epoch) return;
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
  bool _initialDispatchPending = false;
  bool _waitingForNetwork = false;
  int? _armedEpoch;
  Timer? _retryTimer;
  VoidCallback? _pendingAction;
  bool _listeningToReadiness = false;

  int get attemptCount => _attemptCount;

  int get maxRetries => retryDelays.length;

  bool get hasRetriesRemaining => _attemptCount < retryDelays.length;

  bool get waitingForNetwork => _waitingForNetwork;

  bool get hasPendingAttempt => _waitingForNetwork || _retryTimer != null;

  /// Dispatches the initial silent reconnect immediately when the network path
  /// is satisfied, or holds it until the OS reports a satisfied path.
  void beginInitialAttempt(VoidCallback onReconnect) {
    reset();
    if (_readiness.isSatisfied) {
      onReconnect();
      return;
    }
    _initialDispatchPending = true;
    _waitingForNetwork = true;
    _pendingAction = onReconnect;
    _armedEpoch = _readiness.networkEpoch;
    _attachReadinessListener();
  }

  /// Schedules the next silent retry with bounded backoff (`200ms`, `500ms`,
  /// `1000ms`), gated by OS network readiness and accelerated immediately if
  /// the network transitions to a new satisfied epoch during backoff.
  ///
  /// Returns `false` once the retry budget is exhausted.
  bool scheduleRetry(VoidCallback onReconnect) {
    if (_initialDispatchPending) {
      // The initial reconnect is still waiting for a satisfied path; coalesce
      // trailing disconnect events from the dying socket without burning retries.
      _pendingAction = onReconnect;
      return true;
    }
    if (_attemptCount >= retryDelays.length) {
      return false;
    }
    final delay = retryDelays[_attemptCount];
    _attemptCount++;
    _retryTimer?.cancel();
    _retryTimer = null;
    _pendingAction = onReconnect;
    _armedEpoch = _readiness.networkEpoch;
    _attachReadinessListener();

    if (!_readiness.isSatisfied) {
      _waitingForNetwork = true;
      return true;
    }

    _waitingForNetwork = false;
    _retryTimer = Timer(delay, _firePendingAction);
    return true;
  }

  void reset() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _attemptCount = 0;
    _initialDispatchPending = false;
    _waitingForNetwork = false;
    _armedEpoch = null;
    _pendingAction = null;
    _detachReadinessListener();
  }

  void _attachReadinessListener() {
    if (_listeningToReadiness) return;
    _listeningToReadiness = true;
    _readiness.addListener(_onReadinessChanged);
  }

  void _detachReadinessListener() {
    if (!_listeningToReadiness) return;
    _listeningToReadiness = false;
    _readiness.removeListener(_onReadinessChanged);
  }

  void _onReadinessChanged() {
    if (_pendingAction == null) {
      _detachReadinessListener();
      return;
    }
    final snap = _readiness.snapshot.value;
    if (_waitingForNetwork) {
      if (snap.satisfied) {
        _firePendingAction();
      } else {
        _armedEpoch = snap.epoch;
      }
      return;
    }
    if (_retryTimer != null) {
      if (!snap.satisfied) {
        // Network dropped during backoff; pause countdown and fire once ready.
        _retryTimer?.cancel();
        _retryTimer = null;
        _waitingForNetwork = true;
        _armedEpoch = snap.epoch;
        return;
      }
      if (_armedEpoch == null || snap.epoch != _armedEpoch) {
        // A new satisfied network path became available; accelerate immediately.
        _firePendingAction();
      }
    }
  }

  void _firePendingAction() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _waitingForNetwork = false;
    _initialDispatchPending = false;
    _armedEpoch = null;
    _detachReadinessListener();
    final action = _pendingAction;
    _pendingAction = null;
    action?.call();
  }
}
