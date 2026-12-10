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
