import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

/// Canonical Homepage origin hosting KapiDesk stable manifest and DMG releases.
const String kKapiUpdateOrigin = 'https://123.kapi.work';

/// Public stable channel manifest URL (zero secrets; served with no-store).
const String kKapiStableManifestUrl =
    '$kKapiUpdateOrigin/downloads/kapidesk/channels/stable/manifest.json';

/// Human-facing fallback download card on company Homepage.
const String kKapiDownloadPageUrl = '$kKapiUpdateOrigin/#feature-kapidesk';

/// Hardcoded macOS signing identity pins — independent of manifest claims.
const String kKapiExpectedMacBundleId = 'work.kapi.kapidesk';
const String kKapiExpectedMacTeamId = 'Q269N74457';

/// Apple designated requirement string cryptographically pinning Developer ID
/// Application certificate chain + bundle ID + Team ID (independent of `spctl`).
/// Must begin with `=` so `codesign -R` parses it as an inline requirement
/// rather than a file path.
const String kKapiMacCodesignRequirement =
    '=anchor apple generic and identifier "$kKapiExpectedMacBundleId" '
    'and certificate 1[field.1.2.840.113635.100.6.2.6] '
    'and certificate leaf[field.1.2.840.113635.100.6.1.13] '
    'and certificate leaf[subject.OU] = "$kKapiExpectedMacTeamId"';

/// Maximum DMG download size accepted by the in-app macOS updater (256 MiB).
const int kKapiMaxDmgBytes = 256 * 1024 * 1024;

/// Maximum manifest JSON response size (256 KiB).
const int kKapiMaxManifestBytes = 256 * 1024;

/// Maximum plain-text length retained for optional release notes.
const int kKapiMaxReleaseNotesChars = 600;

const String _kSystemLaunchDaemonPlist =
    '/Library/LaunchDaemons/com.carriez.RustDesk_service.plist';

const Set<String> _kAllowedDownloadHostsMac = <String>{
  '123.kapi.work',
  'iad-devops-public.oss-cn-shanghai.aliyuncs.com',
};

const Set<String> _kAllowedMobileHostsAndroid = <String>{
  'pkgm.kapi.work',
  '123.kapi.work',
};

const Set<String> _kAllowedMobileHostsIos = <String>{
  'testflight.apple.com',
  'pkgm.kapi.work',
  '123.kapi.work',
};

final RegExp _kVersionRegex = RegExp(
  r'^[vV]?([0-9]+)\.([0-9]+)\.([0-9]+)(?:-[kK][aA][pP][iI]\.([0-9]+))?(?:\+([0-9]+))?$',
);

final RegExp _kSha256Regex = RegExp(r'^[0-9a-fA-F]{64}$');

final RegExp _kSafeDmgFilenameRegex = RegExp(r'^[0-9A-Za-z._-]+\.dmg$');

final RegExp _kMacDmgRelPathRegex =
    RegExp(r'^/downloads/kapidesk/[0-9A-Za-z._/-]+\.dmg$');

final RegExp _kXmlPlistHasKapiReleaseVersionKeyRegex = RegExp(
  r'<key>\s*KapiReleaseVersion\s*</key>',
);

final RegExp _kXmlPlistKapiReleaseVersionRegex = RegExp(
  r'<key>\s*KapiReleaseVersion\s*</key>\s*<string>\s*([^<]+?)\s*</string>',
  dotAll: true,
);

final RegExp _kXmlPlistShortVersionRegex = RegExp(
  r'<key>\s*CFBundleShortVersionString\s*</key>\s*<string>\s*([^<]+?)\s*</string>',
  dotAll: true,
);

/// Supported client platforms for KapiDesk update checks.
enum KapiUpdatePlatform {
  macos,
  android,
  ios,
  other,
}

/// Effective policy decision for a given `(currentVersion, remoteEntry)`.
enum KapiUpdateAction {
  upToDate,
  optionalUpdate,
  forceUpdate,
}

/// Lifecycle stage of an in-app update install flow.
enum KapiUpdateInstallPhase {
  idle,
  downloading,
  verifying,
  installing,
  restarting,
  openedExternal,
  error,
}

/// Parsed KapiDesk release version supporting upstream `major.minor.patch`,
/// Kapi overlay revision `-kapi.N`, and mobile build suffix `+B`.
///
/// Ordering rule (intentionally post-upstream for `-kapi.N`):
/// `1.5.3 < 1.5.3-kapi.7 < 1.5.3-kapi.8 < 1.5.3-kapi.10 < 1.5.4`
/// `1.5.3 < 1.5.3+225 < 1.5.3+226 < 1.5.4`
@immutable
class KapiReleaseVersion implements Comparable<KapiReleaseVersion> {
  final int major;
  final int minor;
  final int patch;
  final int kapiRevision;
  final int buildNumber;
  final String raw;

  const KapiReleaseVersion({
    required this.major,
    required this.minor,
    required this.patch,
    this.kapiRevision = 0,
    this.buildNumber = 0,
    required this.raw,
  });

  /// Parses [input] strictly. Returns `null` on malformed version strings.
  static KapiReleaseVersion? tryParse(String? input) {
    if (input == null) return null;
    final trimmed = input.trim();
    if (trimmed.isEmpty) return null;
    final match = _kVersionRegex.firstMatch(trimmed);
    if (match == null) return null;

    final major = int.tryParse(match.group(1)!);
    final minor = int.tryParse(match.group(2)!);
    final patch = int.tryParse(match.group(3)!);
    final kapiRev = match.group(4) != null ? int.tryParse(match.group(4)!) : 0;
    final buildNum = match.group(5) != null ? int.tryParse(match.group(5)!) : 0;

    if (major == null ||
        minor == null ||
        patch == null ||
        kapiRev == null ||
        buildNum == null) {
      return null;
    }

    final canonical =
        (trimmed.startsWith('v') || trimmed.startsWith('V')
                ? trimmed.substring(1)
                : trimmed)
            .replaceFirst(RegExp(r'-[kK][aA][pP][iI]\.'), '-kapi.');
    return KapiReleaseVersion(
      major: major,
      minor: minor,
      patch: patch,
      kapiRevision: kapiRev,
      buildNumber: buildNum,
      raw: canonical,
    );
  }

  @override
  int compareTo(KapiReleaseVersion other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    if (patch != other.patch) return patch.compareTo(other.patch);
    if (kapiRevision != other.kapiRevision) {
      return kapiRevision.compareTo(other.kapiRevision);
    }
    return buildNumber.compareTo(other.buildNumber);
  }

  bool operator <(KapiReleaseVersion other) => compareTo(other) < 0;
  bool operator <=(KapiReleaseVersion other) => compareTo(other) <= 0;
  bool operator >(KapiReleaseVersion other) => compareTo(other) > 0;
  bool operator >=(KapiReleaseVersion other) => compareTo(other) >= 0;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is KapiReleaseVersion &&
          major == other.major &&
          minor == other.minor &&
          patch == other.patch &&
          kapiRevision == other.kapiRevision &&
          buildNumber == other.buildNumber;

  @override
  int get hashCode =>
      Object.hash(major, minor, patch, kapiRevision, buildNumber);

  @override
  String toString() => raw;
}

/// Validated release metadata for the current platform extracted from
/// `channels/stable/manifest.json`.
@immutable
class KapiUpdateManifestEntry {
  final KapiUpdatePlatform platform;
  final String version;
  final String? minVersion;
  final String? releaseNotes;
  final Uri downloadUri;
  final String? sha256;
  final int? expectedBytes;
  final String? filename;
  final String? expectedBundleId;
  final String? expectedTeamId;

  const KapiUpdateManifestEntry({
    required this.platform,
    required this.version,
    this.minVersion,
    this.releaseNotes,
    required this.downloadUri,
    this.sha256,
    this.expectedBytes,
    this.filename,
    this.expectedBundleId,
    this.expectedTeamId,
  });
}

/// Result of comparing local version against a validated remote manifest entry.
@immutable
class KapiUpdateEvaluation {
  final KapiUpdateAction action;
  final String currentVersion;
  final KapiUpdateManifestEntry? remote;

  const KapiUpdateEvaluation({
    required this.action,
    required this.currentVersion,
    this.remote,
  });

  bool get hasUpdate => action != KapiUpdateAction.upToDate && remote != null;
  bool get isForceUpdate =>
      action == KapiUpdateAction.forceUpdate && remote != null;
}

/// Snapshot of an in-progress or completed update installation attempt.
@immutable
class KapiUpdateInstallProgress {
  final KapiUpdateInstallPhase phase;
  final double? fraction;
  final String? message;

  const KapiUpdateInstallProgress({
    required this.phase,
    this.fraction,
    this.message,
  });

  static const idle =
      KapiUpdateInstallProgress(phase: KapiUpdateInstallPhase.idle);
}

bool _isAllowedHttpsUri(Uri uri, Set<String> allowedHosts) {
  if (uri.scheme.toLowerCase() != 'https') return false;
  if (uri.userInfo.isNotEmpty) return false;
  if (uri.hasPort && uri.port != 443) return false;
  return allowedHosts.contains(uri.host.toLowerCase());
}

/// Validates a relative macOS DMG path from `manifest.json` and converts it to
/// a canonical HTTPS URI pinned to `123.kapi.work`.
Uri? validateKapiMacDmgRelativePath(String? rawPath) {
  if (rawPath == null) return null;
  final trimmed = rawPath.trim();
  if (!_kMacDmgRelPathRegex.hasMatch(trimmed)) return null;
  if (trimmed.contains('..') || trimmed.contains('//')) return null;
  final segments = trimmed.split('/');
  if (segments.any((s) => s == '.' || s == '..')) return null;
  return Uri.https('123.kapi.work', trimmed);
}

/// Validates a mobile update destination URL against strict platform allowlists.
Uri? validateKapiMobileDownloadUrl(
  String? rawUrl, {
  required KapiUpdatePlatform platform,
}) {
  if (rawUrl == null) return null;
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty || trimmed.length > 2048) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.userInfo.isNotEmpty) return null;

  if (platform == KapiUpdatePlatform.android) {
    return _isAllowedHttpsUri(uri, _kAllowedMobileHostsAndroid) ? uri : null;
  }

  if (platform == KapiUpdatePlatform.ios) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'itms-beta') {
      if (uri.hasPort) return null;
      final host = uri.host.toLowerCase();
      if (host.isEmpty || host == 'testflight.apple.com') {
        return uri;
      }
      return null;
    }
    return _isAllowedHttpsUri(uri, _kAllowedMobileHostsIos) ? uri : null;
  }

  return null;
}

String _sanitizeDmgFilename(String? rawFilename, String fallbackVersion) {
  if (rawFilename != null) {
    final trimmed = rawFilename.trim();
    if (_kSafeDmgFilenameRegex.hasMatch(trimmed) &&
        !trimmed.contains('..') &&
        !trimmed.contains('/') &&
        !trimmed.contains('\\')) {
      return trimmed;
    }
  }
  final parsedVer = KapiReleaseVersion.tryParse(fallbackVersion)?.raw ?? 'latest';
  return 'kapidesk-$parsedVer-aarch64.dmg';
}

String? _sanitizeReleaseNotes(dynamic raw) {
  if (raw is! String) return null;
  final normalized = raw.replaceAll('\r\n', '\n').trim();
  if (normalized.isEmpty) return null;
  if (normalized.length <= kKapiMaxReleaseNotesChars) return normalized;
  return '${normalized.substring(0, kKapiMaxReleaseNotesChars - 1)}…';
}

/// Returns `true` when [json] legitimately omits mobile update metadata for
/// [platform] (e.g. a macOS-only manifest), as opposed to having a present yet
/// malformed/rejected mobile entry.
bool isKapiMobileSectionIntentionallyAbsent(
  Map<String, dynamic> json,
  KapiUpdatePlatform platform,
) {
  if (platform != KapiUpdatePlatform.android &&
      platform != KapiUpdatePlatform.ios) {
    return false;
  }
  final mobile = json['mobile'];
  if (mobile == null) return true;
  if (mobile is! Map) return false;
  final key = platform == KapiUpdatePlatform.android ? 'android' : 'ios';
  return mobile[key] == null;
}

