import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/kapi_account_trust.dart';
import 'package:flutter_hbb/models/kapi_peer_thumbnail_store.dart';
import 'package:flutter_hbb/models/platform_model.dart';

const kKapiDeskDefaultIdServerHost = 'uu.kapi.work';
const kKapiDeskDefaultApiServer = 'https://kapidesk-api.kapi.work';

/// Build-time server configuration injected via `--dart-define=...` by release
/// scripts so server addresses/keys stay out of public git repositories.
class LumeBuiltInServerConfig {
  final String idServer;
  final String relayServer;
  final String key;
  final String apiServer;

  /// Comma-separated list of previous built-in ID server endpoints that should be
  /// automatically migrated once to [idServer] when existing users upgrade.
  final String migrateFromServers;

  const LumeBuiltInServerConfig({
    required this.idServer,
    required this.relayServer,
    required this.key,
    this.apiServer = '',
    this.migrateFromServers = '',
  });

  bool get hasServer => idServer.trim().isNotEmpty;

  bool _retires(String server) => migrateFromServers
      .split(',')
      .any((entry) => _sameIdServer(entry, server));

  static const LumeBuiltInServerConfig fromEnvironment =
      LumeBuiltInServerConfig(
    idServer: String.fromEnvironment('LUMEDESK_ID_SERVER'),
    relayServer: String.fromEnvironment('LUMEDESK_RELAY_SERVER'),
    key: String.fromEnvironment('LUMEDESK_SERVER_KEY'),
    apiServer: String.fromEnvironment('LUMEDESK_API_SERVER'),
    migrateFromServers: String.fromEnvironment('LUMEDESK_MIGRATE_FROM_SERVERS'),
  );
}

String _normalizeServerHost(String host) =>
    host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');

/// Computes which server options should be written on first launch or during a
/// one-time migration from a retired built-in server.
///
/// Rules:
/// - Only applies when a built-in server was provided at build time.
/// - On clean install ([initFlag] empty and [currentIdServer] empty): writes
///   the built-in server config.
/// - On upgrade from a retired built-in server ([currentIdServer] matches
///   an entry in [LumeBuiltInServerConfig.migrateFromServers] and [initFlag]
///   differs from the target endpoint):
///   migrates automatically once to the new built-in server.
/// - Never runs again once [initFlag] matches the target built-in server endpoint
///   (or legacy `'Y'` when [currentIdServer] is not a retired built-in host),
///   so user edits or clears in Settings -> ID/Relay Server are always respected.
Map<String, String> computeLumeServerBootstrapUpdates({
  required LumeBuiltInServerConfig builtIn,
  required String initFlag,
  required String currentIdServer,
  required String currentApiServer,
  String apiInitFlag = '',
  String autoBoundId = '',
}) {
  if (!builtIn.hasServer) {
    return const {};
  }

  final id = builtIn.idServer.trim();
  final flagNorm = initFlag.trim();

  if (flagNorm == id || _sameIdServer(id, flagNorm)) {
    return const {};
  }

  final isCleanInstall = flagNorm.isEmpty && currentIdServer.trim().isEmpty;
  final atTarget = _sameIdServer(id, currentIdServer);
  final isRetiredBuiltIn = !atTarget && builtIn._retires(currentIdServer);
  final savedApi = currentApiServer.trim();
  final previousApi = apiInitFlag.trim();
  final destinationApi =
      resolveBuiltInApiServer(builtIn: builtIn, currentIdServer: id);
  final matchesAutomaticApi = savedApi.isNotEmpty && savedApi == previousApi;
  // The ID can already be committed when releasing an API or resuming an older build.
  final apiWriteFinished = savedApi == destinationApi &&
      (savedApi.isEmpty || (previousApi.isNotEmpty && previousApi != 'Y'));
  final resuming = atTarget &&
      !_sameIdServer(id, autoBoundId) &&
      builtIn._retires(autoBoundId) &&
      (matchesAutomaticApi || apiWriteFinished);

  if (!isCleanInstall && !isRetiredBuiltIn && !resuming) {
    return const {};
  }

  final relay = builtIn.relayServer.trim();
  final key = builtIn.key.trim();
  final transferRetiredApi = isRetiredBuiltIn &&
      ((previousApi.isEmpty && savedApi.isEmpty) ||
          (matchesAutomaticApi && _sameIdServer(autoBoundId, currentIdServer)));
  final destinationOwner =
      destinationApi.isNotEmpty && _sameIdServer(autoBoundId, id);
  final pendingTransfer = isRetiredBuiltIn &&
      destinationOwner &&
      (matchesAutomaticApi || savedApi == destinationApi);
  final pendingInstall =
      isCleanInstall && destinationOwner && savedApi == destinationApi;

  return <String, String>{
    if (!resuming) 'custom-rendezvous-server': id,
    if (relay.isNotEmpty) 'relay-server': relay,
    if (key.isNotEmpty) 'key': key,
    if (resuming || transferRetiredApi || pendingTransfer || pendingInstall)
      'api-server': destinationApi,
  };
}

