import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';

/// Build-time server configuration injected via `--dart-define=...` by release
/// scripts so server addresses/keys stay out of public git repositories.
class LumeBuiltInServerConfig {
  final String idServer;
  final String relayServer;
  final String key;
  final String apiServer;

  /// Comma-separated list of previous built-in ID server hosts that should be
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

  Set<String> get migrateFromHosts => migrateFromServers
      .split(',')
      .map(_normalizeServerHost)
      .where((h) => h.isNotEmpty)
      .toSet();

  static const LumeBuiltInServerConfig fromEnvironment =
      LumeBuiltInServerConfig(
    idServer: String.fromEnvironment('LUMEDESK_ID_SERVER'),
    relayServer: String.fromEnvironment('LUMEDESK_RELAY_SERVER'),
    key: String.fromEnvironment('LUMEDESK_SERVER_KEY'),
    apiServer: String.fromEnvironment('LUMEDESK_API_SERVER'),
    migrateFromServers: String.fromEnvironment('LUMEDESK_MIGRATE_FROM_SERVERS'),
  );
}

String _normalizeServerHost(String raw) {
  var value = raw.trim().toLowerCase();
  if (value.isEmpty) return '';
  // Strip optional :port suffix for IPv4/domain values (skip bracketed IPv6).
  if (!value.startsWith('[')) {
    final colon = value.lastIndexOf(':');
    if (colon > 0 && value.indexOf(':') == colon) {
      value = value.substring(0, colon);
    }
  }
  return value;
}

/// Computes which server options should be written on first launch or during a
/// one-time migration from a retired built-in server.
///
/// Rules:
/// - Only applies when a built-in server was provided at build time.
/// - On clean install ([initFlag] empty and [currentIdServer] empty): writes
///   the built-in server config.
/// - On upgrade from a retired built-in server ([currentIdServer] matches
///   [LumeBuiltInServerConfig.migrateFromHosts] and [initFlag] != target host):
///   migrates automatically once to the new built-in server.
/// - Never runs again once [initFlag] matches the target built-in server host
///   (or legacy `'Y'` when [currentIdServer] is not a retired built-in host),
///   so user edits or clears in Settings -> ID/Relay Server are always respected.
Map<String, String> computeLumeServerBootstrapUpdates({
  required LumeBuiltInServerConfig builtIn,
  required String initFlag,
  required String currentIdServer,
}) {
  if (!builtIn.hasServer) {
    return const {};
  }

  final id = builtIn.idServer.trim();
  final targetHost = _normalizeServerHost(id);
  final currentHost = _normalizeServerHost(currentIdServer);
  final flagNorm = initFlag.trim();

  if (flagNorm == id || _normalizeServerHost(flagNorm) == targetHost) {
    return const {};
  }

  final isCleanInstall = flagNorm.isEmpty && currentHost.isEmpty;
  final isRetiredBuiltIn = currentHost.isNotEmpty &&
      currentHost != targetHost &&
      builtIn.migrateFromHosts.contains(currentHost);

  if (!isCleanInstall && !isRetiredBuiltIn) {
    return const {};
  }

  final relay = builtIn.relayServer.trim();
  final key = builtIn.key.trim();
  final api = builtIn.apiServer.trim();

  return <String, String>{
    'custom-rendezvous-server': id,
    if (relay.isNotEmpty) 'relay-server': relay,
    if (key.isNotEmpty) 'key': key,
    if (api.isNotEmpty || isRetiredBuiltIn) 'api-server': api,
  };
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
    kOptionKeepAwakeDuringOutgoingSessions: 'Y',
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
    //    one-time migration from a retired built-in server).
    if (builtInServer.hasServer) {
      final targetServerId = builtInServer.idServer.trim();
      final serverInitFlag =
          bind.mainGetLocalOption(key: kOptionLumeServerDefaultsInit);
      if (serverInitFlag != targetServerId) {
        final currentIdServer =
            bind.mainGetOptionSync(key: 'custom-rendezvous-server');
        final updates = computeLumeServerBootstrapUpdates(
          builtIn: builtInServer,
          initFlag: serverInitFlag,
          currentIdServer: currentIdServer,
        );
        for (final entry in updates.entries) {
          await bind.mainSetOption(key: entry.key, value: entry.value);
        }
        await bind.mainSetLocalOption(
          key: kOptionLumeServerDefaultsInit,
          value: targetServerId,
        );
      }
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
          kOptionKeepAwakeDuringOutgoingSessions,
          kOptionEnableCheckUpdate,
        ])
          k: bind.mainGetLocalOption(key: k),
      };
      final currentGlobal = <String, String>{
        kOptionDisableUdp: bind.mainGetOptionSync(key: kOptionDisableUdp),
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
  } catch (_) {
    // Ignore when native FFI bridge is unavailable (e.g. unit tests).
  }
}