/// Parses and validates [json] for [platform]. Returns `null` (fail-closed)
/// whenever required fields are missing or fail security validation.
KapiUpdateManifestEntry? parseKapiUpdateManifest(
  Map<String, dynamic> json, {
  required KapiUpdatePlatform platform,
}) {
  if (platform == KapiUpdatePlatform.macos) {
    final rawVersion = json['version'];
    if (rawVersion is! String) return null;
    final parsedVersion = KapiReleaseVersion.tryParse(rawVersion);
    if (parsedVersion == null) return null;

    final dmg = json['dmg'];
    if (dmg is! Map) return null;

    final rawUrl = dmg['url'];
    if (rawUrl is! String) return null;
    final downloadUri = validateKapiMacDmgRelativePath(rawUrl);
    if (downloadUri == null) return null;

    final rawSha = dmg['sha256'];
    if (rawSha is! String || !_kSha256Regex.hasMatch(rawSha.trim())) {
      return null;
    }
    final normalizedSha = rawSha.trim().toLowerCase();

    int? expectedBytes;
    final rawSize = dmg['size'];
    if (rawSize != null) {
      if (rawSize is! int || rawSize <= 0 || rawSize > kKapiMaxDmgBytes) {
        return null;
      }
      expectedBytes = rawSize;
    }

    final signing = dmg['signing'];
    if (signing is Map) {
      final bundleId = signing['bundleIdentifier'];
      if (bundleId is String &&
          bundleId.trim().isNotEmpty &&
          bundleId.trim() != kKapiExpectedMacBundleId) {
        return null;
      }
      final teamId = signing['teamIdentifier'];
      if (teamId is String &&
          teamId.trim().isNotEmpty &&
          teamId.trim() != kKapiExpectedMacTeamId) {
        return null;
      }
    }

    final rawMinVersion = json['minVersion'];
    String? normalizedMin;
    if (rawMinVersion != null) {
      if (rawMinVersion is! String) return null;
      final trimmedMin = rawMinVersion.trim();
      if (trimmedMin.isNotEmpty) {
        final parsedMin = KapiReleaseVersion.tryParse(trimmedMin);
        if (parsedMin == null) return null;
        normalizedMin = parsedMin.raw;
      }
    }

    return KapiUpdateManifestEntry(
      platform: platform,
      version: parsedVersion.raw,
      minVersion: normalizedMin,
      releaseNotes: _sanitizeReleaseNotes(json['releaseNotes']),
      downloadUri: downloadUri,
      sha256: normalizedSha,
      expectedBytes: expectedBytes,
      filename: _sanitizeDmgFilename(
        dmg['filename'] is String ? dmg['filename'] as String : null,
        parsedVersion.raw,
      ),
      expectedBundleId: kKapiExpectedMacBundleId,
      expectedTeamId: kKapiExpectedMacTeamId,
    );
  }

  if (platform == KapiUpdatePlatform.android ||
      platform == KapiUpdatePlatform.ios) {
    final mobile = json['mobile'];
    if (mobile is! Map) return null;
    final key = platform == KapiUpdatePlatform.android ? 'android' : 'ios';
    final section = mobile[key];
    if (section is! Map) return null;

    final rawVersion = section['version'] ?? section['latestVersion'];
    if (rawVersion is! String) return null;
    final parsedVersion = KapiReleaseVersion.tryParse(rawVersion);
    if (parsedVersion == null) return null;

    final rawDownloadUrl = section['downloadUrl'] ?? section['url'];
    if (rawDownloadUrl is! String) return null;
    final downloadUri = validateKapiMobileDownloadUrl(
      rawDownloadUrl,
      platform: platform,
    );
    if (downloadUri == null) return null;

    final rawMinVersion = section['minVersion'];
    String? normalizedMin;
    if (rawMinVersion != null) {
      if (rawMinVersion is! String) return null;
      final trimmedMin = rawMinVersion.trim();
      if (trimmedMin.isNotEmpty) {
        final parsedMin = KapiReleaseVersion.tryParse(trimmedMin);
        if (parsedMin == null) return null;
        normalizedMin = parsedMin.raw;
      }
    }

    return KapiUpdateManifestEntry(
      platform: platform,
      version: parsedVersion.raw,
      minVersion: normalizedMin,
      releaseNotes: _sanitizeReleaseNotes(section['releaseNotes']),
      downloadUri: downloadUri,
    );
  }

  return null;
}

/// Compares two [KapiReleaseVersion] values for [platform].
///
/// On Android, KapiDesk release builds use `--target-platform android-arm64
/// --split-per-abi`, where Flutter's Gradle plugin offsets `versionCode` by
/// `+2000` (e.g. logical build `233` becomes `versionCode 2233`). When both
/// versions share the same bucket (e.g. `2230` vs `2233`, or `230` vs `233`),
/// raw ordering applies. When one side uses the arm64 split bucket (`2001..2999`)
/// and the other uses the logical build bucket (`1..999`) for the same
/// `major.minor.patch` and `kapiRevision`, compare by logical build
/// (`buildNumber % 1000`) so universal/debug APKs never loop on their own build
/// and split APKs still detect updates if a manifest specifies a logical build.
int compareKapiVersionsForPlatform(
  KapiReleaseVersion a,
  KapiReleaseVersion b, {
  required KapiUpdatePlatform platform,
}) {
  if (platform == KapiUpdatePlatform.android &&
      a.major == b.major &&
      a.minor == b.minor &&
      a.patch == b.patch &&
      a.kapiRevision == b.kapiRevision) {
    final bucketA = a.buildNumber ~/ 1000;
    final bucketB = b.buildNumber ~/ 1000;
    final remA = a.buildNumber % 1000;
    final remB = b.buildNumber % 1000;
    final crossArm64Split = bucketA != bucketB &&
        (bucketA == 0 || bucketA == 2) &&
        (bucketB == 0 || bucketB == 2) &&
        remA > 0 &&
        remB > 0;
    if (crossArm64Split) {
      return remA.compareTo(remB);
    }
  }
  return a.compareTo(b);
}

/// Evaluates whether [currentVersion] is up-to-date, eligible for an optional
/// update, or blocked by a `minVersion` force-update gate.
///
/// Safety invariant: never returns [KapiUpdateAction.forceUpdate] if
/// `remote.version < remote.minVersion` (prevents an infinite force-update
/// loop caused by a misconfigured manifest whose deliverable artifact would not
/// itself satisfy `minVersion`).
KapiUpdateEvaluation evaluateKapiUpdatePolicy({
  required String currentVersion,
  required KapiUpdateManifestEntry? remote,
}) {
  final current = KapiReleaseVersion.tryParse(currentVersion);
  if (current == null || remote == null) {
    return KapiUpdateEvaluation(
      action: KapiUpdateAction.upToDate,
      currentVersion: currentVersion.trim(),
      remote: null,
    );
  }

  final latest = KapiReleaseVersion.tryParse(remote.version);
  if (latest == null) {
    return KapiUpdateEvaluation(
      action: KapiUpdateAction.upToDate,
      currentVersion: current.raw,
      remote: null,
    );
  }

  final platform = remote.platform;
  final minVer = KapiReleaseVersion.tryParse(remote.minVersion);
  if (minVer != null &&
      compareKapiVersionsForPlatform(current, minVer, platform: platform) < 0 &&
      compareKapiVersionsForPlatform(latest, minVer, platform: platform) >= 0) {
    return KapiUpdateEvaluation(
      action: KapiUpdateAction.forceUpdate,
      currentVersion: current.raw,
      remote: remote,
    );
  }

  if (compareKapiVersionsForPlatform(current, latest, platform: platform) < 0) {
    return KapiUpdateEvaluation(
      action: KapiUpdateAction.optionalUpdate,
      currentVersion: current.raw,
      remote: remote,
    );
  }

  return KapiUpdateEvaluation(
    action: KapiUpdateAction.upToDate,
    currentVersion: current.raw,
    remote: null,
  );
}

/// Extracts `KapiReleaseVersion` (preferred) or `CFBundleShortVersionString`
/// from XML `Info.plist` content.
///
/// Fails closed (returns `null`) if `<key>KapiReleaseVersion</key>` is present
/// yet unparseable, rather than silently falling back to `CFBundleShortVersionString`.
String? parseKapiVersionFromInfoPlistXml(String plistXml) {
  if (_kXmlPlistHasKapiReleaseVersionKeyRegex.hasMatch(plistXml)) {
    final kapiMatch = _kXmlPlistKapiReleaseVersionRegex.firstMatch(plistXml);
    final candidate = kapiMatch?.group(1)?.trim() ?? '';
    return KapiReleaseVersion.tryParse(candidate)?.raw;
  }
  final shortMatch = _kXmlPlistShortVersionRegex.firstMatch(plistXml);
  if (shortMatch != null) {
    final candidate = shortMatch.group(1)?.trim() ?? '';
    return KapiReleaseVersion.tryParse(candidate)?.raw;
  }
  return null;
}

/// Reads `KapiReleaseVersion` (preferred) or `CFBundleShortVersionString` from
/// a macOS `.app` bundle's `Contents/Info.plist`.
Future<String?> readKapiVersionFromMacAppBundle(
  String appBundlePath, {
  Future<ProcessResult> Function(String executable, List<String> arguments)?
      runProcess,
}) async {
  final infoPlistPath = p.join(appBundlePath, 'Contents', 'Info.plist');
  final file = File(infoPlistPath);
  if (!file.existsSync()) return null;

  try {
    final text = await file.readAsString();
    if (_kXmlPlistHasKapiReleaseVersionKeyRegex.hasMatch(text)) {
      return parseKapiVersionFromInfoPlistXml(text);
    }
    final parsed = parseKapiVersionFromInfoPlistXml(text);
    if (parsed != null) return parsed;
  } catch (_) {
    // Possibly binary plist; fall through to plutil.
  }

  final runner = runProcess ?? Process.run;
  try {
    final kapiRes = await runner(
      '/usr/bin/plutil',
      ['-extract', 'KapiReleaseVersion', 'raw', '-o', '-', infoPlistPath],
    );
    if (kapiRes.exitCode == 0) {
      final raw = kapiRes.stdout.toString().trim();
      return KapiReleaseVersion.tryParse(raw)?.raw;
    }
  } catch (_) {
    // Fall through to CFBundleShortVersionString if KapiReleaseVersion absent.
  }

  try {
    final shortRes = await runner(
      '/usr/bin/plutil',
      [
        '-extract',
        'CFBundleShortVersionString',
        'raw',
        '-o',
        '-',
        infoPlistPath,
      ],
    );
    if (shortRes.exitCode == 0) {
      final raw = shortRes.stdout.toString().trim();
      return KapiReleaseVersion.tryParse(raw)?.raw;
    }
  } catch (_) {}
  return null;
}

/// Resolves the running KapiDesk version string for the current platform.
Future<String> resolveCurrentKapiVersion({
  KapiUpdatePlatform? platformOverride,
  String? resolvedExecutableOverride,
  Future<PackageInfo> Function()? packageInfoLoader,
}) async {
  final platform = platformOverride ?? detectKapiUpdatePlatform();
  if (platform == KapiUpdatePlatform.macos) {
    final exe = resolvedExecutableOverride ?? Platform.resolvedExecutable;
    final bundlePath = resolveKapiAppBundlePath(exe);
    if (bundlePath != null) {
      final plistVer = await readKapiVersionFromMacAppBundle(bundlePath);
      if (plistVer != null && plistVer.isNotEmpty) {
        return plistVer;
      }
    }
  }

  try {
    final info = await (packageInfoLoader ?? PackageInfo.fromPlatform)();
    final base = info.version.trim();
    final build = info.buildNumber.trim();
    if (platform == KapiUpdatePlatform.android ||
        platform == KapiUpdatePlatform.ios) {
      if (build.isNotEmpty && RegExp(r'^[0-9]+$').hasMatch(build)) {
        final combined = '$base+$build';
        if (KapiReleaseVersion.tryParse(combined) != null) {
          return combined;
        }
      }
    }
    return base;
  } catch (_) {
    return '';
  }
}

KapiUpdatePlatform detectKapiUpdatePlatform() {
  if (kIsWeb) return KapiUpdatePlatform.other;
  if (Platform.isMacOS) return KapiUpdatePlatform.macos;
  if (Platform.isAndroid) return KapiUpdatePlatform.android;
  if (Platform.isIOS) return KapiUpdatePlatform.ios;
  return KapiUpdatePlatform.other;
}

/// Returns `true` when [bundlePath] is a direct `.app` child of `/Applications`
/// or `~/Applications` and is not a symlink.
bool isSafeMacSelfReplaceTarget(
  String? bundlePath, {
  String? homeDir,
  bool Function(String path)? isSymlinkCheck,
}) {
  if (bundlePath == null || bundlePath.trim().isEmpty) return false;
  final clean = p.normalize(bundlePath.trim());
  if (!clean.endsWith('.app')) return false;
  final parent = p.dirname(clean);
  final allowedParents = <String>{'/Applications'};
  final home = homeDir?.trim() ?? '';
  if (home.isNotEmpty) {
    allowedParents.add(p.normalize(p.join(home, 'Applications')));
  }
  if (!allowedParents.contains(parent)) return false;
  final symlinkCheck = isSymlinkCheck ?? FileSystemEntity.isLinkSync;
  if (symlinkCheck(clean)) return false;
  return true;
}

/// Result of a macOS in-app update install attempt.
enum KapiMacInstallOutcome {
  restartingIntoUpdatedApp,
  openedVerifiedDmgForManualDrag,
  cancelled,
}

typedef KapiProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

typedef KapiDetachedProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments,
);

typedef KapiMacDmgDownloader = Future<void> Function({
  required Uri uri,
  required File destination,
  required int? expectedBytes,
  required void Function(double? fraction) onProgress,
  required void Function(VoidCallback cancelHook) onCancelHook,
});