Uri? _idServerEndpoint(String raw, {bool preserveRootDot = false}) {
  final id = raw.trim();
  final authority =
      !id.startsWith('[') && ':'.allMatches(id).length > 1 ? '[$id]' : id;
  final uri = Uri.tryParse('//$authority');
  if (uri == null ||
      uri.host.isEmpty ||
      uri.path.isNotEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) return null;
  final host = preserveRootDot ? uri.host : _normalizeServerHost(uri.host);
  if (host.isEmpty) return null;
  try {
    return Uri(host: host, port: uri.hasPort ? uri.port : 21116);
  } on FormatException {
    // Uri can defer parsing an oversized port until its getter is read.
    return null;
  }
}

bool _isKapiDeskIdServer(String raw) {
  return _idServerEndpoint(raw)?.host == kKapiDeskDefaultIdServerHost;
}

bool _sameIdServer(String first, String second) {
  final a = _idServerEndpoint(first);
  if (a == null) return false;
  final b = _idServerEndpoint(second);
  return a == b ||
      (a.host == kKapiDeskDefaultIdServerHost && b?.host == a.host);
}

/// Resolves the effective built-in API server URL for [builtIn] and
/// [currentIdServer].
///
/// An explicit `--dart-define=LUMEDESK_API_SERVER` always takes precedence.
/// Otherwise, KapiDesk's known ID server host (`uu.kapi.work`) resolves to
/// [kKapiDeskDefaultApiServer], while third-party servers resolve to `''`.
String resolveBuiltInApiServer({
  required LumeBuiltInServerConfig builtIn,
  String currentIdServer = '',
}) {
  final explicit = builtIn.apiServer.trim();
  if (explicit.isNotEmpty) {
    return explicit;
  }
  final effectiveId =
      currentIdServer.trim().isNotEmpty ? currentIdServer : builtIn.idServer;
  if (_isKapiDeskIdServer(effectiveId)) {
    return kKapiDeskDefaultApiServer;
  }
  return '';
}

bool _canBootstrapApiServer(
    LumeBuiltInServerConfig builtIn, String currentIdServer) {
  if ((!builtIn.hasServer || _isKapiDeskIdServer(builtIn.idServer)) &&
      _isKapiDeskIdServer(currentIdServer)) return true;
  if (builtIn.apiServer.trim().isNotEmpty) {
    final target = _idServerEndpoint(builtIn.idServer);
    if (target != null) {
      return currentIdServer.trim().isEmpty ||
          _idServerEndpoint(currentIdServer) == target;
    }
    return false;
  }
  final effectiveId =
      currentIdServer.trim().isNotEmpty ? currentIdServer : builtIn.idServer;
  return _isKapiDeskIdServer(effectiveId);
}

({String apiServer, bool releaseBinding}) resolveApiServerAfterSettingsSave({
  required String autoBoundId,
  required String automaticApi,
  required String currentApiServer,
  required String submittedApiServer,
  required String currentIdServer,
  required String nextIdServer,
  required bool fromSettingsForm,
}) {
  if (autoBoundId.isEmpty) {
    return (apiServer: submittedApiServer, releaseBinding: false);
  }
  if (!fromSettingsForm ||
      automaticApi.isEmpty ||
      currentApiServer != automaticApi ||
      submittedApiServer != currentApiServer ||
      !_sameIdServer(autoBoundId, currentIdServer)) {
    return (apiServer: submittedApiServer, releaseBinding: true);
  }
  if (!_sameIdServer(autoBoundId, nextIdServer)) {
    return (apiServer: '', releaseBinding: true);
  }
  return (apiServer: submittedApiServer, releaseBinding: false);
}

