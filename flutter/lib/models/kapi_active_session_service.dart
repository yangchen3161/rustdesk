import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/models/kapi_device_manage_service.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;

/// Snapshot of a live remote-control session reported by a controlled host to
/// `kapidesk-api` (`/api/active-sessions`, `/api/ab/peers`, `/api/devices`).
@immutable
class KapiActiveSessionInfo {
  final String connId;
  final bool isSelfAccount;
  final bool isOwnerControlled;
  final String actorUsername;
  final String actorName;
  final String controllerPeerId;
  final String controllerName;
  final String controllerPlatform;
  final bool privacyActive;
  final bool viewOnly;
  final String startedAt;
  final String updatedAt;
  final String expiresAt;

  const KapiActiveSessionInfo({
    this.connId = '',
    required this.isSelfAccount,
    this.isOwnerControlled = false,
    this.actorUsername = '',
    this.actorName = '',
    this.controllerPeerId = '',
    this.controllerName = '',
    this.controllerPlatform = '',
    this.privacyActive = false,
    this.viewOnly = false,
    this.startedAt = '',
    this.updatedAt = '',
    this.expiresAt = '',
  });

  bool get isExpired {
    if (expiresAt.isEmpty) return false;
    final exp = DateTime.tryParse(expiresAt);
    return exp != null && !exp.isAfter(DateTime.now().toUtc());
  }

  static KapiActiveSessionInfo? tryParse(dynamic raw) {
    if (raw is! Map) return null;
    final expiresAt = (raw['expires_at'] ?? '').toString().trim();
    if (expiresAt.isNotEmpty) {
      final exp = DateTime.tryParse(expiresAt);
      if (exp != null && !exp.isAfter(DateTime.now().toUtc())) {
        return null;
      }
    }
    return KapiActiveSessionInfo(
      connId: (raw['conn_id'] ?? '').toString().trim(),
      isSelfAccount: raw['is_self_account'] == true,
      isOwnerControlled: raw['is_owner_controlled'] == true,
      actorUsername: (raw['actor_username'] ?? '').toString().trim(),
      actorName: (raw['actor_name'] ?? '').toString().trim(),
      controllerPeerId:
          trimID((raw['controller_peer_id'] ?? '').toString().trim()),
      controllerName: (raw['controller_name'] ?? '').toString().trim(),
      controllerPlatform: (raw['controller_platform'] ?? '').toString().trim(),
      privacyActive: raw['privacy_active'] == true,
      viewOnly: raw['view_only'] == true,
      startedAt: (raw['started_at'] ?? '').toString().trim(),
      updatedAt: (raw['updated_at'] ?? '').toString().trim(),
      expiresAt: expiresAt,
    );
  }

  static List<KapiActiveSessionInfo> tryParseList(dynamic raw) {
    if (raw is! List) return const <KapiActiveSessionInfo>[];
    final out = <KapiActiveSessionInfo>[];
    for (final item in raw) {
      final parsed = tryParse(item);
      if (parsed != null) {
        out.add(parsed);
      }
    }
    return out;
  }

  bool isControlledByLocalPeer(String myPeerId) {
    if (!isSelfAccount) return false;
    final cleanMine = trimID(myPeerId.trim());
    return cleanMine.isNotEmpty &&
        controllerPeerId.isNotEmpty &&
        controllerPeerId == cleanMine;
  }

  /// Short friendly controller label for cards, detail lists & takeover banners.
  String controllerDisplayLabel({required bool isZh}) {
    if (controllerName.isNotEmpty) return controllerName;
    final plat = controllerPlatform.toLowerCase();
    if (plat.contains('ios')) return 'iPhone / iPad';
    if (plat.contains('android')) return isZh ? '安卓手机' : 'Android';
    if (plat.contains('mac')) return 'Mac';
    if (plat.contains('win')) return 'Windows';
    if (plat.contains('linux')) return 'Linux';
    return isZh ? '其他设备' : 'Another device';
  }

