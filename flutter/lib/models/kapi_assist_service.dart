import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/kapi_client_bootstrap.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;
import 'package:flutter_hbb/utils/multi_window_manager.dart';

const String kOptionKapiAssistToken = 'kapi-assist-token';
const String kOptionKapiAssistSession = 'kapi-assist-session';

const String kAssistDirectionEmployeeToGuest = 'employee_to_guest';
const String kAssistDirectionGuestToEmployee = 'guest_to_employee';

const String kKapiAssistCodeAlphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
const int kKapiAssistCodeLength = 8;

/// Strips whitespace and hyphens and uppercases an external assist code.
/// Returns `''` if the input does not match the exact 8-character Crockford-like alphabet.
String normalizeKapiAssistCode(String raw) {
  final stripped =
      raw.replaceAll(RegExp(r'[\s\-]+'), '').toUpperCase();
  if (stripped.length != kKapiAssistCodeLength) return '';
  for (var i = 0; i < stripped.length; i++) {
    if (!kKapiAssistCodeAlphabet.contains(stripped[i])) {
      return '';
    }
  }
  return stripped;
}

bool isValidKapiAssistCode(String raw) =>
    normalizeKapiAssistCode(raw).length == kKapiAssistCodeLength;

String formatKapiAssistCode(String raw) {
  final norm = normalizeKapiAssistCode(raw);
  if (norm.length != kKapiAssistCodeLength) return raw.trim().toUpperCase();
  return '${norm.substring(0, 4)}-${norm.substring(4)}';
}

/// Formats a remaining duration as `HH:MM:SS` or `MM:SS`.
String formatKapiAssistRemaining(Duration remaining) {
  if (remaining.isNegative || remaining == Duration.zero) {
    return '00:00';
  }
  final totalSeconds = remaining.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  String pad(int n) => n.toString().padLeft(2, '0');
  if (hours > 0) {
    return '${pad(hours)}:${pad(minutes)}:${pad(seconds)}';
  }
  return '${pad(minutes)}:${pad(seconds)}';
}

class KapiAssistException implements Exception {
  final int statusCode;
  final String message;

  const KapiAssistException(this.statusCode, this.message);

  String localizedMessage({required bool isZh}) {
    if (!isZh) {
      return message.isNotEmpty ? message : 'HTTP $statusCode';
    }
    switch (statusCode) {
      case 400:
        return '输入格式或参数无效（${message.isNotEmpty ? message : '请检查后重试'}）';
      case 401:
        return '登录态或协助会话已失效，请重新验证';
      case 403:
        return '无权限操作该设备';
      case 404:
        return '协助码无效、已撤销或已过期';
      case 409:
        if (message.contains('already bound')) {
          return '当前设备已绑定公司账号，请直接使用公司 SSO 登录';
        }
        if (message.contains('already claimed')) {
          return '该协助码已被其他设备使用';
        }
        if (message.contains('already active')) {
          return '当前设备码正在其他协助会话中使用';
        }
        if (message.contains('custom third-party server')) {
          return '当前客户端已配置自定义第三方服务器，请先清空自定义服务器配置后再使用外部协助码';
        }
        return '协助码状态冲突，请联系发起员工重新生成';
      case 429:
        return '请求过于频繁或活跃协助数已达上限，请稍后再试';
      case 503:
        return '服务端暂未就绪或协助容量已满，请稍后再试';
      default:
        return message.isNotEmpty ? message : '请求失败（HTTP $statusCode）';
    }
  }

  @override
  String toString() => message.isNotEmpty ? message : 'HTTP $statusCode';
}

@immutable
class KapiAssistSessionRecord {
  final String id;
  final String code;
  final String direction;
  final String status;
  final String targetPeerId;
  final String targetDeviceName;
  final String note;
  final String guestPeerId;
  final String guestHostname;
  final String guestOs;
  final String createdAt;
  final String redeemedAt;
  final String expiresAt;
  final String revokedAt;

  const KapiAssistSessionRecord({
    required this.id,
    this.code = '',
    required this.direction,
    required this.status,
    this.targetPeerId = '',
    this.targetDeviceName = '',
    this.note = '',
    this.guestPeerId = '',
    this.guestHostname = '',
    this.guestOs = '',
    this.createdAt = '',
    this.redeemedAt = '',
    this.expiresAt = '',
    this.revokedAt = '',
  });

