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

const int kMaxRestoreRetries = 2;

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
/// Rust rounds '0.3001' to 300ms. Its spelling distinguishes the managed
/// value from a user's explicit '0.3' in local config.
const String kFastRelayFallbackDelaySec = '0.3001';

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
typedef WarmupGetLocalOption = String? Function(String key);
typedef WarmupSetLocalOption = Future<void> Function(String key, String value);
typedef WarmupIsOptionFixed = bool? Function(String key);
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
  final Future<String?> Function() _networkFingerprintProvider;
  final Future<bool?> Function() _hasProxyConfigured;
  final bool Function() _isEnabled;
  final WarmupObserverRegistrar _addObserver;
  final WarmupObserverRegistrar _removeObserver;
  final Duration restoreRetryDelay;
  final Duration _minInterval;
  final Duration _dnsTimeout;
  final Duration _tcpTimeout;
  final int _maxRememberedPeers;
  final Duration _routeMemoryTtl;

  final LinkedHashMap<String, PeerRouteHint> _routeHints =
      LinkedHashMap<String, PeerRouteHint>();
  final Set<Object> _owners = <Object>{};

  bool _started = false;
  String? _lastNetworkFingerprint;
  bool _networkVerified = false;
  Future<bool> _networkSync = Future.value(false);
  int _networkEpoch = 0;
  DateTime? _lastWarmupAt;
  int? _lastWarmupEpoch;
  Future<WarmupResult>? _inFlightWarmup;
  int _inFlightWarmupEpoch = 0;
  WarmupResult? _lastWarmupResult;
  Future<void> _optionQueue = Future<void>.value();
  int _nextAttemptToken = 0;
  final Map<int, int?> _attemptEpochs = {};
  final Set<int> _selectingAttempts = {};
  int? _relayDelayOwner;
  bool _overrideMayBeActive = false;

  int nextAttemptToken() => ++_nextAttemptToken;

  MobileConnectWarmup({
    WarmupDnsLookup? dnsLookup,
    WarmupTcpProbe? tcpProbe,
    WarmupClock? now,
    WarmupGetOption? getOption,
    WarmupGetApiServer? getApiServer,
    WarmupGetLocalOption? getLocalOption,
    WarmupSetLocalOption? setLocalOption,
    WarmupIsOptionFixed? isOptionFixed,
    Future<String?> Function()? networkFingerprintProvider,
    Future<bool?> Function()? hasProxyConfigured,
    bool Function()? isEnabled,
    WarmupObserverRegistrar? addObserver,
    WarmupObserverRegistrar? removeObserver,
    this.restoreRetryDelay = const Duration(milliseconds: 200),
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
        _networkFingerprintProvider =
            networkFingerprintProvider ?? _defaultNetworkFingerprint,
        _hasProxyConfigured = hasProxyConfigured ?? _defaultHasProxyConfigured,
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

  static bool _defaultIsOptionFixed(String key) =>
      bind.mainIsOptionFixed(key: key);

  static Future<String?> _defaultNetworkFingerprint() async {
    try {
      final interfaces = await NetworkInterface.list(
          includeLoopback: false, includeLinkLocal: false);
      final entries = interfaces.map((interface) {
        final addresses = interface.addresses.map((a) => a.address).toList()
          ..sort();
        return '${interface.name}=${addresses.join(',')}';
      }).toList()
        ..sort();
      return entries.isEmpty ? null : entries.join(';');
    } catch (_) {
      return null;
    }
  }

  static Future<bool?> _defaultHasProxyConfigured() async {
    try {
      return (await bind.mainGetSocks())
          .any((entry) => entry.trim().isNotEmpty);
    } catch (_) {
      return null;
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
  String? get managedRelayDelayValue =>
      _readManagedRelayDelay() == true ? kFastRelayFallbackDelaySec : null;

  bool? _readManagedRelayDelay() {
    String? marker;
    String? delay;
    try {
      marker = _getLocalOption(kOptionMobileManagedRelayDelayMarker);
    } catch (_) {}
    try {
      delay = _getLocalOption(kOptionRelayFallbackDelay);
    } catch (_) {}
    if (delay != null) {
      if (delay != kFastRelayFallbackDelaySec) return false;
      if (marker != null && marker != delay) return false;
      _overrideMayBeActive = true;
      return marker == null ? null : true;
    }
    if (_relayDelayOwner == null && marker == kFastRelayFallbackDelaySec) {
      _overrideMayBeActive = true;
    }
    return null;
  }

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
    unawaited(_enqueueRestore());
    unawaited(_warmupOnCurrentNetwork());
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
      unawaited(_warmupOnCurrentNetwork());
    } else if (state == AppLifecycleState.detached) {
      unawaited(restoreManagedOptions());
    }
  }

  Future<void> _warmupOnCurrentNetwork() async {
    await syncNetworkState();
    await warmup();
  }

  Future<bool> syncNetworkState() {
    if (!_isEnabled()) return Future.value(false);
    // A resume or connect must sample after any earlier observation.
    return _networkSync = _networkSync.then((_) => _observeNetwork());
  }

  Future<bool> _observeNetwork() async {
    String? fingerprint;
    try {
      fingerprint = await _networkFingerprintProvider()
          .timeout(const Duration(milliseconds: 250), onTimeout: () => null);
    } catch (_) {
      fingerprint = null;
    }
    _networkVerified = fingerprint != null;
    if (fingerprint == null) {
      _routeHints.clear();
      unawaited(_enqueueRestore());
      return false;
    }
    final previous = _lastNetworkFingerprint;
    _lastNetworkFingerprint = fingerprint;
    if (previous != null && fingerprint != previous) {
      unawaited(onNetworkEpochChanged(_networkEpoch + 1));
    }
    return true;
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

      if (await _hasProxyConfigured() != false) {
        return WarmupResult(
          status: WarmupStatus.skipped,
          networkEpoch: runEpoch,
          reason: 'proxy_or_unknown',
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

      if (await _hasProxyConfigured() != false) {
        return WarmupResult(
          status: WarmupStatus.skipped,
          endpoint: endpoint,
          dnsOk: true,
          networkEpoch: runEpoch,
          reason: 'proxy_or_unknown',
        );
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
  /// Transport selection is complete, so the process-wide delay can be restored.
  void recordConnectionRoute({
    required String peerId,
    required bool direct,
    required String streamType,
    required int attemptToken,
  }) {
    if (!_isEnabled() || !_attemptEpochs.containsKey(attemptToken)) return;
    unawaited(restoreAfterTransportSelection(attemptToken));

    final normalized = peerId.trim();
    if (normalized.isEmpty ||
        !_networkVerified ||
        _attemptEpochs[attemptToken] != _networkEpoch) {
      if (_routeHints[normalized]?.networkEpoch != _networkEpoch) {
        _routeHints.remove(normalized);
      }
      return;
    }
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
  }

  Future<bool> prepareConnectForPeer(String peerId,
      {required int attemptToken, bool? forceRelay}) {
    _attemptEpochs[attemptToken] = null;
    _selectingAttempts.add(attemptToken);
    // Bound only the network observation. A dispatched option write must
    // settle before Rust reads the process-wide delay.
    return syncNetworkState()
        .timeout(const Duration(milliseconds: 500), onTimeout: () => false)
        .then((verified) {
      return _enqueueOptionOp(() async {
        if (!_attemptEpochs.containsKey(attemptToken) || !_isEnabled()) {
          return false;
        }
        if (verified && _networkVerified) {
          _attemptEpochs[attemptToken] = _networkEpoch;
        }
        // Concurrent transport selections share one Rust LocalConfig value.
        final hint = _attemptEpochs[attemptToken] == _networkEpoch &&
                forceRelay != true &&
                _selectingAttempts.length == 1 &&
                _selectingAttempts.contains(attemptToken)
            ? lookupRouteHint(peerId)
            : null;
        // An override left by a previous attempt must be restored first,
        // even if this peer also has a relay hint.
        if (hint == null || hint.direct || _needsRelayRestore) {
          return _restoreRelayDelay();
        }
        _relayDelayOwner = attemptToken;
        final ready = await _updateRelayDelay(fast: true);
        if (!ready || !identical(hint, _routeHints[peerId.trim()])) {
          return _restoreRelayDelay();
        }
        return true;
      });
    });
  }

  Future<bool> ensureRestoredBeforeNonDefaultSession(
      {required int attemptToken}) {
    _attemptEpochs[attemptToken] = _networkVerified ? _networkEpoch : null;
    _selectingAttempts.add(attemptToken);
    return _enqueueRestore(forAttempt: attemptToken);
  }

  bool get _needsRelayRestore =>
      _readManagedRelayDelay() == true || _overrideMayBeActive;

  Stream<T> startAfterPreparation<T>(
    Future<bool> preparation, {
    required int attemptToken,
    required bool Function() isClosed,
    required Stream<T> Function() sessionStart,
    required void Function() onRestoreFailed,
  }) async* {
    bool cancelled() => isClosed() || !_attemptEpochs.containsKey(attemptToken);
    try {
      var ready = await preparation;
      for (var retry = 0; !ready && retry < kMaxRestoreRetries; retry++) {
        if (cancelled() || !_needsRelayRestore) break;
        await Future<void>.delayed(restoreRetryDelay);
        if (cancelled()) return;
        ready = await _enqueueRestore(forAttempt: attemptToken);
      }
      if (cancelled()) return;
      if (!ready && _needsRelayRestore) {
        // Leave the persisted marker for the next attempt. Closing this failed
        // attempt must not dispatch another restore beyond the retry limit.
        if (_relayDelayOwner == attemptToken) _relayDelayOwner = null;
        onRestoreFailed();
        return;
      }
      yield* sessionStart();
    } finally {
      unawaited(onSessionClosed(attemptToken: attemptToken));
    }
  }

  Future<void> restoreAfterTransportSelection(int attemptToken) async {
    _selectingAttempts.remove(attemptToken);
    await _enqueueRestore(owner: attemptToken);
  }

  Future<void> onSessionClosed({required int attemptToken}) async {
    _attemptEpochs.remove(attemptToken);
    await restoreAfterTransportSelection(attemptToken);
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

    final restored = _enqueueRestore();
    final probe = warmup();
    await restored;
    return probe;
  }

  Future<void> restoreManagedOptions() async {
    _selectingAttempts.clear();
    await _enqueueRestore();
  }

  Future<bool> _enqueueRestore({int? owner, int? forAttempt}) {
    if (!_isEnabled()) return Future.value(true);
    return _enqueueOptionOp(() async {
      if (owner != null && owner != _relayDelayOwner) return true;
      if (forAttempt != null && !_attemptEpochs.containsKey(forAttempt)) {
        return true;
      }
      return _restoreRelayDelay();
    });
  }

  Future<bool> _restoreRelayDelay() async {
    bool? fixed;
    try {
      fixed = _isOptionFixed(kOptionRelayFallbackDelay);
    } catch (_) {}
    if (fixed == true) {
      _overrideMayBeActive = false;
      _relayDelayOwner = null;
      return true;
    }
    final restored = fixed == false && await _updateRelayDelay(fast: false);
    if (_overrideMayBeActive) {
      if (_readManagedRelayDelay() != false) return false;
      _overrideMayBeActive = false;
    }
    if (restored) _relayDelayOwner = null;
    return restored;
  }

  Future<T> _enqueueOptionOp<T>(Future<T> Function() run) {
    final next = _optionQueue.then((_) => run());
    _optionQueue = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  // The persisted marker is the ownership record, including after a restart.
  // Every step following an async write needs a fresh snapshot.
  ({String delay, String marker, bool fixed})? _readRelayOptions() {
    try {
      final marker = _getLocalOption(kOptionMobileManagedRelayDelayMarker);
      // Read the recovery marker first: the delay or policy read can fail
      // on the first observation after a process restart.
      if (_relayDelayOwner == null && marker == kFastRelayFallbackDelaySec) {
        _overrideMayBeActive = true;
      }
      final delay = _getLocalOption(kOptionRelayFallbackDelay);
      final fixed = _isOptionFixed(kOptionRelayFallbackDelay);
      if (delay == null || marker == null || fixed == null) return null;
      return (delay: delay, marker: marker, fixed: fixed);
    } catch (_) {
      return null;
    }
  }

  Future<bool> _updateRelayDelay({required bool fast}) async {
    const value = kFastRelayFallbackDelaySec;
    const markerKey = kOptionMobileManagedRelayDelayMarker;
    var options = _readRelayOptions();
    if (options == null) return false;

    try {
      // An old '0.3' marker cannot distinguish an override from a user save.
      if (options.marker == '0.3') {
        await _setLocalOption(markerKey, '');
        return _getLocalOption(markerKey) == '';
      }
      if (options.fixed) return true;
      if (fast && options.delay.isEmpty && options.marker.isEmpty) {
        await _setLocalOption(markerKey, value);
        options = _readRelayOptions();
        if (options == null || options.marker != value) return false;
        if (options.fixed) return true;
      }
      if (options.marker != value) return true;

      if (fast && options.delay.isEmpty) {
        _overrideMayBeActive = true;
        await _setLocalOption(kOptionRelayFallbackDelay, value);
        options = _readRelayOptions();
        if (options == null) return false;
        if (options.fixed || options.marker != value) return true;
        if (options.delay.isEmpty) return false;
      }
      if (options.delay == value) {
        if (fast) return true;
        await _setLocalOption(kOptionRelayFallbackDelay, '');
        options = _readRelayOptions();
        if (options == null || options.delay == value) return false;
        if (options.fixed || options.marker != value) return true;
      }

      // The delay was cleared, or a user saved a different value.
      await _setLocalOption(markerKey, '');
      return _getLocalOption(markerKey) == '';
    } catch (_) {
      return false;
    }
  }

  Future<void> runExplicitUserRelayDelaySave(
      Future<void> Function() saveAction) {
    return _enqueueOptionOp(() async {
      const marker = kOptionMobileManagedRelayDelayMarker;
      if (!await _restoreRelayDelay() || _getLocalOption(marker) != '') {
        throw StateError('Could not clear the managed relay delay');
      }
      await saveAction();
      if (_getLocalOption(marker) != '') {
        throw StateError('Could not verify relay delay ownership after save');
      }
      _overrideMayBeActive = false;
    });
  }

  /// Releases observer registration and resets transient in-memory state.
  void dispose() {
    if (_started) {
      _removeObserver(this);
      _started = false;
    }
    _owners.clear();
    _routeHints.clear();
    _selectingAttempts.clear();
    _attemptEpochs.clear();
  }
}