/// Account sessions are scoped to the API base, including a gateway's tenant path.
bool lumeApiOriginChanged(
    String currentId, String currentApi, String nextId, String nextApi,
    {({String current, String next})? resolved}) {
  final hasResolvedUrls = resolved != null &&
      (resolved.current.isNotEmpty || resolved.next.isNotEmpty);
  if (hasResolvedUrls) {
    if (resolved.current == resolved.next) return false;
    if (resolved.current.isEmpty || resolved.next.isEmpty) return true;
    currentApi = resolved.current;
    nextApi = resolved.next;
  }
  if (currentApi.trim() == nextApi.trim() &&
      (currentApi.trim().isNotEmpty || currentId == nextId)) return false;

  Uri? origin(String id, String api) {
    const accountPath = '/api/currentUser';
    var raw = api.trim();
    if (raw.isEmpty) {
      final server = _idServerEndpoint(id, preserveRootDot: true);
      if (server == null || server.port <= 2) return null;
      return Uri(
          scheme: 'http',
          host: server.host,
          port: server.port - 2,
          path: accountPath);
    }
    // get_api_server applies its suffix rules to the full string before parsing.
    if (!hasResolvedUrls) {
      if (raw.endsWith('/')) raw = raw.substring(0, raw.length - 1);
      if (raw.startsWith('https') &&
          raw.endsWith(':21114') &&
          bind.mainGetBuildinOption(key: 'allow-https-21114') != 'Y') {
        raw = raw.replaceAll(':21114', '');
      }
    }
    final uri = Uri.tryParse('$raw$accountPath');
    if (uri == null ||
        uri.host.isEmpty ||
        (uri.scheme != 'https' && uri.scheme != 'http')) return null;
    try {
      uri.port; // Uri can defer port validation until this getter is read.
      return uri;
    } on FormatException {
      return null;
    }
  }

  final next = origin(nextId, nextApi);
  final previous = origin(currentId, currentApi);
  return previous == null || previous != next;
}

String? computeLumeApiServerBootstrapUpdate({
  required LumeBuiltInServerConfig builtIn,
  required String apiInitFlag,
  required String currentIdServer,
  required String currentApiServer,
}) {
  final targetApi = resolveBuiltInApiServer(
    builtIn: builtIn,
    currentIdServer: currentIdServer,
  );
  if (targetApi.isEmpty ||
      apiInitFlag.trim().isNotEmpty ||
      currentApiServer.trim().isNotEmpty ||
      !_canBootstrapApiServer(builtIn, currentIdServer)) {
    return null;
  }
  return targetApi;
}

/// Planned one-time mobile default updates across local, global, and user
/// session-default option namespaces.
class LumeNetworkBootstrapPlan {
  final Map<String, String> localOptions;
  final Map<String, String> globalOptions;
  final Map<String, String> userDefaultOptions;

  const LumeNetworkBootstrapPlan({
    required this.localOptions,
    required this.globalOptions,
    required this.userDefaultOptions,
  });

  bool get isEmpty =>
      localOptions.isEmpty &&
      globalOptions.isEmpty &&
      userDefaultOptions.isEmpty;
}