/// Secure macOS DMG self-updater:
/// 1. Streams DMG from `https://123.kapi.work` with strict HTTPS host/port
///    allowlist, stream/idle/overall timeouts, and hard size cap.
/// 2. Verifies SHA-256 via `/usr/bin/shasum -a 256`.
/// 3. Mounts DMG read-only (`hdiutil attach -nobrowse -readonly`), rejects
///    symlinks, verifies cryptographic `codesign --verify --deep --strict -R`
///    (Apple generic anchor + `work.kapi.kapidesk` + `TeamIdentifier=Q269N74457`),
///    Gatekeeper (`spctl --assess -vv --type execute`), and strictly monotonic
///    `KapiReleaseVersion == entry.version > currentVersion`.
/// 4. Selects the safe replacement path:
///    - **Privileged atomic swap (`osascript`)** whenever the installed bundle
///      is root-owned or `/Library/LaunchDaemons/com.carriez.RustDesk_service.plist`
///      is present: copies DMG to a root-owned `0700` dir, re-verifies SHA-256
///      and `codesign -R` as root (zero user-to-root TOCTOU), installs with
///      `chown -R root:wheel` + `chmod -R go-w`, cleanly restarts both
///      `system/com.carriez.RustDesk_service` and `gui/$UID/com.carriez.RustDesk_server`
///      from `/Library/LaunchAgents`, and rolls back on failure.
///    - **Unprivileged atomic swap** only when the bundle is owned by the
///      current user AND no root LaunchDaemon is installed.
///    - **Manual DMG fallback** when running outside a writable Applications
///      directory: detaches hidden mount and opens the verified DMG in Finder.
class KapiMacSelfUpdater {
  /// Unprivileged swap script — only used when bundle is user-owned and no
  /// root `com.carriez.RustDesk_service` LaunchDaemon exists.
  static const String _kUserSwapScript = r'''
set -u
PID="$1"
TARGET="$2"
STAGING="$3"
BACKUP="$4"
UID_NUM="$(/usr/bin/id -u)"

if [ -z "$PID" ] || [ -z "$TARGET" ] || [ -z "$STAGING" ] || [ -z "$BACKUP" ]; then
  exit 1
fi

i=0
EXITED=0
while [ "$i" -lt 150 ]; do
  if ! /bin/kill -0 "$PID" 2>/dev/null; then
    EXITED=1
    break
  fi
  /bin/sleep 0.1
  i=$((i + 1))
done

if [ "$EXITED" -ne 1 ]; then
  /bin/rm -rf "$STAGING" || true
  exit 1
fi

if [ ! -d "$STAGING" ] || [ -L "$STAGING" ] || [ -L "$TARGET" ]; then
  /bin/rm -rf "$STAGING" || true
  exit 1
fi

PLIST=""
if [ -f "/Library/LaunchAgents/com.carriez.RustDesk_server.plist" ]; then
  PLIST="/Library/LaunchAgents/com.carriez.RustDesk_server.plist"
elif [ -n "${HOME:-}" ] && [ -f "${HOME}/Library/LaunchAgents/com.carriez.RustDesk_server.plist" ]; then
  PLIST="${HOME}/Library/LaunchAgents/com.carriez.RustDesk_server.plist"
fi

WAS_LOADED=0
if /bin/launchctl print "gui/${UID_NUM}/com.carriez.RustDesk_server" >/dev/null 2>&1; then
  WAS_LOADED=1
  /bin/launchctl bootout "gui/${UID_NUM}/com.carriez.RustDesk_server" >/dev/null 2>&1 || true
  j=0
  while [ "$j" -lt 10 ]; do
    if ! /bin/launchctl print "gui/${UID_NUM}/com.carriez.RustDesk_server" >/dev/null 2>&1; then
      break
    fi
    /bin/sleep 0.2
    j=$((j + 1))
  done
fi

stop_target_procs() {
  PREFIX="$TARGET/Contents/MacOS/"
  PIDS="$(/bin/ps -axo pid=,command= | /usr/bin/awk -v pfx="$PREFIX" -v self="$$" '{pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); if (pid != self && substr($0, 1, length(pfx)) == pfx) print pid}' || true)"
  if [ -n "$PIDS" ]; then
    /bin/kill -TERM $PIDS 2>/dev/null || true
    w=0
    REM="$PIDS"
    while [ "$w" -lt 20 ]; do
      REM="$(/bin/ps -axo pid=,command= | /usr/bin/awk -v pfx="$PREFIX" -v self="$$" '{pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); if (pid != self && substr($0, 1, length(pfx)) == pfx) print pid}' || true)"
      if [ -z "$REM" ]; then
        break
      fi
      /bin/sleep 0.1
      w=$((w + 1))
    done
    if [ -n "$REM" ]; then
      /bin/kill -KILL $REM 2>/dev/null || true
      /bin/sleep 0.2
    fi
  fi
}

stop_target_procs

restore_agent() {
  if [ -n "$PLIST" ]; then
    /bin/launchctl enable "gui/${UID_NUM}/com.carriez.RustDesk_server" >/dev/null 2>&1 || true
    if ! /bin/launchctl bootstrap "gui/${UID_NUM}" "$PLIST" >/dev/null 2>&1; then
      /bin/sleep 0.5
      /bin/launchctl bootstrap "gui/${UID_NUM}" "$PLIST" >/dev/null 2>&1 || /bin/launchctl load -w "$PLIST" >/dev/null 2>&1 || true
    fi
    /bin/launchctl kickstart -k "gui/${UID_NUM}/com.carriez.RustDesk_server" >/dev/null 2>&1 || true
  fi
}

launch_app() {
  if /bin/launchctl print "gui/${UID_NUM}/com.carriez.RustDesk_server" >/dev/null 2>&1; then
    k=0
    while [ "$k" -lt 80 ]; do
      INFO="$(/bin/launchctl print "gui/${UID_NUM}/com.carriez.RustDesk_server" 2>/dev/null || true)"
      AGENT_PID="$(printf '%s\n' "$INFO" | /usr/bin/awk '/^[[:space:]]*pid = / { print $3; exit }')"
      if printf '%s\n' "$INFO" | /usr/bin/grep -Eq '^[[:space:]]*state = running' \
         && [ -n "$AGENT_PID" ] \
         && ( /usr/bin/grep -Eq 'kapidesk-(server|agent)' "$PLIST" 2>/dev/null \
              || ( [ -S "/tmp/RustDesk-${UID_NUM}/ipc" ] \
                   && [ -f "/tmp/RustDesk-${UID_NUM}/ipc.pid" ] \
                   && [ ! -L "/tmp/RustDesk-${UID_NUM}/ipc.pid" ] \
                   && [ "$(/bin/cat "/tmp/RustDesk-${UID_NUM}/ipc.pid" 2>/dev/null)" = "$AGENT_PID" ] ) ); then
        break
      fi
      /bin/sleep 0.1
      k=$((k + 1))
    done
    /bin/sleep 0.5
  fi
  GUI_PID="$(/bin/ps -axo pid=,command= | /usr/bin/awk -v pfx="$TARGET/Contents/MacOS/" '{pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); if (substr($0, 1, length(pfx)) != pfx) next; rest = substr($0, length(pfx) + 1); if (rest == "service" || index(rest, "service ") == 1 || rest == "kapidesk-daemon" || index(rest, "kapidesk-daemon ") == 1 || rest == "kapidesk-server" || index(rest, "kapidesk-server ") == 1 || rest == "kapidesk-agent" || index(rest, "kapidesk-agent ") == 1 || rest == "kapidesk-tray" || index(rest, "kapidesk-tray ") == 1) next; if (rest ~ /(^|[[:space:]])--(server|media-worker|tray|cm|service|whiteboard|install|uninstall|silent-install|install-service|uninstall-service|update|remove|import-config|version|build-date|check-hwcodec-config|password|set-unlock-pin|get-id|set-id|config|option|assign|deploy)([[:space:]]|$)/) next; print pid; exit}' || true)"
  if [ -n "$GUI_PID" ]; then
    /usr/bin/open -a "$TARGET" >/dev/null 2>&1 || true
  else
    /usr/bin/open -n -a "$TARGET" >/dev/null 2>&1 || /usr/bin/open -a "$TARGET" >/dev/null 2>&1 || /usr/bin/open "$TARGET" >/dev/null 2>&1 || true
  fi
}

/bin/rm -rf "$BACKUP"
if [ -e "$TARGET" ]; then
  if ! /bin/mv "$TARGET" "$BACKUP"; then
    /bin/rm -rf "$STAGING" || true
    if [ "$WAS_LOADED" -eq 1 ]; then restore_agent; fi
    launch_app
    exit 1
  fi
fi

if ! /bin/mv "$STAGING" "$TARGET"; then
  if [ -e "$BACKUP" ] && [ ! -e "$TARGET" ]; then
    /bin/mv "$BACKUP" "$TARGET" || true
  fi
  /bin/rm -rf "$STAGING" || true
  if [ "$WAS_LOADED" -eq 1 ]; then restore_agent; fi
  launch_app
  exit 1
fi

/bin/rm -rf "$BACKUP" || true
if [ -n "$PLIST" ]; then
  restore_agent
fi

launch_app
''';

  /// Detached relaunch watchdog spawned (`setsid()`) right before a privileged
  /// `osascript` swap starts.
  ///
  /// Running in its own session as the logged-in user (outside the LaunchAgent
  /// process group) guarantees auto-relaunch works on both the happy path and
  /// the defensive survival path where `launchctl bootout` terminates an old
  /// GUI process mid-swap. If the user cancels or the swap fails, Dart removes
  /// `$PENDING_FILE` (`$WORKDIR`) and the watchdog exits cleanly within 0.2s.
  static const String _kRelaunchScript = r'''
set -u
PID="$1"
TARGET="$2"
EXPECTED_VER="${3:-}"
PENDING_FILE="${4:-}"
WORKDIR="${5:-}"
UID_NUM="$(/usr/bin/id -u)"

if [ -z "$PID" ] || [ -z "$TARGET" ]; then
  exit 1
fi

while /bin/kill -0 "$PID" 2>/dev/null; do
  if [ -n "$PENDING_FILE" ] && [ ! -f "$PENDING_FILE" ]; then
    exit 0
  fi
  /bin/sleep 0.2
done

if [ -n "$PENDING_FILE" ] && [ ! -f "$PENDING_FILE" ]; then
  exit 0
fi

read_bundle_ver() {
  /usr/bin/plutil -extract KapiReleaseVersion raw -o - "$TARGET/Contents/Info.plist" 2>/dev/null \
    || /usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$TARGET/Contents/Info.plist" 2>/dev/null \
    || true
}

if [ -n "$EXPECTED_VER" ]; then
  MATCHED=0
  v=0
  while [ "$v" -lt 150 ]; do
    if [ -n "$PENDING_FILE" ] && [ ! -f "$PENDING_FILE" ]; then
      exit 0
    fi
    if [ "$(read_bundle_ver)" = "$EXPECTED_VER" ]; then
      MATCHED=1
      break
    fi
    /bin/sleep 0.2
    v=$((v + 1))
  done
  if [ "$MATCHED" -ne 1 ]; then
    exit 0
  fi
fi

AGENT_PLIST=""
if [ -f "/Library/LaunchAgents/com.carriez.RustDesk_server.plist" ]; then
  AGENT_PLIST="/Library/LaunchAgents/com.carriez.RustDesk_server.plist"
elif [ -n "${HOME:-}" ] && [ -f "${HOME}/Library/LaunchAgents/com.carriez.RustDesk_server.plist" ]; then
  AGENT_PLIST="${HOME}/Library/LaunchAgents/com.carriez.RustDesk_server.plist"
fi

if [ -n "$AGENT_PLIST" ] || /bin/launchctl print "gui/${UID_NUM}/com.carriez.RustDesk_server" >/dev/null 2>&1; then
  k=0
  while [ "$k" -lt 100 ]; do
    INFO="$(/bin/launchctl print "gui/${UID_NUM}/com.carriez.RustDesk_server" 2>/dev/null || true)"
    AGENT_PID="$(printf '%s\n' "$INFO" | /usr/bin/awk '/^[[:space:]]*pid = / { print $3; exit }')"
    if printf '%s\n' "$INFO" | /usr/bin/grep -Eq '^[[:space:]]*state = running' \
       && [ -n "$AGENT_PID" ] \
       && ( ( [ -n "$AGENT_PLIST" ] && /usr/bin/grep -Eq 'kapidesk-(server|agent)' "$AGENT_PLIST" 2>/dev/null ) \
            || ( [ -S "/tmp/RustDesk-${UID_NUM}/ipc" ] \
                 && [ -f "/tmp/RustDesk-${UID_NUM}/ipc.pid" ] \
                 && [ ! -L "/tmp/RustDesk-${UID_NUM}/ipc.pid" ] \
                 && [ "$(/bin/cat "/tmp/RustDesk-${UID_NUM}/ipc.pid" 2>/dev/null)" = "$AGENT_PID" ] ) ); then
      break
    fi
    /bin/sleep 0.1
    k=$((k + 1))
  done
  /bin/sleep 0.5
else
  /bin/sleep 0.5
fi

# Re-verify target version after LaunchAgent settles in case root swap rolled back.
if [ -n "$EXPECTED_VER" ] && [ "$(read_bundle_ver)" != "$EXPECTED_VER" ]; then
  exit 0
fi

if [ -n "$WORKDIR" ] && [ -d "$WORKDIR" ] && [ ! -L "$WORKDIR" ]; then
  /bin/rm -rf "$WORKDIR" >/dev/null 2>&1 || true
fi

GUI_PID="$(/bin/ps -axo pid=,command= | /usr/bin/awk -v pfx="$TARGET/Contents/MacOS/" '{pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); if (substr($0, 1, length(pfx)) != pfx) next; rest = substr($0, length(pfx) + 1); if (rest == "service" || index(rest, "service ") == 1 || rest == "kapidesk-daemon" || index(rest, "kapidesk-daemon ") == 1 || rest == "kapidesk-server" || index(rest, "kapidesk-server ") == 1 || rest == "kapidesk-agent" || index(rest, "kapidesk-agent ") == 1 || rest == "kapidesk-tray" || index(rest, "kapidesk-tray ") == 1) next; if (rest ~ /(^|[[:space:]])--(server|media-worker|tray|cm|service|whiteboard|install|uninstall|silent-install|install-service|uninstall-service|update|remove|import-config|version|build-date|check-hwcodec-config|password|set-unlock-pin|get-id|set-id|config|option|assign|deploy)([[:space:]]|$)/) next; print pid; exit}' || true)"
if [ -n "$GUI_PID" ]; then
  /usr/bin/open -a "$TARGET" >/dev/null 2>&1 || true
else
  /usr/bin/open -n -a "$TARGET" >/dev/null 2>&1 || /usr/bin/open -a "$TARGET" >/dev/null 2>&1 || /usr/bin/open "$TARGET" >/dev/null 2>&1 || true
fi
''';

