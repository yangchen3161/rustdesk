import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart'
    show MaterialApp, SizedBox, TextFormField;
import 'package:flutter_hbb/common.dart'
    show
        MyTheme,
        OverlayDialogManager,
        ServerConfig,
        gFFI,
        globalKey,
        initGlobalFFI,
        isMobile,
        isTest,
        setServerConfig;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mobile/lume_defaults.dart';
import 'package:flutter_hbb/mobile/widgets/dialog.dart'
    show showServerSettingsWithValue;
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
  String? interruptBefore;

  void _checkWrite(String key) {
    if (interruptBefore == key) {
      interruptBefore = null;
      throw StateError('Interrupted before writing $key');
    }
  }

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
    _checkWrite(key);
    local[key] = value;
  }

  @override
  Future<void> mainSetOption(
      {required String key, required String value, dynamic hint}) async {
    _checkWrite(key);
    tokensAtServerWrite.add(local['access_token']!);
    options[key] = value;
  }

  @override
  Future<void> mainClearAb({dynamic hint}) async {
    _checkWrite('address book');
    cacheCleared = true;
  }

  @override
  Future<void> mainSaveGroup({required String json, dynamic hint}) async {
    _checkWrite('group');
    groupCache = json;
  }
}

class _SettingsBinding extends _BootstrapBinding {
  final logoutResponse = Completer<String?>();
  final requests = <(String, String)>[];
  final signedInEndpoints = <String>[];
  final apiReads = <String>[];
  final validation = Completer<String>();
  final validatedServers = <String>[];

  @override
  Future<String> mainTestIfValidServer(
      {required String server, required bool testWithProxy, dynamic hint}) {
    validatedServers.add(server);
    return validation.future;
  }

  String _resolve(String api, String id) {
    if (api.isEmpty) return 'http://$id:21114';
    return api.endsWith('/') ? api.substring(0, api.length - 1) : api;
  }

  @override
  Future<String> mainGetApiServer({dynamic hint}) async {
    final api =
        _resolve(options['api-server']!, options['custom-rendezvous-server']!);
    apiReads.add(api);
    return api;
  }

  @override
  Future<void> mainSetOption(
      {required String key, required String value, dynamic hint}) async {
    await super.mainSetOption(key: key, value: value);
    if (local['access_token']!.isNotEmpty) {
      signedInEndpoints.add(await mainGetApiServer());
    }
  }

  @override
  String mainGetCommonSync({required String key, dynamic hint}) {
    final [api, id] =
        jsonDecode(key.substring('resolve-api-server:'.length)) as List;
    return jsonEncode({'url': _resolve(api, id)});
  }

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;
  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';
  @override
  bool isDisableAccount({dynamic hint}) => false;
  @override
  bool isDisableAb({dynamic hint}) => false;
  @override
  bool isDisableGroupPanel({dynamic hint}) => false;
  @override
  Future<String> mainGetMyId({dynamic hint}) async => 'device';
  @override
  Future<String> mainGetUuid({dynamic hint}) async => 'uuid';
  @override
  Future<void> mainClearGroup({dynamic hint}) async => groupCache = '';
  @override
  Future<void> mainHttpRequest(
      {required String url,
      required String method,
      String? body,
      required String header,
      dynamic hint}) async {
    requests.add((url, jsonDecode(header)['Authorization'] as String));
  }

  @override
  Future<String?> mainGetHttpStatus({required String url, dynamic hint}) =>
      logoutResponse.future;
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
        'api-server': kKapiDeskDefaultApiServer,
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

