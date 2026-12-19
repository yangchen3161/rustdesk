import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:get/get.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../common.dart';
import '../../common/widgets/dialog.dart';
import '../../consts.dart';
import '../../models/platform_model.dart';
import 'mobile_file_transfer_utils.dart';

enum MobileFileTransferTab {
  sendToComputer,
  downloadFromComputer,
  receivedAndJobs,
}

class FileManagerPage extends StatefulWidget {
  FileManagerPage({
    Key? key,
    required this.id,
    this.peerName,
    this.loginMethod = '',
    this.password,
    this.isSharedPassword,
    this.connToken,
    this.forceRelay,
    this.isolatedSession = false,
  }) : super(key: key);

  final String id;
  final String? peerName;
  final String loginMethod;
  final String? password;
  final bool? isSharedPassword;
  final String? connToken;
  final bool? forceRelay;

  /// When true (opened in-session from an active [RemotePage]), binds its own
  /// [FFI] session instead of clobbering the global [gFFI] remote desktop link.
  final bool isolatedSession;

  @override
  State<StatefulWidget> createState() => _FileManagerPageState();
}

class _FileManagerPageState extends State<FileManagerPage> {
  late final FFI _ffi =
      widget.isolatedSession ? FFI(const Uuid().v4obj()) : gFFI;
  late final FileModel model = _ffi.fileModel;
  late final int? _attemptToken;
  final _uniqueKey = UniqueKey();

  static const String _kMobileRemoteHomeOption = 'mobile_remote_home';

  MobileFileTransferTab _activeTab = MobileFileTransferTab.sendToComputer;
  final Set<String> _selectedRemotePaths = <String>{};
  List<LocalReceivedFile> _receivedFiles = const [];
  Directory? _receivedRootDir;
  String? _receivedSubdirPath;
  Directory? _uploadStagingDir;

  String _resolvedRemoteHome = '';
  bool _didInitRemoteHomeAndDir = false;
  bool _userNavigatedRemote = false;
  bool _pickerInFlight = false;
  bool _stagingUploads = false;
  bool _shareInFlight = false;
  bool _remoteNavBusy = false;
  bool _isolatedClosed = false;
  final Set<int> _notifiedDoneDownloadIds = <int>{};

  Worker? _remoteDirWorker;
  Worker? _remoteReadyWorker;
  Worker? _jobTableWorker;

  FileController get _remote => model.remoteController;

  bool get _isRemoteWindows => inferRemoteIsWindows(
        reportedIsWindows: _remote.options.value.isWindows,
        remotePlatform: _ffi.ffiModel.pi.platform,
        pathHint: _remote.directory.value.path.isNotEmpty
            ? _remote.directory.value.path
            : _remote.options.value.home,
      );

  bool get _isConnected =>
      !_ffi.closed && _remote.directory.value.path.isNotEmpty;

  String get _displayPeerName {
    final liveHost = _ffi.ffiModel.pi.hostname.trim();
    if (liveHost.isNotEmpty) return liveHost;
    final passed = (widget.peerName ?? '').trim();
    if (passed.isNotEmpty) return passed;
    return widget.id;
  }

  int get _activeJobCount => _ffi.closed
      ? 0
      : model.jobController.jobTable
          .where((j) =>
              j.type == JobType.transfer &&
              (j.state == JobState.inProgress || j.state == JobState.none))
          .length;

  @override
  void initState() {
    super.initState();
    if (widget.isolatedSession) {
      _ffi.dialogManager.onCloseSession = _closeThisPage;
    }
    _ffi.ffiModel.addListener(_onFfiModelChanged);
    _ffi.start(
      widget.id,
      isFileTransfer: true,
      loginMethod: widget.loginMethod,
      password: widget.password,
      isSharedPassword: widget.isSharedPassword,
      connToken: widget.connToken,
      forceRelay: widget.forceRelay,
    );
    _attemptToken = _ffi.warmupAttemptToken;
    if (!widget.isolatedSession) {
      _ffi.ffiModel.updateEventListener(_ffi.sessionId, widget.id);
    }
    WakelockManager.enable(_uniqueKey);

    _remoteDirWorker = ever<FileDirectory>(_remote.directory, _onRemoteDirUpdate);
    _remoteReadyWorker = ever<bool>(model.remoteReady, _onRemoteReadyChanged);
    _jobTableWorker =
        ever<List<JobProgress>>(model.jobController.jobTable, _onJobTableUpdate);

    unawaited(_initReceivedFiles());
    unawaited(cleanupStaleMobileUploadStaging());
  }

  @override
  void dispose() {
    _ffi.ffiModel.removeListener(_onFfiModelChanged);
    _remoteDirWorker?.dispose();
    _remoteReadyWorker?.dispose();
    _jobTableWorker?.dispose();
    if (widget.isolatedSession) {
      _ffi.dialogManager.onCloseSession = null;
    }
    final stagingDir = _uploadStagingDir;
    model.close().whenComplete(() async {
      try {
        await _ffi.closeAttempt(attemptToken: _attemptToken);
      } catch (_) {}
      if (widget.isolatedSession || _ffi.warmupAttemptToken == _attemptToken) {
        _ffi.dialogManager.dismissAll();
      }
      WakelockManager.disable(_uniqueKey);
      if (stagingDir != null) {
        try {
          if (await stagingDir.exists()) {
            await stagingDir.delete(recursive: true);
          }
        } catch (_) {}
      }
    });
    model.jobController.clear();
    super.dispose();
  }

  void _onFfiModelChanged() {
    if (!mounted) return;
    if (_ffi.closed) {
      var changed = false;
      for (final job in model.jobController.jobTable) {
        if (job.type == JobType.transfer &&
            (job.state == JobState.inProgress || job.state == JobState.none)) {
          job.state = JobState.error;
          job.err = '连接已断开';
          job.recvJobRes = true;
          changed = true;
        }
      }
      if (changed) {
        model.jobController.jobTable.refresh();
      }
      _selectedRemotePaths.clear();
    }
    if (_isRemoteWindows && !_remote.options.value.isWindows) {
      _remote.options.value.isWindows = true;
      _remote.options.refresh();
    }
    setState(() {});
  }

  Future<void> _initReceivedFiles() async {
    try {
      final dir = await ensureMobileReceivedDirectory();
      final files = await listReceivedLocalFiles(dir);
      if (!mounted) return;
      setState(() {
        _receivedRootDir = dir;
        _receivedSubdirPath = null;
        _receivedFiles = files;
      });
    } catch (e) {
      debugPrint('Failed to init mobile received dir: $e');
    }
  }

  Future<void> _refreshReceivedFiles() async {
    try {
      final root = _receivedRootDir ?? await ensureMobileReceivedDirectory();
      _receivedRootDir = root;
      Directory target = root;
      if (_receivedSubdirPath != null) {
        final sub = Directory(_receivedSubdirPath!);
        if (await sub.exists() && p.isWithin(root.path, sub.path)) {
          target = sub;
        } else {
          _receivedSubdirPath = null;
        }
      }
      final files = await listReceivedLocalFiles(target);
      if (!mounted) return;
      setState(() {
        _receivedFiles = files;
      });
    } catch (e) {
      debugPrint('Failed to refresh received files: $e');
    }
  }

  String? get _receivedSubdirLabel {
    final root = _receivedRootDir;
    final sub = _receivedSubdirPath;
    if (root == null || sub == null) return null;
    if (!p.isWithin(root.path, sub)) return null;
    return p.relative(sub, from: root.path);
  }

  Future<void> _openReceivedFolder(LocalReceivedFile folder) async {
    if (!folder.isDirectory) return;
    final root = _receivedRootDir ?? await ensureMobileReceivedDirectory();
    if (!p.isWithin(root.path, folder.path)) return;
    _receivedSubdirPath = folder.path;
    await _refreshReceivedFiles();
  }

  Future<void> _goUpReceivedFolder() async {
    final root = _receivedRootDir;
    final sub = _receivedSubdirPath;
    if (root == null || sub == null) return;
    final parent = p.dirname(sub);
    if (parent == root.path || !p.isWithin(root.path, parent)) {
      _receivedSubdirPath = null;
    } else {
      _receivedSubdirPath = parent;
    }
    await _refreshReceivedFiles();
  }

  void _onRemoteReadyChanged(bool ready) {
    if (!mounted || !ready) return;
    _maybeInitRemoteHomeAndDir();
  }

  void _onRemoteDirUpdate(FileDirectory dir) {
    if (!mounted) return;
    final isWin = _isRemoteWindows;
    if (isWin && !_remote.options.value.isWindows) {
      _remote.options.value.isWindows = true;
    }
    if (_selectedRemotePaths.isNotEmpty) {
      final validPaths = dir.entries.map((e) => e.path).toSet();
      _selectedRemotePaths.removeWhere((path) => !validPaths.contains(path));
    }
    _maybeInitRemoteHomeAndDir();
    setState(() {});
  }

  void _maybeInitRemoteHomeAndDir() {
    if (_didInitRemoteHomeAndDir || !mounted || _ffi.closed) return;
    if (!model.remoteReady.value) return;
    final currentPath = _remote.directory.value.path.trim();
    if (currentPath.isEmpty) return;
    _didInitRemoteHomeAndDir = true;
    unawaited(
      _initializeRemoteHomeAndDir(currentPath, isWindows: _isRemoteWindows),
    );
  }