  /// Privileged AppleScript invoking a root-owned re-verified swap when the
  /// installed app is root-owned or backed by `com.carriez.RustDesk_service`.
  ///
  /// Both `$STAGING` and `$BACKUP` live strictly inside root-only `0700`
  /// `$VDIR` under sticky `/private/tmp` so non-root processes cannot race or
  /// tamper with either bundle prior to or during rollback.
  static const String _kPrivilegedSwapAppleScript = r'''
on run argv
  set dmgPath to item 1 of argv
  set expectedSha to item 2 of argv
  set targetApp to item 3 of argv
  set reqStr to item 4 of argv
  set expectedVer to item 5 of argv
  set uidStr to item 6 of argv

  set shCmd to "set -eu; " & ¬
    "DMG=" & quoted form of dmgPath & "; " & ¬
    "EXPECTED_SHA=" & quoted form of expectedSha & "; " & ¬
    "TARGET=" & quoted form of targetApp & "; " & ¬
    "REQ=" & quoted form of reqStr & "; " & ¬
    "EXPECTED_VER=" & quoted form of expectedVer & "; " & ¬
    "UID_NUM=" & quoted form of uidStr & "; " & ¬
    "AGENT_PLIST='/Library/LaunchAgents/com.carriez.RustDesk_server.plist'; " & ¬
    "TRAY_PLIST='/Library/LaunchAgents/work.kapi.kapidesk.tray.plist'; " & ¬
    "USER_AGENT_PLIST=''; " & ¬
    "USER_NAME=$(/usr/bin/id -un \"$UID_NUM\" 2>/dev/null || true); " & ¬
    "if [ -n \"$USER_NAME\" ]; then " & ¬
    "  USER_HOME=$(/usr/bin/dscl . -read \"/Users/$USER_NAME\" NFSHomeDirectory 2>/dev/null | /usr/bin/sed -n 's/^NFSHomeDirectory:[[:space:]]*//p' || true); " & ¬
    "  if [ -n \"$USER_HOME\" ] && [ \"$UID_NUM\" -ne 0 ] && [ -d \"$USER_HOME\" ] && [ ! -L \"$USER_HOME\" ] && [ -d \"$USER_HOME/Library\" ] && [ ! -L \"$USER_HOME/Library\" ] && [ -d \"$USER_HOME/Library/LaunchAgents\" ] && [ ! -L \"$USER_HOME/Library/LaunchAgents\" ] && [ -f \"$USER_HOME/Library/LaunchAgents/com.carriez.RustDesk_server.plist\" ] && [ ! -L \"$USER_HOME/Library/LaunchAgents/com.carriez.RustDesk_server.plist\" ]; then " & ¬
    "    USER_AGENT_PLIST=\"$USER_HOME/Library/LaunchAgents/com.carriez.RustDesk_server.plist\"; " & ¬
    "    if [ ! -f \"$AGENT_PLIST\" ]; then AGENT_PLIST=\"$USER_AGENT_PLIST\"; fi; " & ¬
    "  fi; " & ¬
    "fi; " & ¬
    "DAEMON_PLIST='/Library/LaunchDaemons/com.carriez.RustDesk_service.plist'; " & ¬
    "stop_bg_procs() { " & ¬
    "  PREFIX=\"$TARGET/Contents/MacOS/\"; " & ¬
    "  PIDS=$(/bin/ps -axo pid=,command= | /usr/bin/awk -v pfx=\"$PREFIX\" -v self=\"$$\" '{pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, \"\"); if (pid == self || substr($0, 1, length(pfx)) != pfx) next; rest = substr($0, length(pfx) + 1); if (rest == \"service\" || index(rest, \"service \") == 1 || rest == \"kapidesk-daemon\" || index(rest, \"kapidesk-daemon \") == 1 || rest == \"kapidesk-server\" || index(rest, \"kapidesk-server \") == 1 || rest == \"kapidesk-agent\" || index(rest, \"kapidesk-agent \") == 1 || rest == \"kapidesk-tray\" || index(rest, \"kapidesk-tray \") == 1 || rest ~ /(^|[[:space:]])--(server|media-worker|tray|cm)([[:space:]]|$)/) print pid}' || true); " & ¬
    "  if [ -n \"$PIDS\" ]; then " & ¬
    "    /bin/kill -TERM $PIDS 2>/dev/null || true; " & ¬
    "    w=0; REM=\"$PIDS\"; " & ¬
    "    while [ \"$w\" -lt 20 ]; do " & ¬
    "      REM=$(/bin/ps -axo pid=,command= | /usr/bin/awk -v pfx=\"$PREFIX\" -v self=\"$$\" '{pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, \"\"); if (pid == self || substr($0, 1, length(pfx)) != pfx) next; rest = substr($0, length(pfx) + 1); if (rest == \"service\" || index(rest, \"service \") == 1 || rest == \"kapidesk-daemon\" || index(rest, \"kapidesk-daemon \") == 1 || rest == \"kapidesk-server\" || index(rest, \"kapidesk-server \") == 1 || rest == \"kapidesk-agent\" || index(rest, \"kapidesk-agent \") == 1 || rest == \"kapidesk-tray\" || index(rest, \"kapidesk-tray \") == 1 || rest ~ /(^|[[:space:]])--(server|media-worker|tray|cm)([[:space:]]|$)/) print pid}' || true); " & ¬
    "      if [ -z \"$REM\" ]; then break; fi; " & ¬
    "      /bin/sleep 0.1; w=$((w + 1)); " & ¬
    "    done; " & ¬
    "    if [ -n \"$REM\" ]; then /bin/kill -KILL $REM 2>/dev/null || true; /bin/sleep 0.2; fi; " & ¬
    "  fi; " & ¬
    "}; " & ¬
    "if [ -L \"$TARGET\" ]; then echo 'Refusing symlink target' >&2; exit 1; fi; " & ¬
    "VDIR=$(/usr/bin/mktemp -d /private/tmp/.kapidesk-update-root.XXXXXX); " & ¬
    "/usr/sbin/chown root:wheel \"$VDIR\"; " & ¬
    "/bin/chmod 0700 \"$VDIR\"; " & ¬
    "MNT=\"$VDIR/mnt\"; " & ¬
    "STAGING=\"$VDIR/KapiDesk.app\"; " & ¬
    "BACKUP=\"$VDIR/backup.app\"; " & ¬
    "MOUNTED=0; SWAPPED=0; BACKED_UP=0; COMMITTED=0; PLISTS_MODIFIED=0; " & ¬
    "DAEMON_WAS=0; AGENT_WAS=0; TRAY_WAS=0; " & ¬
    "ORIG_AGENT_PLIST=\"$AGENT_PLIST\"; " & ¬
    "PLIST_BAK_DIR=\"$VDIR/plist-bak\"; " & ¬
    "DAEMON_PLIST_HAD=0; SYS_AGENT_PLIST_HAD=0; TRAY_PLIST_HAD=0; USER_AGENT_PLIST_HAD=0; " & ¬
    "restore_plists() { " & ¬
    "  if [ \"$PLISTS_MODIFIED\" -ne 1 ]; then return; fi; " & ¬
    "  if [ \"$DAEMON_PLIST_HAD\" -eq 1 ] && [ -f \"$PLIST_BAK_DIR/daemon.plist\" ]; then /bin/cp -p \"$PLIST_BAK_DIR/daemon.plist\" \"$DAEMON_PLIST\" >/dev/null 2>&1 || true; else /bin/rm -f \"$DAEMON_PLIST\" >/dev/null 2>&1 || true; fi; " & ¬
    "  if [ \"$SYS_AGENT_PLIST_HAD\" -eq 1 ] && [ -f \"$PLIST_BAK_DIR/agent.plist\" ]; then /bin/cp -p \"$PLIST_BAK_DIR/agent.plist\" '/Library/LaunchAgents/com.carriez.RustDesk_server.plist' >/dev/null 2>&1 || true; else /bin/rm -f '/Library/LaunchAgents/com.carriez.RustDesk_server.plist' >/dev/null 2>&1 || true; fi; " & ¬
    "  if [ \"$TRAY_PLIST_HAD\" -eq 1 ] && [ -f \"$PLIST_BAK_DIR/tray.plist\" ]; then /bin/cp -p \"$PLIST_BAK_DIR/tray.plist\" \"$TRAY_PLIST\" >/dev/null 2>&1 || true; else /bin/rm -f \"$TRAY_PLIST\" >/dev/null 2>&1 || true; fi; " & ¬
    "  if [ \"$USER_AGENT_PLIST_HAD\" -eq 1 ] && [ \"$UID_NUM\" -ne 0 ] && [ -n \"$USER_AGENT_PLIST\" ] && [ -f \"$PLIST_BAK_DIR/user_agent.plist\" ]; then /usr/bin/sudo -n -u \"#$UID_NUM\" /bin/sh -c 'd=$(/usr/bin/dirname \"$1\"); test -d \"$d\" && test ! -L \"$d\" && test ! -L \"$1\" && /bin/cat > \"$1\"' _ \"$USER_AGENT_PLIST\" < \"$PLIST_BAK_DIR/user_agent.plist\" >/dev/null 2>&1 || true; fi; " & ¬
    "  AGENT_PLIST=\"$ORIG_AGENT_PLIST\"; " & ¬
    "}; " & ¬
    "restore_services() { " & ¬
    "  if [ \"$DAEMON_WAS\" -eq 1 ] && [ -f \"$DAEMON_PLIST\" ]; then " & ¬
    "    /bin/launchctl enable system/com.carriez.RustDesk_service >/dev/null 2>&1 || true; " & ¬
    "    if ! /bin/launchctl print system/com.carriez.RustDesk_service >/dev/null 2>&1; then " & ¬
    "      if ! /bin/launchctl bootstrap system \"$DAEMON_PLIST\" >/dev/null 2>&1; then /bin/sleep 0.5; /bin/launchctl bootstrap system \"$DAEMON_PLIST\" >/dev/null 2>&1 || /bin/launchctl load \"$DAEMON_PLIST\" >/dev/null 2>&1 || true; fi; " & ¬
    "    fi; " & ¬
    "    /bin/launchctl kickstart -k system/com.carriez.RustDesk_service >/dev/null 2>&1 || true; " & ¬
    "  fi; " & ¬
    "  if [ \"$AGENT_WAS\" -eq 1 ] && [ -f \"$AGENT_PLIST\" ]; then " & ¬
    "    /bin/launchctl enable \"gui/${UID_NUM}/com.carriez.RustDesk_server\" >/dev/null 2>&1 || true; " & ¬
    "    if ! /bin/launchctl print \"gui/${UID_NUM}/com.carriez.RustDesk_server\" >/dev/null 2>&1; then " & ¬
    "      if ! /bin/launchctl bootstrap \"gui/${UID_NUM}\" \"$AGENT_PLIST\" >/dev/null 2>&1; then /bin/sleep 0.5; /bin/launchctl bootstrap \"gui/${UID_NUM}\" \"$AGENT_PLIST\" >/dev/null 2>&1 || /bin/launchctl asuser \"${UID_NUM}\" /bin/launchctl load \"$AGENT_PLIST\" >/dev/null 2>&1 || true; fi; " & ¬
    "    fi; " & ¬
    "    /bin/launchctl kickstart -k \"gui/${UID_NUM}/com.carriez.RustDesk_server\" >/dev/null 2>&1 || true; " & ¬
    "  fi; " & ¬
    "  if [ \"$TRAY_WAS\" -eq 1 ] && [ -f \"$TRAY_PLIST\" ]; then " & ¬
    "    /bin/launchctl enable \"gui/${UID_NUM}/work.kapi.kapidesk.tray\" >/dev/null 2>&1 || true; " & ¬
    "    if ! /bin/launchctl print \"gui/${UID_NUM}/work.kapi.kapidesk.tray\" >/dev/null 2>&1; then " & ¬
    "      /bin/launchctl bootstrap \"gui/${UID_NUM}\" \"$TRAY_PLIST\" >/dev/null 2>&1 || true; " & ¬
    "    fi; " & ¬
    "    /bin/launchctl kickstart -k \"gui/${UID_NUM}/work.kapi.kapidesk.tray\" >/dev/null 2>&1 || true; " & ¬
    "  fi; " & ¬
    "}; " & ¬
    "cleanup() { " & ¬
    "  RC=$?; trap - EXIT; set +e; " & ¬
    "  if [ \"$MOUNTED\" -eq 1 ]; then /usr/bin/hdiutil detach \"$MNT\" -force -quiet >/dev/null 2>&1 || true; fi; " & ¬
    "  if [ \"$COMMITTED\" -ne 1 ]; then " & ¬
    "    restore_plists; " & ¬
    "    if [ \"$BACKED_UP\" -eq 1 ]; then " & ¬
    "      if [ \"$SWAPPED\" -eq 1 ]; then /bin/rm -rf \"$TARGET\" >/dev/null 2>&1 || true; fi; " & ¬
    "      if [ -e \"$BACKUP\" ] && [ ! -e \"$TARGET\" ]; then /bin/mv \"$BACKUP\" \"$TARGET\" >/dev/null 2>&1 || true; fi; " & ¬
    "    elif [ \"$SWAPPED\" -eq 1 ]; then " & ¬
    "      /bin/rm -rf \"$TARGET\" >/dev/null 2>&1 || true; " & ¬
    "    fi; " & ¬
    "    restore_services; " & ¬
    "  fi; " & ¬
    "  if [ \"$COMMITTED\" -eq 1 ] || [ \"$BACKED_UP\" -ne 1 ] || [ ! -e \"$BACKUP\" ]; then " & ¬
    "    /bin/rm -rf \"$VDIR\" >/dev/null 2>&1 || true; " & ¬
    "  fi; " & ¬
    "  exit \"$RC\"; " & ¬
    "}; trap cleanup EXIT; " & ¬
    "ROOT_DMG=\"$VDIR/update.dmg\"; " & ¬
    "/bin/cp \"$DMG\" \"$ROOT_DMG\"; " & ¬
    "/usr/sbin/chown root:wheel \"$ROOT_DMG\"; " & ¬
    "/bin/chmod 0400 \"$ROOT_DMG\"; " & ¬
    "ACTUAL_SHA=$(/usr/bin/env -i /usr/bin/shasum -a 256 -- \"$ROOT_DMG\" | /usr/bin/awk '{print tolower($1)}'); " & ¬
    "if [ \"$ACTUAL_SHA\" != \"$EXPECTED_SHA\" ]; then echo 'Root SHA-256 mismatch' >&2; exit 1; fi; " & ¬
    "/bin/mkdir -p \"$MNT\"; /bin/chmod 0700 \"$MNT\"; " & ¬
    "/usr/bin/hdiutil attach \"$ROOT_DMG\" -nobrowse -readonly -mountpoint \"$MNT\" -quiet; " & ¬
    "MOUNTED=1; " & ¬
    "SRC_APP=\"$MNT/KapiDesk.app\"; " & ¬
    "if [ ! -d \"$SRC_APP\" ] || [ -L \"$SRC_APP\" ]; then echo 'Invalid mounted app' >&2; exit 1; fi; " & ¬
    "/usr/bin/codesign --verify --deep --strict -R \"$REQ\" \"$SRC_APP\"; " & ¬
    "MOUNTED_VER=$(/usr/bin/plutil -extract KapiReleaseVersion raw -o - \"$SRC_APP/Contents/Info.plist\" 2>/dev/null || /usr/bin/plutil -extract CFBundleShortVersionString raw -o - \"$SRC_APP/Contents/Info.plist\"); " & ¬
    "if [ \"$MOUNTED_VER\" != \"$EXPECTED_VER\" ]; then echo 'Mounted version mismatch' >&2; exit 1; fi; " & ¬
    "/usr/bin/ditto \"$SRC_APP\" \"$STAGING\"; " & ¬
    "/usr/bin/hdiutil detach \"$MNT\" -quiet >/dev/null 2>&1 || /usr/bin/hdiutil detach \"$MNT\" -force -quiet >/dev/null 2>&1 || true; " & ¬
    "MOUNTED=0; " & ¬
    "/usr/sbin/chown -R root:wheel \"$STAGING\"; " & ¬
    "/bin/chmod -R go-w \"$STAGING\"; " & ¬
    "/usr/bin/xattr -dr com.apple.quarantine \"$STAGING\" >/dev/null 2>&1 || true; " & ¬
    "/usr/bin/codesign --verify --deep --strict -R \"$REQ\" \"$STAGING\"; " & ¬
    "if [ -f \"$DAEMON_PLIST\" ] && /bin/launchctl print system/com.carriez.RustDesk_service >/dev/null 2>&1; then " & ¬
    "  DAEMON_WAS=1; " & ¬
    "  /bin/launchctl bootout system/com.carriez.RustDesk_service >/dev/null 2>&1 || /bin/launchctl unload \"$DAEMON_PLIST\" >/dev/null 2>&1 || true; " & ¬
    "  j=0; while [ \"$j\" -lt 10 ]; do if ! /bin/launchctl print system/com.carriez.RustDesk_service >/dev/null 2>&1; then break; fi; /bin/sleep 0.2; j=$((j + 1)); done; " & ¬
    "fi; " & ¬
    "if /bin/launchctl print \"gui/${UID_NUM}/work.kapi.kapidesk.tray\" >/dev/null 2>&1; then " & ¬
    "  TRAY_WAS=1; " & ¬
    "  /bin/launchctl bootout \"gui/${UID_NUM}/work.kapi.kapidesk.tray\" >/dev/null 2>&1 || true; " & ¬
    "fi; " & ¬
    "if /bin/launchctl print \"gui/${UID_NUM}/com.carriez.RustDesk_server\" >/dev/null 2>&1; then " & ¬
    "  AGENT_WAS=1; " & ¬
    "  /bin/launchctl bootout \"gui/${UID_NUM}/com.carriez.RustDesk_server\" >/dev/null 2>&1 || true; " & ¬
    "  j=0; while [ \"$j\" -lt 10 ]; do if ! /bin/launchctl print \"gui/${UID_NUM}/com.carriez.RustDesk_server\" >/dev/null 2>&1; then break; fi; /bin/sleep 0.2; j=$((j + 1)); done; " & ¬
    "fi; " & ¬
    "stop_bg_procs; " & ¬
    "if [ -e \"$TARGET\" ]; then /bin/mv \"$TARGET\" \"$BACKUP\"; BACKED_UP=1; fi; " & ¬
    "/bin/mv \"$STAGING\" \"$TARGET\"; SWAPPED=1; " & ¬
    "if [ -L \"$TARGET\" ]; then echo 'Target became symlink after swap' >&2; exit 1; fi; " & ¬
    "/usr/bin/codesign --verify --deep --strict -R \"$REQ\" \"$TARGET\"; " & ¬
    "if [ -x \"$TARGET/Contents/MacOS/kapidesk-daemon\" ] && ( [ \"$DAEMON_WAS\" -eq 1 ] || [ \"$AGENT_WAS\" -eq 1 ] || [ -f \"$DAEMON_PLIST\" ] || [ -f \"$AGENT_PLIST\" ] ); then " & ¬
    "  /bin/mkdir -p \"$PLIST_BAK_DIR\"; /bin/chmod 0700 \"$PLIST_BAK_DIR\"; " & ¬
    "  if [ -f \"$DAEMON_PLIST\" ] && [ ! -L \"$DAEMON_PLIST\" ]; then /bin/cp -p \"$DAEMON_PLIST\" \"$PLIST_BAK_DIR/daemon.plist\"; DAEMON_PLIST_HAD=1; fi; " & ¬
    "  if [ -f '/Library/LaunchAgents/com.carriez.RustDesk_server.plist' ] && [ ! -L '/Library/LaunchAgents/com.carriez.RustDesk_server.plist' ]; then /bin/cp -p '/Library/LaunchAgents/com.carriez.RustDesk_server.plist' \"$PLIST_BAK_DIR/agent.plist\"; SYS_AGENT_PLIST_HAD=1; fi; " & ¬
    "  if [ -f \"$TRAY_PLIST\" ] && [ ! -L \"$TRAY_PLIST\" ]; then /bin/cp -p \"$TRAY_PLIST\" \"$PLIST_BAK_DIR/tray.plist\"; TRAY_PLIST_HAD=1; fi; " & ¬
    "  if [ -n \"$USER_AGENT_PLIST\" ] && [ \"$UID_NUM\" -ne 0 ] && /usr/bin/sudo -n -u \"#$UID_NUM\" /bin/sh -c 'test -f \"$1\" && test ! -L \"$1\" && /bin/cat \"$1\"' _ \"$USER_AGENT_PLIST\" > \"$PLIST_BAK_DIR/user_agent.plist\" 2>/dev/null; then USER_AGENT_PLIST_HAD=1; else /bin/rm -f \"$PLIST_BAK_DIR/user_agent.plist\" >/dev/null 2>&1 || true; fi; " & ¬
    "  PLISTS_MODIFIED=1; " & ¬
    "  \"$TARGET/Contents/MacOS/kapidesk-daemon\" --write-plists >/dev/null 2>&1 || true; " & ¬
    "  AGENT_PLIST='/Library/LaunchAgents/com.carriez.RustDesk_server.plist'; " & ¬
    "  if [ -n \"$USER_AGENT_PLIST\" ] && [ \"$UID_NUM\" -ne 0 ]; then /usr/bin/sudo -n -u \"#$UID_NUM\" /bin/sh -c 'test -f \"$1\" && test ! -L \"$1\" && /bin/rm -f \"$1\"' _ \"$USER_AGENT_PLIST\" >/dev/null 2>&1 || true; fi; " & ¬
    "fi; " & ¬
    "if [ \"$DAEMON_WAS\" -eq 1 ] && [ -f \"$DAEMON_PLIST\" ]; then " & ¬
    "  /bin/launchctl enable system/com.carriez.RustDesk_service >/dev/null 2>&1 || true; " & ¬
    "  if ! /bin/launchctl print system/com.carriez.RustDesk_service >/dev/null 2>&1; then " & ¬
    "    if ! /bin/launchctl bootstrap system \"$DAEMON_PLIST\" >/dev/null 2>&1; then /bin/sleep 0.5; /bin/launchctl bootstrap system \"$DAEMON_PLIST\" >/dev/null 2>&1 || /bin/launchctl load \"$DAEMON_PLIST\"; fi; " & ¬
    "  fi; " & ¬
    "  /bin/launchctl kickstart -k system/com.carriez.RustDesk_service >/dev/null 2>&1 || true; " & ¬
    "fi; " & ¬
    "if [ \"$AGENT_WAS\" -eq 1 ] && [ -f \"$AGENT_PLIST\" ]; then " & ¬
    "  /bin/launchctl enable \"gui/${UID_NUM}/com.carriez.RustDesk_server\" >/dev/null 2>&1 || true; " & ¬
    "  if ! /bin/launchctl print \"gui/${UID_NUM}/com.carriez.RustDesk_server\" >/dev/null 2>&1; then " & ¬
    "    if ! /bin/launchctl bootstrap \"gui/${UID_NUM}\" \"$AGENT_PLIST\" >/dev/null 2>&1; then /bin/sleep 0.5; /bin/launchctl bootstrap \"gui/${UID_NUM}\" \"$AGENT_PLIST\" >/dev/null 2>&1 || /bin/launchctl asuser \"${UID_NUM}\" /bin/launchctl load \"$AGENT_PLIST\" >/dev/null 2>&1 || true; fi; " & ¬
    "  fi; " & ¬
    "  /bin/launchctl kickstart -k \"gui/${UID_NUM}/com.carriez.RustDesk_server\" >/dev/null 2>&1 || true; " & ¬
    "fi; " & ¬
    "if ( [ \"$TRAY_WAS\" -eq 1 ] || [ \"$AGENT_WAS\" -eq 1 ] ) && [ -f \"$TRAY_PLIST\" ]; then " & ¬
    "  /bin/launchctl enable \"gui/${UID_NUM}/work.kapi.kapidesk.tray\" >/dev/null 2>&1 || true; " & ¬
    "  if ! /bin/launchctl print \"gui/${UID_NUM}/work.kapi.kapidesk.tray\" >/dev/null 2>&1; then " & ¬
    "    if ! /bin/launchctl bootstrap \"gui/${UID_NUM}\" \"$TRAY_PLIST\" >/dev/null 2>&1; then /bin/sleep 0.5; /bin/launchctl bootstrap \"gui/${UID_NUM}\" \"$TRAY_PLIST\" >/dev/null 2>&1 || true; fi; " & ¬
    "  fi; " & ¬
    "  /bin/launchctl kickstart -k \"gui/${UID_NUM}/work.kapi.kapidesk.tray\" >/dev/null 2>&1 || true; " & ¬
    "fi; " & ¬
    "COMMITTED=1"

  do shell script shCmd with prompt "KapiDesk 需要管理员权限以更新应用程序与系统服务" with administrator privileges
end run
''';

