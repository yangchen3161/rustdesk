import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Quick shortcut entry for navigating remote computer directories
/// (aligned with UU Remote's one-tap Desktop / Downloads / Home chips).
@immutable
class RemoteQuickDir {
  final String id;
  final String label;
  final String path;

  const RemoteQuickDir({
    required this.id,
    required this.label,
    required this.path,
  });

  @override
  bool operator ==(Object other) =>
      other is RemoteQuickDir &&
      other.id == id &&
      other.label == label &&
      other.path == path;

  @override
  int get hashCode => Object.hash(id, label, path);
}

enum MobileFileCategory {
  image,
  video,
  audio,
  document,
  archive,
  other,
}

@immutable
class LocalReceivedFile {
  final String name;
  final String path;
  final int size;
  final DateTime modified;
  final MobileFileCategory category;
  final bool isDirectory;

  const LocalReceivedFile({
    required this.name,
    required this.path,
    required this.size,
    required this.modified,
    required this.category,
    this.isDirectory = false,
  });
}

const String kMobileReceivedDirName = 'KapiDeskReceived';
const String kMobileUploadStagingDirName = '.kapidesk_upload_staging';

final RegExp _kWindowsDrivePrefix = RegExp(r'^[A-Za-z]:');
final RegExp _kWindowsForbiddenChars = RegExp(r'[<>:"/\\|?*\x00-\x1F]');
final RegExp _kPosixForbiddenChars = RegExp(r'[/\x00]');
final RegExp _kWindowsReservedNames = RegExp(
  r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$',
  caseSensitive: false,
);

/// Infers whether a remote path uses Windows path conventions even before
/// `FileController.options.isWindows` finishes initializing.
///
/// When [remotePlatform] is known and non-Windows (e.g. `Mac OS`, `Linux`),
/// backslashes inside a POSIX filename will NOT trigger a false positive.
bool inferRemoteIsWindows({
  required bool reportedIsWindows,
  required String pathHint,
  String remotePlatform = '',
}) {
  if (reportedIsWindows) return true;
  final platform = remotePlatform.trim();
  if (platform.isNotEmpty) {
    return platform.toLowerCase() == 'windows';
  }
  final trimmed = pathHint.trim();
  if (trimmed.isEmpty) return false;
  return trimmed.contains('\\') || _kWindowsDrivePrefix.hasMatch(trimmed);
}

/// Normalizes trailing separators for case-aware/Windows-aware path comparison.
String normalizeRemotePathForCompare(String rawPath, {required bool isWindows}) {
  var value = rawPath.trim();
  if (value.isEmpty) return '';
  if (isWindows) {
    value = value.replaceAll('/', '\\');
    while (value.length > 3 && value.endsWith('\\')) {
      value = value.substring(0, value.length - 1);
    }
    return value.toLowerCase();
  }
  while (value.length > 1 && value.endsWith('/')) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}

/// Joins a remote base path and child segment using the remote OS separator.
String joinRemotePath(String base, String child, {required bool isWindows}) {
  final cleanBase = base.trim();
  final cleanChild = child.trim();
  if (cleanBase.isEmpty) return cleanChild;
  if (cleanChild.isEmpty) return cleanBase;
  if (isWindows) {
    final normBase = cleanBase.replaceAll('/', '\\');
    if (normBase == '\\' || normBase == '/') return cleanChild;
    return normBase.endsWith('\\')
        ? '$normBase$cleanChild'
        : '$normBase\\$cleanChild';
  }
  if (cleanBase == '/') return '/$cleanChild';
  return cleanBase.endsWith('/')
      ? '$cleanBase$cleanChild'
      : '$cleanBase/$cleanChild';
}

