import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/models/platform_model.dart';

const String kKapiBootstrapApiServer = 'https://kapidesk-api.kapi.work';
const String kKapiBootstrapApiHost = 'kapidesk-api.kapi.work';

const Map<String, String> kKapiBootstrapDefaultOptions = {
  'enable-lan-discovery': 'Y',
  'disable-udp': 'N',
  'enable-hwcodec': 'Y',
  'enable-abr': 'Y',
};

const Map<String, String> kKapiBootstrapDefaultLocalOptions = {
  'enable-tcp-punch': 'Y',
  'enable-udp-punch': 'Y',
  'enable-ipv6-punch': 'Y',
  'enable-webrtc': 'Y',
  'relay-fallback-delay': '2.5',
};

String normalizeKapiBootstrapHost(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final withScheme = trimmed.contains('://') ? trimmed : 'https://$trimmed';
  final uri = Uri.tryParse(withScheme);
  final host = (uri != null && uri.host.isNotEmpty)
      ? uri.host
      : trimmed.split('/').first.split(':').first;
  return host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
}

/// Returns true when [raw] points to an upstream RustDesk public host
/// (`rustdesk.com` or `*.rustdesk.com`), which is disabled and treated as
/// empty/replaceable during KapiDesk bootstrap and SSO flows.
bool isKapiPublicRustDeskHost(String raw) {
  final host = normalizeKapiBootstrapHost(raw);
  return host == 'rustdesk.com' || host.endsWith('.rustdesk.com');
}

bool _isSafeOptionString(String raw, {bool forbidWhitespace = false}) {
  if (raw.contains("'") || raw.contains('"') || raw.contains('\\')) {
    return false;
  }
  for (final code in raw.codeUnits) {
    if (code < 0x20 || code == 0x7f) return false;
    if (forbidWhitespace && (code == 0x20 || code == 0x09)) return false;
  }
  return true;
}

bool _isValidEndpointHost(String raw) {
  if (raw.isEmpty || !_isSafeOptionString(raw, forbidWhitespace: true)) {
    return false;
  }
  if (raw.contains('/') ||
      raw.contains('@') ||
      raw.contains('?') ||
      raw.contains('#')) {
    return false;
  }
  final uri = Uri.tryParse('https://$raw');
  return uri != null &&
      uri.host.isNotEmpty &&
      uri.path.isEmpty &&
      !uri.hasQuery &&
      !uri.hasFragment &&
      uri.userInfo.isEmpty;
}

bool _isValidApiUrl(String raw) {
  if (raw.isEmpty || !_isSafeOptionString(raw, forbidWhitespace: true)) {
    return false;
  }
  final uri = Uri.tryParse(raw);
  return uri != null &&
      (uri.scheme == 'https' || uri.scheme == 'http') &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      !uri.hasFragment;
}

bool _isValidPublicKey(String raw) {
  if (raw.isEmpty || !_isSafeOptionString(raw, forbidWhitespace: true)) {
    return false;
  }
  try {
    final decoded = base64Decode(raw);
    return decoded.length == 32 && base64Encode(decoded) == raw;
  } catch (_) {
    return false;
  }
}

@immutable
class KapiClientBootstrapConfig {
  final String idServer;
  final String relayServer;
  final String key;
  final String apiServer;
  final String iceServers;
  final String directServer;
  final String enableRemoteRestart;

  const KapiClientBootstrapConfig({
    required this.idServer,
    required this.relayServer,
    required this.key,
    this.apiServer = '',
    this.iceServers = '',
    this.directServer = '',
    this.enableRemoteRestart = '',
  });
}

