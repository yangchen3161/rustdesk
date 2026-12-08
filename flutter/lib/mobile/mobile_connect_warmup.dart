import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';

/// Minimum interval between automatic endpoint warmups on the same network epoch.
const Duration kWarmupMinInterval = Duration(seconds: 15);

/// Upper bound for DNS pre-resolution during endpoint warmup.
const Duration kWarmupDnsTimeout = Duration(seconds: 2);

/// Upper bound for the lightweight TCP handshake reachability probe.
const Duration kWarmupTcpTimeout = Duration(milliseconds: 1500);

/// Maximum number of peers retained in the bounded LRU route memory.
const int kMaxRememberedPeers = 64;

/// Time-to-live for remembered per-peer connection routes.
const Duration kRouteMemoryTtl = Duration(minutes: 30);

/// Default rendezvous TCP port when `custom-rendezvous-server` omits a port.
const int kDefaultRendezvousPort = 21116;

/// Default HTTPS port when falling back to the configured API server.
const int kDefaultHttpsPort = 443;

/// Default HTTP port for explicit `http://` or `ws://` API URLs without a port.
const int kDefaultHttpPort = 80;

/// Fast relay fallback delay for peers known to require relay on the current
/// network epoch.
///
/// NOTE: Rust's `Client::relay_fallback_delay_ms()` (`src/client.rs`) parses
/// `LocalConfig::get_option("relay-fallback-delay")` in **seconds** (`f64`)
/// and multiplies by `1000.0`, defaulting to `2.5`s (`2500ms`) when empty.
/// Writing `'0.3'` configures `300ms` — preserving a fast LAN/direct window
/// while cutting `2200ms` off cold relay connects.
const String kFastRelayFallbackDelaySec = '0.3';

/// Local-config marker recording the value written by [MobileConnectWarmup], so
/// an OS kill while a managed override is active can be cleanly recovered on
/// the next launch without ever clobbering an explicit user setting.
const String kOptionMobileManagedRelayDelayMarker =
    'mobile-managed-relay-fallback-delay';

typedef WarmupDnsLookup = Future<List<InternetAddress>> Function(String host);
typedef WarmupTcpProbe = Future<void> Function(
  InternetAddress address,
  int port,
  Duration timeout,
);
typedef WarmupClock = DateTime Function();
typedef WarmupGetOption = Future<String> Function(String key);
typedef WarmupGetApiServer = Future<String> Function();
typedef WarmupGetLocalOption = String Function(String key);
typedef WarmupSetLocalOption = Future<void> Function(String key, String value);
typedef WarmupIsOptionFixed = bool Function(String key);
typedef WarmupObserverRegistrar = void Function(WidgetsBindingObserver observer);

/// Parsed host/port endpoint targeted by [MobileConnectWarmup].
class WarmupEndpoint {
  final String host;
  final int port;