/// Builds the 1-tap remote quick directory shortcuts (桌面 / 下载 / 主目录 / 磁盘).
List<RemoteQuickDir> resolveRemoteQuickDirs({
  required String homePath,
  required bool isWindows,
}) {
  final home = homePath.trim();
  if (home.isEmpty) {
    return isWindows
        ? const [RemoteQuickDir(id: 'drives', label: '磁盘', path: '/')]
        : const [];
  }
  return [
    RemoteQuickDir(
      id: 'desktop',
      label: '桌面',
      path: joinRemotePath(home, 'Desktop', isWindows: isWindows),
    ),
    RemoteQuickDir(
      id: 'downloads',
      label: '下载',
      path: joinRemotePath(home, 'Downloads', isWindows: isWindows),
    ),
    RemoteQuickDir(
      id: 'home',
      label: '主目录',
      path: home,
    ),
    if (isWindows)
      const RemoteQuickDir(
        id: 'drives',
        label: '磁盘',
        path: '/',
      ),
  ];
}

/// Returns a friendly short label for the current remote directory (e.g., `桌面`,
/// `下载`, `主目录`, or the leaf folder name).
String formatRemoteDirShortLabel({
  required String currentPath,
  required String homePath,
  required bool isWindows,
}) {
  final trimmed = currentPath.trim();
  if (trimmed.isEmpty) return '未连接';
  if (trimmed == '/') return isWindows ? '所有磁盘' : '/';

  final normCurrent =
      normalizeRemotePathForCompare(trimmed, isWindows: isWindows);
  for (final quick in resolveRemoteQuickDirs(
    homePath: homePath,
    isWindows: isWindows,
  )) {
    if (normalizeRemotePathForCompare(quick.path, isWindows: isWindows) ==
        normCurrent) {
      return quick.label;
    }
  }
  final parts = trimmed
      .split(isWindows ? RegExp(r'[\\/]+') : '/')
      .where((s) => s.isNotEmpty)
      .toList(growable: false);
  if (parts.isEmpty) return trimmed;
  return parts.last;
}

/// Extracts the leaf display name across both POSIX `/` and Windows `\` paths
/// (so Windows remote paths like `C:\Users\yomi\report.pdf` render cleanly as
/// `report.pdf` on iOS/Android).
String displayTransferFileName(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final parts = trimmed
      .replaceAll('\\', '/')
      .split('/')
      .where((s) => s.isNotEmpty)
      .toList(growable: false);
  return parts.isEmpty ? trimmed : parts.last;
}

/// Sanitizes a mobile picked file name so Rust & remote macOS/Windows file
/// systems never reject it (handles paths, forbidden characters, Windows
/// reserved device names even with compound extensions like `CON.tar.gz`, and
/// trailing dots/spaces).
String sanitizeTransferFileName(
  String rawName, {
  required bool isRemoteWindows,
  String fallbackPrefix = 'file',
}) {
  var leaf = rawName.trim().replaceAll('\\', '/').split('/').last.trim();
  leaf = leaf.replaceAll(
    isRemoteWindows ? _kWindowsForbiddenChars : _kPosixForbiddenChars,
    '_',
  );
  if (isRemoteWindows) {
    while (leaf.endsWith('.') || leaf.endsWith(' ')) {
      leaf = leaf.substring(0, leaf.length - 1);
    }
  }
  if (leaf.isEmpty || leaf == '.' || leaf == '..') {
    final ts = DateTime.now().millisecondsSinceEpoch;
    return '${fallbackPrefix}_$ts';
  }
  if (isRemoteWindows) {
    final firstDot = leaf.indexOf('.');
    final baseBeforeFirstDot = firstDot >= 0 ? leaf.substring(0, firstDot) : leaf;
    if (_kWindowsReservedNames.hasMatch(baseBeforeFirstDot)) {
      leaf = '_$leaf';
    }
  }
  return leaf;
}

/// Deduplicates filenames within a single upload batch so two selected photos or
/// files with the same basename do not overwrite each other on the remote host.
List<String> deduplicateBatchFileNames(
  Iterable<String> names, {
  required bool caseInsensitive,
}) {
  final used = <String>{};
  final result = <String>[];
  for (final raw in names) {
    final ext = p.extension(raw);
    final stem = ext.isNotEmpty ? raw.substring(0, raw.length - ext.length) : raw;
    var candidate = raw;
    var idx = 1;
    while (used.contains(caseInsensitive ? candidate.toLowerCase() : candidate)) {
      candidate = '$stem ($idx)$ext';
      idx++;
    }
    used.add(caseInsensitive ? candidate.toLowerCase() : candidate);
    result.add(candidate);
  }
  return result;
}