/// Computes one-time default network, connection, and display options for
/// LumeDesk mobile builds without clobbering any explicitly set user values.
LumeNetworkBootstrapPlan computeLumeNetworkBootstrapPlan({
  required String initFlag,
  required Map<String, String> currentLocalOptions,
  required Map<String, String> currentGlobalOptions,
  required Map<String, String> currentUserDefaultOptions,
}) {
  if (initFlag == 'Y') {
    return const LumeNetworkBootstrapPlan(
      localOptions: {},
      globalOptions: {},
      userDefaultOptions: {},
    );
  }

  final localUpdates = <String, String>{};
  final desiredLocal = <String, String>{
    kOptionEnableTcpPunch: 'Y',
    kOptionEnableUdpPunch: 'Y',
    kOptionEnableIpv6Punch: 'Y',
    kOptionEnableWebrtc: 'Y',
    kOptionRelayFallbackDelay: '2.5',
    kOptionKeepAwakeDuringOutgoingSessions: 'Y',
    // Block LAN discovery UI on mobile for parity across iOS/Android & macOS.
    'disable-discovery-panel': 'Y',
    // Disable official rustdesk.com update banner on LumeDesk builds.
    kOptionEnableCheckUpdate: 'N',
  };
  for (final entry in desiredLocal.entries) {
    final cur = (currentLocalOptions[entry.key] ?? '').trim();
    if (cur.isEmpty) {
      localUpdates[entry.key] = entry.value;
    }
  }

  final globalUpdates = <String, String>{};
  final desiredGlobal = <String, String>{
    kOptionDisableUdp: 'N',
    kOptionEnableHwcodec: 'Y',
    kOptionEnableAbr: 'Y',
    kOptionEnableLanDiscovery: 'N',
  };
  for (final entry in desiredGlobal.entries) {
    final cur = (currentGlobalOptions[entry.key] ?? '').trim();
    if (cur.isEmpty) {
      globalUpdates[entry.key] = entry.value;
    }
  }

  final userDefaultUpdates = <String, String>{};
  final desiredUserDefaults = <String, String>{
    kOptionImageQuality: kRemoteImageQualityBalanced,
    kOptionViewStyle: kRemoteViewStyleAdaptive,
    kOptionCodecPreference: 'auto',
  };
  for (final entry in desiredUserDefaults.entries) {
    final cur = (currentUserDefaultOptions[entry.key] ?? '').trim();
    if (cur.isEmpty) {
      userDefaultUpdates[entry.key] = entry.value;
    }
  }

  return LumeNetworkBootstrapPlan(
    localOptions: localUpdates,
    globalOptions: globalUpdates,
    userDefaultOptions: userDefaultUpdates,
  );
}

