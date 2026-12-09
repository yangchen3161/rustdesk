import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart'
    show DesktopType, desktopType, gFFI, initGlobalFFI, isTest;
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/ab_model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';

String _jsonReply(Object body, {int status = 200}) => jsonEncode({
      'status_code': status,
      'headers': <String, String>{},
      'body': jsonEncode(body),
    });

String _okEmptyReply() => jsonEncode({
      'status_code': 200,
      'headers': <String, String>{},
      'body': '',
    });

String _pageReply(List<Map<String, dynamic>> data) =>
    _jsonReply({'total': data.length, 'data': data});

class _RecordedHttpRequest {
  final Uri uri;
  final String method;
  final String? body;

  _RecordedHttpRequest(this.uri, this.method, this.body);
}

class _PasswordSyncBinding extends Fake implements RustdeskImpl {
  String token = 'sync-session-token';
  String abCache = '';
  int abSaves = 0;
  List<String> favorites = [];
  List<Map<String, dynamic>> recentPeersForAb = [];
  Map<String, String> peerSyncJsonById = {};
  Map<String, String> peerAliasById = {};
  final List<_RecordedHttpRequest> requests = [];
  final List<(String, String)> commonSetCalls = [];
  final List<String> forgottenPasswordIds = [];
  final Map<String, String> localFlutterOptions = {};
  Future<String?> Function(_RecordedHttpRequest req)? onHttpStatus;
  final Map<String, _RecordedHttpRequest> _lastRequestByUrl = {};

  void resetTracking() {
    requests.clear();
    commonSetCalls.clear();
    forgottenPasswordIds.clear();
    _lastRequestByUrl.clear();
    abSaves = 0;
  }

  @override
  bool isDisableAb({dynamic hint}) => false;

  @override
  bool isDisableAccount({dynamic hint}) => false;

  @override
  bool isDisableGroupPanel({dynamic hint}) => false;

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  String currentAbNameOption = '';

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) {
    if (k == kOptionCurrentAbName) return currentAbNameOption;
    return localFlutterOptions[k] ?? '';
  }

  @override
  Future<void> setLocalFlutterOption(
      {required String k, required String v, dynamic hint}) async {
    localFlutterOptions[k] = v;
  }

  @override
  Future<void> mainForgetPassword({required String id, dynamic hint}) async {
    forgottenPasswordIds.add(id);
  }

  @override
  String mainGetLocalOption({required String key, dynamic hint}) {
    if (key == 'access_token') return token;
    return 'Y';
  }

  @override
  Future<String> mainGetApiServer({dynamic hint}) async => 'https://ab.test';

  @override
  Future<List<String>> mainGetFav({dynamic hint}) async => favorites.toList();

  @override
  Future<String> mainLoadRecentPeersForAb(
      {required String filter, dynamic hint}) async {
    final filterIds = (jsonDecode(filter) as List<dynamic>)
        .map((e) => e.toString())
        .toSet();
    final filtered = filterIds.isEmpty
        ? recentPeersForAb
        : recentPeersForAb
            .where((p) => filterIds.contains(p['id']?.toString()))
            .toList();
    return jsonEncode(filtered);
  }

  @override
  String mainGetPeerSync({required String id, dynamic hint}) =>
      peerSyncJsonById[id] ?? '';

  @override
  Future<String> mainGetPeerOption(
          {required String id, required String key, dynamic hint}) async =>
      key == 'alias' ? (peerAliasById[id] ?? '') : '';

  @override
  Future<void> mainSaveAb({required String json, dynamic hint}) async {
    abCache = json;
    abSaves++;
  }

  @override
  Future<String> mainLoadAb({dynamic hint}) async => abCache;

  @override
  Future<void> mainClearAb({dynamic hint}) async {
    abCache = '';
  }

  @override
  Future<void> mainSetCommon(
      {required String key, required String value, dynamic hint}) async {
    commonSetCalls.add((key, value));
  }

  @override
  Future<void> mainHttpRequest({
    required String url,
    required String method,
    String? body,
    required String header,
    dynamic hint,
  }) async {
    final req =
        _RecordedHttpRequest(Uri.parse(url), method.toUpperCase(), body);
    requests.add(req);
    _lastRequestByUrl[url] = req;
  }

  @override
  Future<String?> mainGetHttpStatus({required String url, dynamic hint}) async {
    final req = _lastRequestByUrl[url] ??
        _RecordedHttpRequest(Uri.parse(url), 'GET', null);
    if (onHttpStatus != null) {
      return await onHttpStatus!(req);
    }
    return _okEmptyReply();
  }
}

