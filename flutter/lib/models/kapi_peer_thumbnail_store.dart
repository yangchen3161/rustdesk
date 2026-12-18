import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

/// [FileImage] keyed by both file path and monotonic thumbnail [version] so
/// `Image(key: ValueKey(peerKey), image: ..., gaplessPlayback: true)` reloads
/// updated JPEGs in place without unmounting `_ImageState` or flashing blank.
@immutable
class KapiVersionedFileImage extends FileImage {
  final int version;

  const KapiVersionedFileImage(
    File file, {
    required this.version,
    double scale = 1.0,
  }) : super(file, scale: scale);

  @override
  Future<FileImage> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<FileImage>(this);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is KapiVersionedFileImage &&
        other.file.path == file.path &&
        other.scale == scale &&
        other.version == version;
  }

  @override
  int get hashCode => Object.hash(file.path, scale, version);
}

const int kKapiThumbnailMaxWidth = 480;
const int kKapiThumbnailMaxHeight = 320;
const int kKapiThumbnailJpegQuality = 75;
const int kKapiThumbnailMaxEntries = 64;

/// Canonicalizes a raw peer ID into a safe, filesystem-friendly key
/// (`[A-Za-z0-9_-]`, max 64 chars) suitable for a thumbnail filename.
/// Returns empty string if the input cannot be safely canonicalized.
String sanitizeKapiPeerThumbnailKey(String rawPeerId) {
  var id = rawPeerId.trim();
  if (id.isEmpty) return '';
  final atIdx = id.indexOf('@');
  if (atIdx >= 0) {
    id = id.substring(0, atIdx);
  }
  if (id.endsWith('/r') || id.endsWith(r'\r')) {
    id = id.substring(0, id.length - 2);
  }
  id = id.replaceAll(RegExp(r'\s+'), '');
  if (id.isEmpty || id.contains('..')) return '';
  final safe = id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '');
  if (safe.isEmpty || safe != id) return '';
  if (safe.length > 64) {
    return safe.substring(0, 64);
  }
  return safe;
}

/// Rejects unrendered transparent frames and flat all-black transition frames
/// so connecting/black-screen frames never overwrite a valid cached preview.
bool isLikelyBlankThumbnailRgba(Uint8List rgba, int width, int height) {
  if (width <= 0 || height <= 0) return true;
  final expectedBytes = width * height * 4;
  if (rgba.length < expectedBytes) return true;

  const cols = 16;
  const rows = 9;
  var totalSamples = 0;
  var opaqueSamples = 0;
  var minLuma = 255.0;
  var maxLuma = 0.0;

  for (var r = 0; r < rows; r++) {
    final y = rows == 1
        ? 0
        : ((r + 0.5) * height / rows).floor().clamp(0, height - 1);
    for (var c = 0; c < cols; c++) {
      final x = cols == 1
          ? 0
          : ((c + 0.5) * width / cols).floor().clamp(0, width - 1);
      final idx = (y * width + x) * 4;
      final red = rgba[idx];
      final green = rgba[idx + 1];
      final blue = rgba[idx + 2];
      final alpha = rgba[idx + 3];
      totalSamples++;
      if (alpha >= 16) {
        opaqueSamples++;
        final luma = 0.299 * red + 0.587 * green + 0.114 * blue;
        if (luma < minLuma) minLuma = luma;
        if (luma > maxLuma) maxLuma = luma;
      }
    }
  }

  if (totalSamples == 0 || opaqueSamples * 20 < totalSamples) {
    return true;
  }
  if (maxLuma < 12.0) {
    return true;
  }
  if (maxLuma < 24.0 && (maxLuma - minLuma) < 3.0) {
    return true;
  }
  return false;
}

class KapiThumbnailEncodeRequest {
  final Uint8List rgba;
  final int width;
  final int height;
  final int maxWidth;
  final int maxHeight;
  final int quality;

  const KapiThumbnailEncodeRequest({
    required this.rgba,
    required this.width,
    required this.height,
    this.maxWidth = kKapiThumbnailMaxWidth,
    this.maxHeight = kKapiThumbnailMaxHeight,
    this.quality = kKapiThumbnailJpegQuality,
  });
}