  String get _remoteHomeOptionKey {
    final user = _ffi.ffiModel.pi.username.trim();
    return user.isNotEmpty
        ? '$_kMobileRemoteHomeOption:$user'
        : _kMobileRemoteHomeOption;
  }

  void _applyVerifiedRemoteHome(String homePath, {bool persist = true}) {
    final trimmed = homePath.trim();
    if (trimmed.isEmpty) return;
    _resolvedRemoteHome = trimmed;
    _remote.options.value.home = trimmed;
    _remote.options.refresh();
    if (persist) {
      unawaited(
        bind.sessionPeerOption(
          sessionId: _ffi.sessionId,
          name: _remoteHomeOptionKey,
          value: trimmed,
        ),
      );
    }
  }

  /// Resolves the true remote home directory (preventing saved `remote_dir`
  /// from corrupting `桌面` / `下载` / `主目录` quick-dir chips on Visit 2+)
  /// and defaults first-time visits to the remote `Desktop`, serialized after
  /// [FileModel.onReady] so no two remote `ReadDir` requests can race.
  Future<void> _initializeRemoteHomeAndDir(
    String initialPath, {
    required bool isWindows,
  }) async {
    try {
      final savedDir = (await bind.sessionGetPeerOption(
        sessionId: _ffi.sessionId,
        name: 'remote_dir',
      ))
          .trim();
      final savedHome = (await bind.sessionGetPeerOption(
        sessionId: _ffi.sessionId,
        name: _remoteHomeOptionKey,
      ))
          .trim();
      if (!mounted || _ffi.closed) return;

      if (_userNavigatedRemote) {
        if (savedHome.isNotEmpty) {
          _applyVerifiedRemoteHome(savedHome, persist: false);
          setState(() {});
        } else if (!_remoteNavBusy && _isConnected) {
          setState(() => _remoteNavBusy = true);
          try {
            final homeFd =
                await model.fileFetcher.fetchDirectory('', false, false);
            if (mounted && !_ffi.closed && homeFd.path.trim().isNotEmpty) {
              _applyVerifiedRemoteHome(homeFd.path);
            }
          } catch (_) {
          } finally {
            if (mounted) {
              setState(() => _remoteNavBusy = false);
            }
          }
        }
        return;
      }

      final normInitial =
          normalizeRemotePathForCompare(initialPath, isWindows: isWindows);
      final normSavedDir =
          normalizeRemotePathForCompare(savedDir, isWindows: isWindows);
      final serverReturnedSavedDir =
          savedDir.isNotEmpty && normInitial == normSavedDir;

      if (serverReturnedSavedDir) {
        if (savedHome.isNotEmpty) {
          _applyVerifiedRemoteHome(savedHome, persist: false);
          setState(() {});
          return;
        }
        // Visit 2+ after upgrade/Desktop where remote_dir is set but
        // mobile_remote_home has not been recorded yet: query true home
        // without changing the active directory.
        if (_remoteNavBusy) return;
        setState(() => _remoteNavBusy = true);
        try {
          final homeFd =
              await model.fileFetcher.fetchDirectory('', false, false);
          if (mounted && !_ffi.closed && homeFd.path.trim().isNotEmpty) {
            _applyVerifiedRemoteHome(homeFd.path);
          }
        } catch (_) {
          // Non-fatal: keep browsing current directory cleanly.
        } finally {
          if (mounted) {
            setState(() => _remoteNavBusy = false);
          }
        }
        return;
      }

      // Visit 1 (savedDir empty) or savedDir no longer existed on host:
      // server returned the true remote home directory.
      _applyVerifiedRemoteHome(initialPath);
      setState(() {});

      if (_userNavigatedRemote || _remoteNavBusy || !_isConnected) return;
      final desktopPath =
          joinRemotePath(initialPath, 'Desktop', isWindows: isWindows);
      setState(() => _remoteNavBusy = true);
      try {
        final okDesktop =
            await _remote.openDirectory(desktopPath, isBack: true);
        if (okDesktop &&
            mounted &&
            !_userNavigatedRemote &&
            normalizeRemotePathForCompare(
                  _remote.directory.value.path,
                  isWindows: isWindows,
                ) ==
                normalizeRemotePathForCompare(
                  desktopPath,
                  isWindows: isWindows,
                )) {
          _remote.history.clear();
        }
      } catch (_) {
        // Headless Linux / non-standard Desktop: stay on home silently.
      } finally {
        if (mounted) {
          setState(() => _remoteNavBusy = false);
        }
      }
    } catch (_) {
      // Non-fatal fallback.
    }
  }

  void _onJobTableUpdate(List<JobProgress> jobs) {
    if (!mounted) return;
    var shouldRefreshReceived = false;
    String? latestDownloadedName;
    for (final job in jobs) {
      if (job.type == JobType.transfer &&
          job.isRemoteToLocal &&
          job.state == JobState.done &&
          job.err != 'cancel' &&
          job.err != 'skipped' &&
          _notifiedDoneDownloadIds.add(job.id)) {
        shouldRefreshReceived = true;
        final leaf = displayTransferFileName(
          job.fileName.isNotEmpty ? job.fileName : job.jobName,
        );
        if (leaf.isNotEmpty) latestDownloadedName = leaf;
      }
    }
    if (shouldRefreshReceived) {
      unawaited(_refreshReceivedFiles());
      if (latestDownloadedName != null) {
        showToast('已下载「$latestDownloadedName」，可在「已接收」中查看或保存');
      }
    }
  }

  /// Protects both the file-transfer FFI and (when in-session) the parent
  /// remote-desktop [gFFI] against Android's background-disconnect guard while
  /// native photo/document pickers or export sheets are open.
  Future<T> _runSystemPicker<T>(Future<T> Function() action) async {
    _ffi.ffiModel.beginAndroidDocumentPicker();
    if (widget.isolatedSession && !identical(_ffi, gFFI)) {
      gFFI.ffiModel.beginAndroidDocumentPicker();
    }
    try {
      return await action();
    } finally {
      _ffi.ffiModel.endAndroidDocumentPicker();
      if (widget.isolatedSession && !identical(_ffi, gFFI)) {
        gFFI.ffiModel.endAndroidDocumentPicker();
      }
    }
  }

  bool _ensureUploadReady() {
    if (_ffi.closed) {
      showToast('文件传输连接已断开，请返回重试');
      return false;
    }
    if (!_isConnected) {
      showToast('正在连接电脑，请稍候再试');
      return false;
    }
    if (_isRemoteWindows && _remote.directory.value.path.trim() == '/') {
      showToast('请先选择一个电脑目录（如「桌面」或「下载」）');
      return false;
    }
    return true;
  }

  Future<void> _pickAndSendMedia() async {
    if (_pickerInFlight || _stagingUploads || !_ensureUploadReady()) return;
    _pickerInFlight = true;
    try {
      final picker = ImagePicker();
      final picked = await _runSystemPicker(() => picker.pickMultipleMedia());
      if (!mounted || _ffi.closed || picked.isEmpty) return;

      final candidates = <(String path, String rawName, int size)>[];
      for (final xfile in picked) {
        final filePath = xfile.path;
        if (filePath.isEmpty) continue;
        final f = File(filePath);
        if (!await f.exists()) continue;
        final stat = await f.stat();
        final rawName =
            xfile.name.isNotEmpty ? xfile.name : p.basename(filePath);
        candidates.add((filePath, rawName, stat.size));
      }
      await _enqueueLocalUploads(candidates, label: '照片/视频');
    } catch (e) {
      debugPrint('Failed to pick media for upload: $e');
      if (mounted) {
        showToast('无法打开相册，请检查相册权限');
      }
    } finally {
      _pickerInFlight = false;
    }
  }

  Future<void> _pickAndSendFiles() async {
    if (_pickerInFlight || _stagingUploads || !_ensureUploadReady()) return;
    _pickerInFlight = true;
    try {
      if (Platform.isAndroid) {
        await _pickAndSendFilesAndroidSaf();
      } else {
        await _pickAndSendFilesStandard();
      }
    } catch (e) {
      debugPrint('Failed to pick files for upload: $e');
      if (mounted) {
        showToast('无法打开文件选择器，请重试');
      }
    } finally {
      _pickerInFlight = false;
    }
  }

  /// Uses Android's zero-permission SAF (`ACTION_OPEN_DOCUMENT`) channel so
  /// multi-file upload works on Android 5.1–16 (SDK 22–36) even though
  /// `READ_EXTERNAL_STORAGE` is intentionally stripped from AndroidManifest.
  Future<void> _pickAndSendFilesAndroidSaf() async {
    final selected = await _runSystemPicker(
      () => gFFI.invokeMethodWithResult<List<dynamic>>(
        AndroidChannel.kPickImportFiles,
      ),
    );
    if (!mounted || _ffi.closed || selected == null || selected.isEmpty) return;

    setState(() => _stagingUploads = true);
    final candidates = <(String path, String rawName, int size)>[];
    var importFailed = 0;
    try {
      final staging = await _ensureUploadStagingDir();
      for (final item in selected) {
        if (!mounted || _ffi.closed) return;
        final map = item as Map<dynamic, dynamic>;
        final uri = map['uri'] as String?;
        final rawName = (map['name'] as String?)?.trim() ?? '';
        if (uri == null || uri.isEmpty) {
          importFailed++;
          continue;
        }
        final safeLocalName = sanitizeTransferFileName(
          rawName.isNotEmpty ? rawName : 'file',
          isRemoteWindows: false,
          fallbackPrefix: 'upload',
        );
        final slotDir = Directory(p.join(staging.path, const Uuid().v4()));
        await slotDir.create(recursive: true);
        final stagedPath = p.join(slotDir.path, safeLocalName);
        try {
          final ok = await gFFI.invokeMethod(AndroidChannel.kImportFile, {
            'uri': uri,
            'path': stagedPath,
            'overwrite': true,
          });
          if (ok == true) {
            final f = File(stagedPath);
            if (await f.exists()) {
              final stat = await f.stat();
              candidates.add((
                stagedPath,
                rawName.isNotEmpty ? rawName : safeLocalName,
                stat.size,
              ));
            } else {
              importFailed++;
            }
          } else {
            importFailed++;
          }
        } catch (e) {
          importFailed++;
          debugPrint('Android SAF import failed for $rawName: $e');
        }
      }
    } finally {
      if (mounted) {
        setState(() => _stagingUploads = false);
      }
    }

    if (candidates.isNotEmpty) {
      await _enqueueLocalUploads(candidates, label: '文件');
    }
    if (importFailed > 0 && mounted) {
      showToast(
        candidates.isEmpty
            ? '读取所选文件失败，请重试'
            : '有 $importFailed 个文件读取失败，其余已开始发送',
      );
    }
  }

