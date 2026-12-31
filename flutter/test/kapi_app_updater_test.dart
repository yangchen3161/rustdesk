import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/kapi_app_updater.dart';
import 'package:flutter_hbb/common/widgets/kapi_update_widgets.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_home_view.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const String _kValidSha =
    'cfe00e785dd85e34e8eab0f039a993ef2d13c7447e9e737479223584c7d1b319';

Map<String, dynamic> _sampleManifest({
  String version = '1.5.3-kapi.8',
  String? minVersion,
  String? releaseNotes,
  String dmgUrl =
      '/downloads/kapidesk/releases/1.5.3-kapi.8/kapidesk-1.5.3-kapi.8-aarch64.dmg',
  String sha256 = _kValidSha,
  int size = 31114678,
  String bundleId = kKapiExpectedMacBundleId,
  String teamId = kKapiExpectedMacTeamId,
  Map<String, dynamic>? mobile,
}) {
  return <String, dynamic>{
    'schemaVersion': 1,
    'product': 'KapiDesk',
    'version': version,
    if (minVersion != null) 'minVersion': minVersion,
    if (releaseNotes != null) 'releaseNotes': releaseNotes,
    'dmg': <String, dynamic>{
      'filename': 'kapidesk-$version-aarch64.dmg',
      'size': size,
      'sha256': sha256,
      'url': dmgUrl,
      'signing': <String, dynamic>{
        'appName': 'KapiDesk.app',
        'bundleIdentifier': bundleId,
        'teamIdentifier': teamId,
      },
    },
    if (mobile != null) 'mobile': mobile,
  };
}

void _writeInfoPlist(String appDirPath, String kapiReleaseVersion) {
  final contentsDir = Directory(p.join(appDirPath, 'Contents'));
  contentsDir.createSync(recursive: true);
  File(p.join(contentsDir.path, 'Info.plist')).writeAsStringSync('''
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>CFBundleShortVersionString</key>
  <string>1.5.3</string>
  <key>KapiReleaseVersion</key>
  <string>$kapiReleaseVersion</string>
</dict>
</plist>
''');
}