  factory KapiAssistSessionRecord.fromJson(Map<String, dynamic> json) {
    return KapiAssistSessionRecord(
      id: (json['id'] ?? '').toString().trim(),
      code: (json['code'] ?? '').toString().trim(),
      direction: (json['direction'] ?? kAssistDirectionEmployeeToGuest)
          .toString()
          .trim(),
      status: (json['status'] ?? 'pending').toString().trim(),
      targetPeerId: (json['target_peer_id'] ?? '').toString().trim(),
      targetDeviceName: (json['target_device_name'] ?? '').toString().trim(),
      note: (json['note'] ?? '').toString().trim(),
      guestPeerId: (json['guest_peer_id'] ?? '').toString().trim(),
      guestHostname: (json['guest_hostname'] ?? '').toString().trim(),
      guestOs: (json['guest_os'] ?? '').toString().trim(),
      createdAt: (json['created_at'] ?? '').toString().trim(),
      redeemedAt: (json['redeemed_at'] ?? '').toString().trim(),
      expiresAt: (json['expires_at'] ?? '').toString().trim(),
      revokedAt: (json['revoked_at'] ?? '').toString().trim(),
    );
  }

  bool get isLive => status == 'pending' || status == 'active';
  bool get isActive => status == 'active';
  bool get isEmployeeToGuest => direction == kAssistDirectionEmployeeToGuest;
  bool get isGuestToEmployee => direction == kAssistDirectionGuestToEmployee;

  DateTime? get expiresAtUtc => DateTime.tryParse(expiresAt)?.toUtc();
}

/// Persisted guest-side metadata in `LocalConfig['kapi-assist-session']`.
/// Never contains the plaintext assist code or `guest_token`.
@immutable
class KapiGuestAssistSession {
  final String assistId;
  final String direction;
  final String creatorUsername;
  final String creatorDisplayName;
  final String targetPeerId;
  final String targetDeviceName;
  final String expiresAt;
  final String provisionedIdServer;
  final String provisionedRelayServer;
  final String provisionedApiServer;

  const KapiGuestAssistSession({
    required this.assistId,
    required this.direction,
    this.creatorUsername = '',
    this.creatorDisplayName = '',
    this.targetPeerId = '',
    this.targetDeviceName = '',
    required this.expiresAt,
    required this.provisionedIdServer,
    this.provisionedRelayServer = '',
    required this.provisionedApiServer,
  });

  factory KapiGuestAssistSession.fromJson(Map<String, dynamic> json) {
    return KapiGuestAssistSession(
      assistId: (json['assist_id'] ?? '').toString().trim(),
      direction: (json['direction'] ?? kAssistDirectionEmployeeToGuest)
          .toString()
          .trim(),
      creatorUsername: (json['creator_username'] ?? '').toString().trim(),
      creatorDisplayName:
          (json['creator_display_name'] ?? '').toString().trim(),
      targetPeerId: (json['target_peer_id'] ?? '').toString().trim(),
      targetDeviceName: (json['target_device_name'] ?? '').toString().trim(),
      expiresAt: (json['expires_at'] ?? '').toString().trim(),
      provisionedIdServer:
          (json['provisioned_id_server'] ?? '').toString().trim(),
      provisionedRelayServer:
          (json['provisioned_relay_server'] ?? '').toString().trim(),
      provisionedApiServer:
          (json['provisioned_api_server'] ?? '').toString().trim(),
    );
  }

  Map<String, dynamic> toJson() => {
        'assist_id': assistId,
        'direction': direction,
        'creator_username': creatorUsername,
        'creator_display_name': creatorDisplayName,
        'target_peer_id': targetPeerId,
        'target_device_name': targetDeviceName,
        'expires_at': expiresAt,
        'provisioned_id_server': provisionedIdServer,
        if (provisionedRelayServer.isNotEmpty)
          'provisioned_relay_server': provisionedRelayServer,
        'provisioned_api_server': provisionedApiServer,
      };

  KapiGuestAssistSession copyWith({
    String? creatorUsername,
    String? creatorDisplayName,
    String? targetPeerId,
    String? targetDeviceName,
    String? expiresAt,
  }) {
    return KapiGuestAssistSession(
      assistId: assistId,
      direction: direction,
      creatorUsername: creatorUsername ?? this.creatorUsername,
      creatorDisplayName: creatorDisplayName ?? this.creatorDisplayName,
      targetPeerId: targetPeerId ?? this.targetPeerId,
      targetDeviceName: targetDeviceName ?? this.targetDeviceName,
      expiresAt: expiresAt ?? this.expiresAt,
      provisionedIdServer: provisionedIdServer,
      provisionedRelayServer: provisionedRelayServer,
      provisionedApiServer: provisionedApiServer,
    );
  }

