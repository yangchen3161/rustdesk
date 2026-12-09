import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'platform_model.dart';

const String kOptionKapiAccountTrust = 'kapi-account-trust';
const String kOptionAllowSameAccountConnect = 'allow-same-account-connect';
const String kOptionAllowSharedAccountConnect = 'allow-shared-account-connect';
const String kLocalOptionPreLoginSyncDismissedOwner =
    'kapi-prelogin-sync-dismissed-owner';

/// Extracts a normalized non-secret trust binding JSON string for the local
/// host daemon from a `/api/currentUser` or `/api/oidc/auth-query` payload.
///
/// Returns:
/// - `null` when the server response does not include an `account_trust` object
///   (e.g. legacy server before Ed25519 connect tickets), so callers leave
///   existing local state untouched.
/// - `''` (empty string) when the server explicitly reports `bound != true` or
///   incomplete trust metadata, so callers clear any prior host trust binding.
/// - non-empty JSON string when this device is bound to the signed-in owner and
///   at least one valid Ed25519 verification key is present.
@visibleForTesting
String? parseKapiAccountTrustJson(Map<String, dynamic>? payload) {
  if (payload == null) return null;
  dynamic raw = payload['account_trust'];
  if (raw == null && payload['user'] is Map) {
    raw = (payload['user'] as Map)['account_trust'];
  }
  if (raw is! Map) return null;

  final bound = raw['bound'] == true;
  if (!bound) return '';

  final ownerUserId =
      (raw['bound_owner_user_id'] ?? raw['user_id'] ?? '').toString().trim();
  final issuer = (raw['issuer'] ?? 'kapidesk-api').toString().trim();
  final username = (raw['username'] ?? '').toString().trim();
  final rawKeys = raw['keys'];
  if (ownerUserId.isEmpty || issuer.isEmpty || rawKeys is! List) {
    return '';
  }

  final validKeys = <Map<String, String>>[];
  for (final item in rawKeys) {
    if (item is! Map) continue;
    final kid = (item['kid'] ?? '').toString().trim();
    final alg = (item['alg'] ?? '').toString().trim();
    final publicKey = (item['public_key'] ?? '').toString().trim();
    if (kid.isNotEmpty && alg == 'Ed25519' && publicKey.isNotEmpty) {
      validKeys.add(<String, String>{
        'kid': kid,
        'alg': alg,
        'public_key': publicKey,
      });
    }
  }
  if (validKeys.isEmpty) {
    return '';
  }

  return jsonEncode(<String, dynamic>{
    'issuer': issuer,
    'owner_user_id': ownerUserId,
    'username': username,
    'keys': validKeys,
  });
}

Future<void> applyKapiAccountTrustPayload(
  Map<String, dynamic>? payload, {
  Future<void> Function(String key, String value)? setOptionOverride,
}) async {
  final encoded = parseKapiAccountTrustJson(payload);
  if (encoded == null) return;
  try {
    if (setOptionOverride != null) {
      await setOptionOverride(kOptionKapiAccountTrust, encoded);
    } else {
      await bind.mainSetOption(key: kOptionKapiAccountTrust, value: encoded);
    }
  } catch (e) {
    debugPrint('applyKapiAccountTrustPayload ignored: $e');
  }
}

Future<void> clearKapiAccountTrust({
  Future<void> Function(String key, String value)? setOptionOverride,
}) async {
  try {
    if (setOptionOverride != null) {
      await setOptionOverride(kOptionKapiAccountTrust, '');
    } else {
      await bind.mainSetOption(key: kOptionKapiAccountTrust, value: '');
    }
  } catch (e) {
    debugPrint('clearKapiAccountTrust ignored: $e');
  }
}

bool isKapiSameAccountConnectEnabled() {
  try {
    return bind.mainGetOptionSync(key: kOptionAllowSameAccountConnect) != 'N';
  } catch (_) {
    return true;
  }
}

Future<void> setKapiSameAccountConnectEnabled(bool enabled) async {
  await bind.mainSetOption(
    key: kOptionAllowSameAccountConnect,
    value: enabled ? 'Y' : 'N',
  );
}

bool isKapiSharedAccountConnectEnabled() {
  try {
    return bind.mainGetOptionSync(key: kOptionAllowSharedAccountConnect) != 'N';
  } catch (_) {
    return true;
  }
}

Future<void> setKapiSharedAccountConnectEnabled(bool enabled) async {
  await bind.mainSetOption(
    key: kOptionAllowSharedAccountConnect,
    value: enabled ? 'Y' : 'N',
  );
}
