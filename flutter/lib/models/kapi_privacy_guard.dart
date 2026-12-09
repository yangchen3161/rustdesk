import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/models/platform_model.dart';

const String kOptionKapiPrivacyGuard = 'kapi-privacy-guard';
const String kOptionKapiAutoUnlockEnabled = 'kapi-auto-unlock-enabled';
const String kOptionKapiAutoUnlockPassword = 'kapi-auto-unlock-password';
const String kOptionKapiAutoUnlockPasswordSet = 'kapi-auto-unlock-password-set';

class KapiPrivacyGuardBindings {
  final String Function(String key) getOptionSync;
  final Future<void> Function(String key, String value) setOption;

  const KapiPrivacyGuardBindings({
    required this.getOptionSync,
    required this.setOption,
  });

  static final KapiPrivacyGuardBindings live = KapiPrivacyGuardBindings(
    getOptionSync: (key) => bind.mainGetOptionSync(key: key),
    setOption: (key, value) => bind.mainSetOption(key: key, value: value),
  );
}

@visibleForTesting
KapiPrivacyGuardBindings? kapiPrivacyGuardBindingsOverride;

KapiPrivacyGuardBindings _resolveBindings(KapiPrivacyGuardBindings? bindings) =>
    bindings ?? kapiPrivacyGuardBindingsOverride ?? KapiPrivacyGuardBindings.live;

bool isKapiPrivacyGuardEnabled({KapiPrivacyGuardBindings? bindings}) {
  return _resolveBindings(bindings).getOptionSync(kOptionKapiPrivacyGuard) ==
      'Y';
}

bool isKapiAutoUnlockEnabled({KapiPrivacyGuardBindings? bindings}) {
  final b = _resolveBindings(bindings);
  return b.getOptionSync(kOptionKapiPrivacyGuard) == 'Y' &&
      b.getOptionSync(kOptionKapiAutoUnlockEnabled) == 'Y';
}

bool hasKapiAutoUnlockPassword({KapiPrivacyGuardBindings? bindings}) {
  return _resolveBindings(bindings)
          .getOptionSync(kOptionKapiAutoUnlockPasswordSet) ==
      'Y';
}

Future<void> setKapiPrivacyGuardEnabled(
  bool enabled, {
  KapiPrivacyGuardBindings? bindings,
}) {
  return _resolveBindings(bindings)
      .setOption(kOptionKapiPrivacyGuard, enabled ? 'Y' : '');
}

Future<void> setKapiAutoUnlockEnabled(
  bool enabled, {
  KapiPrivacyGuardBindings? bindings,
}) {
  return _resolveBindings(bindings)
      .setOption(kOptionKapiAutoUnlockEnabled, enabled ? 'Y' : '');
}

/// Verifies [password] against macOS OpenDirectory and stores it exclusively in
/// the local macOS Login Keychain. Never writes to config files.
Future<void> saveKapiAutoUnlockPassword(
  String password, {
  KapiPrivacyGuardBindings? bindings,
}) {
  return _resolveBindings(bindings)
      .setOption(kOptionKapiAutoUnlockPassword, password);
}

/// Deletes the stored auto-unlock password from macOS Login Keychain and turns
/// off the auto-unlock toggle.
Future<void> clearKapiAutoUnlockPassword({
  KapiPrivacyGuardBindings? bindings,
}) {
  return _resolveBindings(bindings)
      .setOption(kOptionKapiAutoUnlockPassword, '');
}

String formatKapiAutoUnlockError(
  Object error, {
  required bool isZh,
  bool isPasswordVerification = true,
}) {
  final raw = error.toString();
  if (raw.contains('Invalid macOS login password')) {
    return isZh ? 'Mac 登录密码不正确，请重新输入' : 'Incorrect macOS login password';
  }
  if (raw.contains('Failed to store password in macOS Keychain')) {
    return isZh
        ? '写入本机钥匙串失败，请检查系统权限'
        : 'Failed to store password in macOS Keychain';
  }
  if (raw.contains('Auto-unlock password not configured')) {
    return isZh
        ? '请先配置当前 Mac 登录密码'
        : 'Please configure your macOS login password first';
  }
  if (raw.contains('only supported on macOS')) {
    return isZh
        ? '锁屏自动解锁仅支持 macOS'
        : 'Auto-unlock is only supported on macOS';
  }
  if (raw.contains('host is unavailable')) {
    return isZh
        ? '服务暂不可用，设置未生效'
        : 'Host service unavailable; setting unchanged';
  }
  if (!isPasswordVerification) {
    return isZh ? '设置更新失败，请重试' : 'Failed to update setting';
  }
  return isZh ? '密码校验失败，请重试' : 'Password verification failed';
}
