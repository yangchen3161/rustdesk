import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' show SessionID, isIOS, isMacOS;
import 'package:flutter_hbb/common/widgets/remote_input.dart';
import 'package:flutter_hbb/main.dart' show kWindowId;
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:flutter_hbb/mobile/gestures/mac_ime_input_bridge.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_gesture_surface.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/shortcut_model.dart';
import 'package:flutter_test/flutter_test.dart' hide isMacOS;
import 'package:uuid/uuid.dart';

class _RecordingImeSink {
  final List<String> events = <String>[];
  final List<String> rawPayloads = <String>[];

  Future<void> sendKey(String keyName, [MacImeModifiers? modifiers]) async {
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

class _InputBinding extends Fake implements RustdeskImpl {
  _InputBinding(this.events, {this.onMouse});
  final Future<void> Function(Map<String, dynamic>)? onMouse;
  final List<String> events;

  @override
  Future<void> sessionInputKey(
      {required SessionID sessionId,
      required String name,
      required bool down,
      required bool press,
      required bool alt,
      required bool ctrl,
      required bool shift,
      required bool command,
      dynamic hint}) async {
    events.add('key:$name${press ? "" : down ? ":down" : ":up"}');
  }

  @override
  Future<void> sessionHandleFlutterKeyEvent(
      {required SessionID sessionId,
      required String character,
      required int usbHid,
      required int lockModes,
      required bool downOrUp,
      dynamic hint}) async {
    events.add('hid:$usbHid:${downOrUp ? "down" : "up"}');
  }

  @override
  Future<void> sessionSendMouse(
      {required SessionID sessionId, required String msg, dynamic hint}) async {
    final event = jsonDecode(msg);
    if (event['type'] == null && event.containsKey('x')) {
      events.add('mouse:move');
    }
    if (event.containsKey('buttons')) {
      events.add(event['type'] == '' ? 'mouse:move' : 'mouse:${event["type"]}');
    }
    await onMouse?.call(event);
  }

  @override
  String mainGetInputSource({dynamic hint}) => 'Input source 2';

  @override
  String mainGetLocalOption({required String key, dynamic hint}) => jsonEncode({
        'enabled': true,
        'bindings': [
          {
            'action': 'toggle_mute',
            'key': 's',
            'mods': [isMacOS || isIOS ? 'ctrl' : 'primary']
          }
        ]
      });

  @override
  bool mainCurrentIsWayland({dynamic hint}) => false;
}

class _PeerModel extends FfiModel {
  _PeerModel(super.parent);
  @override
  bool viewOnly = false;
  @override
  bool get showMyCursor => true;
  @override
  Rect get rect => const Rect.fromLTWH(0, 0, 1024, 768);
}

class _InputSession extends Fake implements FFI {
  @override
  final sessionId = const Uuid().v4obj();
  @override
  final id = 'ime-test';
  @override
  bool closed = false;
  @override
  ConnType get connType => ConnType.defaultConn;
  @override
  late final _PeerModel ffiModel = _PeerModel(WeakReference(this));
  @override
  late final canvasModel = CanvasModel(WeakReference(this));
  @override
  late final cursorModel = CursorModel(WeakReference(this));
  @override
  late InputModel inputModel;
  @override
  late final shortcutModel = ShortcutModel(WeakReference(this));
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
      bridge.flushPending();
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

      controller.value = _val('${kMacImeSentinel}h');
      controller.value = _val('${kMacImeSentinel}hi');
      controller.value = _val('${kMacImeSentinel}hi ');
      controller.value = _val('${kMacImeSentinel}hi \n');
      await bridge.queue.idle;

      expect(sink.events, ['key:h', 'key:i', 'key:VK_SPACE', 'key:VK_RETURN']);

      await bridge.queue.enqueueChar('\n');
      await bridge.queue.enqueueChar(' ');
      expect(sink.events.sublist(4), ['key:VK_RETURN', 'key:VK_SPACE']);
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
      bridge.previewText.addListener(() {
        previews.add(bridge.previewText.value.text);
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
      expect(bridge.previewText.value.text, 'nihao');
      expect(previews, ['n', 'ni', 'nihao']);

      // Commit candidate '你好'.
      controller.value = _val('$kMacImeSentinel你好');
      await bridge.queue.idle;

      expect(sink.events, ['str:你好']);
      expect(bridge.previewText.value.text, '');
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
      expect(bridge.previewText.value.text, 'abc');

      // User confirms 'abc': text stays identical, only composing collapses.
      controller.value = _val(
        '${kMacImeSentinel}abc',
        composing: TextRange.empty,
      );
      await bridge.queue.idle;

      expect(sink.events, ['str:abc']);
      expect(bridge.previewText.value.text, '');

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
      expect(bridge.previewText.value.text, 'ma');

      // IME finishes '吗'.
      controller.value = _val('$kMacImeSentinel你好吗');
      await bridge.queue.idle;

      expect(sink.events, ['str:你好', 'key:吗']);
      expect(bridge.previewText.value.text, '');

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
      expect(bridge.previewText.value.text, 'ma');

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
    testWidgets('revisions merge across the last sent graphemes',
        (tester) async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );
      void edit(String text) =>
          controller.value = _val('$kMacImeSentinel$text');

      edit('甲');
      edit('甲🇨🇳');
      edit('甲🇨🇳乙');
      await tester.pump();
      expect(sink.events, ['key:甲', 'str:🇨🇳', 'key:乙']);
      sink.events.clear();

      // A rewrite starts settling, erasing back through host baseline keeps
      // coalescing, and the final replacement merges into one diff.
      edit('甲🇨🇳丙丁');
      edit('甲🇨🇳乙临');
      edit('甲🇨🇳乙');
      expect(bridge.previewText.value.text, isEmpty);
      edit('甲🇨🇳');
      edit('甲');
      edit('甲改');
      edit('甲改好');
      await tester.pump(const Duration(milliseconds: 649));
      expect(sink.events, isEmpty);
      expect(bridge.previewText.value.text, '改好');
      await tester.pump(const Duration(milliseconds: 1));
      expect(sink.events, ['key:VK_BACK', 'key:VK_BACK', 'str:改好']);

      // Multi-grapheme erasure also starts a buffer on its own.
      edit('甲');
      await tester.pump();
      expect(sink.events.length, 3);
      await tester.pump(kMacImeStreamingSettleDelay);
      expect(sink.events.sublist(3), ['key:VK_BACK', 'key:VK_BACK']);

      // A replacement starts a buffer even when it inserts just one grapheme.
      edit('乙');
      await tester.pump();
      expect(sink.events.length, 5);
      edit('甲');
      await tester.pump(kMacImeStreamingSettleDelay);
      expect(sink.events.length, 5);
      bridge.dispose();
      controller.dispose();
    });

    testWidgets('Enter, new composing and explicit flush preserve FIFO order',
        (tester) async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );
      void edit(String text, {TextRange composing = TextRange.empty}) =>
          controller.value =
              _val('$kMacImeSentinel$text', composing: composing);

      edit('明天');
      edit('今天');
      edit('今天\n');
      await tester.pump();
      expect(sink.events, [
        'str:明天',
        'key:VK_BACK',
        'key:VK_BACK',
        'str:今天',
        'key:VK_RETURN',
      ]);
      expect(bridge.previewText.value.text, isEmpty);

      edit('今天\n出门');
      edit('今天\n回家');
      edit('今天\n回家ni', composing: const TextRange(start: 6, end: 8));
      await tester.pump();
      expect(sink.events.last, 'str:回家');
      expect(bridge.previewText.value, (text: 'ni', isStreamingVoice: false));
      edit('今天\n回家你好');
      edit('今天\n回家你好小张');
      edit('今天\n回家你好小王');
      bridge.flushPending();
      bridge.flushPending();
      await tester.pump();
      expect(sink.events, [
        'str:明天',
        'key:VK_BACK',
        'key:VK_BACK',
        'str:今天',
        'key:VK_RETURN',
        'str:出门',
        'key:VK_BACK',
        'key:VK_BACK',
        'str:回家',
        'str:你好',
        'str:小张',
        'key:VK_BACK',
        'str:王',
      ]);
      expect(bridge.previewText.value.text, isEmpty);
      bridge.dispose();
      controller.dispose();
    });