  final KapiProcessRunner _runProcess;
  final KapiDetachedProcessStarter _startDetached;
  final KapiMacDmgDownloader? _customDownloader;
  final String Function() _resolvedExecutable;
  final String? Function() _homeDir;
  final int Function() _currentPid;
  final void Function(int code) _exitApp;
  final Directory Function() _tempParent;
  final bool Function(String path) _fileExists;
  final String? _launchDaemonPlistPath;

  String? _lastManualWorkDir;

  KapiMacSelfUpdater({
    KapiProcessRunner? runProcess,
    KapiDetachedProcessStarter? startDetached,
    KapiMacDmgDownloader? customDownloader,
    String Function()? resolvedExecutable,
    String? Function()? homeDir,
    int Function()? currentPid,
    void Function(int code)? exitApp,
    Directory Function()? tempParent,
    bool Function(String path)? fileExists,
    String? launchDaemonPlistPath,
  })  : _runProcess = runProcess ?? Process.run,
        _startDetached = startDetached ??
            ((exe, args) =>
                Process.start(exe, args, mode: ProcessStartMode.detached)),
        _customDownloader = customDownloader,
        _resolvedExecutable =
            resolvedExecutable ?? (() => Platform.resolvedExecutable),
        _homeDir = homeDir ?? (() => Platform.environment['HOME']),
        _currentPid = currentPid ?? (() => pid),
        _exitApp = exitApp ?? exit,
        _tempParent = tempParent ?? (() => Directory.systemTemp),
        _fileExists = fileExists ?? ((path) => File(path).existsSync()),
        _launchDaemonPlistPath = launchDaemonPlistPath;

