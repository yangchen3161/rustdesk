import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';

/// Feature flag gating the KapiDesk UU/mobile-aligned desktop shell on macOS & Windows.
/// Flip to `false` to fall back to the upstream RustDesk desktop widgets.
const bool kUseKapiMacDesktopUi = true;

/// Test-only override for [shouldUseKapiMacDesktopUi].
@visibleForTesting
bool? kapiMacDesktopUiOverride;

bool shouldUseKapiMacDesktopUi() =>
    kapiMacDesktopUiOverride ?? ((isMacOS || isWindows) && kUseKapiMacDesktopUi);

/// Test-only override for [kapiTranslate] so widget tests can render the shell
/// without initializing native RustDesk FFI bindings.
@visibleForTesting
String Function(String)? kapiTranslateOverride;

String kapiTranslate(String key) =>
    kapiTranslateOverride != null ? kapiTranslateOverride!(key) : translate(key);

/// Default macOS brand name displayed across the KapiDesk shell, window
/// titles, and macOS permission prompts when Rust's runtime `APP_NAME` is
/// still the upstream `RustDesk` default.
const String kKapiMacDefaultBrandName = 'KapiDesk';

/// Resolves the macOS display brand name. Keeps explicit third-party custom
/// client names intact while upgrading the default `RustDesk` string to
/// `KapiDesk` so in-app UI matches the macOS `CFBundleDisplayName` and TCC
/// System Settings entries.
String resolveKapiMacBrandName(String? runtimeAppName) {
  final trimmed = runtimeAppName?.trim() ?? '';
  if (trimmed.isEmpty || trimmed.toLowerCase() == 'rustdesk') {
    return kKapiMacDefaultBrandName;
  }
  return trimmed;
}

/// Replaces literal upstream `RustDesk` mentions inside localized prompts
/// (e.g., macOS Screen Recording / Accessibility / Input Monitoring banners)
/// with the active macOS display brand name.
String kapiBrandizeText(String text, {String? brandName}) {
  final resolved = resolveKapiMacBrandName(brandName);
  if (resolved.toLowerCase() == 'rustdesk') return text;
  return text.replaceAll('RustDesk', resolved);
}

/// Extracts the enclosing `.app` bundle path from a macOS executable path
/// (e.g. `/Applications/KapiDesk.app/Contents/MacOS/RustDesk` ->
/// `/Applications/KapiDesk.app`). Returns `null` when not running from a `.app`.
String? resolveKapiAppBundlePath(String executablePath) {
  final normalized = executablePath.trim();
  if (normalized.isEmpty) return null;
  const marker = '.app/';
  final idx = normalized.indexOf(marker);
  if (idx != -1) {
    return normalized.substring(0, idx + 4);
  }
  if (normalized.endsWith('.app')) {
    return normalized;
  }
  return null;
}

/// Returns `true` when the macOS `.app` bundle resides inside `/Applications`
/// or `~/Applications` (and is not running from a mounted DMG volume or
/// App Translocation staging path).
bool isKapiAppInApplications(String executablePath, {String? homeDir}) {
  final bundlePath = resolveKapiAppBundlePath(executablePath);
  if (bundlePath == null) return false;
  if (bundlePath.startsWith('/Applications/')) {
    return true;
  }
  final home = homeDir?.trim() ?? '';
  if (home.isNotEmpty) {
    final normalizedHome =
        home.endsWith('/') ? home.substring(0, home.length - 1) : home;
    if (bundlePath.startsWith('$normalizedHome/Applications/')) {
      return true;
    }
  }
  return false;
}

/// UU-aligned desktop remote window top tab bar height (accommodating curved
/// multi-monitor tabs, signal/timer pill, and Control Center entry).
const double kKapiRemoteTabBarHeight = 38.0;

/// Resolves the active remote-screen top tab bar height.
double resolveDesktopRemoteTabBarHeight() =>
    shouldUseKapiMacDesktopUi() ? kKapiRemoteTabBarHeight : kDesktopRemoteTabBarHeight;

/// Slim right-edge ear window size when the host CM capsule auto-hides.
const Size kKapiCmEdgeEarWindowSize = Size(48, 52);

/// Windows outer window size for the host CM edge ear, accounting for
/// `window_manager`'s `WM_NCCALCSIZE` hidden-titlebar resize frame (`16x8px`)
/// so the visible client area remains `48x52` and exceeds the custom min size.
const Size kKapiCmWindowsEdgeEarWindowSize = Size(64, 60);

