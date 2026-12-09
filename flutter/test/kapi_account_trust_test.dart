import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/kapi_pure_sso_dialog.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_peers_panel.dart';
import 'package:flutter_hbb/generated_bridge.dart';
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
}