  String _secureToken() {
    final r = Random.secure();
    final a = r.nextInt(1 << 30).toRadixString(36);
    final b = r.nextInt(1 << 30).toRadixString(36);
    return '${_currentPid()}-$a-$b';
  }

  Future<KapiMacInstallOutcome> downloadVerifyAndInstall({
    required KapiUpdateManifestEntry entry,
    required String currentVersion,
    required void Function(KapiUpdateInstallProgress progress) onProgress,
    required void Function(VoidCallback cancelHook) onCancelHook,
  }) async {
    if (entry.platform != KapiUpdatePlatform.macos) {
      throw StateError('KapiMacSelfUpdater only supports macOS entries');
    }
    final parsedCurrent = KapiReleaseVersion.tryParse(currentVersion);
    final parsedTarget = KapiReleaseVersion.tryParse(entry.version);
    if (parsedCurrent == null ||
        parsedTarget == null ||
        parsedTarget <= parsedCurrent) {
      throw StateError(
        'Refusing non-monotonic macOS update ($currentVersion -> ${entry.version})',
      );
    }
    final expectedSha = entry.sha256?.toLowerCase();
    if (expectedSha == null || !_kSha256Regex.hasMatch(expectedSha)) {
      throw StateError('Manifest is missing a valid SHA-256 digest');
    }
    if (!_isAllowedHttpsUri(entry.downloadUri, _kAllowedDownloadHostsMac)) {
      throw StateError('Disallowed macOS DMG download URL: ${entry.downloadUri}');
    }

    var cancelled = false;
    VoidCallback? activeCancel;
    onCancelHook(() {
      cancelled = true;
      activeCancel?.call();
    });

    final workDir = Directory(
      p.join(_tempParent().path, 'kapidesk-update-${_secureToken()}'),
    );
    workDir.createSync(recursive: true);
    await _chmod0700(workDir.path);
    if (cancelled) {
      try {
        if (workDir.existsSync()) workDir.deleteSync(recursive: true);
      } catch (_) {}
      return KapiMacInstallOutcome.cancelled;
    }

    final dmgName = _sanitizeDmgFilename(entry.filename, entry.version);
    final dmgFile = File(p.join(workDir.path, dmgName));
    final mountDir = Directory(p.join(workDir.path, 'mnt'));
    var mounted = false;
    var keepWorkDirForManualInstall = false;
    var keepWorkDirForRelaunch = false;
    String? stagedAppPath;

    try {
      // 1. Stream download DMG.
      onProgress(const KapiUpdateInstallProgress(
        phase: KapiUpdateInstallPhase.downloading,
        fraction: 0.0,
      ));

      final downloader = _customDownloader ?? _downloadDmgStrict;
      try {
        await downloader(
          uri: entry.downloadUri,
          destination: dmgFile,
          expectedBytes: entry.expectedBytes,
          onProgress: (fraction) {
            if (!cancelled) {
              onProgress(KapiUpdateInstallProgress(
                phase: KapiUpdateInstallPhase.downloading,
                fraction: fraction,
              ));
            }
          },
          onCancelHook: (hook) {
            activeCancel = hook;
            if (cancelled) hook();
          },
        );
      } catch (_) {
        if (cancelled) return KapiMacInstallOutcome.cancelled;
        rethrow;
      }

      if (cancelled) return KapiMacInstallOutcome.cancelled;

      // 2. Verify SHA-256 digest.
      onProgress(const KapiUpdateInstallProgress(
        phase: KapiUpdateInstallPhase.verifying,
      ));
      final actualSha = await _computeFileSha256(dmgFile.path);
      if (actualSha != expectedSha) {
        throw StateError(
          'DMG SHA-256 mismatch: expected $expectedSha, got $actualSha',
        );
      }

      if (cancelled) return KapiMacInstallOutcome.cancelled;

      // 3. Mount DMG read-only & cryptographically verify bundle + monotonic version.
      await mountDir.create(recursive: true);
      await _chmod0700(mountDir.path);
      final attachRes = await _runProcess('/usr/bin/hdiutil', [
        'attach',
        dmgFile.path,
        '-nobrowse',
        '-readonly',
        '-mountpoint',
        mountDir.path,
        '-quiet',
      ]);
      if (attachRes.exitCode != 0) {
        throw StateError('Failed to mount DMG: ${attachRes.stderr}');
      }
      mounted = true;

      final mountedAppPath = p.join(mountDir.path, 'KapiDesk.app');
      final mountedType =
          FileSystemEntity.typeSync(mountedAppPath, followLinks: false);
      if (mountedType != FileSystemEntityType.directory) {
        throw StateError(
          'DMG does not contain a valid KapiDesk.app directory (got $mountedType)',
        );
      }

      await _verifySignedMacApp(
        appPath: mountedAppPath,
        expectedVersion: entry.version,
        currentVersion: parsedCurrent,
      );

      if (cancelled) return KapiMacInstallOutcome.cancelled;

      // 4. Determine safe replacement strategy.
      onProgress(const KapiUpdateInstallProgress(
        phase: KapiUpdateInstallPhase.installing,
      ));

      final currentBundle = resolveKapiAppBundlePath(_resolvedExecutable());
      final home = _homeDir();
      final canSelfReplace = isSafeMacSelfReplaceTarget(
        currentBundle,
        homeDir: home,
      );

      if (canSelfReplace && currentBundle != null) {
        // Also verify against the on-disk installed bundle's version if readable.
        final onDiskVersion = await readKapiVersionFromMacAppBundle(
          currentBundle,
          runProcess: _runProcess,
        );
        final parsedOnDisk = KapiReleaseVersion.tryParse(onDiskVersion);
        if (parsedOnDisk != null && parsedTarget <= parsedOnDisk) {
          throw StateError(
            'Refusing downgrade relative to installed bundle ($onDiskVersion -> ${entry.version})',
          );
        }

        final needsPrivilege = await _requiresPrivilegedSwap(currentBundle);
        if (needsPrivilege) {
          // Detach our user-level verification mount before root mounts its own copy.
          await _detachMountOrThrow(mountDir.path);
          mounted = false;

          final uidRes = await _runProcess('/usr/bin/id', ['-u']);
          final uidStr = uidRes.stdout.toString().trim();
          if (uidRes.exitCode != 0 || !RegExp(r'^[0-9]+$').hasMatch(uidStr)) {
            throw StateError('Unable to determine current UID for update');
          }

          // Arm detached (`setsid()`) relaunch watchdog BEFORE invoking osascript
          // so relaunch succeeds even if `launchctl bootout` terminates this GUI.
          // If the user cancels or osascript fails, `finally` deletes workDir
          // (including pendingFile), causing the watchdog to exit within 0.2s.
          final pendingFile = File(p.join(workDir.path, 'swap.pending'));
          await pendingFile.writeAsString('${entry.version}\n', flush: true);
          await _startDetached('/bin/sh', [
            '-c',
            _kRelaunchScript,
            '_',
            _currentPid().toString(),
            currentBundle,
            entry.version,
            pendingFile.path,
            workDir.path,
          ]);

          final osaRes = await _runProcess('/usr/bin/osascript', [
            '-e',
            _kPrivilegedSwapAppleScript,
            '--',
            dmgFile.path,
            expectedSha,
            currentBundle,
            kKapiMacCodesignRequirement,
            entry.version,
            uidStr,
          ]);
          if (osaRes.exitCode != 0) {
            final errText = '${osaRes.stderr}\n${osaRes.stdout}';
            if (errText.contains('User canceled') ||
                errText.contains('(-128)')) {
              return KapiMacInstallOutcome.cancelled;
            }
            throw StateError(
              'Privileged update failed: ${osaRes.stderr.toString().trim()}',
            );
          }

          onProgress(const KapiUpdateInstallProgress(
            phase: KapiUpdateInstallPhase.restarting,
          ));

          // Free the downloaded DMG right away, but preserve pendingFile until
          // the detached relaunch watchdog confirms the swap and removes workDir.
          keepWorkDirForRelaunch = true;
          try {
            if (dmgFile.existsSync()) {
              await dmgFile.delete();
            }
          } catch (_) {}

          _exitApp(0);
          return KapiMacInstallOutcome.restartingIntoUpdatedApp;
        }

        // Unprivileged swap path (verified user-owned bundle, no root LaunchDaemon).
        final parentDir = p.dirname(currentBundle);
        final token = _secureToken();
        final candidateStaging = p.join(parentDir, '.KapiDesk.app.new.$token');
        final candidateBackup = p.join(parentDir, '.KapiDesk.app.bak.$token');

        final probeDir =
            Directory(p.join(parentDir, '.kapidesk-write-probe-$token'));
        var parentWritable = false;
        try {
          await probeDir.create();
          await probeDir.delete();
          parentWritable = true;
        } on FileSystemException {
          parentWritable = false;
        }

        if (parentWritable) {
          if (FileSystemEntity.typeSync(candidateStaging, followLinks: false) !=
              FileSystemEntityType.notFound) {
            throw StateError('Unexpected existing staging path');
          }
          stagedAppPath = candidateStaging;
          final dittoRes = await _runProcess(
            '/usr/bin/ditto',
            [mountedAppPath, candidateStaging],
          );
          if (dittoRes.exitCode != 0) {
            throw StateError('Failed to stage updated app: ${dittoRes.stderr}');
          }

          await _runProcess(
            '/usr/bin/xattr',
            ['-dr', 'com.apple.quarantine', candidateStaging],
          );

          await _verifySignedMacApp(
            appPath: candidateStaging,
            expectedVersion: entry.version,
            currentVersion: parsedCurrent,
          );

          await _detachMountOrThrow(mountDir.path);
          mounted = false;

          onProgress(const KapiUpdateInstallProgress(
            phase: KapiUpdateInstallPhase.restarting,
          ));

          await _startDetached('/bin/sh', [
            '-c',
            _kUserSwapScript,
            '_',
            _currentPid().toString(),
            currentBundle,
            candidateStaging,
            candidateBackup,
          ]);
          stagedAppPath = null;

          try {
            if (workDir.existsSync()) {
              await workDir.delete(recursive: true);
            }
          } catch (_) {}

          _exitApp(0);
          return KapiMacInstallOutcome.restartingIntoUpdatedApp;
        }
      }

      // Fallback: running outside Applications or Applications not writable.
      await _detachMountOrThrow(mountDir.path);
      mounted = false;

      final openRes = await _runProcess('/usr/bin/open', [dmgFile.path]);
      if (openRes.exitCode != 0) {
        throw StateError(
          'Failed to open verified DMG: ${openRes.stderr.toString().trim()}',
        );
      }

      // Clean any previous manual fallback temp directory before recording this one.
      final prevManual = _lastManualWorkDir;
      _lastManualWorkDir = workDir.path;
      keepWorkDirForManualInstall = true;
      if (prevManual != null && prevManual != workDir.path) {
        try {
          final prevDir = Directory(prevManual);
          if (prevDir.existsSync()) {
            await prevDir.delete(recursive: true);
          }
        } catch (_) {}
      }

      onProgress(const KapiUpdateInstallProgress(
        phase: KapiUpdateInstallPhase.openedExternal,
      ));
      return KapiMacInstallOutcome.openedVerifiedDmgForManualDrag;
    } finally {
      if (mounted) {
        await _detachMountBestEffort(mountDir.path);
      }
      if (stagedAppPath != null) {
        try {
          final stagedDir = Directory(stagedAppPath);
          if (stagedDir.existsSync()) {
            await stagedDir.delete(recursive: true);
          }
        } catch (_) {}
      }
      if (!keepWorkDirForManualInstall && !keepWorkDirForRelaunch) {
        try {
          if (workDir.existsSync()) {
            await workDir.delete(recursive: true);
          }
        } catch (_) {}
      }
    }
  }