    test('an interrupted clean install keeps its recorded API owner', () async {
      const target = LumeBuiltInServerConfig(
          idServer: 'uu.kapi.work', relayServer: '', key: '');
      for (final key in [
        kOptionLumeApiServerDefaultsInit,
        'custom-rendezvous-server'
      ]) {
        final binding = _BootstrapBinding()..interruptBefore = key;
        platformFFI.setBindingForTesting(binding);
        await ensureLumeDeskMobileDefaults(builtInServer: target);
        expect(binding.interruptBefore, isNull);
        expect(binding.options['api-server'], kKapiDeskDefaultApiServer);
        await ensureLumeDeskMobileDefaults(builtInServer: target);
        expect(binding.local[kOptionLumeApiServerDefaultsInit],
            kKapiDeskDefaultApiServer);
        expect(binding.local[kOptionLumeApiServerAutoBoundId], target.idServer);
        expect(binding.options['custom-rendezvous-server'], target.idServer);
      }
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
            {String bound = kapi,
            String saved = automatic,
            bool form = true}) =>
        resolveApiServerAfterSettingsSave(
            autoBoundId: bound,
            automaticApi: automatic,
            currentApiServer: saved,
            currentIdServer: bound,
            submittedApiServer: submitted,
            nextIdServer: nextId,
            fromSettingsForm: form);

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
    expect(save('home.lan', automatic, form: false),
        (apiServer: automatic, releaseBinding: true));
    expect(save(kapi, automatic, bound: '', form: false),
        (apiServer: automatic, releaseBinding: false));
    expect(save('tenant.test:31116', automatic, bound: 'tenant.test:21116'),
        (apiServer: '', releaseBinding: true));
  });

  test(
      'retirement transfers the owned API or consumes ownership when there is no destination API',
      () async {
    const kapi = 'uu.kapi.work';
    const tenant = 'tenant.test';
    const explicit = 'https://api.tenant.test';
    for (final (from, to, override, expected) in [
      (tenant, kapi, '', kKapiDeskDefaultApiServer),
      (kapi, tenant, explicit, explicit),
      (kapi, tenant, '', ''),
    ]) {
      final binding = _BootstrapBinding();
      platformFFI.setBindingForTesting(binding);
      await ensureLumeDeskMobileDefaults(
          builtInServer: LumeBuiltInServerConfig(
              idServer: from,
              relayServer: '',
              key: '',
              apiServer: from == tenant ? explicit : ''));
      if (from == kapi) {
        binding.options['custom-rendezvous-server'] = 'UU.KAPI.WORK.:31116';
      }
      binding.local['access_token'] = 'signed-in';
      await ensureLumeDeskMobileDefaults(
          builtInServer: LumeBuiltInServerConfig(
              idServer: to,
              relayServer: '',
              key: '',
              apiServer: override,
              migrateFromServers: from));
      expect(binding.options['api-server'], expected);
      expect(binding.local[kOptionLumeApiServerDefaultsInit],
          expected.isEmpty ? 'Y' : expected);
      expect(binding.local[kOptionLumeApiServerAutoBoundId],
          expected.isEmpty ? '' : to);
      expect(binding.local['access_token'], isEmpty);

      if (expected.isEmpty) {
        binding.options['api-server'] = kKapiDeskDefaultApiServer;
        binding.local['access_token'] = 'new-session';
        binding.local['user_info'] = 'new-account';
        await ensureLumeDeskMobileDefaults(
            builtInServer: LumeBuiltInServerConfig(
                idServer: 'next.test',
                relayServer: '',
                key: '',
                migrateFromServers: to));
        expect(binding.options['custom-rendezvous-server'], 'next.test');
        expect(binding.options['api-server'], kKapiDeskDefaultApiServer);
        expect(binding.local['access_token'], 'new-session');
        expect(binding.local['user_info'], 'new-account');
      }
    }
  });

  test(
      'an old URL marker alone or a binding for another endpoint cannot claim a saved API',
      () async {
    for (final bound in ['', 'tenant.test:31116']) {
      final binding = _BootstrapBinding();
      platformFFI.setBindingForTesting(binding);
      binding.options['custom-rendezvous-server'] = 'tenant.test';
      binding.options['api-server'] = kKapiDeskDefaultApiServer;
      binding.local[kOptionLumeApiServerDefaultsInit] =
          kKapiDeskDefaultApiServer;
      binding.local[kOptionLumeApiServerAutoBoundId] = bound;
      await ensureLumeDeskMobileDefaults(
          builtInServer: const LumeBuiltInServerConfig(
              idServer: 'next.test',
              relayServer: '',
              key: '',
              migrateFromServers: 'tenant.test'));
      expect(binding.options['custom-rendezvous-server'], 'next.test');
      expect(binding.options['api-server'], kKapiDeskDefaultApiServer);
      expect(binding.local['access_token'], 'old-session');
      expect(binding.cacheCleared, isFalse);
    }
  });

  group('retired-server migration', () {
    const target = LumeBuiltInServerConfig(
        idServer: 'uu.kapi.work',
        relayServer: 'new-relay.test',
        key: 'new-key',
        migrateFromServers: 'tenant.test:21116,old.test');
    const oldApi = 'https://old-api.test';
    const migrationWrites = [
      'access_token',
      'user_info',
      'address book',
      'group',
      'relay-server',
      'key',
      'api-server',
      kOptionLumeApiServerAutoBoundId,
      kOptionLumeApiServerDefaultsInit,
      'custom-rendezvous-server',
      kOptionLumeServerDefaultsInit,
    ];

    _BootstrapBinding signedIn(String id) {
      final binding = _BootstrapBinding();
      platformFFI.setBindingForTesting(binding);
      binding.options['custom-rendezvous-server'] = id;
      binding.options['api-server'] = oldApi;
      binding.local[kOptionLumeServerDefaultsInit] = id;
      binding.local[kOptionLumeApiServerDefaultsInit] = oldApi;
      binding.local[kOptionLumeApiServerAutoBoundId] = id;
      return binding;
    }

    test(
        'retiring the default port preserves the API and bearer on another port',
        () async {
      for (final retired in ['tenant.test:21116', 'tenant.test']) {
        const id = 'tenant.test:31116';
        final binding = signedIn(id);
        await ensureLumeDeskMobileDefaults(
            builtInServer: LumeBuiltInServerConfig(
                idServer: target.idServer,
                relayServer: '',
                key: '',
                migrateFromServers: retired));
        expect(binding.options['custom-rendezvous-server'], id);
        expect(binding.options['api-server'], oldApi);
        expect(binding.local[kOptionLumeApiServerAutoBoundId], id);
        expect(binding.local['access_token'], 'old-session');
      }
    });

    test('a deliberate blank stays blank after migrating to KapiDesk',
        () async {
      final binding = signedIn('tenant.test');
      binding.options['api-server'] = '';
      binding.local[kOptionLumeApiServerDefaultsInit] = 'Y';
      binding.local[kOptionLumeApiServerAutoBoundId] = '';
      await ensureLumeDeskMobileDefaults(builtInServer: target);
      expect(binding.options['custom-rendezvous-server'], target.idServer);
      expect(binding.options['api-server'], '');
      expect(binding.local[kOptionLumeApiServerDefaultsInit], 'Y');
      expect(binding.local[kOptionLumeApiServerAutoBoundId], '');
      expect(binding.local['access_token'], isEmpty);
    });

    test('retirement recovers at every write with or without an API owner',
        () async {
      const oldId = 'old.test';
      for (final owned in [false, true]) {
        for (final key in migrationWrites) {
          final binding = signedIn(oldId)..interruptBefore = key;
          binding.options
              .addAll({'relay-server': 'old-relay.test', 'key': 'old-key'});
          if (!owned) {
            binding.options['api-server'] = '';
            binding.local.remove(kOptionLumeApiServerDefaultsInit);
            binding.local.remove(kOptionLumeApiServerAutoBoundId);
          }
          await ensureLumeDeskMobileDefaults(builtInServer: target);
          expect(binding.interruptBefore, isNull, reason: key);
          expect(binding.local[kOptionLumeServerDefaultsInit], oldId);
          expect(binding.options['custom-rendezvous-server'],
              key == kOptionLumeServerDefaultsInit ? target.idServer : oldId);
          await ensureLumeDeskMobileDefaults(builtInServer: target);
          expect(
              binding.options,
              {
                'custom-rendezvous-server': target.idServer,
                'relay-server': target.relayServer,
                'key': target.key,
                'api-server': kKapiDeskDefaultApiServer,
              },
              reason: 'interrupted at $key (owned=$owned)');
          expect(binding.local[kOptionLumeApiServerDefaultsInit],
              kKapiDeskDefaultApiServer);
          expect(
              binding.local[kOptionLumeApiServerAutoBoundId], target.idServer);
          expect(binding.local[kOptionLumeServerDefaultsInit], target.idServer);
          expect(binding.tokensAtServerWrite, everyElement(''));
          expect(binding.local['user_info'], isEmpty);
          expect(binding.cacheCleared, isTrue);
          expect(binding.groupCache, isEmpty);
        }
      }
    });

    test('a blank API survives an interrupted retirement and a later default',
        () async {
      const next = LumeBuiltInServerConfig(
          idServer: 'new.test',
          relayServer: 'relay.new.test',
          key: 'new-key',
          migrateFromServers: 'old.test');
      for (final key in migrationWrites) {
        final binding = _BootstrapBinding()..interruptBefore = key;
        platformFFI.setBindingForTesting(binding);
        binding.options
            .addAll({'custom-rendezvous-server': 'old.test', 'api-server': ''});
        binding.local[kOptionLumeServerDefaultsInit] = 'old.test';
        await ensureLumeDeskMobileDefaults(builtInServer: next);
        expect(binding.interruptBefore, isNull, reason: key);
        if (binding.options['custom-rendezvous-server'] == next.idServer) {
          expect(binding.local[kOptionLumeApiServerDefaultsInit], 'Y',
              reason: key);
        }
        await ensureLumeDeskMobileDefaults(builtInServer: next);
        expect(binding.options['custom-rendezvous-server'], next.idServer);
        expect(binding.local[kOptionLumeServerDefaultsInit], next.idServer);
        expect(binding.local[kOptionLumeApiServerDefaultsInit], 'Y',
            reason: key);
        expect(binding.local['access_token'], isEmpty);

        binding.local['access_token'] = 'new-session';
        await ensureLumeDeskMobileDefaults(
            builtInServer: LumeBuiltInServerConfig(
                idServer: next.idServer,
                relayServer: next.relayServer,
                key: next.key,
                apiServer: 'https://api.new.test'));
        expect(binding.options['api-server'], isEmpty, reason: key);
        expect(binding.mainGetLocalOption(key: kOptionLumeApiServerAutoBoundId),
            isEmpty);
        expect(binding.local['access_token'], 'new-session', reason: key);
      }
    });

    test('recovers older migrations which already wrote the destination ID',
        () async {
      for (final api in [oldApi, kKapiDeskDefaultApiServer]) {
        final binding = signedIn('old.test');
        binding.options['custom-rendezvous-server'] = target.idServer;
        binding.options['api-server'] = api;

        await ensureLumeDeskMobileDefaults(builtInServer: target);
        expect(binding.options['api-server'], kKapiDeskDefaultApiServer);
        expect(binding.local[kOptionLumeApiServerDefaultsInit],
            kKapiDeskDefaultApiServer);
        expect(binding.local[kOptionLumeApiServerAutoBoundId], target.idServer);
        expect(binding.local[kOptionLumeServerDefaultsInit], target.idServer);
      }
    });

    test('a derived API keeps the bearer on its destination at every write',
        () async {
      const oldId = 'old.test';
      const api = 'http://new.test:21114';
      const target = LumeBuiltInServerConfig(
          idServer: 'new.test',
          relayServer: 'new-relay.test',
          key: 'new-key',
          migrateFromServers: oldId);
      for (final key in [
        'relay-server',
        'key',
        'custom-rendezvous-server',
        'api-server',
        kOptionLumeApiServerDefaultsInit,
        kOptionLumeApiServerAutoBoundId,
        kOptionLumeServerDefaultsInit,
      ]) {
        final binding = _SettingsBinding()..interruptBefore = key;
        platformFFI.setBindingForTesting(binding);
        binding.options
            .addAll({'custom-rendezvous-server': oldId, 'api-server': api});
        binding.local.addAll({
          kOptionLumeServerDefaultsInit: oldId,
          kOptionLumeApiServerDefaultsInit: api,
          kOptionLumeApiServerAutoBoundId: oldId
        });

        await ensureLumeDeskMobileDefaults(builtInServer: target);
        expect(binding.interruptBefore, isNull, reason: key);
        expect(binding.local[kOptionLumeServerDefaultsInit], oldId);
        expect(await binding.mainGetApiServer(), api, reason: key);
        expect(binding.local['access_token'], 'old-session');

        await ensureLumeDeskMobileDefaults(builtInServer: target);
        expect(binding.options, {
          'custom-rendezvous-server': target.idServer,
          'api-server': '',
          'relay-server': target.relayServer,
          'key': target.key
        });
        expect(binding.local[kOptionLumeApiServerDefaultsInit], 'Y');
        expect(binding.local[kOptionLumeApiServerAutoBoundId], '');
        expect(binding.local[kOptionLumeServerDefaultsInit], target.idServer);
        expect(binding.signedInEndpoints, everyElement(api), reason: key);
        expect(binding.local['access_token'], 'old-session');
      }
    });

    const base = 'https://gateway.test/t';
    for (final (before, after, resolvedAfter) in [
      ('$base?route=', '$base/?route=', '$base/?route='),
      ('$base/.', '$base//', '$base/'),
    ]) {
      test(
          'bootstrap signs out when the account request changes from $before to $after',
          () async {
        final binding = signedIn('old.test');
        expect(lumeApiOriginChanged('old.test', before, 'new.test', after),
            isTrue);
        expect(
            lumeApiOriginChanged('old.test', before, 'new.test', after,
                resolved: (current: before, next: resolvedAfter)),
            isTrue);
        binding.options['api-server'] = before;
        binding.local[kOptionLumeApiServerDefaultsInit] = before;
        await ensureLumeDeskMobileDefaults(
            builtInServer: LumeBuiltInServerConfig(
                idServer: 'new.test',
                relayServer: '',
                key: '',
                apiServer: after,
                migrateFromServers: 'old.test'));
        expect(binding.options['api-server'], after);
        expect(binding.local['access_token'], isEmpty);
        expect(binding.tokensAtServerWrite, everyElement(''));
      });
    }
  });

  group('setServerConfig', () {
    const kapi = 'uu.kapi.work';
    const api = kKapiDeskDefaultApiServer;
    Future<_SettingsBinding> startSettings() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final binding = _SettingsBinding();
      platformFFI.setBindingForTesting(binding);
      final wasMobile = isMobile;
      final wasTest = isTest;
      addTearDown(() {
        isMobile = wasMobile;
        isTest = wasTest;
      });
      isTest = true;
      await initGlobalFFI();
      isMobile = true;
      binding.options['custom-rendezvous-server'] = kapi;
      binding.options['api-server'] = api;
      binding.local[kOptionLumeApiServerAutoBoundId] = kapi;
      binding.local[kOptionLumeApiServerDefaultsInit] = api;
      binding.local[kOptionEnableFlutterHttpOnRust] = 'Y';
      return binding;
    }

    test('an identical import makes the API explicit for later ID-only edits',
        () async {
      final binding = await startSettings();
      expect(
          await setServerConfig(
              null, null, ServerConfig(idServer: kapi, apiServer: api)),
          isTrue);
      expect(binding.options['api-server'], api);
      expect(binding.local[kOptionLumeApiServerDefaultsInit], 'Y');
      expect(binding.local[kOptionLumeApiServerAutoBoundId], '');
      await setServerConfig(
          null, null, ServerConfig(idServer: 'home.lan', apiServer: api),
          fromSettingsForm: true);
      expect(binding.options['api-server'], api);
      expect(binding.local['access_token'], 'old-session');
      expect(binding.requests, isEmpty);
    });

    test('unbound imports preserve the first KapiDesk API bootstrap', () async {
      final binding = await startSettings();
      binding.local.remove(kOptionLumeApiServerDefaultsInit);
      binding.local.remove(kOptionLumeApiServerAutoBoundId);
      binding.local['access_token'] = '';
      binding.options['custom-rendezvous-server'] = '';
      binding.options['api-server'] = '';
      for (final json in [
        '{"host":"office.test","api":"https://office.test"}',
        '{"host":"uu.kapi.work"}'
      ]) {
        expect(await setServerConfig(null, null, ServerConfig.decode(json)),
            isTrue);
      }
      await ensureLumeDeskMobileDefaults();
      expect(binding.options['api-server'], api);
      expect(binding.local[kOptionLumeApiServerAutoBoundId], kapi);
    });

    test('an imported destination API survives retirement and an ID-only edit',
        () async {
      final binding = await startSettings();
      binding.local.remove(kOptionLumeApiServerDefaultsInit);
      binding.local.remove(kOptionLumeApiServerAutoBoundId);
      expect(
          await setServerConfig(null, null,
              ServerConfig.decode('{"host":"old.test","api":"$api"}')),
          isTrue);
      expect(binding.local[kOptionLumeApiServerDefaultsInit], isNull);
      expect(binding.local[kOptionLumeApiServerAutoBoundId], isNull);
      await ensureLumeDeskMobileDefaults(
          builtInServer: const LumeBuiltInServerConfig(
              idServer: kapi,
              relayServer: '',
              key: '',
              migrateFromServers: 'old.test'));
      expect(binding.options['custom-rendezvous-server'], kapi);
      expect(binding.options['api-server'], api);
      expect(binding.local[kOptionLumeApiServerDefaultsInit], 'Y');
      expect(binding.local[kOptionLumeApiServerAutoBoundId], '');
      expect(binding.local['access_token'], 'old-session');
      expect(
          await setServerConfig(
              null, null, ServerConfig(idServer: 'home.lan', apiServer: api),
              fromSettingsForm: true),
          isTrue);
      expect(binding.options['custom-rendezvous-server'], 'home.lan');
      expect(binding.options['api-server'], api);
      expect(binding.local['access_token'], 'old-session');
      expect(binding.requests, isEmpty);
    });

    testWidgets('tapping Settings OK twice during validation submits once',
        (tester) async {
      final binding = await startSettings();
      binding.local['access_token'] = '';
      await tester.pumpWidget(MaterialApp(
          navigatorKey: globalKey,
          theme: MyTheme.lightTheme,
          home: const SizedBox()));
      showServerSettingsWithValue(ServerConfig(idServer: kapi, apiServer: api),
          OverlayDialogManager(), null,
          fromSettingsForm: true);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField).first, 'home.lan');
      final ok = find.text('OK');
      await tester.tap(ok);
      await tester.tap(ok);
      binding.validation.complete('');
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      expect(binding.validatedServers, ['home.lan']);
      expect(binding.options['custom-rendezvous-server'], 'home.lan');
      expect(binding.options['api-server'], isEmpty);
    });

    test('a DNS root dot preserves a tenant binding on the same port',
        () async {
      final binding = await startSettings();
      const tenant = 'tenant.test:21116';
      binding.options['custom-rendezvous-server'] = tenant;
      binding.local[kOptionLumeApiServerAutoBoundId] = tenant;
      await setServerConfig(null, null,
          ServerConfig(idServer: 'tenant.test.:21116', apiServer: api),
          fromSettingsForm: true);
      expect(binding.options['api-server'], api);
      expect(binding.local[kOptionLumeApiServerAutoBoundId], tenant);
      expect(binding.local['access_token'], 'old-session');
      expect(binding.requests, isEmpty);
    });

    final changedPath = ValueVariant({
      'https://gateway.test/tenant-b',
      'https://gateway.test/tenant-a////',
    });
    testWidgets('switching tenant paths logs out before endpoint writes',
        (tester) async {
      final binding = await startSettings();
      await tester.pumpWidget(
          MaterialApp(navigatorKey: globalKey, home: const SizedBox()));
      const first = 'https://gateway.test/tenant-a';
      final second = changedPath.currentValue!;
      binding.options['api-server'] = first;
      binding.local[kOptionLumeApiServerDefaultsInit] = first;
      expect(lumeApiOriginChanged(kapi, first, kapi, second), isTrue);
      expect(lumeApiOriginChanged(kapi, first, kapi, '$first/'), isFalse);
      expect(lumeApiOriginChanged(kapi, first, kapi, '$first//',
          resolved: (current: first, next: '$first/')), isTrue);
      final save = setServerConfig(
          null, null, ServerConfig(idServer: kapi, apiServer: second),
          fromSettingsForm: true);
      await tester.idle();
      expect(binding.requests, [('$first/api/logout', 'Bearer old-session')]);
      expect(binding.tokensAtServerWrite, isEmpty);
      binding.logoutResponse
          .complete('{"body":"","headers":{},"status_code":200}');
      expect(await save, isTrue);
      expect(binding.options['api-server'],
          second.endsWith('/') ? '$first///' : second);
      expect(binding.tokensAtServerWrite, everyElement(''));
    }, variant: changedPath);

    test('a failed save reports its error and lets the next import finish',
        () async {
      final binding = await startSettings();
      binding.interruptBefore = 'key';
      final first = setServerConfig(
          null, null, ServerConfig(idServer: kapi, apiServer: api));
      final second = setServerConfig(null, null,
          ServerConfig(idServer: kapi, apiServer: api, key: 'next'));
      await expectLater(first, throwsStateError);
      expect(await second, isTrue);
      expect(binding.options['key'], 'next');
    });

    test(
        'making the old derived API explicit keeps refreshes on the same origin throughout the save',
        () async {
      final binding = await startSettings();
      binding.options['api-server'] = '';
      binding.local[kOptionLumeApiServerAutoBoundId] = '';
      final original = await binding.mainGetApiServer();
      await setServerConfig(
          null, null, ServerConfig(idServer: 'home.lan', apiServer: original));
      expect(binding.signedInEndpoints, isNotEmpty);
      expect(binding.signedInEndpoints, everyElement(original));
      expect(binding.local['access_token'], 'old-session');
    });

    testWidgets(
        'a pending logout isolates refreshes and queues the next import',
        (tester) async {
      final binding = await startSettings();
      await tester.pumpWidget(
          MaterialApp(navigatorKey: globalKey, home: const SizedBox()));
      final save = setServerConfig(
          null, null, ServerConfig(idServer: 'home.lan', apiServer: api),
          fromSettingsForm: true);
      await tester.idle();
      expect(binding.requests, [('$api/api/logout', 'Bearer old-session')]);
      expect(binding.local['access_token'], isEmpty);
      await gFFI.userModel.refreshCurrentUser(refreshOtherModels: false);
      final imported = setServerConfig(null, null,
          ServerConfig(idServer: 'office.lan', apiServer: 'https://office.lan',
              key: 'imported'));
      await tester.idle();
      expect(binding.apiReads, [api]);
      expect(binding.tokensAtServerWrite, isEmpty);
      binding.logoutResponse
          .complete('{"body":"","headers":{},"status_code":200}');
      expect(await Future.wait([save, imported]), [true, true]);
      expect(binding.apiReads, [api, 'http://home.lan:21114']);
      expect(binding.options['custom-rendezvous-server'], 'office.lan');
      expect(binding.options['api-server'], 'https://office.lan');
      expect(binding.options['key'], 'imported');
      expect(binding.local['user_info'], isEmpty);
      expect(binding.cacheCleared, isTrue);
      expect(binding.groupCache, isEmpty);
      expect(binding.tokensAtServerWrite, everyElement(''));
      expect(binding.local[kOptionLumeApiServerDefaultsInit], 'Y');
      expect(binding.local[kOptionLumeApiServerAutoBoundId], '');
      await gFFI.userModel.refreshCurrentUser(refreshOtherModels: false);
      expect(binding.requests, [('$api/api/logout', 'Bearer old-session')]);
    });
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
        binding.local[kOptionLumeApiServerAutoBoundId] = 'old.example.test';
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

  test('making the dotted derived API explicit preserves the bearer', () async {
    const host = 'tenant.test.';
    const api = 'http://tenant.test.:21114';
    final binding = _BootstrapBinding();
    binding.options['custom-rendezvous-server'] = host;
    platformFFI.setBindingForTesting(binding);
    expect(lumeApiOriginChanged(host, '', host, api), isFalse);
    expect(lumeApiOriginChanged(host, '', host, 'http://tenant.test:21114'),
        isTrue);
    await ensureLumeDeskMobileDefaults(
        builtInServer: const LumeBuiltInServerConfig(
            idServer: host, relayServer: '', key: '', apiServer: api));
    expect(binding.options['api-server'], api);
    expect(binding.local['access_token'], 'old-session');
    expect(binding.cacheCleared, isFalse);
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

  test('API comparison applies Rust suffix rules to the full URL', () {
    platformFFI.setBindingForTesting(_BootstrapBinding());
    const base = 'https://gateway.test/t';
    const badPort = 'https://gateway.test:999999999999999999999/t';
    for (final api in ['http://my.test:21114', 'http://my.test:21114/']) {
      expect(lumeApiOriginChanged('my.test', '', 'my.test', api), isFalse);
    }
    for (final (before, after, changed) in [
      ('$base?route=', '$base/?route=', true),
      ('$base?route=a', '$base?route=b', true),
      ('$base?route=a/', '$base?route=a', false),
      ('$base?', base, true),
      ('$base#one', '$base#two', true),
      ('https://alice@gateway.test/t', 'https://bob@gateway.test/t', true),
      (
        'https://gateway.test:21114/tenant',
        'https://gateway.test/tenant',
        true
      ),
      ('https://gateway.test:21114/t?port=:21114/', '$base?port=', false),
      ('https://GATEWAY.TEST:443/t', base, false),
      (base, '$base/', false),
      ('$base//', '$base/', true),
      (badPort, '$badPort/', true),
    ]) {
      expect(lumeApiOriginChanged('', before, '', after), changed,
          reason: '$before vs $after');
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
        kOptionRelayFallbackDelay: '2.5',
        kOptionKeepAwakeDuringOutgoingSessions: 'Y',
        'disable-discovery-panel': 'Y',
        kOptionEnableCheckUpdate: 'N',
      });
      expect(plan.globalOptions, {
        kOptionDisableUdp: 'N',
        kOptionEnableHwcodec: 'Y',
        kOptionEnableAbr: 'Y',
        kOptionEnableLanDiscovery: 'N',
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
          kOptionEnableHwcodec: 'N',
          kOptionEnableAbr: 'N',
          kOptionEnableLanDiscovery: 'Y',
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
