import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' as app;
import 'package:flutter_hbb/generated_bridge.dart' hide Display;
import 'package:uuid/uuid.dart';
import 'package:flutter_hbb/mobile/pages/remote_page.dart'
    show closeMobileRemoteSession;
import 'package:flutter_hbb/models/model.dart' show FFI;
import 'package:flutter_hbb/models/platform_model.dart' show platformFFI;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/mobile_connect_warmup.dart';
import 'package:flutter_test/flutter_test.dart';

class _NativeSessionBinding extends Fake implements RustdeskImpl {
  final closed = Completer<void>();
  final canvasSaved = Completer<void>();
  final firstSession = StreamController<EventToUI>();
  final calls = <String>[];
  bool rejectRegistration = true;
  bool unreadableOptions = false;

  @override
  Future<void> sessionSetFlutterOption(
      {required UuidValue sessionId,
      required String k,
      required String v,
      dynamic hint}) async {
    if (k == 'canvas') {
      calls.add('save canvas:$sessionId');
      await canvasSaved.future;
    }
  }

  @override
  Future<void> sessionLockScreen(
      {required UuidValue sessionId, dynamic hint}) async {
    calls.add('lock:$sessionId');
  }

  @override
  Future<void> sessionClose(
      {required UuidValue sessionId, dynamic hint}) async {
    calls.add('close:$sessionId');
    await closed.future;
    await firstSession.close();
  }

  @override
  String sessionAddSync({
    required UuidValue sessionId,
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
    dynamic hint,
  }) {
    calls.add('add:$sessionId:$id');
    return rejectRegistration ? 'Registration rejected' : '';
  }

  @override
  Stream<EventToUI> sessionStart(
      {required UuidValue sessionId, required String id, dynamic hint}) {
    calls.add('start:$sessionId:$id');
    return id == 'A' ? firstSession.stream : const Stream.empty();
  }