  Future<bool> _requiresPrivilegedSwap(String bundlePath) async {
    final daemonPath = _launchDaemonPlistPath ?? _kSystemLaunchDaemonPlist;
    if (_fileExists(daemonPath)) {
      return true;
    }

    final uidRes = await _runProcess('/usr/bin/id', ['-u']);
    final currentUid = uidRes.stdout.toString().trim();
    if (uidRes.exitCode != 0 || !RegExp(r'^[0-9]+$').hasMatch(currentUid)) {
      return true;
    }

    final resolvedExe = _resolvedExecutable().trim();
    final checkPaths = <String>{
      bundlePath,
      if (resolvedExe.isNotEmpty) resolvedExe,
      p.join(bundlePath, 'Contents', 'MacOS', 'RustDesk'),
      p.join(bundlePath, 'Contents', 'MacOS', 'service'),
    };
    for (final pathToCheck in checkPaths) {
      if (pathToCheck != bundlePath && !_fileExists(pathToCheck)) {
        continue;
      }
      final statRes =
          await _runProcess('/usr/bin/stat', ['-f', '%u', pathToCheck]);
      if (statRes.exitCode != 0) return true;
      final ownerUid = statRes.stdout.toString().trim();
      if (ownerUid != currentUid) {
        return true;
      }
    }
    return false;
  }