  const WarmupEndpoint({
    required this.host,
    required this.port,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WarmupEndpoint && host == other.host && port == other.port;

  @override
  int get hashCode => Object.hash(host, port);

  @override
  String toString() => 'WarmupEndpoint($host:$port)';
}

/// Outcome of a single [MobileConnectWarmup.warmup] invocation.
enum WarmupStatus {
  completed,
  debounced,
  skipped,
  failed,
}

/// Structured result of a warmup attempt.
class WarmupResult {
  final WarmupStatus status;
  final WarmupEndpoint? endpoint;
  final bool dnsOk;
  final bool tcpOk;
  final Duration? rtt;
  final int networkEpoch;
  final String? reason;

  const WarmupResult({
    required this.status,
    required this.networkEpoch,
    this.endpoint,
    this.dnsOk = false,
    this.tcpOk = false,
    this.rtt,
    this.reason,
  });

  bool get succeeded => status == WarmupStatus.completed && dnsOk && tcpOk;
}

/// Remembered connection route for a single peer on a specific network epoch.
class PeerRouteHint {
  final bool direct;
  final String streamType;
  final int networkEpoch;
  final DateTime recordedAt;

  const PeerRouteHint({
    required this.direct,
    required this.streamType,
    required this.networkEpoch,
    required this.recordedAt,
  });

  bool isFreshAt(DateTime now, {Duration ttl = kRouteMemoryTtl}) {
    final age = now.difference(recordedAt);
    return !age.isNegative && age <= ttl;
  }
}

final RegExp _kWhitespaceRe = RegExp(r'\s');
final RegExp _kValidHostRe = RegExp(r'^[A-Za-z0-9._-]+$');

/// Parses a rendezvous or API server string (`host`, `host:port`,
/// `https://host:port/path`, `[::1]:21116`, or bare IPv6) into a
/// [WarmupEndpoint], returning `null` for empty or malformed input.
WarmupEndpoint? parseWarmupEndpoint(
  String raw, {
  int defaultPort = kDefaultRendezvousPort,
}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || _kWhitespaceRe.hasMatch(trimmed)) {
    return null;
  }

  if (trimmed.contains('://')) {
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty) {
      return null;
    }
    final scheme = uri.scheme.toLowerCase();
    final int port;
    if (uri.hasPort) {
      if (uri.port <= 0 || uri.port > 65535) {
        return null;
      }
      port = uri.port;
    } else if (scheme == 'https' || scheme == 'wss') {
      port = kDefaultHttpsPort;
    } else if (scheme == 'http' || scheme == 'ws') {
      port = kDefaultHttpPort;
    } else {
      port = defaultPort;
    }
    final host = uri.host.trim();
    if (!_isValidWarmupHost(host)) {
      return null;
    }
    return WarmupEndpoint(host: host, port: port);
  }

  final slashIdx = trimmed.indexOf('/');
  final authority = slashIdx >= 0 ? trimmed.substring(0, slashIdx) : trimmed;
  if (authority.isEmpty) {
    return null;
  }

  if (authority.startsWith('[')) {
    final closeIdx = authority.indexOf(']');
    if (closeIdx <= 1) {
      return null;
    }
    final host = authority.substring(1, closeIdx);
    if (InternetAddress.tryParse(host)?.type != InternetAddressType.IPv6) {
      return null;
    }
    final rest = authority.substring(closeIdx + 1);
    if (rest.isEmpty) {
      return WarmupEndpoint(host: host, port: defaultPort);
    }
    if (!rest.startsWith(':')) {
      return null;
    }
    final port = _parsePort(rest.substring(1));
    if (port == null) {
      return null;
    }
    return WarmupEndpoint(host: host, port: port);
  }

  final firstColon = authority.indexOf(':');
  final lastColon = authority.lastIndexOf(':');
  if (firstColon != lastColon) {
    if (InternetAddress.tryParse(authority)?.type == InternetAddressType.IPv6) {
      return WarmupEndpoint(host: authority, port: defaultPort);
    }
    return null;
  }

  final String host;
  final int port;
  if (firstColon >= 0) {
    host = authority.substring(0, firstColon);
    final parsedPort = _parsePort(authority.substring(firstColon + 1));
    if (parsedPort == null) {
      return null;
    }
    port = parsedPort;
  } else {
    host = authority;
    port = defaultPort;
  }

  if (!_isValidWarmupHost(host)) {
    return null;
  }
  return WarmupEndpoint(host: host, port: port);
}

int? _parsePort(String rawPort) {
  if (rawPort.isEmpty) return null;
  final port = int.tryParse(rawPort);
  if (port == null || port <= 0 || port > 65535) {
    return null;
  }
  return port;
}

bool _isValidWarmupHost(String host) {
  if (host.isEmpty) return false;
  if (InternetAddress.tryParse(host) != null) {
    return true;
  }
  if (host.startsWith('.') || host.contains('..')) {
    return false;
  }
  return _kValidHostRe.hasMatch(host);
}