  /// Friendly actor + controller summary for multi-session detail rows.
  String sessionRowTitle({required bool isZh, required String myPeerId}) {
    if (isControlledByLocalPeer(myPeerId)) {
      final dev = controllerName.isNotEmpty
          ? controllerName
          : (isZh ? '本机' : 'This device');
      return isZh ? '$dev（本机）' : '$dev (This device)';
    }
    if (isSelfAccount) {
      return controllerDisplayLabel(isZh: isZh);
    }
    final who = actorName.isNotEmpty
        ? actorName
        : (actorUsername.isNotEmpty
            ? actorUsername
            : (isOwnerControlled
                ? (isZh ? '机主' : 'Owner')
                : (isZh ? '同事' : 'Colleague')));
    if (controllerName.isNotEmpty && controllerName != who) {
      return '$who · $controllerName';
    }
    return who;
  }

  /// Concise pill label shown on Home device cards.
  String cardBadgeLabel({
    required bool isZh,
    required String myPeerId,
    int sessionCount = 1,
  }) {
    if (sessionCount > 1) {
      if (privacyActive) {
        return isZh
            ? '隐私远控 · $sessionCount台接入'
            : 'Privacy · $sessionCount connected';
      }
      return isZh ? '$sessionCount台设备接入中' : '$sessionCount connected';
    }
    if (isControlledByLocalPeer(myPeerId)) {
      if (viewOnly) {
        return isZh ? '本机观看中' : 'Viewing here';
      }
      return isZh ? '本机控制中' : 'Controlling here';
    }
    if (isSelfAccount) {
      final dev = controllerDisplayLabel(isZh: isZh);
      if (viewOnly) {
        return isZh ? '$dev 观看中' : '$dev viewing';
      }
      return isZh ? '$dev 控制中 · 接管' : '$dev controlling · Take over';
    }
    final who = actorName.isNotEmpty
        ? actorName
        : (actorUsername.isNotEmpty
            ? actorUsername
            : (isOwnerControlled
                ? (isZh ? '机主' : 'Owner')
                : (controllerName.isNotEmpty
                    ? controllerName
                    : (isZh ? '其他设备' : 'Other device'))));
    if (viewOnly) {
      return isZh ? '$who 观看中' : '$who viewing';
    }
    return isZh ? '$who 控制中' : '$who controlling';
  }

  @override
  bool operator ==(Object other) {
    return other is KapiActiveSessionInfo &&
        other.connId == connId &&
        other.isSelfAccount == isSelfAccount &&
        other.isOwnerControlled == isOwnerControlled &&
        other.actorUsername == actorUsername &&
        other.actorName == actorName &&
        other.controllerPeerId == controllerPeerId &&
        other.controllerName == controllerName &&
        other.controllerPlatform == controllerPlatform &&
        other.privacyActive == privacyActive &&
        other.viewOnly == viewOnly &&
        other.startedAt == startedAt &&
        other.updatedAt == updatedAt &&
        other.expiresAt == expiresAt;
  }

  @override
  int get hashCode => Object.hash(
        connId,
        isSelfAccount,
        isOwnerControlled,
        actorUsername,
        actorName,
        controllerPeerId,
        controllerName,
        controllerPlatform,
        privacyActive,
        viewOnly,
        startedAt,
        updatedAt,
        expiresAt,
      );
}

typedef KapiActiveSessionRequestFn = Future<KapiDeviceManageHttpResponse>
    Function(Uri uri, {Map<String, String>? headers});

typedef KapiActiveSessionPostFn = Future<KapiDeviceManageHttpResponse> Function(
  Uri uri, {
  Map<String, String>? headers,
  String? body,
});

/// Shared reactive cache & lightweight foreground poller for `GET /api/active-sessions`,
/// inline `active_sessions`/`active_session` fields returned by `/api/ab/peers` and
/// `/api/devices`, and remote disconnect requests via `POST /api/active-session/disconnect`.
class KapiActiveSessionStore extends ChangeNotifier {
  static final KapiActiveSessionStore instance = KapiActiveSessionStore();

  final Future<String> Function()? apiBaseUrlProvider;
  final Map<String, String> Function()? headersProvider;
  final KapiActiveSessionRequestFn? requestOverride;
  final KapiActiveSessionPostFn? postOverride;
  final Duration pollInterval;

