import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/models/platform_model.dart';

const String kLocalOptionPendingMacServerKickstart =
    'kapi-macos-pending-server-kickstart';
const String kMacLaunchAgentPlistPath =
    '/Library/LaunchAgents/com.carriez.RustDesk_server.plist';
const String kMacLaunchDaemonPlistPath =
    '/Library/LaunchDaemons/com.carriez.RustDesk_service.plist';
const String kMacLaunchAgentLabel = 'com.carriez.RustDesk_server';
const String kMacAgentMachService = 'work.kapi.kapidesk.agent';
const String kMacDaemonMachService = 'work.kapi.kapidesk.daemon';

enum KapiMacDaemonState {
  healthy,
  notInstalled,
  legacyTarget,
  brokenOrTrashedTarget;

  bool get isLegacyOrBroken =>
      this == KapiMacDaemonState.legacyTarget ||
      this == KapiMacDaemonState.brokenOrTrashedTarget;
}

String _decodeXmlEntities(String raw) => raw
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'");

/// Extracts the absolute executable path from an XML launchd plist
/// (`ProgramArguments[0]`, falling back to `Program`).
@visibleForTesting
String? extractMacPlistExecutable(String plistXml) {
  final progArgsMatch = RegExp(
    r'<key>\s*ProgramArguments\s*</key>[\s\S]*?<array>[\s\S]*?<string>([\s\S]*?)</string>',
  ).firstMatch(plistXml);
  if (progArgsMatch != null) {
    final decoded = _decodeXmlEntities(progArgsMatch.group(1) ?? '').trim();
    if (decoded.startsWith('/')) return decoded;
  }
  final progMatch = RegExp(
    r'<key>\s*Program\s*</key>\s*<string>([\s\S]*?)</string>',
  ).firstMatch(plistXml);
  if (progMatch != null) {
    final decoded = _decodeXmlEntities(progMatch.group(1) ?? '').trim();
    if (decoded.startsWith('/')) return decoded;
  }
  return null;
}

bool _hasMachService(String body, String expected) {
  final services = RegExp(
    r'<key>\s*MachServices\s*</key>\s*<dict>(.*?)</dict>',
    dotAll: true,
  ).firstMatch(body.replaceAll(RegExp(r'<!--.*?-->', dotAll: true), ''));
  if (services == null) return false;
  return RegExp(r'<key>\s*' + RegExp.escape(expected) + r'\s*</key>')
      .hasMatch(services.group(1)!);
}

bool _defaultFileExists(String path) {
  try {
    return File(path).existsSync();
  } catch (_) {
    return false;
  }
}

String? _defaultReadFile(String path) {
  try {
    return File(path).readAsStringSync();
  } catch (_) {
    return null;
  }
}

/// Inspects the macOS launchd plist state when `mainIsInstalledDaemon(false)`
/// reports false, distinguishing fresh installs from legacy RustDesk plists
/// and broken/trashed targets that cause macOS TCC ScreenCapture failures.
KapiMacDaemonState inspectKapiMacDaemonState({
  required bool daemonInstalled,
  String? currentAppBundlePath,
  bool Function(String path) fileExists = _defaultFileExists,
  String? Function(String path) readFile = _defaultReadFile,
}) {
  if (daemonInstalled) return KapiMacDaemonState.healthy;

  final plists = [kMacLaunchAgentPlistPath, kMacLaunchDaemonPlistPath];
  var sawExistingPlist = false;
  var sawLegacy = false;
  final normalizedBundle =
      (currentAppBundlePath ?? '').trim().replaceFirst(RegExp(r'/+$'), '');
  final binDir = '$normalizedBundle/Contents/MacOS';
  final hasDaemonBin =
      normalizedBundle.isNotEmpty && fileExists('$binDir/kapidesk-daemon');
  final isNativeServerBundle =
      hasDaemonBin && fileExists('$binDir/kapidesk-server');
  final isPhase2AgentBundle = !isNativeServerBundle &&
      hasDaemonBin &&
      fileExists('$binDir/kapidesk-agent');

  for (final plistPath in plists) {
    if (!fileExists(plistPath)) continue;
    sawExistingPlist = true;
    final body = readFile(plistPath);
    if (body == null || body.trim().isEmpty) {
      sawLegacy = true;
      continue;
    }
    final exePath = extractMacPlistExecutable(body);
    if (exePath == null) {
      sawLegacy = true;
      continue;
    }
    if (exePath.contains('/.Trash/')) {
      return KapiMacDaemonState.brokenOrTrashedTarget;
    }
    // A native server upgrade can remove old binaries before launchd migrates.
    final isDaemonPlist = plistPath == kMacLaunchDaemonPlistPath;
    if (isNativeServerBundle &&
        (isDaemonPlist
            ? exePath == '$binDir/service'
            : exePath == '$binDir/kapidesk-agent' ||
                exePath == '$binDir/RustDesk')) {
      sawLegacy = true;
      continue;
    }
    if (!fileExists(exePath)) {
      return KapiMacDaemonState.brokenOrTrashedTarget;
    }
    if (normalizedBundle.isEmpty || !exePath.startsWith('$normalizedBundle/')) {
      sawLegacy = true;
      continue;
    }
    if (isNativeServerBundle || isPhase2AgentBundle) {
      final expectedPath = isDaemonPlist
          ? '$binDir/kapidesk-daemon'
          : isNativeServerBundle
              ? '$binDir/kapidesk-server'
              : '$binDir/kapidesk-agent';
      final expectedMach =
          isDaemonPlist ? kMacDaemonMachService : kMacAgentMachService;
      if (exePath != expectedPath || !_hasMachService(body, expectedMach)) {
        sawLegacy = true;
      }
    }
  }

  if (!sawExistingPlist) return KapiMacDaemonState.notInstalled;
  return sawLegacy
      ? KapiMacDaemonState.legacyTarget
      : KapiMacDaemonState.notInstalled;
}

