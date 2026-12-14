import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' show gFFI, initGlobalFFI, isTest;
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/peer_card.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/mobile/widgets/mobile_home_peers.dart';
import 'package:flutter_hbb/models/ab_model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';

String _reply(Object body, {int status = 200}) => jsonEncode({
      'status_code': status,
      'headers': {},
      'body': jsonEncode(body),
    });

String _page(List<Map<String, dynamic>> data) =>
    _reply({'total': data.length, 'data': data});

class _PullBinding extends Fake implements RustdeskImpl {
  String token = 'first-session';
  final requested = Completer<void>();
  final response = Completer<String?>();
  final requests = <(Uri, String)>[];
  Future<String?> Function(Uri)? readStatus;
  String abCache = '';
  int abSaves = 0;
  String groupCache = '';
  List<String> favorites = [];

  @override
  Future<List<String>> mainGetFav({dynamic hint}) async => favorites.toList();

  @override
  Future<void> mainLoadFavPeers({dynamic hint}) async {}
  @override
  Future<void> mainLoadRecentPeers({dynamic hint}) async {}
  @override
  Future<void> mainLoadLanPeers({dynamic hint}) async {}
  @override
  Future<void> mainDiscover({dynamic hint}) async {}
  @override
  Future<void> queryOnlines({required List<String> ids, dynamic hint}) async {}
  @override
  Future<bool> mainIsUsingPublicServer({dynamic hint}) async => false;
  @override
  Future<String> mainGetMyId({dynamic hint}) async => 'self';
  @override
  Future<String> mainHandleRelayId({required String id, dynamic hint}) async =>
      id;
  @override
  Future<String> mainGetPeerOption(
          {required String id, required String key, dynamic hint}) async =>
      '';

  @override
  bool isDisableAccount({dynamic hint}) => false;

  @override
  bool isDisableGroupPanel({dynamic hint}) => false;

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) =>
      k == kOptionCurrentAbName ? 'Team' : '';

  @override
  Future<String> mainLoadAb({dynamic hint}) async => abCache;

  @override
  Future<void> mainClearAb({dynamic hint}) async {
    abCache = '';
  }

  @override
  Future<void> mainSaveAb({required String json, dynamic hint}) async {
    abCache = json;
    abSaves++;
  }

  @override
  Future<void> mainSaveGroup({required String json, dynamic hint}) async {
    groupCache = json;
  }

  @override
  bool isDisableAb({dynamic hint}) => false;

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      key == 'access_token' ? token : 'Y';

  @override
  Future<String> mainGetApiServer({dynamic hint}) async => 'https://ab.test';

  @override
  Future<void> mainHttpRequest({
    required String url,
    required String method,
    String? body,
    required String header,
    dynamic hint,
  }) async {
    final authorization = jsonDecode(header)['Authorization'] as String;
    requests.add((Uri.parse(url), authorization));
    if (!requested.isCompleted) requested.complete();
  }

  @override
  Future<String?> mainGetHttpStatus({required String url, dynamic hint}) =>
      readStatus?.call(Uri.parse(url)) ?? response.future;
}