  String get creatorLabel => creatorDisplayName.isNotEmpty
      ? creatorDisplayName
      : (creatorUsername.isNotEmpty ? creatorUsername : 'KapiDesk');

  bool get isEmployeeToGuest => direction == kAssistDirectionEmployeeToGuest;
  bool get isGuestToEmployee => direction == kAssistDirectionGuestToEmployee;

  DateTime? get expiresAtUtc => DateTime.tryParse(expiresAt)?.toUtc();

  bool isExpiredAt(DateTime now) {
    final exp = expiresAtUtc;
    if (exp == null) return false;
    return !exp.isAfter(now.toUtc());
  }

  Duration remainingAt(DateTime now) {
    final exp = expiresAtUtc;
    if (exp == null) return Duration.zero;
    final diff = exp.difference(now.toUtc());
    return diff.isNegative ? Duration.zero : diff;
  }

  static KapiGuestAssistSession? tryParse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map) return null;
      final session =
          KapiGuestAssistSession.fromJson(Map<String, dynamic>.from(decoded));
      if (session.assistId.isEmpty) return null;
      return session;
    } catch (_) {
      return null;
    }
  }
}

/// Computes the cleaned options map to write on guest assist teardown.
///
/// Safety guarantees:
/// - Returns `null` when [isEmployeeLoggedIn] is true (never clears company
///   server options for an authenticated employee).
/// - Returns `null` when `custom-rendezvous-server` currently points to a
///   different host than [session.provisionedIdServer] (never destroys an
///   explicit third-party server configuration).
/// - Otherwise strips the temporary server options written during redeem so
///   the client returns cleanly to unconfigured zero-outbound fail-closed state.
Map<String, String>? computeGuestAssistTeardownOptions({
  required Map<String, String> currentOptions,
  required KapiGuestAssistSession session,
  required bool isEmployeeLoggedIn,
}) {
  if (isEmployeeLoggedIn) return null;

  final provisionedHost = normalizeKapiBootstrapHost(session.provisionedIdServer);
  final currentId = (currentOptions['custom-rendezvous-server'] ?? '').trim();
  final currentHost = normalizeKapiBootstrapHost(currentId);
  if (currentId.isNotEmpty &&
      provisionedHost.isNotEmpty &&
      currentHost != provisionedHost) {
    return null;
  }

  final cleaned = Map<String, String>.from(currentOptions);
  var changed = false;

  void removeKey(String k) {
    if (cleaned.remove(k) != null) {
      changed = true;
    }
  }

  removeKey('custom-rendezvous-server');
  removeKey('key');

  final currentRelay = (cleaned['relay-server'] ?? '').trim();
  final currentRelayHost = normalizeKapiBootstrapHost(currentRelay);
  final provisionedRelayHost =
      normalizeKapiBootstrapHost(session.provisionedRelayServer);
  if (currentRelay.isEmpty ||
      provisionedHost.isEmpty ||
      currentRelayHost == provisionedHost ||
      (provisionedRelayHost.isNotEmpty &&
          currentRelayHost == provisionedRelayHost)) {
    removeKey('relay-server');
  }

  final currentApi = (cleaned['api-server'] ?? '').trim();
  final provisionedApiHost =
      normalizeKapiBootstrapHost(session.provisionedApiServer);
  if (currentApi.isNotEmpty &&
      (provisionedApiHost.isEmpty ||
          normalizeKapiBootstrapHost(currentApi) == provisionedApiHost ||
          normalizeKapiBootstrapHost(currentApi) == kKapiBootstrapApiHost)) {
    removeKey('api-server');
  }

  final currentIce = (cleaned['ice-servers'] ?? '').trim();
  if (currentIce.isNotEmpty &&
      provisionedHost.isNotEmpty &&
      currentIce.toLowerCase().contains(provisionedHost)) {
    removeKey('ice-servers');
  }

  if (!changed) return null;
  return cleaned;
}

class KapiAssistHttpResponse {
  final int statusCode;
  final String body;

  const KapiAssistHttpResponse(this.statusCode, this.body);
}

typedef KapiAssistRequestFn = Future<KapiAssistHttpResponse> Function(
  String method,
  Uri uri, {
  Map<String, String>? headers,
  String? body,
});

/// Client service managing both employee-side external assist creation/polling
/// and guest-side code redemption, countdown polling, and fail-closed cleanup.
class KapiAssistService {
  static final KapiAssistService instance = KapiAssistService();