/// Applies one-time built-in server & default connection/display settings on
/// mobile startup. Users can still edit every setting freely afterwards.
Future<void> ensureLumeDeskMobileDefaults({
  LumeBuiltInServerConfig builtInServer =
      LumeBuiltInServerConfig.fromEnvironment,
}) async {
  try {
    // 1. Built-in ID / Relay server & public key (one-time bootstrap or
    //    one-time migration from a retired built-in server), plus one-time
    //    API server bootstrap (also runs when builtInServer.hasServer is false
    //    so existing KapiDesk uu.kapi.work installs pick up the API server).
    final currentId = bind.mainGetOptionSync(key: 'custom-rendezvous-server');
    final currentApiServer = bind.mainGetOptionSync(key: 'api-server');
    final apiInitFlag =
        bind.mainGetLocalOption(key: kOptionLumeApiServerDefaultsInit);
    final autoBoundId =
        bind.mainGetLocalOption(key: kOptionLumeApiServerAutoBoundId);
    var updates = const <String, String>{};
    var serverInitFlag = '';
    var targetServerId = '';
    if (builtInServer.hasServer) {
      targetServerId = builtInServer.idServer.trim();
      serverInitFlag =
          bind.mainGetLocalOption(key: kOptionLumeServerDefaultsInit);
      updates = computeLumeServerBootstrapUpdates(
        builtIn: builtInServer,
        initFlag: serverInitFlag,
        currentIdServer: currentId,
        currentApiServer: currentApiServer,
        apiInitFlag: apiInitFlag,
        autoBoundId: autoBoundId,
      );
    }
    final nextId = updates['custom-rendezvous-server'] ?? currentId;
    final targetApi = resolveBuiltInApiServer(
      builtIn: builtInServer,
      currentIdServer: nextId,
    );
    final evaluateApi = targetApi.isNotEmpty &&
        apiInitFlag.trim().isEmpty &&
        nextId.trim().isNotEmpty &&
        _canBootstrapApiServer(builtInServer, nextId);
    final apiUpdate = updates['api-server'] ??
        (evaluateApi
            ? computeLumeApiServerBootstrapUpdate(
                builtIn: builtInServer,
                apiInitFlag: apiInitFlag,
                currentIdServer: nextId,
                currentApiServer: currentApiServer,
              )
            : null);
    final nextApi = apiUpdate ?? currentApiServer;
    if ((updates.isNotEmpty || apiUpdate != null) &&
        lumeApiOriginChanged(currentId, currentApiServer, nextId, nextApi)) {
      await bind.mainSetLocalOption(key: 'access_token', value: '');
      await bind.mainSetLocalOption(key: 'user_info', value: '');
      await clearKapiAccountTrust(skipIfAlreadyEmpty: true);
      await KapiPeerThumbnailStore.instance.clearAll();
      await bind.mainClearAb();
      await bind.mainSaveGroup(json: '');
    }
    final idUpdate = updates['custom-rendezvous-server'];
    for (final key in ['relay-server', 'key']) {
      final value = updates[key];
      if (value != null) await bind.mainSetOption(key: key, value: value);
    }
    // While the retired ID is still saved, the destination owner identifies an
    // interrupted transfer even if the API and its URL marker still differ.
    final bindBeforeApi =
        idUpdate != null && apiUpdate != null && apiUpdate.isNotEmpty;
    if (bindBeforeApi) {
      await bind.mainSetLocalOption(
          key: kOptionLumeApiServerAutoBoundId, value: nextId);
    }
    // A blank API follows the saved ID immediately. Keep the explicit URL
    // pinned until requests can derive their destination from the new ID.
    final writeIdBeforeBlankApi = idUpdate != null &&
        apiUpdate == '' &&
        currentApiServer.trim().isNotEmpty;
    if (writeIdBeforeBlankApi) {
      await bind.mainSetOption(
          key: 'custom-rendezvous-server', value: idUpdate);
    }
    if (apiUpdate != null) {
      await bind.mainSetOption(key: 'api-server', value: apiUpdate);
    }
    if (apiUpdate != null ||
        evaluateApi ||
        (updates.isNotEmpty && autoBoundId.isNotEmpty)) {
      final api = apiUpdate ?? '';
      await bind.mainSetLocalOption(
          key: kOptionLumeApiServerDefaultsInit,
          value: api.isEmpty ? 'Y' : api);
      if (!bindBeforeApi) {
        await bind.mainSetLocalOption(
            key: kOptionLumeApiServerAutoBoundId,
            value: api.isEmpty ? '' : nextId);
      }
    }
    if (idUpdate != null && !writeIdBeforeBlankApi) {
      await bind.mainSetOption(
          key: 'custom-rendezvous-server', value: idUpdate);
    }

    // 2. Network / P2P / display defaults (one-time if unset).
    final netInitFlag =
        bind.mainGetLocalOption(key: kOptionLumeNetworkDefaultsInit);
    if (netInitFlag != 'Y') {
      final currentLocal = <String, String>{
        for (final k in [
          kOptionEnableTcpPunch,
          kOptionEnableUdpPunch,
          kOptionEnableIpv6Punch,
          kOptionEnableWebrtc,
          kOptionRelayFallbackDelay,
          kOptionKeepAwakeDuringOutgoingSessions,
          'disable-discovery-panel',
          kOptionEnableCheckUpdate,
        ])
          k: bind.mainGetLocalOption(key: k),
      };
      final currentGlobal = <String, String>{
        for (final k in [
          kOptionDisableUdp,
          kOptionEnableHwcodec,
          kOptionEnableAbr,
          kOptionEnableLanDiscovery,
        ])
          k: bind.mainGetOptionSync(key: k),
      };
      final currentUserDefaults = <String, String>{
        for (final k in [
          kOptionImageQuality,
          kOptionViewStyle,
          kOptionCodecPreference,
        ])
          k: bind.mainGetUserDefaultOption(key: k),
      };

      final plan = computeLumeNetworkBootstrapPlan(
        initFlag: netInitFlag,
        currentLocalOptions: currentLocal,
        currentGlobalOptions: currentGlobal,
        currentUserDefaultOptions: currentUserDefaults,
      );

      for (final entry in plan.localOptions.entries) {
        await bind.mainSetLocalOption(key: entry.key, value: entry.value);
      }
      for (final entry in plan.globalOptions.entries) {
        await bind.mainSetOption(key: entry.key, value: entry.value);
      }
      for (final entry in plan.userDefaultOptions.entries) {
        await bind.mainSetUserDefaultOption(key: entry.key, value: entry.value);
      }

      await bind.mainSetLocalOption(
        key: kOptionLumeNetworkDefaultsInit,
        value: 'Y',
      );
    }
    // Always keep LAN discovery panel disabled on mobile (including upgrades
    // from older installs that already set kOptionLumeNetworkDefaultsInit).
    if (bind.mainGetLocalOption(key: 'disable-discovery-panel') != 'Y') {
      await bind.mainSetLocalOption(key: 'disable-discovery-panel', value: 'Y');
    }
    if (builtInServer.hasServer && serverInitFlag != targetServerId) {
      await bind.mainSetLocalOption(
          key: kOptionLumeServerDefaultsInit, value: targetServerId);
    }
  } catch (_) {
    // Ignore when native FFI bridge is unavailable (e.g. unit tests).
  }
}
