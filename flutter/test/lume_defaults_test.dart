import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/lume_defaults.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('computeLumeServerBootstrapUpdates', () {
    const builtIn = LumeBuiltInServerConfig(
      idServer: 'freeuu.cc.cd',
      relayServer: 'freeuu.cc.cd',
      key: 'TEST_PUBLIC_KEY==',
    );

    test('injects built-in server on clean install', () {
      final updates = computeLumeServerBootstrapUpdates(
        builtIn: builtIn,
        initFlag: '',
        currentIdServer: '',
      );
      expect(updates, {
        'custom-rendezvous-server': 'freeuu.cc.cd',
        'relay-server': 'freeuu.cc.cd',
        'key': 'TEST_PUBLIC_KEY==',
      });
    });

    test('does not overwrite an existing user-configured server', () {
      final updates = computeLumeServerBootstrapUpdates(
        builtIn: builtIn,
        initFlag: '',
        currentIdServer: 'my-custom.example.com',
      );
      expect(updates, isEmpty);
    });

    test('does not re-apply after one-time init flag is set (allows manual clear)', () {
      final updates = computeLumeServerBootstrapUpdates(
        builtIn: builtIn,
        initFlag: 'Y',
        currentIdServer: '',
      );
      expect(updates, isEmpty);
    });

    test('migrates existing installs from a retired built-in server once', () {
      const migratedBuiltIn = LumeBuiltInServerConfig(
        idServer: 'uu.kapi.work',
        relayServer: 'uu.kapi.work',
        key: 'NEW_PUBLIC_KEY==',
        migrateFromServers: 'freeuu.cc.cd',
      );

      final updates = computeLumeServerBootstrapUpdates(
        builtIn: migratedBuiltIn,
        initFlag: 'Y',
        currentIdServer: 'freeuu.cc.cd:21116',
      );
      expect(updates, {
        'custom-rendezvous-server': 'uu.kapi.work',
        'relay-server': 'uu.kapi.work',
        'key': 'NEW_PUBLIC_KEY==',
        'api-server': '',
      });

      // After migration records target host, manual clears/edits are respected.
      final afterMigration = computeLumeServerBootstrapUpdates(
        builtIn: migratedBuiltIn,
        initFlag: 'uu.kapi.work',
        currentIdServer: 'freeuu.cc.cd',
      );
      expect(afterMigration, isEmpty);

      // Unrelated third-party custom servers are never overwritten.
      final thirdParty = computeLumeServerBootstrapUpdates(
        builtIn: migratedBuiltIn,
        initFlag: 'Y',
        currentIdServer: 'my-own.example.com',
      );
      expect(thirdParty, isEmpty);
    });

    test('returns empty when no built-in server is compiled in', () {
      final updates = computeLumeServerBootstrapUpdates(
        builtIn: const LumeBuiltInServerConfig(
          idServer: '',
          relayServer: '',
          key: '',
        ),
        initFlag: '',
        currentIdServer: '',
      );
      expect(updates, isEmpty);
    });
  });

  group('computeLumeNetworkBootstrapPlan', () {
    test('enables P2P options, balanced quality, and disables rustdesk update banner on clean install', () {
      final plan = computeLumeNetworkBootstrapPlan(
        initFlag: '',
        currentLocalOptions: const {},
        currentGlobalOptions: const {},
        currentUserDefaultOptions: const {},
      );

      expect(plan.localOptions, {
        kOptionEnableTcpPunch: 'Y',
        kOptionEnableUdpPunch: 'Y',
        kOptionEnableIpv6Punch: 'Y',
        kOptionEnableWebrtc: 'Y',
        kOptionKeepAwakeDuringOutgoingSessions: 'Y',
        kOptionEnableCheckUpdate: 'N',
      });
      expect(plan.globalOptions, {
        kOptionDisableUdp: 'N',
      });
      expect(plan.userDefaultOptions, {
        kOptionImageQuality: kRemoteImageQualityBalanced,
        kOptionViewStyle: kRemoteViewStyleAdaptive,
        kOptionCodecPreference: 'auto',
      });
    });

    test('respects existing user overrides and skips after init flag is set', () {
      final partial = computeLumeNetworkBootstrapPlan(
        initFlag: '',
        currentLocalOptions: {
          kOptionEnableWebrtc: 'N',
        },
        currentGlobalOptions: {
          kOptionDisableUdp: 'Y',
        },
        currentUserDefaultOptions: {
          kOptionImageQuality: kRemoteImageQualityBest,
        },
      );
      expect(partial.localOptions.containsKey(kOptionEnableWebrtc), isFalse);
      expect(partial.localOptions[kOptionEnableUdpPunch], 'Y');
      expect(partial.globalOptions, isEmpty);
      expect(partial.userDefaultOptions.containsKey(kOptionImageQuality), isFalse);

      final done = computeLumeNetworkBootstrapPlan(
        initFlag: 'Y',
        currentLocalOptions: const {},
        currentGlobalOptions: const {},
        currentUserDefaultOptions: const {},
      );
      expect(done.isEmpty, isTrue);
    });
  });
}