  KapiActiveSessionStore({
    this.apiBaseUrlProvider,
    this.headersProvider,
    this.requestOverride,
    this.postOverride,
    Duration? pollInterval,
  }) : pollInterval = pollInterval ??
            (isMobile
                ? const Duration(seconds: 8)
                : const Duration(seconds: 6));

  final Map<String, List<KapiActiveSessionInfo>> _sessionsByPeer =
      <String, List<KapiActiveSessionInfo>>{};
  int _pollRefCount = 0;
  Timer? _pollTimer;
  bool _inFlight = false;
  bool _unsupportedServer = false;
  bool _backgrounded = false;
  int _generation = 0;

  Map<String, KapiActiveSessionInfo> get sessions {
    final out = <String, KapiActiveSessionInfo>{};
    for (final entry in _sessionsByPeer.entries) {
      final live = _liveList(entry.value);
      if (live.isNotEmpty) {
        out[entry.key] = live.first;
      }
    }
    return Map<String, KapiActiveSessionInfo>.unmodifiable(out);
  }

  Map<String, List<KapiActiveSessionInfo>> get sessionsByPeer {
    final out = <String, List<KapiActiveSessionInfo>>{};
    for (final entry in _sessionsByPeer.entries) {
      final live = _liveList(entry.value);
      if (live.isNotEmpty) {
        out[entry.key] = List<KapiActiveSessionInfo>.unmodifiable(live);
      }
    }
    return Map<String, List<KapiActiveSessionInfo>>.unmodifiable(out);
  }

  List<KapiActiveSessionInfo> sessionsFor(String peerId) {
    final key = trimID(peerId.trim());
    if (key.isEmpty) return const <KapiActiveSessionInfo>[];
    final list = _sessionsByPeer[key];
    if (list == null || list.isEmpty) return const <KapiActiveSessionInfo>[];
    return _liveList(list);
  }

  int sessionCountFor(String peerId) => sessionsFor(peerId).length;

  KapiActiveSessionInfo? sessionFor(String peerId) {
    final list = sessionsFor(peerId);
    return list.isEmpty ? null : list.first;
  }

  static List<KapiActiveSessionInfo> _liveList(
    List<KapiActiveSessionInfo> raw,
  ) {
    if (raw.isEmpty) return const <KapiActiveSessionInfo>[];
    return raw.where((s) => !s.isExpired).toList(growable: false);
  }

  /// Merges inline `active_sessions` / `active_session` payloads for a batch of
  /// peers with at most one `notifyListeners()` call per page.
  void mergeFromPeerJsonBatch(
    Iterable<MapEntry<String, Map<String, dynamic>>> entries,
  ) {
    bool changed = false;
    for (final entry in entries) {
      final key = trimID(entry.key.trim());
      if (key.isEmpty) continue;
      final hasList = entry.value.containsKey('active_sessions');
      final hasSingle = entry.value.containsKey('active_session');
      if (!hasList && !hasSingle) {
        continue;
      }
      List<KapiActiveSessionInfo> parsed = const <KapiActiveSessionInfo>[];
      if (hasList) {
        parsed = KapiActiveSessionInfo.tryParseList(
          entry.value['active_sessions'],
        );
      } else if (hasSingle) {
        final single =
            KapiActiveSessionInfo.tryParse(entry.value['active_session']);
        if (single != null) {
          parsed = <KapiActiveSessionInfo>[single];
        }
      }
      if (parsed.isEmpty) {
        if (_sessionsByPeer.remove(key) != null) {
          changed = true;
        }
        continue;
      }
      if (!_listEquals(_sessionsByPeer[key], parsed)) {
        _sessionsByPeer[key] = parsed;
        changed = true;
      }
    }
    if (changed) {
      notifyListeners();
    }
  }

  /// Merges an optional `active_sessions` / `active_session` projection
  /// returned inline on a peer object from `/api/ab/peers` or `/api/devices`.
  void mergeFromPeerJson(String peerId, Map<String, dynamic> peerJson) {
    mergeFromPeerJsonBatch([MapEntry(peerId, peerJson)]);
  }

  void clear({bool resetUnsupported = true}) {
    _generation++;
    if (resetUnsupported) {
      _unsupportedServer = false;
    }
    if (_sessionsByPeer.isNotEmpty) {
      _sessionsByPeer.clear();
      notifyListeners();
    }
  }