/// Top-level isolate-safe JPEG encoder with aspect-preserving downscale and
/// blank-frame filtering.
Uint8List? encodeKapiPeerThumbnailJpeg(KapiThumbnailEncodeRequest req) {
  if (isLikelyBlankThumbnailRgba(req.rgba, req.width, req.height)) {
    return null;
  }
  final source = img.Image.fromBytes(
    width: req.width,
    height: req.height,
    bytes: req.rgba.buffer,
    bytesOffset: req.rgba.offsetInBytes,
    numChannels: 4,
    order: img.ChannelOrder.rgba,
  );

  final scaleW = req.maxWidth / req.width;
  final scaleH = req.maxHeight / req.height;
  final scale = math.min(1.0, math.min(scaleW, scaleH));
  final targetW = math.max(1, (req.width * scale).round());
  final targetH = math.max(1, (req.height * scale).round());

  final resized = (targetW != req.width || targetH != req.height)
      ? img.copyResize(
          source,
          width: targetW,
          height: targetH,
          interpolation: img.Interpolation.linear,
        )
      : source;
  return Uint8List.fromList(img.encodeJpg(resized, quality: req.quality));
}

@immutable
class KapiPeerThumbnailMeta {
  final String peerKey;
  final String filePath;
  final DateTime updatedAt;
  final int version;

  const KapiPeerThumbnailMeta({
    required this.peerKey,
    required this.filePath,
    required this.updatedAt,
    required this.version,
  });
}

String formatKapiThumbnailAge(
  DateTime updatedAt, {
  required bool isZh,
  DateTime? now,
}) {
  final diff = (now ?? DateTime.now()).difference(updatedAt);
  if (diff.isNegative || diff.inSeconds < 60) {
    return isZh ? '刚刚' : 'Just now';
  }
  if (diff.inMinutes < 60) {
    return isZh ? '${diff.inMinutes}分钟前' : '${diff.inMinutes}m ago';
  }
  if (diff.inHours < 24) {
    return isZh ? '${diff.inHours}小时前' : '${diff.inHours}h ago';
  }
  if (diff.inDays < 7) {
    return isZh ? '${diff.inDays}天前' : '${diff.inDays}d ago';
  }
  return isZh ? '上次画面' : 'Last frame';
}

/// Default write-cooldown window after hitting disk-full / read-only filesystem errors.
const Duration kKapiThumbnailDiskFullCooldown = Duration(seconds: 60);

/// Returns `true` when [error] indicates an exhausted or read-only filesystem
/// (POSIX `ENOSPC=28`, `EROFS=30`, `EDQUOT=69/122`, `EIO=5`; Windows
/// `ERROR_DISK_FULL=112`, `ERROR_HANDLE_DISK_FULL=39`, `ERROR_WRITE_PROTECT=19`).
bool isKapiDiskFullOrReadOnlyError(Object error, {bool? isWindowsOverride}) {
  if (error is FileSystemException) {
    final isWin = isWindowsOverride ?? Platform.isWindows;
    final code = error.osError?.errorCode;
    if (code != null) {
      final codes = isWin
          ? const <int>{19, 39, 112}
          : const <int>{5, 28, 30, 69, 122};
      if (codes.contains(code)) {
        return true;
      }
    }
    final combined = '${error.message} ${error.osError?.message ?? ''}'.toLowerCase();
    if (combined.contains('no space left') ||
        combined.contains('disk full') ||
        combined.contains('not enough space') ||
        combined.contains('read-only file system') ||
        combined.contains('write protected')) {
      return true;
    }
  }
  return false;
}

/// Local-only per-peer desktop thumbnail cache (Option A).
///
/// Stores small JPEG previews (~15–25 KB) under Application Support, strictly
/// isolated from network/server sync, serialized & atomically written, bounded
/// by LRU cap, resilient to 0-byte full disks (cooldown + proactive eviction),
/// and cleared on user logout or peer removal.
class KapiPeerThumbnailStore {
  static final KapiPeerThumbnailStore instance = KapiPeerThumbnailStore._();

  KapiPeerThumbnailStore._({
    Directory? overrideDir,
    this.maxEntries = kKapiThumbnailMaxEntries,
    Duration diskFullCooldown = kKapiThumbnailDiskFullCooldown,
    DateTime Function()? clock,
    Future<void> Function(File file, Uint8List bytes)? writeFileFn,
  })  : _overrideDir = overrideDir,
        _diskFullCooldown = diskFullCooldown,
        _clock = clock ?? DateTime.now,
        _writeFileFn = writeFileFn ?? _defaultWriteFile;

  static Future<void> _defaultWriteFile(File file, Uint8List bytes) async {
    await file.writeAsBytes(bytes, flush: true);
  }