/// Ultra-minimal floating capsule window size for an active single-client host CM.
const Size kKapiCmCapsuleWindowSize = Size(268, 52);

/// Windows outer window size for the host CM capsule (`268x52` client area +
/// `16x8px` hidden-titlebar frame).
const Size kKapiCmWindowsCapsuleWindowSize = Size(284, 60);

/// Collapsed mini-pill window size for the incoming connection card.
const Size kKapiCmCollapsedWindowSize = kKapiCmCapsuleWindowSize;

/// Resolves the platform-aware outer CM edge-ear window size.
Size resolveKapiCmEdgeEarWindowSize() =>
    isWindows ? kKapiCmWindowsEdgeEarWindowSize : kKapiCmEdgeEarWindowSize;

/// Resolves the platform-aware outer CM capsule window size.
Size resolveKapiCmCapsuleWindowSize() =>
    isWindows ? kKapiCmWindowsCapsuleWindowSize : kKapiCmCapsuleWindowSize;

/// Semantic color tokens aligned with native macOS Light and Dark appearances.
@immutable
class KapiDesktopPalette {
  final Color windowBg;
  final Color sidebarBg;
  final Color surface;
  final Color subtle;
  final Color inputBg;
  final Color border;
  final Color borderStrong;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color accent;
  final Color accentSoft;
  final Color accentText;
  final Color green;
  final Color greenSoft;
  final Color amber;
  final Color amberSoft;
  final Color amberBorder;
  final Color danger;
  final Color dangerSoft;
  final Color dangerBorder;

  const KapiDesktopPalette({
    required this.windowBg,
    required this.sidebarBg,
    required this.surface,
    required this.subtle,
    required this.inputBg,
    required this.border,
    required this.borderStrong,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.accent,
    required this.accentSoft,
    required this.accentText,
    required this.green,
    required this.greenSoft,
    required this.amber,
    required this.amberSoft,
    required this.amberBorder,
    required this.danger,
    required this.dangerSoft,
    required this.dangerBorder,
  });

  static const light = KapiDesktopPalette(
    windowBg: Color(0xFFF4F6FA),
    sidebarBg: Color(0xFFFFFFFF),
    surface: Color(0xFFFFFFFF),
    subtle: Color(0xFFF1F5F9),
    inputBg: Color(0xFFF8FAFC),
    border: Color(0xFFE5E8F0),
    borderStrong: Color(0xFFD5DBE7),
    textPrimary: Color(0xFF0F172A),
    textSecondary: Color(0xFF475569),
    textMuted: Color(0xFF94A3B8),
    accent: Color(0xFF2563EB),
    accentSoft: Color(0xFFEFF6FF),
    accentText: Color(0xFF1D4ED8),
    green: Color(0xFF10B981),
    greenSoft: Color(0x1A10B981),
    amber: Color(0xFFD97706),
    amberSoft: Color(0x1AF59E0B),
    amberBorder: Color(0x4DF59E0B),
    danger: Color(0xFFEF4444),
    dangerSoft: Color(0x14EF4444),
    dangerBorder: Color(0x3DEF4444),
  );

  static const dark = KapiDesktopPalette(
    windowBg: Color(0xFF14151A),
    sidebarBg: Color(0xFF1B1D24),
    surface: Color(0xFF21232B),
    subtle: Color(0x0DFFFFFF),
    inputBg: Color(0xFF171920),
    border: Color(0x14FFFFFF),
    borderStrong: Color(0x26FFFFFF),
    textPrimary: Color(0xFFF1F5F9),
    textSecondary: Color(0xFF94A3B8),
    textMuted: Color(0xFF64748B),
    accent: Color(0xFF3B82F6),
    accentSoft: Color(0x263B82F6),
    accentText: Color(0xFF93C5FD),
    green: Color(0xFF34D399),
    greenSoft: Color(0x2410B981),
    amber: Color(0xFFFBBF24),
    amberSoft: Color(0x24F59E0B),
    amberBorder: Color(0x52F59E0B),
    danger: Color(0xFFF87171),
    dangerSoft: Color(0x21EF4444),
    dangerBorder: Color(0x4DEF4444),
  );

  static KapiDesktopPalette of(BuildContext context) {
    return Theme.of(context).brightness == Brightness.dark ? dark : light;
  }
}