/// Mobile fast-connect coordinator combining:
/// 1. Non-blocking, debounced DNS + TCP handshake pre-warming of the rendezvous
///    (or API fallback) server on app startup, foreground resume, and network
///    epoch transitions.
/// 2. Bounded LRU per-peer route memory with dynamic `relay-fallback-delay`
///    tuning for known relay-only peers while strictly preserving any explicit
///    user or policy configuration.
class MobileConnectWarmup with WidgetsBindingObserver {
  static final MobileConnectWarmup instance = MobileConnectWarmup();

  final WarmupDnsLookup _dnsLookup;
  final WarmupTcpProbe _tcpProbe;
  final WarmupClock _now;
  final WarmupGetOption _getOption;
  final WarmupGetApiServer _getApiServer;
  final WarmupGetLocalOption _getLocalOption;
  final WarmupSetLocalOption _setLocalOption;
  final WarmupIsOptionFixed _isOptionFixed;
  final bool Function() _isEnabled;
  final WarmupObserverRegistrar _addObserver;
  final WarmupObserverRegistrar _removeObserver;
  final Duration _minInterval;
  final Duration _dnsTimeout;
  final Duration _tcpTimeout;
  final int _maxRememberedPeers;
  final Duration _routeMemoryTtl;

  final LinkedHashMap<String, PeerRouteHint> _routeHints =
      LinkedHashMap<String, PeerRouteHint>();
  final Set<Object> _owners = <Object>{};

  bool _started = false;
  bool _orphanChecked = false;
  int _networkEpoch = 0;
  DateTime? _lastWarmupAt;
  int? _lastWarmupEpoch;
  Future<WarmupResult>? _inFlightWarmup;
  int _inFlightWarmupEpoch = 0;
  WarmupResult? _lastWarmupResult;
  String? _managedRelayDelayValue;

  bool _optionWriteInFlight = false;
  int _managedWriteSeq = 0;
  final Queue<_WriteTask> _pendingWriteTasks = Queue<_WriteTask>();

  MobileConnectWarmup({
    WarmupDnsLookup? dnsLookup,
    WarmupTcpProbe? tcpProbe,
    WarmupClock? now,
    WarmupGetOption? getOption,
    WarmupGetApiServer? getApiServer,
    WarmupGetLocalOption? getLocalOption,
    WarmupSetLocalOption? setLocalOption,
    WarmupIsOptionFixed? isOptionFixed,
    bool Function()? isEnabled,
    WarmupObserverRegistrar? addObserver,
    WarmupObserverRegistrar? removeObserver,
    Duration minInterval = kWarmupMinInterval,
    Duration dnsTimeout = kWarmupDnsTimeout,
    Duration tcpTimeout = kWarmupTcpTimeout,
    int maxRememberedPeers = kMaxRememberedPeers,
    Duration routeMemoryTtl = kRouteMemoryTtl,
  })  : _dnsLookup = dnsLookup ?? _defaultDnsLookup,
        _tcpProbe = tcpProbe ?? _defaultTcpProbe,
        _now = now ?? DateTime.now,
        _getOption = getOption ?? _defaultGetOption,
        _getApiServer = getApiServer ?? _defaultGetApiServer,
        _getLocalOption = getLocalOption ?? _defaultGetLocalOption,
        _setLocalOption = setLocalOption ?? _defaultSetLocalOption,
        _isOptionFixed = isOptionFixed ?? _defaultIsOptionFixed,
        _isEnabled = isEnabled ?? _defaultIsEnabled,
        _addObserver = addObserver ?? _defaultAddObserver,
        _removeObserver = removeObserver ?? _defaultRemoveObserver,
        _minInterval = minInterval,
        _dnsTimeout = dnsTimeout,
        _tcpTimeout = tcpTimeout,
        _maxRememberedPeers = maxRememberedPeers,
        _routeMemoryTtl = routeMemoryTtl;

  static Future<List<InternetAddress>> _defaultDnsLookup(String host) {
    return InternetAddress.lookup(host);
  }

  static Future<void> _defaultTcpProbe(
    InternetAddress address,
    int port,
    Duration timeout,
  ) async {
    Socket? socket;
    try {
      socket = await Socket.connect(address, port, timeout: timeout);
    } finally {
      socket?.destroy();
    }
  }