  @visibleForTesting
  factory KapiPeerThumbnailStore.forTesting(
    Directory dir, {
    int maxEntries = kKapiThumbnailMaxEntries,
    Duration diskFullCooldown = kKapiThumbnailDiskFullCooldown,
    DateTime Function()? clock,
    Future<void> Function(File file, Uint8List bytes)? writeFileFn,
  }) =>
      KapiPeerThumbnailStore._(
        overrideDir: dir,
        maxEntries: maxEntries,
        diskFullCooldown: diskFullCooldown,
        clock: clock,
        writeFileFn: writeFileFn,
      );

  final Directory? _overrideDir;
  final int maxEntries;
  final Duration _diskFullCooldown;
  final DateTime Function() _clock;
  final Future<void> Function(File file, Uint8List bytes) _writeFileFn;

  /// Incremented whenever the in-memory thumbnail index changes.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  final Map<String, KapiPeerThumbnailMeta> _entries = {};
  final Map<String, int> _peerGenerations = {};
  int _globalGeneration = 0;
  int _tempCounter = 0;
  Directory? _resolvedDir;
  bool _initialized = false;
  DateTime? _diskWriteCooldownUntil;
  Future<void> _diskQueue = Future<void>.value();

  bool get isInitialized => _initialized;

  /// `true` while disk writes are suppressed after an `ENOSPC`/`EROFS` failure.
  bool get isDiskWriteInCooldown {
    final until = _diskWriteCooldownUntil;
    if (until == null) return false;
    return _clock().isBefore(until);
  }

  /// Monotonic generation incremented on every `clearAll()` (logout/reset) so
  /// callers can snapshot it before async frame capture and prevent stale
  /// pre-logout captures from ever writing after logout.
  int get globalGeneration => _globalGeneration;

  KapiPeerThumbnailMeta? thumbnailFor(String rawPeerId) {
    final key = sanitizeKapiPeerThumbnailKey(rawPeerId);
    if (key.isEmpty) return null;
    return _entries[key];
  }

