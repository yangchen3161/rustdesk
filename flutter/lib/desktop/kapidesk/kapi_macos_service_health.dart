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

String _stripXmlComments(String xml) =>
    xml.replaceAll(RegExp(r'<!--.*?-->', dotAll: true), '');

String _decodeXmlEntities(String raw) {
  const named = {'amp': '&', 'lt': '<', 'gt': '>', 'quot': '"', 'apos': "'"};
  return raw.replaceAllMapped(
    RegExp(r'&(amp|lt|gt|quot|apos|#(\d+)|#x([0-9a-fA-F]+));'),
    (match) {
      final text = named[match[1]];
      if (text != null) return text;
      final code = int.tryParse(match[2] ?? match[3]!,
          radix: match[2] == null ? 16 : 10);
      return code != null && code >= 0 && code <= 0x10ffff
          ? String.fromCharCode(code)
          : match[0]!;
    },
  );
}

/// Visits direct keys in the root dictionary or the dictionary at [valueStart].
/// Only a closed dictionary has usable entries.
bool _visitPlistDict(
  String xml,
  void Function(String key, int offset) visit, {
  int? valueStart,
}) {
  final dict = valueStart == null
      ? RegExp(r'<dict\b[^>]*>').firstMatch(xml)
      : RegExp(r'\s*<dict\b(?![^>]*/>)[^>]*>').matchAsPrefix(xml, valueStart);
  if (dict == null) return false;
  if (dict[0]!.endsWith('/>')) return true;

  final tokens =
      RegExp(r'<dict\b[^>]*>|</dict\s*>|<key\b[^>]*>([^<]*)</key\s*>');
  var depth = 1;
  for (final token in tokens.allMatches(xml, dict.end)) {
    final key = token[1];
    if (key != null) {
      if (depth == 1) visit(_decodeXmlEntities(key).trim(), token.end);
    } else if (token[0]!.startsWith('</')) {
      if (--depth == 0) return true;
    } else if (!token[0]!.endsWith('/>')) {
      depth++;
    }
  }
  return false;
}

/// Returns launchd's absolute `Program` path, using `ProgramArguments[0]`
/// only when the `Program` key is absent.
@visibleForTesting
String? extractMacPlistExecutable(String plistXml) {
  final xml = _stripXmlComments(plistXml);
  int? program;
  int? arguments;
  final closed = _visitPlistDict(xml, (key, offset) {
    if (key == 'Program') program = offset;
    if (key == 'ProgramArguments') arguments = offset;
  });
  final start = program ?? arguments;
  if (!closed || start == null) return null;

  const stringValue = r'\s*<string\b[^>]*>([^<]*)</string\s*>';
  final pattern = program != null
      ? stringValue
      : r'\s*<array\b(?![^>]*/>)[^>]*>' + stringValue;
  final value = RegExp(pattern).matchAsPrefix(xml, start);
  if (value == null) return null;
  final path = _decodeXmlEntities(value[1]!).trim();
  return path.startsWith('/') ? path : null;
}

bool _hasMachService(String body, String expected) {
  final xml = _stripXmlComments(body);
  int? services;
  final closed = _visitPlistDict(xml, (key, offset) {
    if (key == 'MachServices') services = offset;
  });
  if (!closed || services == null) return false;

  final enabledValue = RegExp(r'\s*(?:<true\b[^>]*/>|<dict\b[^>]*>)');
  var enabled = false;
  final servicesClosed = _visitPlistDict(xml, (key, offset) {
    if (key == expected) {
      enabled = enabledValue.matchAsPrefix(xml, offset) != null;
    }
  }, valueStart: services);
  return servicesClosed && enabled;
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
