import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/gestures/mac_ime_input_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordingImeSink {
  final List<String> events = <String>[];
  final List<String> rawPayloads = <String>[];
  bool allowed = true;

  Future<void> sendKey(String keyName) async {
    events.add('key:$keyName');
    rawPayloads.add(keyName);
  }

  Future<void> sendString(String text) async {
    events.add('str:$text');
    rawPayloads.add(text);
  }

  void assertNoSentinelLeaked() {
    for (final payload in rawPayloads) {
      expect(payload.contains(kMacImeSentinel), isFalse,
          reason: 'Zero-width sentinel leaked in payload "$payload"');
    }
  }
}

TextEditingValue _val(
  String text, {
  TextRange composing = TextRange.empty,
  int? cursor,
}) {
  return TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: cursor ?? text.length),
    composing: composing,
  );
}

void main() {
  group('MacImeInputBridge - sentinel safety & basic typing', () {
    test('typing "1", "111", and mixed text never leaks sentinel or extra 1s',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      expect(controller.text, kMacImeSentinel);
      expect(controller.selection, const TextSelection.collapsed(offset: 1));

      controller.value = _val('${kMacImeSentinel}1');
      controller.value = _val('${kMacImeSentinel}11');
      controller.value = _val('${kMacImeSentinel}111');
      controller.value = _val('${kMacImeSentinel}111a');
      await bridge.queue.idle;

      expect(sink.events, ['key:1', 'key:1', 'key:1', 'key:a']);
      sink.assertNoSentinelLeaked();

      bridge.dispose();
      controller.dispose();
    });

    test('cursor placed before sentinel or pasted sentinel never leaks \\u200B',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      controller.value = _val('a$kMacImeSentinel', cursor: 1);
      controller.value = _val('ab$kMacImeSentinel', cursor: 2);
      controller.value = _val('ab${kMacImeSentinel}c${kMacImeSentinel}d');
      await bridge.queue.idle;

      expect(sink.events, ['key:a', 'key:b', 'str:cd']);
      sink.assertNoSentinelLeaked();

      bridge.dispose();
      controller.dispose();
    });

    test('preserves newline -> VK_RETURN and space -> VK_SPACE', () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      controller.value = _val('${kMacImeSentinel}hi');
      controller.value = _val('${kMacImeSentinel}hi ');
      controller.value = _val('${kMacImeSentinel}hi \n');
      await bridge.queue.idle;

      expect(sink.events, ['str:hi', 'key:VK_SPACE', 'key:VK_RETURN']);

      await bridge.queue.enqueueChar('\n');
      await bridge.queue.enqueueChar(' ');
      expect(sink.events.sublist(3), ['key:VK_RETURN', 'key:VK_SPACE']);
      sink.assertNoSentinelLeaked();

      bridge.dispose();
      controller.dispose();
    });
  });

  group('MacImeInputBridge - unified composing isolation (iOS & Android)', () {
    test('Pinyin composing holds all pre-edit letters locally and previews',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final previews = <String>[];
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );
      bridge.composingText.addListener(() {
        previews.add(bridge.composingText.value);
      });

      // 1st letter 'n' (previously leaked on iOS because 1 > 1 was false).
      controller.value = _val(
        '${kMacImeSentinel}n',
        composing: const TextRange(start: 1, end: 2),
      );
      controller.value = _val(
        '${kMacImeSentinel}ni',
        composing: const TextRange(start: 1, end: 3),
      );
      controller.value = _val(
        '${kMacImeSentinel}nihao',
        composing: const TextRange(start: 1, end: 6),
      );
      await bridge.queue.idle;

      expect(sink.events, isEmpty);
      expect(bridge.composingText.value, 'nihao');
      expect(previews, ['n', 'ni', 'nihao']);

      // Commit candidate '你好'.
      controller.value = _val('$kMacImeSentinel你好');
      await bridge.queue.idle;

      expect(sink.events, ['str:你好']);
      expect(bridge.composingText.value, '');
      expect(previews, ['n', 'ni', 'nihao', '']);
      sink.assertNoSentinelLeaked();

      bridge.dispose();
      controller.dispose();
    });

    test('committing identical text when only composing collapses still sends',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      // Android Gboard underlines English word while composing.
      controller.value = _val(
        '${kMacImeSentinel}abc',
        composing: const TextRange(start: 1, end: 4),
      );
      await bridge.queue.idle;
      expect(sink.events, isEmpty);
      expect(bridge.composingText.value, 'abc');

      // User confirms 'abc': text stays identical, only composing collapses.
      controller.value = _val(
        '${kMacImeSentinel}abc',
        composing: TextRange.empty,
      );
      await bridge.queue.idle;

      expect(sink.events, ['str:abc']);
      expect(bridge.composingText.value, '');

      bridge.dispose();
      controller.dispose();
    });

    test('flushes committed prefix immediately while tail remains composing',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      controller.value = _val(
        '${kMacImeSentinel}nihao',
        composing: const TextRange(start: 1, end: 6),
      );
      // IME commits '你好' and immediately starts composing 'ma'.
      controller.value = _val(
        '$kMacImeSentinel你好ma',
        composing: const TextRange(start: 3, end: 5),
      );
      await bridge.queue.idle;

      expect(sink.events, ['str:你好']);
      expect(bridge.composingText.value, 'ma');

      // IME finishes '吗'.
      controller.value = _val('$kMacImeSentinel你好吗');
      await bridge.queue.idle;

      expect(sink.events, ['str:你好', 'key:吗']);
      expect(bridge.composingText.value, '');

      bridge.dispose();
      controller.dispose();
    });

    test('rewriting committed prefix while still composing tail stays exact',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      controller.value = _val('$kMacImeSentinel吃放');
      await bridge.queue.idle;
      expect(sink.events, ['str:吃放']);

      controller.value = _val(
        '$kMacImeSentinel吃饭ma',
        composing: const TextRange(start: 3, end: 5),
      );
      await bridge.queue.idle;

      expect(sink.events, ['str:吃放', 'key:VK_BACK', 'key:饭']);
      expect(bridge.composingText.value, 'ma');

      bridge.dispose();
      controller.dispose();
    });

    test('canceling composing emits zero VK_BACK even if IME replaced sentinel',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      // Case 1: sentinel preserved.
      controller.value = _val(
        '${kMacImeSentinel}n',
        composing: const TextRange(start: 1, end: 2),
      );
      controller.value = _val(kMacImeSentinel);
      await bridge.queue.idle;
      expect(sink.events, isEmpty);

      // Case 2: IME overwrote sentinel during composing, then user cancels it.
      controller.value = _val(
        'n',
        composing: const TextRange(start: 0, end: 1),
      );
      controller.value = _val('');
      await bridge.queue.idle;
      expect(sink.events, isEmpty);
      expect(controller.text, kMacImeSentinel);

      // Next Backspace on now-empty buffer MUST send 1 VK_BACK.
      controller.value = _val('');
      await bridge.queue.idle;
      expect(sink.events, ['key:VK_BACK']);
      expect(controller.text, kMacImeSentinel);

      bridge.dispose();
      controller.dispose();
    });
  });

  group('MacImeInputBridge - exact diffs, emoji, backspace & compaction', () {
    test('equal-length replacement sends VK_BACK + replacement (not dropped)',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      controller.value = _val('$kMacImeSentinel吃放');
      controller.value = _val('$kMacImeSentinel吃饭');
      await bridge.queue.idle;

      expect(sink.events, ['str:吃放', 'key:VK_BACK', 'key:饭']);

      bridge.dispose();
      controller.dispose();
    });

    test('multi-char shrink sends exact VK_BACK count', () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      controller.value = _val('$kMacImeSentinel你好世界');
      controller.value = _val('$kMacImeSentinel你');
      await bridge.queue.idle;

      expect(sink.events, [
        'str:你好世界',
        'key:VK_BACK',
        'key:VK_BACK',
        'key:VK_BACK',
      ]);

      bridge.dispose();
      controller.dispose();
    });

    test('WeChat voice rewrite deletes minimal suffix and inserts replacement',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      controller.value = _val('$kMacImeSentinel今天天气很好');
      controller.value = _val('$kMacImeSentinel天气今天真不错');
      await bridge.queue.idle;

      expect(sink.events, [
        'str:今天天气很好',
        'key:VK_BACK',
        'key:VK_BACK',
        'key:VK_BACK',
        'key:VK_BACK',
        'key:VK_BACK',
        'key:VK_BACK',
        'str:天气今天真不错',
      ]);

      // Partial prefix preserved ('天气今天真' = 5 chars kept; delete '不错' = 2).
      controller.value = _val('$kMacImeSentinel天气今天真的很好');
      await bridge.queue.idle;

      expect(sink.events.sublist(8), [
        'key:VK_BACK',
        'key:VK_BACK',
        'str:的很好',
      ]);

      bridge.dispose();
      controller.dispose();
    });

    test('surrogate-pair emoji deletion sends 1 VK_BACK and never splits pair',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      controller.value = _val('${kMacImeSentinel}hi😀');
      controller.value = _val('${kMacImeSentinel}hi');
      await bridge.queue.idle;

      expect(sink.events, ['str:hi😀', 'key:VK_BACK']);

      // Replacing one emoji with another sharing the same high surrogate.
      controller.value = _val('${kMacImeSentinel}hi😀');
      controller.value = _val('${kMacImeSentinel}hi😁');
      await bridge.queue.idle;

      expect(sink.events.sublist(2), ['str:😀', 'key:VK_BACK', 'str:😁']);

      // Flag emoji grapheme cluster deletes with 1 VK_BACK.
      controller.value = _val('${kMacImeSentinel}hi😁🇨🇳');
      controller.value = _val('${kMacImeSentinel}hi😁');
      await bridge.queue.idle;

      expect(sink.events.sublist(5), ['str:🇨🇳', 'key:VK_BACK']);

      bridge.dispose();
      controller.dispose();
    });

    test('empty-buffer Backspace restores sentinel without re-entrant loop',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      controller.value = _val('');
      expect(controller.text, kMacImeSentinel);
      expect(controller.selection, const TextSelection.collapsed(offset: 1));

      controller.value = _val('');
      expect(controller.text, kMacImeSentinel);
      await bridge.queue.idle;

      expect(sink.events, ['key:VK_BACK', 'key:VK_BACK']);

      // Selecting all committed text + Backspace sends exact count (not +1).
      controller.value = _val('${kMacImeSentinel}ab');
      controller.value = _val('');
      await bridge.queue.idle;

      expect(sink.events.sublist(2), ['str:ab', 'key:VK_BACK', 'key:VK_BACK']);
      expect(controller.text, kMacImeSentinel);

      bridge.dispose();
      controller.dispose();
    });

    test('compacts committed buffer at maxBufferLength only when not composing',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
        maxBufferLength: 6,
      );

      controller.value = _val('${kMacImeSentinel}12345');
      expect(controller.text, '${kMacImeSentinel}12345');

      // While composing over threshold, do NOT compact yet.
      controller.value = _val(
        '${kMacImeSentinel}12345ab',
        composing: const TextRange(start: 6, end: 8),
      );
      expect(controller.text, '${kMacImeSentinel}12345ab');
      expect(bridge.composingText.value, 'ab');

      // Once committed (>= 6 chars), emit delta and compact back to sentinel.
      controller.value = _val('${kMacImeSentinel}12345你好');
      expect(controller.text, kMacImeSentinel);
      expect(bridge.committedText, '');

      // Subsequent typing and Backspace keep working smoothly.
      controller.value = _val('${kMacImeSentinel}z');
      controller.value = _val(kMacImeSentinel);
      controller.value = _val('');
      await bridge.queue.idle;

      expect(sink.events, [
        'str:12345',
        'str:你好',
        'key:z',
        'key:VK_BACK',
        'key:VK_BACK',
      ]);

      bridge.dispose();
      controller.dispose();
    });

    test('auto-paired punctuation sends pair, resets buffer, and notifies hook',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      var autoPairResets = 0;
      late final MacImeInputBridge bridge;
      bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
        onAutoPairReset: () {
          autoPairResets++;
          // Mimics _openKeyboardUnlocked calling reset() after auto-pair.
          bridge.reset();
        },
      );

      controller.value = _val('$kMacImeSentinel你好');
      controller.value = _val('$kMacImeSentinel你好()', cursor: 4);
      expect(autoPairResets, 1);
      expect(controller.text, kMacImeSentinel);

      // Next character is sent cleanly without replaying ')'.
      controller.value = _val('${kMacImeSentinel}a');
      await bridge.queue.idle;

      expect(sink.events, ['str:你好', 'str:()', 'key:a']);

      bridge.dispose();
      controller.dispose();
    });
  });

  group('MacImeInputQueue - async FIFO serialization & lifecycle', () {
    test('executes all VK_BACK futures strictly before sendString completes',
        () async {
      final trace = <String>[];
      final keyCompleters = <Completer<void>>[];
      final strCompleters = <Completer<void>>[];

      final queue = MacImeInputQueue(
        sendKey: (key) {
          final c = Completer<void>();
          keyCompleters.add(c);
          trace.add('start:key:$key#${keyCompleters.length}');
          return c.future.then((_) {
            trace.add('end:key:$key#${keyCompleters.length}');
          });
        },
        sendString: (text) {
          final c = Completer<void>();
          strCompleters.add(c);
          trace.add('start:str:$text');
          return c.future.then((_) {
            trace.add('end:str:$text');
          });
        },
      );

      // Enqueue two overlapping batches back-to-back.
      final f1 = queue.enqueueDiff(deleteCount: 2, insertText: '吃饭');
      final f2 = queue.enqueueDiff(deleteCount: 1, insertText: '吧');

      await Future<void>.delayed(Duration.zero);
      // Only the 1st VK_BACK may have started; neither 2nd VK_BACK nor str!
      expect(trace, ['start:key:VK_BACK#1']);
      expect(strCompleters, isEmpty);

      keyCompleters[0].complete();
      await Future<void>.delayed(Duration.zero);
      expect(trace, [
        'start:key:VK_BACK#1',
        'end:key:VK_BACK#1',
        'start:key:VK_BACK#2',
      ]);
      expect(strCompleters, isEmpty);

      keyCompleters[1].complete();
      await Future<void>.delayed(Duration.zero);
      expect(trace, [
        'start:key:VK_BACK#1',
        'end:key:VK_BACK#1',
        'start:key:VK_BACK#2',
        'end:key:VK_BACK#2',
        'start:str:吃饭',
      ]);

      // Batch 2 still has not started until batch 1's sendString finishes.
      expect(keyCompleters.length, 2);
      strCompleters[0].complete();
      await Future<void>.delayed(Duration.zero);
      expect(trace.last, 'start:key:VK_BACK#3');

      keyCompleters[2].complete();
      await Future<void>.delayed(Duration.zero);
      expect(trace.last, 'start:key:吧#4');

      keyCompleters[3].complete();
      await Future.wait([f1, f2]);

      expect(trace, [
        'start:key:VK_BACK#1',
        'end:key:VK_BACK#1',
        'start:key:VK_BACK#2',
        'end:key:VK_BACK#2',
        'start:str:吃饭',
        'end:str:吃饭',
        'start:key:VK_BACK#3',
        'end:key:VK_BACK#3',
        'start:key:吧#4',
        'end:key:吧#4',
      ]);

      queue.dispose();
    });

    test('isolates FFI errors and cancels pending ops on clear/dispose',
        () async {
      final events = <String>[];
      final errors = <Object>[];
      final gate = Completer<void>();

      final queue = MacImeInputQueue(
        sendKey: (key) async {
          if (key == 'BOOM') {
            throw StateError('transient ffi error');
          }
          if (key == 'WAIT') {
            await gate.future;
          }
          events.add('key:$key');
        },
        sendString: (text) async {
          events.add('str:$text');
        },
        onError: (err, _) => errors.add(err),
      );

      await queue.enqueueKey('BOOM');
      await queue.enqueueText('恢复正常');
      expect(errors.length, 1);
      expect(events, ['str:恢复正常']);

      // Queue blocked op + pending op, then clear() before gate finishes:
      // pending op is dropped, while ops enqueued after clear() still run.
      final clearGate = Completer<void>();
      final clearEvents = <String>[];
      final clearQueue = MacImeInputQueue(
        sendKey: (key) async {
          if (key == 'WAIT') {
            await clearGate.future;
          }
          clearEvents.add('key:$key');
        },
        sendString: (text) async {
          clearEvents.add('str:$text');
        },
      );
      final c1 = clearQueue.enqueueKey('WAIT');
      final c2 = clearQueue.enqueueText('被清空取消');
      await Future<void>.delayed(Duration.zero);
      clearQueue.clear();
      final c3 = clearQueue.enqueueText('清空后继续');
      clearGate.complete();
      await Future.wait([c1, c2, c3]);
      expect(clearEvents, ['key:WAIT', 'str:清空后继续']);
      clearQueue.dispose();

      // Queue blocked op + pending op, then dispose before gate finishes.
      final f1 = queue.enqueueKey('WAIT');
      final f2 = queue.enqueueText('不应该发送');
      await Future<void>.delayed(Duration.zero);
      queue.dispose();
      gate.complete();
      await Future.wait([f1, f2]);

      expect(events, ['str:恢复正常', 'key:WAIT']);
    });

    test('direct-mode gate suppresses hidden controller events while inactive',
        () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      var directActive = false;
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
        isDirectModeActive: () => directActive,
      );

      controller.value = _val('$kMacImeSentinel不应触发');
      await bridge.queue.idle;
      expect(sink.events, isEmpty);

      // Sending draft text still works via sendDraftText and strips sentinel.
      await bridge.sendDraftText('$kMacImeSentinel草稿内容$kMacImeSentinel');
      expect(sink.events, ['str:草稿内容']);
      sink.assertNoSentinelLeaked();

      // Re-enabling direct mode after reset resumes normal typing.
      bridge.reset();
      directActive = true;
      controller.value = _val('$kMacImeSentinel直连恢复');
      await bridge.queue.idle;
      expect(sink.events, ['str:草稿内容', 'str:直连恢复']);

      bridge.dispose();
      controller.dispose();
    });
  });

  group('MacImeAssistBar & TextFormField widget tests', () {
    testWidgets(
        'real TextFormField handles composing, commit, and empty Backspace cleanly',
        (tester) async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final focusNode = FocusNode();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TextFormField(
              controller: controller,
              focusNode: focusNode,
              autofocus: true,
              maxLines: null,
              keyboardType: TextInputType.multiline,
            ),
          ),
        ),
      );
      await tester.pump();

      // Simulate platform IME composing 'nihao'.
      tester.testTextInput.updateEditingValue(
        _val('${kMacImeSentinel}nihao',
            composing: const TextRange(start: 1, end: 6)),
      );
      await tester.pump();
      expect(bridge.composingText.value, 'nihao');
      expect(sink.events, isEmpty);

      // Commit '你好'.
      tester.testTextInput.updateEditingValue(_val('$kMacImeSentinel你好'));
      await tester.pump();
      await bridge.queue.idle;
      expect(bridge.composingText.value, '');
      expect(sink.events, ['str:你好']);

      // Delete both chars, then press Backspace on empty sentinel buffer.
      tester.testTextInput.updateEditingValue(_val(kMacImeSentinel));
      await tester.pump();
      tester.testTextInput.updateEditingValue(_val(''));
      await tester.pump();
      await bridge.queue.idle;

      expect(sink.events, [
        'str:你好',
        'key:VK_BACK',
        'key:VK_BACK',
        'key:VK_BACK',
      ]);
      expect(controller.text, kMacImeSentinel);
      sink.assertNoSentinelLeaked();

      // Clean up widget tree & controllers before test ends.
      await tester.pumpWidget(const SizedBox.shrink());
      bridge.dispose();
      controller.dispose();
      focusNode.dispose();
    });

    testWidgets(
        'MacImeAssistBar previews composing, toggles Draft/Voice mode, and sends atomically',
        (tester) async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );
      var draftMode = false;
      final reportedRects = <Rect?>[];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: MacImeAssistBar(
                        composingText: bridge.composingText,
                        draftMode: draftMode,
                        onDraftModeChanged: (v) =>
                            setState(() => draftMode = v),
                        onSendDraft: (text) =>
                            unawaited(bridge.sendDraftText(text)),
                        onBlockedRectChanged: reportedRects.add,
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // State A (idle): composing pill hidden, toggle chip visible, rect reported.
      expect(find.byKey(const ValueKey('mac-ime-composing-pill')),
          findsNothing);
      expect(find.byKey(const ValueKey('mac-ime-draft-toggle-chip')),
          findsOneWidget);
      expect(reportedRects.whereType<Rect>(), isNotEmpty);

      // Show composing preview pill when composing becomes non-empty.
      bridge.composingText.value = "ni'hao";
      await tester.pump();
      expect(find.byKey(const ValueKey('mac-ime-composing-pill')),
          findsOneWidget);
      expect(find.text("ni'hao"), findsOneWidget);

      // Hide composing pill again when cleared.
      bridge.composingText.value = '';
      await tester.pump();
      expect(find.byKey(const ValueKey('mac-ime-composing-pill')),
          findsNothing);

      // Tap toggle chip to enter Draft/Voice mode.
      await tester.tap(find.byKey(const ValueKey('mac-ime-draft-toggle-chip')));
      await tester.pumpAndSettle();

      expect(draftMode, isTrue);
      expect(find.byKey(const ValueKey('mac-ime-draft-bar')), findsOneWidget);
      expect(find.text(MacImeAssistBar.draftPlaceholder), findsOneWidget);

      // Simulate WeChat voice dictation multiple local rewrites — ZERO remote sends!
      final draftField = find.byKey(const ValueKey('mac-ime-draft-textfield'));
      await tester.enterText(draftField, '今天天气');
      await tester.pump();
      await tester.enterText(draftField, '天气今天真不错');
      await tester.pump();
      await tester.enterText(draftField, '明天上午十点开会，记得带电脑');
      await tester.pump();
      await bridge.queue.idle;

      expect(sink.events, isEmpty);
      expect(
          find.byKey(const ValueKey('mac-ime-draft-clear-btn')), findsOneWidget);

      // Tap Send -> delivers full text in ONE atomic sessionInputString call & clears field.
      await tester.tap(find.byKey(const ValueKey('mac-ime-draft-send-btn')));
      await tester.pump();
      await bridge.queue.idle;

      expect(sink.events, ['str:明天上午十点开会，记得带电脑']);
      expect(
        tester.widget<TextField>(draftField).controller?.text,
        isEmpty,
      );
      expect(draftMode, isTrue);

      // Test Clear button.
      await tester.enterText(draftField, '临时草稿');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('mac-ime-draft-clear-btn')));
      await tester.pump();
      expect(
        tester.widget<TextField>(draftField).controller?.text,
        isEmpty,
      );

      // Tap 直连 to return to Direct Mode.
      await tester.tap(find.byKey(const ValueKey('mac-ime-draft-close-btn')));
      await tester.pumpAndSettle();
      expect(draftMode, isFalse);
      expect(find.byKey(const ValueKey('mac-ime-draft-bar')), findsNothing);

      // Unmount widget and verify blocked rect cleared to null on dispose.
      await tester.pumpWidget(const SizedBox.shrink());
      expect(reportedRects.last, isNull);

      bridge.dispose();
      controller.dispose();
    });
  });
}