  static Future<String> _defaultGetOption(String key) =>
      bind.mainGetOption(key: key);

  static Future<String> _defaultGetApiServer() => bind.mainGetApiServer();

  static String _defaultGetLocalOption(String key) =>
      bind.mainGetLocalOption(key: key);

  static Future<void> _defaultSetLocalOption(String key, String value) =>
      bind.mainSetLocalOption(key: key, value: value);

  static bool _defaultIsOptionFixed(String key) {
    try {
      return bind.mainIsOptionFixed(key: key);
    } catch (_) {
      return false;
    }
  }

  static bool _defaultIsEnabled() => isMobile && !isWeb;

  static void _defaultAddObserver(WidgetsBindingObserver observer) {
    try {
      WidgetsBinding.instance.addObserver(observer);
    } catch (_) {
      // Safe no-op if WidgetsBinding is not initialized (e.g. unit tests).
    }
  }

  static void _defaultRemoveObserver(WidgetsBindingObserver observer) {
    try {
      WidgetsBinding.instance.removeObserver(observer);
    } catch (_) {
      // Safe no-op if WidgetsBinding is not initialized.
    }
  }

  bool get isStarted => _started;
  int get networkEpoch => _networkEpoch;
  int get rememberedPeerCount => _routeHints.length;
  String? get managedRelayDelayValue => _managedRelayDelayValue;
  WarmupResult? get lastWarmupResult => _lastWarmupResult;

  /// Registers the lifecycle observer once and kicks off an initial
  /// non-blocking endpoint warmup on mobile.
  void ensureStarted({Object? owner}) {
    if (!_isEnabled()) return;
    if (owner != null) {
      _owners.add(owner);
    }
    if (_started) return;
    _started = true;
    _addObserver(this);
    unawaited(_recoverOrphanedManagedOptionOnStartup());
    unawaited(warmup());
  }

