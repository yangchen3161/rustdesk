import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/kapi_pure_sso_dialog.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_peers_panel.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_sso_login.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/mobile/pages/settings_page.dart';
import 'package:flutter_hbb/mobile/widgets/mobile_home_peers.dart';
import 'package:flutter_hbb/models/kapi_account_trust.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/user_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeFfi extends Fake implements FFI {}

class _TrustBinding extends Fake implements RustdeskImpl {
  final Map<String, String> localOptions = {};
  final Map<String, String> options = {};

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      localOptions[key] ?? '';

  @override
  Future<void> mainSetLocalOption(
      {required String key, required String value, dynamic hint}) async {
    localOptions[key] = value;
  }

  @override
  String mainGetOptionSync({required String key, dynamic hint}) =>
      options[key] ?? '';

  @override
  Future<void> mainSetOption(
      {required String key, required String value, dynamic hint}) async {
    options[key] = value;
  }
}

void main() {
  test('parseKapiAccountTrustJson handles bound, unbound, and legacy payloads',
      () {
    expect(parseKapiAccountTrustJson(null), isNull);
    expect(parseKapiAccountTrustJson({'name': 'alice'}), isNull);

    // Unbound (e.g. iOS or another user's Mac) clears local trust binding
    expect(
      parseKapiAccountTrustJson({
        'account_trust': {
          'user_id': 'u-1',
          'username': 'alice',
          'bound': false,
          'bound_owner_user_id': '',
          'issuer': 'kapidesk-api',
          'keys': [
            {
              'kid': 'kid-1',
              'alg': 'Ed25519',
              'public_key': 'DXVQdU4IAKXSN-71gmA1dmubPloVhoqUCrKJlYeI47A',
            }
          ],
        },
      }),
      '',
    );

    // Bound device with valid Ed25519 key produces normalized JSON
    final encoded = parseKapiAccountTrustJson({
      'account_trust': {
        'user_id': 'u-1',
        'username': 'alice',
        'bound': true,
        'bound_owner_user_id': 'u-1',
        'issuer': 'kapidesk-api',
        'keys': [
          {
            'kid': 'kid-1',
            'alg': 'Ed25519',
            'public_key': 'DXVQdU4IAKXSN-71gmA1dmubPloVhoqUCrKJlYeI47A',
          },
          {
            'kid': 'bad-alg',
            'alg': 'RS256',
            'public_key': 'ignored',
          },
        ],
      },
    });
    expect(encoded, isNotNull);
    expect(encoded, isNotEmpty);
    final decoded = jsonDecode(encoded!) as Map<String, dynamic>;
    expect(decoded['issuer'], 'kapidesk-api');
    expect(decoded['owner_user_id'], 'u-1');
    expect(decoded['username'], 'alice');
    expect((decoded['keys'] as List).length, 1);
    expect((decoded['keys'] as List).first['kid'], 'kid-1');
  });

  test('SSO completion writes host trust binding and UserModel.reset clears it',
      () async {
    final fake = _TrustBinding();
    platformFFI.setBindingForTesting(fake);
    final userModel = UserModel(WeakReference(_FakeFfi()));
    final ok = await completeKapiPureSsoAuthBody(
      {
        'type': 'access_token',
        'access_token': 'tok-fresh',
        'user': {
          'name': 'alice',
          'email': 'alice@example.com',
          'display_name': 'Alice',
          'status': 1,
        },
        'account_trust': {
          'user_id': 'u-alice',
          'username': 'alice',
          'bound': true,
          'bound_owner_user_id': 'u-alice',
          'issuer': 'kapidesk-api',
          'keys': [
            {
              'kid': '790901b82a89fe50',
              'alg': 'Ed25519',
              'public_key': 'DXVQdU4IAKXSN-71gmA1dmubPloVhoqUCrKJlYeI47A',
            }
          ],
        },
      },
      userModel: userModel,
    );
    expect(ok, isTrue);
    expect(fake.localOptions['access_token'], 'tok-fresh');
    expect(fake.options[kOptionKapiAccountTrust], contains('u-alice'));
    expect(fake.options[kOptionKapiAccountTrust], contains('790901b82a89fe50'));

    await userModel.reset(resetOther: false);
    expect(fake.localOptions['access_token'], '');
    expect(fake.options[kOptionKapiAccountTrust], '');
  });

  test('Peer preserves ownedByMe and passwordlessScope across json and copy',
      () {
    final p = Peer.fromJson({
      'id': '360934354',
      'hostname': 'MacBook',
      'owned_by_me': true,
      'passwordless_scope': 'owner',
    });
    expect(p.ownedByMe, isTrue);
    expect(p.passwordlessScope, 'owner');
    final copy = Peer.copy(p);
    expect(copy.ownedByMe, isTrue);
    expect(copy.passwordlessScope, 'owner');
    expect(p.equal(copy), isTrue);
    final roundTrip = Peer.fromJson(p.toJson());
    expect(roundTrip.ownedByMe, isTrue);
    expect(roundTrip.passwordlessScope, 'owner');
    final cacheRoundTrip = Peer.fromJson(p.toCustomJson(includingHash: true));
    expect(cacheRoundTrip.ownedByMe, isTrue);
    expect(cacheRoundTrip.passwordlessScope, 'owner');
  });

  test('macOS desktop SSO completion writes kapi-account-trust immediately',
      () async {
    final fake = _TrustBinding();
    platformFFI.setBindingForTesting(fake);
    final userModel = UserModel(WeakReference(_FakeFfi()));
    final ok = await completeKapiDesktopSsoAuthBody(
      {
        'type': 'access_token',
        'access_token': 'tok-mac-fresh',
        'user': {
          'name': 'alice',
          'display_name': 'Alice',
          'status': 1,
        },
        'account_trust': {
          'user_id': 'u-alice',
          'username': 'alice',
          'bound': true,
          'bound_owner_user_id': 'u-alice',
          'issuer': 'kapidesk-api',
          'keys': [
            {
              'kid': 'kid-mac-1',
              'alg': 'Ed25519',
              'public_key': 'DXVQdU4IAKXSN-71gmA1dmubPloVhoqUCrKJlYeI47A',
            }
          ],
        },
      },
      parseAuthBody: userModel.getLoginResponseFromAuthBody,
    );
    expect(ok, isTrue);
    expect(fake.localOptions['access_token'], 'tok-mac-fresh');
    expect(fake.options[kOptionKapiAccountTrust], contains('kid-mac-1'));
    expect(fake.options[kOptionKapiAccountTrust], contains('u-alice'));
  });

  test(
      'buildMobileHomeSections pins owned devices first inside My Devices without favorites pinning and keeps badges',
      () {
    final localMac = Peer.fromJson({'id': '100', 'hostname': 'My Mac'});
    final cloudMacOwned = Peer.fromJson({
      'id': '100',
      'hostname': 'My Mac',
      'owned_by_me': true,
      'passwordless_scope': 'owner',
    });
    final cloudManualPeer = Peer.fromJson({
      'id': '200',
      'hostname': 'Other PC',
      'owned_by_me': false,
    });
    final cloudSecondOwned = Peer.fromJson({
      'id': '300',
      'hostname': 'Studio Mac',
      'owned_by_me': true,
      'passwordless_scope': 'owner',
    });

    final sections = buildMobileHomeSections(
      favPeers: [localMac],
      lanPeers: const [],
      recentPeers: const [],
      personalAbPeers: [cloudMacOwned, cloudManualPeer, cloudSecondOwned],
    );

    expect(sections.favorites, isEmpty);
    expect(sections.syncedPersonal.map((e) => e.peer.id).toList(),
        ['100', '300', '200']);
    expect(sections.syncedPersonal.first.isFavorite, isFalse);
    expect(sections.syncedPersonal.first.peer.ownedByMe, isTrue);
    expect(sections.syncedPersonal.first.peer.passwordlessScope, 'owner');
    expect(sections.syncedPersonal[1].peer.ownedByMe, isTrue);
    expect(sections.syncedPersonal.last.peer.ownedByMe, isFalse);
  });

  testWidgets(
      'MobileHomeSectionsList renders pre-login sync banner and Direct/免密 badge',
      (tester) async {
    var synced = false;
    var dismissed = false;
    final owned = Peer.fromJson({
      'id': '360934354',
      'hostname': 'Yomi-Mac',
      'owned_by_me': true,
      'passwordless_scope': 'owner',
    });
    final sections = buildMobileHomeSections(
      favPeers: const [],
      lanPeers: const [],
      recentPeers: const [],
      personalAbPeers: [owned],
    );

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: MobileHomeSectionsList(
          sections: sections,
          forceZh: true,
          pendingPreLoginCount: 2,
          onSyncPreLoginPeers: () => synced = true,
          onDismissPreLoginPeers: () => dismissed = true,
          onTapPeer: (_) {},
          onToggleFavorite: (_) {},
          platformIconBuilder: (_) => const Icon(Icons.laptop_mac),
        ),
      ),
    ));

    expect(find.byKey(const Key('mobile_prelogin_sync_banner')), findsOneWidget);
    expect(find.byKey(const Key('mobile_peer_passwordless_badge_360934354')),
        findsOneWidget);
    expect(find.text('免密'), findsOneWidget);

    await tester.tap(find.byKey(const Key('mobile_prelogin_sync_confirm_btn')));
    expect(synced, isTrue);
    await tester.tap(find.byKey(const Key('mobile_prelogin_sync_dismiss_btn')));
    expect(dismissed, isTrue);
  });

  testWidgets(
      'MobileAdvancedSettingsContent exposes passwordless host toggles only on Android host',
      (tester) async {
    bool? sameAccountToggled;
    bool? sharedAccountToggled;

    await tester.pumpWidget(MaterialApp(
      home: MobileAdvancedSettingsContent(
        forceZh: true,
        showServer: false,
        showProxy: false,
        showWebSocket: false,
        showP2p: false,
        showDisplaySettings: false,
        showKeyboardShortcuts: false,
        showHardwareCodec: false,
        showAndroidHostNetworkOptions: true,
        allowSameAccountConnect: true,
        allowSharedAccountConnect: false,
        onToggleSameAccountConnect: (v) => sameAccountToggled = v,
        onToggleSharedAccountConnect: (v) => sharedAccountToggled = v,
      ),
    ));

    expect(find.byKey(const Key('mobile_adv_same_account_connect_tile')),
        findsOneWidget);
    expect(find.byKey(const Key('mobile_adv_shared_account_connect_tile')),
        findsOneWidget);

    await tester
        .tap(find.byKey(const Key('mobile_adv_same_account_connect_tile')));
    await tester
        .tap(find.byKey(const Key('mobile_adv_shared_account_connect_tile')));
    await tester.pumpAndSettle();
    expect(sameAccountToggled, isFalse);
    expect(sharedAccountToggled, isTrue);

    // Hidden on iOS (outgoing-only)
    await tester.pumpWidget(const MaterialApp(
      home: MobileAdvancedSettingsContent(
        forceZh: true,
        showAndroidHostNetworkOptions: false,
      ),
    ));
    expect(find.byKey(const Key('mobile_adv_same_account_connect_tile')),
        findsNothing);
    expect(find.byKey(const Key('mobile_adv_shared_account_connect_tile')),
        findsNothing);
  });

  testWidgets(
      'KapiDesktopPeersPanelContent shows pre-login sync banner only on My Devices',
      (tester) async {
    var synced = false;
    var dismissed = false;

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 680,
          height: 400,
          child: KapiDesktopPeersPanelContent(
            tabs: const [KapiPeerTabKind.myDevices, KapiPeerTabKind.recent],
            activeTab: KapiPeerTabKind.myDevices,
            entries: const [],
            pendingPreLoginCount: 2,
            onSelectTab: (_) {},
            onToggleSearch: () {},
            onSearchChanged: (_) {},
            onToggleViewMode: () {},
            onConnect: (_) {},
            onAction: (_, __) {},
            onSyncPreLoginPeers: () => synced = true,
            onDismissPreLoginPeers: () => dismissed = true,
          ),
        ),
      ),
    ));

    expect(find.byKey(const Key('kapi_prelogin_sync_banner')), findsOneWidget);
    await tester.tap(find.byKey(const Key('kapi_prelogin_sync_confirm_btn')));
    expect(synced, isTrue);
    await tester.tap(find.byKey(const Key('kapi_prelogin_sync_dismiss_btn')));
    expect(dismissed, isTrue);
  });

  test(
      'applyKapiAccountTrustPayload and clearKapiAccountTrust never skip daemon revocation by default',
      () async {
    resetKapiAccountTrustSyncStateForTest();
    final fake = _TrustBinding();
    platformFFI.setBindingForTesting(fake);

    // Even when local UI cache is empty (e.g. before OPTION_SYNCED), unbound payload
    // and clearKapiAccountTrust must still call mainSetOption to clear daemon state.
    await applyKapiAccountTrustPayload({
      'account_trust': {'bound': false}
    });
    expect(fake.options.containsKey(kOptionKapiAccountTrust), isTrue);
    expect(fake.options[kOptionKapiAccountTrust], '');

    fake.options.clear();
    await clearKapiAccountTrust();
    expect(fake.options.containsKey(kOptionKapiAccountTrust), isTrue);
    expect(fake.options[kOptionKapiAccountTrust], '');

    // Opt-in skipIfAlreadyEmpty avoids writing a spurious key on mobile migrations.
    fake.options.clear();
    await clearKapiAccountTrust(skipIfAlreadyEmpty: true);
    expect(fake.options.containsKey(kOptionKapiAccountTrust), isFalse);
  });

  test(
      'reconcileDesktopKapiAccountTrust retries failed revocation, clears stale daemon trust, and refreshes every 30m',
      () async {
    resetKapiAccountTrustSyncStateForTest();
    var daemonAvailable = false;
    var optionSynced = false;
    var token = '';
    var daemonTrust = '{"owner_user_id":"u-old"}';
    var setCalls = <String>[];
    var refreshCalls = 0;

    Future<void> setOpt(String key, String value) async {
      if (!daemonAvailable) {
        throw StateError('host unavailable');
      }
      setCalls.add(value);
      daemonTrust = value;
    }

    final t0 = DateTime.utc(2026, 12, 9, 10, 0, 0);

    // 1. Logout while daemon is down queues revocation.
    await clearKapiAccountTrust(setOptionOverride: setOpt, now: t0);
    expect(setCalls, isEmpty);

    // 2. Before optionSynced is true, reconcile does nothing.
    daemonAvailable = true;
    await reconcileDesktopKapiAccountTrust(
      refreshUser: () async => refreshCalls++,
      now: t0.add(const Duration(seconds: 20)),
      optionSyncedOverride: () async => optionSynced,
      isDisabledOverride: () => false,
      getLocalOptionOverride: (k) => k == 'access_token' ? token : '',
      getOptionOverride: (_) => daemonTrust,
      setOptionOverride: setOpt,
    );
    expect(setCalls, isEmpty);

    // 3. Once optionSynced is true and retry backoff elapsed, daemon revocation lands.
    optionSynced = true;
    await reconcileDesktopKapiAccountTrust(
      refreshUser: () async => refreshCalls++,
      now: t0.add(const Duration(seconds: 20)),
      optionSyncedOverride: () async => optionSynced,
      isDisabledOverride: () => false,
      getLocalOptionOverride: (k) => k == 'access_token' ? token : '',
      getOptionOverride: (_) => daemonTrust,
      setOptionOverride: setOpt,
    );
    expect(setCalls, ['']);
    expect(daemonTrust, '');

    // 4. Fresh startup while logged out still revokes stale daemon trust.
    resetKapiAccountTrustSyncStateForTest();
    setCalls.clear();
    daemonTrust = '{"owner_user_id":"u-stale"}';
    await reconcileDesktopKapiAccountTrust(
      refreshUser: () async => refreshCalls++,
      now: t0.add(const Duration(minutes: 1)),
      optionSyncedOverride: () async => true,
      isDisabledOverride: () => false,
      getLocalOptionOverride: (k) => k == 'access_token' ? '' : '',
      getOptionOverride: (_) => daemonTrust,
      setOptionOverride: setOpt,
    );
    expect(setCalls, ['']);
    expect(daemonTrust, '');

    // 5. Logged-in unattended host refreshes every 30 minutes and throttles in between.
    resetKapiAccountTrustSyncStateForTest();
    token = 'tok-live';
    await reconcileDesktopKapiAccountTrust(
      refreshUser: () async => refreshCalls++,
      now: t0.add(const Duration(minutes: 2)),
      optionSyncedOverride: () async => true,
      isDisabledOverride: () => false,
      getLocalOptionOverride: (k) => k == 'access_token' ? token : '',
      getOptionOverride: (_) => '',
      setOptionOverride: setOpt,
    );
    expect(refreshCalls, 1);

    await reconcileDesktopKapiAccountTrust(
      refreshUser: () async => refreshCalls++,
      now: t0.add(const Duration(minutes: 20)),
      optionSyncedOverride: () async => true,
      isDisabledOverride: () => false,
      getLocalOptionOverride: (k) => k == 'access_token' ? token : '',
      getOptionOverride: (_) => '',
      setOptionOverride: setOpt,
    );
    expect(refreshCalls, 1);

    await reconcileDesktopKapiAccountTrust(
      refreshUser: () async => refreshCalls++,
      now: t0.add(const Duration(minutes: 33)),
      optionSyncedOverride: () async => true,
      isDisabledOverride: () => false,
      getLocalOptionOverride: (k) => k == 'access_token' ? token : '',
      getOptionOverride: (_) => '',
      setOptionOverride: setOpt,
    );
    expect(refreshCalls, 2);

    // 6. Logout while daemon is down still clears refresh throttle for next login.
    daemonAvailable = false;
    await clearKapiAccountTrust(
      setOptionOverride: setOpt,
      now: t0.add(const Duration(minutes: 34)),
    );
    daemonAvailable = true;
    await reconcileDesktopKapiAccountTrust(
      refreshUser: () async => refreshCalls++,
      now: t0.add(const Duration(minutes: 35)),
      optionSyncedOverride: () async => true,
      isDisabledOverride: () => false,
      getLocalOptionOverride: (k) => k == 'access_token' ? 'tok-user-b' : '',
      getOptionOverride: (_) => '',
      setOptionOverride: setOpt,
    );
    expect(refreshCalls, 3);
  });
}
