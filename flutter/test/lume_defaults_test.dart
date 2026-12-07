import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mobile/lume_defaults.dart';
import 'package:flutter_test/flutter_test.dart';

class _BootstrapBinding extends Fake implements RustdeskImpl {
  final local = <String, String>{
    'access_token': 'old-session',
    'user_info': 'old-account',
    kOptionLumeNetworkDefaultsInit: 'Y',
  };
  final options = <String, String>{};
  final tokensAtServerWrite = <String>[];
  bool cacheCleared = false;
  String groupCache = 'old-session';
  String allowHttps21114 = '';

  @override
  String mainGetBuildinOption({required String key, dynamic hint}) =>
      key == 'allow-https-21114' ? allowHttps21114 : '';

  @override
  String mainGetOptionSync({required String key, dynamic hint}) =>
      options[key] ?? '';

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      local[key] ?? '';

  @override
  Future<void> mainSetLocalOption(
      {required String key, required String value, dynamic hint}) async {
    local[key] = value;
  }

  @override
  Future<void> mainSetOption(
      {required String key, required String value, dynamic hint}) async {
    tokensAtServerWrite.add(local['access_token']!);
    options[key] = value;
  }

  @override
  Future<void> mainClearAb({dynamic hint}) async {
    cacheCleared = true;
  }