  void setBackgrounded(bool backgrounded) {
    if (_backgrounded == backgrounded) return;
    _backgrounded = backgrounded;
    if (_backgrounded) {
      _pollTimer?.cancel();
      _pollTimer = null;
    } else if (_pollRefCount > 0) {
      _startTimerIfNeeded();
      unawaited(refresh());
    }
  }

  void acquirePolling() {
    _pollRefCount++;
    if (_pollRefCount == 1 && !_backgrounded) {
      _startTimerIfNeeded();
      unawaited(refresh());
    }
  }

  void releasePolling() {
    if (_pollRefCount > 0) {
      _pollRefCount--;
    }
    if (_pollRefCount == 0) {
      _pollTimer?.cancel();
      _pollTimer = null;
    }
  }

  void _startTimerIfNeeded() {
    if (_pollTimer != null || _backgrounded || _pollRefCount <= 0) return;
    _pollTimer = Timer.periodic(pollInterval, (_) {
      if (!_backgrounded && _pollRefCount > 0) {
        unawaited(refresh());
      }
    });
  }

  Future<(Uri?, Map<String, String>?)> _resolveApiEndpointAndHeaders() async {
    final base = apiBaseUrlProvider != null
        ? (await apiBaseUrlProvider!()).trim().replaceAll(RegExp(r'/+$'), '')
        : (await bind.mainGetApiServer()).trim().replaceAll(RegExp(r'/+$'), '');
    final baseUri = _tryParseApiBaseUri(base);
    if (baseUri == null) return (null, null);

    final headers = headersProvider != null
        ? Map<String, String>.from(headersProvider!())
        : Map<String, String>.from(getHttpHeaders());
    final authHeader = headers.entries
        .firstWhere(
          (e) => e.key.toLowerCase() == 'authorization',
          orElse: () => const MapEntry('', ''),
        )
        .value
        .trim();
    if (authHeader.isEmpty ||
        (authHeader.toLowerCase().startsWith('bearer') &&
            authHeader.substring(6).trim().isEmpty)) {
      return (baseUri, null);
    }
    return (baseUri, headers);
  }