/// Classifies a filename into a media/document category for clean iconography.
MobileFileCategory classifyFileCategory(String fileName) {
  final ext = p.extension(fileName).toLowerCase();
  switch (ext) {
    case '.jpg':
    case '.jpeg':
    case '.png':
    case '.gif':
    case '.webp':
    case '.heic':
    case '.heif':
    case '.bmp':
    case '.svg':
      return MobileFileCategory.image;
    case '.mp4':
    case '.mov':
    case '.m4v':
    case '.mkv':
    case '.avi':
    case '.webm':
      return MobileFileCategory.video;
    case '.mp3':
    case '.m4a':
    case '.wav':
    case '.flac':
    case '.aac':
    case '.ogg':
      return MobileFileCategory.audio;
    case '.zip':
    case '.rar':
    case '.7z':
    case '.tar':
    case '.gz':
    case '.tgz':
    case '.dmg':
      return MobileFileCategory.archive;
    case '.pdf':
    case '.doc':
    case '.docx':
    case '.xls':
    case '.xlsx':
    case '.ppt':
    case '.pptx':
    case '.txt':
    case '.md':
    case '.csv':
    case '.json':
    case '.log':
      return MobileFileCategory.document;
    default:
      return MobileFileCategory.other;
  }
}

/// Formats bytes into compact human-readable strings (`1.2 MB`, `420 KB`).
String formatTransferBytes(num bytes) {
  final b = bytes < 0 ? 0.0 : bytes.toDouble();
  if (b < 1024) return '${b.toInt()} B';
  if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
  if (b < 1024 * 1024 * 1024) {
    return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

/// Translates raw Rust/platform file-transfer error codes into clear Chinese.
String formatTransferError(String rawErr) {
  final trimmed = rawErr.trim();
  if (trimmed.isEmpty) return '传输失败，请重试';
  final lower = trimmed.toLowerCase();
  if (trimmed == 'cancel') return '已取消';
  if (trimmed == 'skipped') return '已跳过同名文件';
  if (lower.contains('one-way-file-transfer')) {
    return '被控端限制了该方向的文件传输';
  }
  if (lower.contains('permission denied') || lower.contains('access is denied')) {
    return '目标目录无写入权限，请切换到「桌面」或「下载」';
  }
  if (lower.contains('no such file') || lower.contains('cannot find the path')) {
    return '找不到源文件或目标目录';
  }
  if (lower.contains('no space') || lower.contains('disk full')) {
    return '目标磁盘空间不足';
  }
  if (lower.contains('invalid file name')) {
    return '文件名包含非法字符';
  }
  return trimmed;
}

/// Formats a concise status line for a [JobProgress] transfer item.
String formatJobStatusLine(JobProgress job) {
  switch (job.state) {
    case JobState.inProgress:
      final pct = (job.percent.clamp(0.0, 1.0) * 100).toStringAsFixed(0);
      final speed = job.speed > 0 ? ' · ${formatTransferBytes(job.speed)}/s' : '';
      if (job.totalSize > 0) {
        return '${formatTransferBytes(job.finishedSize)} / ${formatTransferBytes(job.totalSize)} ($pct%)$speed';
      }
      return job.speed > 0 ? '传输中 · ${formatTransferBytes(job.speed)}/s' : '准备传输…';
    case JobState.done:
      if (job.err == 'cancel') return '已取消';
      if (job.err == 'skipped') return '已跳过同名文件';
      return job.totalSize > 0
          ? '已完成 · ${formatTransferBytes(job.totalSize)}'
          : '已完成';
    case JobState.error:
      return formatTransferError(job.err);
    case JobState.paused:
      return '已暂停';
    case JobState.none:
      return '等待中…';
  }
}

/// Returns the app-scoped base directory aligned with Android's
/// `canonicalAppScopedFile` (`getExternalFilesDir(null)` / `filesDir`) and iOS's
/// shared `ApplicationDocumentsDirectory`.
Future<Directory> ensureMobileAppScopedStorageRoot() async {
  if (Platform.isAndroid) {
    return (await getExternalStorageDirectory()) ??
        await getApplicationSupportDirectory();
  }
  return await getApplicationDocumentsDirectory();
}

/// Best-effort sweep of orphaned `.kapidesk_upload_staging/<uuid>` directories
/// left behind by a prior crash or LMK process kill, preserving any recent
/// staging directories that may belong to an active upload session.
Future<void> cleanupStaleMobileUploadStaging({
  Directory? storageRoot,
  Duration maxAge = const Duration(hours: 6),
}) async {
  try {
    final root = storageRoot ?? await ensureMobileAppScopedStorageRoot();
    final stagingRoot = Directory(p.join(root.path, kMobileUploadStagingDirName));
    if (!await stagingRoot.exists()) return;
    final cutoff = DateTime.now().subtract(maxAge);
    await for (final entity in stagingRoot.list(followLinks: false)) {
      try {
        final stat = await entity.stat();
        if (stat.modified.isBefore(cutoff)) {
          await entity.delete(recursive: true);
        }
      } catch (_) {}
    }
  } catch (_) {}
}

/// Resolves (and creates) the dedicated local folder where downloaded files and
/// folders are saved on mobile.
///
/// On iOS, storing under `ApplicationDocumentsDirectory/KapiDeskReceived` makes
/// every downloaded item immediately browsable in the system "Files" app under
/// `On My iPhone -> KapiDesk -> KapiDeskReceived` (with `UIFileSharingEnabled`).
/// On Android, falling back to `getApplicationSupportDirectory()` (`filesDir`)
/// matches `MainActivity.kt`'s `canonicalExportSource` whitelist.
Future<Directory> ensureMobileReceivedDirectory() async {
  final baseDir = await ensureMobileAppScopedStorageRoot();
  final target = Directory(p.join(baseDir.path, kMobileReceivedDirName));
  if (!await target.exists()) {
    await target.create(recursive: true);
  }
  return target;
}

/// Returns true for hidden dotfiles or in-flight Rust `.download`/`.digest`
/// staging files that must never surface as completed received items.
bool isHiddenOrStagingTransferName(String name) {
  return name.startsWith('.') ||
      name.endsWith('.download') ||
      name.endsWith('.digest');
}

/// Scans [dir] for received folders and files (folders first, newest-first),
/// excluding dotfiles and in-flight Rust `.download` / `.digest` staging files.
Future<List<LocalReceivedFile>> listReceivedLocalFiles(Directory dir) async {
  if (!await dir.exists()) return const [];
  final dirs = <LocalReceivedFile>[];
  final files = <LocalReceivedFile>[];
  await for (final entity in dir.list(followLinks: false)) {
    try {
      final stat = await entity.stat();
      final name = p.basename(entity.path);
      if (isHiddenOrStagingTransferName(name)) continue;
      if (stat.type == FileSystemEntityType.directory) {
        dirs.add(LocalReceivedFile(
          name: name,
          path: entity.path,
          size: 0,
          modified: stat.modified,
          category: MobileFileCategory.other,
          isDirectory: true,
        ));
      } else if (stat.type == FileSystemEntityType.file) {
        files.add(LocalReceivedFile(
          name: name,
          path: entity.path,
          size: stat.size,
          modified: stat.modified,
          category: classifyFileCategory(name),
          isDirectory: false,
        ));
      }
    } catch (_) {
      // Ignore transient/inaccessible entries during scan.
    }
  }
  dirs.sort((a, b) => b.modified.compareTo(a.modified));
  files.sort((a, b) => b.modified.compareTo(a.modified));
  return [...dirs, ...files];
}

/// Native iOS share-sheet bridge (`UIActivityViewController`) for saving
/// downloaded photos/videos to the Photos library, exporting to Files, AirDrop,
/// or forwarding to Feishu / WeChat in one tap.
class MobileFileShareBridge {
  static const MethodChannel _channel =
      MethodChannel('com.orbilume.lumedesk/file_share');

  static Future<bool> shareFileIOS(String filePath) async {
    if (!Platform.isIOS) return false;
    try {
      final res = await _channel.invokeMethod<bool>('shareFile', {
        'path': filePath,
      });
      return res == true;
    } catch (e) {
      debugPrint('MobileFileShareBridge.shareFileIOS failed: $e');
      return false;
    }
  }
}