  @override
  Future<void> mainSaveGroup({required String json, dynamic hint}) async {
    groupCache = json;
  }
}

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
        currentApiServer: '',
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
        currentApiServer: '',
      );
      expect(updates, isEmpty);
    });

    test('does not re-apply after one-time init flag is set (allows manual clear)', () {
      final updates = computeLumeServerBootstrapUpdates(
        builtIn: builtIn,
        initFlag: 'Y',
        currentIdServer: '',
        currentApiServer: '',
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
        currentApiServer: '',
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
        currentApiServer: '',
      );
      expect(afterMigration, isEmpty);

      // Unrelated third-party custom servers are never overwritten.
      final thirdParty = computeLumeServerBootstrapUpdates(
        builtIn: migratedBuiltIn,
        initFlag: 'Y',
        currentIdServer: 'my-own.example.com',
        currentApiServer: '',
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
        currentApiServer: '',
      );
      expect(updates, isEmpty);
    });
  });

  group('computeLumeApiServerBootstrapUpdate', () {
    const target = 'https://api.example.test';
    const builtIn = LumeBuiltInServerConfig(
      idServer: 'id.example.test',
      relayServer: '',
      key: '',
      apiServer: ' $target ',
      migrateFromServers: 'old.example.test',
    );

    String? update({String id = '', String api = '', String flag = ''}) =>
        computeLumeApiServerBootstrapUpdate(
          builtIn: builtIn,
          apiInitFlag: flag,
          currentIdServer: id,
          currentApiServer: api,
        );

    test('backfills both clean installs and already initialized ID servers', () {
      expect(update(), target);
      final idUpdates = computeLumeServerBootstrapUpdates(
        builtIn: builtIn,
        initFlag: builtIn.idServer,
        currentIdServer: builtIn.idServer,
        currentApiServer: '',
      );
      expect(idUpdates, isEmpty);
      expect(update(id: ' ID.EXAMPLE.TEST:21116 ', api: ' '), target);
    });

    test('preserves an explicit API during ID setup, migration and backfill', () {
      for (final id in ['', 'old.example.test']) {
        final updates = computeLumeServerBootstrapUpdates(
          builtIn: builtIn,
          initFlag: '',
          currentIdServer: id,
          currentApiServer: 'https://private.test',
        );
        expect(updates['custom-rendezvous-server'], builtIn.idServer);
        expect(updates.containsKey('api-server'), isFalse);
      }
      expect(update(id: builtIn.idServer, api: 'https://private.test'), isNull);
    });

    test('leaves a third-party ID server untouched', () {
      expect(update(id: 'third-party.test:21116'), isNull);
      expect(update(id: 'id.example.test:31116'), isNull);
      const customPort = LumeBuiltInServerConfig(
        idServer: 'id.example.test:31116',
        relayServer: '',
        key: '',
        apiServer: target,
      );
      for (final id in ['id.example.test', 'id.example.test:31116']) {
        final api = computeLumeApiServerBootstrapUpdate(
          builtIn: customPort,
          apiInitFlag: '',
          currentIdServer: id,
          currentApiServer: '',
        );
        expect(api, id == customPort.idServer ? target : isNull);
      }
    });

    test('preserves a manual clear even when the bundled URL changes', () {
      expect(update(id: builtIn.idServer, flag: ' $target '), isNull);
      expect(update(flag: target), isNull);
      expect(update(id: builtIn.idServer, flag: 'https://old-api.test'), isNull);
    });

    test('an API-only build leaves an existing third-party server alone', () {
      String? apiOnly(String api) => computeLumeApiServerBootstrapUpdate(
            builtIn: LumeBuiltInServerConfig(
                idServer: '', relayServer: '', key: '', apiServer: api),
            apiInitFlag: '',
            currentIdServer: 'existing.example.test',
            currentApiServer: '',
          );
      expect(apiOnly(target), isNull);
      expect(apiOnly('  '), isNull);
    });
  });

  group('KapiDesk default API server bootstrap', () {
    test('resolveBuiltInApiServer maps uu.kapi.work and respects explicit override',
        () {
      const kapiIdOnly = LumeBuiltInServerConfig(
        idServer: 'uu.kapi.work',
        relayServer: 'uu.kapi.work',
        key: 'TEST_KEY==',
      );
      const emptyBuiltIn = LumeBuiltInServerConfig(
        idServer: '',
        relayServer: '',
        key: '',
      );
      const explicitOverride = LumeBuiltInServerConfig(
        idServer: 'uu.kapi.work',
        relayServer: 'uu.kapi.work',
        key: 'TEST_KEY==',
        apiServer: 'https://custom.api.test',
      );

      expect(
        resolveBuiltInApiServer(builtIn: kapiIdOnly),
        kKapiDeskDefaultApiServer,
      );
      expect(
        resolveBuiltInApiServer(
          builtIn: emptyBuiltIn,
          currentIdServer: ' UU.KAPI.WORK:21116 ',
        ),
        kKapiDeskDefaultApiServer,
      );
      expect(
        resolveBuiltInApiServer(
          builtIn: explicitOverride,
          currentIdServer: 'uu.kapi.work',
        ),
        'https://custom.api.test',
      );
      for (final thirdParty in ['id.example.test', '192.168.1.10', '']) {
        expect(
          resolveBuiltInApiServer(
            builtIn: emptyBuiltIn,
            currentIdServer: thirdParty,
          ),
          isEmpty,
          reason: 'host=$thirdParty',
        );
      }
      expect(
        resolveBuiltInApiServer(
          builtIn: kapiIdOnly,
          currentIdServer: 'id.example.test',
        ),
        isEmpty,
      );
    });

    test('uu.kapi.work clean install without LUMEDESK_API_SERVER bootstraps once',
        () async {
      final binding = _BootstrapBinding();
      platformFFI.setBindingForTesting(binding);
      const builtIn = LumeBuiltInServerConfig(
        idServer: 'uu.kapi.work',
        relayServer: 'uu.kapi.work',
        key: 'TEST_KEY==',
      );

      await ensureLumeDeskMobileDefaults(builtInServer: builtIn);
      expect(binding.options['custom-rendezvous-server'], 'uu.kapi.work');
      expect(binding.options['api-server'], kKapiDeskDefaultApiServer);
      expect(binding.local[kOptionLumeApiServerDefaultsInit],
          kKapiDeskDefaultApiServer);
      expect(binding.local[kOptionLumeApiServerAutoBoundId], 'uu.kapi.work');
      expect(binding.tokensAtServerWrite, everyElement(''));

      // User manually clears api-server -> respected on subsequent launches.
      binding.options['api-server'] = '';
      binding.local['access_token'] = 'active-session';
      await ensureLumeDeskMobileDefaults(builtInServer: builtIn);
      expect(binding.options['api-server'], isEmpty);
      expect(binding.local['access_token'], 'active-session');

      // User manually edits api-server -> respected on subsequent launches.
      binding.options['api-server'] = 'https://self-hosted.api.test';
      await ensureLumeDeskMobileDefaults(builtInServer: builtIn);
      expect(binding.options['api-server'], 'https://self-hosted.api.test');
      expect(binding.local['access_token'], 'active-session');
    });

    test(
        'existing 1.5.3+215 uu.kapi.work install bootstraps API with or without dart-define',
        () async {
      final configs = [
        const LumeBuiltInServerConfig(
          idServer: 'uu.kapi.work',
          relayServer: 'uu.kapi.work',
          key: 'TEST_KEY==',
        ),
        const LumeBuiltInServerConfig(
          idServer: '',
          relayServer: '',
          key: '',
        ),
      ];

      for (final builtIn in configs) {
        final binding = _BootstrapBinding();
        binding.options['custom-rendezvous-server'] = 'UU.KAPI.WORK:21116';
        binding.options['api-server'] = '';
        binding.local[kOptionLumeServerDefaultsInit] = 'uu.kapi.work';
        platformFFI.setBindingForTesting(binding);

        await ensureLumeDeskMobileDefaults(builtInServer: builtIn);
        expect(binding.options['api-server'], kKapiDeskDefaultApiServer);
        expect(binding.local[kOptionLumeApiServerDefaultsInit],
            kKapiDeskDefaultApiServer);
        expect(binding.tokensAtServerWrite, everyElement(''));
        expect(binding.local['access_token'], isEmpty);
        expect(binding.cacheCleared, isTrue);

        // Clearing api-server after bootstrap is respected on next launch.
        binding.options['api-server'] = '';
        binding.local['access_token'] = 'fresh-session';
        await ensureLumeDeskMobileDefaults(builtInServer: builtIn);
        expect(binding.options['api-server'], isEmpty);
        expect(binding.local['access_token'], 'fresh-session');
      }
    });

    test('explicit LUMEDESK_API_SERVER overrides KapiDesk default', () async {
      final binding = _BootstrapBinding();
      binding.options['custom-rendezvous-server'] = 'uu.kapi.work';
      binding.local[kOptionLumeServerDefaultsInit] = 'uu.kapi.work';
      platformFFI.setBindingForTesting(binding);

      await ensureLumeDeskMobileDefaults(
        builtInServer: const LumeBuiltInServerConfig(
          idServer: 'uu.kapi.work',
          relayServer: 'uu.kapi.work',
          key: 'TEST_KEY==',
          apiServer: 'https://custom.api.test',
        ),
      );
      expect(binding.options['api-server'], 'https://custom.api.test');
      expect(binding.local[kOptionLumeApiServerDefaultsInit],
          'https://custom.api.test');
    });

    test(
        'explicit API accepts the KapiDesk host on a custom port or with a DNS root dot',
        () {
      const builtIn = LumeBuiltInServerConfig(
          idServer: 'uu.kapi.work',
          relayServer: '',
          key: '',
          apiServer: 'https://override.test');
      for (final id in ['uu.kapi.work:31116', 'UU.KAPI.WORK.:31116']) {
        expect(
            computeLumeApiServerBootstrapUpdate(
              builtIn: builtIn,
              apiInitFlag: '',
              currentIdServer: id,
              currentApiServer: '',
            ),
            'https://override.test');
      }
    });

    test('non-KapiDesk ID servers without explicit API never get kapidesk-api',
        () async {
      for (final host in ['id.example.test', '192.168.1.10']) {
        final binding = _BootstrapBinding();
        binding.options['custom-rendezvous-server'] = host;
        platformFFI.setBindingForTesting(binding);

        await ensureLumeDeskMobileDefaults(
          builtInServer: const LumeBuiltInServerConfig(
            idServer: '',
            relayServer: '',
            key: '',
          ),
        );
        expect(binding.options['api-server'], isNull, reason: 'host=$host');
        expect(binding.local[kOptionLumeApiServerDefaultsInit], isNull,
            reason: 'host=$host');
        expect(binding.local['access_token'], 'old-session',
            reason: 'host=$host');
      }
    });
  });

  test(
      'retired ID migration preserves a custom API and its live session in both directions',
      () async {
    const kapi = 'uu.kapi.work';
    const other = 'old.example.test';
    for (final (from, to) in [(other, kapi), (kapi, other)]) {
      final binding = _BootstrapBinding();
      platformFFI.setBindingForTesting(binding);
      binding.options['custom-rendezvous-server'] = from;
      binding.options['api-server'] = 'https://user-api.test';
      binding.local[kOptionLumeServerDefaultsInit] = from;
      if (from == kapi) {
        binding.local[kOptionLumeApiServerDefaultsInit] =
            kKapiDeskDefaultApiServer;
        binding.local[kOptionLumeApiServerAutoBoundId] = from;
      }
      await ensureLumeDeskMobileDefaults(
          builtInServer: LumeBuiltInServerConfig(
              idServer: to,
              relayServer: to,
              key: '',
              migrateFromServers: from));

      expect(binding.options['custom-rendezvous-server'], to);
      expect(binding.options['api-server'], 'https://user-api.test');
      expect(binding.local['access_token'], 'old-session');
      expect(binding.local['user_info'], 'old-account');
      expect(binding.cacheCleared, isFalse);
      expect(binding.groupCache, 'old-session');
      expect(binding.local[kOptionLumeApiServerAutoBoundId] ?? '', isEmpty);
    }
  });

  test('Settings releases the untouched automatic API when leaving its ID host',
      () {
    const kapi = 'uu.kapi.work';
    const automatic = kKapiDeskDefaultApiServer;
    const custom = 'https://user-api.test';
    ({String apiServer, bool releaseBinding}) save(
            String nextId, String submitted,
            {String bound = kapi, String saved = automatic}) =>
        resolveApiServerAfterSettingsSave(
            autoBoundId: bound,
            automaticApi: automatic,
            currentApiServer: saved,
            submittedApiServer: submitted,
            nextIdServer: nextId);

    final leaving = save('home.lan', automatic);
    expect(leaving, (apiServer: '', releaseBinding: true));
    expect(lumeApiOriginChanged(kapi, automatic, 'home.lan', leaving.apiServer),
        isTrue);
    expect(save('UU.KAPI.WORK.:31116', automatic),
        (apiServer: automatic, releaseBinding: false));
    expect(save('home.lan', custom), (apiServer: custom, releaseBinding: true));
    expect(save('home.lan', '$automatic/'),
        (apiServer: '$automatic/', releaseBinding: true));
    expect(save(kapi, custom), (apiServer: custom, releaseBinding: true));
    expect(save('home.lan', automatic, saved: custom),
        (apiServer: automatic, releaseBinding: true));
    expect(save('home.lan', automatic, bound: ''),
        (apiServer: automatic, releaseBinding: false));
  });

  test('bootstrap invalidates the old session before changing endpoints', () async {
    for (final api in ['', 'https://api.example.test']) {
      final binding = _BootstrapBinding();
      platformFFI.setBindingForTesting(binding);
      final builtIn = LumeBuiltInServerConfig(
        idServer: 'new.example.test',
        migrateFromServers: 'old.example.test',
        relayServer: '',
        key: '',
        apiServer: api,
      );
      binding.options['custom-rendezvous-server'] = 'third-party.test';
      await ensureLumeDeskMobileDefaults(builtInServer: builtIn);
      expect(binding.local[kOptionLumeApiServerDefaultsInit], isNull);
      expect(binding.local['access_token'], 'old-session');

      if (api.isEmpty) {
        binding.local[kOptionLumeServerDefaultsInit] = 'old.example.test';
        binding.local[kOptionLumeApiServerDefaultsInit] =
            'https://old-api.test';
        binding.options['custom-rendezvous-server'] = 'old.example.test';
        binding.options['api-server'] = 'https://old-api.test';
      } else {
        binding.options['custom-rendezvous-server'] = builtIn.idServer;
      }
      await ensureLumeDeskMobileDefaults(builtInServer: builtIn);
      expect(binding.options['api-server'], api);
      expect(binding.tokensAtServerWrite, isNotEmpty);
      expect(binding.tokensAtServerWrite, everyElement(''));
      expect(binding.local['user_info'], isEmpty);
      expect(binding.cacheCleared, isTrue);
      expect(binding.groupCache, isEmpty);
      if (api.isNotEmpty) {
        expect(binding.local[kOptionLumeApiServerDefaultsInit], api);
        binding.options['api-server'] = '';
        binding.local['access_token'] = 'current-session';
        await ensureLumeDeskMobileDefaults(
          builtInServer: LumeBuiltInServerConfig(
            idServer: builtIn.idServer,
            relayServer: '',
            key: '',
            apiServer: 'https://later-api.test',
          ),
        );
        expect(binding.options['api-server'], isEmpty);
        expect(binding.local['access_token'], 'current-session');
      }
    }
  });

  test('backfilling the API keeps session data only for the derived HTTP origin',
      () async {
    for (final scheme in ['http', 'https']) {
      final binding = _BootstrapBinding();
      binding.options['custom-rendezvous-server'] = 'ID.EXAMPLE.TEST:21116';
      platformFFI.setBindingForTesting(binding);
      final api = '$scheme://id.example.test:21114/';
      await ensureLumeDeskMobileDefaults(
        builtInServer: LumeBuiltInServerConfig(
          idServer: 'id.example.test',
          relayServer: '',
          key: '',
          apiServer: api,
        ),
      );
      expect(binding.options['api-server'], api);
      final sameOrigin = scheme == 'http';
      expect(binding.local['access_token'], sameOrigin ? 'old-session' : '');
      expect(binding.local['user_info'], sameOrigin ? 'old-account' : '');
      expect(binding.cacheCleared, !sameOrigin);
      expect(binding.groupCache, sameOrigin ? 'old-session' : '');
    }
  });

  test('HTTPS port 21114 uses the default port unless explicitly allowed', () {
    const host = 'id.example.test';
    final binding = _BootstrapBinding();
    platformFFI.setBindingForTesting(binding);
    for (final allow in ['', 'Y']) {
      binding.allowHttps21114 = allow;
      for (final defaultUrl in ['https://$host', 'https://$host:443']) {
        final changed =
            lumeApiOriginChanged(host, 'https://$host:21114/', host, defaultUrl);
        expect(changed, allow == 'Y');
      }
    }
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