    testWidgets('reset and dispose cancel provisional text', (tester) async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
        settleDelay: const Duration(milliseconds: 20),
      );
      controller.value = _val('$kMacImeSentinel基线');
      await tester.pump();
      expect(sink.events, ['str:基线']);
      sink.events.clear();
      controller.value = _val('$kMacImeSentinel重置');
      expect(bridge.hasPendingStreamingInput, isTrue);
      bridge.reset();
      expect(controller.text, kMacImeSentinel);
      expect(bridge.previewText.value.text, isEmpty);
      await tester.pump(const Duration(milliseconds: 20));
      expect(sink.events, isEmpty);
      controller.value = _val('$kMacImeSentinel旧词');
      controller.value = _val('$kMacImeSentinel保留');
      await tester.pump(const Duration(milliseconds: 20));
      expect(sink.events, ['str:旧词', 'key:VK_BACK', 'key:VK_BACK', 'str:保留']);
      controller.value = _val('$kMacImeSentinel关闭');
      bridge.dispose();
      controller.dispose();
      // End before the deadline: testWidgets also checks for uncanceled timers.
    });

    testWidgets(
        'single graphemes and both Backspaces send at zero elapsed time',
        (tester) async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );
      controller.value = _val('$kMacImeSentinel👩🏽‍💻');
      controller.value = _val(kMacImeSentinel);
      controller.value = _val('');
      await tester.pump();
      expect(sink.events, ['str:👩🏽‍💻', 'key:VK_BACK', 'key:VK_BACK']);
      expect(controller.text, kMacImeSentinel);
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
      bridge.flushPending();
      controller.value = _val('');
      bridge.flushPending();
      await bridge.queue.idle;

      expect(sink.events.sublist(2), ['str:ab', 'key:VK_BACK', 'key:VK_BACK']);
      expect(controller.text, kMacImeSentinel);

      bridge.dispose();
      controller.dispose();
    });

    testWidgets(
        'compacts committed buffer at maxBufferLength after quiet period and never while composing',
        (tester) async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
        maxBufferLength: 4,
      );

      controller.value = _val('${kMacImeSentinel}123');
      await tester.pump();
      expect(controller.text, '${kMacImeSentinel}123');
      expect(sink.events, ['str:123']);

      // While composing over threshold, do NOT compact even after settleDelay.
      controller.value = _val(
        '${kMacImeSentinel}123ab',
        composing: const TextRange(start: 4, end: 6),
      );
      await tester.pump(kMacImeStreamingSettleDelay);
      expect(controller.text, '${kMacImeSentinel}123ab');
      expect(bridge.previewText.value.text, 'ab');

      // Once committed above the limit, emit delta at 0ms and defer compaction
      // until the burst goes quiet so an in-flight snapshot cannot replay text.
      controller.value = _val('${kMacImeSentinel}123你好');
      await tester.pump();
      expect(sink.events, ['str:123', 'str:你好']);
      expect(controller.text, '${kMacImeSentinel}123你好');

      await tester.pump(const Duration(milliseconds: 649));
      expect(controller.text, '${kMacImeSentinel}123你好');
      // A non-collapsed selection reaching the end must NOT compact.
      controller.value = controller.value.copyWith(
        selection: TextSelection(
          baseOffset: controller.text.length - 1,
          extentOffset: controller.text.length,
        ),
      );
      await tester.pump(kMacImeStreamingSettleDelay);
      expect(controller.text, '${kMacImeSentinel}123你好');

      // Collapsing back to the end resumes deferred quiet compaction.
      controller.value = controller.value.copyWith(
        selection: TextSelection.collapsed(offset: controller.text.length),
      );
      await tester.pump(const Duration(milliseconds: 649));
      expect(controller.text, '${kMacImeSentinel}123你好');
      await tester.pump(const Duration(milliseconds: 1));
      expect(controller.text, kMacImeSentinel);
      expect(bridge.committedText, '');

      // Subsequent typing and Backspace keep working smoothly.
      controller.value = _val('${kMacImeSentinel}z');
      controller.value = _val(kMacImeSentinel);
      controller.value = _val('');
      await tester.pump();

      expect(sink.events, [
        'str:123',
        'str:你好',
        'key:z',
        'key:VK_BACK',
        'key:VK_BACK',
      ]);

      bridge.dispose();
      controller.dispose();
    });

    testWidgets(
        'deferred size compaction prevents host duplication across burst snapshots',
        (tester) async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
        maxBufferLength: 4,
      );

      String applyHostEvents(List<String> events) {
        final chars = <String>[];
        for (final event in events) {
          if (event == 'key:VK_BACK') {
            if (chars.isNotEmpty) chars.removeLast();
          } else if (event.startsWith('str:')) {
            chars.addAll(event.substring(4).characters);
          } else if (event.startsWith('key:')) {
            chars.add(event.substring(4));
          }
        }
        return chars.join();
      }

      // 1. Burst rewrite arriving before platform observes a reset must diff
      // against the previous committed text rather than duplicating it.
      controller.value = _val('$kMacImeSentinel明天开会');
      await tester.pump();
      expect(sink.events, ['str:明天开会']);
      expect(controller.text, '$kMacImeSentinel明天开会');

      controller.value = _val('$kMacImeSentinel明天下午开会');
      await tester.pump(kMacImeStreamingSettleDelay);
      expect(sink.events, [
        'str:明天开会',
        'key:VK_BACK',
        'key:VK_BACK',
        'str:下午开会',
      ]);
      expect(applyHostEvents(sink.events), '明天下午开会');
      expect(controller.text, kMacImeSentinel);

      // 2. Rapid pure-append burst crossing maxBufferLength sends each chunk
      // at 0ms and compacts only after the burst goes quiet.
      sink.events.clear();
      controller.value = _val('$kMacImeSentinel明天开会');
      await tester.pump();
      expect(sink.events, ['str:明天开会']);
      await tester.pump(const Duration(milliseconds: 200));
      controller.value = _val('$kMacImeSentinel明天开会吧');
      await tester.pump();
      expect(sink.events, ['str:明天开会', 'key:吧']);
      expect(applyHostEvents(sink.events), '明天开会吧');
      expect(controller.text, '$kMacImeSentinel明天开会吧');
      await tester.pump(kMacImeStreamingSettleDelay);
      expect(controller.text, kMacImeSentinel);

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
        sendKey: (key, _) {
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
        sendKey: (key, _) async {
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
        onError: (err, _, __) => errors.add(err),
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
        sendKey: (key, _) async {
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

    test('input gate suppresses inactive controller events', () async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      var active = false;
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
        isInputActive: () => active,
      );
      controller.value = _val('$kMacImeSentinel不应触发');
      bridge.flushPending();
      await bridge.queue.idle;
      expect(sink.events, isEmpty);
      expect(controller.text, kMacImeSentinel);
      active = true;
      controller.value = _val('$kMacImeSentinel好');
      await bridge.queue.idle;
      expect(sink.events, ['key:好']);
      bridge.dispose();
      controller.dispose();
    });
  });

  group('IME transitions at the remote cursor', () {
    late TextEditingController controller;
    late _RecordingImeSink sink;
    late MacImeInputBridge bridge;
    void attach({
      FocusNode? focusNode,
      bool Function()? allowed,
      MacImeSendKeyCallback? sendKey,
      MacImeModifiers Function()? captureModifiers,
      DateTime Function() now = DateTime.now,
      MacImeSendStringCallback? sendString,
      void Function(Object, StackTrace)? onSendError,
      VoidCallback? onAutoPairReset,
    }) {
      controller = TextEditingController();
      sink = _RecordingImeSink();
      bridge = MacImeInputBridge(
        controller: controller,
        focusNode: focusNode,
        isAllowed: allowed,
        sendKey: sendKey ?? (key, modifiers) => sink.sendKey(key, modifiers),
        captureModifiers: captureModifiers,
        now: now,
        sendString: sendString ?? sink.sendString,
        onSendError: onSendError,
        onAutoPairReset: onAutoPairReset,
      );
      addTearDown(() {
        bridge.dispose();
        controller.dispose();
      });
    }

    void edit(String text,
            {TextRange composing = TextRange.empty, int? cursor}) =>
        controller.value =
            _val('$kMacImeSentinel$text', composing: composing, cursor: cursor);

    for (final sent in [false, true]) {
      testWidgets(
          'marking an ${sent ? "already sent" : "unsettled"} word holds the host cursor',
          (tester) async {
        attach();
        if (sent) {
          edit('ni');
          await tester.pump();
          expect(sink.events, ['str:ni']);
          sink.events.clear();
        } else {
          edit('ab');
          await tester.pump();
          expect(sink.events, ['str:ab']);
          sink.events.clear();
          edit('ni'); // Buffered rewrite, not yet sent to host.
          expect(bridge.hasPendingStreamingInput, isTrue);
        }
        edit('ni', composing: const TextRange(start: 1, end: 3));
        await tester.pump(kMacImeStreamingSettleDelay);
        expect(sink.events, isEmpty);
        expect(bridge.previewText.value.text, 'ni');
        edit('你');
        await tester.pump();
        expect(sink.events, ['key:VK_BACK', 'key:VK_BACK', 'key:你']);
      });
    }

    testWidgets(
        'focus loss discards marked Pinyin and flushes unmarked dictation',
        (tester) async {
      final focus = FocusNode();
      addTearDown(focus.dispose);
      attach(focusNode: focus);
      await tester.pumpWidget(MaterialApp(
          home: Material(
              child: TextFormField(
        controller: controller,
        focusNode: focus,
        autofocus: true,
      ))));
      await tester.showKeyboard(find.byType(TextFormField));
      tester.testTextInput.updateEditingValue(_val('${kMacImeSentinel}ni',
          composing: const TextRange(start: 1, end: 3)));
      await tester.pump();
      expect(bridge.previewText.value.text, 'ni');
      focus.unfocus();
      await tester.pump();
      expect(sink.events, isEmpty);
      expect(controller.text, kMacImeSentinel);
      expect(bridge.previewText.value.text, isEmpty);

      await tester.showKeyboard(find.byType(TextFormField));
      tester.testTextInput.updateEditingValue(_val('$kMacImeSentinel今天'));
      await tester.pump();
      focus.unfocus();
      await tester.pump();
      expect(sink.events, ['str:今天']);
      expect(controller.text, kMacImeSentinel);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    test('Backspace past a fully erased provisional word reaches the host',
        () async {
      attach();
      edit('ab');
      await bridge.queue.idle;
      expect(sink.events, ['str:ab']);
      sink.events.clear();
      edit('cd'); // Buffered rewrite.
      edit('c');
      edit('');
      expect(bridge.hasPendingStreamingInput, isTrue);
      controller.value = _val('');
      expect(controller.text, kMacImeSentinel);
      await bridge.queue.idle;
      expect(sink.events, ['key:VK_BACK', 'key:VK_BACK', 'key:VK_BACK']);
      controller.value = _val('');
      await bridge.queue.idle;
      expect(sink.events,
          ['key:VK_BACK', 'key:VK_BACK', 'key:VK_BACK', 'key:VK_BACK']);
    });

    for (final stringFailure in [true, false]) {
      test(
          'failed ${stringFailure ? "text" : "key"} invalidates dependent input and its Backspace',
          () async {
        final delivery = Completer<void>();
        final errors = <Object>[];
        Future<void> send(String text, [MacImeModifiers? modifiers]) async {
          if (text == (stringFailure ? 'ab' : 'a')) await delivery.future;
          await sink.sendKey(text);
        }

        attach(
            sendString: stringFailure ? send : null,
            sendKey: stringFailure ? null : send,
            onSendError: (err, _) => errors.add(err));
        if (stringFailure) {
          edit('ab');
          edit('abx');
        } else {
          edit('a');
          edit('ax');
        }
        expect(
            bridge.enqueueRemoteAfterPendingIme(() => sink.sendKey('VK_TAB')),
            isTrue);
        await Future<void>.delayed(Duration.zero);
        delivery.completeError(StateError('send failed'));
        await bridge.queue.idle;
        expect(errors, hasLength(1));
        expect(controller.text, kMacImeSentinel);
        controller.value = _val('');
        await bridge.queue.idle;
        expect(sink.events, isEmpty);
        edit('z');
        await bridge.queue.idle;
        expect(sink.events, ['key:z']);
      });
    }

    test('permission changes discard denied text before typing resumes',
        () async {
      var allowed = true;
      attach(allowed: () => allowed);
      edit('ab');
      allowed = false;
      edit('abc');
      expect(controller.text, kMacImeSentinel);
      allowed = true;
      controller.value = _val('${controller.text}x');
      await bridge.queue.idle;
      expect(sink.events, ['key:x']);
    });

    test('word boundaries use Space and Return after the final revision',
        () async {
      attach();
      edit('明天');
      edit('明天 ');
      await bridge.queue.idle;
      expect(sink.events, ['str:明天', 'key:VK_SPACE']);
      bridge.reset();
      sink.events.clear();
      edit('明天');
      edit('今天\n');
      await bridge.queue.idle;
      expect(sink.events,
          ['str:明天', 'key:VK_BACK', 'key:VK_BACK', 'str:今天', 'key:VK_RETURN']);
      edit('今天\n公司 开会\n回家');
      await bridge.queue.idle;
      expect(sink.events.sublist(5), ['str:公司 开会\n回家']);
      bridge.reset();
      sink.events.clear();
      edit('first\nsecond');
      await bridge.queue.idle;
      expect(sink.events, ['str:first\nsecond']);
    });

    InputModel connect(_InputSession session,
        {Future<void> Function(Map<String, dynamic>)? onMouse}) {
      platformFFI
          .setBindingForTesting(_InputBinding(sink.events, onMouse: onMouse));
      final input = InputModel(WeakReference(session))..mobileIme = bridge;
      session.inputModel = input;
      addTearDown(() {
        session.closed = true;
        input.resetModifiers();
        input.disposeRelativeMouseMode();
        session.shortcutModel.clear();
        session.ffiModel.dispose();
      });
      return input;
    }

    testWidgets('touch tap reserves move, down and up before typing in field B',
        (tester) async {
      final delivery = Completer<void>();
      attach(sendString: (text) async {
        await delivery.future;
        await sink.sendString(text);
      });
      final session = _InputSession();
      connect(session);
      if (!session.ffiModel.touchMode) session.ffiModel.toggleTouchMode();
      await tester.pumpWidget(MaterialApp(
          home: RawTouchGestureDetectorRegion(
        ffi: session,
        child: const ColoredBox(color: Colors.white),
      )));
      edit('今天');
      bridge.flushPending();
      await tester.pump();
      await tester.tapAt(const Offset(100, 100));
      await tester.pump(kDoubleTapTimeout);
      expect(controller.text, kMacImeSentinel);
      edit('x');
      await tester.pump();
      expect(sink.events, isEmpty);
      delivery.complete();
      await tester.pump();
      expect(sink.events,
          ['str:今天', 'mouse:move', 'mouse:down', 'mouse:up', 'key:x']);
    });

    testWidgets('physical Ctrl-down cannot modify an earlier queued IME key',
        (tester) async {
      final delivery = Completer<void>();
      late InputModel input;
      attach(
        captureModifiers: () => input.imeModifiers,
        sendKey: (key, mods) async => sink.events.add('$key ctrl=${mods.ctrl}'),
        sendString: (_) => delivery.future,
      );
      input = connect(_InputSession());
      bool dispatch(KeyEvent event) =>
          input.handleKeyEvent(event) == KeyEventResult.handled;
      HardwareKeyboard.instance.addHandler(dispatch);
      addTearDown(() => HardwareKeyboard.instance.removeHandler(dispatch));
      edit('今天');
      bridge.flushPending();
      await tester.pump();
      edit('今天a');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      expect(input.ctrl, isTrue);
      expect(sink.events, isEmpty);
      delivery.complete();
      await tester.pump();
      expect(sink.events, ['a ctrl=false', endsWith(':down')]);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    });

    testWidgets(
        'enhanced touch tap keeps its move and pulsed click ahead of typing',
        (tester) async {
      final delivery = Completer<void>();
      attach(sendString: (text) async {
        if (text == '今天') await delivery.future;
        await sink.sendString(text);
      });
      final session = _InputSession();
      final clickModifiers = <bool>[];
      final input = connect(session, onMouse: (msg) async {
        if (msg.containsKey('buttons')) {
          clickModifiers.add(msg['ctrl'] == 'true');
        }
      });
      bool dispatch(KeyEvent e) =>
          input.handleKeyEvent(e) == KeyEventResult.handled;
      HardwareKeyboard.instance.addHandler(dispatch);
      addTearDown(() => HardwareKeyboard.instance.removeHandler(dispatch));
      await tester.pumpWidget(MaterialApp(
          home: MacTouchGestureSurface(
        ffi: session,
        child: const ColoredBox(color: Colors.white),
      )));
      edit('明天');
      await tester.pump();
      sink.events.clear();
      edit('今天'); // Buffered rewrite pending before finger down.
      final finger = await tester.startGesture(const Offset(100, 100));
      await tester.pump();
      expect(sink.events, ['mouse:move']); // Pre-hover on finger down.
      expect(bridge.hasPendingStreamingInput, isTrue);
      sink.events.clear();
      bridge.flushPending();
      await tester.pump();
      await finger.moveBy(const Offset(4, 0));
      await finger.up();
      edit('x');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(sink.events, ['key:VK_BACK', 'key:VK_BACK']);
      delivery.complete();
      await tester.pump();
      expect(sink.events, ['key:VK_BACK', 'key:VK_BACK', 'str:今天', 'mouse:move']);
      await tester.pump(const Duration(milliseconds: 12));
      expect(sink.events.last, 'mouse:down');
      await tester.pump(const Duration(milliseconds: 25));
      expect(sink.events, [
        'key:VK_BACK',
        'key:VK_BACK',
        'str:今天',
        'mouse:move',
        'mouse:down',
        'mouse:up',
        'key:x',
        endsWith(':down')
      ]);
      expect(clickModifiers, [false, false]);
      expect(input.ctrl, isTrue);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final failDown in [false, true]) {
      testWidgets(
          failDown
              ? 'failed enhanced tap sends up and cancels field B typing'
              : 'stationary tap waits for the finger-down move before clicking and typing',
          (tester) async {
        final moved = Completer<void>();
        final down = Completer<void>();
        if (failDown) moved.complete();
        attach(onSendError: (_, __) => sink.events.add('failed'));
        final session = _InputSession();
        connect(session, onMouse: (msg) async {
          if (msg.containsKey('x')) await moved.future;
          if (failDown && msg['type'] == 'down') {
            await down.future;
            throw StateError('down failed');
          }
        });
        await tester.pumpWidget(MaterialApp(
            home: MacTouchGestureSurface(
          ffi: session,
          child: const ColoredBox(color: Colors.white),
        )));
        final finger = await tester.startGesture(const Offset(100, 100));
        await tester.pump();
        await finger.up();
        edit('x');
        await tester.pump();
        if (failDown) {
          down.complete();
        } else {
          expect(sink.events, ['mouse:move']);
          moved.complete();
          await tester.pump();
        }
        await tester.pump(const Duration(milliseconds: 25));
        expect(sink.events, [
          'mouse:move',
          'mouse:down',
          'mouse:up',
          if (failDown) 'failed' else 'key:x'
        ]);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    test('buffered correction and trailing Enter retain their own modifiers',
        () async {
      var ctrl = false;
      attach(
        captureModifiers: () =>
            (alt: false, ctrl: ctrl, shift: false, command: false),
        sendKey: (key, mods) async => sink.events.add('$key ctrl=${mods.ctrl}'),
      );
      edit('abcd');
      await bridge.flushPendingAndDrain();
      edit('wxyz');
      ctrl = true;
      edit('wxyz\n');
      await bridge.queue.idle;
      expect(sink.events, [
        'str:abcd',
        ...List.filled(4, 'VK_BACK ctrl=false'),
        'str:wxyz',
        'VK_RETURN ctrl=true'
      ]);
    });

    for (final boundary in ['\n', ' ']) {
      test(
          'a corrected word appends a new boundary, restoring the host emits nothing (${boundary == '\n' ? 'Enter' : 'Space'})',
          () async {
        attach();
        edit('old$boundary');
        await bridge.flushPendingAndDrain();
        sink.events.clear();
        edit('old${boundary}teh');
        edit('old${boundary}the$boundary');
        await bridge.queue.idle;
        expect(sink.events, [
          'str:teh',
          'key:VK_BACK',
          'key:VK_BACK',
          'str:he',
          boundary == '\n' ? 'key:VK_RETURN' : 'key:VK_SPACE',
        ]);

        bridge.reset();
        edit('first$boundary');
        await bridge.flushPendingAndDrain();
        sink.events.clear();
        edit('');
        expect(bridge.hasPendingStreamingInput, isTrue);
        edit('first$boundary');
        expect(bridge.hasPendingStreamingInput, isFalse);
        await bridge.queue.idle;
        expect(sink.events, isEmpty);
      });
      test(
          'a correction before retained ${boundary == '\n' ? 'newline' : 'space'} stays text',
          () async {
        attach();
        edit('first${boundary}xx');
        await bridge.flushPendingAndDrain();
        sink.events.clear();
        edit('first$boundary');
        edit('First$boundary', cursor: 6);
        await bridge.flushPendingAndDrain();
        expect(sink.events,
            [...List.filled(8, 'key:VK_BACK'), 'str:First$boundary']);
        edit('First$boundary$boundary');
        await bridge.queue.idle;
        expect(sink.events.last,
            boundary == '\n' ? 'key:VK_RETURN' : 'key:VK_SPACE');
      });

      test(
          'a buffered suffix rewrite retains the ${boundary == '\n' ? 'newline' : 'space'} as text',
          () async {
        attach();
        // Exercise both signals together, then the host boundary and caret alone.
        for (final (hostSuffix, cursor) in [('', 6), ('', 7), ('ab', 6)]) {
          bridge.reset();
          final host = 'first$boundary$hostSuffix';
          edit(host);
          await bridge.flushPendingAndDrain();
          sink.events.clear();
          if (hostSuffix.isEmpty) {
            edit('firstx'); // Rewrite boundary char to enter streaming buffer.
          } else {
            edit('first${boundary}xx'); // Replace suffix to enter streaming rewrite.
          }
          expect(bridge.hasPendingStreamingInput, isTrue);
          edit('First$boundary', cursor: cursor);
          await bridge.flushPendingAndDrain();
          expect(sink.events, [
            ...List.filled(host.length, 'key:VK_BACK'),
            'str:First$boundary'
          ]);
        }
      });
    }

    testWidgets(
        'restoring the host cancels settling and a later Backspace is immediate',
        (tester) async {
      attach(now: tester.binding.clock.now);
      edit('ab');
      await tester.pump();
      expect(sink.events, ['str:ab']);
      edit('xy');
      expect(bridge.hasPendingStreamingInput, isTrue);
      edit('ab');
      expect(bridge.hasPendingStreamingInput, isFalse);
      await tester.pump(kMacImeStreamingSettleDelay);
      edit('a');
      await tester.pump();
      expect(sink.events, ['str:ab', 'key:VK_BACK']);
    });

    testWidgets(
        'empty-baseline voice transition keeps settle window open for subsequent words',
        (tester) async {
      attach(now: tester.binding.clock.now);
      edit('今天');
      await tester.pump();
      expect(sink.events, ['str:今天']);
      sink.events.clear();
      edit('');
      expect(bridge.hasPendingStreamingInput, isTrue);
      edit('明');
      edit('后天');
      await tester.pump();
      expect(sink.events, isEmpty);
      await tester.pump(kMacImeStreamingSettleDelay);
      expect(sink.events, ['key:VK_BACK', 'key:VK_BACK', 'str:后天']);
    });

    testWidgets(
        'fresh Pinyin before existing word and re-expanded mark preserve host text',
        (tester) async {
      final focus = FocusNode();
      addTearDown(focus.dispose);
      attach(focusNode: focus);
      edit('hi name');
      await tester.pump(kMacImeStreamingSettleDelay);
      sink.events.clear();
      edit('hi nname', composing: const TextRange(start: 4, end: 5));
      await tester.pump();
      expect(sink.events, isEmpty);

      bridge.reset();
      sink.events.clear();
      edit('ni');
      await tester.pump(kMacImeStreamingSettleDelay);
      sink.events.clear();
      edit('ni', composing: const TextRange(start: 1, end: 3));
      edit('ni', composing: const TextRange(start: 2, end: 3));
      edit('ni', composing: const TextRange(start: 1, end: 3));
      focus.unfocus();
      await tester.pump();
      expect(sink.events, isEmpty);
    });

    testWidgets(
        'standalone Enter after replaced line sends VK_RETURN while retained edited line stays text',
        (tester) async {
      attach(now: tester.binding.clock.now);
      edit('abc\n');
      await tester.pump();
      sink.events.clear();
      edit('xyz');
      edit('xyz\n');
      await tester.pump();
      expect(sink.events, [
        'key:VK_BACK',
        'key:VK_BACK',
        'key:VK_BACK',
        'key:VK_BACK',
        'str:xyz',
        'key:VK_RETURN',
      ]);

      bridge.reset();
      sink.events.clear();
      edit('first\n');
      await tester.pump();
      sink.events.clear();
      edit('firstx');
      expect(bridge.hasPendingStreamingInput, isTrue);
      edit('Firsts\n');
      await tester.pump(kMacImeStreamingSettleDelay);
      expect(sink.events.where((e) => e == 'key:VK_RETURN'), isEmpty);
      expect(sink.events.last, 'str:Firsts\n');
    });

    for (final (remarkFirst, text, markedText, markStart) in [
      (true, 'n', 'n', 1),
      (true, 'ni!', 'ni', 1),
      (false, 'ni!', 'ni', 1),
      (true, 'ni', 'i', 2),
    ]) {
      testWidgets(
          'host ni survives blur after ${remarkFirst ? "re-marking then" : "directly"} marking $markedText in $text',
          (tester) async {
        final focus = FocusNode();
        addTearDown(focus.dispose);
        attach(focusNode: focus);
        await tester.pumpWidget(MaterialApp(
            home: Material(
                child: TextFormField(
          focusNode: focus,
          controller: controller,
          autofocus: true,
        ))));
        await tester.showKeyboard(find.byType(TextFormField));
        edit('ni');
        await tester.pump(kMacImeStreamingSettleDelay);
        const marked = TextRange(start: 1, end: 3);
        if (remarkFirst) edit('ni', composing: marked);
        edit(text,
            composing: TextRange(
                start: markStart, end: markStart + markedText.length));
        await tester.pump();
        expect(bridge.previewText.value.text, markedText);
        focus.unfocus();
        await tester.pump();
        expect(sink.events, ['str:ni', if (text.endsWith('!')) 'key:!']);
        expect(controller.text, kMacImeSentinel);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets(
        'Backspace between repeated letters uses the actual caret at 0ms',
        (tester) async {
      attach();
      edit('book', cursor: 3);
      await tester.pump(kMacImeStreamingSettleDelay);
      edit('bok', cursor: 2);
      await tester.pump();
      expect(sink.events, ['str:book', 'key:VK_BACK', 'key:VK_BACK', 'key:k']);
    });

    testWidgets(
        'deleting inside a voice revision with the caret at the end settles after 650ms',
        (tester) async {
      attach();
      edit('今天去公司');
      await tester.pump(kMacImeStreamingSettleDelay);
      edit('今天公司');
      await tester.pump(const Duration(milliseconds: 649));
      expect(sink.events, ['str:今天去公司']);
      expect(bridge.previewText.value, (text: '公司', isStreamingVoice: true));
      await tester.pump(const Duration(milliseconds: 1));
      expect(sink.events.sublist(1),
          ['key:VK_BACK', 'key:VK_BACK', 'key:VK_BACK', 'str:公司']);
    });

    test('failure before an inline replacement starts allows a Backspace retry',
        () async {
      var failBackspace = false;
      attach(
          sendKey: (key, _) async {
            if (failBackspace && key == 'VK_BACK') {
              failBackspace = false;
              throw StateError('Backspace failed');
            }
            await sink.sendKey(key);
          },
          onSendError: (_, __) => sink.events.add('failed'));
      edit('()', cursor: 2);
      edit('(a)', cursor: 3);
      await bridge.queue.idle;
      sink.events.clear();
      failBackspace = true;
      edit('()', cursor: 2);
      await bridge.queue.idle;
      expect(controller.text, kMacImeSentinel);
      controller.value = _val('');
      await bridge.queue.idle;
      expect(sink.events, ['failed', 'key:VK_BACK']);
    });

    for (final idle in [false, true]) {
      testWidgets(
          'failed relative click cancels typing and releases the button with IME initially ${idle ? "idle" : "busy"}',
          (tester) async {
        final delivery = Completer<void>();
        final click = Completer<void>();
        attach(
            sendString: (text) async {
              await delivery.future;
              await sink.sendString(text);
            },
            onSendError: (_, __) => sink.events.add('failed'));
        final input = connect(_InputSession(), onMouse: (msg) async {
          if (msg['type'] == 'down') await click.future;
        });
        // Hold the desktop pointer-lock frame lookup while exercising the mobile FIFO.
        const channel = MethodChannel('mixin.one/flutter_multi_window');
        final frame = Completer<Map<String, double>>();
        final messenger = tester.binding.defaultBinaryMessenger;
        final previousWindow = kWindowId;
        kWindowId = 1;
        messenger.setMockMethodCallHandler(channel, (_) => frame.future);
        addTearDown(() {
          kWindowId = previousWindow;
          messenger.setMockMethodCallHandler(channel, null);
        });
        input.relativeMouseMode.value = true;
        if (!idle) {
          edit('今天');
          bridge.flushPending();
          await tester.pump();
        }
        input.onPointDownImage(
            const PointerDownEvent(kind: PointerDeviceKind.mouse));
        await tester.pump();
        edit('x');
        input.onPointUpImage(
            const PointerUpEvent(kind: PointerDeviceKind.mouse));
        await tester.pump();
        expect(sink.events, [if (idle) 'mouse:down']);
        delivery.complete();
        await tester.pump();
        click.completeError(StateError('click failed'));
        await tester.pump();
        expect(sink.events,
            [if (!idle) 'str:今天', 'mouse:down', 'failed', 'mouse:up']);
        expect(input.relativeMouseMode.value, isFalse);
        expect(controller.text, kMacImeSentinel);
        frame.complete({'x': 0, 'y': 0, 'width': 0, 'height': 0});
        await tester.pump();
      });
    }

    for (final fieldA in ['今天', 'teh']) {
      test('Tab separates $fieldA from edits and corrections in the next field',
          () async {
        final delivery = Completer<void>();
        attach(sendString: (text) async {
          await delivery.future;
          await sink.sendString(text);
        });
        final input = connect(_InputSession());
        expect(
            input.enqueueRemoteAfterPendingIme(() => fail('idle slot'),
                resetBaseline: true),
            isFalse);
        edit(fieldA);
        if (fieldA == 'teh') {
          delivery.complete();
          await bridge.flushPendingAndDrain();
        }
        input.inputKey('VK_TAB');
        expect(controller.text, kMacImeSentinel);
        edit('x');
        await Future<void>.delayed(Duration.zero);
        if (!delivery.isCompleted) {
          expect(sink.events, isEmpty);
          delivery.complete();
        }
        await bridge.queue.idle;
        expect(sink.events, ['str:$fieldA', 'key:VK_TAB', 'key:x']);
        edit('y');
        await bridge.flushPendingAndDrain();
        expect(sink.events.sublist(3), ['key:VK_BACK', 'str:y']);
      });
    }

    testWidgets('a failed IME send still releases a held mouse button and Ctrl',
        (tester) async {
      final delivery = Completer<void>();
      attach(sendString: (_) => delivery.future, onSendError: (_, __) {});
      final input = connect(_InputSession());
      await input.sendMouse('down', MouseButtons.left);
      const ctrl = LogicalKeyboardKey.controlLeft;
      bool dispatch(KeyEvent event) =>
          input.handleKeyEvent(event) == KeyEventResult.handled;
      HardwareKeyboard.instance.addHandler(dispatch);
      addTearDown(() => HardwareKeyboard.instance.removeHandler(dispatch));
      await tester.sendKeyDownEvent(ctrl);
      expect(input.ctrl, isTrue);
      expect(sink.events, ['mouse:down', endsWith(':down')]);
      edit('今天');
      final released = input.sendMouse('up', MouseButtons.left);
      await tester.sendKeyUpEvent(ctrl);
      expect(input.ctrl, isFalse);
      expect(sink.events, hasLength(2));
      await tester.pump();
      delivery.completeError(StateError('text send failed'));
      await tester.pump();
      await released;
      expect(sink.events.sublist(2), ['mouse:up', endsWith(':up')]);
    });

    testWidgets('local Ctrl shortcut is classified while dictation is blocked',
        (tester) async {
      final delivery = Completer<void>();
      attach(sendString: (_) => delivery.future);
      final session = _InputSession();
      final input = connect(session);
      session.ffiModel.viewOnly = true;
      session.shortcutModel
          .register('toggle_mute', () => sink.events.add('mute'));
      bool dispatch(KeyEvent event) =>
          input.handleKeyEvent(event) == KeyEventResult.handled;
      HardwareKeyboard.instance.addHandler(dispatch);
      addTearDown(() => HardwareKeyboard.instance.removeHandler(dispatch));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      edit('今天');
      bridge.flushPending();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyS);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
      expect(sink.events, ['mute']);
      delivery.complete();
      await tester.pump();
    });

    testWidgets(
        'iPad suppresses duplicate touch before queued mouse down arrives',
        (tester) async {
      final delivery = Completer<void>();
      attach(
          sendString: (text) async {
            if (text == '未送达') throw StateError('text send failed');
            await delivery.future;
            await sink.sendString(text);
          },
          onSendError: (_, __) => sink.events.add('failed'));
      final session = _InputSession();
      final input = connect(session);
      session.ffiModel.viewOnly = true;
      const pos = Offset(150, 160);
      edit('今天');
      input.onPointDownImage(
          const PointerDownEvent(kind: PointerDeviceKind.mouse, position: pos));
      expect(input.shouldIgnoreTouchTap(pos), isTrue);
      expect(input.shouldIgnoreTouchTap(const Offset(600, 600)), isFalse);
      input.onPointDownImage(const PointerDownEvent(position: pos));
      expect(input.isPhysicalMouse.value, isTrue);
      await tester.pump();
      expect(sink.events, isEmpty);
      delivery.complete();
      await tester.pump();
      expect(sink.events, ['str:今天', 'mouse:move', 'mouse:down']);
      edit('未送达');
      input.onPointUpImage(
          const PointerUpEvent(kind: PointerDeviceKind.mouse, position: pos));
      await tester.pump();
      expect(sink.events.sublist(3), ['failed', 'mouse:up']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    test('a failed empty-field Backspace can be retried', () async {
      var attempts = 0;
      attach(
          sendKey: (key, _) async {
            if (++attempts == 1) throw StateError('Backspace failed');
            await sink.sendKey(key);
          },
          onSendError: (_, __) {});
      controller.value = _val('');
      await bridge.queue.idle;
      controller.value = _val('');
      await bridge.queue.idle;
      expect(sink.events, ['key:VK_BACK']);
      expect(attempts, 2);
    });

    test('Android resets paired Chinese quotes immediately', () async {
      var resets = 0;
      attach(onAutoPairReset: () => resets++);
      edit('“”', cursor: 2);
      expect(resets, 1);
      expect(controller.text, kMacImeSentinel);
      await bridge.queue.idle;
      expect(sink.events, ['str:“”']);
    });

    testWidgets('iOS inserts and backspaces inside a pair at zero elapsed time',
        (tester) async {
      attach();
      edit('()', cursor: 2);
      expect(controller.selection.extentOffset, 2);
      expect(controller.text, '$kMacImeSentinel()');
      await bridge.queue.idle;
      expect(sink.events, ['str:()']);
      edit('(a)', cursor: 3);
      await bridge.queue.idle;
      expect(sink.events, ['str:()', 'key:VK_BACK', 'str:a)']);
      edit('()', cursor: 2);
      await tester.pump();
      expect(sink.events.sublist(3), ['key:VK_BACK', 'key:VK_BACK', 'key:)']);
    });

    testWidgets('partial Pinyin commit and blur preserve a closing parenthesis',
        (tester) async {
      final focus = FocusNode();
      addTearDown(focus.dispose);
      attach(focusNode: focus);
      await tester.pumpWidget(MaterialApp(
          home: Material(
              child: TextFormField(focusNode: focus, controller: controller))));
      await tester.showKeyboard(find.byType(TextFormField));
      edit('()', cursor: 2);
      edit('(ni)', composing: const TextRange(start: 2, end: 4));
      await tester.pump();
      expect(sink.events, ['str:()']);
      edit('(你h)', composing: const TextRange(start: 3, end: 4));
      await tester.pump();
      expect(bridge.previewText.value.text, 'h');
      focus.unfocus();
      await tester.pump();
      expect(sink.events, ['str:()', 'key:VK_BACK', 'str:你)']);
      expect(controller.text, kMacImeSentinel);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('MacImePreviewPill & TextFormField widget tests', () {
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
      expect(bridge.previewText.value.text, 'nihao');
      expect(sink.events, isEmpty);

      // Commit '你好'.
      tester.testTextInput.updateEditingValue(_val('$kMacImeSentinel你好'));
      await tester.pump();
      await bridge.queue.idle;
      expect(bridge.previewText.value.text, '');
      expect(sink.events, ['str:你好']);

      // Delete both chars, then press Backspace on empty sentinel buffer.
      tester.testTextInput.updateEditingValue(_val(kMacImeSentinel));
      await tester.pump();
      await tester.pump(kMacImeStreamingSettleDelay);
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
        'preview passes canvas taps through and settles only the final voice text',
        (tester) async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
        maxBufferLength: 3,
      );
      var canvasTaps = 0;
      await tester.pumpWidget(MaterialApp(
        home: Stack(alignment: Alignment.bottomCenter, children: [
          Positioned.fill(
              child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => canvasTaps++,
          )),
          MacImePreviewPill(previewText: bridge.previewText),
        ]),
      ));
      final pill = find.byType(MacImePreviewPill);
      expect(tester.getSize(pill), Size.zero);
      expect(find.descendant(of: pill, matching: find.byType(SizedBox)),
          findsOneWidget);

      controller.value = _val('${kMacImeSentinel}ni',
          composing: const TextRange(start: 1, end: 3));
      await tester.pump();
      expect(find.text('ni'), findsOneWidget);
      final ignore =
          find.descendant(of: pill, matching: find.byType(IgnorePointer));
      expect(tester.widget<IgnorePointer>(ignore.first).ignoring, isTrue);
      await tester.tapAt(tester.getCenter(find.text('ni')));
      expect(canvasTaps, 1);
      controller.value = _val(kMacImeSentinel);
      await tester.pump();
      expect(tester.getSize(pill), Size.zero);

      controller.value = _val('$kMacImeSentinel明天');
      await tester.pump();
      expect(sink.events, ['str:明天']);
      expect(tester.getSize(pill), Size.zero);
      await tester.pump(const Duration(milliseconds: 250));
      controller.value = _val('$kMacImeSentinel今天去');
      await tester.pump();
      expect(find.text('今天去'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 300));
      controller.value = _val('$kMacImeSentinel今天去公司');
      await tester.pump();
      expect(bridge.previewText.value, (text: '今天去公司', isStreamingVoice: true));
      expect(find.text('今天去公司'), findsOneWidget);
      await tester.tapAt(tester.getCenter(find.text('今天去公司')));
      expect(canvasTaps, 2);
      await tester.pump(const Duration(milliseconds: 649));
      expect(sink.events, ['str:明天']);
      expect(controller.text, '$kMacImeSentinel今天去公司');
      await tester.pump(const Duration(milliseconds: 1));
      expect(
          sink.events, ['str:明天', 'key:VK_BACK', 'key:VK_BACK', 'str:今天去公司']);
      expect(tester.getSize(pill), Size.zero);
      expect(find.text('今天去公司'), findsNothing);
      expect(controller.text, kMacImeSentinel);
      await tester.pumpWidget(const SizedBox.shrink());
      bridge.dispose();
      controller.dispose();
    });

    testWidgets(
        'unmarked multi-char commits (iOS third-party IMEs & next-word predictions) send at 0ms',
        (tester) async {
      final sink = _RecordingImeSink();
      final controller = TextEditingController();
      final bridge = MacImeInputBridge(
        controller: controller,
        sendKey: sink.sendKey,
        sendString: sink.sendString,
      );

      // Third-party iOS keyboards (e.g. WeChat/Sogou/Baidu) commit whole
      // Chinese phrases via UITextDocumentProxy.insertText with no composing range.
      controller.value = _val('$kMacImeSentinel你好');
      await tester.pump();
      expect(sink.events, ['str:你好']);
      expect(bridge.hasPendingStreamingInput, isFalse);
      expect(bridge.previewText.value.text, isEmpty);

      // Continuous rapid multi-word commits within <650ms never snowball or stall.
      await tester.pump(const Duration(milliseconds: 120));
      controller.value = _val('$kMacImeSentinel你好明天开会');
      await tester.pump();
      expect(sink.events, ['str:你好', 'str:明天开会']);
      expect(bridge.hasPendingStreamingInput, isFalse);

      // Multi-emoji and mixed CJK+ASCII unmarked commits also send at 0ms.
      await tester.pump(const Duration(milliseconds: 80));
      controller.value = _val('$kMacImeSentinel你好明天开会😀😁hello世界');
      await tester.pump();
      expect(sink.events, ['str:你好', 'str:明天开会', 'str:😀😁hello世界']);
      expect(bridge.previewText.value.text, isEmpty);

      // System Pinyin composing -> commit -> unmarked next-word prediction -> 0ms each.
      bridge.reset();
      sink.events.clear();
      controller.value = _val(
        '${kMacImeSentinel}nihao',
        composing: const TextRange(start: 1, end: 6),
      );
      await tester.pump();
      expect(sink.events, isEmpty);
      expect(bridge.previewText.value, (text: 'nihao', isStreamingVoice: false));

      controller.value = _val('$kMacImeSentinel你好');
      await tester.pump();
      expect(sink.events, ['str:你好']);

      controller.value = _val('$kMacImeSentinel你好世界');
      await tester.pump();
      expect(sink.events, ['str:你好', 'str:世界']);
      expect(bridge.hasPendingStreamingInput, isFalse);

      // Single-step word-boundary rewrite sends VK_BACKs + replacement + VK_SPACE at 0ms.
      bridge.reset();
      sink.events.clear();
      controller.value = _val('${kMacImeSentinel}teh');
      await tester.pump();
      expect(sink.events, ['str:teh']);
      controller.value = _val('${kMacImeSentinel}the ');
      await tester.pump();
      expect(sink.events, [
        'str:teh',
        'key:VK_BACK',
        'key:VK_BACK',
        'str:he',
        'key:VK_SPACE',
      ]);
      expect(bridge.hasPendingStreamingInput, isFalse);

      bridge.dispose();
      controller.dispose();
    });
  });
}
