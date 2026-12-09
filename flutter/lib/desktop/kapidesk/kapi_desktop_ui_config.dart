import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';

/// Feature flag gating the KapiDesk macOS desktop shell.
/// Flip to `false` to fall back to the upstream RustDesk desktop widgets.
const bool kUseKapiMacDesktopUi = true;

/// Test-only override for [shouldUseKapiMacDesktopUi].
@visibleForTesting
bool? kapiMacDesktopUiOverride;

bool shouldUseKapiMacDesktopUi() =>
    kapiMacDesktopUiOverride ?? (isMacOS && kUseKapiMacDesktopUi);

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

/// Collapsed mini-pill window size for the macOS incoming connection card
/// (28px tab bar + compact 56px pill + vertical breathing room).
const Size kKapiCmCollapsedWindowSize = Size(300, 96);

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
    windowBg: Color(0xFFF6F7FA),
    sidebarBg: Color(0xFFEDEFF4),
    surface: Color(0xFFFFFFFF),
    subtle: Color(0x0B0F172A),
    inputBg: Color(0xFFF2F4F8),
    border: Color(0x170F172A),
    borderStrong: Color(0x290F172A),
    textPrimary: Color(0xFF0F172A),
    textSecondary: Color(0xFF475569),
    textMuted: Color(0xFF94A3B8),
    accent: Color(0xFF2563EB),
    accentSoft: Color(0x1A2563EB),
    accentText: Color(0xFF1D4ED8),
    green: Color(0xFF059669),
    greenSoft: Color(0x1C059669),
    amber: Color(0xFFD97706),
    amberSoft: Color(0x1CF59E0B),
    amberBorder: Color(0x4DF59E0B),
    danger: Color(0xFFDC2626),
    dangerSoft: Color(0x14DC2626),
    dangerBorder: Color(0x3DDC2626),
  );

  static const dark = KapiDesktopPalette(
    windowBg: Color(0xFF161922),
    sidebarBg: Color(0xFF1B1F2B),
    surface: Color(0xFF202533),
    subtle: Color(0x0DFFFFFF),
    inputBg: Color(0x3D000000),
    border: Color(0x17FFFFFF),
    borderStrong: Color(0x29FFFFFF),
    textPrimary: Color(0xFFF1F5F9),
    textSecondary: Color(0xFF94A3B8),
    textMuted: Color(0xFF64748B),
    accent: Color(0xFF3B82F6),
    accentSoft: Color(0x293B82F6),
    accentText: Color(0xFF93C5FD),
    green: Color(0xFF34D399),
    greenSoft: Color(0x2610B981),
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