  Future<void> _pickAndSendFilesStandard() async {
    final result = await _runSystemPicker(
      () => FilePicker.platform.pickFiles(allowMultiple: true),
    );
    if (!mounted || _ffi.closed || result == null || result.files.isEmpty) {
      return;
    }

    final candidates = <(String path, String rawName, int size)>[];
    for (final pf in result.files) {
      String? filePath = pf.path;
      int size = pf.size;
      if ((filePath == null || filePath.isEmpty) && pf.bytes != null) {
        final staging = await _ensureUploadStagingDir();
        final safeName = sanitizeTransferFileName(
          pf.name,
          isRemoteWindows: false,
          fallbackPrefix: 'upload',
        );
        final slotDir = Directory(p.join(staging.path, const Uuid().v4()));
        await slotDir.create(recursive: true);
        final staged = File(p.join(slotDir.path, safeName));
        await staged.writeAsBytes(pf.bytes!, flush: true);
        filePath = staged.path;
        size = pf.bytes!.length;
      }
      if (filePath == null || filePath.isEmpty) continue;
      final f = File(filePath);
      if (!await f.exists()) continue;
      if (size <= 0) {
        size = (await f.stat()).size;
      }
      final rawName = pf.name.isNotEmpty ? pf.name : p.basename(filePath);
      candidates.add((filePath, rawName, size));
    }
    await _enqueueLocalUploads(candidates, label: '文件');
  }

  /// Creates staging directory inside app-scoped storage so Android's
  /// `MainActivity.canonicalAppScopedFile` accepts `IMPORT_FILE` writes.
  Future<Directory> _ensureUploadStagingDir() async {
    final existing = _uploadStagingDir;
    if (existing != null && await existing.exists()) return existing;
    final root = await ensureMobileAppScopedStorageRoot();
    final dir = Directory(
      p.join(root.path, kMobileUploadStagingDirName, const Uuid().v4()),
    );
    await dir.create(recursive: true);
    _uploadStagingDir = dir;
    return dir;
  }

  Future<void> _enqueueLocalUploads(
    List<(String path, String rawName, int size)> candidates, {
    required String label,
  }) async {
    if (candidates.isEmpty || !mounted || !_ensureUploadReady()) return;
    final isWin = _isRemoteWindows;
    final sanitized = candidates
        .map((c) => sanitizeTransferFileName(c.$2, isRemoteWindows: isWin))
        .toList(growable: false);
    final uniqueNames = deduplicateBatchFileNames(
      sanitized,
      caseInsensitive: isWin,
    );

    final selected = SelectedItems(isLocal: true);
    for (var i = 0; i < candidates.length; i++) {
      final (localPath, _, size) = candidates[i];
      final entry = Entry()
        ..entryType = 4 // File
        ..name = uniqueNames[i]
        ..path = localPath
        ..size = size;
      selected.add(entry);
    }

    final effectiveHome = _resolvedRemoteHome.isNotEmpty
        ? _resolvedRemoteHome
        : _remote.options.value.home;
    final remoteData = DirectoryData(
      _remote.directory.value,
      DirectoryOptions(
        home: effectiveHome,
        showHidden: _remote.options.value.showHidden,
        isWindows: isWin,
      ),
    );
    await model.localController.sendFiles(selected, remoteData);

    final targetLabel = formatRemoteDirShortLabel(
      currentPath: _remote.directory.value.path,
      homePath: effectiveHome,
      isWindows: isWin,
    );
    showToast('已开始发送 ${candidates.length} 个$label到「$targetLabel」');
  }

  Future<bool> _openRemoteDirectory(
    String targetPath, {
    bool isBack = false,
    bool showErrorToast = true,
  }) async {
    if (_remoteNavBusy || !_isConnected) return false;
    _userNavigatedRemote = true;
    setState(() => _remoteNavBusy = true);
    try {
      final ok = await _remote.openDirectory(targetPath, isBack: isBack);
      if (!ok && showErrorToast && mounted) {
        showToast('无法打开该目录');
      }
      return ok;
    } catch (_) {
      if (showErrorToast && mounted) showToast('目录访问失败');
      return false;
    } finally {
      if (mounted) {
        setState(() {
          _remoteNavBusy = false;
          _selectedRemotePaths.clear();
        });
      }
    }
  }

  Future<void> _openQuickRemoteDir(RemoteQuickDir quick) async {
    final ok = await _openRemoteDirectory(
      quick.path,
      showErrorToast: quick.id != 'home',
    );
    if (!ok && quick.id == 'home' && mounted && _isConnected) {
      // Cached home became stale (e.g. host OS reinstalled): query live home.
      final recovered = await _openRemoteDirectory('');
      if (recovered && mounted) {
        final liveHome = _remote.directory.value.path.trim();
        if (liveHome.isNotEmpty) {
          _applyVerifiedRemoteHome(liveHome);
          setState(() {});
        }
      }
    }
  }

  Future<void> _goBackRemoteDirectory() async {
    if (_remoteNavBusy || !_isConnected || _remote.history.isEmpty) return;
    String? target;
    while (_remote.history.isNotEmpty) {
      final candidate = _remote.history.removeLast();
      if (candidate.isNotEmpty && candidate != _remote.directory.value.path) {
        target = candidate;
        break;
      }
    }
    if (target == null) return;
    await _openRemoteDirectory(target, isBack: true);
  }

  Future<void> _goParentRemoteDirectory() async {
    await _openRemoteDirectory('..');
  }

  Future<void> _refreshRemoteDirectory() async {
    if (_remoteNavBusy || !_isConnected) return;
    _userNavigatedRemote = true;
    setState(() => _remoteNavBusy = true);
    try {
      await _remote.refresh();
    } catch (_) {
      if (mounted) showToast('刷新目录失败');
    } finally {
      if (mounted) {
        setState(() {
          _remoteNavBusy = false;
          _selectedRemotePaths.clear();
        });
      }
    }
  }

  Future<void> _toggleRemoteShowHidden() async {
    if (_remoteNavBusy || !_isConnected) return;
    _remote.options.value.showHidden = !_remote.options.value.showHidden;
    _remote.options.refresh();
    await _refreshRemoteDirectory();
  }

  Future<void> _downloadRemoteEntries(List<Entry> entries) async {
    if (entries.isEmpty || !_isConnected) return;
    try {
      final receiveDir =
          _receivedRootDir ?? await ensureMobileReceivedDirectory();
      _receivedRootDir = receiveDir;
      final selected = SelectedItems(isLocal: false);
      for (final e in entries) {
        if (!e.isDrive) selected.add(e);
      }
      if (selected.items.isEmpty) return;

      final localTarget = DirectoryData(
        FileDirectory()..path = receiveDir.path,
        DirectoryOptions(
          home: receiveDir.path,
          showHidden: false,
          isWindows: false,
        ),
      );
      await _remote.sendFiles(selected, localTarget);
      if (!mounted) return;
      setState(() => _selectedRemotePaths.clear());
      showToast('已开始下载 ${selected.items.length} 项到手机');
    } catch (e) {
      debugPrint('Failed to start download: $e');
      if (mounted) showToast('启动下载失败，请重试');
    }
  }

  Future<void> _deleteSelectedRemoteEntries() async {
    final entries = _remote.directory.value.entries
        .where((e) => _selectedRemotePaths.contains(e.path))
        .toList(growable: false);
    if (entries.isEmpty) return;
    final selected = SelectedItems(isLocal: false);
    for (final e in entries) {
      selected.add(e);
    }
    await _remote.removeAction(selected);
    if (mounted) {
      setState(() => _selectedRemotePaths.clear());
    }
  }