void main() {
  group('KapiReleaseVersion parsing and comparison', () {
    test('orders upstream, -kapi.N, and +build numerically', () {
      final vBase = KapiReleaseVersion.tryParse('1.5.3')!;
      final vKapi7 = KapiReleaseVersion.tryParse('1.5.3-kapi.7')!;
      final vKapi8 = KapiReleaseVersion.tryParse('v1.5.3-kapi.8')!;
      final vKapi10 = KapiReleaseVersion.tryParse('1.5.3-kapi.10')!;
      final vNext = KapiReleaseVersion.tryParse('1.5.4')!;

      expect(vBase < vKapi7, isTrue);
      expect(vKapi7 < vKapi8, isTrue);
      expect(vKapi8 < vKapi10, isTrue);
      expect(vKapi10 < vNext, isTrue);
      expect(vKapi8.raw, '1.5.3-kapi.8');

      final vBuild225 = KapiReleaseVersion.tryParse('1.5.3+225')!;
      final vBuild226 = KapiReleaseVersion.tryParse('1.5.3+226')!;
      expect(vBase < vBuild225, isTrue);
      expect(vBuild225 < vBuild226, isTrue);
      expect(vBuild226 < vNext, isTrue);
    });

    test('fails closed on malformed version strings', () {
      for (final bad in const [
        '',
        '  ',
        'latest',
        '1.5',
        '1.5.3-beta.1',
        '1.5.3-kapi.',
        '1.5.3;rm -rf /',
        '1.5.3+abc',
      ]) {
        expect(KapiReleaseVersion.tryParse(bad), isNull, reason: 'input: $bad');
      }
    });
  });

  group('parseKapiUpdateManifest security validation', () {
    test('parses valid macOS manifest and pins HTTPS origin', () {
      final entry = parseKapiUpdateManifest(
        _sampleManifest(
          minVersion: '1.5.3-kapi.8',
          releaseNotes: '  修复横屏退出与自动更新  ',
        ),
        platform: KapiUpdatePlatform.macos,
      );
      expect(entry, isNotNull);
      expect(entry!.version, '1.5.3-kapi.8');
      expect(entry.minVersion, '1.5.3-kapi.8');
      expect(entry.releaseNotes, '修复横屏退出与自动更新');
      expect(
        entry.downloadUri.toString(),
        'https://123.kapi.work/downloads/kapidesk/releases/1.5.3-kapi.8/kapidesk-1.5.3-kapi.8-aarch64.dmg',
      );
      expect(entry.sha256, _kValidSha);
    });

    test('rejects invalid DMG paths, SHA-256, size, and signing identity', () {
      expect(
        parseKapiUpdateManifest(
          _sampleManifest(dmgUrl: '/downloads/kapidesk/../evil.dmg'),
          platform: KapiUpdatePlatform.macos,
        ),
        isNull,
      );
      expect(
        parseKapiUpdateManifest(
          _sampleManifest(dmgUrl: 'https://evil.example/a.dmg'),
          platform: KapiUpdatePlatform.macos,
        ),
        isNull,
      );
      expect(
        parseKapiUpdateManifest(
          _sampleManifest(dmgUrl: '/downloads/kapidesk/releases/a.sh'),
          platform: KapiUpdatePlatform.macos,
        ),
        isNull,
      );
      expect(
        parseKapiUpdateManifest(
          _sampleManifest(sha256: 'not-a-sha'),
          platform: KapiUpdatePlatform.macos,
        ),
        isNull,
      );
      expect(
        parseKapiUpdateManifest(
          _sampleManifest(size: kKapiMaxDmgBytes + 1),
          platform: KapiUpdatePlatform.macos,
        ),
        isNull,
      );
      expect(
        parseKapiUpdateManifest(
          _sampleManifest(bundleId: 'com.evil.app'),
          platform: KapiUpdatePlatform.macos,
        ),
        isNull,
      );
      expect(
        parseKapiUpdateManifest(
          _sampleManifest(teamId: 'EVILTEAM99'),
          platform: KapiUpdatePlatform.macos,
        ),
        isNull,
      );
      // Malformed minVersion must fail closed (NB3).
      expect(
        parseKapiUpdateManifest(
          _sampleManifest(minVersion: 'not-a-version'),
          platform: KapiUpdatePlatform.macos,
        ),
        isNull,
      );
      expect(kKapiMacCodesignRequirement.startsWith('='), isTrue);
    });

    test('enforces strict mobile host, scheme, and port allowlists', () {
      final androidOk = parseKapiUpdateManifest(
        _sampleManifest(mobile: {
          'android': {
            'version': '1.5.3+226',
            'minVersion': '1.5.3+225',
            'downloadUrl': 'https://pkgm.kapi.work/apps/kapidesk',
          },
        }),
        platform: KapiUpdatePlatform.android,
      );
      expect(androidOk, isNotNull);
      expect(androidOk!.version, '1.5.3+226');

      expect(
        parseKapiUpdateManifest(
          _sampleManifest(mobile: {
            'android': {
              'version': '1.5.3+226',
              'downloadUrl': 'https://pkgm.kapi.work:8443/apps/kapidesk',
            },
          }),
          platform: KapiUpdatePlatform.android,
        ),
        isNull,
      );
      expect(
        parseKapiUpdateManifest(
          _sampleManifest(mobile: {
            'android': {
              'version': '1.5.3+226',
              'downloadUrl': 'https://evil.example/kapidesk.apk',
            },
          }),
          platform: KapiUpdatePlatform.android,
        ),
        isNull,
      );
      expect(
        parseKapiUpdateManifest(
          _sampleManifest(mobile: {
            'android': {
              'version': '1.5.3+226',
              'downloadUrl': 'http://pkgm.kapi.work/apps/kapidesk',
            },
          }),
          platform: KapiUpdatePlatform.android,
        ),
        isNull,
      );

      final iosOk = parseKapiUpdateManifest(
        _sampleManifest(mobile: {
          'ios': {
            'version': '1.5.3+226',
            'downloadUrl': 'https://testflight.apple.com/join/abc123',
          },
        }),
        platform: KapiUpdatePlatform.ios,
      );
      expect(iosOk, isNotNull);

      final iosItms = parseKapiUpdateManifest(
        _sampleManifest(mobile: {
          'ios': {
            'version': '1.5.3+226',
            'downloadUrl': 'itms-beta://testflight.apple.com/v1/app/123',
          },
        }),
        platform: KapiUpdatePlatform.ios,
      );
      expect(iosItms, isNotNull);

      expect(
        parseKapiUpdateManifest(
          _sampleManifest(mobile: {
            'ios': {
              'version': '1.5.3+226',
              'downloadUrl': 'https://user:pass@testflight.apple.com/join/abc',
            },
          }),
          platform: KapiUpdatePlatform.ios,
        ),
        isNull,
      );
    });

    test('truncates oversized release notes safely', () {
      final longNotes = 'A' * (kKapiMaxReleaseNotesChars + 100);
      final entry = parseKapiUpdateManifest(
        _sampleManifest(releaseNotes: longNotes),
        platform: KapiUpdatePlatform.macos,
      );
      expect(entry!.releaseNotes!.length, kKapiMaxReleaseNotesChars);
      expect(entry.releaseNotes!.endsWith('…'), isTrue);
    });
  });

  group('evaluateKapiUpdatePolicy', () {
    test('returns upToDate (with null remote), optionalUpdate, and forceUpdate',
        () {
      final optionalEntry = parseKapiUpdateManifest(
        _sampleManifest(version: '1.5.3-kapi.8'),
        platform: KapiUpdatePlatform.macos,
      )!;
      final upToDate = evaluateKapiUpdatePolicy(
        currentVersion: '1.5.3-kapi.8',
        remote: optionalEntry,
      );
      expect(upToDate.action, KapiUpdateAction.upToDate);
      expect(upToDate.remote, isNull);

      expect(
        evaluateKapiUpdatePolicy(
          currentVersion: '1.5.3-kapi.7',
          remote: optionalEntry,
        ).action,
        KapiUpdateAction.optionalUpdate,
      );

      final forceEntry = parseKapiUpdateManifest(
        _sampleManifest(
          version: '1.5.3-kapi.9',
          minVersion: '1.5.3-kapi.8',
        ),
        platform: KapiUpdatePlatform.macos,
      )!;
      expect(
        evaluateKapiUpdatePolicy(
          currentVersion: '1.5.3-kapi.7',
          remote: forceEntry,
        ).action,
        KapiUpdateAction.forceUpdate,
      );
      expect(
        evaluateKapiUpdatePolicy(
          currentVersion: '1.5.3-kapi.8',
          remote: forceEntry,
        ).action,
        KapiUpdateAction.optionalUpdate,
      );
    });

    test('prevents infinite force-update loop when minVersion > latest', () {
      final brokenManifest = parseKapiUpdateManifest(
        _sampleManifest(
          version: '1.5.3-kapi.8',
          minVersion: '1.5.3-kapi.9',
        ),
        platform: KapiUpdatePlatform.macos,
      )!;
      final eval = evaluateKapiUpdatePolicy(
        currentVersion: '1.5.3-kapi.7',
        remote: brokenManifest,
      );
      expect(eval.action, KapiUpdateAction.optionalUpdate);
    });

    test('handles Android --split-per-abi (+2000) versionCode compatibility accurately',
        () {
      final androidSplit2233 = parseKapiUpdateManifest(
        _sampleManifest(mobile: {
          'android': {
            'version': '1.5.3+2233',
            'minVersion': '1.5.3+2233',
            'downloadUrl':
                'https://pkgm.kapi.work/s/a/4-G35o81GGelH4AaxNolRD82iOeB7lYXwrTOgvsf13o',
          },
        }),
        platform: KapiUpdatePlatform.android,
      )!;

      // Installed split arm64 1.5.3+2230 (< 2233) -> forceUpdate.
      expect(
        evaluateKapiUpdatePolicy(
          currentVersion: '1.5.3+2230',
          remote: androidSplit2233,
        ).action,
        KapiUpdateAction.forceUpdate,
      );
      // Installed split arm64 1.5.3+2233 == 2233 -> upToDate.
      expect(
        evaluateKapiUpdatePolicy(
          currentVersion: '1.5.3+2233',
          remote: androidSplit2233,
        ).action,
        KapiUpdateAction.upToDate,
      );
      // Installed universal/debug 1.5.3+233 vs split 1.5.3+2233 -> upToDate (no loop).
      expect(
        evaluateKapiUpdatePolicy(
          currentVersion: '1.5.3+233',
          remote: androidSplit2233,
        ).action,
        KapiUpdateAction.upToDate,
      );
      // Installed universal/debug 1.5.3+230 vs split 1.5.3+2233 -> forceUpdate.
      expect(
        evaluateKapiUpdatePolicy(
          currentVersion: '1.5.3+230',
          remote: androidSplit2233,
        ).action,
        KapiUpdateAction.forceUpdate,
      );

      // Split arm64 1.5.3+2233 vs manifest accidentally using logical 1.5.3+236 -> optionalUpdate.
      final androidLogical236 = parseKapiUpdateManifest(
        _sampleManifest(mobile: {
          'android': {
            'version': '1.5.3+236',
            'downloadUrl': 'https://pkgm.kapi.work/s/a/tok',
          },
        }),
        platform: KapiUpdatePlatform.android,
      )!;
      expect(
        evaluateKapiUpdatePolicy(
          currentVersion: '1.5.3+2233',
          remote: androidLogical236,
        ).action,
        KapiUpdateAction.optionalUpdate,
      );
      expect(
        evaluateKapiUpdatePolicy(
          currentVersion: '1.5.3+2236',
          remote: androidLogical236,
        ).action,
        KapiUpdateAction.upToDate,
      );

      // Non-split monotonic transition 999 -> 1001 stays strictly ordered.
      expect(
        compareKapiVersionsForPlatform(
          KapiReleaseVersion.tryParse('1.5.3+999')!,
          KapiReleaseVersion.tryParse('1.5.3+1001')!,
          platform: KapiUpdatePlatform.android,
        ),
        lessThan(0),
      );

      // iOS does NOT apply Android ABI split normalization.
      final ios236 = parseKapiUpdateManifest(
        _sampleManifest(mobile: {
          'ios': {
            'version': '1.5.3+236',
            'minVersion': '1.5.3+233',
            'downloadUrl': 'itms-beta://',
          },
        }),
        platform: KapiUpdatePlatform.ios,
      )!;
      expect(
        evaluateKapiUpdatePolicy(
          currentVersion: '1.5.3+230',
          remote: ios236,
        ).action,
        KapiUpdateAction.forceUpdate,
      );
      expect(
        evaluateKapiUpdatePolicy(
          currentVersion: '1.5.3+233',
          remote: ios236,
        ).action,
        KapiUpdateAction.optionalUpdate,
      );
      expect(
        evaluateKapiUpdatePolicy(
          currentVersion: '1.5.3+236',
          remote: ios236,
        ).action,
        KapiUpdateAction.upToDate,
      );
    });
  });

  group('Info.plist parsing & safe target checks', () {
    test('prefers KapiReleaseVersion and fails closed if malformed', () {
      const validXml = '''
<plist version="1.0"><dict>
  <key>CFBundleShortVersionString</key><string>1.5.3</string>
  <key>KapiReleaseVersion</key><string>1.5.3-kapi.8</string>
</dict></plist>
''';
      expect(parseKapiVersionFromInfoPlistXml(validXml), '1.5.3-kapi.8');

      const corruptKapiXml = '''
<plist version="1.0"><dict>
  <key>CFBundleShortVersionString</key><string>1.5.3</string>
  <key>KapiReleaseVersion</key><string>not-a-version</string>
</dict></plist>
''';
      expect(parseKapiVersionFromInfoPlistXml(corruptKapiXml), isNull);
    });

    test('validates direct Applications app bundle and rejects symlinks', () {
      expect(
        isSafeMacSelfReplaceTarget(
          '/Applications/KapiDesk.app',
          homeDir: '/Users/alice',
          isSymlinkCheck: (_) => false,
        ),
        isTrue,
      );
      expect(
        isSafeMacSelfReplaceTarget(
          '/Users/alice/Applications/KapiDesk.app',
          homeDir: '/Users/alice',
          isSymlinkCheck: (_) => false,
        ),
        isTrue,
      );
      expect(
        isSafeMacSelfReplaceTarget(
          '/Applications/KapiDesk.app',
          homeDir: '/Users/alice',
          isSymlinkCheck: (_) => true,
        ),
        isFalse,
      );
      expect(
        isSafeMacSelfReplaceTarget(
          '/Volumes/KapiDesk/KapiDesk.app',
          homeDir: '/Users/alice',
          isSymlinkCheck: (_) => false,
        ),
        isFalse,
      );
      expect(
        isSafeMacSelfReplaceTarget(
          '/Applications/Nested/KapiDesk.app',
          homeDir: '/Users/alice',
          isSymlinkCheck: (_) => false,
        ),
        isFalse,
      );
    });
  });

  group('KapiMacSelfUpdater verification pipeline', () {
    late Directory sandbox;

    setUp(() {
      sandbox = Directory.systemTemp.createTempSync('kapi-updater-test-');
    });

    tearDown(() {
      if (sandbox.existsSync()) {
        sandbox.deleteSync(recursive: true);
      }
    });

    test('rejects downgrade or same-version install before downloading (B4)',
        () async {
      final entry = parseKapiUpdateManifest(
        _sampleManifest(version: '1.5.3-kapi.7', sha256: _kValidSha),
        platform: KapiUpdatePlatform.macos,
      )!;
      var downloaded = false;
      final updater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          downloaded = true;
        },
      );

      await expectLater(
        () => updater.downloadVerifyAndInstall(
          entry: entry,
          currentVersion: '1.5.3-kapi.8',
          onProgress: (_) {},
          onCancelHook: (_) {},
        ),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('non-monotonic'),
        )),
      );
      expect(downloaded, isFalse);
    });

    test('rejects SHA-256 mismatch and cleans temp files', () async {
      final entry = parseKapiUpdateManifest(
        _sampleManifest(version: '1.5.3-kapi.8', sha256: _kValidSha),
        platform: KapiUpdatePlatform.macos,
      )!;
      final updater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          await destination.writeAsBytes(const [1, 2, 3]);
          onProgress(1.0);
        },
        runProcess: (exe, args) async {
          if (exe == '/usr/bin/shasum') {
            return ProcessResult(0, 0, '${'0' * 64}  file.dmg\n', '');
          }
          return ProcessResult(0, 0, '', '');
        },
      );

      await expectLater(
        () => updater.downloadVerifyAndInstall(
          entry: entry,
          currentVersion: '1.5.3-kapi.7',
          onProgress: (_) {},
          onCancelHook: (_) {},
        ),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('SHA-256 mismatch'),
        )),
      );
      expect(sandbox.listSync(), isEmpty);
    });

    test('rejects bad TeamIdentifier and always detaches DMG with -force fallback',
        () async {
      final entry = parseKapiUpdateManifest(
        _sampleManifest(version: '1.5.3-kapi.8', sha256: _kValidSha),
        platform: KapiUpdatePlatform.macos,
      )!;
      var forceDetached = false;

      final updater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          await destination.writeAsBytes(const [1, 2, 3]);
        },
        runProcess: (exe, args) async {
          if (exe == '/usr/bin/shasum') {
            return ProcessResult(0, 0, '$_kValidSha  file.dmg\n', '');
          }
          if (exe == '/usr/bin/hdiutil' && args.first == 'attach') {
            final mountIdx = args.indexOf('-mountpoint') + 1;
            _writeInfoPlist(
              p.join(args[mountIdx], 'KapiDesk.app'),
              '1.5.3-kapi.8',
            );
            return ProcessResult(0, 0, '', '');
          }
          if (exe == '/usr/bin/hdiutil' && args.first == 'detach') {
            if (!args.contains('-force')) {
              return ProcessResult(0, 16, '', 'Resource busy');
            }
            forceDetached = true;
            return ProcessResult(0, 0, '', '');
          }
          if (exe == '/usr/bin/codesign' && args.contains('--verify')) {
            expect(args, contains('-R'));
            expect(args, contains(kKapiMacCodesignRequirement));
            return ProcessResult(0, 0, '', '');
          }
          if (exe == '/usr/bin/codesign' && args.contains('-dv')) {
            return ProcessResult(
              0,
              0,
              '',
              'Identifier=work.kapi.kapidesk\nTeamIdentifier=EVIL999999\n',
            );
          }
          return ProcessResult(0, 0, '', '');
        },
      );

      await expectLater(
        () => updater.downloadVerifyAndInstall(
          entry: entry,
          currentVersion: '1.5.3-kapi.7',
          onProgress: (_) {},
          onCancelHook: (_) {},
        ),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('TeamIdentifier'),
        )),
      );
      expect(forceDetached, isTrue);
      expect(sandbox.listSync(), isEmpty);
    });

    test('rejects symlink KapiDesk.app inside mounted DMG', () async {
      final entry = parseKapiUpdateManifest(
        _sampleManifest(version: '1.5.3-kapi.8', sha256: _kValidSha),
        platform: KapiUpdatePlatform.macos,
      )!;
      var detached = false;
      final dummyTarget = Directory(p.join(sandbox.path, 'real_target'))
        ..createSync();

      final updater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          await destination.writeAsBytes(const [1, 2, 3]);
        },
        runProcess: (exe, args) async {
          if (exe == '/usr/bin/shasum') {
            return ProcessResult(0, 0, '$_kValidSha  file.dmg\n', '');
          }
          if (exe == '/usr/bin/hdiutil' && args.first == 'attach') {
            final mountIdx = args.indexOf('-mountpoint') + 1;
            Link(p.join(args[mountIdx], 'KapiDesk.app'))
                .createSync(dummyTarget.path);
            return ProcessResult(0, 0, '', '');
          }
          if (exe == '/usr/bin/hdiutil' && args.first == 'detach') {
            detached = true;
            return ProcessResult(0, 0, '', '');
          }
          return ProcessResult(0, 0, '', '');
        },
      );

      await expectLater(
        () => updater.downloadVerifyAndInstall(
          entry: entry,
          currentVersion: '1.5.3-kapi.7',
          onProgress: (_) {},
          onCancelHook: (_) {},
        ),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('valid KapiDesk.app directory'),
        )),
      );
      expect(detached, isTrue);
    });

    test('uses privileged osascript swap when LaunchDaemon is installed (B2)',
        () async {
      final fakeHome = Directory(p.join(sandbox.path, 'home'))..createSync();
      final userApps = Directory(p.join(fakeHome.path, 'Applications'))
        ..createSync();
      final installedApp = Directory(p.join(userApps.path, 'KapiDesk.app'))
        ..createSync();
      _writeInfoPlist(installedApp.path, '1.5.3-kapi.7');
      final fakeDaemonPlist =
          File(p.join(sandbox.path, 'com.carriez.RustDesk_service.plist'))
            ..writeAsStringSync('<plist/>');

      final entry = parseKapiUpdateManifest(
        _sampleManifest(version: '1.5.3-kapi.8', sha256: _kValidSha),
        platform: KapiUpdatePlatform.macos,
      )!;

      List<String>? osascriptArgs;
      List<String>? relaunchArgs;
      final callOrder = <String>[];
      var pendingExistedDuringOsascript = false;
      var dittoCalled = false;
      int? exitedCode;

      final updater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        homeDir: () => fakeHome.path,
        currentPid: () => 4242,
        launchDaemonPlistPath: fakeDaemonPlist.path,
        resolvedExecutable: () =>
            p.join(installedApp.path, 'Contents', 'MacOS', 'RustDesk'),
        exitApp: (code) => exitedCode = code,
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          await destination.writeAsBytes(const [1, 2, 3, 4]);
          onProgress(1.0);
        },
        runProcess: (exe, args) async {
          if (exe == '/usr/bin/shasum') {
            return ProcessResult(0, 0, '$_kValidSha  file.dmg\n', '');
          }
          if (exe == '/usr/bin/id') {
            return ProcessResult(0, 0, '501\n', '');
          }
          if (exe == '/usr/bin/ditto') {
            dittoCalled = true;
            return ProcessResult(0, 0, '', '');
          }
          if (exe == '/usr/bin/hdiutil' && args.first == 'attach') {
            final mountIdx = args.indexOf('-mountpoint') + 1;
            _writeInfoPlist(
              p.join(args[mountIdx], 'KapiDesk.app'),
              '1.5.3-kapi.8',
            );
            return ProcessResult(0, 0, '', '');
          }
          if (exe == '/usr/bin/codesign' && args.contains('-dv')) {
            return ProcessResult(
              0,
              0,
              '',
              'Identifier=work.kapi.kapidesk\nTeamIdentifier=Q269N74457\n',
            );
          }
          if (exe == '/usr/bin/osascript') {
            callOrder.add('osascript');
            osascriptArgs = List<String>.from(args);
            if (relaunchArgs != null && relaunchArgs!.length > 6) {
              pendingExistedDuringOsascript = File(relaunchArgs![6]).existsSync();
            }
            return ProcessResult(0, 0, '', '');
          }
          return ProcessResult(0, 0, '', '');
        },
        startDetached: (exe, args) async {
          callOrder.add('startDetached');
          relaunchArgs = List<String>.from(args);
          return Process.start('/usr/bin/true', const []);
        },
      );

      final outcome = await updater.downloadVerifyAndInstall(
        entry: entry,
        currentVersion: '1.5.3-kapi.7',
        onProgress: (_) {},
        onCancelHook: (_) {},
      );

      expect(outcome, KapiMacInstallOutcome.restartingIntoUpdatedApp);
      expect(dittoCalled, isFalse); // Must NEVER run unprivileged ditto!
      expect(osascriptArgs, isNotNull);
      expect(osascriptArgs![1], contains('chown -R root:wheel'));
      expect(osascriptArgs![1], contains('chmod -R go-w'));
      expect(osascriptArgs![1], contains('/private/tmp/.kapidesk-update-root.XXXXXX'));
      expect(osascriptArgs![1], contains(r'STAGING=\"$VDIR/KapiDesk.app\"'));
      expect(osascriptArgs![1], contains(r'BACKUP=\"$VDIR/backup.app\"'));
      expect(osascriptArgs![1], contains(r'codesign --verify --deep --strict -R \"$REQ\" \"$TARGET\"'));
      expect(osascriptArgs![1], isNot(contains('unload -w')));
      expect(osascriptArgs![1], contains('asuser'));
      expect(
        osascriptArgs![1],
        contains(r'if [ \"$DAEMON_WAS\" -eq 1 ] && [ -f \"$DAEMON_PLIST\" ]'),
      );
      expect(
        osascriptArgs![1],
        contains('if ! /bin/launchctl print system/com.carriez.RustDesk_service'),
      );
      expect(
        osascriptArgs![1],
        contains('/Library/LaunchAgents/com.carriez.RustDesk_server.plist'),
      );
      expect(
        osascriptArgs![1],
        contains('/Library/LaunchDaemons/com.carriez.RustDesk_service.plist'),
      );
      expect(osascriptArgs![1], contains('NFSHomeDirectory'));
      expect(osascriptArgs![1], contains('stop_bg_procs'));
      expect(osascriptArgs![1], contains('--(server|media-worker|tray|cm)'));
      expect(osascriptArgs![1], contains('kapidesk-daemon'));
      expect(osascriptArgs![1], contains('--write-plists'));
      expect(osascriptArgs![1], contains('work.kapi.kapidesk.tray'));
      if (Platform.isMacOS) {
        final inspectScript = osascriptArgs![1].replaceFirst(
          RegExp(r'do shell script shCmd.*'),
          'return shCmd',
        );
        final rendered = await Process.run('/usr/bin/osascript', [
          '-e',
          inspectScript,
          '--',
          '/tmp/fake.dmg',
          _kValidSha,
          installedApp.path,
          kKapiMacCodesignRequirement,
          '1.5.3-kapi.8',
          '501',
        ]);
        expect(
          rendered.exitCode,
          0,
          reason: 'AppleScript compile/render failed: ${rendered.stderr}',
        );
        final shellText = rendered.stdout.toString();
        expect(shellText, contains('stop_bg_procs'));
        expect(shellText, contains('NFSHomeDirectory'));
        final syntaxCheck = await Process.run('/bin/sh', ['-n', '-c', shellText]);
        expect(
          syntaxCheck.exitCode,
          0,
          reason: 'Rendered privileged shell syntax error: ${syntaxCheck.stderr}',
        );
      }
      expect(osascriptArgs![4], _kValidSha);
      expect(osascriptArgs![5], installedApp.path);
      expect(osascriptArgs![6], kKapiMacCodesignRequirement);
      expect(osascriptArgs![7], '1.5.3-kapi.8');
      expect(osascriptArgs![8], '501');
      expect(callOrder, ['startDetached', 'osascript']);
      expect(pendingExistedDuringOsascript, isTrue);
      expect(relaunchArgs, isNotNull);
      expect(relaunchArgs![3], '4242');
      expect(relaunchArgs![4], installedApp.path);
      expect(relaunchArgs![5], '1.5.3-kapi.8');
      expect(relaunchArgs![6], endsWith('swap.pending'));
      expect(File(relaunchArgs![6]).existsSync(), isTrue);
      expect(File(osascriptArgs![3]).existsSync(), isFalse); // DMG freed immediately
      expect(exitedCode, 0);
    });

    test('uses unprivileged swap with /Library/LaunchAgents only for user-owned bundle (B1)',
        () async {
      final fakeHome = Directory(p.join(sandbox.path, 'home'))..createSync();
      final userApps = Directory(p.join(fakeHome.path, 'Applications'))
        ..createSync();
      final installedApp = Directory(p.join(userApps.path, 'KapiDesk.app'))
        ..createSync();
      _writeInfoPlist(installedApp.path, '1.5.3-kapi.7');

      final entry = parseKapiUpdateManifest(
        _sampleManifest(version: '1.5.3-kapi.8', sha256: _kValidSha),
        platform: KapiUpdatePlatform.macos,
      )!;

      final phases = <KapiUpdateInstallPhase>[];
      List<String>? swapArgs;
      int? exitedCode;

      final updater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        homeDir: () => fakeHome.path,
        currentPid: () => 4242,
        launchDaemonPlistPath: p.join(sandbox.path, 'nonexistent-daemon.plist'),
        resolvedExecutable: () =>
            p.join(installedApp.path, 'Contents', 'MacOS', 'RustDesk'),
        exitApp: (code) => exitedCode = code,
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          await destination.writeAsBytes(const [1, 2, 3, 4]);
          onProgress(0.5);
          onProgress(1.0);
        },
        runProcess: (exe, args) async {
          if (exe == '/usr/bin/shasum') {
            return ProcessResult(0, 0, '$_kValidSha  file.dmg\n', '');
          }
          if (exe == '/usr/bin/id') {
            return ProcessResult(0, 0, '501\n', '');
          }
          if (exe == '/usr/bin/stat') {
            return ProcessResult(0, 0, '501\n', '');
          }
          if (exe == '/usr/bin/hdiutil' && args.first == 'attach') {
            final mountIdx = args.indexOf('-mountpoint') + 1;
            _writeInfoPlist(
              p.join(args[mountIdx], 'KapiDesk.app'),
              '1.5.3-kapi.8',
            );
            return ProcessResult(0, 0, '', '');
          }
          if (exe == '/usr/bin/codesign' && args.contains('-dv')) {
            return ProcessResult(
              0,
              0,
              '',
              'Identifier=work.kapi.kapidesk\nTeamIdentifier=Q269N74457\n',
            );
          }
          if (exe == '/usr/bin/ditto') {
            _writeInfoPlist(args[1], '1.5.3-kapi.8');
            return ProcessResult(0, 0, '', '');
          }
          return ProcessResult(0, 0, '', '');
        },
        startDetached: (exe, args) async {
          expect(exe, '/bin/sh');
          swapArgs = List<String>.from(args);
          return Process.start('/usr/bin/true', const []);
        },
      );

      final outcome = await updater.downloadVerifyAndInstall(
        entry: entry,
        currentVersion: '1.5.3-kapi.7',
        onProgress: (prog) => phases.add(prog.phase),
        onCancelHook: (_) {},
      );

      expect(outcome, KapiMacInstallOutcome.restartingIntoUpdatedApp);
      expect(exitedCode, 0);
      expect(
        phases,
        containsAllInOrder([
          KapiUpdateInstallPhase.downloading,
          KapiUpdateInstallPhase.verifying,
          KapiUpdateInstallPhase.installing,
          KapiUpdateInstallPhase.restarting,
        ]),
      );
      expect(swapArgs, isNotNull);
      // Script checks system /Library/LaunchAgents first and guards ${HOME:-}.
      expect(
        swapArgs![1],
        contains('/Library/LaunchAgents/com.carriez.RustDesk_server.plist'),
      );
      expect(swapArgs![1], contains(r'${HOME:-}'));
      // Checks for an already-running non-helper GUI process before deciding
      // whether to activate existing GUI (`open -a`) or spawn a fresh GUI
      // instance (`open -n -a`) when only LaunchAgent `--server` occupies the
      // bundle identifier. Always waits for server IPC first.
      expect(swapArgs![1], contains('GUI_PID='));
      expect(swapArgs![1], contains('/usr/bin/open -a'));
      expect(swapArgs![1], contains('/usr/bin/open -n -a'));
      expect(swapArgs![1], contains('/tmp/RustDesk-\${UID_NUM}/ipc'));
      expect(swapArgs![1], contains('/tmp/RustDesk-\${UID_NUM}/ipc.pid'));
      expect(swapArgs![1], contains(r'"$AGENT_PID"'));
      expect(swapArgs![1], contains('stop_target_procs'));
      expect(swapArgs![1], contains('/bin/launchctl enable'));
      if (Platform.isMacOS) {
        final syntaxCheck = await Process.run('/bin/sh', ['-n', '-c', swapArgs![1]]);
        expect(syntaxCheck.exitCode, 0, reason: syntaxCheck.stderr.toString());
      }
      expect(swapArgs![1], isNot(contains(installedApp.path)));
      expect(swapArgs![2], '_');
      expect(swapArgs![3], '4242');
      expect(swapArgs![4], installedApp.path);
      expect(
        swapArgs![5],
        startsWith(p.join(userApps.path, '.KapiDesk.app.new.')),
      );
      expect(
        swapArgs![6],
        startsWith(p.join(userApps.path, '.KapiDesk.app.bak.')),
      );
    });

    test('throws and cleans workDir if manual DMG /usr/bin/open fails (B3)',
        () async {
      final entry = parseKapiUpdateManifest(
        _sampleManifest(version: '1.5.3-kapi.8', sha256: _kValidSha),
        platform: KapiUpdatePlatform.macos,
      )!;

      final updater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        resolvedExecutable: () =>
            '/Volumes/KapiDesk/KapiDesk.app/Contents/MacOS/RustDesk',
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          await destination.writeAsBytes(const [7, 8, 9]);
        },
        runProcess: (exe, args) async {
          if (exe == '/usr/bin/shasum') {
            return ProcessResult(0, 0, '$_kValidSha  file.dmg\n', '');
          }
          if (exe == '/usr/bin/hdiutil' && args.first == 'attach') {
            final mountIdx = args.indexOf('-mountpoint') + 1;
            _writeInfoPlist(
              p.join(args[mountIdx], 'KapiDesk.app'),
              '1.5.3-kapi.8',
            );
            return ProcessResult(0, 0, '', '');
          }
          if (exe == '/usr/bin/codesign' && args.contains('-dv')) {
            return ProcessResult(
              0,
              0,
              '',
              'Identifier=work.kapi.kapidesk\nTeamIdentifier=Q269N74457\n',
            );
          }
          if (exe == '/usr/bin/open') {
            return ProcessResult(0, 1, '', 'LSOpenURLsWithRole failed');
          }
          return ProcessResult(0, 0, '', '');
        },
      );

      await expectLater(
        () => updater.downloadVerifyAndInstall(
          entry: entry,
          currentVersion: '1.5.3-kapi.7',
          onProgress: (_) {},
          onCancelHook: (_) {},
        ),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('Failed to open verified DMG'),
        )),
      );
      expect(sandbox.listSync(), isEmpty);
    });

    test('falls back to opening verified DMG when running outside Applications',
        () async {
      final entry = parseKapiUpdateManifest(
        _sampleManifest(version: '1.5.3-kapi.8', sha256: _kValidSha),
        platform: KapiUpdatePlatform.macos,
      )!;
      String? openedDmgPath;

      final updater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        resolvedExecutable: () =>
            '/Volumes/KapiDesk/KapiDesk.app/Contents/MacOS/RustDesk',
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          await destination.writeAsBytes(const [7, 8, 9]);
        },
        runProcess: (exe, args) async {
          if (exe == '/usr/bin/shasum') {
            return ProcessResult(0, 0, '$_kValidSha  file.dmg\n', '');
          }
          if (exe == '/usr/bin/hdiutil' && args.first == 'attach') {
            final mountIdx = args.indexOf('-mountpoint') + 1;
            _writeInfoPlist(
              p.join(args[mountIdx], 'KapiDesk.app'),
              '1.5.3-kapi.8',
            );
            return ProcessResult(0, 0, '', '');
          }
          if (exe == '/usr/bin/codesign' && args.contains('-dv')) {
            return ProcessResult(
              0,
              0,
              '',
              'Identifier=work.kapi.kapidesk\nTeamIdentifier=Q269N74457\n',
            );
          }
          if (exe == '/usr/bin/open') {
            openedDmgPath = args.first;
            return ProcessResult(0, 0, '', '');
          }
          return ProcessResult(0, 0, '', '');
        },
      );

      final outcome = await updater.downloadVerifyAndInstall(
        entry: entry,
        currentVersion: '1.5.3-kapi.7',
        onProgress: (_) {},
        onCancelHook: (_) {},
      );

      expect(outcome, KapiMacInstallOutcome.openedVerifiedDmgForManualDrag);
      expect(openedDmgPath, isNotNull);
      expect(File(openedDmgPath!).existsSync(), isTrue);
    });

    test('returns cancelled cleanly when user cancels mid-download', () async {
      final entry = parseKapiUpdateManifest(
        _sampleManifest(version: '1.5.3-kapi.8', sha256: _kValidSha),
        platform: KapiUpdatePlatform.macos,
      )!;
      final downloadBlocker = Completer<void>();
      VoidCallback? cancelHook;

      final updater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          onCancelHook(() {
            if (!downloadBlocker.isCompleted) {
              downloadBlocker.completeError(const SocketException('aborted'));
            }
          });
          await downloadBlocker.future;
        },
      );

      final future = updater.downloadVerifyAndInstall(
        entry: entry,
        currentVersion: '1.5.3-kapi.7',
        onProgress: (_) {},
        onCancelHook: (hook) => cancelHook = hook,
      );
      await Future<void>.delayed(Duration.zero);
      cancelHook?.call();
      expect(await future, KapiMacInstallOutcome.cancelled);
    });
  });

  group('KapiAppUpdateController state machine', () {
    test('handles dismiss, force gate, corrupt manifest preservation (B9), and safe dispose (B10)',
        () async {
      var now = DateTime(2026, 12, 10, 12, 0);
      Map<String, dynamic>? payload = _sampleManifest(version: '1.5.3-kapi.8');
      var shouldThrow = false;
      var fetchCalls = 0;

      final controller = KapiAppUpdateController(
        autoCheckEnabled: true,
        platformProvider: () => KapiUpdatePlatform.macos,
        resolveCurrentVersion: () async => '1.5.3-kapi.7',
        now: () => now,
        fetchManifest: (_) async {
          fetchCalls++;
          if (shouldThrow) throw const SocketException('offline');
          return payload;
        },
      );

      // 1. Optional update appears and can be dismissed.
      await controller.checkNow();
      expect(controller.action, KapiUpdateAction.optionalUpdate);
      expect(controller.shouldShowSoftBanner, isTrue);
      expect(controller.lastCheckFailed, isFalse);

      controller.dismissOptionalUpdate();
      expect(controller.shouldShowSoftBanner, isFalse);

      // 2. Resume within debounce gap does NOT refetch.
      now = now.add(const Duration(minutes: 2));
      controller.checkOnResume();
      await Future<void>.delayed(Duration.zero);
      expect(fetchCalls, 1);

      // 3. Escalate to forceUpdate -> non-dismissible!
      payload = _sampleManifest(
        version: '1.5.3-kapi.8',
        minVersion: '1.5.3-kapi.8',
      );
      await controller.checkNow();
      expect(controller.shouldShowForceModal, isTrue);
      controller.dismissOptionalUpdate();
      expect(controller.shouldShowForceModal, isTrue);

      // 4. Corrupt/rejected manifest sets lastCheckFailed and preserves forceUpdate (B9)!
      payload = <String, dynamic>{'version': '1.5.3-kapi.9', 'dmg': {}};
      await controller.checkNow(userInitiated: true);
      expect(controller.lastCheckFailed, isTrue);
      expect(controller.shouldShowForceModal, isTrue);

      // 5. Network error keeps lastCheckFailed and preserves forceUpdate.
      shouldThrow = true;
      await controller.checkNow(userInitiated: true);
      expect(controller.lastCheckFailed, isTrue);
      expect(controller.shouldShowForceModal, isTrue);

      // 6. Disposing while a check is pending never throws notifyListeners-after-dispose (B10).
      final slowCompleter = Completer<Map<String, dynamic>?>();
      final disposable = KapiAppUpdateController(
        autoCheckEnabled: false,
        platformProvider: () => KapiUpdatePlatform.macos,
        resolveCurrentVersion: () async => '1.5.3-kapi.7',
        fetchManifest: (_) => slowCompleter.future,
      );
      final pending = disposable.checkNow();
      disposable.dispose();
      slowCompleter.complete(_sampleManifest(version: '1.5.3-kapi.8'));
      await pending;
    });

    test('cancelActiveInstall followed by performUpdate never corrupts Install #2 (B7)',
        () async {
      final sandbox =
          Directory.systemTemp.createTempSync('kapi-updater-race-test-');
      addTearDown(() {
        if (sandbox.existsSync()) sandbox.deleteSync(recursive: true);
      });

      final install1Started = Completer<void>();
      final install1Release = Completer<void>();
      final install2Started = Completer<void>();
      final install2Finish = Completer<void>();
      var attempt = 0;

      final macUpdater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        runProcess: (_, __) async => ProcessResult(0, 0, '', ''),
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          attempt++;
          if (attempt == 1) {
            onCancelHook(() {});
            if (!install1Started.isCompleted) install1Started.complete();
            await install1Release.future;
          } else {
            onCancelHook(() {
              if (!install2Finish.isCompleted) install2Finish.complete();
            });
            onProgress(0.4);
            if (!install2Started.isCompleted) install2Started.complete();
            await install2Finish.future;
          }
        },
      );

      final controller = KapiAppUpdateController(
        autoCheckEnabled: false,
        platformProvider: () => KapiUpdatePlatform.macos,
        resolveCurrentVersion: () async => '1.5.3-kapi.7',
        fetchManifest: (_) async => _sampleManifest(version: '1.5.3-kapi.8'),
        macUpdater: macUpdater,
      );
      addTearDown(controller.dispose);
      await controller.checkNow();

      // Start Install #1, wait for it to enter downloader, then cancel while teardown blocks.
      final run1 = controller.performUpdate();
      await install1Started.future;
      expect(controller.installProgress.phase, KapiUpdateInstallPhase.downloading);
      controller.cancelActiveInstall();
      expect(controller.installProgress.phase, KapiUpdateInstallPhase.idle);

      // Immediately trigger Install #2 (waits for Install #1 teardown cleanly).
      final run2 = controller.performUpdate();
      install1Release.complete();
      await run1;
      await install2Started.future;

      // Install #2 must remain cleanly in downloading at 0.4 — uncorrupted by Install #1!
      expect(controller.installProgress.phase, KapiUpdateInstallPhase.downloading);
      expect(controller.installProgress.fraction, 0.4);

      controller.cancelActiveInstall();
      await run2;
      expect(controller.installProgress.phase, KapiUpdateInstallPhase.idle);
    });

    test('cancelling during _startingInstall aborts queued Install #2 cleanly (R2-B4)',
        () async {
      final sandbox =
          Directory.systemTemp.createTempSync('kapi-updater-start-cancel-');
      addTearDown(() {
        if (sandbox.existsSync()) sandbox.deleteSync(recursive: true);
      });

      final install1Started = Completer<void>();
      final install1Release = Completer<void>();
      var attempt = 0;

      final macUpdater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        runProcess: (_, __) async => ProcessResult(0, 0, '', ''),
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          attempt++;
          onCancelHook(() {});
          if (attempt == 1) {
            if (!install1Started.isCompleted) install1Started.complete();
            await install1Release.future;
          }
        },
      );

      final controller = KapiAppUpdateController(
        autoCheckEnabled: false,
        platformProvider: () => KapiUpdatePlatform.macos,
        resolveCurrentVersion: () async => '1.5.3-kapi.7',
        fetchManifest: (_) async => _sampleManifest(version: '1.5.3-kapi.8'),
        macUpdater: macUpdater,
      );
      addTearDown(controller.dispose);
      await controller.checkNow();

      final run1 = controller.performUpdate();
      await install1Started.future;
      controller.cancelActiveInstall();

      // Start Install #2 while Install #1 teardown is still pending, then cancel Install #2!
      final run2 = controller.performUpdate();
      expect(controller.isInstalling, isTrue);
      controller.cancelActiveInstall();
      expect(controller.installProgress.phase, KapiUpdateInstallPhase.idle);

      install1Release.complete();
      await run1;
      await run2;
      expect(attempt, 1); // Install #2 must NEVER have started downloading!
    });

    test('macOS performUpdate resets downloading to idle if update clears while awaiting prior (R3-B2)',
        () async {
      final sandbox =
          Directory.systemTemp.createTempSync('kapi-updater-r3-b2-mac-');
      addTearDown(() {
        if (sandbox.existsSync()) sandbox.deleteSync(recursive: true);
      });

      final install1Started = Completer<void>();
      final install1Release = Completer<void>();
      Map<String, dynamic> payload = _sampleManifest(version: '1.5.3-kapi.8');
      var attempt = 0;

      final macUpdater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        runProcess: (_, __) async => ProcessResult(0, 0, '', ''),
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          attempt++;
          onCancelHook(() {});
          if (!install1Started.isCompleted) install1Started.complete();
          await install1Release.future;
        },
      );

      final controller = KapiAppUpdateController(
        autoCheckEnabled: false,
        platformProvider: () => KapiUpdatePlatform.macos,
        resolveCurrentVersion: () async => '1.5.3-kapi.7',
        fetchManifest: (_) async => payload,
        macUpdater: macUpdater,
      );
      addTearDown(controller.dispose);
      await controller.checkNow();

      final run1 = controller.performUpdate();
      await install1Started.future;
      controller.cancelActiveInstall();

      final run2 = controller.performUpdate();
      expect(controller.installProgress.phase, KapiUpdateInstallPhase.downloading);

      // Update disappears while Run #2 awaits Run #1 teardown.
      payload = _sampleManifest(version: '1.5.3-kapi.7');
      await controller.checkNow();
      install1Release.complete();
      await run1;
      await run2;

      expect(controller.installProgress.phase, KapiUpdateInstallPhase.idle);
      expect(controller.isInstalling, isFalse);
      expect(attempt, 1);
    });

    test('mobile performUpdate clears isInstalling before notifying and cancelled Run #1 does not clobber Run #2 (R3-B2)',
        () async {
      final launch1 = Completer<bool>();
      final launch2 = Completer<bool>();
      var calls = 0;
      bool? observedInstallingAtCompletion;

      final controller = KapiAppUpdateController(
        autoCheckEnabled: false,
        platformProvider: () => KapiUpdatePlatform.android,
        resolveCurrentVersion: () async => '1.5.3+225',
        fetchManifest: (_) async => _sampleManifest(mobile: {
          'android': {
            'version': '1.5.3+226',
            'downloadUrl': 'https://pkgm.kapi.work/apps/kapidesk',
          },
        }),
        launchExternalUri: (_) {
          calls++;
          return calls == 1 ? launch1.future : launch2.future;
        },
      );
      addTearDown(controller.dispose);
      await controller.checkNow();

      controller.addListener(() {
        if (controller.installProgress.phase ==
            KapiUpdateInstallPhase.openedExternal) {
          observedInstallingAtCompletion = controller.isInstalling;
        }
      });

      final run1 = controller.performUpdate();
      expect(controller.isInstalling, isTrue);
      controller.cancelActiveInstall();
      expect(controller.isInstalling, isFalse);

      // Start Run #2 while Run #1 is still suspended on launch1.
      final run2 = controller.performUpdate();
      expect(controller.isInstalling, isTrue);

      // Run #1 finishing must NOT clear Run #2's isInstalling flag!
      launch1.complete(true);
      await run1;
      expect(controller.isInstalling, isTrue);

      // Run #2 finishing notifies listeners with isInstalling == false!
      launch2.complete(true);
      await run2;
      expect(controller.isInstalling, isFalse);
      expect(
        controller.installProgress.phase,
        KapiUpdateInstallPhase.openedExternal,
      );
      expect(observedInstallingAtCompletion, isFalse);
    });
  });

  group('Update UI widgets', () {
    testWidgets('KapiMobileUpdateBanner renders cleanly on 320px width',
        (tester) async {
      Uri? launched;
      final controller = KapiAppUpdateController(
        autoCheckEnabled: false,
        platformProvider: () => KapiUpdatePlatform.android,
        resolveCurrentVersion: () async => '1.5.3+225',
        fetchManifest: (_) async => _sampleManifest(mobile: {
          'android': {
            'version': '1.5.3+226',
            'downloadUrl': 'https://pkgm.kapi.work/apps/kapidesk',
          },
        }),
        launchExternalUri: (uri) async {
          launched = uri;
          return true;
        },
      );
      addTearDown(controller.dispose);
      await controller.checkNow();

      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                KapiMobileUpdateBanner(controller: controller, forceZh: true),
                const Expanded(child: SizedBox()),
              ],
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('kapi_mobile_update_banner')), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('kapi_mobile_update_action_btn')));
      await tester.pump();
      expect(launched.toString(), 'https://pkgm.kapi.work/apps/kapidesk');

      await tester.tap(find.byKey(const Key('kapi_mobile_update_dismiss_btn')));
      await tester.pump();
      expect(find.byKey(const Key('kapi_mobile_update_banner')), findsNothing);
    });

    testWidgets(
        'KapiForceUpdateGate blocks dismissal, lets user cancel stalled download without closing (B5), and auto-closes when cleared',
        (tester) async {
      final sandbox =
          Directory.systemTemp.createTempSync('kapi-force-dialog-test-');
      addTearDown(() {
        if (sandbox.existsSync()) sandbox.deleteSync(recursive: true);
      });

      final downloadStarted = Completer<void>();
      final blocker = Completer<void>();
      var cancelCalled = false;
      final macUpdater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        runProcess: (_, __) async => ProcessResult(0, 0, '', ''),
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          onProgress(0.25);
          onCancelHook(() {
            cancelCalled = true;
            if (!blocker.isCompleted) {
              blocker.completeError(const SocketException('cancelled'));
            }
          });
          if (!downloadStarted.isCompleted) downloadStarted.complete();
          await blocker.future;
        },
      );

      Map<String, dynamic> payload = _sampleManifest(
        version: '1.5.3-kapi.8',
        minVersion: '1.5.3-kapi.8',
        releaseNotes: '包含安全修复与触控优化',
      );
      final controller = KapiAppUpdateController(
        autoCheckEnabled: false,
        platformProvider: () => KapiUpdatePlatform.macos,
        resolveCurrentVersion: () async => '1.5.3-kapi.7',
        fetchManifest: (_) async => payload,
        macUpdater: macUpdater,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: KapiForceUpdateGate(
            controller: controller,
            forceZh: true,
            child: const Scaffold(body: Text('Home Body')),
          ),
        ),
      );

      await controller.checkNow();
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('kapi_force_update_dialog')), findsOneWidget);
      expect(find.byKey(const Key('kapi_update_dialog_close_btn')), findsNothing);
      expect(find.text('包含安全修复与触控优化'), findsOneWidget);

      // Start download inside force modal -> cancel download button MUST appear!
      await tester.tap(find.byKey(const Key('kapi_update_primary_btn')));
      await tester.pump();
      await tester.pump();
      expect(downloadStarted.isCompleted, isTrue);
      expect(
        find.byKey(const Key('kapi_update_cancel_download_btn')),
        findsOneWidget,
      );

      // Tapping Cancel Download cancels the stalled download WITHOUT closing force modal (B5).
      await tester.tap(find.byKey(const Key('kapi_update_cancel_download_btn')));
      await tester.pump();
      expect(cancelCalled, isTrue);
      expect(controller.installProgress.phase, KapiUpdateInstallPhase.idle);
      expect(find.byKey(const Key('kapi_force_update_dialog')), findsOneWidget);

      // Tapping outside barrier must NOT dismiss force modal.
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_force_update_dialog')), findsOneWidget);

      // When minVersion is relaxed on server, force dialog auto-closes cleanly.
      payload = _sampleManifest(version: '1.5.3-kapi.8');
      await controller.checkNow();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kapi_force_update_dialog')), findsNothing);
    });

    testWidgets(
        'optional update dialog cancels download when popped via Escape/Back (B6)',
        (tester) async {
      final sandbox =
          Directory.systemTemp.createTempSync('kapi-escape-cancel-test-');
      addTearDown(() {
        if (sandbox.existsSync()) sandbox.deleteSync(recursive: true);
      });

      final downloadStarted = Completer<void>();
      final blocker = Completer<void>();
      var cancelCalled = false;
      final macUpdater = KapiMacSelfUpdater(
        tempParent: () => sandbox,
        runProcess: (_, __) async => ProcessResult(0, 0, '', ''),
        customDownloader: ({
          required uri,
          required destination,
          required expectedBytes,
          required onProgress,
          required onCancelHook,
        }) async {
          onProgress(0.3);
          onCancelHook(() {
            cancelCalled = true;
            if (!blocker.isCompleted) {
              blocker.completeError(const SocketException('cancelled'));
            }
          });
          if (!downloadStarted.isCompleted) downloadStarted.complete();
          await blocker.future;
        },
      );

      final controller = KapiAppUpdateController(
        autoCheckEnabled: false,
        platformProvider: () => KapiUpdatePlatform.macos,
        resolveCurrentVersion: () async => '1.5.3-kapi.7',
        fetchManifest: (_) async => _sampleManifest(version: '1.5.3-kapi.8'),
        macUpdater: macUpdater,
      );
      addTearDown(controller.dispose);
      await controller.checkNow();

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () {
                  unawaited(showKapiUpdateDialog(
                    context,
                    controller: controller,
                    autoStart: true,
                    forceZh: true,
                  ));
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.pump();
      expect(downloadStarted.isCompleted, isTrue);
      expect(
        find.byKey(const Key('kapi_optional_update_dialog')),
        findsOneWidget,
      );

      // Simulate Back / Escape pop via root Navigator.maybePop.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('kapi_optional_update_dialog')),
        findsNothing,
      );
      expect(cancelCalled, isTrue);
      expect(controller.installProgress.phase, KapiUpdateInstallPhase.idle);
    });

    testWidgets(
        'KapiUpdateDialog and 280px incoming-only update strip render without overflow on constrained viewports (B8)',
        (tester) async {
      final controller = KapiAppUpdateController(
        autoCheckEnabled: false,
        platformProvider: () => KapiUpdatePlatform.macos,
        resolveCurrentVersion: () async => '1.5.3-kapi.7',
        fetchManifest: (_) async => _sampleManifest(
          version: '1.5.3-kapi.8',
          minVersion: '1.5.3-kapi.8',
          releaseNotes: 'Line 1\nLine 2\nLine 3\nLine 4\nLine 5\nLine 6\nLine 7',
        ),
      );
      addTearDown(controller.dispose);
      await controller.checkNow();

      // 1. Mobile landscape 360x320 viewport.
      tester.view.physicalSize = const Size(360, 320);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KapiUpdateDialog(controller: controller, forceZh: true),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('kapi_update_primary_btn')), findsOneWidget);

      // 2. 280px incoming-only desktop with updateNotice in English.
      kapiTranslateOverride = (k) => k;
      addTearDown(() => kapiTranslateOverride = null);
      final idController = IDTextEditingController();
      addTearDown(idController.dispose);

      tester.view.physicalSize = const Size(280, 380);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KapiDesktopHomeContent(
              serverId: '360934354',
              password: 'abc',
              showOneTimePassword: true,
              passwordVisible: false,
              isIncomingOnly: true,
              isOutgoingOnly: false,
              disableSettings: false,
              serviceStopped: false,
              serviceStatus: SvcStatus.ready,
              systemError: '',
              updateNotice: KapiHomeUpdateNotice(
                label: 'KapiDesk v1.5.3-kapi.8 is available (current v1.5.3-kapi.7)',
                actionLabel: 'Update',
                onAction: () {},
                changelogLabel: 'Download Page',
                onOpenChangelog: () {},
                onDismiss: () {},
              ),
              idController: idController,
              onCopyId: () {},
              onCopyPassword: () {},
              onTogglePasswordVisible: () {},
              onRefreshPassword: () {},
              onOpenSettings: () {},
              onOpenSafetySettings: () {},
              onStartService: () {},
              onConnect: (_, __) {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('kapi_home_update_strip')), findsOneWidget);
      expect(find.byKey(const Key('kapi_home_update_action_btn')), findsOneWidget);
    });

    test('privileged relaunch watchdog arms before osascript, verifies version & IPC, exits on cancel, and passes /bin/sh -n',
        () async {
      final sandbox = Directory.systemTemp.createTempSync('kapi-relaunch-sh-');
      addTearDown(() {
        if (sandbox.existsSync()) sandbox.deleteSync(recursive: true);
      });
      final fakeHome = Directory(p.join(sandbox.path, 'home'))..createSync();
      final userApps = Directory(p.join(fakeHome.path, 'Applications'))
        ..createSync();
      final installedApp = Directory(p.join(userApps.path, 'KapiDesk.app'))
        ..createSync();
      _writeInfoPlist(installedApp.path, '1.5.3-kapi.7');
      final daemonPlist = File(p.join(sandbox.path, 'daemon.plist'))
        ..writeAsStringSync('<plist/>');

      final entry = parseKapiUpdateManifest(
        _sampleManifest(version: '1.5.3-kapi.8', sha256: _kValidSha),
        platform: KapiUpdatePlatform.macos,
      )!;
      List<String>? relaunchArgs;
      var cancelOsascript = false;
      KapiMacSelfUpdater makeUpdater() => KapiMacSelfUpdater(
            tempParent: () => sandbox,
            homeDir: () => fakeHome.path,
            currentPid: () => 5151,
            launchDaemonPlistPath: daemonPlist.path,
            resolvedExecutable: () =>
                p.join(installedApp.path, 'Contents', 'MacOS', 'RustDesk'),
            exitApp: (_) {},
            customDownloader: ({
              required uri,
              required destination,
              required expectedBytes,
              required onProgress,
              required onCancelHook,
            }) async {
              await destination.writeAsBytes(const [1, 2, 3, 4]);
            },
            runProcess: (exe, args) async {
              if (exe == '/usr/bin/shasum') {
                return ProcessResult(0, 0, '$_kValidSha  file.dmg\n', '');
              }
              if (exe == '/usr/bin/id') return ProcessResult(0, 0, '501\n', '');
              if (exe == '/usr/bin/stat') return ProcessResult(0, 0, '0\n', '');
              if (exe == '/usr/bin/hdiutil' && args.first == 'attach') {
                final mountIdx = args.indexOf('-mountpoint') + 1;
                _writeInfoPlist(
                  p.join(args[mountIdx], 'KapiDesk.app'),
                  '1.5.3-kapi.8',
                );
                return ProcessResult(0, 0, '', '');
              }
              if (exe == '/usr/bin/codesign' && args.contains('-dv')) {
                return ProcessResult(
                  0,
                  0,
                  '',
                  'Identifier=work.kapi.kapidesk\nTeamIdentifier=Q269N74457\n',
                );
              }
              if (exe == '/usr/bin/osascript' && cancelOsascript) {
                return ProcessResult(0, 1, '', 'User canceled. (-128)');
              }
              return ProcessResult(0, 0, '', '');
            },
            startDetached: (exe, args) async {
              expect(exe, '/bin/sh');
              relaunchArgs = List<String>.from(args);
              return Process.start('/usr/bin/true', const []);
            },
          );

      final outcome = await makeUpdater().downloadVerifyAndInstall(
        entry: entry,
        currentVersion: '1.5.3-kapi.7',
        onProgress: (_) {},
        onCancelHook: (_) {},
      );
      expect(outcome, KapiMacInstallOutcome.restartingIntoUpdatedApp);
      expect(relaunchArgs, isNotNull);
      final script = relaunchArgs![1];
      expect(script, contains('read_bundle_ver'));
      expect(script, contains('AGENT_PLIST='));
      expect(script, contains('GUI_PID='));
      expect(script, contains('/usr/bin/open -a'));
      expect(script, contains('/usr/bin/open -n -a'));
      expect(script, contains('/tmp/RustDesk-\${UID_NUM}/ipc'));
      expect(script, contains('/tmp/RustDesk-\${UID_NUM}/ipc.pid'));
      expect(script, contains(r'"$AGENT_PID"'));
      if (Platform.isMacOS) {
        final syntaxCheck = await Process.run('/bin/sh', ['-n', '-c', script]);
        expect(syntaxCheck.exitCode, 0, reason: syntaxCheck.stderr.toString());

        // Live watchdog cancel test: remove pending file while watched PID is
        // alive and confirm watchdog exits 0 promptly without launching.
        final liveWorkDir = Directory(p.join(sandbox.path, 'live-cancel'))
          ..createSync();
        final livePending = File(p.join(liveWorkDir.path, 'swap.pending'))
          ..writeAsStringSync('1.5.3-kapi.8\n');
        final proc = await Process.start('/bin/sh', [
          '-c',
          script,
          '_',
          pid.toString(),
          installedApp.path,
          '1.5.3-kapi.8',
          livePending.path,
          liveWorkDir.path,
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        livePending.deleteSync();
        final exitCode =
            await proc.exitCode.timeout(const Duration(seconds: 3));
        expect(exitCode, 0);
      }

      // User cancel during osascript deletes pendingFile + workDir immediately.
      cancelOsascript = true;
      final cancelOutcome = await makeUpdater().downloadVerifyAndInstall(
        entry: entry,
        currentVersion: '1.5.3-kapi.7',
        onProgress: (_) {},
        onCancelHook: (_) {},
      );
      expect(cancelOutcome, KapiMacInstallOutcome.cancelled);
      expect(File(relaunchArgs![6]).existsSync(), isFalse);
      expect(Directory(relaunchArgs![7]).existsSync(), isFalse);
    });

    testWidgets(
        'KapiUpdateDialog locks horizontal width across download progress ticks (anti-jitter)',
        (tester) async {
      final controller = KapiAppUpdateController(
        fetchManifest: (_) async => _sampleManifest(
          version: '1.5.3-kapi.25',
          releaseNotes: '修复接管断连与升级窗口抖动',
        ),
        resolveCurrentVersion: () async => '1.5.3-kapi.24',
        platformProvider: () => KapiUpdatePlatform.macos,
        macUpdater: KapiMacSelfUpdater(
          customDownloader: ({
            required uri,
            required destination,
            required expectedBytes,
            required onProgress,
            required onCancelHook,
          }) async {
            final completer = Completer<void>();
            onCancelHook(() {
              if (!completer.isCompleted) completer.complete();
            });
            onProgress(0.01);
            await Future<void>.delayed(const Duration(milliseconds: 20));
            onProgress(0.88);
            await completer.future;
          },
          exitApp: (_) {},
        ),
      );
      addTearDown(controller.dispose);
      await controller.checkNow(userInitiated: true);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KapiUpdateDialog(
              controller: controller,
              forceZh: true,
            ),
          ),
        ),
      );
      await tester.pump();
      final idleWidth =
          tester.getSize(find.byKey(const Key('kapi_optional_update_dialog'))).width;

      unawaited(controller.performUpdate());
      await tester.pump();
      final dl1Width =
          tester.getSize(find.byKey(const Key('kapi_optional_update_dialog'))).width;

      await tester.pump(const Duration(milliseconds: 30));
      final dl88Width =
          tester.getSize(find.byKey(const Key('kapi_optional_update_dialog'))).width;

      expect(dl1Width, equals(idleWidth));
      expect(dl88Width, equals(idleWidth));
      expect(find.byKey(const Key('kapi_update_status_text')), findsOneWidget);
      controller.cancelActiveInstall();
      await tester.pump();
    });

    testWidgets(
        'KapiAboutUpdateDialog shows full minor version and handles check-for-updates cleanly',
        (tester) async {
      final controller = KapiAppUpdateController(
        fetchManifest: (_) async => _sampleManifest(
          version: '1.5.3-kapi.25',
        ),
        resolveCurrentVersion: () async => '1.5.3-kapi.25',
        platformProvider: () => KapiUpdatePlatform.macos,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KapiAboutUpdateDialog(
              controller: controller,
              currentVersion: '1.5.3-kapi.25',
              platformLabel: 'macOS arm64',
              forceZh: true,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('kapi_about_update_dialog')), findsOneWidget);
      expect(find.textContaining('v1.5.3-kapi.25'), findsWidgets);
      await tester.tap(find.byKey(const Key('kapi_about_check_now_btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('检查完成：当前已是最新版本 v1.5.3-kapi.25'),
          findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    test(
        'macOS self-updater scripts recognize kapidesk-server and home view never steals focus on updates',
        () {
      final updaterSource =
          File('lib/common/kapi_app_updater.dart').readAsStringSync();
      expect(
        updaterSource.contains("grep -Eq 'kapidesk-(server|agent)'"),
        isTrue,
      );
      expect(
        updaterSource.contains('rest == "kapidesk-server"'),
        isTrue,
      );
      expect(
        updaterSource.contains('rest == \\"kapidesk-server\\"'),
        isTrue,
      );

      final homeSource =
          File('lib/desktop/kapidesk/kapi_desktop_home_view.dart')
              .readAsStringSync();
      expect(homeSource.contains('onForceModalPresenting'), isFalse);
    });
  });
}