  final Future<String> Function()? apiBaseUrlProvider;
  final Map<String, String> Function()? employeeHeadersProvider;
  final KapiAssistRequestFn? requestOverride;
  final String Function()? readOptionsJson;
  final Future<void> Function(String json)? writeOptionsJson;
  final String Function(String key)? readLocalOption;
  final Future<void> Function(String key, String value)? writeLocalOption;
  final Future<void> Function()? closeRemoteWindows;
  final bool Function()? isEmployeeLoggedInProvider;
  final DateTime Function()? nowProvider;

  final ValueNotifier<KapiGuestAssistSession?> guestSessionNotifier =
      ValueNotifier<KapiGuestAssistSession?>(null);

  Timer? _guestPollTimer;
  bool _guestPollInFlight = false;
  int _sessionGeneration = 0;

  KapiAssistService({
    this.apiBaseUrlProvider,
    this.employeeHeadersProvider,
    this.requestOverride,
    this.readOptionsJson,
    this.writeOptionsJson,
    this.readLocalOption,
    this.writeLocalOption,
    this.closeRemoteWindows,
    this.isEmployeeLoggedInProvider,
    this.nowProvider,
  });

  DateTime _now() => (nowProvider ?? () => DateTime.now().toUtc())().toUtc();

  String _getLocal(String key) =>
      (readLocalOption ?? ((k) => bind.mainGetLocalOption(key: k)))(key);

  Future<void> _setLocal(String key, String value) =>
      (writeLocalOption ??
          ((k, v) => bind.mainSetLocalOption(key: k, value: v)))(key, value);

  bool _isEmployeeLoggedIn() {
    if (isEmployeeLoggedInProvider != null) {
      return isEmployeeLoggedInProvider!();
    }
    try {
      return gFFI.userModel.isLogin ||
          _getLocal('access_token').trim().isNotEmpty;
    } catch (_) {
      return _getLocal('access_token').trim().isNotEmpty;
    }
  }

  /// Restores any persisted guest assist session from `LocalConfig` on startup.
  /// If already expired, missing its token, or superseded by an employee SSO
  /// login, cleans it up immediately.
  Future<KapiGuestAssistSession?> loadPersistedGuestSession() async {
    final token = _getLocal(kOptionKapiAssistToken).trim();
    final rawMeta = _getLocal(kOptionKapiAssistSession).trim();
    final session = KapiGuestAssistSession.tryParse(rawMeta);
    if (session == null || token.isEmpty) {
      if (session != null) {
        await teardownGuestSession(
          sessionOverride: session,
          closeWindows: false,
        );
      } else if (rawMeta.isNotEmpty || token.isNotEmpty) {
        _sessionGeneration++;
        stopGuestStatusPolling();
        await _setLocal(kOptionKapiAssistToken, '');
        await _setLocal(kOptionKapiAssistSession, '');
        guestSessionNotifier.value = null;
      } else {
        guestSessionNotifier.value = null;
      }
      return null;
    }
    if (_isEmployeeLoggedIn()) {
      await clearGuestSessionOnSsoLogin();
      return null;
    }
    if (session.isExpiredAt(_now())) {
      await teardownGuestSession(sessionOverride: session);
      return null;
    }
    _sessionGeneration++;
    guestSessionNotifier.value = session;
    startGuestStatusPolling();
    unawaited(pollGuestStatus());
    return session;
  }

  void startGuestStatusPolling() {
    _guestPollTimer?.cancel();
    if (guestSessionNotifier.value == null) return;
    _guestPollTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      unawaited(pollGuestStatus());
    });
  }

  void stopGuestStatusPolling() {
    _guestPollTimer?.cancel();
    _guestPollTimer = null;
  }