  Future<void> _shareOrExportReceivedFile(LocalReceivedFile item) async {
    if (_shareInFlight) return;
    if (item.isDirectory) {
      if (!await Directory(item.path).exists()) {
        showToast('文件夹已不存在');
        await _refreshReceivedFiles();
        return;
      }
      if (Platform.isAndroid) {
        _shareInFlight = true;
        try {
          final result = await _runSystemPicker(
            () => gFFI.invokeMethodWithResult<Map<dynamic, dynamic>>(
              AndroidChannel.kExportFiles,
              {'paths': [item.path]},
            ),
          );
          final exported = result?['exported'] as int? ?? 0;
          final failed = result?['failed'] as int? ?? 0;
          if (mounted) {
            if (exported > 0 && failed > 0) {
              showToast('已导出 $exported 个文件，$failed 个失败');
            } else if (exported > 0) {
              showToast('已导出文件夹到手机');
            } else if (result != null && failed > 0) {
              showToast('导出失败，请重试');
            }
          }
        } catch (e) {
          debugPrint('Android export folder failed: $e');
          if (mounted) showToast('导出失败，请重试');
        } finally {
          _shareInFlight = false;
        }
      } else {
        await _openReceivedFolder(item);
      }
      return;
    }

    if (!await File(item.path).exists()) {
      showToast('文件已不存在');
      await _refreshReceivedFiles();
      return;
    }
    _shareInFlight = true;
    try {
      if (Platform.isIOS) {
        final ok = await MobileFileShareBridge.shareFileIOS(item.path);
        if (!ok && mounted) {
          showToast('文件已保存在「文件」App → 我的 iPhone → KapiDesk → KapiDeskReceived');
        }
        return;
      }
      if (Platform.isAndroid) {
        final exported = await _runSystemPicker(
          () => gFFI.invokeMethod(
            AndroidChannel.kExportFile,
            {'path': item.path},
          ),
        );
        if (exported == true && mounted) {
          showToast('已保存到手机');
        }
      }
    } catch (e) {
      debugPrint('Share/export received file failed: $e');
      if (mounted) showToast('保存失败，请重试');
    } finally {
      _shareInFlight = false;
    }
  }

  Future<void> _deleteReceivedFile(LocalReceivedFile item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1A1E2A),
        title: Text(
          item.isDirectory ? '删除本地文件夹' : '删除本地文件',
          style: const TextStyle(color: Colors.white),
        ),
        content: Text(
          item.isDirectory
              ? '确认删除手机上的文件夹「${item.name}」及其全部内容？（不影响远程电脑原文件）'
              : '确认删除手机上的「${item.name}」？（不影响远程电脑原文件）',
          style:
              TextStyle(color: Colors.white.withOpacity(0.78), fontSize: 13.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除', style: TextStyle(color: Color(0xFFFF6B7A))),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      if (item.isDirectory) {
        final d = Directory(item.path);
        if (await d.exists()) {
          await d.delete(recursive: true);
        }
      } else {
        final f = File(item.path);
        if (await f.exists()) {
          await f.delete();
        }
      }
      await _refreshReceivedFiles();
      if (mounted) showToast('已删除');
    } catch (e) {
      debugPrint('Delete received item failed: $e');
      if (mounted) showToast('删除失败');
    }
  }

  Future<void> _showCreateRemoteFolderDialog() async {
    if (!_isConnected ||
        (_isRemoteWindows && _remote.directory.value.path.trim() == '/')) {
      showToast('请先进入一个具体目录');
      return;
    }
    final isWin = _isRemoteWindows;
    final parentPath = _remote.directory.value.path;
    final existingNames = _remote.directory.value.entries
        .map((e) => isWin ? e.name.toLowerCase() : e.name)
        .toSet();
    final folderName = await showDialog<String>(
      context: context,
      builder: (_) => CreateRemoteFolderDialog(
        isRemoteWindows: isWin,
        existingNames: existingNames,
      ),
    );
    if (folderName == null ||
        folderName.isEmpty ||
        !mounted ||
        !_isConnected) {
      return;
    }
    final currentPath = _remote.directory.value.path;
    if (currentPath != parentPath) return;
    final target = joinRemotePath(
      currentPath,
      folderName,
      isWindows: _isRemoteWindows,
    );
    _remote.createDir(target);
  }

  Future<bool> _confirmLeaveIfBusy() async {
    final active = _activeJobCount;
    if (active <= 0) return true;
    final leave = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1A1E2A),
        title: const Text('文件仍在传输中', style: TextStyle(color: Colors.white)),
        content: Text(
          '当前还有 $active 个传输任务未完成，离开将中断传输。确定要离开吗？',
          style:
              TextStyle(color: Colors.white.withOpacity(0.78), fontSize: 13.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('继续传输'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('中断并离开',
                style: TextStyle(color: Color(0xFFFF6B7A))),
          ),
        ],
      ),
    );
    return leave == true;
  }

  Future<void> _handleBackPressed() async {
    if (_selectedRemotePaths.isNotEmpty) {
      setState(() => _selectedRemotePaths.clear());
      return;
    }
    if (_activeTab == MobileFileTransferTab.receivedAndJobs &&
        _receivedSubdirPath != null) {
      await _goUpReceivedFolder();
      return;
    }
    final hadActive = _activeJobCount > 0;
    if (!await _confirmLeaveIfBusy()) return;
    _closeThisPage(skipCloseConfirm: hadActive);
  }

  void _closeThisPage({bool skipCloseConfirm = false}) {
    if (widget.isolatedSession) {
      if (_isolatedClosed) return;
      _isolatedClosed = true;
      _ffi.dialogManager.dismissAll();
      if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
      return;
    }
    if (skipCloseConfirm || _ffi.closed) {
      closeConnection();
      return;
    }
    clientClose(_ffi.sessionId, _ffi);
  }

  @override
  Widget build(BuildContext context) {
    return WillPopScope(
      onWillPop: () async {
        if (_selectedRemotePaths.isNotEmpty) {
          setState(() => _selectedRemotePaths.clear());
          return false;
        }
        if (_activeTab == MobileFileTransferTab.receivedAndJobs &&
            _receivedSubdirPath != null) {
          await _goUpReceivedFolder();
          return false;
        }
        if (_activeTab == MobileFileTransferTab.downloadFromComputer &&
            _isConnected &&
            !_remoteNavBusy &&
            _remote.history.isNotEmpty) {
          unawaited(_goBackRemoteDirectory());
          return false;
        }
        final hadActive = _activeJobCount > 0;
        if (!await _confirmLeaveIfBusy()) {
          return false;
        }
        if (widget.isolatedSession) {
          return true;
        }
        _closeThisPage(skipCloseConfirm: hadActive);
        return false;
      },
      child: Obx(() {
        // Subscribe to peer_info readiness reactive flag so hostname/platform
        // updates trigger rebuilds alongside ChangeNotifier listener.
        _ffi.ffiModel.pi.isSet.value;
        final remoteDir = _remote.directory.value;
        final remoteOpts = _remote.options.value;
        final isWin = _isRemoteWindows;
        final jobs = model.jobController.jobTable
            .where((j) => j.type == JobType.transfer)
            .toList(growable: false);

        return MobileFileTransferView(
          peerName: _displayPeerName,
          isConnected: _isConnected,
          isDisconnected: _ffi.closed,
          isRemoteWindows: isWin,
          isIOSPlatform: Platform.isIOS,
          activeTab: _activeTab,
          remoteHomePath: _resolvedRemoteHome,
          remoteCurrentPath: remoteDir.path,
          remoteEntries: remoteDir.entries,
          remoteShowHidden: remoteOpts.showHidden,
          remoteSortBy: _remote.sortBy.value,
          remoteCanGoBack: _remote.history.isNotEmpty,
          remoteNavBusy: _remoteNavBusy,
          stagingUploads: _stagingUploads,
          selectedRemotePaths: _selectedRemotePaths,
          jobs: jobs,
          receivedFiles: _receivedFiles,
          receivedSubdirLabel: _receivedSubdirLabel,
          onClose: () => unawaited(_handleBackPressed()),
          onSelectTab: (tab) {
            setState(() => _activeTab = tab);
            if (tab == MobileFileTransferTab.receivedAndJobs) {
              unawaited(_refreshReceivedFiles());
            }
          },
          onSendPhotosAndVideos: _pickAndSendMedia,
          onSendFiles: _pickAndSendFiles,
          onOpenQuickDir: (quick) => unawaited(_openQuickRemoteDir(quick)),
          onOpenRemoteDir: (path) => unawaited(_openRemoteDirectory(path)),
          onRemoteGoBack: () => unawaited(_goBackRemoteDirectory()),
          onRemoteGoParent: () => unawaited(_goParentRemoteDirectory()),
          onRemoteRefresh: () => unawaited(_refreshRemoteDirectory()),
          onRemoteToggleHidden: () => unawaited(_toggleRemoteShowHidden()),
          onRemoteChangeSort: (sortBy) {
            final nextAsc =
                _remote.sortBy.value == sortBy ? !_remote.sortAscending : true;
            _remote.changeSortStyle(sortBy, ascending: nextAsc);
          },
          onRemoteCreateFolder: () =>
              unawaited(_showCreateRemoteFolderDialog()),
          onToggleSelectRemote: (entry) {
            if (entry.isDrive) return;
            setState(() {
              if (!_selectedRemotePaths.add(entry.path)) {
                _selectedRemotePaths.remove(entry.path);
              }
            });
          },
          onClearRemoteSelection: () =>
              setState(() => _selectedRemotePaths.clear()),
          onDownloadRemoteSingle: (entry) => _downloadRemoteEntries([entry]),
          onDownloadRemoteSelected: () {
            final chosen = remoteDir.entries
                .where((e) => _selectedRemotePaths.contains(e.path))
                .toList(growable: false);
            unawaited(_downloadRemoteEntries(chosen));
          },
          onRenameRemoteEntry: (entry) => _remote.renameAction(entry, false),
          onDeleteRemoteEntry: (entry) {
            final items = SelectedItems(isLocal: false)..add(entry);
            unawaited(_remote.removeAction(items));
          },
          onDeleteRemoteSelected: _deleteSelectedRemoteEntries,
          onCancelJob: (jobId) {
            model.jobController.updateJobStatus(
              jobId,
              error: 'cancel',
              state: JobState.done,
            );
            unawaited(model.jobController.cancelJob(jobId));
          },
          onClearFinishedJobs: () {
            model.jobController.jobTable.removeWhere(
              (j) =>
                  j.type == JobType.transfer &&
                  (j.state == JobState.done || j.state == JobState.error),
            );
          },
          onRefreshReceived: () => unawaited(_refreshReceivedFiles()),
          onOpenReceivedFolder: (folder) =>
              unawaited(_openReceivedFolder(folder)),
          onGoUpReceivedFolder: () => unawaited(_goUpReceivedFolder()),
          onShareReceivedFile: (file) =>
              unawaited(_shareOrExportReceivedFile(file)),
          onDeleteReceivedFile: (file) => unawaited(_deleteReceivedFile(file)),
        );
      }),
    );
  }
}