  /// Detaches an owner registered via [ensureStarted]. When the last owner
  /// detaches, the lifecycle observer is removed and any managed option is
  /// safely restored.
  void detachOwner(Object owner) {
    final removed = _owners.remove(owner);
    if (!removed || _owners.isNotEmpty || !_started) {
      return;
    }
    _started = false;
    _removeObserver(this);
    unawaited(restoreManagedOptions());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_isEnabled()) return;
    if (state == AppLifecycleState.resumed) {
      unawaited(warmup());
    } else if (state == AppLifecycleState.detached) {
      unawaited(restoreManagedOptions());
    }
  }

  /// Resolves the target endpoint from `custom-rendezvous-server`, falling back
  /// to the configured API server when rendezvous is empty or unparseable.
  Future<WarmupEndpoint?> resolveTargetEndpoint() async {
    try {
      final rendezvous = await _getOption('custom-rendezvous-server');
      final parsedRendezvous = parseWarmupEndpoint(
        rendezvous,
        defaultPort: kDefaultRendezvousPort,
      );
      if (parsedRendezvous != null) {
        return parsedRendezvous;
      }
    } catch (_) {
      // Ignore bridge errors and try API server fallback.
    }

    try {
      final apiServer = await _getApiServer();
      return parseWarmupEndpoint(
        apiServer,
        defaultPort: kDefaultHttpsPort,
      );
    } catch (_) {
      return null;
    }
  }

  /// Performs a bounded, debounced DNS + TCP handshake pre-warm.
  ///
  /// Debounce ([kWarmupMinInterval]) is automatically bypassed when
  /// [networkEpoch] has changed since the last warmup or when [force] is true.
  Future<WarmupResult> warmup({bool force = false}) {
    if (!_isEnabled()) {
      return Future.value(
        WarmupResult(
          status: WarmupStatus.skipped,
          networkEpoch: _networkEpoch,
          reason: 'disabled',
        ),
      );
    }

    final runEpoch = _networkEpoch;
    final inFlight = _inFlightWarmup;
    if (inFlight != null && !force && _inFlightWarmupEpoch == runEpoch) {
      return inFlight;
    }

    final now = _now();
    final elapsedSinceLast =
        _lastWarmupAt == null ? null : now.difference(_lastWarmupAt!);
    if (!force &&
        elapsedSinceLast != null &&
        !elapsedSinceLast.isNegative &&
        _lastWarmupEpoch == runEpoch &&
        elapsedSinceLast < _minInterval) {
      return Future.value(
        WarmupResult(
          status: WarmupStatus.debounced,
          networkEpoch: runEpoch,
          endpoint: _lastWarmupResult?.endpoint,
          reason: 'debounced',
        ),
      );
    }

    late final Future<WarmupResult> runFuture;
    runFuture = _executeWarmup(runEpoch).whenComplete(() {
      if (identical(_inFlightWarmup, runFuture)) {
        _inFlightWarmup = null;
      }
    });
    _inFlightWarmup = runFuture;
    _inFlightWarmupEpoch = runEpoch;
    return runFuture;
  }

  Future<WarmupResult> _executeWarmup(int runEpoch) async {
    try {
      final endpoint = await resolveTargetEndpoint();
      if (endpoint == null) {
        return WarmupResult(
          status: WarmupStatus.skipped,
          networkEpoch: runEpoch,
          reason: 'no_endpoint',
        );
      }

      final startedAt = _now();
      _lastWarmupAt = startedAt;
      _lastWarmupEpoch = runEpoch;

      List<InternetAddress> addresses;
      try {
        addresses = await _dnsLookup(endpoint.host).timeout(_dnsTimeout);
      } catch (_) {
        final result = WarmupResult(
          status: WarmupStatus.failed,
          endpoint: endpoint,
          dnsOk: false,
          tcpOk: false,
          networkEpoch: runEpoch,
          reason: 'dns_failed',
        );
        if (runEpoch == _networkEpoch) {
          _lastWarmupResult = result;
        }
        return result;
      }

      if (addresses.isEmpty) {
        final result = WarmupResult(
          status: WarmupStatus.failed,
          endpoint: endpoint,
          dnsOk: false,
          tcpOk: false,
          networkEpoch: runEpoch,
          reason: 'dns_empty',
        );
        if (runEpoch == _networkEpoch) {
          _lastWarmupResult = result;
        }
        return result;
      }

      var tcpOk = false;
      String? failReason;
      try {
        await _tcpProbe(addresses.first, endpoint.port, _tcpTimeout)
            .timeout(_tcpTimeout);
        tcpOk = true;
      } catch (_) {
        tcpOk = false;
        failReason = 'tcp_failed';
      }

      final elapsed = _now().difference(startedAt);
      final rtt = elapsed.isNegative ? Duration.zero : elapsed;
      final result = WarmupResult(
        status: tcpOk ? WarmupStatus.completed : WarmupStatus.failed,
        endpoint: endpoint,
        dnsOk: true,
        tcpOk: tcpOk,
        rtt: rtt,
        networkEpoch: runEpoch,
        reason: failReason,
      );
      if (runEpoch == _networkEpoch) {
        _lastWarmupResult = result;
      }
      return result;
    } catch (_) {
      return WarmupResult(
        status: WarmupStatus.failed,
        networkEpoch: runEpoch,
        reason: 'unexpected_error',
      );
    }
  }

  /// Looks up a fresh route hint for [peerId] on the current [networkEpoch].
  /// Expired or stale-epoch entries are evicted and return `null`.
  PeerRouteHint? lookupRouteHint(String peerId) {
    final normalized = peerId.trim();
    if (normalized.isEmpty) return null;
    final hint = _routeHints[normalized];
    if (hint == null) return null;

    if (hint.networkEpoch != _networkEpoch ||
        !hint.isFreshAt(_now(), ttl: _routeMemoryTtl)) {
      _routeHints.remove(normalized);
      return null;
    }

    // Refresh LRU recency.
    _routeHints.remove(normalized);
    _routeHints[normalized] = hint;
    return hint;
  }

  /// Records a successful connection route for [peerId] on mobile.
  ///
  /// If a managed fast relay delay was active and the peer actually succeeded
  /// with a direct connection, immediately restores `relay-fallback-delay`.
  void recordConnectionRoute({
    required String peerId,
    required bool direct,
    required String streamType,
  }) {
    if (!_isEnabled()) return;
    final normalized = peerId.trim();
    if (normalized.isEmpty) return;

    _routeHints.remove(normalized);
    _routeHints[normalized] = PeerRouteHint(
      direct: direct,
      streamType: streamType,
      networkEpoch: _networkEpoch,
      recordedAt: _now(),
    );
    while (_routeHints.length > _maxRememberedPeers) {
      _routeHints.remove(_routeHints.keys.first);
    }

    if (direct && _managedRelayDelayValue != null) {
      unawaited(_restoreManagedRelayDelayIfOwned());
    }
  }

  /// Prepares `relay-fallback-delay` immediately before starting a default
  /// mobile session to [peerId].
  ///
  /// Strictly respects explicit user or policy settings: never overwrites or
  /// clears a non-empty value that was not written by this coordinator.
  Future<void> prepareConnectForPeer(
    String peerId, {
    bool? forceRelay,
  }) async {
    if (!_isEnabled()) return;
    if (forceRelay == true) {
      // Explicit force-relay bypasses the P2P race; never needlessly mutate.
      return;
    }

    _syncOrphanOwnershipCheck();

    final hint = lookupRouteHint(peerId);
    final shouldUseFastRelay = hint != null && !hint.direct;

    if (shouldUseFastRelay) {
      if (!_canManageRelayDelay()) {
        return;
      }
      final stored = _safeGetLocalOption(kOptionRelayFallbackDelay).trim();
      if (_managedRelayDelayValue == kFastRelayFallbackDelaySec &&
          stored == kFastRelayFallbackDelaySec) {
        return;
      }
      _managedRelayDelayValue = kFastRelayFallbackDelaySec;
      await _writeManagedRelayDelay(kFastRelayFallbackDelaySec);
    } else if (_managedRelayDelayValue != null) {
      await _restoreManagedRelayDelayIfOwned();
    }
  }

  /// Reports a network epoch change (e.g. Wi-Fi <-> cellular switch).
  ///
  /// Invalidates stale same-network relay hints, restores any managed
  /// `relay-fallback-delay` override, and triggers an immediate warmup
  /// bypassing the 15-second debounce window.
  Future<WarmupResult> onNetworkEpochChanged(int epoch) async {
    if (epoch == _networkEpoch) {
      return WarmupResult(
        status: WarmupStatus.skipped,
        networkEpoch: _networkEpoch,
        reason: 'unchanged_epoch',
      );
    }

    _networkEpoch = epoch;
    _routeHints.clear();

    if (!_isEnabled()) {
      return WarmupResult(
        status: WarmupStatus.skipped,
        networkEpoch: _networkEpoch,
        reason: 'disabled',
      );
    }

    _syncOrphanOwnershipCheck();
    await _restoreManagedRelayDelayIfOwned();
    return warmup();
  }

  /// Safely restores `relay-fallback-delay` to `''` if (and only if) the
  /// currently stored value is managed by this coordinator.
  Future<void> restoreManagedOptions() async {
    if (!_isEnabled()) return;
    _syncOrphanOwnershipCheck();
    await _restoreManagedRelayDelayIfOwned();
  }

  Future<void> _recoverOrphanedManagedOptionOnStartup() async {
    _syncOrphanOwnershipCheck();
    if (_managedRelayDelayValue != null) {
      await _restoreManagedRelayDelayIfOwned();
    }
  }

  /// Detects a managed value left behind on disk if the previous app process
  /// was force-killed before [restoreManagedOptions] ran.
  void _syncOrphanOwnershipCheck() {
    if (_orphanChecked) return;
    _orphanChecked = true;
    if (_managedRelayDelayValue != null) return;

    final marker =
        _safeGetLocalOption(kOptionMobileManagedRelayDelayMarker).trim();
    if (marker.isEmpty) return;

    final stored = _safeGetLocalOption(kOptionRelayFallbackDelay).trim();
    if (stored.isNotEmpty && stored == marker) {
      _managedRelayDelayValue = marker;
    } else {
      // User changed or cleared the option externally; clear only our stale marker.
      unawaited(_enqueueSingleOptionWrite(
          kOptionMobileManagedRelayDelayMarker, ''));
    }
  }

  bool _canManageRelayDelay() {
    if (_safeIsOptionFixed(kOptionRelayFallbackDelay)) {
      _managedRelayDelayValue = null;
      return false;
    }
    final stored = _safeGetLocalOption(kOptionRelayFallbackDelay).trim();
    if (stored.isEmpty) {
      return true;
    }
    if (_managedRelayDelayValue != null && stored == _managedRelayDelayValue) {
      return true;
    }
    // Non-empty stored value does not match our managed value -> explicit user config.
    if (_managedRelayDelayValue != null) {
      _managedRelayDelayValue = null;
      unawaited(_enqueueSingleOptionWrite(
          kOptionMobileManagedRelayDelayMarker, ''));
    }
    return false;
  }

  Future<void> _restoreManagedRelayDelayIfOwned() async {
    if (_managedRelayDelayValue == null) return;
    if (!_canManageRelayDelay()) {
      return;
    }
    _managedRelayDelayValue = null;
    await _writeManagedRelayDelay('');
  }

  Future<void> _writeManagedRelayDelay(String value) {
    final seq = ++_managedWriteSeq;
    return _enqueueWriteTask(() async {
      // Dispatch kOptionRelayFallbackDelay first so FFI session startup observes
      // the updated delay before the secondary recovery marker write.
      try {
        await _setLocalOption(kOptionRelayFallbackDelay, value);
      } catch (_) {
        if (value.isNotEmpty &&
            seq == _managedWriteSeq &&
            _managedRelayDelayValue == value) {
          _managedRelayDelayValue = null;
        }
        return;
      }
      try {
        await _setLocalOption(kOptionMobileManagedRelayDelayMarker, value);
      } catch (_) {
        // Ignore marker write failures.
      }
    });
  }

  Future<void> _enqueueSingleOptionWrite(String key, String value) {
    return _enqueueWriteTask(() async {
      try {
        await _setLocalOption(key, value);
      } catch (_) {
        // Ignore bridge write failures.
      }
    });
  }

  /// Serializes local-option write sequences atomically in FIFO order while
  /// dispatching the first step synchronously when the queue is idle.
  Future<void> _enqueueWriteTask(Future<void> Function() run) {
    final task = _WriteTask(run);
    _pendingWriteTasks.add(task);
    if (!_optionWriteInFlight) {
      _drainWriteTasks();
    }
    return task.completer.future;
  }

  void _drainWriteTasks() {
    if (_optionWriteInFlight || _pendingWriteTasks.isEmpty) {
      return;
    }
    _optionWriteInFlight = true;
    final task = _pendingWriteTasks.removeFirst();
    Future<void> future;
    try {
      future = task.run();
    } catch (_) {
      _optionWriteInFlight = false;
      task.completer.complete();
      _drainWriteTasks();
      return;
    }
    void finish() {
      _optionWriteInFlight = false;
      if (!task.completer.isCompleted) {
        task.completer.complete();
      }
      _drainWriteTasks();
    }

    future.then((_) => finish(), onError: (_) => finish());
  }

  String _safeGetLocalOption(String key) {
    try {
      return _getLocalOption(key);
    } catch (_) {
      return '';
    }
  }

  bool _safeIsOptionFixed(String key) {
    try {
      return _isOptionFixed(key);
    } catch (_) {
      return false;
    }
  }

  /// Releases observer registration and resets transient in-memory state.
  void dispose() {
    if (_started) {
      _removeObserver(this);
      _started = false;
    }
    _owners.clear();
    _routeHints.clear();
  }
}

class _WriteTask {
  final Future<void> Function() run;
  final Completer<void> completer = Completer<void>();

  _WriteTask(this.run);
}