/// Default macOS user-space `launchctl kickstart -k` for the `--server`
/// LaunchAgent so newly granted TCC Screen Recording permissions take effect
/// immediately without administrator privileges or rebooting.
Future<bool> defaultKickstartMacServerAgent() async {
  if (!Platform.isMacOS) return false;
  try {
    final idRes = await Process.run('/usr/bin/id', const ['-u']);
    if (idRes.exitCode != 0) return false;
    final uid = idRes.stdout.toString().trim();
    if (uid.isEmpty || uid == '0' || !RegExp(r'^\d+$').hasMatch(uid)) {
      return false;
    }
    final target = 'gui/$uid/$kMacLaunchAgentLabel';
    final res = await Process.run(
      '/bin/launchctl',
      ['kickstart', '-k', target],
    );
    if (res.exitCode != 0) {
      debugPrint(
        'launchctl kickstart -k $target failed (${res.exitCode}): ${res.stderr}',
      );
      return false;
    }
    debugPrint('launchctl kickstart -k $target succeeded after TCC grant');
    return true;
  } catch (e) {
    debugPrint('defaultKickstartMacServerAgent error: $e');
    return false;
  }
}

/// Coordinates a bounded, single-flight user-space restart of the macOS
/// `--server` LaunchAgent after Screen Recording permission is granted
/// (including across macOS "Quit & Reopen").
class KapiMacServerKickstartController {
  final String Function() _readFlag;
  final Future<void> Function(String value) _writeFlag;
  final Future<bool> Function() _runKickstart;
  bool _inFlight = false;
  bool? _pendingCache;

  KapiMacServerKickstartController({
    String Function()? readFlag,
    Future<void> Function(String value)? writeFlag,
    Future<bool> Function()? runKickstart,
  })  : _readFlag = readFlag ?? _defaultReadFlag,
        _writeFlag = writeFlag ?? _defaultWriteFlag,
        _runKickstart = runKickstart ?? defaultKickstartMacServerAgent;

  static String _defaultReadFlag() {
    try {
      return bind
          .getLocalFlutterOption(k: kLocalOptionPendingMacServerKickstart)
          .trim();
    } catch (_) {
      return '';
    }
  }

  static Future<void> _defaultWriteFlag(String value) async {
    try {
      await bind.setLocalFlutterOption(
        k: kLocalOptionPendingMacServerKickstart,
        v: value,
      );
    } catch (e) {
      debugPrint('write pending mac server kickstart flag ignored: $e');
    }
  }

  bool _isPending() => _pendingCache ??= (_readFlag() == 'Y');

  Future<void> markPermissionMissingOrRequested() async {
    if (_isPending()) return;
    _pendingCache = true;
    await _writeFlag('Y');
  }

  /// Clears a pending kickstart flag when the daemon itself was just
  /// reinstalled/switched (whose `bootout + bootstrap` already spawns a fresh
  /// `--server` process and must not be raced with a concurrent `kickstart`).
  Future<void> clearPendingFlag() async {
    if (!_isPending()) return;
    _pendingCache = false;
    await _writeFlag('');
  }

  Future<bool> maybeKickstartAfterGrant({
    required bool isMacOs,
    required bool daemonInstalled,
    required bool screenRecordingGranted,
    required int activeVideoConnCount,
    bool connectStatusReady = true,
  }) async {
    if (!isMacOs) return false;
    if (!screenRecordingGranted) {
      await markPermissionMissingOrRequested();
      return false;
    }
    if (!connectStatusReady ||
        !daemonInstalled ||
        activeVideoConnCount > 0 ||
        _inFlight) {
      return false;
    }
    if (!_isPending()) return false;
    _inFlight = true;
    _pendingCache = false;
    try {
      await _writeFlag('');
      return await _runKickstart();
    } finally {
      _inFlight = false;
    }
  }
}
