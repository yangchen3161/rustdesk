import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/pages/file_manager_page.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget buildSubject({
    VoidCallback? onClearSelection,
    VoidCallback? onDownloadSelected,
  }) {
    final entry = Entry()
      ..entryType = 4
      ..name = 'report.pdf'
      ..path = '/Users/yomi/Desktop/report.pdf'
      ..size = 4096;

    return MaterialApp(
      home: MobileFileTransferView(
        peerName: "Yomi's Mac",
        isConnected: true,
        isRemoteWindows: false,
        isIOSPlatform: false,
        activeTab: MobileFileTransferTab.downloadFromComputer,
        remoteHomePath: '/Users/yomi',
        remoteCurrentPath: '/Users/yomi/Desktop',
        remoteEntries: [entry],
        remoteShowHidden: false,
        remoteSortBy: SortBy.name,
        remoteCanGoBack: false,
        remoteNavBusy: false,
        selectedRemotePaths: {entry.path},
        jobs: const [],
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
        onClearRemoteSelection: onClearSelection ?? () {},
        onDownloadRemoteSingle: (_) {},
        onDownloadRemoteSelected: onDownloadSelected ?? () {},
        onRenameRemoteEntry: (_) {},
        onDeleteRemoteEntry: (_) {},
        onDeleteRemoteSelected: () {},
        onCancelJob: (_) {},
        onClearFinishedJobs: () {},
        onRefreshReceived: () {},
        onShareReceivedFile: (_) {},
        onDeleteReceivedFile: (_) {},
      ),
    );
  }

  testWidgets('keeps download action bar above bottom system navigation bar',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(bottom: 48);
    tester.view.viewPadding = const FakeViewPadding(bottom: 48);
    addTearDown(tester.view.reset);

    var cleared = false;
    await tester.pumpWidget(buildSubject(onClearSelection: () => cleared = true));

    expect(tester.takeException(), isNull);
    final barRect = tester
        .getRect(find.byKey(const ValueKey('ft-download-action-bar')));
    expect(barRect.bottom, lessThanOrEqualTo(752.0));

    for (final key in const [
      ValueKey('ft-download-cancel-btn'),
      ValueKey('ft-download-delete-btn'),
      ValueKey('ft-download-selected-btn'),
    ]) {
      expect(tester.getBottomRight(find.byKey(key)).dy,
          lessThanOrEqualTo(752.0));
    }

    await tester.tap(find.byKey(const ValueKey('ft-download-cancel-btn')));
    await tester.pump();
    expect(cleared, isTrue);
  });

  testWidgets('renders download action bar cleanly when bottom inset is zero',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(buildSubject());

    expect(tester.takeException(), isNull);
    final barRect = tester
        .getRect(find.byKey(const ValueKey('ft-download-action-bar')));
    expect(barRect.bottom, closeTo(800.0, 0.5));
  });
}
