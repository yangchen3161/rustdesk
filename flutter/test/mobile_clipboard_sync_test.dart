import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_hbb/mobile/mobile_clipboard_sync.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('MobileClipboardSyncController (iOS)', () {
    test('syncs pre-existing text on sessionReady and deduplicates repeats',
        () async {
      var ready = true;
      var sentSeq = 0;
      final sentTexts = <String>[];
      final seenLastKnown = <int?>[];
      var currentCount = 10;
      var currentText = '你好 Mac';

      final ctrl = MobileClipboardSyncController(
        isIOS: true,
        isAndroid: false,
        sessionId: 's1:1:peerA',
        isSessionClipboardReady: () => ready,
        readSentSeq: () => sentSeq.toString(),
        sendTextToRemote: (text) async {
          sentTexts.add(text);
          sentSeq++;
        },
        readIosClipboard: ({int? lastKnownChangeCount, String? sessionId}) async {
          seenLastKnown.add(lastKnownChangeCount);
          if (lastKnownChangeCount == currentCount) {
            return IosClipboardReadResult(
              status: IosClipboardReadStatus.unchanged,
              changeCount: currentCount,
            );
          }
          return IosClipboardReadResult(
            status: IosClipboardReadStatus.ok,
            changeCount: currentCount,
            text: currentText,
          );
        },
        syncAndroidClipboard: ({required bool force}) async => 'unavailable',
      );

      final first = await ctrl.sync(
        trigger: MobileClipboardSyncTrigger.sessionReady,
      );
      expect(first, MobileClipboardSyncOutcome.sent);
      expect(sentTexts, ['你好 Mac']);
      expect(seenLastKnown, [null]);

      // Repeated trigger with same changeCount does not re-send.
      final second = await ctrl.sync(
        trigger: MobileClipboardSyncTrigger.foregroundResume,
      );
      expect(second, MobileClipboardSyncOutcome.alreadySynced);
      expect(sentTexts, ['你好 Mac']);
      expect(seenLastKnown, [null, 10]);

      // External copy bumps changeCount -> synced on resume.
      currentCount = 11;
      currentText = 'second copy';
      final third = await ctrl.sync(
        trigger: MobileClipboardSyncTrigger.foregroundResume,
      );
      expect(third, MobileClipboardSyncOutcome.sent);
      expect(sentTexts, ['你好 Mac', 'second copy']);
    });

    test('never echoes back remote clipboard write and records its changeCount',
        () async {
      var sentSeq = 0;
      final sentTexts = <String>[];
      final seenLastKnown = <int?>[];

      final ctrl = MobileClipboardSyncController(
        isIOS: true,
        isAndroid: false,
        sessionId: 's1:1:peerA',
        isSessionClipboardReady: () => true,
        readSentSeq: () => sentSeq.toString(),
        sendTextToRemote: (text) async {
          sentTexts.add(text);
          sentSeq++;
        },
        readIosClipboard: ({int? lastKnownChangeCount, String? sessionId}) async {
          seenLastKnown.add(lastKnownChangeCount);
          if (lastKnownChangeCount == 15) {
            return const IosClipboardReadResult(
              status: IosClipboardReadStatus.unchanged,
              changeCount: 15,
            );
          }
          return const IosClipboardReadResult(
            status: IosClipboardReadStatus.remoteEcho,
            changeCount: 15,
          );
        },
        syncAndroidClipboard: ({required bool force}) async => 'unavailable',
      );

      final first = await ctrl.sync(
        trigger: MobileClipboardSyncTrigger.foregroundResume,
      );
      expect(first, MobileClipboardSyncOutcome.alreadySynced);
      expect(sentTexts, isEmpty);

      final second = await ctrl.sync(
        trigger: MobileClipboardSyncTrigger.foregroundResume,
      );
      expect(second, MobileClipboardSyncOutcome.alreadySynced);
      expect(seenLastKnown, [null, 15]);
    });

    test(
        'does not nag after iOS 16 paste denial on resume, but retries on explicit paste, new copy, or remote echo',
        () async {
      var sentSeq = 0;
      final sentTexts = <String>[];
      final seenLastKnown = <int?>[];
      var currentCount = 20;
      var allowRead = false;
      var remoteEchoAtCount = -1;

      final ctrl = MobileClipboardSyncController(
        isIOS: true,
        isAndroid: false,
        sessionId: 's1:1:peerA',
        isSessionClipboardReady: () => true,
        readSentSeq: () => sentSeq.toString(),
        sendTextToRemote: (text) async {
          sentTexts.add(text);
          sentSeq++;
        },
        readIosClipboard: ({int? lastKnownChangeCount, String? sessionId}) async {
          seenLastKnown.add(lastKnownChangeCount);
          if (currentCount == remoteEchoAtCount) {
            return IosClipboardReadResult(
              status: IosClipboardReadStatus.remoteEcho,
              changeCount: currentCount,
            );
          }
          if (lastKnownChangeCount == currentCount) {
            return IosClipboardReadResult(
              status: IosClipboardReadStatus.unchanged,
              changeCount: currentCount,
            );
          }
          if (!allowRead) {
            return IosClipboardReadResult(
              status: IosClipboardReadStatus.deniedOrEmpty,
              changeCount: currentCount,
            );
          }
          return IosClipboardReadResult(
            status: IosClipboardReadStatus.ok,
            changeCount: currentCount,
            text: 'text-$currentCount',
          );
        },
        syncAndroidClipboard: ({required bool force}) async => 'unavailable',
      );

      // User denies on foreground resume.
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.foregroundResume),
        MobileClipboardSyncOutcome.emptyOrDenied,
      );

      // Next automatic resume passes lastKnown=20 -> skipped without prompting.
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.foregroundResume),
        MobileClipboardSyncOutcome.alreadySynced,
      );
      expect(seenLastKnown.last, 20);

      // New external copy (21) bypasses denied 20 on automatic resume.
      currentCount = 21;
      allowRead = true;
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.foregroundResume),
        MobileClipboardSyncOutcome.sent,
      );
      expect(sentTexts, ['text-21']);

      // Deny again at 22, then remote host writes at 23 -> remoteEcho clears denial.
      currentCount = 22;
      allowRead = false;
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.foregroundResume),
        MobileClipboardSyncOutcome.emptyOrDenied,
      );
      currentCount = 23;
      remoteEchoAtCount = 23;
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.foregroundResume),
        MobileClipboardSyncOutcome.alreadySynced,
      );
      remoteEchoAtCount = -1;

      // Deny at 24, then explicit paste ignores denied 24 and retries.
      currentCount = 24;
      allowRead = false;
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.foregroundResume),
        MobileClipboardSyncOutcome.emptyOrDenied,
      );
      allowRead = true;
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.beforePaste),
        MobileClipboardSyncOutcome.sent,
      );
      expect(seenLastKnown.last, 23);
      expect(sentTexts, ['text-21', 'text-24']);
    });

    test(
        'does not touch clipboard before login and does not lock out if send was rejected',
        () async {
      var ready = false;
      var sentSeq = 0;
      var acceptSend = false;
      var iosReadCount = 0;

      final ctrl = MobileClipboardSyncController(
        isIOS: true,
        isAndroid: false,
        sessionId: 's1:1:peerA',
        isSessionClipboardReady: () => ready,
        readSentSeq: () => sentSeq.toString(),
        sendTextToRemote: (text) async {
          if (acceptSend) sentSeq++;
        },
        readIosClipboard: ({int? lastKnownChangeCount, String? sessionId}) async {
          iosReadCount++;
          if (lastKnownChangeCount == 7) {
            return const IosClipboardReadResult(
              status: IosClipboardReadStatus.unchanged,
              changeCount: 7,
            );
          }
          return const IosClipboardReadResult(
            status: IosClipboardReadStatus.ok,
            changeCount: 7,
            text: 'retry me',
          );
        },
        syncAndroidClipboard: ({required bool force}) async => 'unavailable',
      );

      // Before login: never touches pasteboard.
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.foregroundResume),
        MobileClipboardSyncOutcome.notReady,
      );
      expect(iosReadCount, 0);

      // Mid-send disconnect rejects send -> seq unchanged -> must NOT mark synced.
      ready = true;
      acceptSend = false;
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.sessionReady),
        MobileClipboardSyncOutcome.notReady,
      );
      expect(iosReadCount, 1);

      // Once session accepts send, same changeCount retries and succeeds.
      acceptSend = true;
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.sessionReady),
        MobileClipboardSyncOutcome.sent,
      );
      expect(iosReadCount, 2);
      expect(sentSeq, 1);

      // Transport reset clears synced state so reconnect re-syncs.
      ctrl.onSessionTransportReset();
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.sessionReady),
        MobileClipboardSyncOutcome.sent,
      );
      expect(sentSeq, 2);
    });

    test(
        'does not drop sessionReady sync across generation reset while prior sync is in-flight',
        () async {
      var sentSeq = 0;
      final sentTexts = <String>[];
      final firstRead = Completer<IosClipboardReadResult>();
      var readCount = 0;

      final ctrl = MobileClipboardSyncController(
        isIOS: true,
        isAndroid: false,
        sessionId: 's1:1:peerA',
        isSessionClipboardReady: () => true,
        readSentSeq: () => sentSeq.toString(),
        sendTextToRemote: (text) async {
          sentTexts.add(text);
          sentSeq++;
        },
        readIosClipboard: ({int? lastKnownChangeCount, String? sessionId}) {
          readCount++;
          if (readCount == 1) {
            return firstRead.future;
          }
          return Future.value(const IosClipboardReadResult(
            status: IosClipboardReadStatus.ok,
            changeCount: 40,
            text: 'copied before silent reconnect',
          ));
        },
        syncAndroidClipboard: ({required bool force}) async => 'unavailable',
      );

      final staleResume = ctrl.sync(
        trigger: MobileClipboardSyncTrigger.foregroundResume,
      );
      ctrl.onSessionTransportReset();
      final postReconnectReady = ctrl.sync(
        trigger: MobileClipboardSyncTrigger.sessionReady,
      );

      firstRead.complete(const IosClipboardReadResult(
        status: IosClipboardReadStatus.ok,
        changeCount: 40,
        text: 'copied before silent reconnect',
      ));

      expect(await staleResume, MobileClipboardSyncOutcome.notReady);
      expect(await postReconnectReady, MobileClipboardSyncOutcome.sent);
      expect(readCount, 2);
      expect(sentTexts, ['copied before silent reconnect']);
    });

    test(
        'serializes two overlapping beforePaste calls behind a foregroundResume without duplicate reads',
        () async {
      var sentSeq = 0;
      var readCount = 0;
      final firstRead = Completer<IosClipboardReadResult>();
      final secondRead = Completer<IosClipboardReadResult>();

      final ctrl = MobileClipboardSyncController(
        isIOS: true,
        isAndroid: false,
        sessionId: 's1:1:peerA',
        isSessionClipboardReady: () => true,
        readSentSeq: () => sentSeq.toString(),
        sendTextToRemote: (_) async {
          sentSeq++;
        },
        readIosClipboard: ({int? lastKnownChangeCount, String? sessionId}) {
          readCount++;
          if (readCount == 1) return firstRead.future;
          return secondRead.future;
        },
        syncAndroidClipboard: ({required bool force}) async => 'unavailable',
      );

      final resume = ctrl.sync(
        trigger: MobileClipboardSyncTrigger.foregroundResume,
      );
      final paste1 = ctrl.sync(trigger: MobileClipboardSyncTrigger.beforePaste);
      final paste2 = ctrl.sync(trigger: MobileClipboardSyncTrigger.beforePaste);

      firstRead.complete(const IosClipboardReadResult(
        status: IosClipboardReadStatus.deniedOrEmpty,
        changeCount: 55,
      ));
      await resume;

      secondRead.complete(const IosClipboardReadResult(
        status: IosClipboardReadStatus.ok,
        changeCount: 55,
        text: 'single retry',
      ));

      expect(await paste1, MobileClipboardSyncOutcome.sent);
      expect(await paste2, MobileClipboardSyncOutcome.sent);
      // Exactly 1 initial resume read + 1 shared beforePaste retry read.
      expect(readCount, 2);
      expect(sentSeq, 1);
    });

    test('coalesces overlapping resume + paste reads and applies settle delay',
        () async {
      var sentSeq = 0;
      var readCalls = 0;
      final readCompleter = Completer<IosClipboardReadResult>();
      final delays = <Duration>[];
      var currentTime = DateTime(2026, 12, 13, 9, 0, 0);

      final ctrl = MobileClipboardSyncController(
        isIOS: true,
        isAndroid: false,
        sessionId: 's1:1:peerA',
        isSessionClipboardReady: () => true,
        readSentSeq: () => sentSeq.toString(),
        sendTextToRemote: (_) async {
          sentSeq++;
        },
        readIosClipboard: ({int? lastKnownChangeCount, String? sessionId}) {
          readCalls++;
          if (lastKnownChangeCount == 33) {
            return Future.value(const IosClipboardReadResult(
              status: IosClipboardReadStatus.unchanged,
              changeCount: 33,
            ));
          }
          return readCompleter.future;
        },
        syncAndroidClipboard: ({required bool force}) async => 'unavailable',
        delay: (d) async {
          delays.add(d);
          currentTime = currentTime.add(d);
        },
        now: () => currentTime,
        iosPasteSettleDelay: const Duration(milliseconds: 140),
      );

      final resumeFuture = ctrl.sync(
        trigger: MobileClipboardSyncTrigger.foregroundResume,
      );
      final pasteFuture = ctrl.ensureSyncedBeforePaste();

      readCompleter.complete(const IosClipboardReadResult(
        status: IosClipboardReadStatus.ok,
        changeCount: 33,
        text: 'coalesced',
      ));

      expect(await resumeFuture, MobileClipboardSyncOutcome.sent);
      await pasteFuture;
      expect(readCalls, 1);
      expect(delays, [const Duration(milliseconds: 140)]);

      // After settle time has elapsed, another paste needs 0ms extra delay.
      currentTime = currentTime.add(const Duration(seconds: 2));
      await ctrl.ensureSyncedBeforePaste();
      expect(delays.length, 1);
    });

    test('handles oversized UTF-8 text, native tooLarge, unsupported fallback, and thrown errors safely',
        () async {
      var sentSeq = 0;
      final sentTexts = <String>[];
      // 300k CJK chars = 900KB UTF-8 (> 800KB limit) even though length < 800k.
      final oversizedCjk = '中' * 300000;
      var mode = 'oversized';

      final ctrl = MobileClipboardSyncController(
        isIOS: true,
        isAndroid: false,
        sessionId: 's1:1:peerA',
        isSessionClipboardReady: () => true,
        readSentSeq: () => sentSeq.toString(),
        sendTextToRemote: (text) async {
          if (mode == 'throwSend') throw StateError('send failed');
          sentTexts.add(text);
          sentSeq++;
        },
        readIosClipboard: ({int? lastKnownChangeCount, String? sessionId}) async {
          switch (mode) {
            case 'oversized':
              return IosClipboardReadResult(
                status: IosClipboardReadStatus.ok,
                changeCount: 60,
                text: oversizedCjk,
              );
            case 'tooLarge':
              return const IosClipboardReadResult(
                status: IosClipboardReadStatus.tooLarge,
                changeCount: 61,
              );
            case 'throwRead':
              throw PlatformException(code: 'boom');
            case 'unsupported':
              return const IosClipboardReadResult(
                status: IosClipboardReadStatus.unsupported,
              );
            default:
              return const IosClipboardReadResult(
                status: IosClipboardReadStatus.ok,
                changeCount: 62,
                text: 'ok',
              );
          }
        },
        readFallbackClipboard: () async => 'fallback text',
        syncAndroidClipboard: ({required bool force}) async => 'unavailable',
        delay: (_) async {},
      );

      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.sessionReady),
        MobileClipboardSyncOutcome.emptyOrDenied,
      );
      expect(sentTexts, isEmpty);

      mode = 'tooLarge';
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.foregroundResume),
        MobileClipboardSyncOutcome.emptyOrDenied,
      );

      mode = 'throwRead';
      await expectLater(ctrl.ensureSyncedBeforePaste(), completes);

      mode = 'throwSend';
      await expectLater(ctrl.ensureSyncedBeforePaste(), completes);

      // Unsupported bridge is skipped on automatic resume, used on explicit paste.
      mode = 'unsupported';
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.foregroundResume),
        MobileClipboardSyncOutcome.notReady,
      );
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.beforePaste),
        MobileClipboardSyncOutcome.sent,
      );
      expect(sentTexts, ['fallback text']);
    });
  });

  group('MobileClipboardSyncController (Android)', () {
    test(
        'uses force once per connected round, handles deferred, exact sent_recently remaining ms, and thrown errors',
        () async {
      final forceCalls = <bool>[];
      final delays = <Duration>[];
      final responses = <Object>[
        'deferred',
        'sent',
        'unchanged',
        'sent_recently:75',
        PlatformException(code: 'security'),
      ];
      var idx = 0;
      var currentTime = DateTime(2026, 12, 13, 9, 0, 0);

      final ctrl = MobileClipboardSyncController(
        isIOS: false,
        isAndroid: true,
        sessionId: 's2:1:peerB',
        isSessionClipboardReady: () => true,
        readSentSeq: () => '0',
        sendTextToRemote: (_) async {},
        syncAndroidClipboard: ({required bool force}) async {
          forceCalls.add(force);
          final next = responses[idx++];
          if (next is Exception) throw next;
          return next as String;
        },
        delay: (d) async {
          delays.add(d);
          currentTime = currentTime.add(d);
        },
        now: () => currentTime,
        androidPasteSettleDelay: const Duration(milliseconds: 420),
      );

      // Deferred on focus loss does NOT consume the first-round force flag.
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.sessionReady),
        MobileClipboardSyncOutcome.deferred,
      );
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.sessionReady),
        MobileClipboardSyncOutcome.sent,
      );
      expect(
        await ctrl.sync(trigger: MobileClipboardSyncTrigger.sessionReady),
        MobileClipboardSyncOutcome.alreadySynced,
      );
      expect(forceCalls, [true, true, false]);

      // Advance well past settle window, then native reports sent_recently:75 -> waits exact 75ms.
      currentTime = currentTime.add(const Duration(seconds: 5));
      await ctrl.ensureSyncedBeforePaste();
      expect(delays, [const Duration(milliseconds: 75)]);

      // PlatformException degrades cleanly without aborting paste.
      await expectLater(ctrl.ensureSyncedBeforePaste(), completes);
    });
  });

  group('paste shortcut matchers', () {
    test('isMobilePasteKeyCombo matches Cmd/Ctrl+V combos', () {
      expect(isMobilePasteKeyCombo('VK_V', ctrl: false, command: true), isTrue);
      expect(isMobilePasteKeyCombo('VK_V', ctrl: true, command: false), isTrue);
      expect(
          isMobilePasteKeyCombo('VK_V', ctrl: false, command: false), isFalse);
      expect(
          isMobilePasteKeyCombo('VK_C', ctrl: false, command: true), isFalse);
      expect(
          isMobilePasteKeyCombo('VK_C', ctrl: true, command: false), isFalse);
    });

    test('isMobileHardwarePasteKey matches hardware Cmd/Ctrl+V', () {
      expect(
        isMobileHardwarePasteKey(
          PhysicalKeyboardKey.keyV,
          LogicalKeyboardKey.keyV,
          ctrl: false,
          command: true,
        ),
        isTrue,
      );
      expect(
        isMobileHardwarePasteKey(
          PhysicalKeyboardKey.keyV,
          LogicalKeyboardKey.keyV,
          ctrl: true,
          command: false,
        ),
        isTrue,
      );
      expect(
        isMobileHardwarePasteKey(
          PhysicalKeyboardKey.keyV,
          LogicalKeyboardKey.keyV,
          ctrl: false,
          command: false,
        ),
        isFalse,
      );
      expect(
        isMobileHardwarePasteKey(
          PhysicalKeyboardKey.keyC,
          LogicalKeyboardKey.keyC,
          ctrl: true,
          command: false,
        ),
        isFalse,
      );
    });
  });
}