void main() {
  test('accounts sharing a book URL receive only their own peers', () async {
    final binding = _PullBinding();
    platformFFI.setBindingForTesting(binding);
    final profile = AbProfile('share:owner', 'Team', 'owner', null, 1, null);
    final first = Ab(profile, false);
    final second = Ab(profile, false);
    final firstPull = first.pullAb(quiet: true);
    await binding.requested.future;
    binding.token = 'second-session';
    final secondPull = second.pullAb(quiet: true);
    await Future<void>.delayed(Duration.zero);
    final inFlight = binding.requests.toList();

    String peers(String id) => _page([{'id': id}]);
    binding.readStatus = (uri) async =>
        uri.path == '/api/ab/peers' ? peers('second-device') : _reply([]);
    binding.response.complete(peers('first-device'));
    await Future.wait([firstPull, secondPull]);

    expect(inFlight.map((r) => r.$2), ['Bearer first-session']);
    final peerRequests =
        binding.requests.where((r) => r.$1.path == '/api/ab/peers');
    expect(peerRequests.map((r) => r.$1.queryParameters['ab']),
        ['share:owner', 'share:owner']);
    expect(peerRequests.map((r) => r.$2),
        ['Bearer first-session', 'Bearer second-session']);
    expect(first.peers, isEmpty);
    expect(second.peers.map((p) => p.id), ['second-device']);
  });

  group('account peer refresh', () {
    late _PullBinding binding;
    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      binding = _PullBinding();
      platformFFI.setBindingForTesting(binding);
      isTest = true;
      await initGlobalFFI();
      gFFI.userModel.userName.value = 'account';
    });

    String bookReply(Uri uri, String hash,
        {bool personalOffline = false, bool revokeShared = false}) {
      if (personalOffline &&
          (uri.queryParameters['ab'] == 'personal' ||
              uri.path == '/api/ab/tags/personal')) {
        return _reply({'error': 'Offline'}, status: 503);
      }
      switch (uri.path) {
        case '/api/ab/personal':
          return _reply({'guid': 'personal'});
        case '/api/ab/settings':
          return _reply({'max_peer_one_ab': 10});
        case '/api/ab/shared/profiles':
          return _page([{'guid': 'share:owner', 'name': 'Team'}]);
        case '/api/ab/peers':
          final personal = uri.queryParameters['ab'] == 'personal';
          if (!personal && revokeShared) return _page([]);
          return _page([{'id': personal ? 'mine' : 'shared', 'hash': hash}]);
        case '/api/ab/tags/personal':
          return _reply([{'name': 'work', 'color': 1}]);
        default:
          return _reply([]);
      }
    }

    test('refresh saves the new personal hash with a shared book selected',
        () async {
      var hash = 'before';
      binding.readStatus = (uri) async => bookReply(uri, hash);
      await gFFI.abModel.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
      expect(gFFI.abModel.current.name(), 'Team');
      hash = 'after';
      await gFFI.abModel.pullAllBooksForCurrentSession(force: true, quiet: true);
      final entries = jsonDecode(binding.abCache)['ab_entries'] as List;
      final personal = entries.singleWhere((e) => e['guid'] == 'personal');
      expect(personal['peers'].single['hash'], 'after');
    });

    Future<AbModel> restoreBooks() async {
      binding.readStatus = (uri) async => bookReply(uri, 'saved');
      await gFFI.abModel.pullAllBooksForCurrentSession(force: true, quiet: true);
      final cache = binding.abCache;
      final restored = AbModel(WeakReference(gFFI));
      await restored.loadCache();
      expect(restored.current.name(), 'Team');
      expect(binding.abCache, cache);
      return restored;
    }

    test('shared profiles 503 keeps restored books and a normal pull retries',
        () async {
      final model = await restoreBooks();
      final cache = binding.abCache;
      var offline = true;
      binding.requests.clear();
      binding.readStatus = (uri) async {
        if (uri.path == '/api/ab/shared/profiles') {
          return offline
              ? _reply({'error': 'Offline'}, status: 503)
              : _page([{'guid': 'replacement', 'name': 'New team'}]);
        }
        return bookReply(uri, 'fresh');
      };
      await model.pullAllBooksForCurrentSession(force: false, quiet: true);
      expect(model.listInitialized, isFalse);
      expect(model.addressbooks['Team']!.peers.single.id, 'shared');
      expect(model.addressbooks['My address book']!.sharedProfile()!.owner,
          'account');
      expect(binding.abCache, cache);
      final restarted = AbModel(WeakReference(gFFI));
      await restarted.loadCache();
      expect(restarted.currentAbPeers.single.id, 'shared');
      expect(restarted.addressbooks['My address book']!.peers.single.hash,
          'saved');
      expect(binding.abCache, cache);

      offline = false;
      await model.pullAllBooksForCurrentSession(force: false, quiet: true);
      final paths = binding.requests.map((r) => r.$1.path);
      expect(paths.where((p) => p == '/api/ab/shared/profiles'), hasLength(2));
      expect(model.listInitialized, isTrue);
      expect(model.addressbooks.containsKey('Team'), isFalse);
      expect(model.addressbooks['New team']!.peers.single.hash, 'fresh');
    });

    for (final refreshFirst in [false, true]) {
      final stage = refreshFirst ? 'after first refresh' : 'after cache restore';
      test('personal lookup 503 keeps books only for the same account $stage',
          () async {
        final model = await restoreBooks();
        Future<Set<String>> refreshBooks() =>
            model.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
        if (refreshFirst) await refreshBooks();
        model.peersModel.peers = model.currentAbPeers.toList();

        final offline = _reply({'error': 'Offline'}, status: 503);
        binding.requests.clear();
        binding.readStatus = (_) async => offline;
        await refreshBooks();
        expect(binding.requests.map((r) => r.$1.path), ['/api/ab/personal']);
        expect(model.currentName.value, 'Team');
        expect(model.currentAbPeers.single.id, 'shared');
        expect(model.peersModel.peers.single.id, 'shared');
        final personal =
            model.addressbooks.values.singleWhere((book) => book.isPersonal());
        expect(personal.peers.single.id, 'mine');
        expect(personal.peers.single.hash, 'saved');
        expect(personal.tags, ['work']);
        expect(personal.tagColors, {'work': 1});
        expect(model.listInitialized, refreshFirst);

        final originalToken = binding.token;
        final requested = Completer<String>();
        final response = Completer<String?>();
        binding.readStatus = (uri) {
          requested.complete(uri.path);
          return response.future;
        };
        binding.token = 'different-account';
        final pull = refreshBooks();
        try {
          expect(await requested.future, '/api/ab/personal');
          expect(model.addressbooks, isEmpty);
          expect(model.peersModel.peers, isEmpty);
          expect(model.currentName.value, isEmpty);
        } finally {
          response.complete(offline);
          await pull;
          binding.token = originalToken;
        }
        expect(model.addressbooks, isEmpty);
        expect(model.peersModel.peers, isEmpty);
        expect(model.listInitialized, isFalse);
      });
    }

    test('first refresh after restart keeps personal peers, hash and tags on 503',
        () async {
      final model = await restoreBooks();
      binding.readStatus = (uri) async =>
          bookReply(uri, '', personalOffline: true);
      await model.pullAllBooksForCurrentSession(force: true, quiet: true);
      final personal =
          model.addressbooks.values.singleWhere((b) => b.isPersonal());
      expect(personal.peers.single.id, 'mine');
      expect(personal.peers.single.hash, 'saved');
      expect(personal.tags, ['work']);
      expect(personal.tagColors, {'work': 1});
    });

    test('a token change before the first refresh discards restored personal peers',
        () async {
      final model = await restoreBooks();
      final originalToken = binding.token;
      addTearDown(() {
        binding.token = originalToken;
      });
      binding.token = 'different-account';
      binding.readStatus = (uri) async =>
          bookReply(uri, '', personalOffline: true);
      await model.pullAllBooksForCurrentSession(force: true, quiet: true);
      final cache = jsonDecode(binding.abCache);
      expect(cache['access_token'], binding.token);
      final personal = (cache['ab_entries'] as List)
          .singleWhere((e) => e['guid'] == 'personal');
      expect(personal['peers'], isEmpty);
      expect(personal['tags'], isEmpty);
    });

    test('shared refresh persists a revocation when the personal retry fails',
        () async {
      final model = gFFI.abModel;
      binding.readStatus = (uri) async => bookReply(uri, 'saved');
      await model.pullAllBooksForCurrentSession(force: true, quiet: true);
      final cached = binding.abCache;
      final entries = jsonDecode(cached)['ab_entries'] as List;
      final cachedPersonal = entries.singleWhere((e) => e['guid'] == 'personal');
      expect(cachedPersonal['peers'].single['hash'], 'saved');
      expect(model.current.name(), 'Team');
      expect(model.current.peers.single.id, 'shared');
      binding.readStatus = (uri) async =>
          bookReply(uri, '', personalOffline: true);
      final saves = binding.abSaves;
      await model.pullAllBooksForCurrentSession(force: true, quiet: true);
      final personal =
          model.addressbooks.values.singleWhere((b) => b.isPersonal());
      expect(personal.peers.single.id, 'mine');
      expect(personal.peers.single.hash, 'saved');
      expect(personal.tags, ['work']);
      expect(personal.tagColors, {'work': 1});
      expect(binding.abCache, cached);
      expect(binding.abSaves - saves, lessThanOrEqualTo(1));
      final beforeRetry = binding.abSaves;
      binding.readStatus = (uri) async =>
          bookReply(uri, '', personalOffline: true, revokeShared: true);
      await model.pullAllBooksForCurrentSession(force: true, quiet: true);
      expect(binding.abSaves, beforeRetry + 1);
      final saved = jsonDecode(binding.abCache)['ab_entries'] as List;
      expect(saved.singleWhere((e) => e['name'] == 'Team')['peers'], isEmpty);
      expect(saved.singleWhere((e) => e['guid'] == 'personal'), cachedPersonal);
    });

    Future<void> cacheGroupPeer() async {
      binding.readStatus = (uri) async => uri.path == '/api/peers'
          ? _page([{'id': 'cached'}])
          : _page([]);
      await gFFI.groupModel.pull(quiet: true);
      expect(jsonDecode(binding.groupCache)['peers'].single['id'], 'cached');
    }

    test('disabled access clears cached peers and a transport failure preserves them',
        () async {
      final group = gFFI.groupModel;
      await cacheGroupPeer();
      final cached = binding.groupCache;
      binding.readStatus = (uri) async => null;
      await group.pull(quiet: true);
      expect(binding.groupCache, cached);
      binding.readStatus = (uri) async => uri.path == '/api/peers'
          ? _reply({'error': 'Retrieving accessible devices is disabled.'},
              status: 403)
          : _page([]);
      await group.pull(quiet: true);
      expect(group.peers, isEmpty);
      expect(jsonDecode(binding.groupCache)['peers'], isEmpty);
    });

    test('unrelated denials and service failures preserve cached group peers',
        () async {
      await cacheGroupPeer();
      final cached = binding.groupCache;
      for (final (path, status, error) in [
        ('/api/users', 503, 'Upstream temporarily disabled'),
        ('/api/users', 403, 'Upstream temporarily disabled'),
        ('/api/peers', 503, 'Retrieving accessible devices is disabled.'),
        ('/api/device-group/accessible', 503, 'Upstream temporarily disabled'),
      ]) {
        binding.readStatus = (uri) async => uri.path == path
            ? _reply({'error': error}, status: status)
            : _page([]);
        await gFFI.groupModel.pull(quiet: true);
        expect(gFFI.groupModel.peers.single.id, 'cached');
        expect(binding.groupCache, cached);
      }
    });

    test('a device-group disabled denial clears cache before requesting users',
        () async {
      await cacheGroupPeer();
      binding.requests.clear();
      binding.readStatus = (uri) async =>
          uri.path == '/api/device-group/accessible'
              ? _reply({'error': 'Retrieving accessible devices is disabled.'},
                  status: 403)
              : null;
      await gFFI.groupModel.pull(quiet: true);
      expect(gFFI.groupModel.peers, isEmpty);
      expect(jsonDecode(binding.groupCache)['peers'], isEmpty);
      expect(binding.requests.map((r) => r.$1.path),
          ['/api/device-group/accessible']);
    });

    testWidgets('Home loads shared peer during a group pull without favorite pinning',
        (tester) async {
      binding.token = 'home-session';
      final peers = Completer<String?>();
      final requested = Completer<void>();
      binding.readStatus = (uri) async {
        if (uri.path == '/api/peers') {
          requested.complete();
          return peers.future;
        }
        if (uri.path.startsWith('/api/ab')) return _reply({}, status: 503);
        return _page([]);
      };
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: MobileHomePeersBody(onTapNewConnection: () {})),
      ));
      await tester.pump();
      expect(requested.isCompleted, isTrue);
      binding.favorites = ['starred'];
      peers.complete(_page([{'id': 'starred', 'user_name': 'alice'}]));
      await tester.pumpAndSettle();
      final list = tester.widget<MobileHomeSectionsList>(
          find.byType(MobileHomeSectionsList));
      expect(list.sections.favorites, isEmpty);
      expect(list.sections.shared.map((entry) => entry.peer.id), ['starred']);
      expect(list.sections.shared.single.isFavorite, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Home resume removes a revoked share and its connection password',
        (tester) async {
      final oldToken = binding.token;
      final oldRecents = gFFI.recentPeersModel.peers;
      binding.token = 'resume-session';
      gFFI.recentPeersModel.peers = [Peer.fromJson({'id': 'shared'})];
      var revoked = false;
      var showedLoading = false;
      binding.readStatus = (uri) async {
        if (revoked &&
            (gFFI.abModel.currentAbLoading.value ||
                gFFI.groupModel.groupLoading.value)) {
          showedLoading = true;
        }
        if (uri.path == '/api/ab/shared/profiles') {
          return _page([
            if (!revoked)
              {
                'guid': 'share:owner',
                'name': 'Team',
                'info': {'password': 'old'},
              },
          ]);
        }
        if (revoked && uri.path == '/api/peers') {
          return _reply({'error': 'Offline'}, status: 503);
        }
        return uri.path.startsWith('/api/ab/') ? bookReply(uri, '') : _page([]);
      };
      const channel = MethodChannel('mixin.one/flutter_multi_window_channel');
      final messenger = tester.binding.defaultBinaryMessenger;
      final connections = <(String, String?, bool?)>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == kWindowConnect) {
          final args = call.arguments['arguments'];
          connections.add(
              (args['id'], args['password'], args['isSharedPassword']));
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        gFFI.recentPeersModel.peers = oldRecents;
        binding.token = oldToken;
      });
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: MobileHomePeersBody(onTapNewConnection: () {})),
      ));
      await tester.pumpAndSettle();
      // Logged-in Home defaults to 我的设备 (aligned with macOS); switch to 共享设备.
      await tester.tap(find.byKey(const Key('mobile_peers_tab_shared')));
      await tester.pumpAndSettle();
      final card = find.byKey(const Key('mobile_peer_card_shared'));
      await tester.tap(card);
      await tester.pump();
      expect(connections, [('shared', 'old', true)]);

      final lifecycle = tester.binding.handleAppLifecycleStateChanged;
      binding.requests.clear();
      lifecycle(AppLifecycleState.inactive);
      lifecycle(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(binding.requests, isEmpty);

      lifecycle(AppLifecycleState.inactive);
      lifecycle(AppLifecycleState.hidden);
      lifecycle(AppLifecycleState.paused);
      revoked = true;
      lifecycle(AppLifecycleState.hidden);
      lifecycle(AppLifecycleState.inactive);
      lifecycle(AppLifecycleState.resumed);
      lifecycle(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      final paths = binding.requests.map((r) => r.$1.path);
      expect(paths.where((p) => p == '/api/ab/shared/profiles'), hasLength(1));
      expect(paths.where((p) => p == '/api/peers'), hasLength(1));
      expect(showedLoading, isFalse);
      // Revoked share disappears from 共享设备 and does not leak into 我的设备
      // (mobile keeps only 我的设备 and 共享设备 tabs).
      expect(card, findsNothing);
      await tester.tap(find.byKey(const Key('mobile_peers_tab_myDevices')));
      await tester.pumpAndSettle();
      expect(card, findsNothing);
      expect(connections, [('shared', 'old', true)]);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('local peer menu forwards camera and both terminal modes',
        (tester) async {
      final modes = <(bool, bool, bool)>[];
      final card = DiscoveredPeerCard(
        peer: Peer.fromJson({'id': 'shared', 'platform': 'Windows'}),
        onConnect: ({
          bool isFileTransfer = false,
          bool isViewCamera = false,
          bool isTcpTunneling = false,
          bool isRDP = false,
          bool isTerminal = false,
          bool isTerminalRunAsAdmin = false,
          String loginMethod = '',
        }) async => modes.add((isViewCamera, isTerminal, isTerminalRunAsAdmin)),
      );
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      final context = tester.element(find.byType(Scaffold));
      final items = await card.buildPopupMenuEntries(context);
      await tester.pumpWidget(
          MaterialApp(home: Scaffold(body: ListView(children: items))));
      for (final label in [
        'View camera',
        'Terminal (beta)',
        'Terminal (Run as administrator) (beta)',
      ]) {
        await tester.tap(find.text(label));
        await tester.pump();
      }
      expect(modes,
          [(true, false, false), (false, true, false), (false, true, true)]);
    });
  });

  test('a delayed book response belongs only to the initiating login', () async {
    for (final nextToken in ['first-session', 'second-session', '']) {
      final binding = _PullBinding();
      platformFFI.setBindingForTesting(binding);
      final book = LegacyAb();
      final pending = book.pullAb(quiet: true);
      await binding.requested.future;
      binding.token = nextToken;
      binding.response.complete(jsonEncode({
        'status_code': 200,
        'headers': <String, String>{},
        'body': jsonEncode({
          'licensed_devices': 0,
          'data': jsonEncode({
            'peers': [{'id': 'first-device'}],
          }),
        }),
      }));
      await pending;
      expect(book.peers.map((p) => p.id),
          nextToken == 'first-session' ? ['first-device'] : isEmpty);
    }
  });
}
