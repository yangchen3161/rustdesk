import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/pages/file_manager_page.dart';
import 'package:flutter_hbb/mobile/pages/mobile_file_transfer_utils.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Mobile file transfer utilities', () {
    test('resolveRemoteQuickDirs builds macOS/POSIX and Windows shortcut lists', () {
      final macDirs = resolveRemoteQuickDirs(
        homePath: '/Users/yomi',
        isWindows: false,
      );
      expect(macDirs.map((d) => (d.id, d.label, d.path)).toList(), [
        ('desktop', '桌面', '/Users/yomi/Desktop'),
        ('downloads', '下载', '/Users/yomi/Downloads'),
        ('home', '主目录', '/Users/yomi'),
      ]);

      final winDirs = resolveRemoteQuickDirs(
        homePath: r'C:\Users\yomi\',
        isWindows: true,
      );
      expect(winDirs.map((d) => (d.id, d.label, d.path)).toList(), [
        ('desktop', '桌面', r'C:\Users\yomi\Desktop'),
        ('downloads', '下载', r'C:\Users\yomi\Downloads'),
        ('home', '主目录', r'C:\Users\yomi\'),
        ('drives', '磁盘', '/'),
      ]);
    });

    test('formatRemoteDirShortLabel resolves known shortcuts and leaf folders', () {
      expect(
        formatRemoteDirShortLabel(
          currentPath: '/Users/yomi/Desktop/',
          homePath: '/Users/yomi',
          isWindows: false,
        ),
        '桌面',
      );
      expect(
        formatRemoteDirShortLabel(
          currentPath: r'c:\users\yomi\downloads',
          homePath: r'C:\Users\yomi',
          isWindows: true,
        ),
        '下载',
      );
      expect(
        formatRemoteDirShortLabel(
          currentPath: r'D:\Projects\KapiDesk',
          homePath: r'C:\Users\yomi',
          isWindows: true,
        ),
        'KapiDesk',
      );
      expect(
        formatRemoteDirShortLabel(
          currentPath: '/',
          homePath: r'C:\Users\yomi',
          isWindows: true,
        ),
        '所有磁盘',
      );
    });

    test('sanitizeTransferFileName and deduplicateBatchFileNames guard remote OS rules', () {
      expect(
        sanitizeTransferFileName('a/b/报告:2026?.pdf ', isRemoteWindows: true),
        '报告_2026_.pdf',
      );
      expect(
        sanitizeTransferFileName('CON.txt', isRemoteWindows: true),
        '_CON.txt',
      );
      expect(
        sanitizeTransferFileName('CON.tar.gz', isRemoteWindows: true),
        '_CON.tar.gz',
      );
      expect(
        displayTransferFileName(r'C:\Users\yomi\Desktop\周报.pdf'),
        '周报.pdf',
      );
      expect(
        sanitizeTransferFileName('照片 01.HEIC', isRemoteWindows: false),
        '照片 01.HEIC',
      );
      expect(
        deduplicateBatchFileNames(
          ['IMG_001.JPG', 'img_001.jpg', 'IMG_001.JPG', 'doc.pdf'],
          caseInsensitive: true,
        ),
        ['IMG_001.JPG', 'img_001 (1).jpg', 'IMG_001 (2).JPG', 'doc.pdf'],
      );
    });

    test('formatTransferError and formatJobStatusLine produce actionable Chinese status', () {
      expect(formatTransferError('Permission denied'), contains('无写入权限'));
      expect(formatTransferError('one-way-file-transfer-tip'), contains('限制'));
      expect(formatTransferError('skipped'), '已跳过同名文件');

      final active = JobProgress()
        ..type = JobType.transfer
        ..state = JobState.inProgress
        ..finishedSize = 512 * 1024
        ..totalSize = 1024 * 1024
        ..speed = 2 * 1024 * 1024;
      expect(formatJobStatusLine(active), contains('50%'));
      expect(formatJobStatusLine(active), contains('2.0 MB/s'));

      final failed = JobProgress()
        ..type = JobType.transfer
        ..state = JobState.error
        ..err = 'No space left on device';
      expect(formatJobStatusLine(failed), contains('空间不足'));
    });

    test('listReceivedLocalFiles lists folders & files newest-first and hides dotfiles and .download/.digest temp files', () async {
      final dir = await Directory.systemTemp.createTemp('kapi_ft_test_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final hidden = File('${dir.path}/.DS_Store');
      await hidden.writeAsString('ignore');
      final inFlightDownload = File('${dir.path}/big.zip.download');
      await inFlightDownload.writeAsString('partial');
      final inFlightDigest = File('${dir.path}/big.zip.digest');
      await inFlightDigest.writeAsString('digest');
      final folder = Directory('${dir.path}/导出资料');
      await folder.create();
      final older = File('${dir.path}/notes.pdf');
      await older.writeAsBytes([1, 2, 3, 4]);
      await older.setLastModified(DateTime(2026, 12, 18, 10, 0));
      final newer = File('${dir.path}/photo.jpg');
      await newer.writeAsBytes([1, 2, 3, 4, 5, 6]);
      await newer.setLastModified(DateTime(2026, 12, 19, 9, 0));

      final listed = await listReceivedLocalFiles(dir);
      expect(listed.map((f) => f.name).toList(),
          ['导出资料', 'photo.jpg', 'notes.pdf']);
      expect(listed[0].isDirectory, isTrue);
      expect(listed[1].category, MobileFileCategory.image);
      expect(listed[2].category, MobileFileCategory.document);
    });
  });

  group('MobileFileTransferView UU-aligned widget flows', () {
    testWidgets(
      'supports Send tab (Desktop/Downloads chips + photos/files actions), Download tab (1-tap & multi-select), Received tab (progress + share/delete), and narrow 320x568/568x320 layouts',
      (tester) async {
        var activeTab = MobileFileTransferTab.sendToComputer;
        final selectedPaths = <String>{};
        var sendMediaTaps = 0;
        var sendFilesTaps = 0;
        String? quickOpenedPath;
        String? dirOpenedPath;
        Entry? singleDownloaded;
        var multiDownloadTaps = 0;
        int? canceledJobId;
        var clearedFinished = 0;
        LocalReceivedFile? sharedFile;
        LocalReceivedFile? deletedFile;

        final remoteEntries = [
          Entry()
            ..entryType = 1
            ..name = '项目文档'
            ..path = '/Users/yomi/Desktop/项目文档'
            ..modifiedTime = 1797600000,
          Entry()
            ..entryType = 4
            ..name = '周报.pdf'
            ..path = '/Users/yomi/Desktop/周报.pdf'
            ..size = 204800
            ..modifiedTime = 1797600000,
          Entry()
            ..entryType = 4
            ..name = '截图.png'
            ..path = '/Users/yomi/Desktop/截图.png'
            ..size = 512000
            ..modifiedTime = 1797600000,
        ];

        final jobs = [
          JobProgress()
            ..id = 11
            ..type = JobType.transfer
            ..state = JobState.inProgress
            ..isRemoteToLocal = false
            ..fileName = 'IMG_2026.HEIC'
            ..finishedSize = 1024 * 1024
            ..totalSize = 2 * 1024 * 1024
            ..speed = 4 * 1024 * 1024,
          JobProgress()
            ..id = 12
            ..type = JobType.transfer
            ..state = JobState.done
            ..isRemoteToLocal = true
            ..fileName = '周报.pdf'
            ..finishedSize = 204800
            ..totalSize = 204800,
        ];

        final received = [
          LocalReceivedFile(
            name: '项目资料',
            path: '/tmp/KapiDeskReceived/项目资料',
            size: 0,
            modified: DateTime(2026, 12, 19, 9, 20),
            category: MobileFileCategory.other,
            isDirectory: true,
          ),
          LocalReceivedFile(
            name: '周报.pdf',
            path: '/tmp/KapiDeskReceived/周报.pdf',
            size: 204800,
            modified: DateTime(2026, 12, 19, 9, 15),
            category: MobileFileCategory.document,
          ),
        ];

        LocalReceivedFile? openedReceivedFolder;
        late StateSetter outerSetState;
        Widget buildHarness({bool isIOS = true}) {
          return MaterialApp(
            home: StatefulBuilder(
              builder: (ctx, setState) {
                outerSetState = setState;
                return MobileFileTransferView(
                  peerName: "Yomi's Mac",
                  isConnected: true,
                  isRemoteWindows: false,
                  isIOSPlatform: isIOS,
                  activeTab: activeTab,
                  remoteHomePath: '/Users/yomi',
                  remoteCurrentPath: '/Users/yomi/Desktop',
                  remoteEntries: remoteEntries,
                  remoteShowHidden: false,
                  remoteSortBy: SortBy.name,
                  remoteCanGoBack: true,
                  remoteNavBusy: false,
                  selectedRemotePaths: selectedPaths,
                  jobs: jobs,
                  receivedFiles: received,
                  onClose: () {},
                  onSelectTab: (tab) => setState(() => activeTab = tab),
                  onSendPhotosAndVideos: () => sendMediaTaps++,
                  onSendFiles: () => sendFilesTaps++,
                  onOpenQuickDir: (q) => quickOpenedPath = q.path,
                  onOpenRemoteDir: (p) => dirOpenedPath = p,
                  onRemoteGoBack: () {},
                  onRemoteGoParent: () {},
                  onRemoteRefresh: () {},
                  onRemoteToggleHidden: () {},
                  onRemoteChangeSort: (_) {},
                  onRemoteCreateFolder: () {},
                  onToggleSelectRemote: (e) => setState(() {
                    if (!selectedPaths.add(e.path)) {
                      selectedPaths.remove(e.path);
                    }
                  }),
                  onClearRemoteSelection: () =>
                      setState(() => selectedPaths.clear()),
                  onDownloadRemoteSingle: (e) => singleDownloaded = e,
                  onDownloadRemoteSelected: () => multiDownloadTaps++,
                  onRenameRemoteEntry: (_) {},
                  onDeleteRemoteEntry: (_) {},
                  onDeleteRemoteSelected: () {},
                  onCancelJob: (id) => canceledJobId = id,
                  onClearFinishedJobs: () => clearedFinished++,
                  onRefreshReceived: () {},
                  onOpenReceivedFolder: (f) => openedReceivedFolder = f,
                  onShareReceivedFile: (f) => sharedFile = f,
                  onDeleteReceivedFile: (f) => deletedFile = f,
                );
              },
            ),
          );
        }

        // 1) Narrow 320x568 portrait viewport across all 3 tabs (zero overflow).
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(buildHarness(isIOS: true));
        await tester.pump(const Duration(milliseconds: 200));
        expect(tester.takeException(), isNull);
        expect(find.text("Yomi's Mac"), findsOneWidget);
        expect(find.text('发送照片 & 视频'), findsOneWidget);
        expect(find.text('发送文件'), findsOneWidget);
        expect(find.byKey(const ValueKey('ft-quick-dir-send-desktop')),
            findsOneWidget);
        expect(find.byKey(const ValueKey('ft-quick-dir-send-downloads')),
            findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('ft-send-media-btn')));
        await tester.tap(find.byKey(const ValueKey('ft-send-files-btn')));
        await tester
            .tap(find.byKey(const ValueKey('ft-quick-dir-send-downloads')));
        await tester.pump();
        expect(sendMediaTaps, 1);
        expect(sendFilesTaps, 1);
        expect(quickOpenedPath, '/Users/yomi/Downloads');

        // 2) Switch to Download tab -> tap folder opens, tap files selects & shows 下载到手机 bar.
        await tester.tap(find.byKey(const ValueKey('ft-tab-download')));
        await tester.pump(const Duration(milliseconds: 200));
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('项目文档'));
        await tester.pump();
        expect(dirOpenedPath, '/Users/yomi/Desktop/项目文档');

        // 1-tap single download icon on 周报.pdf.
        await tester.tap(find.byKey(const ValueKey('ft-dl-single-周报.pdf')));
        await tester.pump();
        expect(singleDownloaded?.name, '周报.pdf');

        // Tap file rows to multi-select -> floating bar appears with 下载到手机 (2).
        await tester.tap(find.text('周报.pdf'));
        await tester.tap(find.text('截图.png'));
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byKey(const ValueKey('ft-download-action-bar')),
            findsOneWidget);
        expect(find.text('下载到手机 (2)'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('ft-download-selected-btn')));
        await tester.pump();
        expect(multiDownloadTaps, 1);

        // 3) Switch to Received & Jobs tab -> cancel active job, clear finished, open folder, share & delete received file.
        await tester.tap(find.byKey(const ValueKey('ft-tab-received')));
        await tester.pump(const Duration(milliseconds: 200));
        expect(tester.takeException(), isNull);
        expect(find.text('IMG_2026.HEIC'), findsOneWidget);
        expect(find.text('项目资料'), findsOneWidget);
        expect(find.text('保存/分享'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('ft-job-cancel-11')));
        await tester.tap(find.byKey(const ValueKey('ft-clear-finished-btn')));
        await tester.ensureVisible(find.text('项目资料'));
        await tester.tap(find.text('项目资料'));
        await tester.ensureVisible(find.byKey(const ValueKey('ft-share-周报.pdf')));
        await tester.tap(find.byKey(const ValueKey('ft-share-周报.pdf')));
        await tester.tap(
            find.byKey(const ValueKey('ft-delete-received-周报.pdf')));
        await tester.pump();
        expect(canceledJobId, 11);
        expect(clearedFinished, 1);
        expect(openedReceivedFolder?.name, '项目资料');
        expect(sharedFile?.name, '周报.pdf');
        expect(deletedFile?.name, '周报.pdf');

        // 4) Compact 568x320 landscape across all 3 tabs -> zero overflow.
        tester.view.physicalSize = const Size(568, 320);
        for (final tab in MobileFileTransferTab.values) {
          outerSetState(() => activeTab = tab);
          await tester.pump(const Duration(milliseconds: 200));
          expect(tester.takeException(), isNull, reason: 'landscape $tab');
        }
      },
    );

    testWidgets(
      'CreateRemoteFolderDialog validates names and disposes controller cleanly after route pop animation',
      (tester) async {
        String? dialogResult = '__unset__';
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  key: const ValueKey('open-dlg'),
                  onPressed: () async {
                    dialogResult = await showDialog<String>(
                      context: ctx,
                      builder: (_) => const CreateRemoteFolderDialog(
                        isRemoteWindows: true,
                        existingNames: {'existing'},
                      ),
                    );
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        );

        // 1) Confirm path: invalid name -> duplicate name -> valid name -> full route exit animation.
        await tester.tap(find.byKey(const ValueKey('open-dlg')));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const ValueKey('ft-create-folder-input')),
          '..',
        );
        await tester.tap(find.byKey(const ValueKey('ft-create-folder-confirm')));
        await tester.pump();
        expect(find.text('文件夹名称不合法'), findsOneWidget);

        await tester.enterText(
          find.byKey(const ValueKey('ft-create-folder-input')),
          'EXISTING',
        );
        await tester.tap(find.byKey(const ValueKey('ft-create-folder-confirm')));
        await tester.pump();
        expect(find.text('当前目录已存在同名项'), findsOneWidget);

        await tester.enterText(
          find.byKey(const ValueKey('ft-create-folder-input')),
          '  2026项目  ',
        );
        await tester.tap(find.byKey(const ValueKey('ft-create-folder-confirm')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(dialogResult, '2026项目');

        // 2) Cancel path with active input text -> full route exit animation without disposed-controller error.
        dialogResult = '__unset__';
        await tester.tap(find.byKey(const ValueKey('open-dlg')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('ft-create-folder-input')),
          'draft',
        );
        await tester.tap(find.byKey(const ValueKey('ft-create-folder-cancel')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(dialogResult, isNull);
      },
    );

    testWidgets(
      'Download tab disables history navigation and hides selection bar when disconnected',
      (tester) async {
        var backTapped = 0;
        var parentTapped = 0;
        await tester.pumpWidget(
          MaterialApp(
            home: MobileFileTransferView(
              peerName: "Yomi's Mac",
              isConnected: false,
              isDisconnected: true,
              isRemoteWindows: false,
              isIOSPlatform: true,
              activeTab: MobileFileTransferTab.downloadFromComputer,
              remoteHomePath: '/Users/yomi',
              remoteCurrentPath: '/Users/yomi/Desktop',
              remoteEntries: const [],
              remoteShowHidden: false,
              remoteSortBy: SortBy.name,
              remoteCanGoBack: true,
              remoteNavBusy: false,
              selectedRemotePaths: const {'/Users/yomi/Desktop/周报.pdf'},
              jobs: const [],
              receivedFiles: const [],
              onClose: () {},
              onSelectTab: (_) {},
              onSendPhotosAndVideos: () {},
              onSendFiles: () {},
              onOpenQuickDir: (_) {},
              onOpenRemoteDir: (_) {},
              onRemoteGoBack: () => backTapped++,
              onRemoteGoParent: () => parentTapped++,
              onRemoteRefresh: () {},
              onRemoteToggleHidden: () {},
              onRemoteChangeSort: (_) {},
              onRemoteCreateFolder: () {},
              onToggleSelectRemote: (_) {},
              onClearRemoteSelection: () {},
              onDownloadRemoteSingle: (_) {},
              onDownloadRemoteSelected: () {},
              onRenameRemoteEntry: (_) {},
              onDeleteRemoteEntry: (_) {},
              onDeleteRemoteSelected: () {},
              onCancelJob: (_) {},
              onClearFinishedJobs: () {},
              onRefreshReceived: () {},
              onShareReceivedFile: (_) {},
              onDeleteReceivedFile: (_) {},
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('ft-download-action-bar')),
            findsNothing);

        final backBtn = tester.widget<IconButton>(
          find.byKey(const ValueKey('ft-remote-back-btn')),
        );
        final parentBtn = tester.widget<IconButton>(
          find.byKey(const ValueKey('ft-remote-parent-btn')),
        );
        expect(backBtn.onPressed, isNull);
        expect(parentBtn.onPressed, isNull);
        expect(backTapped, 0);
        expect(parentTapped, 0);
      },
    );

    test('inferRemoteIsWindows respects known non-Windows platform and cleanupStaleMobileUploadStaging sweeps old dirs',
        () async {
      expect(
        inferRemoteIsWindows(
          reportedIsWindows: false,
          remotePlatform: 'Mac OS',
          pathHint: '/Users/alice/foo\\bar',
        ),
        isFalse,
      );
      expect(
        inferRemoteIsWindows(
          reportedIsWindows: false,
          remotePlatform: 'Windows',
          pathHint: '/weird',
        ),
        isTrue,
      );
      expect(
        inferRemoteIsWindows(
          reportedIsWindows: false,
          remotePlatform: '',
          pathHint: r'C:\Users\alice',
        ),
        isTrue,
      );

      final tmpRoot = await Directory.systemTemp.createTemp('kapidesk_stg_');
      addTearDown(() => tmpRoot.delete(recursive: true));
      final stagingRoot =
          Directory('${tmpRoot.path}/$kMobileUploadStagingDirName');
      final freshDir = Directory('${stagingRoot.path}/fresh')
        ..createSync(recursive: true);
      final staleDir = Directory('${stagingRoot.path}/stale')
        ..createSync(recursive: true);
      File('${freshDir.path}/a.bin').writeAsBytesSync([1]);
      File('${staleDir.path}/b.bin').writeAsBytesSync([2]);

      // Zero maxAge treats both as stale unless modified after cutoff; verify
      // future cutoff removes existing dirs while long maxAge preserves them.
      await cleanupStaleMobileUploadStaging(
        storageRoot: tmpRoot,
        maxAge: const Duration(hours: 6),
      );
      expect(freshDir.existsSync(), isTrue);
      expect(staleDir.existsSync(), isTrue);

      await cleanupStaleMobileUploadStaging(
        storageRoot: tmpRoot,
        maxAge: const Duration(seconds: -5),
      );
      expect(freshDir.existsSync(), isFalse);
      expect(staleDir.existsSync(), isFalse);
    });

    testWidgets(
      'Disconnected view suppresses 传输中 header pill even with stale inProgress job and renders staging banner',
      (tester) async {
        final staleJob = JobProgress()
          ..id = 99
          ..type = JobType.transfer
          ..fileName = 'video.mp4'
          ..isRemoteToLocal = false
          ..state = JobState.inProgress
          ..totalSize = 1000
          ..finishedSize = 200;

        await tester.pumpWidget(
          MaterialApp(
            home: MobileFileTransferView(
              peerName: "Yomi's Mac",
              isConnected: false,
              isDisconnected: true,
              isRemoteWindows: false,
              isIOSPlatform: false,
              activeTab: MobileFileTransferTab.sendToComputer,
              remoteHomePath: '/Users/yomi',
              remoteCurrentPath: '/Users/yomi/Desktop',
              remoteEntries: const [],
              remoteShowHidden: false,
              remoteSortBy: SortBy.name,
              remoteCanGoBack: false,
              remoteNavBusy: false,
              stagingUploads: true,
              selectedRemotePaths: const {},
              jobs: [staleJob],
              receivedFiles: const [],
              onClose: () {},
              onSelectTab: (_) {},
              onSendPhotosAndVideos: () {},
              onSendFiles: () {},
              onOpenQuickDir: (_) {},
              onOpenRemoteDir: (_) {},
              onRemoteGoBack: () {},
              onRemoteGoParent: () {},
              onRemoteRefresh: () {},
              onRemoteToggleHidden: () {},
              onRemoteChangeSort: (_) {},
              onRemoteCreateFolder: () {},
              onToggleSelectRemote: (_) {},
              onClearRemoteSelection: () {},
              onDownloadRemoteSingle: (_) {},
              onDownloadRemoteSelected: () {},
              onRenameRemoteEntry: (_) {},
              onDeleteRemoteEntry: (_) {},
              onDeleteRemoteSelected: () {},
              onCancelJob: (_) {},
              onClearFinishedJobs: () {},
              onRefreshReceived: () {},
              onShareReceivedFile: (_) {},
              onDeleteReceivedFile: (_) {},
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('传输中 1'), findsNothing);
        expect(
          find.byKey(const ValueKey('ft-staging-uploads-banner')),
          findsOneWidget,
        );
      },
    );
  });
}