  @override
  dynamic noSuchMethod(Invocation call) {
    switch (call.memberName) {
      case #translate:
        return call.namedArguments[#name];
      case #mainGetLocalOption:
        if (unreadableOptions) {
          if (call.namedArguments[#key] == kOptionMobileManagedRelayDelayMarker) {
            return kFastRelayFallbackDelaySec;
          }
          throw StateError('settings unavailable');
        }
        return '';
      case #getLocalFlutterOption:
        return '';
      case #isDisableAb:
      case #isDisableAccount:
      case #isDisableGroupPanel:
      case #mainHasGpuTextureRender:
      case #mainGetUseTextureRender:
      case #mainIsOptionFixed:
        return false;
      case #mainSetOption:
      case #sessionSendMouse:
        return Future<void>.value();
      case #sessionGetToggleOption:
        return Future<bool?>.value(false);
      case #sessionGetTrackpadSpeed:
        return Future<int?>.value(null);
    }
    return super.noSuchMethod(call);
  }
}

Future<void> _checkCameraCloseDuringCanvasSave(
    WidgetTester tester, _NativeSessionBinding native) async {
  final ffi = FFI(null);
  final sid = ffi.sessionId;
  ffi.start('A', isViewCamera: true);
  await tester.pump();
  await ffi.imageModel.onTextureFrame(0, gpuTexture: true);
  final closing = ffi.closeAttempt(attemptToken: ffi.warmupAttemptToken);
  await tester.pump();
  expect(native.calls, ['add:$sid:A', 'start:$sid:A', 'save canvas:$sid']);
  ffi.start('B', isFileTransfer: true);
  await tester.pump();
  expect(native.calls.last, 'save canvas:$sid');
  native.canvasSaved.complete();
  await tester.pump();
  expect(native.calls.last, 'close:$sid');
  native.closed.complete();
  await tester.pumpAndSettle();
  await closing;
  expect(native.calls, [
    'add:$sid:A',
    'start:$sid:A',
    'save canvas:$sid',
    'close:$sid',
    'add:$sid:B',
    'start:$sid:B',
  ]);
}

class _TestHarness {
  DateTime now = DateTime.utc(2026, 6, 1, 12, 0, 0);
  String rendezvousServer = 'rs.kapi.work:21116';
  String apiServer = 'https://api.kapi.work';
  final Map<String, String> localOptions = <String, String>{};
  final List<MapEntry<String, String>> localOptionWrites =
      <MapEntry<String, String>>[];
  final List<String> dnsCalls = <String>[];
  final List<String> tcpCalls = <String>[];
  final List<WidgetsBindingObserver> addedObservers =
      <WidgetsBindingObserver>[];
  final List<WidgetsBindingObserver> removedObservers =
      <WidgetsBindingObserver>[];

  bool enabled = true;
  bool optionFixed = false;
  String? fingerprint = 'rmnet0=203.0.113.1';
  Future<String?> Function()? fingerprintProvider;
  bool? proxy = false;
  WarmupGetLocalOption? customGetLocalOption;
  WarmupIsOptionFixed? customIsOptionFixed;
  WarmupDnsLookup? customDnsLookup;
  WarmupTcpProbe? customTcpProbe;
  WarmupGetOption? customGetOption;
  WarmupGetApiServer? customGetApiServer;
  WarmupSetLocalOption? customSetLocalOption;

  MobileConnectWarmup create({
    Duration minInterval = kWarmupMinInterval,
    Duration dnsTimeout = kWarmupDnsTimeout,
    Duration tcpTimeout = kWarmupTcpTimeout,
    int maxRememberedPeers = kMaxRememberedPeers,
    Duration routeMemoryTtl = kRouteMemoryTtl,
  }) {
    return MobileConnectWarmup(
      now: () => now,
      restoreRetryDelay: Duration.zero,
      isEnabled: () => enabled,
      isOptionFixed: (key) =>
          customIsOptionFixed == null ? optionFixed : customIsOptionFixed!(key),
      networkFingerprintProvider: () async => fingerprintProvider == null
          ? fingerprint
          : await fingerprintProvider!(),
      hasProxyConfigured: () async => proxy,
      getOption: (key) async {
        if (customGetOption != null) {
          return customGetOption!(key);
        }
        if (key == 'custom-rendezvous-server') {
          return rendezvousServer;
        }
        return '';
      },
      getApiServer: () async {
        if (customGetApiServer != null) {
          return customGetApiServer!();
        }
        return apiServer;
      },
      getLocalOption: (key) => customGetLocalOption == null
          ? (localOptions[key] ?? '')
          : customGetLocalOption!(key),
      setLocalOption: (key, value) async {
        if (customSetLocalOption != null) {
          return customSetLocalOption!(key, value);
        }
        localOptions[key] = value;
        localOptionWrites.add(MapEntry(key, value));
      },
      dnsLookup: (host) async {
        dnsCalls.add(host);
        if (customDnsLookup != null) {
          return customDnsLookup!(host);
        }
        return <InternetAddress>[InternetAddress('203.0.113.10')];
      },
      tcpProbe: (address, port, timeout) async {
        tcpCalls.add('${address.address}:$port');
        if (customTcpProbe != null) {
          return customTcpProbe!(address, port, timeout);
        }
      },
      addObserver: addedObservers.add,
      removeObserver: removedObservers.add,
      minInterval: minInterval,
      dnsTimeout: dnsTimeout,
      tcpTimeout: tcpTimeout,
      maxRememberedPeers: maxRememberedPeers,
      routeMemoryTtl: routeMemoryTtl,
    );
  }

  Future<MobileConnectWarmup> onNetwork() async {
    final w = create();
    await w.syncNetworkState();
    return w;
  }

  void advance(Duration delta) {
    now = now.add(delta);
  }
}

extension on MobileConnectWarmup {
  Future<void> rememberRoute({
    required String peerId,
    required bool direct,
    required String streamType,
  }) async {
    final token = nextAttemptToken();
    await ensureRestoredBeforeNonDefaultSession(attemptToken: token);
    recordConnectionRoute(
        peerId: peerId,
        direct: direct,
        streamType: streamType,
        attemptToken: token);
    await onSessionClosed(attemptToken: token);
  }
}

void main() {
  group('parseWarmupEndpoint', () {
    test('parses plain host, host:port, and IPv4 endpoints', () {
      expect(
        parseWarmupEndpoint('rs.kapi.work'),
        const WarmupEndpoint(host: 'rs.kapi.work', port: 21116),
      );
      expect(
        parseWarmupEndpoint('  rs.kapi.work:21118  '),
        const WarmupEndpoint(host: 'rs.kapi.work', port: 21118),
      );
      expect(
        parseWarmupEndpoint('10.0.0.5'),
        const WarmupEndpoint(host: '10.0.0.5', port: 21116),
      );
      expect(
        parseWarmupEndpoint('10.0.0.5:21117'),
        const WarmupEndpoint(host: '10.0.0.5', port: 21117),
      );
    });

    test('parses URL endpoints with schemes, ports, and paths', () {
      expect(
        parseWarmupEndpoint(
          'https://api.kapi.work:8443/v1/peers',
          defaultPort: kDefaultHttpsPort,
        ),
        const WarmupEndpoint(host: 'api.kapi.work', port: 8443),
      );
      expect(
        parseWarmupEndpoint(
          'https://api.kapi.work/v1/peers',
          defaultPort: kDefaultRendezvousPort,
        ),
        const WarmupEndpoint(host: 'api.kapi.work', port: 443),
      );
      expect(
        parseWarmupEndpoint(
          'http://api.kapi.work/v1',
          defaultPort: kDefaultHttpsPort,
        ),
        const WarmupEndpoint(host: 'api.kapi.work', port: 80),
      );
    });

    test('parses bracketed, bare, and URL IPv6 endpoints', () {
      expect(
        parseWarmupEndpoint('[::1]:21116'),
        const WarmupEndpoint(host: '::1', port: 21116),
      );
      expect(
        parseWarmupEndpoint('[2001:db8::1]:21118'),
        const WarmupEndpoint(host: '2001:db8::1', port: 21118),
      );
      expect(
        parseWarmupEndpoint('[2001:db8::1]'),
        const WarmupEndpoint(host: '2001:db8::1', port: 21116),
      );
      expect(
        parseWarmupEndpoint('2001:db8::1'),
        const WarmupEndpoint(host: '2001:db8::1', port: 21116),
      );
      expect(
        parseWarmupEndpoint('https://[::1]:8443/api'),
        const WarmupEndpoint(host: '::1', port: 8443),
      );
      expect(
        parseWarmupEndpoint('https://[2001:db8::1]/api'),
        const WarmupEndpoint(host: '2001:db8::1', port: 443),
      );
    });

    test('gracefully returns null for empty or malformed inputs', () {
      const invalidInputs = <String>[
        '',
        '   ',
        ':21116',
        'rs.kapi.work:',
        'rs.kapi.work:abc',
        'rs.kapi.work:0',
        'rs.kapi.work:-1',
        'rs.kapi.work:70000',
        'https://',
        'https://api.kapi.work:0/path',
        'https://api.kapi.work:70000/path',
        '[]',
        '[::1]:abc',
        '[::1]:70000',
        '[unclosed',
        'bad host name',
        '/only/path',
        '..invalid.host',
      ];
      for (final input in invalidInputs) {
        expect(
          parseWarmupEndpoint(input),
          isNull,
          reason: 'Expected null for malformed input "$input"',
        );
      }
    });
  });

  group('endpoint pre-warming', () {
    test('prefers rendezvous server and falls back to API server when empty',
        () async {
      final h = _TestHarness()
        ..rendezvousServer = 'rs.internal.example'
        ..apiServer = 'https://api.internal.example:8443/v1';
      final w = h.create();

      expect(
        await w.resolveTargetEndpoint(),
        const WarmupEndpoint(host: 'rs.internal.example', port: 21116),
      );

      h.rendezvousServer = '   ';
      expect(
        await w.resolveTargetEndpoint(),
        const WarmupEndpoint(host: 'api.internal.example', port: 8443),
      );

      h.apiServer = '';
      expect(await w.resolveTargetEndpoint(), isNull);
    });

    test('triggers DNS + TCP on startup & resume, obeys 15s debounce, bypasses on epoch change',
        () async {
      final h = _TestHarness();
      final w = h.create();
      final owner = Object();

      w.ensureStarted(owner: owner);
      w.ensureStarted(owner: owner); // Idempotent
      await Future<void>.delayed(Duration.zero);

      expect(h.addedObservers.length, 1);
      expect(h.dnsCalls, ['rs.kapi.work']);
      expect(h.tcpCalls, ['203.0.113.10:21116']);
      expect(w.lastWarmupResult?.succeeded, isTrue);

      // Foreground resume within 15s is debounced.
      h.advance(const Duration(seconds: 10));
      w.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await Future<void>.delayed(Duration.zero);
      expect(h.dnsCalls.length, 1);
      expect(h.tcpCalls.length, 1);

      // Direct warmup within 15s explicitly reports debounced.
      final debounced = await w.warmup();
      expect(debounced.status, WarmupStatus.debounced);
      expect(h.dnsCalls.length, 1);

      // Foreground resume after >= 15s runs warmup again.
      h.advance(const Duration(seconds: 5));
      w.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await Future<void>.delayed(Duration.zero);
      expect(h.dnsCalls.length, 2);
      expect(h.tcpCalls.length, 2);

      // Network epoch change within 15s immediately bypasses debounce.
      h.advance(const Duration(seconds: 2));
      final epochRes = await w.onNetworkEpochChanged(1);
      expect(epochRes.succeeded, isTrue);
      expect(epochRes.networkEpoch, 1);
      expect(h.dnsCalls.length, 3);
      expect(h.tcpCalls.length, 3);

      // Another warmup on the same new epoch within 15s is debounced again.
      h.advance(const Duration(seconds: 3));
      expect((await w.warmup()).status, WarmupStatus.debounced);
      expect(h.dnsCalls.length, 3);

      // Detaching last owner removes lifecycle observer cleanly.
      w.detachOwner(owner);
      await Future<void>.delayed(Duration.zero);
      expect(h.removedObservers.length, 1);
      expect(w.isStarted, isFalse);
    });

    test('a cellular to Wi-Fi switch invalidates hints on resume and connect',
        () async {
      final h = _TestHarness();
      final w = h.create()..ensureStarted();
      await Future<void>.delayed(Duration.zero);
      await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
      await w.prepareConnectForPeer('peer', attemptToken: w.nextAttemptToken());
      expect(h.localOptions[kOptionRelayFallbackDelay],
          kFastRelayFallbackDelaySec);

      h.fingerprint = 'wlan0=192.168.1.2';
      w.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await Future<void>.delayed(Duration.zero);
      expect(w.networkEpoch, 1);
      expect(w.lookupRouteHint('peer'), isNull);
      expect(h.dnsCalls.length, 2);
      expect(h.tcpCalls.length, 2);
      await w.prepareConnectForPeer('peer', attemptToken: w.nextAttemptToken());
      expect(h.localOptions[kOptionRelayFallbackDelay], '');

      await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
      h.fingerprint = 'rmnet0=203.0.113.2';
      await w.prepareConnectForPeer('peer', attemptToken: w.nextAttemptToken());
      expect(w.networkEpoch, 2);
      expect(h.localOptions[kOptionRelayFallbackDelay], '');
    });

    test('unverified network on resume discards the previous relay hint',
        () async {
      final h = _TestHarness();
      final w = await h.onNetwork();
      await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
      await w.prepareConnectForPeer('peer', attemptToken: w.nextAttemptToken());
      h.fingerprint = null;
      w.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await w.prepareConnectForPeer('peer', attemptToken: w.nextAttemptToken());
      expect(h.localOptions[kOptionRelayFallbackDelay], '');
      expect(w.lookupRouteHint('peer'), isNull);
    });

    for (final proxy in <bool?>[true, null]) {
      test('proxy status $proxy skips both DNS and TCP', () async {
        final h = _TestHarness()..proxy = proxy;
        expect((await h.create().warmup()).status, WarmupStatus.skipped);
        expect(h.dnsCalls, isEmpty);
        expect(h.tcpCalls, isEmpty);
      });
    }

    test('swallows DNS, TCP, and timeout failures cleanly with zero pending timers',
        () async {
      final h = _TestHarness()
        ..customDnsLookup = (_) async => throw const SocketException('dns down');
      final w = h.create(
        dnsTimeout: const Duration(milliseconds: 20),
        tcpTimeout: const Duration(milliseconds: 20),
      );

      final dnsFail = await w.warmup();
      expect(dnsFail.status, WarmupStatus.failed);
      expect(dnsFail.dnsOk, isFalse);
      expect(dnsFail.tcpOk, isFalse);
      expect(h.tcpCalls, isEmpty);

      // TCP failure after successful DNS.
      h.advance(const Duration(seconds: 20));
      h.customDnsLookup = null;
      h.customTcpProbe = (_, __, ___) async =>
          throw const SocketException('tcp refused');
      final tcpFail = await w.warmup();
      expect(tcpFail.status, WarmupStatus.failed);
      expect(tcpFail.dnsOk, isTrue);
      expect(tcpFail.tcpOk, isFalse);

      // DNS timeout resolves cleanly without throwing or leaking timers.
      h.advance(const Duration(seconds: 20));
      h.customDnsLookup = (_) => Completer<List<InternetAddress>>().future;
      final dnsTimeoutRes = await w.warmup();
      expect(dnsTimeoutRes.status, WarmupStatus.failed);
      expect(dnsTimeoutRes.dnsOk, isFalse);

      // TCP timeout resolves cleanly without throwing or leaking timers.
      h.advance(const Duration(seconds: 20));
      h.customDnsLookup = null;
      h.customTcpProbe = (_, __, ___) => Completer<void>().future;
      final tcpTimeoutRes = await w.warmup();
      expect(tcpTimeoutRes.status, WarmupStatus.failed);
      expect(tcpTimeoutRes.dnsOk, isTrue);
      expect(tcpTimeoutRes.tcpOk, isFalse);
    });

    test('empty endpoint skips without burning the 15s debounce window',
        () async {
      final h = _TestHarness()
        ..rendezvousServer = ''
        ..apiServer = '';
      final w = h.create();

      final skipped = await w.warmup();
      expect(skipped.status, WarmupStatus.skipped);
      expect(h.dnsCalls, isEmpty);

      // Server becomes configured 1s later: warmup runs immediately.
      h.advance(const Duration(seconds: 1));
      h.rendezvousServer = 'rs.kapi.work';
      final ok = await w.warmup();
      expect(ok.succeeded, isTrue);
      expect(h.dnsCalls, ['rs.kapi.work']);
    });

    test('coalesces concurrent warmup calls on the same network epoch',
        () async {
      final dnsCompleter = Completer<List<InternetAddress>>();
      final h = _TestHarness()
        ..customDnsLookup = (_) => dnsCompleter.future;
      final w = h.create();

      final f1 = w.warmup();
      final f2 = w.warmup();
      await Future<void>.delayed(Duration.zero);
      expect(h.dnsCalls.length, 1);

      dnsCompleter.complete(<InternetAddress>[InternetAddress('203.0.113.10')]);
      final results = await Future.wait([f1, f2]);
      expect(results[0].succeeded, isTrue);
      expect(results[1].succeeded, isTrue);
      expect(h.tcpCalls.length, 1);
    });

    test('clock stepping backwards does not freeze warmup debounce', () async {
      final h = _TestHarness();
      final w = h.create();

      expect((await w.warmup()).succeeded, isTrue);
      expect(h.dnsCalls.length, 1);

      // Clock steps backwards by 5 minutes (e.g. NTP adjustment).
      h.advance(const Duration(minutes: -5));
      expect((await w.warmup()).succeeded, isTrue);
      expect(h.dnsCalls.length, 2);
    });

    test('disabled mode is a clean no-op across lifecycle, warmup, and route APIs',
        () async {
      final h = _TestHarness()..enabled = false;
      final w = h.create();
      final owner = Object();

      w.ensureStarted(owner: owner);
      expect(w.isStarted, isFalse);
      expect(h.addedObservers, isEmpty);

      final res = await w.warmup();
      expect(res.status, WarmupStatus.skipped);
      expect(h.dnsCalls, isEmpty);

      await w.rememberRoute(
        peerId: 'relay-peer',
        direct: false,
        streamType: 'TCP',
      );
      expect(w.rememberedPeerCount, 0);

      await w.prepareConnectForPeer('relay-peer',
          attemptToken: w.nextAttemptToken());
      expect(h.localOptionWrites, isEmpty);

      final epochRes = await w.onNetworkEpochChanged(1);
      expect(epochRes.status, WarmupStatus.skipped);
      expect(h.dnsCalls, isEmpty);
    });
  });

  group('route memory LRU & TTL', () {
    test('evicts oldest peer when exceeding 64 entries and refreshes LRU on lookup',
        () async {
      final h = _TestHarness();
      final w = await h.onNetwork();

      for (var i = 0; i < kMaxRememberedPeers; i++) {
        await w.rememberRoute(
          peerId: 'peer-$i',
          direct: false,
          streamType: 'TCP',
        );
      }
      expect(w.rememberedPeerCount, kMaxRememberedPeers);

      // Touch peer-0 so peer-1 becomes the oldest LRU entry.
      expect(w.lookupRouteHint('peer-0'), isNotNull);

      // Adding peer-64 evicts peer-1 while keeping peer-0.
      await w.rememberRoute(
        peerId: 'peer-64',
        direct: true,
        streamType: 'WebRTC',
      );
      expect(w.rememberedPeerCount, kMaxRememberedPeers);
      expect(w.lookupRouteHint('peer-1'), isNull);
      expect(w.lookupRouteHint('peer-0'), isNotNull);
      expect(w.lookupRouteHint('peer-64')?.direct, isTrue);
    });

    test('expires entries older than 30 minutes', () async {
      final h = _TestHarness();
      final w = await h.onNetwork();

      await w.rememberRoute(
        peerId: 'relay-peer',
        direct: false,
        streamType: 'TCP',
      );

      // Still valid right at the 30-minute boundary.
      h.advance(kRouteMemoryTtl);
      expect(w.lookupRouteHint('relay-peer')?.direct, isFalse);

      // Expired 1 second past the 30-minute TTL.
      h.advance(const Duration(seconds: 1));
      expect(w.lookupRouteHint('relay-peer'), isNull);
      expect(w.rememberedPeerCount, 0);
    });
  });

  group('dynamic relay-fallback-delay optimizer', () {
    test('kFastRelayFallbackDelaySec represents 300ms in Rust seconds unit', () {
      final parsedSeconds = double.parse(kFastRelayFallbackDelaySec);
      expect((parsedSeconds * 1000.0).round(), 300);
    });

    test('unknown peer leaves default delay untouched', () async {
      final h = _TestHarness();
      final w = await h.onNetwork();

      await w.prepareConnectForPeer('unknown-peer',
          attemptToken: w.nextAttemptToken());
      expect(h.localOptions[kOptionRelayFallbackDelay], isNull);
      expect(h.localOptionWrites, isEmpty);
      expect(w.managedRelayDelayValue, isNull);
    });

    test('direct peers, unknown peers and expired hints restore the default',
        () async {
      for (final nextPeer in ['direct-peer', 'new-peer', 'relay-peer']) {
        final h = _TestHarness();
        final w = await h.onNetwork();
        await w.rememberRoute(
            peerId: 'relay-peer', direct: false, streamType: 'TCP');
        await w.rememberRoute(
            peerId: 'direct-peer', direct: true, streamType: 'WebRTC');
        await w.prepareConnectForPeer('relay-peer',
            attemptToken: w.nextAttemptToken());
        expect(h.localOptions[kOptionRelayFallbackDelay],
            kFastRelayFallbackDelaySec);
        if (nextPeer == 'relay-peer') {
          h.advance(kRouteMemoryTtl + const Duration(seconds: 1));
          expect(w.lookupRouteHint(nextPeer), isNull);
        }
        await w.prepareConnectForPeer(nextPeer,
            attemptToken: w.nextAttemptToken());
        expect(h.localOptions[kOptionRelayFallbackDelay], '');
        expect(w.managedRelayDelayValue, isNull);
      }
    });

    test('direct connection success immediately restores active managed relay delay',
        () async {
      final h = _TestHarness();
      final w = await h.onNetwork();

      await w.rememberRoute(
        peerId: 'peer-a',
        direct: false,
        streamType: 'TCP',
      );
      final attempt = w.nextAttemptToken();
      await w.prepareConnectForPeer('peer-a', attemptToken: attempt);
      expect(h.localOptions[kOptionRelayFallbackDelay], kFastRelayFallbackDelaySec);

      // Peer actually succeeded over direct P2P -> immediately restore baseline.
      w.recordConnectionRoute(
        peerId: 'peer-a',
        attemptToken: attempt,
        direct: true,
        streamType: 'UDP',
      );
      await Future<void>.delayed(Duration.zero);
      expect(h.localOptions[kOptionRelayFallbackDelay], '');
      expect(w.managedRelayDelayValue, isNull);
    });

    test('network epoch change invalidates relay hint and restores managed delay',
        () async {
      final h = _TestHarness();
      final w = await h.onNetwork();

      await w.rememberRoute(
        peerId: 'relay-peer',
        direct: false,
        streamType: 'TCP',
      );
      await w.prepareConnectForPeer('relay-peer',
          attemptToken: w.nextAttemptToken());
      expect(h.localOptions[kOptionRelayFallbackDelay],
          kFastRelayFallbackDelaySec);

      await w.onNetworkEpochChanged(2);
      expect(h.localOptions[kOptionRelayFallbackDelay], '');
      expect(w.managedRelayDelayValue, isNull);
      expect(w.lookupRouteHint('relay-peer'), isNull);

      // Reconnecting on the new epoch treats peer as unknown (leaves '').
      await w.prepareConnectForPeer('relay-peer',
          attemptToken: w.nextAttemptToken());
      expect(h.localOptions[kOptionRelayFallbackDelay], '');
    });

    test('strictly preserves explicit user-configured delay across relay, direct, epoch, and restore',
        () async {
      final h = _TestHarness();
      h.localOptions[kOptionRelayFallbackDelay] = '1.5';
      final w = await h.onNetwork();

      await w.rememberRoute(
        peerId: 'relay-peer',
        direct: false,
        streamType: 'TCP',
      );
      await w.prepareConnectForPeer('relay-peer',
          attemptToken: w.nextAttemptToken());
      expect(h.localOptions[kOptionRelayFallbackDelay], '1.5');
      expect(h.localOptionWrites, isEmpty);

      await w.rememberRoute(
        peerId: 'direct-peer',
        direct: true,
        streamType: 'WebRTC',
      );
      await w.prepareConnectForPeer('direct-peer',
          attemptToken: w.nextAttemptToken());
      expect(h.localOptions[kOptionRelayFallbackDelay], '1.5');

      await w.onNetworkEpochChanged(3);
      expect(h.localOptions[kOptionRelayFallbackDelay], '1.5');

      await w.restoreManagedOptions();
      expect(h.localOptions[kOptionRelayFallbackDelay], '1.5');
      expect(h.localOptionWrites, isEmpty);
    });

    test('preserves user override even if user changes value while managed delay is active',
        () async {
      final h = _TestHarness();
      final w = await h.onNetwork();

      await w.rememberRoute(
        peerId: 'relay-peer',
        direct: false,
        streamType: 'TCP',
      );
      await w.prepareConnectForPeer('relay-peer',
          attemptToken: w.nextAttemptToken());
      expect(h.localOptions[kOptionRelayFallbackDelay],
          kFastRelayFallbackDelaySec);

      // User manually sets custom delay in settings while managed value was active.
      h.localOptions[kOptionRelayFallbackDelay] = '2.0';

      await w.onNetworkEpochChanged(1);
      expect(h.localOptions[kOptionRelayFallbackDelay], '2.0');

      await w.restoreManagedOptions();
      expect(h.localOptions[kOptionRelayFallbackDelay], '2.0');
    });

    test('forceRelay: true does not needlessly mutate option', () async {
      final h = _TestHarness();
      final w = await h.onNetwork();

      await w.rememberRoute(
        peerId: 'relay-peer',
        direct: false,
        streamType: 'TCP',
      );
      await w.prepareConnectForPeer('relay-peer',
          attemptToken: w.nextAttemptToken(), forceRelay: true);
      expect(h.localOptions[kOptionRelayFallbackDelay], isNull);
      expect(h.localOptionWrites, isEmpty);
    });

    test('policy-fixed option is never mutated', () async {
      final h = _TestHarness()..optionFixed = true;
      final w = await h.onNetwork();

      await w.rememberRoute(
        peerId: 'relay-peer',
        direct: false,
        streamType: 'TCP',
      );
      await w.prepareConnectForPeer('relay-peer',
          attemptToken: w.nextAttemptToken());
      expect(h.localOptionWrites, isEmpty);
      expect(w.managedRelayDelayValue, isNull);
    });

    test('recovers orphaned managed value after force-kill without clobbering user value',
        () async {
      // Case 1: Previous process was killed while holding the managed delay.
      final h1 = _TestHarness();
      h1.localOptions[kOptionRelayFallbackDelay] = kFastRelayFallbackDelaySec;
      h1.localOptions[kOptionMobileManagedRelayDelayMarker] =
          kFastRelayFallbackDelaySec;
      final w1 = h1.create();
      final owner1 = Object();

      w1.ensureStarted(owner: owner1);
      await Future<void>.delayed(Duration.zero);
      expect(h1.localOptions[kOptionRelayFallbackDelay], '');
      expect(h1.localOptions[kOptionMobileManagedRelayDelayMarker], '');
      w1.detachOwner(owner1);

      // Case 2: An explicit, unmarked value remains user-owned.
      final h2 = _TestHarness();
      h2.localOptions[kOptionRelayFallbackDelay] = kFastRelayFallbackDelaySec;
      final w2 = h2.create();
      final owner2 = Object();

      w2.ensureStarted(owner: owner2);
      await Future<void>.delayed(Duration.zero);
      expect(h2.localOptions[kOptionRelayFallbackDelay], kFastRelayFallbackDelaySec);
      await w2.restoreManagedOptions();
      expect(h2.localOptions[kOptionRelayFallbackDelay], kFastRelayFallbackDelaySec);
      w2.detachOwner(owner2);

      // Case 3: A stale marker remains after the user saved '1.2'.
      final h3 = _TestHarness();
      h3.localOptions[kOptionRelayFallbackDelay] = '1.2';
      h3.localOptions[kOptionMobileManagedRelayDelayMarker] =
          kFastRelayFallbackDelaySec;
      final w3 = h3.create();
      final owner3 = Object();

      w3.ensureStarted(owner: owner3);
      await Future<void>.delayed(Duration.zero);
      expect(h3.localOptions[kOptionRelayFallbackDelay], '1.2');
      expect(h3.localOptions[kOptionMobileManagedRelayDelayMarker], '');
      w3.detachOwner(owner3);
    });

    test('serializes overlapping async option writes without interleaving marker',
        () async {
      final writing = Completer<void>();
      final firstWriteGate = Completer<void>();
      var writeCount = 0;
      final h = _TestHarness();
      h.customSetLocalOption = (key, value) async {
        writeCount++;
        if (writeCount == 1) {
          writing.complete();
          await firstWriteGate.future;
        }
        h.localOptions[key] = value;
        h.localOptionWrites.add(MapEntry(key, value));
      };
      final w = await h.onNetwork();

      await w.rememberRoute(
        peerId: 'relay-peer',
        direct: false,
        streamType: 'TCP',
      );
      final setFuture = w.prepareConnectForPeer('relay-peer',
          attemptToken: w.nextAttemptToken());
      await writing.future;
      final restoreFuture = w.restoreManagedOptions();

      firstWriteGate.complete();
      await Future.wait([setFuture, restoreFuture]);

      expect(h.localOptions[kOptionRelayFallbackDelay], '');
      expect(h.localOptions[kOptionMobileManagedRelayDelayMarker], '');
      expect(
        h.localOptionWrites.map((e) => '${e.key}=${e.value}').toList(),
        [
          '$kOptionMobileManagedRelayDelayMarker=$kFastRelayFallbackDelaySec',
          '$kOptionRelayFallbackDelay=$kFastRelayFallbackDelaySec',
          '$kOptionRelayFallbackDelay=',
          '$kOptionMobileManagedRelayDelayMarker=',
        ],
      );
    });

    test('native start waits for the option write while DNS is still pending',
        () async {
      final h = _TestHarness();
      final dns = Completer<List<InternetAddress>>();
      h.customDnsLookup = (_) => dns.future;
      final w = h.create()..ensureStarted();
      await Future<void>.delayed(Duration.zero);
      expect(h.dnsCalls, hasLength(1));
      await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
      final writing = Completer<void>();
      final release = Completer<void>();
      h.customSetLocalOption = (key, value) async {
        if (key == kOptionRelayFallbackDelay && value.isNotEmpty) {
          writing.complete();
          await release.future;
        }
        h.localOptions[key] = value;
      };
      var started = false;
      final attempt = w.nextAttemptToken();
      final events = w
          .startAfterPreparation(
              w.prepareConnectForPeer('peer', attemptToken: attempt),
              attemptToken: attempt,
              isClosed: () => false,
              onRestoreFailed: () => fail('unexpected restore failure'),
              sessionStart: () {
                started = true;
                return Stream.value(h.localOptions[kOptionRelayFallbackDelay]);
              })
          .toList();
      await writing.future;
      expect(started, isFalse);
      release.complete();
      expect(await events, [kFastRelayFallbackDelaySec]);
      expect(dns.isCompleted, isFalse);
      dns.complete([InternetAddress.loopbackIPv4]);
      await w.warmup();
    });

    test(
        'a slow local write settles before start, and closing cancels the start',
        () async {
      for (final close in [true, false]) {
        final h = _TestHarness();
        final w = await h.onNetwork();
        await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
        final writing = Completer<void>();
        final release = Completer<void>();
        h.customSetLocalOption = (key, value) async {
          if (key == kOptionRelayFallbackDelay && value.isNotEmpty) {
            writing.complete();
            await release.future;
          }
          h.localOptions[key] = value;
        };
        var started = false;
        final attempt = w.nextAttemptToken();
        final events = w
            .startAfterPreparation(
                w.prepareConnectForPeer('peer', attemptToken: attempt),
                attemptToken: attempt,
                isClosed: () => false,
                onRestoreFailed: () => fail('unexpected restore failure'),
                sessionStart: () {
                  started = true;
                  return Stream.value(
                      h.localOptions[kOptionRelayFallbackDelay]);
                })
            .toList();
        await writing.future;
        if (close) {
          unawaited(w.onSessionClosed(attemptToken: attempt));
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 550));
        }
        expect(started, isFalse);
        release.complete();
        expect(await events, close ? isEmpty : [kFastRelayFallbackDelaySec]);
        await w.ensureRestoredBeforeNonDefaultSession(
            attemptToken: w.nextAttemptToken());
        expect(h.localOptions[kOptionRelayFallbackDelay], '');
      }
    });

    test(
        'slow network checks skip the optimization and still start the session',
        () async {
      final h = _TestHarness();
      final w = await h.onNetwork();
      await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
      final fingerprint = Completer<String?>();
      h.fingerprintProvider = () => fingerprint.future;
      w.didChangeAppLifecycleState(AppLifecycleState.resumed);
      w.didChangeAppLifecycleState(AppLifecycleState.resumed);
      final attempt = w.nextAttemptToken();
      final events = w.startAfterPreparation(
          w.prepareConnectForPeer('peer', attemptToken: attempt),
          attemptToken: attempt,
          isClosed: () => false,
          onRestoreFailed: () => fail('unexpected restore failure'),
          sessionStart: () =>
              Stream.value(h.localOptions[kOptionRelayFallbackDelay] ?? ''));
      expect(await events.toList(), ['']);
      expect(fingerprint.isCompleted, isFalse);
      fingerprint.complete(h.fingerprint);
      await w.syncNetworkState();
      expect(h.localOptionWrites, isEmpty);
    });

    test('a late cellular route preserves the current Wi-Fi relay hint',
        () async {
      final h = _TestHarness();
      final w = await h.onNetwork();
      final cellular = w.nextAttemptToken();
      await w.prepareConnectForPeer('peer', attemptToken: cellular);
      expect(w.networkEpoch, 0);
      h.fingerprint = 'wlan0=192.168.1.2';
      w.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await Future<void>.delayed(Duration.zero);
      expect(w.networkEpoch, 1);
      for (final direct in [false, true]) {
        await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
        expect(w.lookupRouteHint('peer')?.direct, false);
        final wifi = w.lookupRouteHint('peer');
        w.recordConnectionRoute(
            peerId: 'peer',
            attemptToken: cellular,
            direct: direct,
            streamType: 'TCP');
        expect(w.lookupRouteHint('peer'), same(wifi));
      }
      await w.prepareConnectForPeer('peer', attemptToken: w.nextAttemptToken());
      expect(h.localOptions[kOptionRelayFallbackDelay],
          kFastRelayFallbackDelaySec);
    });

    test('restart recovers snapshots before and after the delay write',
        () async {
      const marker = kOptionMobileManagedRelayDelayMarker;
      const delay = kOptionRelayFallbackDelay;
      final h = _TestHarness();
      final w = await h.onNetwork();
      await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
      final snapshots = <Map<String, String>>[];
      h.customSetLocalOption = (key, value) async {
        h.localOptions[key] = value;
        snapshots.add(Map.of(h.localOptions));
      };
      await w.prepareConnectForPeer('peer', attemptToken: w.nextAttemptToken());
      expect(snapshots, [
        {marker: kFastRelayFallbackDelaySec},
        {marker: kFastRelayFallbackDelaySec, delay: kFastRelayFallbackDelaySec}
      ]);
      for (final snapshot in snapshots) {
        final restarted = _TestHarness()..localOptions.addAll(snapshot);
        restarted.create().ensureStarted();
        await Future<void>.delayed(Duration.zero);
        expect(restarted.localOptions[marker], '');
        expect(restarted.localOptions[delay] ?? '', '');
      }
    });

    test('rejected or unconfirmed marker still starts with the default delay',
        () async {
      for (final throws in [true, false]) {
        final h = _TestHarness();
        final w = await h.onNetwork();
        await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
        h.customSetLocalOption = (key, value) async {
          h.localOptionWrites.add(MapEntry(key, value));
          if (throws) throw StateError('write unavailable');
        };
        final attempt = w.nextAttemptToken();
        final events = w.startAfterPreparation(
            w.prepareConnectForPeer('peer', attemptToken: attempt),
            attemptToken: attempt,
            isClosed: () => false,
            onRestoreFailed: () => fail('unexpected restore failure'),
            sessionStart: () =>
                Stream.value(h.localOptions[kOptionRelayFallbackDelay] ?? ''));
        expect(await events.toList(), ['']);
        expect(h.localOptionWrites.map((e) => e.key),
            [kOptionMobileManagedRelayDelayMarker]);
      }
    });

    test('an unrelated native start retries a verified failed restore',
        () async {
      for (final fileTransfer in [false, true]) {
        final h = _TestHarness();
        final w = await h.onNetwork();
        await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
        final original = w.nextAttemptToken();
        await w.prepareConnectForPeer('peer', attemptToken: original);
        var rejectedClears = fileTransfer ? 2 : 1;
        h.customSetLocalOption = (key, value) async {
          if (key == kOptionRelayFallbackDelay &&
              value.isEmpty &&
              rejectedClears > 0) {
            rejectedClears--;
            if (fileTransfer) throw StateError('transient restore failure');
            return;
          }
          h.localOptions[key] = value;
        };
        await w.onSessionClosed(attemptToken: original);
        expect(h.localOptions[kOptionRelayFallbackDelay],
            kFastRelayFallbackDelaySec);
        expect(h.localOptions[kOptionMobileManagedRelayDelayMarker],
            kFastRelayFallbackDelaySec);
        final next = w.nextAttemptToken();
        final preparation = fileTransfer
            ? w.ensureRestoredBeforeNonDefaultSession(attemptToken: next)
            : w.prepareConnectForPeer('unrelated', attemptToken: next);
        final events = w.startAfterPreparation(preparation,
            attemptToken: next,
            isClosed: () => false,
            onRestoreFailed: () => fail('unexpected restore failure'),
            sessionStart: () => Stream.value([
                  h.localOptions[kOptionRelayFallbackDelay],
                  h.localOptions[kOptionMobileManagedRelayDelayMarker],
                ]));
        expect(await events.single, ['', '']);
      }
    });

    for (final unreadable in [true, false]) {
      test(
          'restore failure is bounded when the managed delay is '
          '${unreadable ? "unreadable" : "still active"}', () async {
        final h = _TestHarness();
        final w = await h.onNetwork();
        final original = w.nextAttemptToken();
        await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
        await w.prepareConnectForPeer('peer', attemptToken: original);
        var rejectedClears = 0;
        h.customSetLocalOption = (key, value) async {
          if (key == kOptionRelayFallbackDelay && value.isEmpty) {
            rejectedClears++;
            throw StateError('restore rejected');
          }
          h.localOptions[key] = value;
        };
        await w.onSessionClosed(attemptToken: original);
        expect(rejectedClears, 1);
        if (unreadable) {
          h.customGetLocalOption =
              (_) => throw StateError('settings unavailable');
        }
        final next = w.nextAttemptToken();
        final errors = <String>[];
        final started = await w
            .startAfterPreparation(
                w.ensureRestoredBeforeNonDefaultSession(attemptToken: next),
                attemptToken: next,
                isClosed: () => false,
                onRestoreFailed: () => errors.add('restore'),
                sessionStart: () => Stream.value('started'))
            .toList();
        expect(started, isEmpty);
        expect(errors, ['restore']);
        expect(rejectedClears, unreadable ? 1 : 2 + kMaxRestoreRetries);
        expect(h.localOptions[kOptionRelayFallbackDelay],
            kFastRelayFallbackDelaySec);
        expect(h.localOptions[kOptionMobileManagedRelayDelayMarker],
            kFastRelayFallbackDelaySec);
      });
    }

    test('queued restore preserves a user save during an earlier write',
        () async {
      final h = _TestHarness();
      final w = await h.onNetwork();
      await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
      final writing = Completer<void>();
      final release = Completer<void>();
      h.customSetLocalOption = (key, value) async {
        h.localOptions[key] = value;
        if (key == kOptionRelayFallbackDelay &&
            value == kFastRelayFallbackDelaySec) {
          writing.complete();
          await release.future;
        }
      };
      final preparing =
          w.prepareConnectForPeer('peer', attemptToken: w.nextAttemptToken());
      await writing.future;
      final restoring = w.restoreManagedOptions();
      h.localOptions[kOptionRelayFallbackDelay] = '1.5';
      release.complete();
      await preparing;
      await restoring;
      expect(h.localOptions[kOptionRelayFallbackDelay], '1.5');
      expect(h.localOptions[kOptionMobileManagedRelayDelayMarker], '');
    });

    test('a settings save waits for an already dispatched restore', () async {
      for (final explicit in ['0.3', kFastRelayFallbackDelaySec]) {
        final h = _TestHarness();
        final w = await h.onNetwork();
        await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
        final attempt = w.nextAttemptToken();
        await w.prepareConnectForPeer('peer', attemptToken: attempt);
        final clearing = Completer<void>();
        final release = Completer<void>();
        h.customSetLocalOption = (key, value) async {
          if (key == kOptionRelayFallbackDelay && value.isEmpty) {
            clearing.complete();
            await release.future;
          }
          h.localOptions[key] = value;
        };
        final restore = w.onSessionClosed(attemptToken: attempt);
        await clearing.future;
        var saved = false;
        h.enabled = false; // The desktop settings writer also uses this queue.
        final save = w.runExplicitUserRelayDelaySave(() async {
          expect(h.localOptions[kOptionMobileManagedRelayDelayMarker], '');
          h.localOptions[kOptionRelayFallbackDelay] = explicit;
          saved = true;
        });
        await Future<void>.delayed(Duration.zero);
        expect(saved, isFalse);
        release.complete();
        await Future.wait([restore, save]);
        expect(h.localOptions[kOptionRelayFallbackDelay], explicit);
        expect(h.localOptions[kOptionMobileManagedRelayDelayMarker], '');
      }
    });

    test('external 0.3 survives transport completion and startup recovery',
        () async {
      for (final restart in [false, true]) {
        final h = _TestHarness();
        final w = await h.onNetwork();
        await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
        final attempt = w.nextAttemptToken();
        await w.prepareConnectForPeer('peer', attemptToken: attempt);
        expect(h.localOptions[kOptionMobileManagedRelayDelayMarker], '0.3001');
        h.localOptions[kOptionRelayFallbackDelay] = '0.3';
        if (restart) {
          h.create().ensureStarted();
        } else {
          w.recordConnectionRoute(
              peerId: 'peer',
              attemptToken: attempt,
              direct: false,
              streamType: 'TCP');
        }
        await Future<void>.delayed(Duration.zero);
        expect(h.localOptions[kOptionRelayFallbackDelay], '0.3');
        expect(h.localOptions[kOptionMobileManagedRelayDelayMarker], '');
      }
    });

    test('legacy ownership markers leave an ambiguous 0.3 user value intact',
        () async {
      final h = _TestHarness();
      h.localOptions[kOptionMobileManagedRelayDelayMarker] = '0.3';
      h.localOptions[kOptionRelayFallbackDelay] = '0.3';
      h.create().ensureStarted();
      await Future<void>.delayed(Duration.zero);
      expect(h.localOptions[kOptionRelayFallbackDelay], '0.3');
      expect(h.localOptions[kOptionMobileManagedRelayDelayMarker], '');
    });

    test('an unreadable marker permits an unrelated delay after restart',
        () async {
      for (final delay in ['', '2.0']) {
        final h = _TestHarness();
        h.customGetLocalOption = (key) => key == kOptionRelayFallbackDelay
            ? delay
            : throw StateError('marker unavailable');
        final w = h.create()..ensureStarted();
        final token = w.nextAttemptToken();
        final started = await w
            .startAfterPreparation(
                w.ensureRestoredBeforeNonDefaultSession(attemptToken: token),
                attemptToken: token,
                isClosed: () => false,
                onRestoreFailed: () =>
                    fail('unknown marker blocked a user delay'),
                sessionStart: () => Stream.value('started'))
            .single;
        expect(started, 'started');
        expect(h.localOptionWrites, isEmpty);
      }
    });

    test('a fixed managed delay with a recovery marker permits native start',
        () async {
      final h = _TestHarness()..optionFixed = true;
      h.localOptions[kOptionRelayFallbackDelay] = kFastRelayFallbackDelaySec;
      h.localOptions[kOptionMobileManagedRelayDelayMarker] =
          kFastRelayFallbackDelaySec;
      final w = h.create()..ensureStarted();
      final token = w.nextAttemptToken();
      final started = await w
          .startAfterPreparation(
              w.ensureRestoredBeforeNonDefaultSession(attemptToken: token),
              attemptToken: token,
              isClosed: () => false,
              onRestoreFailed: () => fail('policy blocked the session'),
              sessionStart: () =>
                  Stream.value(h.localOptions[kOptionRelayFallbackDelay]))
          .single;
      expect(started, kFastRelayFallbackDelaySec);
      expect(h.localOptionWrites, isEmpty);
    });

    for (final failedRead in ['delay', 'marker', 'policy']) {
      test('throwing $failedRead read prevents mutation and allows recovery',
          () async {
        final h = _TestHarness();
        h.localOptions[kOptionMobileManagedRelayDelayMarker] =
            kFastRelayFallbackDelaySec;
        h.localOptions[kOptionRelayFallbackDelay] = kFastRelayFallbackDelaySec;
        if (failedRead == 'policy') {
          h.customIsOptionFixed = (_) => throw StateError('policy unavailable');
        } else {
          final failedKey = failedRead == 'delay'
              ? kOptionRelayFallbackDelay
              : kOptionMobileManagedRelayDelayMarker;
          h.customGetLocalOption = (key) => key == failedKey
              ? throw StateError('read unavailable')
              : h.localOptions[key];
        }
        final w = h.create()..ensureStarted();
        final token = w.nextAttemptToken();
        var restoreFailures = 0;
        final starts = await w
            .startAfterPreparation(
                w.ensureRestoredBeforeNonDefaultSession(attemptToken: token),
                attemptToken: token,
                isClosed: () => false,
                onRestoreFailed: () => restoreFailures++,
                sessionStart: () => Stream.value('started'))
            .toList();
        expect(restoreFailures, 1);
        expect(starts, isEmpty);
        expect(h.localOptionWrites, isEmpty);
        expect(h.localOptions[kOptionMobileManagedRelayDelayMarker],
            kFastRelayFallbackDelaySec);
        h.customGetLocalOption = null;
        h.customIsOptionFixed = null;
        await w.ensureRestoredBeforeNonDefaultSession(
            attemptToken: w.nextAttemptToken());
        expect(h.localOptions[kOptionRelayFallbackDelay], '');
        expect(h.localOptions[kOptionMobileManagedRelayDelayMarker], '');
      });
    }

    testWidgets(
        'native registration survives a delayed camera close, a canceled start and a rejected add',
        (tester) async {
      final wasMobile = app.isMobile;
      final wasTest = app.isTest;
      addTearDown(() {
        app.isMobile = wasMobile;
        app.isTest = wasTest;
      });
      app.isMobile = true;
      app.isTest = true;
      final camera = _NativeSessionBinding()..rejectRegistration = false;
      platformFFI.setBindingForTesting(camera);
      await tester.pumpWidget(
          MaterialApp(navigatorKey: app.globalKey, home: const Scaffold()));
      await _checkCameraCloseDuringCanvasSave(tester, camera);
      final native = _NativeSessionBinding();
      platformFFI.setBindingForTesting(native);
      final ffi = FFI(null);
      final sid = ffi.sessionId;
      native.rejectRegistration = false;
      ffi.start('A');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(native.calls, ['add:$sid:A', 'start:$sid:A']);
      native.calls.clear();
      native.rejectRegistration = true;
      unawaited(ffi.closeRegisteredNativeSession(ffi.warmupAttemptToken,
          () => closeMobileRemoteSession(sid, lockOnClose: true)));
      ffi.start('popped', isFileTransfer: true);
      final popped = ffi.warmupAttemptToken;
      await tester.pump();
      expect(ffi.isNativeAttemptRegistered(popped), isFalse);
      await ffi.closeRegisteredNativeSession(
          popped, () => closeMobileRemoteSession(sid, lockOnClose: false));
      await ffi.closeAttempt(attemptToken: popped);
      ffi.start('B', isFileTransfer: true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 179));
      expect(native.calls, ['lock:$sid']);
      await tester.pump(const Duration(milliseconds: 1));
      expect(native.calls, ['lock:$sid', 'close:$sid']);
      native.closed.complete();
      await tester.pumpAndSettle();
      expect(native.calls, ['lock:$sid', 'close:$sid', 'add:$sid:B']);
      expect(find.text('Registration rejected'), findsOneWidget);
      native.rejectRegistration = false;
      native.unreadableOptions = true;
      await tester.tap(find.text('Reconnect'));
      await tester.pump();
      for (var retry = 0; retry < kMaxRestoreRetries; retry++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      await tester.pumpAndSettle();
      expect(
          find.text('Could not restore local connection settings. Please try again.'),
          findsOneWidget);
      expect(native.calls, ['lock:$sid', 'close:$sid', 'add:$sid:B']);
      native.unreadableOptions = false;
      await tester.tap(find.text('Reconnect'));
      await tester.pumpAndSettle();
      expect(native.calls.sublist(3), ['add:$sid:B', 'start:$sid:B']);
    });

    test('late close of A allows B to start with the same native session ID',
        () async {
      final h = _TestHarness();
      final w = await h.onNetwork();
      const nativeSessionId = 'shared-mobile-id';
      final starts = <String>[];
      final oldStream = StreamController<void>();
      final startedA = Completer<void>();
      final a = w.nextAttemptToken();
      await w.rememberRoute(peerId: 'peer', direct: false, streamType: 'TCP');
      final old = w
          .startAfterPreparation(
              w.prepareConnectForPeer('peer', attemptToken: a),
              attemptToken: a,
              isClosed: () => false,
              onRestoreFailed: () => fail('unexpected restore failure'),
              sessionStart: () {
                starts.add(nativeSessionId);
                startedA.complete();
                return oldStream.stream;
              })
          .drain<void>();
      await startedA.future;

      final clearing = Completer<void>();
      final release = Completer<void>();
      h.customSetLocalOption = (key, value) async {
        if (key == kOptionRelayFallbackDelay && value.isEmpty) {
          clearing.complete();
          await release.future;
        }
        h.localOptions[key] = value;
      };
      w.recordConnectionRoute(
          peerId: 'peer', direct: false, streamType: 'TCP', attemptToken: a);
      await clearing.future;
      final b = w.nextAttemptToken();
      expect(b, greaterThan(a));
      final next = w
          .startAfterPreparation(
              w.ensureRestoredBeforeNonDefaultSession(attemptToken: b),
              attemptToken: b,
              isClosed: () => false,
              onRestoreFailed: () => fail('unexpected restore failure'),
              sessionStart: () {
                starts.add(nativeSessionId);
                return Stream.value(h.localOptions[kOptionRelayFallbackDelay]);
              })
          .single;
      await Future<void>.delayed(Duration.zero);
      final closeA = w.onSessionClosed(attemptToken: a);
      await oldStream.close();
      await old;
      expect(starts, [nativeSessionId]);
      release.complete();
      expect(await next, '');
      await closeA;
      expect(starts, [nativeSessionId, nativeSessionId]);
    });

    test('in-place direct reconnect replaces the live attempt’s relay hint',
        () async {
      final h = _TestHarness();
      final w = await h.onNetwork();
      final a = w.nextAttemptToken();
      await w.prepareConnectForPeer('peer', attemptToken: a);
      w.recordConnectionRoute(
          peerId: 'peer', attemptToken: a, direct: false, streamType: 'TCP');
      expect(w.lookupRouteHint('peer')?.direct, isFalse);
      w.recordConnectionRoute(
          peerId: 'peer', attemptToken: a, direct: true, streamType: 'UDP');
      expect(w.lookupRouteHint('peer')?.direct, isTrue);
      await w.onSessionClosed(attemptToken: a);
      await w.prepareConnectForPeer('peer', attemptToken: w.nextAttemptToken());
      expect(h.localOptions[kOptionRelayFallbackDelay] ?? '', '');
      expect(h.localOptionWrites, isEmpty);
    });

    test('AppLifecycleState.detached restores managed relay delay', () async {
      final h = _TestHarness();
      final w = await h.onNetwork();

      await w.rememberRoute(
        peerId: 'relay-peer',
        direct: false,
        streamType: 'TCP',
      );
      await w.prepareConnectForPeer('relay-peer',
          attemptToken: w.nextAttemptToken());
      expect(h.localOptions[kOptionRelayFallbackDelay],
          kFastRelayFallbackDelaySec);

      w.didChangeAppLifecycleState(AppLifecycleState.detached);
      await Future<void>.delayed(Duration.zero);
      expect(h.localOptions[kOptionRelayFallbackDelay], '');
      expect(w.managedRelayDelayValue, isNull);
    });
  });
}