/// Parses authenticated `client_config` delivered by `kapidesk-api` in
/// `/api/oidc/auth-query`, `/api/currentUser`, or `/api/client-config`.
/// Returns `null` when absent or malformed.
KapiClientBootstrapConfig? parseKapiClientConfig(
  Map<String, dynamic>? payload,
) {
  if (payload == null) return null;
  final dynamic nested = payload['client_config'];
  final Map<String, dynamic> raw;
  if (nested is Map<String, dynamic>) {
    raw = nested;
  } else if (nested is Map) {
    raw = Map<String, dynamic>.from(nested);
  } else if (payload.containsKey('id_server') && payload.containsKey('key')) {
    raw = payload;
  } else {
    return null;
  }

  final idServer = (raw['id_server'] ?? '').toString().trim();
  final relayRaw = (raw['relay_server'] ?? '').toString().trim();
  final relayServer = relayRaw.isEmpty ? idServer : relayRaw;
  final key = (raw['key'] ?? '').toString().trim();
  final apiServer = (raw['api_server'] ?? '').toString().trim();
  final iceServers = (raw['ice_servers'] ?? '').toString().trim();
  final directServer = (raw['direct_server'] ?? '').toString().trim();
  final enableRemoteRestart =
      (raw['enable_remote_restart'] ?? '').toString().trim();

  if (!_isValidEndpointHost(idServer) ||
      !_isValidEndpointHost(relayServer) ||
      !_isValidPublicKey(key)) {
    return null;
  }
  if (apiServer.isNotEmpty && !_isValidApiUrl(apiServer)) {
    return null;
  }
  if (iceServers.isNotEmpty && !_isSafeOptionString(iceServers)) {
    return null;
  }
  if (directServer.isNotEmpty && directServer != 'Y' && directServer != 'N') {
    return null;
  }
  if (enableRemoteRestart.isNotEmpty &&
      enableRemoteRestart != 'Y' &&
      enableRemoteRestart != 'N') {
    return null;
  }

  return KapiClientBootstrapConfig(
    idServer: idServer,
    relayServer: relayServer,
    key: key,
    apiServer: apiServer,
    iceServers: iceServers,
    directServer: directServer,
    enableRemoteRestart: enableRemoteRestart,
  );
}

/// Computes option deltas to apply to RustDesk global options when the user has
/// authenticated against KapiDesk's official SSO API (`kapidesk-api.kapi.work`).
///
/// Safety guarantees:
/// - Never applies when the active API server is not `kapidesk-api.kapi.work`.
/// - Never overwrites a third-party `custom-rendezvous-server` configured by
///   the user; only bootstraps when `custom-rendezvous-server` is blank or
///   already targets the same KapiDesk host.
/// - Preserves explicit user preferences for optional flags (`ice-servers`,
///   `direct-server`, `enable-remote-restart`, LAN/UDP/hwcodec/ABR) when they
///   are already populated.
Map<String, String> computeKapiClientBootstrapOptions({
  required KapiClientBootstrapConfig config,
  required Map<String, String> currentOptions,
  required String effectiveApiServer,
}) {
  final apiCandidate = effectiveApiServer.trim().isNotEmpty
      ? effectiveApiServer.trim()
      : (currentOptions['api-server'] ?? '').trim();
  if (normalizeKapiBootstrapHost(apiCandidate) != kKapiBootstrapApiHost) {
    return const {};
  }

  final currentId = (currentOptions['custom-rendezvous-server'] ?? '').trim();
  final targetIdHost = normalizeKapiBootstrapHost(config.idServer);
  final bootstrappingFromEmpty =
      currentId.isEmpty || isKapiPublicRustDeskHost(currentId);
  if (!bootstrappingFromEmpty &&
      normalizeKapiBootstrapHost(currentId) != targetIdHost) {
    return const {};
  }

  final updates = <String, String>{};
  if (currentId != config.idServer) {
    updates['custom-rendezvous-server'] = config.idServer;
  }

  final currentRelay = (currentOptions['relay-server'] ?? '').trim();
  final currentRelayHost = normalizeKapiBootstrapHost(currentRelay);
  final targetRelayHost = normalizeKapiBootstrapHost(config.relayServer);
  if (currentRelay.isEmpty ||
      isKapiPublicRustDeskHost(currentRelay) ||
      ((currentRelayHost == targetIdHost ||
              currentRelayHost == targetRelayHost) &&
          currentRelay != config.relayServer)) {
    updates['relay-server'] = config.relayServer;
  }

  final currentKey = (currentOptions['key'] ?? '').trim();
  if (currentKey != config.key) {
    updates['key'] = config.key;
  }

  final currentApi = (currentOptions['api-server'] ?? '').trim();
  if ((currentApi.isEmpty || isKapiPublicRustDeskHost(currentApi)) &&
      config.apiServer.isNotEmpty) {
    updates['api-server'] = config.apiServer;
  }

  final currentIce = (currentOptions['ice-servers'] ?? '').trim();
  if (currentIce.isEmpty && config.iceServers.isNotEmpty) {
    updates['ice-servers'] = config.iceServers;
  }

  final currentDirect = (currentOptions['direct-server'] ?? '').trim();
  if (currentDirect.isEmpty && config.directServer.isNotEmpty) {
    updates['direct-server'] = config.directServer;
  }

  final currentRestart = (currentOptions['enable-remote-restart'] ?? '').trim();
  if (currentRestart.isEmpty && config.enableRemoteRestart.isNotEmpty) {
    updates['enable-remote-restart'] = config.enableRemoteRestart;
  }

  if (bootstrappingFromEmpty) {
    for (final entry in kKapiBootstrapDefaultOptions.entries) {
      if ((currentOptions[entry.key] ?? '').trim().isEmpty) {
        updates[entry.key] = entry.value;
      }
    }
  }

  return updates;
}