  /// Serializes all disk mutations & directory scans so atomic renames,
  /// deletions, pruning, and `clearAll()` never interleave or clobber newer
  /// generations.
  Future<T> _enqueueDiskOp<T>(Future<T> Function() op) {
    final completer = Completer<T>();
    _diskQueue = _diskQueue.catchError((_) {}).then((_) async {
      try {
        final result = await op();
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<Directory?> _ensureDir({bool createIfMissing = true}) async {
    if (_resolvedDir != null) {
      if (createIfMissing) {
        try {
          if (!await _resolvedDir!.exists()) {
            await _resolvedDir!.create(recursive: true);
          }
        } catch (e) {
          debugPrint('[kapi_thumb] recreate dir failed: $e');
          if (isKapiDiskFullOrReadOnlyError(e)) {
            _diskWriteCooldownUntil = _clock().add(_diskFullCooldown);
          }
          return null;
        }
      }
      return _resolvedDir;
    }
    try {
      final base = _overrideDir ??
          Directory(
              '${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}kapi_peer_thumbs');
      final exists = await base.exists();
      if (!exists) {
        if (!createIfMissing) return null;
        await base.create(recursive: true);
      }
      _resolvedDir = base;
      return base;
    } catch (e) {
      debugPrint('[kapi_thumb] resolve dir failed: $e');
      if (isKapiDiskFullOrReadOnlyError(e)) {
        _diskWriteCooldownUntil = _clock().add(_diskFullCooldown);
      }
      return null;
    }
  }

  File? _fileForKey(Directory dir, String safeKey) {
    if (safeKey.isEmpty) return null;
    final file = File('${dir.path}${Platform.pathSeparator}$safeKey.jpg');
    if (file.parent.path != dir.path) return null;
    return file;
  }

  void _evictFileImage(String filePath, {int? version}) {
    try {
      final file = File(filePath);
      PaintingBinding.instance.imageCache.evict(FileImage(file));
      if (version != null) {
        PaintingBinding.instance.imageCache
            .evict(KapiVersionedFileImage(file, version: version));
      }
    } catch (_) {
      // Safe no-op outside an initialized Flutter binding (e.g. pure Dart tests).
    }
  }

  Future<void> ensureInitialized() {
    if (_initialized) return Future<void>.value();
    final startGlobalGen = _globalGeneration;
    return _enqueueDiskOp(() => _loadIndexLocked(startGlobalGen));
  }

  /// Pre-decodes up to [maxEntries] most-recent cached thumbnails into
  /// [PaintingBinding.instance.imageCache] before `runApp()` so Frame 1 paints
  /// cached device previews synchronously with zero blank/fallback pop-in.
  Future<void> prewarmImageCache({int maxEntries = 8}) async {
    if (_entries.isEmpty || maxEntries <= 0) return;
    try {
      PaintingBinding.instance.imageCache;
    } catch (_) {
      return;
    }
    final sorted = _entries.values.toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final targets = sorted.take(maxEntries).toList(growable: false);
    await Future.wait(targets.map((meta) {
      final completer = Completer<void>();
      try {
        final provider = KapiVersionedFileImage(
          File(meta.filePath),
          version: meta.version,
        );
        final stream = provider.resolve(ImageConfiguration.empty);
        late final ImageStreamListener listener;
        var detached = false;
        listener = ImageStreamListener(
          (ImageInfo image, bool sync) {
            if (!completer.isCompleted) {
              completer.complete();
            }
            Future<void>.microtask(() {
              image.dispose();
              if (!detached) {
                detached = true;
                stream.removeListener(listener);
              }
            });
          },
          onError: (Object _, StackTrace? __) {
            if (!completer.isCompleted) {
              completer.complete();
            }
            if (!detached) {
              detached = true;
              stream.removeListener(listener);
            }
          },
        );
        stream.addListener(listener);
      } catch (_) {
        if (!completer.isCompleted) {
          completer.complete();
        }
      }
      return completer.future;
    }));
  }

  /// Re-scans the thumbnail directory to pick up JPEGs written by other
  /// desktop multi-window engines (e.g. a remote session sub-window).
  Future<void> refreshFromDisk() {
    final startGlobalGen = _globalGeneration;
    return _enqueueDiskOp(() => _refreshIndexLocked(startGlobalGen));
  }

  Future<void> _refreshIndexLocked(int startGlobalGen) async {
    if (_globalGeneration != startGlobalGen) return;
    final dir = await _ensureDir(createIfMissing: false);
    if (dir == null) return;
    try {
      final seenKeys = <String>{};
      var changed = false;
      await for (final entity in dir.list(followLinks: false)) {
        if (_globalGeneration != startGlobalGen) return;
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isNotEmpty
            ? entity.uri.pathSegments.last
            : '';
        if (!name.endsWith('.jpg')) continue;
        final stem = name.substring(0, name.length - 4);
        final key = sanitizeKapiPeerThumbnailKey(stem);
        if (key.isEmpty || key != stem) continue;
        try {
          final stat = await entity.stat();
          if (stat.size <= 0) continue;
          seenKeys.add(key);
          final prev = _entries[key];
          if (prev == null ||
              prev.filePath != entity.path ||
              stat.modified.isAfter(prev.updatedAt)) {
            _evictFileImage(entity.path, version: prev?.version);
            _entries[key] = KapiPeerThumbnailMeta(
              peerKey: key,
              filePath: entity.path,
              updatedAt: stat.modified,
              version: (prev?.version ?? 0) + 1,
            );
            changed = true;
          }
        } catch (_) {}
      }
      if (_globalGeneration != startGlobalGen) return;
      final removed =
          _entries.keys.where((k) => !seenKeys.contains(k)).toList();
      for (final key in removed) {
        final old = _entries.remove(key);
        if (old != null) {
          _evictFileImage(old.filePath, version: old.version);
          changed = true;
        }
      }
      _initialized = true;
      if (changed) {
        revision.value++;
      }
    } catch (e) {
      debugPrint('[kapi_thumb] refresh index failed: $e');
    }
  }

  Future<void> _loadIndexLocked(int startGlobalGen) async {
    if (_initialized || _globalGeneration != startGlobalGen) return;
    final dir = await _ensureDir(createIfMissing: false);
    if (dir == null) {
      if (_globalGeneration == startGlobalGen) {
        _initialized = true;
      }
      return;
    }
    try {
      final loaded = <String, KapiPeerThumbnailMeta>{};
      await for (final entity in dir.list(followLinks: false)) {
        if (_globalGeneration != startGlobalGen) return;
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isNotEmpty
            ? entity.uri.pathSegments.last
            : '';
        if (name.endsWith('.tmp')) {
          try {
            await entity.delete();
          } catch (_) {}
          continue;
        }
        if (!name.endsWith('.jpg')) continue;
        final stem = name.substring(0, name.length - 4);
        final key = sanitizeKapiPeerThumbnailKey(stem);
        if (key.isEmpty || key != stem) continue;
        try {
          final stat = await entity.stat();
          if (stat.size <= 0) continue;
          loaded[key] = KapiPeerThumbnailMeta(
            peerKey: key,
            filePath: entity.path,
            updatedAt: stat.modified,
            version: 1,
          );
        } catch (_) {}
      }
      if (_globalGeneration != startGlobalGen) return;
      var changed = false;
      for (final entry in loaded.entries) {
        if (_peerGenerations.containsKey(entry.key) ||
            _entries.containsKey(entry.key)) {
          continue;
        }
        _entries[entry.key] = entry.value;
        changed = true;
      }
      _initialized = true;
      if (changed) {
        revision.value++;
      }
    } catch (e) {
      debugPrint('[kapi_thumb] load index failed: $e');
    }
  }

  Future<bool> saveRgba({
    required String peerId,
    required Uint8List rgba,
    required int width,
    required int height,
    int? expectedGlobalGeneration,
    bool runInIsolate = true,
  }) async {
    final key = sanitizeKapiPeerThumbnailKey(peerId);
    if (key.isEmpty) return false;
    // Reject blank frames synchronously BEFORE bumping `_peerGenerations[key]`
    // so a discarded blank capture can never cancel a queued `deleteThumbnail`.
    if (isLikelyBlankThumbnailRgba(rgba, width, height)) return false;

    final startGlobalGen = expectedGlobalGeneration ?? _globalGeneration;
    if (_globalGeneration != startGlobalGen) return false;
    if (isDiskWriteInCooldown) return false;
    final startPeerGen = (_peerGenerations[key] ?? 0) + 1;
    _peerGenerations[key] = startPeerGen;

    final req = KapiThumbnailEncodeRequest(
      rgba: rgba,
      width: width,
      height: height,
    );
    final Uint8List? jpg;
    try {
      jpg = runInIsolate
          ? await compute(encodeKapiPeerThumbnailJpeg, req)
          : encodeKapiPeerThumbnailJpeg(req);
    } catch (e) {
      debugPrint('[kapi_thumb] encode failed for $key: $e');
      return false;
    }
    if (jpg == null || jpg.isEmpty) return false;

    if (_globalGeneration != startGlobalGen ||
        (_peerGenerations[key] ?? 0) != startPeerGen) {
      return false;
    }

    return _enqueueDiskOp(() => _writeEncodedJpegLocked(
          key: key,
          jpg: jpg!,
          startGlobalGen: startGlobalGen,
          startPeerGen: startPeerGen,
        ));
  }

  Future<bool> _writeEncodedJpegLocked({
    required String key,
    required Uint8List jpg,
    required int startGlobalGen,
    required int startPeerGen,
  }) async {
    if (_globalGeneration != startGlobalGen ||
        (_peerGenerations[key] ?? 0) != startPeerGen) {
      return false;
    }
    if (isDiskWriteInCooldown) {
      return false;
    }
    if (!_initialized) {
      await _loadIndexLocked(startGlobalGen);
      if (_globalGeneration != startGlobalGen ||
          (_peerGenerations[key] ?? 0) != startPeerGen) {
        return false;
      }
    }
    final dir = await _ensureDir(createIfMissing: true);
    if (dir == null) return false;
    final target = _fileForKey(dir, key);
    if (target == null) return false;

    final nonce = '${_clock().microsecondsSinceEpoch}_${++_tempCounter}';
    final tmp = File('${dir.path}${Platform.pathSeparator}$key.$nonce.tmp');
    try {
      await _writeFileFn(tmp, jpg);
      // Because all disk mutations are serialized via `_diskQueue`, checking
      // generations right before `rename` ensures a stale write NEVER touches
      // or deletes `target.path` after a newer save/delete/clearAll took over.
      if (_globalGeneration != startGlobalGen ||
          (_peerGenerations[key] ?? 0) != startPeerGen) {
        await tmp.delete().catchError((_) => tmp);
        return false;
      }
      await tmp.rename(target.path);
    } catch (e) {
      debugPrint('[kapi_thumb] write failed for $key: $e');
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      if (isKapiDiskFullOrReadOnlyError(e)) {
        _diskWriteCooldownUntil = _clock().add(_diskFullCooldown);
        await _evictOldestOnDiskPressureLocked(dir);
      }
      return false;
    }
    _diskWriteCooldownUntil = null;

    // Re-check generations after `await tmp.rename`: if `clearAll()` or
    // `deleteThumbnail()` ran while `rename` was in flight, do NOT re-insert
    // ghost metadata into `_entries` (the queued op next in `_diskQueue` owns
    // disk cleanup of `target.path`).
    if (_globalGeneration != startGlobalGen ||
        (_peerGenerations[key] ?? 0) != startPeerGen) {
      return false;
    }

    final prev = _entries[key];
    _evictFileImage(target.path, version: prev?.version);
    _entries[key] = KapiPeerThumbnailMeta(
      peerKey: key,
      filePath: target.path,
      updatedAt: _clock(),
      version: (prev?.version ?? 0) + 1,
    );
    await _pruneIfNeededLocked(dir);
    revision.value++;
    return true;
  }

  /// Proactively frees space when a thumbnail write hits `ENOSPC` / `ERROR_DISK_FULL`
  /// by deleting stale `.tmp` files and evicting the oldest half of cached thumbnails.
  Future<void> _evictOldestOnDiskPressureLocked(Directory dir) async {
    try {
      if (await dir.exists()) {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is File && entity.path.endsWith('.tmp')) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}

    if (_entries.isEmpty) return;
    final sorted = _entries.values.toList()
      ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
    final evictCount = (sorted.length + 1) ~/ 2;
    var evictedAny = false;
    for (var i = 0; i < evictCount; i++) {
      final victim = sorted[i];
      final file = _fileForKey(dir, victim.peerKey);
      var removedFromDisk = file == null;
      if (file != null) {
        try {
          if (await file.exists()) {
            await file.delete();
          }
          removedFromDisk = true;
        } catch (_) {
          // On a strictly read-only filesystem (EROFS), preserve in-memory metadata
          // for previews that remain readable on disk.
          removedFromDisk = false;
        }
      }
      if (removedFromDisk) {
        _entries.remove(victim.peerKey);
        _evictFileImage(victim.filePath, version: victim.version);
        evictedAny = true;
      }
    }
    if (evictedAny) {
      revision.value++;
    }
  }

  Future<void> _pruneIfNeededLocked(Directory dir) async {
    if (_entries.length <= maxEntries) return;
    final sorted = _entries.values.toList()
      ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
    final excess = sorted.length - maxEntries;
    for (var i = 0; i < excess; i++) {
      final victim = sorted[i];
      _entries.remove(victim.peerKey);
      _evictFileImage(victim.filePath, version: victim.version);
      final file = _fileForKey(dir, victim.peerKey);
      if (file != null) {
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    }
  }

  Future<void> deleteThumbnail(String rawPeerId) {
    final key = sanitizeKapiPeerThumbnailKey(rawPeerId);
    if (key.isEmpty) return Future<void>.value();
    final targetGlobalGen = _globalGeneration;
    final targetPeerGen = (_peerGenerations[key] ?? 0) + 1;
    _peerGenerations[key] = targetPeerGen;
    final removed = _entries.remove(key);
    if (removed != null) {
      _evictFileImage(removed.filePath, version: removed.version);
      revision.value++;
    }
    return _enqueueDiskOp(() async {
      // Do not delete a newer thumbnail written after this delete request.
      if (_globalGeneration != targetGlobalGen ||
          (_peerGenerations[key] ?? 0) != targetPeerGen) {
        return;
      }
      final dir = await _ensureDir(createIfMissing: false);
      if (dir == null) return;
      final file = _fileForKey(dir, key);
      if (file != null) {
        _evictFileImage(file.path);
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    });
  }

  Future<void> clearAll() {
    final targetGlobalGen = ++_globalGeneration;
    _peerGenerations.clear();
    final hadEntries = _entries.isNotEmpty;
    for (final meta in _entries.values) {
      _evictFileImage(meta.filePath, version: meta.version);
    }
    _entries.clear();
    _initialized = true;
    if (hadEntries) {
      revision.value++;
    }
    return _enqueueDiskOp(() async {
      if (_globalGeneration != targetGlobalGen) return;
      final dir = await _ensureDir(createIfMissing: false);
      if (dir == null) return;
      try {
        await for (final entity in dir.list(followLinks: false)) {
          if (_globalGeneration != targetGlobalGen) return;
          if (entity is File) {
            _evictFileImage(entity.path);
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      } catch (e) {
        debugPrint('[kapi_thumb] clearAll failed: $e');
      }
    });
  }
}
