import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/models/platform_model.dart';

const String kOptionKapiPrivacyGuard = 'kapi-privacy-guard';
const String kOptionKapiPrivacyDisplayMode = 'kapi-privacy-display-mode';
const String kOptionKapiPrivacyWallpaperPreset = 'kapi-privacy-wallpaper-preset';
const String kOptionKapiPrivacyWallpaperPath = 'kapi-privacy-wallpaper-path';
const String kOptionKapiPrivacyExitHotkey = 'kapi-privacy-exit-hotkey';
const String kOptionKapiPrivacyLockOnExit = 'kapi-privacy-lock-on-exit';
const String kOptionKapiAutoUnlockEnabled = 'kapi-auto-unlock-enabled';
const String kOptionKapiAutoUnlockPassword = 'kapi-auto-unlock-password';
const String kOptionKapiAutoUnlockPasswordSet = 'kapi-auto-unlock-password-set';

const String kKapiAutoUnlockFailedToastCode = 'kapi_auto_unlock_failed';
const String kKapiAutoUnlockCooldownToastCode = 'kapi_auto_unlock_cooldown';

const String kSessionCommonKapiRemoteAutoUnlockEnroll =
    'kapi-remote-auto-unlock-enroll';
const String kSessionCommonKapiRemoteAutoUnlockQuery =
    'kapi-remote-auto-unlock-query';

const String kKapiRemoteAutoUnlockPromptNotConfigured = 'not_configured';
const String kKapiRemoteAutoUnlockPromptSavedPasswordFailed =
    'saved_password_failed';

const String kErrRemoteUnlockUnsupportedPlatform = 'unsupported_platform';
const String kErrRemoteUnlockUnauthorizedScope = 'unauthorized_scope';
const String kErrRemoteUnlockPreloginUnsupported = 'prelogin_unsupported';
const String kErrRemoteUnlockUsernameMismatch = 'username_mismatch';
const String kErrRemoteUnlockEmptyPassword = 'empty_password';
const String kErrRemoteUnlockInvalidPassword = 'invalid_password';
const String kErrRemoteUnlockCooldownActive = 'cooldown_active';
const String kErrRemoteUnlockWrongPassword = 'wrong_password';
const String kErrRemoteUnlockKeychainStoreFailed = 'keychain_store_failed';
const String kErrRemoteUnlockOdVerifyFailed = 'od_verify_failed';
const String kErrRemoteUnlockConfigSyncFailed = 'config_sync_failed';
const String kErrRemoteUnlockPrivacyShieldFailed = 'privacy_shield_failed';
const String kErrRemoteUnlockUnlockTimeout = 'unlock_timeout';
const String kErrRemoteUnlockNotLocked = 'not_locked';
const String kErrRemoteUnlockSupersededSession = 'superseded_session';
const String kErrRemoteUnlockSessionNotConnected = 'session_not_connected';
const String kErrRemoteUnlockInsecureSession = 'insecure_session';
const String kErrRemoteUnlockClientTimeout = 'client_timeout';

const String kKapiPrivacyDisplayModeWallpaper = 'wallpaper';
const String kKapiPrivacyDisplayModeBlack = 'black';

const String kKapiPrivacyWallpaperPresetDefault = 'default';
const String kKapiPrivacyWallpaperPresetUpdate = 'update';
const String kKapiPrivacyWallpaperPresetTerminal = 'terminal';
const String kKapiPrivacyWallpaperPresetCapy = 'capy';
const String kKapiPrivacyWallpaperPresetClock = 'clock';
const String kKapiPrivacyWallpaperPresetAurora = 'aurora';
const String kKapiPrivacyWallpaperPresetCustom = 'custom';

const List<String> kKapiPrivacyBuiltInWallpaperPresets = [
  kKapiPrivacyWallpaperPresetDefault,
  kKapiPrivacyWallpaperPresetUpdate,
  kKapiPrivacyWallpaperPresetTerminal,
  kKapiPrivacyWallpaperPresetCapy,
  kKapiPrivacyWallpaperPresetClock,
  kKapiPrivacyWallpaperPresetAurora,
];

const String kKapiPrivacyExitHotkeyCtrlOptCmdP = 'ctrl+opt+cmd+p';
const String kKapiPrivacyExitHotkeyCtrlOptCmdEsc = 'ctrl+opt+cmd+esc';
const String kKapiPrivacyExitHotkeyCtrlOptCmdX = 'ctrl+opt+cmd+x';
const String kKapiPrivacyExitHotkeyNone = 'none';