void main() {
  late _PasswordSyncBinding binding;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    binding = _PasswordSyncBinding();
    platformFFI.setBindingForTesting(binding);
    isTest = true;
    await initGlobalFFI();
  });

  setUp(() async {
    binding.token = 'sync-session-token';
    binding.abCache = '';
    binding.currentAbNameOption = '';
    binding.localFlutterOptions.clear();
    binding.favorites = [];
    binding.recentPeersForAb = [];
    binding.peerSyncJsonById = {};
    binding.peerAliasById = {};
    binding.onHttpStatus = null;
    binding.resetTracking();
    gFFI.userModel.userName.value = 'alice';
    gFFI.recentPeersModel.peers = [];
    gFFI.favoritePeersModel.peers = [];
    await gFFI.abModel.reset();
    binding.resetTracking();
  });

  group('Ab.syncFromRecent password authority', () {
    test(
        'never overwrites non-empty cloud hash but migrates empty cloud hash once',
        () async {
      final ab = Ab(
        AbProfile('personal-guid', 'My address book', 'alice', null, 1, null),
        true,
      );
      ab.peers.value = [
        Peer.fromJson({
          'id': 'peer-cloud-owned',
          'hash': 'cloud-authoritative-hash',
          'hostname': 'old-host',
        }),
        Peer.fromJson({
          'id': 'peer-needs-initial-hash',
          'hash': '',
          'hostname': 'workstation',
        }),
      ];

      binding.onHttpStatus = (req) async => _okEmptyReply();

      await ab.syncFromRecent([
        Peer.fromJson({
          'id': 'peer-cloud-owned',
          'hash': 'stale-local-hash',
          'hostname': 'new-host',
        }),
        Peer.fromJson({
          'id': 'peer-needs-initial-hash',
          'hash': 'local-initial-hash',
          'hostname': 'workstation',
        }),
      ]);

      final putReqs = binding.requests
          .where((r) => r.method == 'PUT' && r.uri.path == '/api/ab/peer/update/personal-guid')
          .toList();
      expect(putReqs, hasLength(2));

      final cloudOwnedBody =
          jsonDecode(putReqs[0].body!) as Map<String, dynamic>;
      expect(cloudOwnedBody['id'], 'peer-cloud-owned');
      expect(cloudOwnedBody['hostname'], 'new-host');
      expect(cloudOwnedBody.containsKey('hash'), isFalse);
      expect(ab.peers[0].hash, 'cloud-authoritative-hash');

      final initialHashBody =
          jsonDecode(putReqs[1].body!) as Map<String, dynamic>;
      expect(initialHashBody['id'], 'peer-needs-initial-hash');
      expect(initialHashBody['hash'], 'local-initial-hash');
      expect(ab.peers[1].hash, 'local-initial-hash');
      expect(binding.abSaves, greaterThanOrEqualTo(1));
    });

    test('does not mutate peer hash locally if update request fails', () async {
      final ab = Ab(
        AbProfile('personal-guid', 'My address book', 'alice', null, 1, null),
        true,
      );
      ab.peers.value = [
        Peer.fromJson({'id': 'peer-fail', 'hash': ''}),
      ];
      binding.onHttpStatus =
          (req) async => _jsonReply({'error': 'server busy'}, status: 503);

      await ab.syncFromRecent([
        Peer.fromJson({'id': 'peer-fail', 'hash': 'local-hash'}),
      ]);

      expect(ab.peers.single.hash, isEmpty);
      expect(binding.abSaves, 0);
    });
  });

  group('changePersonalHashPassword auto-enroll and update', () {
    test(
        'enrolls missing pre-login peer with local metadata via /api/ab/peer/add and saves cache',
        () async {
      final ab = Ab(
        AbProfile('personal-guid', 'My address book', 'alice', null, 1, null),
        true,
      );
      gFFI.recentPeersModel.peers = [
        Peer.fromJson({
          'id': 'prelogin-100',
          'username': 'dev',
          'hostname': 'mac-studio',
          'platform': 'Mac OS',
          'alias': 'Studio Box',
        }),
      ];
      binding.onHttpStatus = (req) async => _okEmptyReply();

      final ok =
          await ab.changePersonalHashPassword('prelogin-100', 'fresh-hash-100');
      expect(ok, isTrue);

      final addReq = binding.requests.singleWhere((r) =>
          r.method == 'POST' && r.uri.path == '/api/ab/peer/add/personal-guid');
      final body = jsonDecode(addReq.body!) as Map<String, dynamic>;
      expect(body['id'], 'prelogin-100');
      expect(body['hash'], 'fresh-hash-100');
      expect(body['username'], 'dev');
      expect(body['hostname'], 'mac-studio');
      expect(body['platform'], 'Mac OS');
      expect(body['alias'], 'Studio Box');

      expect(ab.peers.map((p) => p.id), ['prelogin-100']);
      expect(ab.peers.single.hash, 'fresh-hash-100');
      expect(binding.abSaves, greaterThanOrEqualTo(1));
      final saved = jsonDecode(binding.abCache) as Map<String, dynamic>;
      final savedPeers =
          (saved['ab_entries'] as List).single['peers'] as List;
      expect(savedPeers.single['id'], 'prelogin-100');
      expect(savedPeers.single['hash'], 'fresh-hash-100');
    });

    test('enrolls missing peer with minimal id when no local metadata exists',
        () async {
      final ab = Ab(
        AbProfile('personal-guid', 'My address book', 'alice', null, 1, null),
        true,
      );
      binding.onHttpStatus = (req) async => _okEmptyReply();

      final ok =
          await ab.changePersonalHashPassword('bare-peer-200', 'bare-hash-200');
      expect(ok, isTrue);

      final addReq = binding.requests.singleWhere((r) =>
          r.method == 'POST' && r.uri.path == '/api/ab/peer/add/personal-guid');
      final body = jsonDecode(addReq.body!) as Map<String, dynamic>;
      expect(body['id'], 'bare-peer-200');
      expect(body['hash'], 'bare-hash-200');
      expect(ab.peers.single.id, 'bare-peer-200');
      expect(ab.peers.single.hash, 'bare-hash-200');
      expect(binding.abSaves, greaterThanOrEqualTo(1));
    });

    test('updates existing personal peer via /api/ab/peer/update and ignores shared AB',
        () async {
      final personalAb = Ab(
        AbProfile('personal-guid', 'My address book', 'alice', null, 1, null),
        true,
      );
      personalAb.peers.value = [
        Peer.fromJson({'id': 'existing-300', 'hash': 'old-hash'}),
      ];
      final sharedAb = Ab(
        AbProfile('shared-guid', 'Team', 'owner', null, 2, null),
        false,
      );
      binding.onHttpStatus = (req) async => _okEmptyReply();

      expect(
          await sharedAb.changePersonalHashPassword('existing-300', 'nope'),
          isFalse);
      expect(binding.requests, isEmpty);

      expect(
          await personalAb.changePersonalHashPassword(
              'existing-300', 'new-hash-300'),
          isTrue);
      final putReq = binding.requests.singleWhere((r) =>
          r.method == 'PUT' &&
          r.uri.path == '/api/ab/peer/update/personal-guid');
      expect(jsonDecode(putReq.body!),
          {'id': 'existing-300', 'hash': 'new-hash-300'});
      expect(personalAb.peers.single.hash, 'new-hash-300');
      expect(binding.abSaves, greaterThanOrEqualTo(1));
    });
  });

  group('Initial Personal AB pull migration and pull-to-local sync', () {
    test(
        'migrates missing pre-login recent/fav peers, preserves cloud hashes, persists AB cache, and syncs hashes to local',
        () async {
      binding.recentPeersForAb = [
        {
          'id': 'cloud-existing',
          'username': 'old-user',
          'hostname': 'cloud-host',
          'platform': 'Windows',
          'alias': 'Old Local Alias',
          'hash': 'stale-local-hash',
        },
        {
          'id': 'prelogin-recent',
          'username': 'alice',
          'hostname': 'mini',
          'platform': 'Mac OS',
          'alias': 'My Mini',
          'hash': 'prelogin-hash',
        },
        {
          'id': 'shared-team-peer',
          'username': 'team',
          'hostname': 'team-box',
          'platform': 'Linux',
          'alias': '',
          'hash': '',
        },
      ];
      binding.favorites = ['prelogin-fav'];
      binding.peerAliasById = {'prelogin-fav': 'Pinned Server'};
      gFFI.recentPeersModel.peers = [
        Peer.fromJson({'id': 'cloud-existing', 'hash': 'stale-local-hash'}),
      ];

      final cloudPeers = <Map<String, dynamic>>[
        {
          'id': 'cloud-existing',
          'username': 'alice',
          'hostname': 'cloud-host',
          'platform': 'Windows',
          'alias': 'Cloud Alias',
          'hash': 'cloud-latest-hash',
        },
        {
          'id': 'cloud-no-pass',
          'username': 'bob',
          'hostname': 'no-pass-host',
          'platform': 'Linux',
          'alias': '',
          'hash': '',
        },
      ];

      binding.onHttpStatus = (req) async {
        switch (req.uri.path) {
          case '/api/ab/personal':
            return _jsonReply({'guid': 'personal-guid'});
          case '/api/ab/settings':
            return _jsonReply({'max_peer_one_ab': 20});
          case '/api/ab/shared/profiles':
            return _pageReply([
              {'guid': 'team-guid', 'name': 'Team'}
            ]);
          case '/api/ab/peers':
            if (req.uri.queryParameters['ab'] == 'personal-guid') {
              return _pageReply(cloudPeers);
            }
            return _pageReply([
              {'id': 'shared-team-peer', 'password': 'team-shared-password'}
            ]);
          case '/api/ab/peer/add/personal-guid':
            return _okEmptyReply();
          default:
            return _jsonReply([]);
        }
      };

      // Select Team first so shared peers are pulled alongside Personal AB during initial login pull.
      binding.currentAbNameOption = 'Team';
      await gFFI.abModel.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);

      // Initial pull stages pre-login peers for explicit user confirmation instead of silently uploading them.
      expect(
          binding.requests
              .where((r) => r.uri.path == '/api/ab/peer/add/personal-guid'),
          isEmpty);
      expect(
          gFFI.abModel.pendingPreLoginSyncPeers.map((e) => e.id).toList(),
          ['prelogin-recent', 'prelogin-fav']);

      // User confirms sync -> uploads ONLY missing pre-login peers, never cloud-existing or shared-team-peer.
      final synced = await gFFI.abModel.syncPendingPreLoginPeersToAccount();
      expect(synced, 2);
      expect(gFFI.abModel.pendingPreLoginSyncPeers, isEmpty);
      final addReqs = binding.requests
          .where((r) =>
              r.method == 'POST' &&
              r.uri.path == '/api/ab/peer/add/personal-guid')
          .map((r) => jsonDecode(r.body!) as Map<String, dynamic>)
          .toList();
      expect(addReqs.map((e) => e['id']).toList(),
          ['prelogin-recent', 'prelogin-fav']);
      expect(addReqs[0]['alias'], 'My Mini');
      expect(addReqs[0]['hash'], 'prelogin-hash');
      expect(addReqs[1]['alias'], 'Pinned Server');
      expect(addReqs[1].containsKey('hash'), isFalse);

      // Cloud peer was NEVER overwritten with stale local hash.
      final putReqs = binding.requests.where((r) => r.method == 'PUT').toList();
      expect(putReqs, isEmpty);
      final personalAb = gFFI.abModel.addressbooks['My address book']!;
      expect(
          personalAb.peers
              .singleWhere((p) => p.id == 'cloud-existing')
              .hash,
          'cloud-latest-hash');

      // Pull-to-local sync fired ONLY for peers with non-empty cloud hash.
      final hashSyncCalls = binding.commonSetCalls
          .where((c) => c.$1 == kCommonSyncPeerHashPassword)
          .map((c) => jsonDecode(c.$2) as Map<String, dynamic>)
          .toList();
      expect(hashSyncCalls, [
        {'id': 'cloud-existing', 'hash': 'cloud-latest-hash'},
      ]);
      // In-memory recent peer hash was also updated to the cloud hash.
      expect(gFFI.recentPeersModel.peers.single.hash, 'cloud-latest-hash');

      // AB cache was persisted via mainSaveAb with cloud + migrated peers.
      expect(binding.abSaves, greaterThanOrEqualTo(1));
      final cachedEntries =
          jsonDecode(binding.abCache)['ab_entries'] as List<dynamic>;
      final cachedPersonal =
          cachedEntries.singleWhere((e) => e['guid'] == 'personal-guid');
      final cachedPeerIds = (cachedPersonal['peers'] as List<dynamic>)
          .map((e) => e['id'])
          .toSet();
      expect(cachedPeerIds,
          containsAll(['cloud-existing', 'cloud-no-pass', 'prelogin-recent', 'prelogin-fav']));
      expect(cachedPeerIds.contains('shared-team-peer'), isFalse);

      // A second pull in the same session must not re-upload pre-login peers.
      binding.requests.clear();
      await gFFI.abModel.pullAb(force: ForcePullAb.current, quiet: true);
      expect(
          binding.requests
              .where((r) => r.uri.path == '/api/ab/peer/add/personal-guid'),
          isEmpty);
    });
  });

  group('Desktop remote-window password sync forwarding', () {
    test(
        'forwards sync_peer_hash_password_to_personal_ab from remote window to WindowType.Main and updates Personal AB',
        () async {
      final originalDesktopType = desktopType;
      const channel = MethodChannel('mixin.one/flutter_multi_window_channel');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final forwardedCalls = <(int, String, dynamic)>[];

      final cloudPeers = <Map<String, dynamic>>[];
      binding.onHttpStatus = (req) async {
        switch (req.uri.path) {
          case '/api/ab/personal':
            return _jsonReply({'guid': 'personal-guid'});
          case '/api/ab/settings':
            return _jsonReply({'max_peer_one_ab': 20});
          case '/api/ab/shared/profiles':
            return _pageReply([]);
          case '/api/ab/peers':
            return _pageReply(cloudPeers);
          case '/api/ab/peer/add/personal-guid':
            final payload = jsonDecode(req.body!) as Map<String, dynamic>;
            cloudPeers.add(payload);
            return _okEmptyReply();
          default:
            return _jsonReply([]);
        }
      };

      // Initialize Personal AB in Main window context first.
      desktopType = DesktopType.main;
      // Select Team first so shared peers are pulled alongside Personal AB during initial login pull.
      binding.currentAbNameOption = 'Team';
      await gFFI.abModel.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
      binding.resetTracking();

      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == kWindowEventSyncPeerHashPassword) {
          final rawArgs = call.arguments as Map;
          final targetWindowId = rawArgs['targetWindowId'] as int;
          final innerArgs = rawArgs['arguments'];
          forwardedCalls.add((targetWindowId, call.method, innerArgs));
          // Simulate WindowType.Main handling the forwarded method call.
          return await handleSyncPeerHashPasswordWindowCall(innerArgs);
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        desktopType = originalDesktopType;
      });

      // Switch to desktop remote session window and emit the Rust event.
      desktopType = DesktopType.remote;
      final listener =
          gFFI.ffiModel.startEventListener(gFFI.sessionId, 'remote-peer-99');
      await listener({
        'name': 'sync_peer_hash_password_to_personal_ab',
        'id': 'remote-peer-99',
        'hash': 'remote-window-hash-99',
      });
      // Allow unawaited forwarding microtasks and HTTP round-trip to complete.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(forwardedCalls, hasLength(1));
      expect(forwardedCalls.single.$1, kMainWindowId);
      expect(forwardedCalls.single.$2, kWindowEventSyncPeerHashPassword);
      expect(forwardedCalls.single.$3, {
        'id': 'remote-peer-99',
        'hash': 'remote-window-hash-99',
      });

      final addReq = binding.requests.singleWhere((r) =>
          r.method == 'POST' && r.uri.path == '/api/ab/peer/add/personal-guid');
      final body = jsonDecode(addReq.body!) as Map<String, dynamic>;
      expect(body['id'], 'remote-peer-99');
      expect(body['hash'], 'remote-window-hash-99');
      expect(
          gFFI.abModel.addressbooks['My address book']!.peers
              .singleWhere((p) => p.id == 'remote-peer-99')
              .hash,
          'remote-window-hash-99');
      expect(binding.abSaves, greaterThanOrEqualTo(1));
    });
  });

  group('Cross-account local peer migration isolation', () {
    test(
        'migrates anonymous -> Account A and Account A -> Account A re-login, but skips Account A -> logout -> Account B',
        () async {
      final cloudPeersByToken = <String, List<Map<String, dynamic>>>{
        'tok-alice-1': [],
        'tok-alice-2': [],
        'tok-bob-1': [],
      };
      binding.onHttpStatus = (req) async {
        final curTok = binding.token;
        switch (req.uri.path) {
          case '/api/ab/personal':
            return _jsonReply({'guid': 'personal-$curTok'});
          case '/api/ab/settings':
            return _jsonReply({'max_peer_one_ab': 20});
          case '/api/ab/shared/profiles':
            return _pageReply([]);
          case '/api/ab/peers':
            return _pageReply(cloudPeersByToken[curTok] ?? const []);
          case '/api/ab/peer/add/personal-tok-alice-1':
          case '/api/ab/peer/add/personal-tok-alice-2':
          case '/api/ab/peer/add/personal-tok-bob-1':
            final payload = jsonDecode(req.body!) as Map<String, dynamic>;
            cloudPeersByToken[curTok]!.add(payload);
            return _okEmptyReply();
          default:
            return _jsonReply([]);
        }
      };

      // 1. Anonymous pre-login -> Account A (alice) first login: stages pending peer, syncs on confirm.
      binding.token = 'tok-alice-1';
      gFFI.userModel.userName.value = 'alice';
      binding.recentPeersForAb = [
        {
          'id': 'alice-prelogin',
          'alias': 'Alice Prelogin',
          'hash': 'alice-prelogin-hash',
        },
      ];
      await gFFI.abModel.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
      expect(gFFI.abModel.pendingPreLoginSyncPeers.map((e) => e.id).toList(),
          ['alice-prelogin']);
      expect(
          binding.requests
              .where((r) => r.method == 'POST' && r.uri.path.contains('/peer/add/')),
          isEmpty);
      expect(await gFFI.abModel.syncPendingPreLoginPeersToAccount(), 1);
      expect(
          binding.requests
              .where((r) => r.method == 'POST' && r.uri.path.contains('/peer/add/'))
              .map((r) => (jsonDecode(r.body!) as Map)['id'])
              .toList(),
          ['alice-prelogin']);
      expect(binding.localFlutterOptions[kOptionLastPersonalAbOwner],
          'https://ab.test|alice');

      // 2. Account A logs out -> last owner MUST persist across reset().
      await gFFI.abModel.reset();
      expect(binding.localFlutterOptions[kOptionLastPersonalAbOwner],
          'https://ab.test|alice');
      binding.resetTracking();

      // 3. Same Account A (alice) re-logs in with another local peer -> stages only new peer, syncs on confirm.
      binding.token = 'tok-alice-2';
      gFFI.userModel.userName.value = 'alice';
      cloudPeersByToken['tok-alice-2'] = [
        {
          'id': 'alice-prelogin',
          'alias': 'Alice Prelogin',
          'hash': 'alice-prelogin-hash',
        },
      ];
      binding.recentPeersForAb = [
        {
          'id': 'alice-prelogin',
          'alias': 'Alice Prelogin',
          'hash': 'alice-prelogin-hash',
        },
        {
          'id': 'alice-relogin',
          'alias': 'Alice Relogin',
          'hash': 'alice-relogin-hash',
        },
      ];
      await gFFI.abModel.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
      expect(gFFI.abModel.pendingPreLoginSyncPeers.map((e) => e.id).toList(),
          ['alice-relogin']);
      expect(await gFFI.abModel.syncPendingPreLoginPeersToAccount(), 1);
      expect(
          binding.requests
              .where((r) => r.method == 'POST' && r.uri.path.contains('/peer/add/'))
              .map((r) => (jsonDecode(r.body!) as Map)['id'])
              .toList(),
          ['alice-relogin']);
      expect(binding.localFlutterOptions[kOptionLastPersonalAbOwner],
          'https://ab.test|alice');

      // 4. Account A logs out and Account B (bob) logs in on same device:
      // MUST NOT offer or upload Alice's leftover local peers/hashes into Bob's Personal AB!
      await gFFI.abModel.reset();
      binding.resetTracking();
      binding.token = 'tok-bob-1';
      gFFI.userModel.userName.value = 'bob';
      await gFFI.abModel.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
      expect(gFFI.abModel.pendingPreLoginSyncPeers, isEmpty);

      expect(
          binding.requests
              .where((r) => r.method == 'POST' && r.uri.path.contains('/peer/add/')),
          isEmpty);
      expect(cloudPeersByToken['tok-bob-1'], isEmpty);
      expect(gFFI.abModel.addressbooks['My address book']!.peers, isEmpty);
      // Owner is now updated to Bob once Bob's Personal AB pull succeeded.
      expect(binding.localFlutterOptions[kOptionLastPersonalAbOwner],
          'https://ab.test|bob');

      // 5. Explicit password save by Account B still works normally.
      final saved = await gFFI.abModel
          .changePersonalHashPassword('bob-explicit-peer', 'bob-explicit-hash');
      expect(saved, isTrue);
      expect(
          cloudPeersByToken['tok-bob-1']!.map((e) => e['id']).toList(),
          ['bob-explicit-peer']);
    });
  });

  group('Cloud Forget Password sync to local', () {
    test(
        'calls mainForgetPassword when cloud hash transitions non-empty -> empty, but not empty -> empty',
        () async {
      var cloudPeers = <Map<String, dynamic>>[
        {'id': 'peer-forgotten', 'hash': 'cloud-hash-v1'},
        {'id': 'peer-never-had', 'hash': ''},
        {'id': 'peer-kept', 'hash': 'kept-hash'},
      ];
      gFFI.recentPeersModel.peers = [
        Peer.fromJson({'id': 'peer-forgotten', 'hash': 'cloud-hash-v1'}),
        Peer.fromJson({'id': 'peer-never-had', 'hash': 'local-only-hash'}),
        Peer.fromJson({'id': 'peer-kept', 'hash': 'kept-hash'}),
      ];
      gFFI.favoritePeersModel.peers = [
        Peer.fromJson({'id': 'peer-forgotten', 'hash': 'cloud-hash-v1'}),
        Peer.fromJson({'id': 'peer-never-had', 'hash': 'local-only-hash'}),
      ];

      binding.onHttpStatus = (req) async {
        switch (req.uri.path) {
          case '/api/ab/personal':
            return _jsonReply({'guid': 'personal-guid'});
          case '/api/ab/settings':
            return _jsonReply({'max_peer_one_ab': 20});
          case '/api/ab/shared/profiles':
            return _pageReply([]);
          case '/api/ab/peers':
            return _pageReply(cloudPeers);
          default:
            return _jsonReply([]);
        }
      };

      // Initial pull populates previous cloud hashes.
      await gFFI.abModel.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
      expect(binding.forgottenPasswordIds, isEmpty);
      binding.resetTracking();

      // Device A forgets peer-forgotten's password (hash becomes "").
      // peer-never-had remains empty -> empty, peer-kept stays non-empty.
      cloudPeers = [
        {'id': 'peer-forgotten', 'hash': ''},
        {'id': 'peer-never-had', 'hash': ''},
        {'id': 'peer-kept', 'hash': 'kept-hash'},
      ];
      await gFFI.abModel.pullAb(force: ForcePullAb.current, quiet: true);

      expect(binding.forgottenPasswordIds, ['peer-forgotten']);
      expect(
          gFFI.recentPeersModel.peers
              .singleWhere((p) => p.id == 'peer-forgotten')
              .hash,
          isEmpty);
      expect(
          gFFI.favoritePeersModel.peers
              .singleWhere((p) => p.id == 'peer-forgotten')
              .hash,
          isEmpty);
      // peer-never-had had no prior cloud hash -> local hash preserved!
      expect(
          gFFI.recentPeersModel.peers
              .singleWhere((p) => p.id == 'peer-never-had')
              .hash,
          'local-only-hash');
      expect(
          gFFI.favoritePeersModel.peers
              .singleWhere((p) => p.id == 'peer-never-had')
              .hash,
          'local-only-hash');
      // peer-kept remains intact.
      expect(
          gFFI.recentPeersModel.peers
              .singleWhere((p) => p.id == 'peer-kept')
              .hash,
          'kept-hash');
    });

    test('LegacyAb pull also forgets local password on non-empty -> empty transition',
        () async {
      final legacyAb = LegacyAb();
      gFFI.recentPeersModel.peers = [
        Peer.fromJson({'id': 'legacy-forgotten', 'hash': 'legacy-hash-1'}),
        Peer.fromJson({'id': 'legacy-empty', 'hash': 'local-keep'}),
      ];
      var legacyPeers = [
        {'id': 'legacy-forgotten', 'hash': 'legacy-hash-1'},
        {'id': 'legacy-empty', 'hash': ''},
      ];
      binding.onHttpStatus = (req) async => _jsonReply({
            'licensed_devices': 10,
            'data': jsonEncode({'peers': legacyPeers, 'tags': []}),
          });

      expect(await legacyAb.pullAb(quiet: true), isTrue);
      expect(binding.forgottenPasswordIds, isEmpty);

      legacyPeers = [
        {'id': 'legacy-forgotten', 'hash': ''},
        {'id': 'legacy-empty', 'hash': ''},
      ];
      expect(await legacyAb.pullAb(quiet: true), isTrue);
      expect(binding.forgottenPasswordIds, ['legacy-forgotten']);
      expect(
          gFFI.recentPeersModel.peers
              .singleWhere((p) => p.id == 'legacy-forgotten')
              .hash,
          isEmpty);
      expect(
          gFFI.recentPeersModel.peers
              .singleWhere((p) => p.id == 'legacy-empty')
              .hash,
          'local-keep');
    });

    test('forgetting a peer not present in Personal AB does not enroll it',
        () async {
      final ab = Ab(
        AbProfile('personal-guid', 'My address book', 'alice', null, 1, null),
        true,
      );
      binding.onHttpStatus = (req) async => _okEmptyReply();

      final ok = await ab.changePersonalHashPassword('not-in-ab', '');
      expect(ok, isTrue);
      expect(binding.requests, isEmpty);
      expect(ab.peers, isEmpty);
    });
  });
}