/// Pure presentation widget for UU-aligned mobile file transfer.
///
/// Split from [FileManagerPage] so all 3 tabs (发给电脑 / 从电脑下载 / 已接收),
/// quick directory chips, progress cards, received folder navigation, and
/// compact portrait/landscape viewports can be verified in headless tests.
class MobileFileTransferView extends StatelessWidget {
  final String peerName;
  final bool isConnected;
  final bool isDisconnected;
  final bool isRemoteWindows;
  final bool isIOSPlatform;
  final MobileFileTransferTab activeTab;
  final String remoteHomePath;
  final String remoteCurrentPath;
  final List<Entry> remoteEntries;
  final bool remoteShowHidden;
  final SortBy remoteSortBy;
  final bool remoteCanGoBack;
  final bool remoteNavBusy;
  final bool stagingUploads;
  final Set<String> selectedRemotePaths;
  final List<JobProgress> jobs;
  final List<LocalReceivedFile> receivedFiles;
  final String? receivedSubdirLabel;

  final VoidCallback onClose;
  final ValueChanged<MobileFileTransferTab> onSelectTab;
  final VoidCallback onSendPhotosAndVideos;
  final VoidCallback onSendFiles;
  final ValueChanged<RemoteQuickDir> onOpenQuickDir;
  final ValueChanged<String> onOpenRemoteDir;
  final VoidCallback onRemoteGoBack;
  final VoidCallback onRemoteGoParent;
  final VoidCallback onRemoteRefresh;
  final VoidCallback onRemoteToggleHidden;
  final ValueChanged<SortBy> onRemoteChangeSort;
  final VoidCallback onRemoteCreateFolder;
  final ValueChanged<Entry> onToggleSelectRemote;
  final VoidCallback onClearRemoteSelection;
  final ValueChanged<Entry> onDownloadRemoteSingle;
  final VoidCallback onDownloadRemoteSelected;
  final ValueChanged<Entry> onRenameRemoteEntry;
  final ValueChanged<Entry> onDeleteRemoteEntry;
  final VoidCallback onDeleteRemoteSelected;
  final ValueChanged<int> onCancelJob;
  final VoidCallback onClearFinishedJobs;
  final VoidCallback onRefreshReceived;
  final ValueChanged<LocalReceivedFile>? onOpenReceivedFolder;
  final VoidCallback? onGoUpReceivedFolder;
  final ValueChanged<LocalReceivedFile> onShareReceivedFile;
  final ValueChanged<LocalReceivedFile> onDeleteReceivedFile;

  const MobileFileTransferView({
    super.key,
    required this.peerName,
    required this.isConnected,
    this.isDisconnected = false,
    required this.isRemoteWindows,
    required this.isIOSPlatform,
    required this.activeTab,
    required this.remoteHomePath,
    required this.remoteCurrentPath,
    required this.remoteEntries,
    required this.remoteShowHidden,
    required this.remoteSortBy,
    required this.remoteCanGoBack,
    required this.remoteNavBusy,
    this.stagingUploads = false,
    required this.selectedRemotePaths,
    required this.jobs,
    required this.receivedFiles,
    this.receivedSubdirLabel,
    required this.onClose,
    required this.onSelectTab,
    required this.onSendPhotosAndVideos,
    required this.onSendFiles,
    required this.onOpenQuickDir,
    required this.onOpenRemoteDir,
    required this.onRemoteGoBack,
    required this.onRemoteGoParent,
    required this.onRemoteRefresh,
    required this.onRemoteToggleHidden,
    required this.onRemoteChangeSort,
    required this.onRemoteCreateFolder,
    required this.onToggleSelectRemote,
    required this.onClearRemoteSelection,
    required this.onDownloadRemoteSingle,
    required this.onDownloadRemoteSelected,
    required this.onRenameRemoteEntry,
    required this.onDeleteRemoteEntry,
    required this.onDeleteRemoteSelected,
    required this.onCancelJob,
    required this.onClearFinishedJobs,
    required this.onRefreshReceived,
    this.onOpenReceivedFolder,
    this.onGoUpReceivedFolder,
    required this.onShareReceivedFile,
    required this.onDeleteReceivedFile,
  });

  static const _bg = Color(0xFF0E1017);
  static const _surface = Color(0xFF171B26);
  static const _surfaceAlt = Color(0xFF1E2433);
  static const _accent = Color(0xFF3B82F6);
  static const _green = Color(0xFF22C55E);
  static const _amber = Color(0xFFF59E0B);
  static const _danger = Color(0xFFFF6B7A);

  int get _activeTransferCount => isDisconnected
      ? 0
      : jobs
          .where((j) =>
              j.state == JobState.inProgress || j.state == JobState.none)
          .length;