  /// Sends a remote disconnect request (`POST /api/active-session/disconnect`)
  /// for either a specific [connId] or [all] active sessions on [targetPeerId].
  Future<bool> disconnectSession(
    String targetPeerId, {
    String? connId,
    bool all = false,
  }) async {
    final cleanPeerId = trimID(targetPeerId.trim());
    final cleanConnId = (connId ?? '').trim();
    if (cleanPeerId.isEmpty || (!all && cleanConnId.isEmpty)) {
      return false;
    }
    try {
      final (baseUri, headers) = await _resolveApiEndpointAndHeaders();
      if (baseUri == null || headers == null) return false;

      final uri = baseUri.replace(
        path: '${baseUri.path}/api/active-session/disconnect',
      );
      final reqHeaders = <String, String>{
        ...headers,
        'Content-Type': 'application/json',
      };
      final body = jsonEncode(<String, dynamic>{
        'target_peer_id': cleanPeerId,
        'all': all,
        if (!all) 'conn_id': cleanConnId,
      });

      final KapiDeviceManageHttpResponse resp;
      if (postOverride != null) {
        resp = await postOverride!(uri, headers: reqHeaders, body: body);
      } else {
        final raw = await http.post(uri, headers: reqHeaders, body: body);
        resp = KapiDeviceManageHttpResponse(
          raw.statusCode,
          decode_http_response(raw),
        );
      }

      if (resp.statusCode != 200) return false;

      // Optimistically update local store for instant UI feedback.
      if (all) {
        if (_sessionsByPeer.remove(cleanPeerId) != null) {
          notifyListeners();
        }
      } else {
        final existing = _sessionsByPeer[cleanPeerId];
        if (existing != null) {
          final remaining = existing
              .where((s) => s.connId != cleanConnId)
              .toList(growable: false);
          if (remaining.isEmpty) {
            _sessionsByPeer.remove(cleanPeerId);
          } else {
            _sessionsByPeer[cleanPeerId] = remaining;
          }
          notifyListeners();
        }
      }
      unawaited(refresh(force: true));
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> refresh({bool force = false}) async {
    if (_inFlight || _unsupportedServer || (!force && _backgrounded)) return;
    final gen = _generation;
    _inFlight = true;
    try {
      final (baseUri, headers) = await _resolveApiEndpointAndHeaders();
      if (baseUri == null) return;
      if (headers == null) {
        if (gen == _generation && _sessionsByPeer.isNotEmpty) {
          _sessionsByPeer.clear();
          notifyListeners();
        }
        return;
      }

      final uri = baseUri.replace(path: '${baseUri.path}/api/active-sessions');
      final KapiDeviceManageHttpResponse resp;
      if (requestOverride != null) {
        resp = await requestOverride!(uri, headers: headers);
      } else {
        final raw = await http.get(uri, headers: headers);
        resp = KapiDeviceManageHttpResponse(
          raw.statusCode,
          decode_http_response(raw),
        );
      }

      if (gen != _generation) return;

      if (resp.statusCode == 404 || resp.statusCode == 405) {
        dynamic decoded;
        try {
          decoded = jsonDecode(resp.body);
        } catch (_) {}
        final hasStructuredError = decoded is Map && decoded['error'] is String;
        if (!hasStructuredError) {
          _unsupportedServer = true;
        }
        return;
      }
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        if (_sessionsByPeer.isNotEmpty) {
          _sessionsByPeer.clear();
          notifyListeners();
        }
        return;
      }
      if (resp.statusCode != 200) return;

      final decoded = jsonDecode(resp.body);
      if (decoded is! Map) return;

      final next = <String, List<KapiActiveSessionInfo>>{};
      final rawByPeer = decoded['sessions_by_peer'];
      if (rawByPeer is Map) {
        for (final entry in rawByPeer.entries) {
          final key = trimID(entry.key.toString().trim());
          if (key.isEmpty) continue;
          final list = KapiActiveSessionInfo.tryParseList(entry.value);
          if (list.isNotEmpty) {
            next[key] = list;
          }
        }
      } else {
        final rawMap = decoded['sessions'];
        if (rawMap is! Map) return;
        for (final entry in rawMap.entries) {
          final key = trimID(entry.key.toString().trim());
          if (key.isEmpty) continue;
          final parsed = KapiActiveSessionInfo.tryParse(entry.value);
          if (parsed != null) {
            next[key] = <KapiActiveSessionInfo>[parsed];
          }
        }
      }

      if (!_mapListEquals(_sessionsByPeer, next)) {
        _sessionsByPeer
          ..clear()
          ..addAll(next);
        notifyListeners();
      }
    } catch (_) {
      // Transient network errors never disrupt Home cards.
    } finally {
      _inFlight = false;
    }
  }

  static Uri? _tryParseApiBaseUri(String raw) {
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
    return parsed.replace(
      scheme: scheme,
      path: parsed.path.replaceAll(RegExp(r'/+$'), ''),
    );
  }

  static bool _listEquals(
    List<KapiActiveSessionInfo>? a,
    List<KapiActiveSessionInfo>? b,
  ) {
    if (a == null && b == null) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool _mapListEquals(
    Map<String, List<KapiActiveSessionInfo>> a,
    Map<String, List<KapiActiveSessionInfo>> b,
  ) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!_listEquals(entry.value, b[entry.key])) return false;
    }
    return true;
  }

  @visibleForTesting
  void setSessionsForTest(Map<String, KapiActiveSessionInfo> next) {
    _sessionsByPeer
      ..clear()
      ..addEntries(
        next.entries.map((e) => MapEntry(e.key, <KapiActiveSessionInfo>[e.value])),
      );
    notifyListeners();
  }

  @visibleForTesting
  void setSessionsByPeerForTest(Map<String, List<KapiActiveSessionInfo>> next) {
    _sessionsByPeer
      ..clear()
      ..addEntries(
        next.entries
            .where((e) => e.value.isNotEmpty)
            .map((e) => MapEntry(e.key, List<KapiActiveSessionInfo>.from(e.value))),
      );
    notifyListeners();
  }
}