/// Computes missing local P2P tuning defaults without overwriting user values.
Map<String, String> computeKapiClientBootstrapLocalOptions({
  required Map<String, String> currentLocalOptions,
}) {
  final updates = <String, String>{};
  for (final entry in kKapiBootstrapDefaultLocalOptions.entries) {
    if ((currentLocalOptions[entry.key] ?? '').trim().isEmpty) {
      updates[entry.key] = entry.value;
    }
  }
  return updates;
}

/// Applies authenticated `client_config` from `kapidesk-api` into RustDesk
/// global options (via atomic `mainSetOptions`) and missing P2P local defaults.
/// Returns `true` when global server options were updated.
Future<bool> applyKapiClientConfigPayload(
  Map<String, dynamic>? payload, {
  String Function()? readOptionsJson,
  Future<void> Function(String json)? writeOptionsJson,
  Future<String> Function()? readApiServer,
  String Function(String key)? readLocalOption,
  Future<void> Function(String key, String value)? writeLocalOption,
}) async {
  final config = parseKapiClientConfig(payload);
  if (config == null) return false;

  try {
    final rawJson =
        (readOptionsJson ?? bind.mainGetOptionsSync)().trim();
    final Map<String, String> currentOptions;
    if (rawJson.isEmpty) {
      currentOptions = <String, String>{};
    } else {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map) {
        return false;
      }
      currentOptions = <String, String>{
        for (final entry in decoded.entries)
          entry.key.toString(): (entry.value ?? '').toString(),
      };
    }

    final effectiveApi =
        await (readApiServer ?? bind.mainGetApiServer)();
    final updates = computeKapiClientBootstrapOptions(
      config: config,
      currentOptions: currentOptions,
      effectiveApiServer: effectiveApi,
    );

    final apiCandidate = effectiveApi.trim().isNotEmpty
        ? effectiveApi.trim()
        : (currentOptions['api-server'] ?? '').trim();
    final isOfficialKapiApi =
        normalizeKapiBootstrapHost(apiCandidate) == kKapiBootstrapApiHost;
    final currentId = (currentOptions['custom-rendezvous-server'] ?? '').trim();
    final targetsKapiHost = currentId.isEmpty ||
        isKapiPublicRustDeskHost(currentId) ||
        normalizeKapiBootstrapHost(currentId) ==
            normalizeKapiBootstrapHost(config.idServer);

    if (updates.isNotEmpty) {
      final merged = Map<String, String>.from(currentOptions)..addAll(updates);
      await (writeOptionsJson ?? ((j) => bind.mainSetOptions(json: j)))(
        jsonEncode(merged),
      );
    }

    if (isOfficialKapiApi && targetsKapiHost) {
      final getLocal = readLocalOption ??
          ((k) => bind.mainGetLocalOption(key: k));
      final setLocal = writeLocalOption ??
          ((k, v) => bind.mainSetLocalOption(key: k, value: v));
      final currentLocal = <String, String>{
        for (final k in kKapiBootstrapDefaultLocalOptions.keys) k: getLocal(k),
      };
      final localUpdates = computeKapiClientBootstrapLocalOptions(
        currentLocalOptions: currentLocal,
      );
      for (final entry in localUpdates.entries) {
        await setLocal(entry.key, entry.value);
      }
    }

    return updates.isNotEmpty;
  } catch (e) {
    debugPrint('applyKapiClientConfigPayload skipped: $e');
    return false;
  }
}