  Future<bool> _detachMountBestEffort(String mountPath) async {
    try {
      final first = await _runProcess(
        '/usr/bin/hdiutil',
        ['detach', mountPath, '-quiet'],
      );
      if (first.exitCode == 0) return true;
      final forced = await _runProcess(
        '/usr/bin/hdiutil',
        ['detach', mountPath, '-force', '-quiet'],
      );
      return forced.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  Future<void> _detachMountOrThrow(String mountPath) async {
    final ok = await _detachMountBestEffort(mountPath);
    if (!ok) {
      throw StateError('Failed to detach temporary DMG mount: $mountPath');
    }
  }

  Future<void> _chmod0700(String dirPath) async {
    try {
      await _runProcess('/bin/chmod', ['0700', dirPath]);
    } catch (_) {
      // Non-fatal in unit tests where chmod may be stubbed.
    }
  }

  Future<String> _computeFileSha256(String filePath) async {
    final res =
        await _runProcess('/usr/bin/shasum', ['-a', '256', '--', filePath]);
    if (res.exitCode != 0) {
      throw StateError('shasum failed: ${res.stderr}');
    }
    final firstToken = res.stdout.toString().trim().split(RegExp(r'\s+')).first;
    if (!_kSha256Regex.hasMatch(firstToken)) {
      throw StateError('Unexpected shasum output: ${res.stdout}');
    }
    return firstToken.toLowerCase();
  }

  Future<void> _verifySignedMacApp({
    required String appPath,
    required String expectedVersion,
    required KapiReleaseVersion currentVersion,
  }) async {
    final verifyRes = await _runProcess(
      '/usr/bin/codesign',
      [
        '--verify',
        '--deep',
        '--strict',
        '-R',
        kKapiMacCodesignRequirement,
        appPath,
      ],
    );
    if (verifyRes.exitCode != 0) {
      throw StateError(
        'codesign --verify -R failed: ${verifyRes.stderr}',
      );
    }

    final infoRes = await _runProcess(
      '/usr/bin/codesign',
      ['-dv', '--verbose=2', appPath],
    );
    if (infoRes.exitCode != 0) {
      throw StateError('codesign -dv failed: ${infoRes.stderr}');
    }
    final combined = '${infoRes.stderr}\n${infoRes.stdout}';
    String? identifier;
    String? teamId;
    for (final rawLine in combined.split('\n')) {
      final line = rawLine.trim();
      if (line.startsWith('Identifier=') && identifier == null) {
        identifier = line.substring('Identifier='.length).trim();
      } else if (line.startsWith('TeamIdentifier=') && teamId == null) {
        teamId = line.substring('TeamIdentifier='.length).trim();
      }
    }
    if (identifier != kKapiExpectedMacBundleId) {
      throw StateError(
        'Unexpected codesign Identifier: $identifier (expected $kKapiExpectedMacBundleId)',
      );
    }
    if (teamId != kKapiExpectedMacTeamId) {
      throw StateError(
        'Unexpected codesign TeamIdentifier: $teamId (expected $kKapiExpectedMacTeamId)',
      );
    }

    final spctlRes = await _runProcess(
      '/usr/sbin/spctl',
      ['--assess', '-vv', '--type', 'execute', appPath],
    );
    if (spctlRes.exitCode != 0) {
      throw StateError(
        'Gatekeeper spctl assessment failed: ${spctlRes.stderr}',
      );
    }

    final bundleVersion = await readKapiVersionFromMacAppBundle(
      appPath,
      runProcess: _runProcess,
    );
    final parsedBundle = KapiReleaseVersion.tryParse(bundleVersion);
    final parsedExpected = KapiReleaseVersion.tryParse(expectedVersion);
    if (parsedBundle == null ||
        parsedExpected == null ||
        parsedBundle != parsedExpected) {
      throw StateError(
        'Mounted app version $bundleVersion != manifest version $expectedVersion',
      );
    }
    if (parsedBundle <= currentVersion) {
      throw StateError(
        'Mounted app version $bundleVersion is not newer than $currentVersion',
      );
    }
  }

  Future<void> _downloadDmgStrict({
    required Uri uri,
    required File destination,
    required int? expectedBytes,
    required void Function(double? fraction) onProgress,
    required void Function(VoidCallback cancelHook) onCancelHook,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..idleTimeout = const Duration(seconds: 30);
    var aborted = false;
    onCancelHook(() {
      aborted = true;
      client.close(force: true);
    });

    final overallDeadline = DateTime.now().add(const Duration(minutes: 10));

    try {
      var currentUri = uri;
      HttpClientResponse? response;
      for (var hop = 0; hop <= 3; hop++) {
        if (aborted) return;
        if (!_isAllowedHttpsUri(currentUri, _kAllowedDownloadHostsMac)) {
          throw StateError('Redirected to disallowed URL: $currentUri');
        }
        final req = await client
            .getUrl(currentUri)
            .timeout(const Duration(seconds: 20));
        req.followRedirects = false;
        req.headers.set(HttpHeaders.userAgentHeader, 'KapiDesk-Updater/1.0');
        final res = await req.close().timeout(const Duration(seconds: 25));
        if (res.statusCode == 301 ||
            res.statusCode == 302 ||
            res.statusCode == 307 ||
            res.statusCode == 308) {
          final loc = res.headers.value(HttpHeaders.locationHeader);
          // Cancel redirect body without unbounded drain.
          unawaited(
            res.listen((_) {}, onError: (_) {}).cancel().catchError((_) {}),
          );
          if (loc == null || loc.isEmpty || hop == 3) {
            throw StateError(
              'Invalid or excessive redirect while downloading DMG',
            );
          }
          currentUri = currentUri.resolve(loc);
          continue;
        }
        if (res.statusCode != HttpStatus.ok) {
          unawaited(
            res.listen((_) {}, onError: (_) {}).cancel().catchError((_) {}),
          );
          throw HttpException(
            'DMG download failed with HTTP ${res.statusCode}',
            uri: currentUri,
          );
        }
        response = res;
        break;
      }

      if (response == null) {
        throw StateError('Failed to obtain DMG HTTP response');
      }

      final totalBytes = expectedBytes ??
          (response.contentLength > 0 ? response.contentLength : null);
      if (totalBytes != null && totalBytes > kKapiMaxDmgBytes) {
        throw StateError(
          'DMG exceeds maximum allowed size ($totalBytes bytes)',
        );
      }

      final sink = destination.openWrite();
      var received = 0;
      double? lastReportedFraction;
      var lastReportedAt = DateTime.fromMillisecondsSinceEpoch(0);
      try {
        await for (final chunk in response.timeout(
          const Duration(seconds: 30),
        )) {
          if (aborted) {
            return;
          }
          final now = DateTime.now();
          if (now.isAfter(overallDeadline)) {
            throw TimeoutException('DMG download exceeded overall time limit');
          }
          received += chunk.length;
          if (received > kKapiMaxDmgBytes) {
            throw StateError('DMG download exceeded size cap');
          }
          sink.add(chunk);
          if (totalBytes != null && totalBytes > 0) {
            final frac = (received / totalBytes).clamp(0.0, 1.0);
            final elapsed = now.difference(lastReportedAt);
            if (lastReportedFraction == null ||
                frac >= 1.0 ||
                (frac - lastReportedFraction).abs() >= 0.02 ||
                elapsed.inMilliseconds >= 250) {
              lastReportedFraction = frac;
              lastReportedAt = now;
              onProgress(frac);
            }
          } else if (now.difference(lastReportedAt).inMilliseconds >= 250) {
            lastReportedAt = now;
            onProgress(null);
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      if (!aborted && expectedBytes != null && received != expectedBytes) {
        throw StateError(
          'Downloaded DMG size $received != expected $expectedBytes',
        );
      }
    } finally {
      client.close(force: true);
    }
  }
}

/// Centralized update check and install controller shared by macOS and Mobile UI.
class KapiAppUpdateController extends ChangeNotifier {
  static KapiAppUpdateController instance = KapiAppUpdateController();

  static bool get _defaultAutoCheckEnabled {
    if (kIsWeb) return false;
    try {
      return Platform.environment['FLUTTER_TEST'] != 'true';
    } catch (_) {
      return true;
    }
  }

  final Future<Map<String, dynamic>?> Function(Uri manifestUri) _fetchManifest;
  final Future<String> Function() _resolveCurrentVersion;
  final KapiUpdatePlatform Function() _platformProvider;
  final KapiMacSelfUpdater _macUpdater;
  final Future<bool> Function(Uri uri) _launchExternalUri;
  final DateTime Function() _now;
  final Duration _initialDelay;
  final Duration _pollInterval;
  final Duration _minResumeGap;
  final Uri _manifestUri;
  bool autoCheckEnabled;

  Timer? _initialTimer;
  Timer? _pollTimer;
  bool _started = false;
  bool _disposed = false;
  Future<KapiUpdateEvaluation>? _inFlightCheck;
  Future<void>? _activeInstallFuture;
  int _installRunId = 0;
  DateTime? _lastCheckAt;

  KapiUpdateEvaluation _evaluation = const KapiUpdateEvaluation(
    action: KapiUpdateAction.upToDate,
    currentVersion: '',
  );
  KapiUpdateInstallProgress _installProgress = KapiUpdateInstallProgress.idle;
  String? _dismissedVersion;
  VoidCallback? _cancelInstallHook;
  bool _checking = false;
  bool _lastCheckFailed = false;
  bool _startingInstall = false;

  KapiAppUpdateController({
    Future<Map<String, dynamic>?> Function(Uri manifestUri)? fetchManifest,
    Future<String> Function()? resolveCurrentVersion,
    KapiUpdatePlatform Function()? platformProvider,
    KapiMacSelfUpdater? macUpdater,
    Future<bool> Function(Uri uri)? launchExternalUri,
    DateTime Function()? now,
    Duration initialDelay = const Duration(seconds: 3),
    Duration pollInterval = const Duration(minutes: 15),
    Duration minResumeGap = const Duration(minutes: 5),
    Uri? manifestUri,
    bool? autoCheckEnabled,
  })  : _fetchManifest = fetchManifest ?? _defaultFetchManifest,
        _resolveCurrentVersion =
            resolveCurrentVersion ?? resolveCurrentKapiVersion,
        _platformProvider = platformProvider ?? detectKapiUpdatePlatform,
        _macUpdater = macUpdater ?? KapiMacSelfUpdater(),
        _launchExternalUri = launchExternalUri ?? _defaultLaunchExternalUri,
        _now = now ?? DateTime.now,
        _initialDelay = initialDelay,
        _pollInterval = pollInterval,
        _minResumeGap = minResumeGap,
        _manifestUri = manifestUri ?? Uri.parse(kKapiStableManifestUrl),
        autoCheckEnabled = autoCheckEnabled ?? _defaultAutoCheckEnabled;

  KapiUpdateEvaluation get evaluation => _evaluation;
  KapiUpdateAction get action => _evaluation.action;
  KapiUpdateManifestEntry? get remote => _evaluation.remote;
  String get currentVersion => _evaluation.currentVersion;
  KapiUpdateInstallProgress get installProgress => _installProgress;
  bool get isChecking => _checking;
  bool get lastCheckFailed => _lastCheckFailed;
  bool get isInstalling =>
      _startingInstall ||
      _installProgress.phase == KapiUpdateInstallPhase.downloading ||
      _installProgress.phase == KapiUpdateInstallPhase.verifying ||
      _installProgress.phase == KapiUpdateInstallPhase.installing ||
      _installProgress.phase == KapiUpdateInstallPhase.restarting;

  /// Whether a non-blocking soft update banner should be displayed.
  bool get shouldShowSoftBanner {
    if (_evaluation.action != KapiUpdateAction.optionalUpdate) return false;
    final remoteVer = _evaluation.remote?.version;
    if (remoteVer == null || remoteVer.isEmpty) return false;
    return _dismissedVersion != remoteVer;
  }

  /// Whether the non-dismissible force-update blocking modal must be displayed.
  bool get shouldShowForceModal => _evaluation.isForceUpdate;

  void _safeNotifyListeners() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  /// Strict manifest fetcher: HTTPS allowlisted hosts only, no arbitrary
  /// redirects, bounded 256 KiB response body, bounded timeouts.
  static Future<Map<String, dynamic>?> _defaultFetchManifest(Uri uri) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 12);
    final overallDeadline = DateTime.now().add(const Duration(seconds: 15));
    try {
      var currentUri = uri;
      HttpClientResponse? response;
      for (var hop = 0; hop <= 3; hop++) {
        if (DateTime.now().isAfter(overallDeadline)) {
          throw TimeoutException('Manifest fetch exceeded overall time limit');
        }
        if (!_isAllowedHttpsUri(currentUri, _kAllowedDownloadHostsMac)) {
          throw StateError('Disallowed manifest URL: $currentUri');
        }
        final req = await client
            .getUrl(currentUri)
            .timeout(const Duration(seconds: 10));
        req.followRedirects = false;
        req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
        req.headers.set('Pragma', 'no-cache');
        req.headers.set(HttpHeaders.userAgentHeader, 'KapiDesk-Updater/1.0');
        final res = await req.close().timeout(const Duration(seconds: 12));
        if (res.statusCode == 301 ||
            res.statusCode == 302 ||
            res.statusCode == 307 ||
            res.statusCode == 308) {
          final loc = res.headers.value(HttpHeaders.locationHeader);
          unawaited(
            res.listen((_) {}, onError: (_) {}).cancel().catchError((_) {}),
          );
          if (loc == null || loc.isEmpty || hop == 3) {
            throw StateError('Invalid or excessive redirect for manifest');
          }
          currentUri = currentUri.resolve(loc);
          continue;
        }
        if (res.statusCode != HttpStatus.ok) {
          unawaited(
            res.listen((_) {}, onError: (_) {}).cancel().catchError((_) {}),
          );
          return null;
        }
        response = res;
        break;
      }

      if (response == null) return null;
      if (response.contentLength > kKapiMaxManifestBytes) {
        throw StateError('Manifest exceeds size limit');
      }

      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 12))) {
        if (DateTime.now().isAfter(overallDeadline)) {
          throw TimeoutException('Manifest read exceeded overall time limit');
        }
        if (bytes.length + chunk.length > kKapiMaxManifestBytes) {
          throw StateError(
              'Manifest response exceeded $kKapiMaxManifestBytes bytes');
        }
        bytes.add(chunk);
      }

      final decoded = jsonDecode(utf8.decode(bytes.takeBytes()));
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<bool> _defaultLaunchExternalUri(Uri uri) async {
    return launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  /// Starts initial + periodic update checks once (no-op when disabled in tests).
  void ensureStarted() {
    if (_disposed || _started || !autoCheckEnabled) return;
    final platform = _platformProvider();
    if (platform == KapiUpdatePlatform.other) return;
    _started = true;
    _initialTimer = Timer(_initialDelay, () {
      if (!_disposed) unawaited(checkNow());
    });
    _pollTimer = Timer.periodic(_pollInterval, (_) {
      if (!_disposed) unawaited(checkNow());
    });
  }

  /// Triggers a debounced update check when the app window/activity resumes.
  void checkOnResume() {
    if (_disposed || !autoCheckEnabled) return;
    final platform = _platformProvider();
    if (platform == KapiUpdatePlatform.other) return;
    final last = _lastCheckAt;
    if (last != null && _now().difference(last) < _minResumeGap) {
      return;
    }
    unawaited(checkNow());
  }

  /// Fetches the live manifest and evaluates the update policy.
  Future<KapiUpdateEvaluation> checkNow({bool userInitiated = false}) {
    if (_disposed) return Future.value(_evaluation);
    if (_inFlightCheck != null) {
      if (userInitiated) {
        _dismissedVersion = null;
      }
      return _inFlightCheck!;
    }
    final future = _runCheck(userInitiated: userInitiated);
    _inFlightCheck = future;
    future.whenComplete(() {
      if (identical(_inFlightCheck, future)) {
        _inFlightCheck = null;
      }
    });
    return future;
  }

  Future<KapiUpdateEvaluation> _runCheck({required bool userInitiated}) async {
    _checking = true;
    _safeNotifyListeners();
    try {
      final platform = _platformProvider();
      final currentVer = (await _resolveCurrentVersion()).trim();
      if (platform == KapiUpdatePlatform.other) {
        _lastCheckFailed = false;
        _evaluation = KapiUpdateEvaluation(
          action: KapiUpdateAction.upToDate,
          currentVersion: currentVer,
        );
        return _evaluation;
      }
      if (currentVer.isEmpty || KapiReleaseVersion.tryParse(currentVer) == null) {
        _lastCheckFailed = true;
        return _evaluation;
      }

      Map<String, dynamic>? manifestJson;
      try {
        manifestJson = await _fetchManifest(_manifestUri);
      } catch (e) {
        debugPrint('[KapiUpdater] manifest fetch failed: $e');
        _lastCheckFailed = true;
        if (_evaluation.currentVersion.isEmpty) {
          _evaluation = KapiUpdateEvaluation(
            action: _evaluation.action,
            currentVersion: currentVer,
            remote: _evaluation.remote,
          );
        }
        return _evaluation;
      }

      _lastCheckAt = _now();
      if (manifestJson == null) {
        _lastCheckFailed = true;
        if (_evaluation.currentVersion.isEmpty) {
          _evaluation = KapiUpdateEvaluation(
            action: _evaluation.action,
            currentVersion: currentVer,
            remote: _evaluation.remote,
          );
        }
        return _evaluation;
      }

      final entry = parseKapiUpdateManifest(manifestJson, platform: platform);
      if (entry == null) {
        if (isKapiMobileSectionIntentionallyAbsent(manifestJson, platform)) {
          _lastCheckFailed = false;
          _evaluation = KapiUpdateEvaluation(
            action: KapiUpdateAction.upToDate,
            currentVersion: currentVer,
          );
          return _evaluation;
        }
        // Corrupt or rejected manifest: fail closed without clearing active state.
        _lastCheckFailed = true;
        if (_evaluation.currentVersion.isEmpty) {
          _evaluation = KapiUpdateEvaluation(
            action: _evaluation.action,
            currentVersion: currentVer,
            remote: _evaluation.remote,
          );
        }
        return _evaluation;
      }

      _lastCheckFailed = false;
      final evaluated = evaluateKapiUpdatePolicy(
        currentVersion: currentVer,
        remote: entry,
      );
      _evaluation = evaluated;
      if (userInitiated || evaluated.isForceUpdate) {
        _dismissedVersion = null;
      }
      return evaluated;
    } finally {
      _checking = false;
      _safeNotifyListeners();
    }
  }

  /// Hides an optional update banner for the current remote version only.
  /// Has no effect when a force-update gate is active.
  void dismissOptionalUpdate() {
    if (_disposed || _evaluation.isForceUpdate) return;
    final ver = _evaluation.remote?.version;
    if (ver != null && ver.isNotEmpty) {
      _dismissedVersion = ver;
      _safeNotifyListeners();
    }
  }

  /// Executes the platform-appropriate update action:
  /// - macOS: verified DMG download + signature/SHA-256 check + atomic swap.
  /// - Android / iOS: opens the allowlisted PKGM / TestFlight URL externally.
  Future<void> performUpdate() async {
    if (_disposed) return;
    final entry = _evaluation.remote;
    if (!_evaluation.hasUpdate || entry == null || isInstalling) return;

    final runId = ++_installRunId;
    _startingInstall = true;
    if (entry.platform == KapiUpdatePlatform.macos) {
      _setInstallProgress(const KapiUpdateInstallProgress(
        phase: KapiUpdateInstallPhase.downloading,
        fraction: 0.0,
      ));
    } else {
      _safeNotifyListeners();
    }

    try {
      // Wait for any cancelled prior install cleanup to settle before starting.
      final prior = _activeInstallFuture;
      if (prior != null) {
        await prior.catchError((_) {});
        if (_disposed || runId != _installRunId) {
          return;
        }
      }

      final activeEntry = _evaluation.remote;
      if (!_evaluation.hasUpdate || activeEntry == null) {
        if (runId == _installRunId) {
          _startingInstall = false;
          if (_installProgress.phase == KapiUpdateInstallPhase.downloading) {
            _setInstallProgress(KapiUpdateInstallProgress.idle);
          } else {
            _safeNotifyListeners();
          }
        }
        return;
      }

      if (activeEntry.platform == KapiUpdatePlatform.macos) {
        final currentVer = _evaluation.currentVersion;
        final installFuture = () async {
          try {
            final outcome = await _macUpdater.downloadVerifyAndInstall(
              entry: activeEntry,
              currentVersion: currentVer,
              onProgress: (prog) {
                if (!_disposed && runId == _installRunId) {
                  _setInstallProgress(prog);
                }
              },
              onCancelHook: (hook) {
                if (_disposed || runId != _installRunId) {
                  hook();
                } else {
                  _cancelInstallHook = hook;
                }
              },
            );
            if (!_disposed &&
                runId == _installRunId &&
                outcome == KapiMacInstallOutcome.cancelled) {
              _setInstallProgress(KapiUpdateInstallProgress.idle);
            }
          } catch (e) {
            debugPrint('[KapiUpdater] macOS update failed: $e');
            if (!_disposed && runId == _installRunId) {
              _setInstallProgress(KapiUpdateInstallProgress(
                phase: KapiUpdateInstallPhase.error,
                message: e.toString(),
              ));
            }
          } finally {
            if (runId == _installRunId) {
              _cancelInstallHook = null;
            }
          }
        }();

        _activeInstallFuture = installFuture;
        _startingInstall = false;
        try {
          await installFuture;
        } finally {
          if (identical(_activeInstallFuture, installFuture)) {
            _activeInstallFuture = null;
          }
        }
        return;
      }

      try {
        final opened = await _launchExternalUri(activeEntry.downloadUri);
        if (_disposed || runId != _installRunId) return;
        _startingInstall = false;
        if (opened) {
          _setInstallProgress(const KapiUpdateInstallProgress(
            phase: KapiUpdateInstallPhase.openedExternal,
          ));
        } else {
          _setInstallProgress(const KapiUpdateInstallProgress(
            phase: KapiUpdateInstallPhase.error,
            message: 'Unable to open update URL',
          ));
        }
      } catch (e) {
        if (_disposed || runId != _installRunId) return;
        _startingInstall = false;
        _setInstallProgress(KapiUpdateInstallProgress(
          phase: KapiUpdateInstallPhase.error,
          message: e.toString(),
        ));
      }
    } finally {
      if (runId == _installRunId && _startingInstall) {
        _startingInstall = false;
        _safeNotifyListeners();
      }
    }
  }

  /// Opens the human-facing company Homepage KapiDesk download card.
  Future<bool> openFallbackDownloadPage() async {
    try {
      return await _launchExternalUri(Uri.parse(kKapiDownloadPageUrl));
    } catch (e) {
      debugPrint('[KapiUpdater] failed to open fallback download page: $e');
      return false;
    }
  }

  /// Cancels an active or starting macOS download when not yet past download phase.
  void cancelActiveInstall() {
    if (_startingInstall ||
        _installProgress.phase == KapiUpdateInstallPhase.downloading) {
      _installRunId++;
      _startingInstall = false;
      final hook = _cancelInstallHook;
      _cancelInstallHook = null;
      hook?.call();
      _setInstallProgress(KapiUpdateInstallProgress.idle);
    } else if (_disposed) {
      _installRunId++;
      final hook = _cancelInstallHook;
      _cancelInstallHook = null;
      hook?.call();
    }
  }

  void clearInstallError() {
    if (_disposed) return;
    if (_installProgress.phase == KapiUpdateInstallPhase.error ||
        _installProgress.phase == KapiUpdateInstallPhase.openedExternal) {
      _setInstallProgress(KapiUpdateInstallProgress.idle);
    }
  }

  void _setInstallProgress(KapiUpdateInstallProgress next) {
    _installProgress = next;
    _safeNotifyListeners();
  }

  void stop() {
    _initialTimer?.cancel();
    _initialTimer = null;
    _pollTimer?.cancel();
    _pollTimer = null;
    _started = false;
  }

  @override
  void dispose() {
    _disposed = true;
    cancelActiveInstall();
    stop();
    super.dispose();
  }

  @visibleForTesting
  void resetForTest() {
    stop();
    _installRunId++;
    _cancelInstallHook?.call();
    _cancelInstallHook = null;
    _inFlightCheck = null;
    _activeInstallFuture = null;
    _lastCheckAt = null;
    _evaluation = const KapiUpdateEvaluation(
      action: KapiUpdateAction.upToDate,
      currentVersion: '',
    );
    _installProgress = KapiUpdateInstallProgress.idle;
    _dismissedVersion = null;
    _checking = false;
    _lastCheckFailed = false;
    _startingInstall = false;
    _safeNotifyListeners();
  }
}