Uri? _tryParseAssistApiBaseUri(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null) return null;
  final scheme = parsed.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  if (parsed.host.isEmpty ||
      parsed.userInfo.isNotEmpty ||
      parsed.hasQuery ||
      parsed.hasFragment) {
    return null;
  }
  if (parsed.hasPort && (parsed.port <= 0 || parsed.port > 65535)) {
    return null;
  }
  final cleanPath = parsed.path.replaceAll(RegExp(r'/+$'), '');
  return parsed.replace(scheme: scheme, path: cleanPath);
}

  Future<String> _resolveEmployeeApiBase() async {
    final raw = apiBaseUrlProvider != null
        ? await apiBaseUrlProvider!()
        : await bind.mainGetApiServer();
    final parsed = _tryParseAssistApiBaseUri(raw);
    if (parsed != null) return parsed.toString();
    return kKapiBootstrapApiServer;
  }

  Future<String> _resolveGuestApiBase([KapiGuestAssistSession? session]) async {
    if (session != null && session.provisionedApiServer.trim().isNotEmpty) {
      final parsed = _tryParseAssistApiBaseUri(session.provisionedApiServer);
      if (parsed != null) return parsed.toString();
    }
    if (apiBaseUrlProvider != null) {
      final raw = await apiBaseUrlProvider!();
      final parsed = _tryParseAssistApiBaseUri(raw);
      if (parsed != null) return parsed.toString();
    } else {
      try {
        final raw = await bind.mainGetApiServer();
        final parsed = _tryParseAssistApiBaseUri(raw);
        if (parsed != null) return parsed.toString();
      } catch (_) {}
    }
    return kKapiBootstrapApiServer;
  }

  Future<KapiAssistHttpResponse> _send(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    String? body,
  }) async {
    if (requestOverride != null) {
      return requestOverride!(method, uri, headers: headers, body: body);
    }
    final hdrs = headers ?? <String, String>{};
    switch (method.toUpperCase()) {
      case 'GET':
        final resp = await http.get(uri, headers: hdrs);
        return KapiAssistHttpResponse(resp.statusCode, resp.body);
      case 'POST':
        final resp = await http.post(uri, headers: hdrs, body: body);
        return KapiAssistHttpResponse(resp.statusCode, resp.body);
      case 'DELETE':
        final resp = await http.delete(uri, headers: hdrs);
        return KapiAssistHttpResponse(resp.statusCode, resp.body);
      default:
        throw KapiAssistException(0, 'Unsupported HTTP method: $method');
    }
  }

  Map<String, String> _employeeHeaders() {
    if (employeeHeadersProvider != null) {
      return Map<String, String>.from(employeeHeadersProvider!());
    }
    final headers = Map<String, String>.from(getHttpHeaders());
    headers['Content-Type'] = 'application/json';
    return headers;
  }

  KapiAssistException _parseError(KapiAssistHttpResponse resp) {
    var msg = '';
    try {
      final decoded = jsonDecode(resp.body);
      if (decoded is Map && decoded['error'] != null) {
        msg = decoded['error'].toString().trim();
      }
    } catch (_) {}
    return KapiAssistException(resp.statusCode, msg);
  }

  /// Employee: create a short-lived external assist session and receive the
  /// one-time 8-char code (`XXXX-XXXX`).
  Future<KapiAssistSessionRecord> createSession({
    String direction = kAssistDirectionEmployeeToGuest,
    String targetPeerId = '',
    int ttlMinutes = 60,
    String note = '',
  }) async {
    final base = await _resolveEmployeeApiBase();
    final uri = Uri.parse('$base/api/assist/sessions');
    final cleanTargetPeerId = direction == kAssistDirectionGuestToEmployee
        ? targetPeerId.replaceAll(RegExp(r'\s+'), '').trim()
        : '';
    final payload = <String, dynamic>{
      'direction': direction,
      'target_peer_id': cleanTargetPeerId,
      'ttl_minutes': ttlMinutes,
      'note': note.trim(),
    };
    final resp = await _send(
      'POST',
      uri,
      headers: _employeeHeaders(),
      body: jsonEncode(payload),
    );
    if (resp.statusCode != 200) {
      throw _parseError(resp);
    }
    final decoded = jsonDecode(resp.body);
    if (decoded is! Map) {
      throw const KapiAssistException(500, 'Invalid assist create response');
    }
    return KapiAssistSessionRecord.fromJson(
      Map<String, dynamic>.from(decoded),
    );
  }

  /// Employee: list active and recent (24h) external assist sessions.
  Future<List<KapiAssistSessionRecord>> listSessions() async {
    final base = await _resolveEmployeeApiBase();
    final uri = Uri.parse('$base/api/assist/sessions');
    final resp = await _send('GET', uri, headers: _employeeHeaders());
    if (resp.statusCode != 200) {
      throw _parseError(resp);
    }
    final decoded = jsonDecode(resp.body);
    if (decoded is! List) return const [];
    return decoded
        .whereType<Map>()
        .map((e) => KapiAssistSessionRecord.fromJson(
              Map<String, dynamic>.from(e),
            ))
        .toList(growable: false);
  }

  /// Employee: revoke an active/pending external assist session immediately.
  Future<void> revokeSession(String id) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) return;
    final base = await _resolveEmployeeApiBase();
    final uri = Uri.parse(
        '$base/api/assist/sessions/${Uri.encodeComponent(cleanId)}');
    final resp = await _send('DELETE', uri, headers: _employeeHeaders());
    if (resp.statusCode != 200 && resp.statusCode != 404) {
      throw _parseError(resp);
    }
  }

  /// Guest: redeem an 8-character external assist code on an unconfigured or
  /// unlogged client, apply `client_config`, persist `kapi-assist-token` and
  /// `kapi-assist-session`, and start 15-second status polling.
  Future<KapiGuestAssistSession> redeemCode({
    required String code,
    String? peerId,
    String? uuid,
    String? hostname,
    String? os,
  }) async {
    final normalized = normalizeKapiAssistCode(code);
    if (normalized.isEmpty) {
      throw const KapiAssistException(400, 'Invalid assist code format');
    }

    final resolvedPeerId =
        (peerId ?? await bind.mainGetMyId()).replaceAll(' ', '').trim();
    final resolvedUuid = (uuid ?? await bind.mainGetUuid()).trim();
    final resolvedHost = (hostname ?? _defaultHostname()).trim();
    final resolvedOs = (os ?? _defaultOsName()).trim();

    if (resolvedPeerId.isEmpty || resolvedUuid.isEmpty) {
      throw const KapiAssistException(400, 'Device identity is not ready');
    }

    final base = await _resolveGuestApiBase();
    final uri = Uri.parse('$base/api/assist/redeem');
    final resp = await _send(
      'POST',
      uri,
      headers: const {'Content-Type': 'application/json'},
      body: jsonEncode({
        'code': normalized,
        'peer_id': resolvedPeerId,
        'uuid': resolvedUuid,
        'hostname': resolvedHost,
        'os': resolvedOs,
      }),
    );
    if (resp.statusCode != 200) {
      throw _parseError(resp);
    }

    final decoded = jsonDecode(resp.body);
    if (decoded is! Map) {
      throw const KapiAssistException(500, 'Invalid redeem response');
    }
    final map = Map<String, dynamic>.from(decoded);
    final guestToken = (map['guest_token'] ?? '').toString().trim();
    final assistId = (map['assist_id'] ?? '').toString().trim();
    final clientCfg = parseKapiClientConfig(map);
    if (guestToken.isEmpty || assistId.isEmpty || clientCfg == null) {
      throw const KapiAssistException(
          500, 'Incomplete assist redeem payload');
    }

    final effectiveApi = clientCfg.apiServer.trim().isNotEmpty
        ? clientCfg.apiServer.trim()
        : base;

    final currentOpts = _readCurrentOptionsMap();
    final currentId = (currentOpts['custom-rendezvous-server'] ?? '').trim();
    final targetIdHost = normalizeKapiBootstrapHost(clientCfg.idServer);
    final blockedByThirdPartyServer = currentId.isNotEmpty &&
        !isKapiPublicRustDeskHost(currentId) &&
        normalizeKapiBootstrapHost(currentId) != targetIdHost;
    if (blockedByThirdPartyServer) {
      try {
        await _send(
          'POST',
          Uri.parse('$effectiveApi/api/assist/leave'),
          headers: {'Authorization': 'Bearer $guestToken'},
        ).timeout(const Duration(seconds: 2));
      } catch (_) {}
      throw KapiAssistException(
        409,
        'Client is configured with a custom third-party server ($currentId)',
      );
    }

    _sessionGeneration++;
    // Persist scoped guest token BEFORE applying options so RendezvousMediator
    // and outbound connects can immediately present it.
    await _setLocal(kOptionKapiAssistToken, guestToken);

    await applyKapiClientConfigPayload(
      map,
      readOptionsJson: readOptionsJson,
      writeOptionsJson: writeOptionsJson,
      readApiServer: () async => effectiveApi,
      readLocalOption: readLocalOption,
      writeLocalOption: writeLocalOption,
    );

    final session = KapiGuestAssistSession(
      assistId: assistId,
      direction: (map['direction'] ?? kAssistDirectionEmployeeToGuest)
          .toString()
          .trim(),
      creatorUsername: (map['creator_username'] ?? '').toString().trim(),
      creatorDisplayName:
          (map['creator_display_name'] ?? '').toString().trim(),
      targetPeerId: (map['target_peer_id'] ?? '').toString().trim(),
      targetDeviceName: (map['target_device_name'] ?? '').toString().trim(),
      expiresAt: (map['expires_at'] ?? '').toString().trim(),
      provisionedIdServer: clientCfg.idServer,
      provisionedRelayServer: clientCfg.relayServer,
      provisionedApiServer: effectiveApi,
    );

    await _setLocal(kOptionKapiAssistSession, jsonEncode(session.toJson()));
    guestSessionNotifier.value = session;
    startGuestStatusPolling();
    return session;
  }

  Map<String, String> _readCurrentOptionsMap() {
    try {
      final rawJson = (readOptionsJson ?? bind.mainGetOptionsSync)().trim();
      if (rawJson.isEmpty) return <String, String>{};
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map) return <String, String>{};
      return <String, String>{
        for (final entry in decoded.entries)
          entry.key.toString(): (entry.value ?? '').toString(),
      };
    } catch (_) {
      return <String, String>{};
    }
  }

  /// Guest: checks local expiry and polls `GET /api/assist/status`.
  /// Automatically tears down on local expiry or HTTP 401.
  Future<bool> pollGuestStatus() async {
    if (_guestPollInFlight) return guestSessionNotifier.value != null;
    final session = guestSessionNotifier.value ??
        KapiGuestAssistSession.tryParse(_getLocal(kOptionKapiAssistSession));
    final token = _getLocal(kOptionKapiAssistToken).trim();
    if (session == null || token.isEmpty) {
      stopGuestStatusPolling();
      guestSessionNotifier.value = null;
      return false;
    }

    if (session.isExpiredAt(_now())) {
      await teardownGuestSession(sessionOverride: session);
      return false;
    }

    final polledGeneration = _sessionGeneration;
    final polledAssistId = session.assistId;
    final polledToken = token;

    bool isStale() =>
        polledGeneration != _sessionGeneration ||
        guestSessionNotifier.value?.assistId != polledAssistId ||
        _getLocal(kOptionKapiAssistToken).trim() != polledToken;

    _guestPollInFlight = true;
    try {
      final base = await _resolveGuestApiBase(session);
      final uri = Uri.parse('$base/api/assist/status');
      final resp = await _send(
        'GET',
        uri,
        headers: {'Authorization': 'Bearer $polledToken'},
      );
      if (isStale()) {
        return guestSessionNotifier.value != null;
      }
      if (resp.statusCode == 401) {
        await teardownGuestSession(sessionOverride: session);
        return false;
      }
      if (resp.statusCode == 200) {
        final decoded = jsonDecode(resp.body);
        if (decoded is Map) {
          final updated = session.copyWith(
            creatorUsername: (decoded['creator_username'] ??
                    session.creatorUsername)
                .toString()
                .trim(),
            creatorDisplayName: (decoded['creator_display_name'] ??
                    session.creatorDisplayName)
                .toString()
                .trim(),
            targetPeerId:
                (decoded['target_peer_id'] ?? session.targetPeerId)
                    .toString()
                    .trim(),
            targetDeviceName: (decoded['target_device_name'] ??
                    session.targetDeviceName)
                .toString()
                .trim(),
            expiresAt: (decoded['expires_at'] ?? session.expiresAt)
                .toString()
                .trim(),
          );
          if (isStale()) {
            return guestSessionNotifier.value != null;
          }
          if (updated.isExpiredAt(_now())) {
            await teardownGuestSession(sessionOverride: updated);
            return false;
          }
          guestSessionNotifier.value = updated;
          await _setLocal(
              kOptionKapiAssistSession, jsonEncode(updated.toJson()));
        }
      }
      return true;
    } catch (e) {
      debugPrint('pollGuestStatus transient error: $e');
      if (isStale()) {
        return guestSessionNotifier.value != null;
      }
      if (session.isExpiredAt(_now())) {
        await teardownGuestSession(sessionOverride: session);
        return false;
      }
      return true;
    } finally {
      _guestPollInFlight = false;
    }
  }

  /// Guest: explicitly leaves the active assist session (`POST /api/assist/leave`)
  /// and tears down local temporary state + active remote windows.
  Future<void> leaveGuestSession() async {
    _sessionGeneration++;
    stopGuestStatusPolling();
    final session = guestSessionNotifier.value ??
        KapiGuestAssistSession.tryParse(_getLocal(kOptionKapiAssistSession));
    final token = _getLocal(kOptionKapiAssistToken).trim();
    if (token.isNotEmpty) {
      try {
        final base = await _resolveGuestApiBase(session);
        await _send(
          'POST',
          Uri.parse('$base/api/assist/leave'),
          headers: {'Authorization': 'Bearer $token'},
        ).timeout(const Duration(seconds: 3));
      } catch (e) {
        debugPrint('leaveGuestSession server notify failed: $e');
      }
    }
    await teardownGuestSession(sessionOverride: session);
  }

  /// Clears guest assist metadata & token after an employee signs into Company SSO
  /// without erasing the employee's active company server options.
  Future<void> clearGuestSessionOnSsoLogin() async {
    _sessionGeneration++;
    stopGuestStatusPolling();
    try {
      final session = guestSessionNotifier.value ??
          KapiGuestAssistSession.tryParse(_getLocal(kOptionKapiAssistSession));
      final token = _getLocal(kOptionKapiAssistToken).trim();
      final hasGuest = session != null ||
          token.isNotEmpty ||
          _getLocal(kOptionKapiAssistSession).trim().isNotEmpty;
      if (!hasGuest) return;
      if (token.isNotEmpty) {
        try {
          final base = await _resolveGuestApiBase(session);
          await _send(
            'POST',
            Uri.parse('$base/api/assist/leave'),
            headers: {'Authorization': 'Bearer $token'},
          ).timeout(const Duration(seconds: 2));
        } catch (e) {
          debugPrint('clearGuestSessionOnSsoLogin server leave skipped: $e');
        }
      }
      try {
        if (closeRemoteWindows != null) {
          await closeRemoteWindows!();
        } else if (isDesktop) {
          await rustDeskWinManager.closeAllSubWindows();
        }
      } catch (e) {
        debugPrint('clearGuestSessionOnSsoLogin closeRemoteWindows skipped: $e');
      }
      await _setLocal(kOptionKapiAssistToken, '');
      await _setLocal(kOptionKapiAssistSession, '');
    } catch (e) {
      debugPrint('clearGuestSessionOnSsoLogin skipped: $e');
    } finally {
      guestSessionNotifier.value = null;
    }
  }

  /// Tears down local guest assist state: stops polling, closes active remote
  /// windows, clears `kapi-assist-token` / `kapi-assist-session`, and safely
  /// strips temporary server options if not logged into employee SSO before
  /// notifying UI listeners.
  Future<void> teardownGuestSession({
    KapiGuestAssistSession? sessionOverride,
    bool? isEmployeeLoggedInOverride,
    bool closeWindows = true,
  }) async {
    _sessionGeneration++;
    stopGuestStatusPolling();
    final session = sessionOverride ??
        guestSessionNotifier.value ??
        KapiGuestAssistSession.tryParse(_getLocal(kOptionKapiAssistSession));

    if (closeWindows) {
      try {
        if (closeRemoteWindows != null) {
          await closeRemoteWindows!();
        } else if (isDesktop) {
          await rustDeskWinManager.closeAllSubWindows();
        }
      } catch (e) {
        debugPrint('teardownGuestSession closeRemoteWindows failed: $e');
      }
    }

    await _setLocal(kOptionKapiAssistToken, '');
    await _setLocal(kOptionKapiAssistSession, '');

    if (session != null) {
      final employeeLoggedIn =
          isEmployeeLoggedInOverride ?? _isEmployeeLoggedIn();
      try {
        final rawJson =
            (readOptionsJson ?? bind.mainGetOptionsSync)().trim();
        if (rawJson.isNotEmpty) {
          final decoded = jsonDecode(rawJson);
          if (decoded is Map) {
            final currentOptions = <String, String>{
              for (final entry in decoded.entries)
                entry.key.toString(): (entry.value ?? '').toString(),
            };
            final cleaned = computeGuestAssistTeardownOptions(
              currentOptions: currentOptions,
              session: session,
              isEmployeeLoggedIn: employeeLoggedIn,
            );
            if (cleaned != null) {
              await (writeOptionsJson ?? ((j) => bind.mainSetOptions(json: j)))(
                jsonEncode(cleaned),
              );
            }
          }
        }
      } catch (e) {
        debugPrint('teardownGuestSession option cleanup failed: $e');
      }
    }

    guestSessionNotifier.value = null;
  }

  static String _defaultHostname() {
    try {
      return Platform.localHostname;
    } catch (_) {
      return '';
    }
  }

  static String _defaultOsName() {
    try {
      if (Platform.isMacOS) return 'macOS';
      if (Platform.isWindows) return 'Windows';
      if (Platform.isLinux) return 'Linux';
      if (Platform.isAndroid) return 'Android';
      if (Platform.isIOS) return 'iOS';
      return Platform.operatingSystem;
    } catch (_) {
      return '';
    }
  }
}