  @override
  Widget build(BuildContext context) {
    final quickDirs = resolveRemoteQuickDirs(
      homePath: remoteHomePath,
      isWindows: isRemoteWindows,
    );
    final shortTarget = formatRemoteDirShortLabel(
      currentPath: remoteCurrentPath,
      homePath: remoteHomePath,
      isWindows: isRemoteWindows,
    );

    return Scaffold(
      backgroundColor: _bg,
      body: SafeArea(
        child: Column(
          children: [
            _buildHeader(),
            _buildTabBar(),
            Expanded(
              child: IndexedStack(
                index: activeTab.index,
                children: [
                  _buildSendTab(quickDirs, shortTarget),
                  _buildDownloadTab(quickDirs),
                  _buildReceivedTab(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader() {
    final Color statusDotColor;
    final String statusText;
    if (isDisconnected) {
      statusDotColor = _danger;
      statusText = '文件通道已断开';
    } else if (isConnected) {
      statusDotColor = _green;
      statusText = '文件通道已连接';
    } else {
      statusDotColor = _amber;
      statusText = '正在连接电脑…';
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(6, 6, 12, 6),
      decoration: BoxDecoration(
        color: _bg,
        border: Border(
          bottom: BorderSide(color: Colors.white.withOpacity(0.07), width: 0.7),
        ),
      ),
      child: Row(
        children: [
          IconButton(
            key: const ValueKey('ft-back-btn'),
            icon: const Icon(Icons.arrow_back_ios_new_rounded,
                color: Colors.white, size: 19),
            onPressed: onClose,
            tooltip: '返回',
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  peerName.isNotEmpty ? peerName : '文件传输',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: statusDotColor,
                      ),
                    ),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        statusText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: isDisconnected
                              ? const Color(0xFFFF9AA4)
                              : Colors.white.withOpacity(0.62),
                          fontSize: 11.5,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (_activeTransferCount > 0) ...[
            const SizedBox(width: 6),
            InkWell(
              onTap: () => onSelectTab(MobileFileTransferTab.receivedAndJobs),
              borderRadius: BorderRadius.circular(999),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: _accent.withOpacity(0.18),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: _accent.withOpacity(0.45)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(
                      width: 11,
                      height: 11,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        color: Color(0xFF93C5FD),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '传输中 $_activeTransferCount',
                      style: const TextStyle(
                        color: Color(0xFF93C5FD),
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTabBar() {
    Widget tabItem({
      required Key key,
      required MobileFileTransferTab tab,
      required IconData icon,
      required String label,
      int badge = 0,
    }) {
      final selected = activeTab == tab;
      return Expanded(
        child: InkWell(
          key: key,
          onTap: () => onSelectTab(tab),
          borderRadius: BorderRadius.circular(10),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
            decoration: BoxDecoration(
              color: selected ? _accent : Colors.transparent,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  icon,
                  size: 15,
                  color:
                      selected ? Colors.white : Colors.white.withOpacity(0.68),
                ),
                const SizedBox(width: 4),
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      badge > 0 ? '$label ($badge)' : label,
                      maxLines: 1,
                      style: TextStyle(
                        color: selected
                            ? Colors.white
                            : Colors.white.withOpacity(0.75),
                        fontSize: 12.5,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: _surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white.withOpacity(0.08), width: 0.7),
        ),
        child: Row(
          children: [
            tabItem(
              key: const ValueKey('ft-tab-send'),
              tab: MobileFileTransferTab.sendToComputer,
              icon: Icons.upload_rounded,
              label: '发给电脑',
            ),
            tabItem(
              key: const ValueKey('ft-tab-download'),
              tab: MobileFileTransferTab.downloadFromComputer,
              icon: Icons.download_rounded,
              label: '从电脑下载',
            ),
            tabItem(
              key: const ValueKey('ft-tab-received'),
              tab: MobileFileTransferTab.receivedAndJobs,
              icon: Icons.folder_special_rounded,
              label: '已接收',
              badge: _activeTransferCount > 0
                  ? _activeTransferCount
                  : receivedFiles.length,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSendTab(List<RemoteQuickDir> quickDirs, String shortTarget) {
    final uploadJobs = jobs.reversed.take(6).toList(growable: false);
    final canUpload = isConnected &&
        !isDisconnected &&
        !(isRemoteWindows && remoteCurrentPath.trim() == '/');

    return ListView(
      key: const ValueKey('ft-page-send'),
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 20),
      children: [
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: _surface,
            borderRadius: BorderRadius.circular(14),
            border:
                Border.all(color: Colors.white.withOpacity(0.08), width: 0.8),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.computer_rounded,
                      size: 15, color: Colors.white.withOpacity(0.7)),
                  const SizedBox(width: 6),
                  Text(
                    '电脑接收位置',
                    style: TextStyle(
                      color: Colors.white.withOpacity(0.68),
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const Spacer(),
                  InkWell(
                    key: const ValueKey('ft-change-target-dir-btn'),
                    onTap: () =>
                        onSelectTab(MobileFileTransferTab.downloadFromComputer),
                    borderRadius: BorderRadius.circular(6),
                    child: const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '浏览目录',
                            style: TextStyle(
                              color: Color(0xFF60A5FA),
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          Icon(Icons.chevron_right_rounded,
                              size: 16, color: Color(0xFF60A5FA)),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                isDisconnected
                    ? '连接已断开，请返回重新进入'
                    : (isConnected
                        ? '$shortTarget · $remoteCurrentPath'
                        : '等待电脑返回默认目录…'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (quickDirs.isNotEmpty) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final q in quickDirs)
                      _buildQuickDirChip(q, keyPrefix: 'ft-quick-dir-send'),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: _buildPrimarySendCard(
                key: const ValueKey('ft-send-media-btn'),
                icon: Icons.photo_library_rounded,
                gradient: const [Color(0xFF3B82F6), Color(0xFF2563EB)],
                title: '发送照片 & 视频',
                subtitle: '从手机相册批量多选',
                enabled: canUpload && !stagingUploads,
                onTap: onSendPhotosAndVideos,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _buildPrimarySendCard(
                key: const ValueKey('ft-send-files-btn'),
                icon: Icons.description_rounded,
                gradient: const [Color(0xFF0EA5E9), Color(0xFF0284C7)],
                title: '发送文件',
                subtitle: isIOSPlatform ? '从「文件」App 选取' : '从手机存储选取任意文件',
                enabled: canUpload && !stagingUploads,
                onTap: onSendFiles,
              ),
            ),
          ],
        ),
        if (stagingUploads) ...[
          const SizedBox(height: 10),
          Container(
            key: const ValueKey('ft-staging-uploads-banner'),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: _accent.withOpacity(0.14),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: _accent.withOpacity(0.36)),
            ),
            child: Row(
              children: [
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Color(0xFF93C5FD),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '正在读取所选文件，准备发送…',
                    style: TextStyle(
                      color: Colors.white.withOpacity(0.88),
                      fontSize: 12.5,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (isDisconnected) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: _danger.withOpacity(0.12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: _danger.withOpacity(0.35)),
            ),
            child: Row(
              children: [
                const Icon(Icons.link_off_rounded, size: 16, color: _danger),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '文件传输连接已断开，请返回后重新打开「传文件」',
                    style: TextStyle(
                      color: Colors.white.withOpacity(0.86),
                      fontSize: 12.5,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ] else if (!isConnected) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: _amber.withOpacity(0.12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: _amber.withOpacity(0.32)),
            ),
            child: Row(
              children: [
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: _amber,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '正在建立文件传输通道，连接完成后即可立即发送…',
                    style: TextStyle(
                      color: Colors.white.withOpacity(0.86),
                      fontSize: 12.5,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (uploadJobs.isNotEmpty) ...[
          const SizedBox(height: 16),
          Row(
            children: [
              Text(
                '最近传输',
                style: TextStyle(
                  color: Colors.white.withOpacity(0.75),
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              InkWell(
                onTap: () => onSelectTab(MobileFileTransferTab.receivedAndJobs),
                child: const Text(
                  '查看全部',
                  style: TextStyle(color: Color(0xFF60A5FA), fontSize: 12),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          for (final job in uploadJobs) ...[
            _buildJobCard(job, keyPrefix: 'ft-send-job'),
            const SizedBox(height: 8),
          ],
        ],
      ],
    );
  }

  Widget _buildPrimarySendCard({
    required Key key,
    required IconData icon,
    required List<Color> gradient,
    required String title,
    required String subtitle,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return Opacity(
      opacity: enabled ? 1.0 : 0.48,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: key,
          onTap: onTap,
          borderRadius: BorderRadius.circular(16),
          child: Ink(
            padding: const EdgeInsets.fromLTRB(12, 16, 12, 15),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  gradient[0].withOpacity(0.24),
                  _surface,
                ],
              ),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: gradient[0].withOpacity(0.45),
                width: 1.0,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(colors: gradient),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(icon, color: Colors.white, size: 22),
                ),
                const SizedBox(height: 12),
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.60),
                    fontSize: 11.5,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildQuickDirChip(
    RemoteQuickDir quick, {
    required String keyPrefix,
  }) {
    final active = normalizeRemotePathForCompare(
          remoteCurrentPath,
          isWindows: isRemoteWindows,
        ) ==
        normalizeRemotePathForCompare(
          quick.path,
          isWindows: isRemoteWindows,
        );
    final IconData icon;
    switch (quick.id) {
      case 'desktop':
        icon = Icons.desktop_mac_outlined;
        break;
      case 'downloads':
        icon = Icons.download_for_offline_outlined;
        break;
      case 'drives':
        icon = Icons.storage_rounded;
        break;
      default:
        icon = Icons.home_outlined;
    }

    return InkWell(
      key: ValueKey('$keyPrefix-${quick.id}'),
      onTap: isConnected && !isDisconnected ? () => onOpenQuickDir(quick) : null,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: active ? _accent.withOpacity(0.22) : _surfaceAlt,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: active
                ? _accent.withOpacity(0.75)
                : Colors.white.withOpacity(0.1),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 14,
              color: active
                  ? const Color(0xFF93C5FD)
                  : Colors.white.withOpacity(0.75),
            ),
            const SizedBox(width: 5),
            Text(
              quick.label,
              style: TextStyle(
                color: active
                    ? const Color(0xFFDBEAFE)
                    : Colors.white.withOpacity(0.86),
                fontSize: 12,
                fontWeight: active ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDownloadTab(List<RemoteQuickDir> quickDirs) {
    final selectedCount = selectedRemotePaths.length;
    final canNavigate = isConnected && !isDisconnected;
    final canGoBack = remoteCanGoBack && canNavigate;
    return Column(
      key: const ValueKey('ft-page-download'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (quickDirs.isNotEmpty)
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var i = 0; i < quickDirs.length; i++) ...[
                        if (i > 0) const SizedBox(width: 8),
                        _buildQuickDirChip(
                          quickDirs[i],
                          keyPrefix: 'ft-quick-dir-dl',
                        ),
                      ],
                    ],
                  ),
                ),
              const SizedBox(height: 8),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: _surface,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: Colors.white.withOpacity(0.08),
                    width: 0.7,
                  ),
                ),
                child: Row(
                  children: [
                    IconButton(
                      key: const ValueKey('ft-remote-back-btn'),
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 32, minHeight: 32),
                      icon: Icon(
                        Icons.arrow_back_rounded,
                        size: 18,
                        color: canGoBack
                            ? Colors.white
                            : Colors.white.withOpacity(0.28),
                      ),
                      onPressed: canGoBack ? onRemoteGoBack : null,
                      tooltip: '返回上级历史',
                    ),
                    IconButton(
                      key: const ValueKey('ft-remote-parent-btn'),
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 32, minHeight: 32),
                      icon: Icon(
                        Icons.arrow_upward_rounded,
                        size: 18,
                        color: canNavigate
                            ? Colors.white70
                            : Colors.white.withOpacity(0.28),
                      ),
                      onPressed: canNavigate ? onRemoteGoParent : null,
                      tooltip: '上一级目录',
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        isDisconnected
                            ? '文件通道已断开'
                            : (remoteCurrentPath.isNotEmpty
                                ? remoteCurrentPath
                                : '正在读取电脑目录…'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: Colors.white.withOpacity(0.86),
                          fontSize: 12,
                        ),
                      ),
                    ),
                    PopupMenuButton<String>(
                      enabled: canNavigate,
                      icon: Icon(
                        Icons.more_horiz_rounded,
                        color: canNavigate
                            ? Colors.white70
                            : Colors.white.withOpacity(0.28),
                        size: 19,
                      ),
                      color: const Color(0xFF1F2433),
                      onSelected: (v) {
                        if (v == 'refresh') {
                          onRemoteRefresh();
                        } else if (v == 'new_folder') {
                          onRemoteCreateFolder();
                        } else if (v == 'hidden') {
                          onRemoteToggleHidden();
                        } else if (v == 'use_for_upload') {
                          onSelectTab(MobileFileTransferTab.sendToComputer);
                        } else if (v.startsWith('sort_')) {
                          final name = v.substring(5);
                          final s = SortBy.values.firstWhere(
                            (e) => e.name == name,
                            orElse: () => SortBy.name,
                          );
                          onRemoteChangeSort(s);
                        }
                      },
                      itemBuilder: (_) => [
                        const PopupMenuItem(
                          value: 'use_for_upload',
                          child: Text('设为手机上传目标目录',
                              style: TextStyle(color: Color(0xFF93C5FD))),
                        ),
                        const PopupMenuItem(
                          value: 'refresh',
                          child: Text('刷新目录',
                              style: TextStyle(color: Colors.white)),
                        ),
                        const PopupMenuItem(
                          value: 'new_folder',
                          child: Text('新建文件夹',
                              style: TextStyle(color: Colors.white)),
                        ),
                        PopupMenuItem(
                          value: 'hidden',
                          child: Text(
                            remoteShowHidden ? '隐藏系统隐藏文件' : '显示隐藏文件',
                            style: const TextStyle(color: Colors.white),
                          ),
                        ),
                        const PopupMenuDivider(),
                        PopupMenuItem(
                          value: 'sort_name',
                          child: Text(
                            '按名称排序${remoteSortBy == SortBy.name ? " ✓" : ""}',
                            style: const TextStyle(color: Colors.white),
                          ),
                        ),
                        PopupMenuItem(
                          value: 'sort_modified',
                          child: Text(
                            '按修改时间排序${remoteSortBy == SortBy.modified ? " ✓" : ""}',
                            style: const TextStyle(color: Colors.white),
                          ),
                        ),
                        PopupMenuItem(
                          value: 'sort_size',
                          child: Text(
                            '按大小排序${remoteSortBy == SortBy.size ? " ✓" : ""}',
                            style: const TextStyle(color: Colors.white),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (remoteNavBusy)
          const LinearProgressIndicator(
            minHeight: 2,
            color: _accent,
            backgroundColor: Colors.transparent,
          ),
        Expanded(
          child: isDisconnected
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.link_off_rounded,
                          size: 38, color: _danger),
                      const SizedBox(height: 10),
                      Text(
                        '文件传输连接已断开，请返回重试',
                        style: TextStyle(
                          color: Colors.white.withOpacity(0.72),
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                )
              : !isConnected
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const CircularProgressIndicator(color: _accent),
                          const SizedBox(height: 12),
                          Text(
                            '正在连接远程电脑文件系统…',
                            style: TextStyle(
                              color: Colors.white.withOpacity(0.68),
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ),
                    )
                  : remoteEntries.isEmpty
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.folder_open_rounded,
                                  size: 40,
                                  color: Colors.white.withOpacity(0.28)),
                              const SizedBox(height: 8),
                              Text(
                                '当前目录为空',
                                style: TextStyle(
                                  color: Colors.white.withOpacity(0.58),
                                  fontSize: 13,
                                ),
                              ),
                            ],
                          ),
                        )
                      : ListView.separated(
                          padding: EdgeInsets.fromLTRB(
                              12, 2, 12, selectedCount > 0 ? 16 : 18),
                          itemCount: remoteEntries.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(height: 6),
                          itemBuilder: (ctx, idx) =>
                              _buildRemoteEntryTile(remoteEntries[idx]),
                        ),
        ),
        if (selectedCount > 0 && !isDisconnected)
          _buildDownloadSelectionBar(selectedCount),
      ],
    );
  }

  Widget _buildRemoteEntryTile(Entry entry) {
    final selected = selectedRemotePaths.contains(entry.path);
    final category = entry.isFile
        ? classifyFileCategory(entry.name)
        : MobileFileCategory.other;

    return Material(
      color: selected ? _accent.withOpacity(0.16) : _surface,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () {
          if (entry.isDirectory || entry.isDrive) {
            onOpenRemoteDir(entry.path);
          } else {
            onToggleSelectRemote(entry);
          }
        },
        onLongPress:
            entry.isDrive ? null : () => onToggleSelectRemote(entry),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected
                  ? _accent.withOpacity(0.70)
                  : Colors.white.withOpacity(0.06),
              width: 0.8,
            ),
          ),
          child: Row(
            children: [
              if (!entry.isDrive && (entry.isFile || selected))
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Icon(
                    selected
                        ? Icons.check_circle_rounded
                        : Icons.radio_button_unchecked_rounded,
                    size: 20,
                    color: selected
                        ? _accent
                        : Colors.white.withOpacity(0.32),
                  ),
                ),
              _buildEntryLeadingIcon(
                isDrive: entry.isDrive,
                isDir: entry.isDirectory,
                category: category,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      entry.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    if (!entry.isDrive) ...[
                      const SizedBox(height: 2),
                      Text(
                        entry.isFile
                            ? '${formatTransferBytes(entry.size)} · ${_formatTimestamp(entry.lastModified())}'
                            : '文件夹 · 长按可多选下载',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: Colors.white.withOpacity(0.50),
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (entry.isFile)
                IconButton(
                  key: ValueKey('ft-dl-single-${entry.name}'),
                  visualDensity: VisualDensity.compact,
                  tooltip: '下载到手机',
                  icon: const Icon(Icons.download_rounded,
                      color: Color(0xFF60A5FA), size: 20),
                  onPressed: () => onDownloadRemoteSingle(entry),
                )
              else if (entry.isDirectory || entry.isDrive)
                Icon(Icons.chevron_right_rounded,
                    color: Colors.white.withOpacity(0.38), size: 20),
              if (!entry.isDrive)
                PopupMenuButton<String>(
                  padding: EdgeInsets.zero,
                  icon: Icon(Icons.more_vert_rounded,
                      color: Colors.white.withOpacity(0.48), size: 18),
                  color: const Color(0xFF1F2433),
                  onSelected: (action) {
                    if (action == 'download') {
                      onDownloadRemoteSingle(entry);
                    } else if (action == 'rename') {
                      onRenameRemoteEntry(entry);
                    } else if (action == 'delete') {
                      onDeleteRemoteEntry(entry);
                    }
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(
                      value: 'download',
                      child: Text('下载到手机',
                          style: TextStyle(color: Color(0xFF93C5FD))),
                    ),
                    const PopupMenuItem(
                      value: 'rename',
                      child:
                          Text('重命名', style: TextStyle(color: Colors.white)),
                    ),
                    const PopupMenuItem(
                      value: 'delete',
                      child: Text('删除', style: TextStyle(color: _danger)),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDownloadSelectionBar(int count) {
    return Container(
      key: const ValueKey('ft-download-action-bar'),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: const Color(0xFF141824),
        border: Border(
          top: BorderSide(color: Colors.white.withOpacity(0.10), width: 0.8),
        ),
      ),
      child: Row(
        children: [
          IconButton(
            key: const ValueKey('ft-download-cancel-btn'),
            tooltip: '取消选择',
            icon: const Icon(Icons.close_rounded, color: Colors.white70),
            onPressed: onClearRemoteSelection,
          ),
          IconButton(
            key: const ValueKey('ft-download-delete-btn'),
            tooltip: '删除选中',
            icon: const Icon(Icons.delete_outline_rounded, color: _danger),
            onPressed: onDeleteRemoteSelected,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: ElevatedButton.icon(
              key: const ValueKey('ft-download-selected-btn'),
              style: ElevatedButton.styleFrom(
                backgroundColor: _accent,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 11),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(11),
                ),
              ),
              onPressed: onDownloadRemoteSelected,
              icon: const Icon(Icons.download_rounded, size: 18),
              label: Text(
                '下载到手机 ($count)',
                style: const TextStyle(
                    fontSize: 13.5, fontWeight: FontWeight.w600),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildReceivedTab() {
    final reversedJobs = jobs.reversed.toList(growable: false);
    final hasFinishedJobs = reversedJobs
        .any((j) => j.state == JobState.done || j.state == JobState.error);

    return ListView(
      key: const ValueKey('ft-page-received'),
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
      children: [
        if (reversedJobs.isNotEmpty) ...[
          Row(
            children: [
              Text(
                '传输队列 (${reversedJobs.length})',
                style: TextStyle(
                  color: Colors.white.withOpacity(0.78),
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              if (hasFinishedJobs)
                InkWell(
                  key: const ValueKey('ft-clear-finished-btn'),
                  onTap: onClearFinishedJobs,
                  child: Text(
                    '清空已完成',
                    style: TextStyle(
                      color: Colors.white.withOpacity(0.55),
                      fontSize: 12,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          for (final job in reversedJobs) ...[
            _buildJobCard(job, keyPrefix: 'ft-job'),
            const SizedBox(height: 8),
          ],
          const SizedBox(height: 10),
        ],
        Row(
          children: [
            Text(
              '手机已接收 (${receivedFiles.length})',
              style: TextStyle(
                color: Colors.white.withOpacity(0.78),
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            const Spacer(),
            InkWell(
              onTap: onRefreshReceived,
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.refresh_rounded,
                      size: 14, color: Color(0xFF60A5FA)),
                  SizedBox(width: 3),
                  Text('刷新',
                      style:
                          TextStyle(color: Color(0xFF60A5FA), fontSize: 12)),
                ],
              ),
            ),
          ],
        ),
        if (receivedSubdirLabel != null) ...[
          const SizedBox(height: 8),
          InkWell(
            key: const ValueKey('ft-received-go-up-btn'),
            onTap: onGoUpReceivedFolder,
            borderRadius: BorderRadius.circular(10),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: _surfaceAlt,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: Colors.white.withOpacity(0.08),
                  width: 0.7,
                ),
              ),
              child: Row(
                children: [
                  const Icon(Icons.arrow_back_rounded,
                      size: 15, color: Color(0xFF93C5FD)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '返回上一级 · $receivedSubdirLabel',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFFDBEAFE),
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ] else if (isIOSPlatform) ...[
          const SizedBox(height: 4),
          Text(
            '可在下方一键存入相册/转发，也可在系统「文件」App → 我的 iPhone → KapiDesk → KapiDeskReceived 查看',
            style: TextStyle(
              color: Colors.white.withOpacity(0.48),
              fontSize: 11,
            ),
          ),
        ],
        const SizedBox(height: 8),
        if (receivedFiles.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 16),
            decoration: BoxDecoration(
              color: _surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                  color: Colors.white.withOpacity(0.06), width: 0.8),
            ),
            child: Column(
              children: [
                Icon(Icons.inbox_rounded,
                    size: 36, color: Colors.white.withOpacity(0.28)),
                const SizedBox(height: 8),
                Text(
                  receivedSubdirLabel != null
                      ? '该文件夹内没有文件'
                      : '还没有从电脑下载的文件',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.68),
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                if (receivedSubdirLabel == null) ...[
                  const SizedBox(height: 4),
                  Text(
                    '切换到「从电脑下载」勾选文件后即可高速传到手机',
                    style: TextStyle(
                      color: Colors.white.withOpacity(0.44),
                      fontSize: 11.5,
                    ),
                  ),
                ],
              ],
            ),
          )
        else
          for (final file in receivedFiles) ...[
            _buildReceivedFileCard(file),
            const SizedBox(height: 8),
          ],
      ],
    );
  }

  Widget _buildJobCard(JobProgress job, {required String keyPrefix}) {
    final isUpload = !job.isRemoteToLocal;
    final inProgress =
        job.state == JobState.inProgress || job.state == JobState.none;
    final isError = job.state == JobState.error;
    final isCanceled = job.state == JobState.done && job.err == 'cancel';
    final statusColor = isError
        ? _danger
        : (inProgress
            ? const Color(0xFF60A5FA)
            : (isCanceled ? Colors.white54 : _green));
    final progressVal = job.totalSize > 0
        ? job.percent.clamp(0.0, 1.0)
        : (inProgress ? null : 1.0);
    final labelName = displayTransferFileName(
      job.fileName.isNotEmpty ? job.fileName : job.jobName,
    );

    return Container(
      key: ValueKey('$keyPrefix-${job.id}'),
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: _surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isError
              ? _danger.withOpacity(0.35)
              : Colors.white.withOpacity(0.07),
          width: 0.8,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: (isUpload ? _accent : const Color(0xFF10B981))
                      .withOpacity(0.18),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  isUpload ? '发给电脑' : '下载到手机',
                  style: TextStyle(
                    color: isUpload
                        ? const Color(0xFF93C5FD)
                        : const Color(0xFF6EE7B7),
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  labelName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              if (inProgress)
                InkWell(
                  key: ValueKey('$keyPrefix-cancel-${job.id}'),
                  onTap: () => onCancelJob(job.id),
                  borderRadius: BorderRadius.circular(6),
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    child: Text(
                      '取消',
                      style: TextStyle(color: _danger, fontSize: 12),
                    ),
                  ),
                )
              else
                Icon(
                  isError
                      ? Icons.error_outline_rounded
                      : (isCanceled
                          ? Icons.cancel_outlined
                          : Icons.check_circle_rounded),
                  size: 17,
                  color: statusColor,
                ),
            ],
          ),
          const SizedBox(height: 6),
          if (inProgress) ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: progressVal,
                minHeight: 4,
                backgroundColor: Colors.white.withOpacity(0.08),
                color: _accent,
              ),
            ),
            const SizedBox(height: 5),
          ],
          Text(
            formatJobStatusLine(job),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: isError
                  ? const Color(0xFFFF9AA4)
                  : Colors.white.withOpacity(0.62),
              fontSize: 11.5,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildReceivedFileCard(LocalReceivedFile file) {
    final actionLabel = file.isDirectory
        ? (isIOSPlatform ? '打开' : '导出')
        : (isIOSPlatform ? '保存/分享' : '保存');

    return Material(
      color: _surface,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: file.isDirectory
            ? () => onOpenReceivedFolder?.call(file)
            : null,
        child: Container(
          key: ValueKey('ft-received-${file.name}'),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border:
                Border.all(color: Colors.white.withOpacity(0.07), width: 0.8),
          ),
          child: Row(
            children: [
              _buildEntryLeadingIcon(
                isDrive: false,
                isDir: file.isDirectory,
                category: file.category,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      file.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      file.isDirectory
                          ? '文件夹 · ${_formatTimestamp(file.modified)}'
                          : '${formatTransferBytes(file.size)} · ${_formatTimestamp(file.modified)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Colors.white.withOpacity(0.50),
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              InkWell(
                key: ValueKey('ft-share-${file.name}'),
                onTap: () => onShareReceivedFile(file),
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                  decoration: BoxDecoration(
                    color: _accent.withOpacity(0.18),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: _accent.withOpacity(0.45)),
                  ),
                  child: Text(
                    actionLabel,
                    style: const TextStyle(
                      color: Color(0xFF93C5FD),
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              IconButton(
                key: ValueKey('ft-delete-received-${file.name}'),
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.delete_outline_rounded,
                    size: 18, color: Colors.white.withOpacity(0.50)),
                onPressed: () => onDeleteReceivedFile(file),
                tooltip: '删除',
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEntryLeadingIcon({
    required bool isDrive,
    required bool isDir,
    required MobileFileCategory category,
  }) {
    final IconData icon;
    final Color color;
    if (isDrive) {
      icon = Icons.storage_rounded;
      color = const Color(0xFF94A3B8);
    } else if (isDir) {
      icon = Icons.folder_rounded;
      color = const Color(0xFFF59E0B);
    } else {
      switch (category) {
        case MobileFileCategory.image:
          icon = Icons.image_rounded;
          color = const Color(0xFF38BDF8);
          break;
        case MobileFileCategory.video:
          icon = Icons.videocam_rounded;
          color = const Color(0xFFA78BFA);
          break;
        case MobileFileCategory.audio:
          icon = Icons.audiotrack_rounded;
          color = const Color(0xFFFB7185);
          break;
        case MobileFileCategory.archive:
          icon = Icons.folder_zip_rounded;
          color = const Color(0xFFFBBF24);
          break;
        case MobileFileCategory.document:
          icon = Icons.description_rounded;
          color = const Color(0xFF60A5FA);
          break;
        case MobileFileCategory.other:
          icon = Icons.insert_drive_file_rounded;
          color = const Color(0xFF94A3B8);
          break;
      }
    }
    return Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(
        color: color.withOpacity(0.15),
        borderRadius: BorderRadius.circular(9),
      ),
      child: Icon(icon, color: color, size: 20),
    );
  }

  String _formatTimestamp(DateTime dt) {
    String two(int n) => n < 10 ? '0$n' : '$n';
    return '${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  }
}

/// Stateful dialog that owns its [TextEditingController] lifecycle so the
/// controller is disposed in [State.dispose] only after the dialog route's
/// exit transition finishes unmounting the [TextField].
@visibleForTesting
class CreateRemoteFolderDialog extends StatefulWidget {
  final bool isRemoteWindows;
  final Set<String> existingNames;

  const CreateRemoteFolderDialog({
    super.key,
    required this.isRemoteWindows,
    required this.existingNames,
  });

  @override
  State<CreateRemoteFolderDialog> createState() =>
      _CreateRemoteFolderDialogState();
}

class _CreateRemoteFolderDialogState extends State<CreateRemoteFolderDialog> {
  final TextEditingController _nameCtrl = TextEditingController();
  String? _errorText;

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final raw = _nameCtrl.text.trim();
    if (raw.isEmpty ||
        raw == '.' ||
        raw == '..' ||
        !PathUtil.validName(raw, widget.isRemoteWindows)) {
      setState(() => _errorText = '文件夹名称不合法');
      return;
    }
    final compareKey = widget.isRemoteWindows ? raw.toLowerCase() : raw;
    if (widget.existingNames.contains(compareKey)) {
      setState(() => _errorText = '当前目录已存在同名项');
      return;
    }
    Navigator.of(context).pop(raw);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: const Color(0xFF1A1E2A),
      title: const Text('新建文件夹', style: TextStyle(color: Colors.white)),
      content: TextField(
        key: const ValueKey('ft-create-folder-input'),
        controller: _nameCtrl,
        autofocus: true,
        style: const TextStyle(color: Colors.white),
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          hintText: '输入文件夹名称',
          hintStyle: TextStyle(color: Colors.white.withOpacity(0.4)),
          errorText: _errorText,
          enabledBorder: OutlineInputBorder(
            borderSide: BorderSide(color: Colors.white.withOpacity(0.2)),
            borderRadius: BorderRadius.circular(10),
          ),
          focusedBorder: OutlineInputBorder(
            borderSide: const BorderSide(color: Color(0xFF4C8DFF)),
            borderRadius: BorderRadius.circular(10),
          ),
        ),
        onChanged: (_) {
          if (_errorText != null) setState(() => _errorText = null);
        },
      ),
      actions: [
        TextButton(
          key: const ValueKey('ft-create-folder-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        TextButton(
          key: const ValueKey('ft-create-folder-confirm'),
          onPressed: _submit,
          child: const Text('创建'),
        ),
      ],
    );
  }
}
