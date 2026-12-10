import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/kapi_pure_sso_dialog.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_sso_login.dart';
import 'package:flutter_hbb/models/kapi_client_bootstrap.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final validKey = base64Encode(Uint8List.fromList(List.filled(32, 7)));

  group('parseKapiClientConfig', () {
    test('parses valid nested client_config and defaults relay_server', () {
      final cfg = parseKapiClientConfig({
        'access_token': 'tok',
        'client_config': {
          'id_server': 'uu.kapi.work',
          'key': validKey,
          'api_server': 'https://kapidesk-api.kapi.work',
          'ice_servers': 'stun:uu.kapi.work:21116,stun:stun.hitv.com:3478',
          'direct_server': 'N',
          'enable_remote_restart': 'N',
        },
      });
      expect(cfg, isNotNull);
      expect(cfg!.idServer, 'uu.kapi.work');
      expect(cfg.relayServer, 'uu.kapi.work');
      expect(cfg.key, validKey);
      expect(cfg.apiServer, 'https://kapidesk-api.kapi.work');
      expect(cfg.directServer, 'N');
      expect(cfg.enableRemoteRestart, 'N');
    });

    test('parses direct client_config payload from /api/client-config', () {
      final cfg = parseKapiClientConfig({
        'id_server': 'uu.kapi.work:21116',
        'relay_server': 'relay.kapi.work:21117',
        'key': validKey,
      });
      expect(cfg, isNotNull);
      expect(cfg!.idServer, 'uu.kapi.work:21116');
      expect(cfg.relayServer, 'relay.kapi.work:21117');
    });

    test('rejects malformed or unsafe fields', () {
      expect(parseKapiClientConfig(null), isNull);
      expect(parseKapiClientConfig({'access_token': 'tok'}), isNull);
      expect(
        parseKapiClientConfig({
          'client_config': {'id_server': 'https://uu.kapi.work', 'key': validKey}
        }),
        isNull,
      );
      expect(
        parseKapiClientConfig({
          'client_config': {'id_server': 'uu.kapi.work', 'key': 'short'}
        }),
        isNull,
      );
      expect(
        parseKapiClientConfig({
          'client_config': {
            'id_server': 'uu.kapi.work',
            'key': validKey,
            'direct_server': 'true',
          }
        }),
        isNull,
      );
      expect(
        parseKapiClientConfig({
          'client_config': {
            'id_server': 'uu.kapi.work',
            'key': validKey,
            'ice_servers': "stun:bad'host",
          }
        }),
        isNull,
      );
    });
  });

  group('computeKapiClientBootstrapOptions', () {
    final cfg = KapiClientBootstrapConfig(
      idServer: 'uu.kapi.work',
      relayServer: 'uu.kapi.work',
      key: validKey,
      apiServer: 'https://kapidesk-api.kapi.work',
      iceServers: 'stun:uu.kapi.work:21116,stun:stun.hitv.com:3478',
      directServer: 'N',
      enableRemoteRestart: 'N',
    );

    test('bootstraps fresh empty install after official KapiDesk SSO', () {
      final updates = computeKapiClientBootstrapOptions(
        config: cfg,
        currentOptions: {'api-server': 'https://kapidesk-api.kapi.work'},
        effectiveApiServer: 'https://kapidesk-api.kapi.work',
      );
      expect(updates['custom-rendezvous-server'], 'uu.kapi.work');
      expect(updates['relay-server'], 'uu.kapi.work');
      expect(updates['key'], validKey);
      expect(updates['ice-servers'], cfg.iceServers);
      expect(updates['direct-server'], 'N');
      expect(updates['enable-remote-restart'], 'N');
      expect(updates['enable-lan-discovery'], 'Y');
      expect(updates['disable-udp'], 'N');
      expect(updates['enable-hwcodec'], 'Y');
      expect(updates['enable-abr'], 'Y');
      expect(updates.containsKey('api-server'), isFalse);
    });

    test('repairs missing key on existing uu.kapi.work while preserving user flags', () {
      final updates = computeKapiClientBootstrapOptions(
        config: cfg,
        currentOptions: {
          'custom-rendezvous-server': 'uu.kapi.work',
          'relay-server': 'uu.kapi.work',
          'api-server': 'https://kapidesk-api.kapi.work',
          'direct-server': 'Y',
          'enable-remote-restart': 'Y',
        },
        effectiveApiServer: 'https://kapidesk-api.kapi.work',
      );
      expect(updates['key'], validKey);
      expect(updates['ice-servers'], cfg.iceServers);
      expect(updates.containsKey('direct-server'), isFalse);
      expect(updates.containsKey('enable-remote-restart'), isFalse);
      expect(updates.containsKey('enable-hwcodec'), isFalse);
    });

    test('never hijacks third-party ID server or non-KapiDesk API server', () {
      expect(
        computeKapiClientBootstrapOptions(
          config: cfg,
          currentOptions: {
            'custom-rendezvous-server': 'rs.other-company.com',
            'api-server': 'https://kapidesk-api.kapi.work',
          },
          effectiveApiServer: 'https://kapidesk-api.kapi.work',
        ),
        isEmpty,
      );
      expect(
        computeKapiClientBootstrapOptions(
          config: cfg,
          currentOptions: {},
          effectiveApiServer: 'https://other-api.example.com',
        ),
        isEmpty,
      );
    });
  });

  group('applyKapiClientConfigPayload & explicit SSO api-server default', () {
    test('writes merged global options and missing local P2P options atomically',
        () async {
      String? writtenJson;
      final localWritten = <String, String>{};
      final existingLocal = <String, String>{'relay-fallback-delay': '3.0'};

      final applied = await applyKapiClientConfigPayload(
        {
          'client_config': {
            'id_server': 'uu.kapi.work',
            'relay_server': 'uu.kapi.work',
            'key': validKey,
            'api_server': 'https://kapidesk-api.kapi.work',
            'ice_servers': 'stun:uu.kapi.work:21116',
            'direct_server': 'N',
            'enable_remote_restart': 'N',
          },
        },
        readOptionsJson: () => jsonEncode({
          'api-server': 'https://kapidesk-api.kapi.work',
          'custom-user-opt': 'keep-me',
        }),
        writeOptionsJson: (j) async => writtenJson = j,
        readApiServer: () async => 'https://kapidesk-api.kapi.work',
        readLocalOption: (k) => existingLocal[k] ?? '',
        writeLocalOption: (k, v) async => localWritten[k] = v,
      );

      expect(applied, isTrue);
      expect(writtenJson, isNotNull);
      final merged = jsonDecode(writtenJson!) as Map<String, dynamic>;
      expect(merged['custom-user-opt'], 'keep-me');
      expect(merged['custom-rendezvous-server'], 'uu.kapi.work');
      expect(merged['relay-server'], 'uu.kapi.work');
      expect(merged['key'], validKey);
      expect(localWritten['enable-tcp-punch'], 'Y');
      expect(localWritten['enable-ipv6-punch'], 'Y');
      expect(localWritten.containsKey('relay-fallback-delay'), isFalse);
    });

    test('pure SSO api-server default allows empty ID server only when opted in',
        () {
      expect(
        computeKapiSsoApiServerDefault(
          currentIdServer: '',
          currentApiServer: '',
        ),
        isNull,
      );
      expect(
        computeKapiSsoApiServerDefault(
          currentIdServer: '',
          currentApiServer: '',
          allowEmptyIdServer: true,
        ),
        kKapiSsoDefaultApiServer,
      );
      expect(
        computeKapiSsoApiServerDefault(
          currentIdServer: 'rs.thirdparty.test',
          currentApiServer: '',
          allowEmptyIdServer: true,
        ),
        isNull,
      );
    });

    test('macOS explicit SSO login bootstraps empty ID + API server', () {
      expect(
        computeKapiMacApiServerDefault(
          currentIdServer: '',
          currentApiServer: '',
          initFlag: '',
          forceForExplicitLogin: false,
        ),
        isNull,
      );
      expect(
        computeKapiMacApiServerDefault(
          currentIdServer: '',
          currentApiServer: '',
          initFlag: '',
          forceForExplicitLogin: true,
        ),
        kKapiMacDefaultApiServer,
      );
      expect(
        computeKapiMacApiServerDefault(
          currentIdServer: 'rs.other.test',
          currentApiServer: '',
          initFlag: '',
          forceForExplicitLogin: true,
        ),
        isNull,
      );
    });

    test('completeKapiDesktopSsoAuthBody forwards authBody to client_config bootstrap',
        () async {
      String? persistedToken;
      Map<String, dynamic>? trustArg;
      Map<String, dynamic>? configArg;

      final ok = await completeKapiDesktopSsoAuthBody(
        {
          'type': 'access_token',
          'access_token': 'fresh-token',
          'client_config': {'id_server': 'uu.kapi.work', 'key': validKey},
        },
        parseAuthBody: (body) => LoginResponse(
          type: 'access_token',
          access_token: body['access_token']?.toString(),
        ),
        persistAccessToken: (t) async => persistedToken = t,
        applyTrustPayload: (b) async => trustArg = b,
        applyClientConfig: (b) async {
          configArg = b;
          return true;
        },
      );

      expect(ok, isTrue);
      expect(persistedToken, 'fresh-token');
      expect(trustArg?['access_token'], 'fresh-token');
      expect((configArg?['client_config'] as Map?)?['id_server'], 'uu.kapi.work');
    });
  });
}