const List<String> kKapiPrivacyExitHotkeyPresets = [
  kKapiPrivacyExitHotkeyCtrlOptCmdP,
  kKapiPrivacyExitHotkeyCtrlOptCmdEsc,
  kKapiPrivacyExitHotkeyCtrlOptCmdX,
  kKapiPrivacyExitHotkeyNone,
];

class KapiPrivacyGuardBindings {
  final String Function(String key) getOptionSync;
  final Future<void> Function(String key, String value) setOption;
  final Future<String?> Function()? pickWallpaperPath;

  const KapiPrivacyGuardBindings({
    required this.getOptionSync,
    required this.setOption,
    this.pickWallpaperPath,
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

/// Auto Privacy Guard defaults to ON (`true`) unless explicitly disabled (`"N"`).
bool isKapiPrivacyGuardEnabled({KapiPrivacyGuardBindings? bindings}) {
  final raw =
      _resolveBindings(bindings).getOptionSync(kOptionKapiPrivacyGuard).trim();
  return raw.toUpperCase() != 'N';
}

/// Auto-lock screen when exiting Privacy Guard / remote session defaults to OFF
/// (`false`) unless explicitly enabled (`"Y"`).
bool isKapiPrivacyLockOnExitEnabled({KapiPrivacyGuardBindings? bindings}) {
  final raw = _resolveBindings(bindings)
      .getOptionSync(kOptionKapiPrivacyLockOnExit)
      .trim();
  return raw.toUpperCase() == 'Y';
}

/// Privacy display mode defaults to `wallpaper` unless explicitly set to `black`.
String getKapiPrivacyDisplayMode({KapiPrivacyGuardBindings? bindings}) {
  final raw = _resolveBindings(bindings)
      .getOptionSync(kOptionKapiPrivacyDisplayMode)
      .trim()
      .toLowerCase();
  return raw == kKapiPrivacyDisplayModeBlack
      ? kKapiPrivacyDisplayModeBlack
      : kKapiPrivacyDisplayModeWallpaper;
}

String getKapiPrivacyWallpaperPath({KapiPrivacyGuardBindings? bindings}) {
  return _resolveBindings(bindings)
      .getOptionSync(kOptionKapiPrivacyWallpaperPath)
      .trim();
}

String getKapiPrivacyWallpaperPreset({KapiPrivacyGuardBindings? bindings}) {
  final b = _resolveBindings(bindings);
  final raw =
      b.getOptionSync(kOptionKapiPrivacyWallpaperPreset).trim().toLowerCase();
  final hasCustom = getKapiPrivacyWallpaperPath(bindings: b).isNotEmpty;
  if (raw.isEmpty) {
    return hasCustom
        ? kKapiPrivacyWallpaperPresetCustom
        : kKapiPrivacyWallpaperPresetDefault;
  }
  if (raw == kKapiPrivacyWallpaperPresetCustom) {
    return hasCustom
        ? kKapiPrivacyWallpaperPresetCustom
        : kKapiPrivacyWallpaperPresetDefault;
  }
  if (kKapiPrivacyBuiltInWallpaperPresets.contains(raw)) {
    return raw;
  }
  return kKapiPrivacyWallpaperPresetDefault;
}

String formatKapiWallpaperPresetLabel(String preset, {required bool isZh}) {
  switch (preset) {
    case kKapiPrivacyWallpaperPresetUpdate:
      return isZh ? '系统更新' : 'Updating';
    case kKapiPrivacyWallpaperPresetTerminal:
      return isZh ? '编译终端' : 'Build Log';
    case kKapiPrivacyWallpaperPresetCapy:
      return isZh ? '咔皮值班' : 'Capy Duty';
    case kKapiPrivacyWallpaperPresetClock:
      return isZh ? '翻页时钟' : 'Flip Clock';
    case kKapiPrivacyWallpaperPresetAurora:
      return isZh ? '极光无字' : 'Aurora';
    case kKapiPrivacyWallpaperPresetCustom:
      return isZh ? '本地图片' : 'Local Image';
    case kKapiPrivacyWallpaperPresetDefault:
    default:
      return isZh ? '默认守护' : 'Default';
  }
}

String getKapiPrivacyExitHotkey({KapiPrivacyGuardBindings? bindings}) {
  final raw = _resolveBindings(bindings)
      .getOptionSync(kOptionKapiPrivacyExitHotkey)
      .trim()
      .toLowerCase();
  if (kKapiPrivacyExitHotkeyPresets.contains(raw)) {
    return raw;
  }
  return kKapiPrivacyExitHotkeyCtrlOptCmdP;
}

String formatKapiPrivacyExitHotkeyLabel(String preset, {required bool isZh}) {
  switch (preset) {
    case kKapiPrivacyExitHotkeyCtrlOptCmdP:
      return '⌃⌥⌘P';
    case kKapiPrivacyExitHotkeyCtrlOptCmdEsc:
      return '⌃⌥⌘Esc';
    case kKapiPrivacyExitHotkeyCtrlOptCmdX:
      return '⌃⌥⌘X';
    case kKapiPrivacyExitHotkeyNone:
      return isZh ? '关闭' : 'Off';
    default:
      return '⌃⌥⌘P';
  }
}

String formatKapiWallpaperDisplayName(String path, {required bool isZh}) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) {
    return isZh ? '默认壁纸' : 'Default wallpaper';
  }
  final normalized = trimmed.replaceAll('\\', '/');
  final slashIdx = normalized.lastIndexOf('/');
  final name = slashIdx >= 0 ? normalized.substring(slashIdx + 1) : normalized;
  return name.isNotEmpty ? name : (isZh ? '默认壁纸' : 'Default wallpaper');
}

bool isKapiAutoUnlockEnabled({KapiPrivacyGuardBindings? bindings}) {
  final b = _resolveBindings(bindings);
  return isKapiPrivacyGuardEnabled(bindings: b) &&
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
      .setOption(kOptionKapiPrivacyGuard, enabled ? 'Y' : 'N');
}

Future<void> setKapiPrivacyLockOnExitEnabled(
  bool enabled, {
  KapiPrivacyGuardBindings? bindings,
}) {
  return _resolveBindings(bindings)
      .setOption(kOptionKapiPrivacyLockOnExit, enabled ? 'Y' : 'N');
}

Future<void> setKapiPrivacyDisplayMode(
  String mode, {
  KapiPrivacyGuardBindings? bindings,
}) {
  final normalized = mode == kKapiPrivacyDisplayModeBlack
      ? kKapiPrivacyDisplayModeBlack
      : kKapiPrivacyDisplayModeWallpaper;
  return _resolveBindings(bindings)
      .setOption(kOptionKapiPrivacyDisplayMode, normalized);
}

Future<void> setKapiPrivacyWallpaperPreset(
  String preset, {
  KapiPrivacyGuardBindings? bindings,
}) {
  final normalized = (preset == kKapiPrivacyWallpaperPresetCustom ||
          kKapiPrivacyBuiltInWallpaperPresets.contains(preset))
      ? preset
      : kKapiPrivacyWallpaperPresetDefault;
  return _resolveBindings(bindings)
      .setOption(kOptionKapiPrivacyWallpaperPreset, normalized);
}

Future<void> setKapiPrivacyWallpaperPath(
  String path, {
  KapiPrivacyGuardBindings? bindings,
}) {
  return _resolveBindings(bindings)
      .setOption(kOptionKapiPrivacyWallpaperPath, path.trim());
}

Future<void> setKapiPrivacyExitHotkey(
  String preset, {
  KapiPrivacyGuardBindings? bindings,
}) {
  final normalized = kKapiPrivacyExitHotkeyPresets.contains(preset)
      ? preset
      : kKapiPrivacyExitHotkeyCtrlOptCmdP;
  return _resolveBindings(bindings)
      .setOption(kOptionKapiPrivacyExitHotkey, normalized);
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
  if (raw.contains('Unsupported wallpaper image format')) {
    return isZh
        ? '仅支持 PNG / JPG / WebP / HEIC 图片'
        : 'Only PNG / JPG / WebP / HEIC images are supported';
  }
  if (raw.contains('Wallpaper file size')) {
    return isZh
        ? '壁纸图片不能超过 20MB'
        : 'Wallpaper image must be 20MB or smaller';
  }
  if (raw.contains('Wallpaper file is not readable') ||
      raw.contains('Wallpaper path')) {
    return isZh ? '壁纸文件不可读，请重新选择' : 'Wallpaper file is unreadable';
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

String formatKapiRemoteToastMessage(String code, {required bool isZh}) {
  switch (code.trim()) {
    case kKapiAutoUnlockFailedToastCode:
      return isZh
          ? '自动解锁未生效，请手动输入密码'
          : 'Auto-unlock failed; enter password';
    case kKapiAutoUnlockCooldownToastCode:
      return isZh
          ? '自动解锁冷却中，请先手动输入密码'
          : 'Auto-unlock cooling down; enter password';
    default:
      return '';
  }
}

bool _parseEventBool(dynamic raw) {
  if (raw is bool) return raw;
  final s = raw?.toString().trim().toLowerCase() ?? '';
  return s == 'true' || s == '1' || s == 'y';
}

@immutable
class KapiRemoteAutoUnlockState {
  final bool supported;
  final bool screenLocked;
  final bool autoUnlockConfigured;
  final bool isPrelogin;
  final String osUsername;
  final bool promptRecommended;
  final String promptReason;

  const KapiRemoteAutoUnlockState({
    required this.supported,
    required this.screenLocked,
    required this.autoUnlockConfigured,
    required this.isPrelogin,
    required this.osUsername,
    required this.promptRecommended,
    required this.promptReason,
  });

  factory KapiRemoteAutoUnlockState.fromEvent(Map<String, dynamic> evt) {
    return KapiRemoteAutoUnlockState(
      supported: _parseEventBool(evt['supported']),
      screenLocked: _parseEventBool(evt['screen_locked']),
      autoUnlockConfigured: _parseEventBool(evt['auto_unlock_configured']),
      isPrelogin: _parseEventBool(evt['is_prelogin']),
      osUsername: evt['os_username']?.toString().trim() ?? '',
      promptRecommended: _parseEventBool(evt['prompt_recommended']),
      promptReason: evt['prompt_reason']?.toString().trim() ?? '',
    );
  }

  KapiRemoteAutoUnlockState copyWith({
    bool? supported,
    bool? screenLocked,
    bool? autoUnlockConfigured,
    bool? isPrelogin,
    String? osUsername,
    bool? promptRecommended,
    String? promptReason,
  }) {
    return KapiRemoteAutoUnlockState(
      supported: supported ?? this.supported,
      screenLocked: screenLocked ?? this.screenLocked,
      autoUnlockConfigured: autoUnlockConfigured ?? this.autoUnlockConfigured,
      isPrelogin: isPrelogin ?? this.isPrelogin,
      osUsername: osUsername ?? this.osUsername,
      promptRecommended: promptRecommended ?? this.promptRecommended,
      promptReason: promptReason ?? this.promptReason,
    );
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is KapiRemoteAutoUnlockState &&
            other.supported == supported &&
            other.screenLocked == screenLocked &&
            other.autoUnlockConfigured == autoUnlockConfigured &&
            other.isPrelogin == isPrelogin &&
            other.osUsername == osUsername &&
            other.promptRecommended == promptRecommended &&
            other.promptReason == promptReason);
  }

  @override
  int get hashCode => Object.hash(
        supported,
        screenLocked,
        autoUnlockConfigured,
        isPrelogin,
        osUsername,
        promptRecommended,
        promptReason,
      );
}

@immutable
class KapiRemoteAutoUnlockEnrollResult {
  final String requestId;
  final bool ok;
  final String errorCode;
  final bool savedToHost;
  final bool unlocked;
  final bool screenLocked;
  final bool autoUnlockConfigured;
  final bool hasLiveState;

  const KapiRemoteAutoUnlockEnrollResult({
    required this.requestId,
    required this.ok,
    required this.errorCode,
    required this.savedToHost,
    required this.unlocked,
    required this.screenLocked,
    required this.autoUnlockConfigured,
    this.hasLiveState = false,
  });

  factory KapiRemoteAutoUnlockEnrollResult.fromEvent(Map<String, dynamic> evt) {
    final hasLive = evt.containsKey('has_live_state')
        ? _parseEventBool(evt['has_live_state'])
        : _parseEventBool(evt['ok']);
    return KapiRemoteAutoUnlockEnrollResult(
      requestId: evt['request_id']?.toString().trim() ?? '',
      ok: _parseEventBool(evt['ok']),
      errorCode: evt['error_code']?.toString().trim() ?? '',
      savedToHost: _parseEventBool(evt['saved_to_host']),
      unlocked: _parseEventBool(evt['unlocked']),
      screenLocked: _parseEventBool(evt['screen_locked']),
      autoUnlockConfigured: _parseEventBool(evt['auto_unlock_configured']),
      hasLiveState: hasLive,
    );
  }
}

String encodeKapiRemoteAutoUnlockEnrollPayload({
  required String requestId,
  required String username,
  required String password,
  required bool saveToHost,
  required bool unlockNow,
}) {
  return jsonEncode(<String, dynamic>{
    'request_id': requestId,
    'username': username,
    'password': password,
    'save_to_host': saveToHost,
    'unlock_now': unlockNow,
  });
}

String formatKapiRemoteAutoUnlockError(
  String errorCode, {
  required bool isZh,
  bool savedToHost = false,
}) {
  switch (errorCode.trim()) {
    case kErrRemoteUnlockWrongPassword:
      return isZh
          ? '系统登录密码不正确，请检查后重试'
          : 'Incorrect system login password';
    case kErrRemoteUnlockCooldownActive:
      return isZh
          ? '密码错误次数过多，请 30 秒后再试'
          : 'Too many wrong passwords; retry in 30 seconds';
    case kErrRemoteUnlockUsernameMismatch:
      return isZh
          ? '系统账号与被控电脑当前登录用户不一致'
          : 'Username does not match the active user on the host';
    case kErrRemoteUnlockEmptyPassword:
      return isZh ? '请输入系统登录密码' : 'Enter the system login password';
    case kErrRemoteUnlockInvalidPassword:
      return isZh ? '密码格式无效或过长' : 'Invalid password format or length';
    case kErrRemoteUnlockPreloginUnsupported:
      return isZh
          ? '被控电脑刚重启且处于磁盘解锁界面，需本机先登录一次'
          : 'Host is at FileVault/pre-login screen; sign in locally once first';
    case kErrRemoteUnlockUnauthorizedScope:
      return isZh
          ? '仅同账号本人设备支持远程免密配置'
          : 'Remote auto-unlock is only available for your own devices';
    case kErrRemoteUnlockUnsupportedPlatform:
      return isZh
          ? '当前被控端暂不支持远程免密同步'
          : 'Remote auto-unlock sync is not supported on this host';
    case kErrRemoteUnlockKeychainStoreFailed:
      return isZh
          ? '被控端写入本机钥匙串失败，请检查系统权限'
          : 'Host failed to store password in Keychain';
    case kErrRemoteUnlockOdVerifyFailed:
      return isZh
          ? '被控端校验系统账号失败，请稍后重试'
          : 'Host failed to verify the system account';
    case kErrRemoteUnlockConfigSyncFailed:
      return isZh
          ? '同步保存被控端免密配置失败，请重试'
          : 'Failed to save auto-unlock setting on host';
    case kErrRemoteUnlockPrivacyShieldFailed:
      return isZh
          ? (savedToHost
              ? '免密已同步保存，但被控端防窥遮罩未就绪，已取消本次自动解锁'
              : '被控端防窥遮罩未就绪，已取消自动解锁')
          : (savedToHost
              ? 'Saved on host, but privacy shield was not ready to unlock'
              : 'Host privacy shield not ready; unlock aborted');
    case kErrRemoteUnlockUnlockTimeout:
      return isZh
          ? (savedToHost
              ? '免密已同步保存至被控电脑，但本次未能自动跳过锁屏，请查看画面'
              : '密码已校验，但被控电脑未在预期时间内解锁，请查看画面')
          : (savedToHost
              ? 'Saved on host, but lock screen did not dismiss in time'
              : 'Password verified, but lock screen did not dismiss in time');
    case kErrRemoteUnlockNotLocked:
      return isZh ? '被控电脑当前未处于锁屏状态' : 'Host screen is not locked';
    case kErrRemoteUnlockSupersededSession:
    case kErrRemoteUnlockSessionNotConnected:
      return isZh ? '连接已切换或断开，请稍后重试' : 'Session disconnected; please retry';
    case kErrRemoteUnlockInsecureSession:
      return isZh
          ? '当前连接未启用端到端加密，已禁止传输系统密码'
          : 'Refused to send password over an unencrypted session';
    case kErrRemoteUnlockClientTimeout:
      return isZh ? '被控端响应超时，请稍后重试' : 'Host timed out; please retry';
    default:
      return isZh ? '操作失败，请重试' : 'Operation failed; please retry';
  }
}

String formatKapiRemoteAutoUnlockSuccessToast(
  KapiRemoteAutoUnlockEnrollResult result, {
  required bool isZh,
}) {
  if (result.unlocked && result.savedToHost) {
    return isZh
        ? '已解锁并同步保存免密，下次连接将自动解锁'
        : 'Unlocked and saved auto-unlock on host';
  }
  if (result.unlocked) {
    return isZh ? '已解锁远程电脑' : 'Remote computer unlocked';
  }
  if (result.savedToHost) {
    return isZh
        ? '已同步保存免密至被控电脑，下次锁屏连接将自动解锁'
        : 'Auto-unlock saved on host for future lock-screen sessions';
  }
  return isZh ? '已完成' : 'Done';
}
