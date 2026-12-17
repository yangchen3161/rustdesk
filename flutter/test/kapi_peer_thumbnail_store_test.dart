import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_hbb/models/kapi_peer_thumbnail_store.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _makeSolidRgba(int w, int h, int r, int g, int b, int a) {
  final data = Uint8List(w * h * 4);
  for (var i = 0; i < data.length; i += 4) {
    data[i] = r;
    data[i + 1] = g;
    data[i + 2] = b;
    data[i + 3] = a;
  }
  return data;
}

Uint8List _makeDesktopRgba(int w, int h, {int accentR = 48, int accentB = 220}) {
  final data = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final idx = (y * w + x) * 4;
      final isWindow = x > w ~/ 6 && x < (w * 5) ~/ 6 && y > h ~/ 6 && y < (h * 4) ~/ 5;
      data[idx] = isWindow ? 240 : accentR;
      data[idx + 1] = isWindow ? 244 : 96;
      data[idx + 2] = isWindow ? 250 : accentB;
      data[idx + 3] = 255;
    }
  }
  return data;
}

void main() {
  group('sanitizeKapiPeerThumbnailKey', () {
    test('normalizes spaces, relay tags, and server suffixes while rejecting traversal', () {
      expect(sanitizeKapiPeerThumbnailKey(' 123 456 789 '), '123456789');
      expect(sanitizeKapiPeerThumbnailKey('123456789/r'), '123456789');
      expect(sanitizeKapiPeerThumbnailKey(r'123456789\r'), '123456789');
      expect(sanitizeKapiPeerThumbnailKey('123456789@rs.kapi.work?key=abc'), '123456789');
      expect(sanitizeKapiPeerThumbnailKey('peer_alpha-1'), 'peer_alpha-1');

      expect(sanitizeKapiPeerThumbnailKey(''), '');
      expect(sanitizeKapiPeerThumbnailKey('   '), '');
      expect(sanitizeKapiPeerThumbnailKey('../etc/passwd'), '');
      expect(sanitizeKapiPeerThumbnailKey('123/../../evil'), '');
      expect(sanitizeKapiPeerThumbnailKey('foo..bar'), '');
      expect(sanitizeKapiPeerThumbnailKey('peer/with/slash'), '');
      expect(sanitizeKapiPeerThumbnailKey('a' * 80).length, 64);
    });
  });

  group('blank frame filter and JPEG encoding', () {
    test('rejects transparent, pure black, and flat near-black frames', () {
      expect(isLikelyBlankThumbnailRgba(_makeSolidRgba(64, 36, 200, 200, 200, 0), 64, 36), isTrue);
      expect(isLikelyBlankThumbnailRgba(_makeSolidRgba(64, 36, 0, 0, 0, 255), 64, 36), isTrue);
      expect(isLikelyBlankThumbnailRgba(_makeSolidRgba(64, 36, 15, 15, 15, 255), 64, 36), isTrue);
      expect(isLikelyBlankThumbnailRgba(Uint8List(10), 64, 36), isTrue);

      final blankJpg = encodeKapiPeerThumbnailJpeg(KapiThumbnailEncodeRequest(
        rgba: _makeSolidRgba(64, 36, 0, 0, 0, 255),
        width: 64,
        height: 36,
      ));
      expect(blankJpg, isNull);
    });

    test('encodes desktop frames into valid downscaled JPEG bytes', () {
      final rgba = _makeDesktopRgba(960, 540);
      expect(isLikelyBlankThumbnailRgba(rgba, 960, 540), isFalse);

      final jpg = encodeKapiPeerThumbnailJpeg(KapiThumbnailEncodeRequest(
        rgba: rgba,
        width: 960,
        height: 540,
      ));
      expect(jpg, isNotNull);
      expect(jpg!.length, greaterThan(200));
      // Standard JPEG SOI marker 0xFF 0xD8.
      expect(jpg[0], 0xFF);
      expect(jpg[1], 0xD8);
    });
  });

  group('KapiPeerThumbnailStore disk lifecycle', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('kapi_thumb_store_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('saves atomically, skips blank overwrites, reloads index, prunes LRU, and clears cleanly', () async {
      final store = KapiPeerThumbnailStore.forTesting(tempDir, maxEntries: 2);
      var revCount = 0;
      store.revision.addListener(() => revCount++);

      // Seed a stale .tmp file that should be cleaned during initialization.
      final staleTmp = File('${tempDir.path}${Platform.pathSeparator}stale.123.tmp');
      await staleTmp.writeAsBytes([1, 2, 3]);
      await store.ensureInitialized();
      expect(await staleTmp.exists(), isFalse);

      // Save peer 1.
      final saved1 = await store.saveRgba(
        peerId: '100 001',
        rgba: _makeDesktopRgba(320, 180, accentR: 40),
        width: 320,
        height: 180,
        runInIsolate: false,
      );
      expect(saved1, isTrue);
      final meta1 = store.thumbnailFor('100001');
      expect(meta1, isNotNull);
      expect(meta1!.version, 1);
      expect(await File(meta1.filePath).exists(), isTrue);
      expect(revCount, 1);

      // Blank frame must NOT overwrite existing valid preview.
      final blankOverwrite = await store.saveRgba(
        peerId: '100001',
        rgba: _makeSolidRgba(320, 180, 0, 0, 0, 255),
        width: 320,
        height: 180,
        runInIsolate: false,
      );
      expect(blankOverwrite, isFalse);
      expect(store.thumbnailFor('100001')!.version, 1);

      // Fresh store instance reloads persisted thumbnails from disk.
      final reloaded = KapiPeerThumbnailStore.forTesting(tempDir, maxEntries: 2);
      await reloaded.ensureInitialized();
      expect(reloaded.thumbnailFor('100001'), isNotNull);

      // Save peer 2 & peer 3 -> maxEntries=2 evicts oldest (100001).
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(
        await store.saveRgba(
          peerId: '100002',
          rgba: _makeDesktopRgba(320, 180, accentR: 80),
          width: 320,
          height: 180,
          runInIsolate: false,
        ),
        isTrue,
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(
        await store.saveRgba(
          peerId: '100003',
          rgba: _makeDesktopRgba(320, 180, accentR: 120),
          width: 320,
          height: 180,
          runInIsolate: false,
        ),
        isTrue,
      );
      expect(store.thumbnailFor('100001'), isNull);
      expect(store.thumbnailFor('100002'), isNotNull);
      expect(store.thumbnailFor('100003'), isNotNull);

      // Delete peer 2 -> file & index removed.
      final path2 = store.thumbnailFor('100002')!.filePath;
      await store.deleteThumbnail('100002');
      expect(store.thumbnailFor('100002'), isNull);
      expect(await File(path2).exists(), isFalse);

      // clearAll (logout) removes all remaining files.
      final path3 = store.thumbnailFor('100003')!.filePath;
      await store.clearAll();
      expect(store.thumbnailFor('100003'), isNull);
      expect(await File(path3).exists(), isFalse);
    });

    test('saveRgba before ensureInitialized preserves existing disk thumbnails and enforces generation guards', () async {
      // Seed an existing thumbnail on disk from a prior app session.
      final seedStore = KapiPeerThumbnailStore.forTesting(tempDir, maxEntries: 4);
      expect(
        await seedStore.saveRgba(
          peerId: '200001',
          rgba: _makeDesktopRgba(160, 90, accentR: 40),
          width: 160,
          height: 90,
          runInIsolate: false,
        ),
        isTrue,
      );

      // Fresh process saves peer 200002 BEFORE ensureInitialized() runs.
      final freshStore = KapiPeerThumbnailStore.forTesting(tempDir, maxEntries: 4);
      final genBeforeLogout = freshStore.globalGeneration;
      expect(
        await freshStore.saveRgba(
          peerId: '200002',
          rgba: _makeDesktopRgba(160, 90, accentR: 120),
          width: 160,
          height: 90,
          expectedGlobalGeneration: genBeforeLogout,
          runInIsolate: false,
        ),
        isTrue,
      );
      await freshStore.ensureInitialized();
      // Prior peer 200001 must still be visible alongside newly saved 200002.
      expect(freshStore.thumbnailFor('200001'), isNotNull);
      expect(freshStore.thumbnailFor('200002'), isNotNull);

      // Concurrent back-to-back saves on the same peer keep the latest file intact on disk.
      final results = await Future.wait([
        freshStore.saveRgba(
          peerId: '200002',
          rgba: _makeDesktopRgba(160, 90, accentR: 150),
          width: 160,
          height: 90,
          runInIsolate: false,
        ),
        freshStore.saveRgba(
          peerId: '200002',
          rgba: _makeDesktopRgba(160, 90, accentR: 200),
          width: 160,
          height: 90,
          runInIsolate: false,
        ),
      ]);
      expect(results.contains(true), isTrue);
      final liveMeta = freshStore.thumbnailFor('200002');
      expect(liveMeta, isNotNull);
      expect(await File(liveMeta!.filePath).exists(), isTrue);

      // Blank frame racing with a queued deleteThumbnail must NOT cancel disk deletion.
      final pathBeforeDelete = freshStore.thumbnailFor('200001')!.filePath;
      expect(await File(pathBeforeDelete).exists(), isTrue);
      final deleteFut = freshStore.deleteThumbnail('200001');
      final blankAfterDelete = await freshStore.saveRgba(
        peerId: '200001',
        rgba: _makeSolidRgba(160, 90, 0, 0, 0, 255),
        width: 160,
        height: 90,
        runInIsolate: false,
      );
      await deleteFut;
      expect(blankAfterDelete, isFalse);
      expect(freshStore.thumbnailFor('200001'), isNull);
      expect(await File(pathBeforeDelete).exists(), isFalse);

      // Logout bumps globalGeneration -> stale pre-logout capture is rejected.
      await freshStore.clearAll();
      expect(freshStore.globalGeneration, greaterThan(genBeforeLogout));
      final staleWrite = await freshStore.saveRgba(
        peerId: '200002',
        rgba: _makeDesktopRgba(160, 90, accentR: 220),
        width: 160,
        height: 90,
        expectedGlobalGeneration: genBeforeLogout,
        runInIsolate: false,
      );
      expect(staleWrite, isFalse);
      expect(freshStore.thumbnailFor('200002'), isNull);
    });

    test('refreshFromDisk picks up thumbnails written by another window engine',
        () async {
      final mainStore = KapiPeerThumbnailStore.forTesting(tempDir);
      final subWindowStore = KapiPeerThumbnailStore.forTesting(tempDir);
      await mainStore.ensureInitialized();
      expect(mainStore.thumbnailFor('300001'), isNull);

      final saved = await subWindowStore.saveRgba(
        peerId: '300001',
        rgba: _makeDesktopRgba(160, 90, accentR: 90),
        width: 160,
        height: 90,
        runInIsolate: false,
      );
      expect(saved, isTrue);

      final revBefore = mainStore.revision.value;
      await mainStore.refreshFromDisk();
      expect(mainStore.thumbnailFor('300001'), isNotNull);
      expect(mainStore.revision.value, greaterThan(revBefore));
    });

    test('disk-full ENOSPC triggers cooldown, evicts oldest thumbnails, and auto-recovers',
        () async {
      expect(
        isKapiDiskFullOrReadOnlyError(
          const FileSystemException('Write failed', '/tmp/a.tmp', OSError('No space left on device', 28)),
        ),
        isTrue,
      );
      expect(
        isKapiDiskFullOrReadOnlyError(
          const FileSystemException('Write failed', 'C:\\a.tmp', OSError('Disk full', 112)),
          isWindowsOverride: true,
        ),
        isTrue,
      );
      expect(
        isKapiDiskFullOrReadOnlyError(
          const FileSystemException('Access denied', 'C:\\a.tmp', OSError('Access is denied', 5)),
          isWindowsOverride: true,
        ),
        isFalse,
      );
      expect(
        isKapiDiskFullOrReadOnlyError(
          const FileSystemException('Write failed', '/tmp/a.tmp', OSError('Read-only file system', 30)),
        ),
        isTrue,
      );
      expect(
        isKapiDiskFullOrReadOnlyError(
          const FileSystemException('Not found', '/tmp/a.tmp', OSError('No such file', 2)),
        ),
        isFalse,
      );

      var now = DateTime(2026, 12, 17, 20, 0, 0);
      var failWithEnospc = false;
      var writeCalls = 0;

      final store = KapiPeerThumbnailStore.forTesting(
        tempDir,
        maxEntries: 10,
        diskFullCooldown: const Duration(seconds: 60),
        clock: () => now,
        writeFileFn: (file, bytes) async {
          writeCalls++;
          if (failWithEnospc) {
            throw const FileSystemException(
              'Write failed',
              'thumb.tmp',
              OSError('No space left on device', 28),
            );
          }
          await file.writeAsBytes(bytes, flush: true);
        },
      );

      // Seed 3 cached thumbnails at distinct timestamps.
      for (final id in ['400001', '400002', '400003']) {
        now = now.add(const Duration(seconds: 5));
        expect(
          await store.saveRgba(
            peerId: id,
            rgba: _makeDesktopRgba(160, 90, accentR: 100),
            width: 160,
            height: 90,
            runInIsolate: false,
          ),
          isTrue,
        );
      }
      expect(store.thumbnailFor('400001'), isNotNull);
      expect(store.thumbnailFor('400002'), isNotNull);
      expect(store.thumbnailFor('400003'), isNotNull);

      // Simulate 0-byte disk ENOSPC on next write.
      failWithEnospc = true;
      now = now.add(const Duration(seconds: 5));
      final writesBeforeFailure = writeCalls;
      final failedSave = await store.saveRgba(
        peerId: '400004',
        rgba: _makeDesktopRgba(160, 90, accentR: 140),
        width: 160,
        height: 90,
        runInIsolate: false,
      );
      expect(failedSave, isFalse);
      expect(store.isDiskWriteInCooldown, isTrue);
      expect(writeCalls, writesBeforeFailure + 1);
      // Oldest half ((3 + 1) ~/ 2 = 2) proactively evicted to free disk space.
      expect(store.thumbnailFor('400001'), isNull);
      expect(store.thumbnailFor('400002'), isNull);
      expect(store.thumbnailFor('400003'), isNotNull);

      // During 60s cooldown, subsequent saves short-circuit with ZERO disk write attempts.
      now = now.add(const Duration(seconds: 20));
      final skippedDuringCooldown = await store.saveRgba(
        peerId: '400005',
        rgba: _makeDesktopRgba(160, 90, accentR: 160),
        width: 160,
        height: 90,
        runInIsolate: false,
      );
      expect(skippedDuringCooldown, isFalse);
      expect(writeCalls, writesBeforeFailure + 1);

      // After cooldown expires and disk space recovers, writes automatically resume.
      failWithEnospc = false;
      now = now.add(const Duration(seconds: 45));
      expect(store.isDiskWriteInCooldown, isFalse);
      final recoveredSave = await store.saveRgba(
        peerId: '400005',
        rgba: _makeDesktopRgba(160, 90, accentR: 180),
        width: 160,
        height: 90,
        runInIsolate: false,
      );
      expect(recoveredSave, isTrue);
      expect(store.thumbnailFor('400005'), isNotNull);
      expect(store.isDiskWriteInCooldown, isFalse);
    });
  });

  group('formatKapiThumbnailAge', () {
    test('formats recent, minutes, hours, days, and older labels in ZH and EN', () {
      final now = DateTime(2026, 12, 12, 18, 0, 0);
      expect(
        formatKapiThumbnailAge(now.subtract(const Duration(seconds: 25)), isZh: true, now: now),
        '刚刚',
      );
      expect(
        formatKapiThumbnailAge(now.subtract(const Duration(seconds: 25)), isZh: false, now: now),
        'Just now',
      );
      expect(
        formatKapiThumbnailAge(now.subtract(const Duration(minutes: 7)), isZh: true, now: now),
        '7分钟前',
      );
      expect(
        formatKapiThumbnailAge(now.subtract(const Duration(hours: 3)), isZh: false, now: now),
        '3h ago',
      );
      expect(
        formatKapiThumbnailAge(now.subtract(const Duration(days: 2)), isZh: true, now: now),
        '2天前',
      );
      expect(
        formatKapiThumbnailAge(now.subtract(const Duration(days: 12)), isZh: true, now: now),
        '上次画面',
      );
    });
  });
}
