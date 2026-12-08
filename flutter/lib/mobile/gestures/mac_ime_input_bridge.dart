import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

/// Zero-width space sentinel used inside the hidden direct-input text field so
/// soft-keyboard Backspace always triggers an editing delta on an empty buffer
/// without ever using printable ASCII characters (such as `'1'`).
///
/// This character is NEVER emitted to the remote peer.
const String kMacImeSentinel = '\u200B';

const kMacImeStreamingSettleDelay = Duration(milliseconds: 650);

/// Auto-paired punctuation strings that Android/CJK IMEs may insert as a pair
/// while placing the caret between the opening and closing symbols.
const Set<String> kMacImeAutoPairedPunctuation = {
  '""',
  '()',
  '[]',
  '<>',
  '{}',
  '”“',
  '《》',
  '（）',
  '【】',
};

/// Removes any zero-width sentinel characters from [text] so [kMacImeSentinel]
/// can never leak to the remote host.
String stripMacImeSentinel(String text) => text.replaceAll(kMacImeSentinel, '');

/// Result of processing one [TextEditingValue] transition in [MacImeInputEngine].
@immutable
class MacImeInputDiff {
  /// Number of `VK_BACK` key events to send before inserting [insertText].
  final int deleteCount;

  /// Sentinel-free text to send after [deleteCount] backspaces.
  final String insertText;

  const MacImeInputDiff(this.deleteCount, this.insertText);

  factory MacImeInputDiff.between(String previous, String target) {
    final oldClusters = previous.characters.toList(growable: false);
    final newClusters = target.characters.toList(growable: false);
    var common = 0;
    while (common < oldClusters.length &&
        common < newClusters.length &&
        oldClusters[common] == newClusters[common]) {
      common++;
    }
    return MacImeInputDiff(
      oldClusters.length - common,
      newClusters.skip(common).join(),
    );
  }

  bool get isAutoPair =>
      deleteCount == 0 && kMacImeAutoPairedPunctuation.contains(insertText);

  bool get startsStreaming =>
      deleteCount >= 2 ||
      (deleteCount == 1 && insertText.isNotEmpty) ||
      insertText.characters.length >= 2;
}

/// Pure, platform-unified IME state machine for mobile soft-keyboard input.
///
/// Key guarantees:
/// - Uses [kMacImeSentinel] (`\u200B`) instead of printable ASCII sentinels.
/// - Strictly isolates active `composing` ranges so Pinyin/candidate pre-edit
///   letters are never leaked to the remote host (both iOS and Android).
/// - Extracts committed prefixes even if a trailing composing range
///   is active in the same platform update.
/// - Computes minimal grapheme-cluster common-prefix diffs so equal-length
///   replacements, multi-char rewrites, and surrogate-pair emojis produce exact
///   `VK_BACK` counts and never split UTF-16 surrogate pairs.
class MacImeInputEngine {
  static const int defaultMaxBufferLength = 128;

  final int maxBufferLength;

  String _lastCommittedText = '';
  String _composingText = '';
  String _lastRawText = kMacImeSentinel;
  TextRange _lastComposing = TextRange.empty;

  MacImeInputEngine({this.maxBufferLength = defaultMaxBufferLength})
      : assert(maxBufferLength > 0);

  /// Clean initial editing value containing only [kMacImeSentinel] with the
  /// caret placed immediately after it.
  static const TextEditingValue initialEditingValue = TextEditingValue(
    text: kMacImeSentinel,
    selection: TextSelection.collapsed(offset: kMacImeSentinel.length),
  );

  String get committedText => _lastCommittedText;
  String get composingText => _composingText;

  /// Resets the local buffer state back to the empty sentinel state.
  void reset() {
    _lastCommittedText = '';
    _composingText = '';
    _lastRawText = kMacImeSentinel;
    _lastComposing = TextRange.empty;
  }

  /// Processes a full [TextEditingValue] snapshot from the soft keyboard.
  ///
  /// Returns `null` when neither the raw text nor the composing range changed
  /// (e.g. pure caret movement).
  MacImeInputDiff? processValue(TextEditingValue value) {
    final raw = value.text;
    final composing = value.composing;

    if (raw == _lastRawText && composing == _lastComposing) {
      return null;
    }

    final bool rangeValid = value.isComposingRangeValid &&
        !composing.isCollapsed &&
        composing.start >= 0 &&
        composing.end <= raw.length &&
        composing.start < composing.end;

    String stableText;
    String currentComposing = '';
    if (rangeValid) {
      final rawBefore = raw.substring(0, composing.start);
      final rawComp = raw.substring(composing.start, composing.end);
      final rawAfter = raw.substring(composing.end);
      currentComposing = stripMacImeSentinel(rawComp);
      if (currentComposing.isNotEmpty) {
        stableText =
            stripMacImeSentinel(rawBefore) + stripMacImeSentinel(rawAfter);
      } else {
        stableText = stripMacImeSentinel(raw);
      }
    } else {
      stableText = stripMacImeSentinel(raw);
    }

    // Deleting the sentinel itself on an empty field is a real Backspace.
    // Canceling a marked range that replaced the sentinel is not.
    final emptyBackspace = raw.isEmpty &&
        _lastCommittedText.isEmpty &&
        _composingText.isEmpty &&
        _lastRawText.contains(kMacImeSentinel);
    final diff = emptyBackspace
        ? const MacImeInputDiff(1, '')
        : MacImeInputDiff.between(_lastCommittedText, stableText);
    _lastCommittedText = stableText;
    _composingText = currentComposing;
    _lastRawText = raw;
    _lastComposing = composing;
    return diff;
  }
}

typedef MacImeSendKeyCallback = Future<void> Function(String keyName);
typedef MacImeSendStringCallback = Future<void> Function(String text);

/// Strictly serialized FIFO async queue for remote keyboard/text FFI calls.
///
/// Guarantees every `VK_BACK` completes before subsequent replacement text is
/// dispatched, isolates FFI errors so one failed call does not stall the queue,
/// and supports cancellation via [clear] or [dispose] so stale queued inputs
/// never leak after a session ends.
class MacImeInputQueue {
  final MacImeSendKeyCallback sendKey;
  final MacImeSendStringCallback sendString;
  final bool Function()? isAllowed;
  final void Function(Object error, StackTrace stackTrace)? onError;

  Future<void> _tail = Future<void>.value();
  int _generation = 0;
  bool _disposed = false;
  int _pendingCount = 0;

  MacImeInputQueue({
    required this.sendKey,
    required this.sendString,
    this.isAllowed,
    this.onError,
  });

  bool get isDisposed => _disposed;
  int get pendingCount => _pendingCount;

  /// Resolves when all currently queued operations have finished or cancelled.
  Future<void> get idle => _tail;

  bool _canExecute(int generation) {
    if (_disposed || _generation != generation) return false;
    if (isAllowed != null && !isAllowed!()) return false;
    return true;
  }

  Future<void> _enqueue(Future<void> Function(int generation) task) {
    if (_disposed) return Future<void>.value();
    final gen = _generation;
    _pendingCount++;
    final next = _tail.then((_) async {
      if (!_canExecute(gen)) return;
      await task(gen);
    });
    _tail = next.catchError((Object error, StackTrace stackTrace) {
      onError?.call(error, stackTrace);
    }).whenComplete(() {
      if (_pendingCount > 0) _pendingCount--;
    });
    return _tail;
  }

  Future<void> _dispatchSanitized(String sanitized) async {
    if (sanitized.isEmpty) return;
    if (sanitized.length == 1) {
      if (sanitized == '\n') {
        await sendKey('VK_RETURN');
      } else if (sanitized == ' ') {
        await sendKey('VK_SPACE');
      } else {
        await sendKey(sanitized);
      }
      return;
    }
    await sendString(sanitized);
  }

  /// Enqueues a single key press by name (e.g. `'VK_BACK'`, `'VK_RETURN'`).
  Future<void> enqueueKey(String keyName) {
    final sanitized = stripMacImeSentinel(keyName);
    if (sanitized.isEmpty) return Future<void>.value();
    return _enqueue((gen) async {
      if (!_canExecute(gen)) return;
      await sendKey(sanitized);
    });
  }

  /// Enqueues a single character, preserving `'\n' -> VK_RETURN` and
  /// `' ' -> VK_SPACE`.
  Future<void> enqueueChar(String char) {
    final sanitized = stripMacImeSentinel(char);
    if (sanitized.isEmpty) return Future<void>.value();
    return _enqueue((gen) async {
      if (!_canExecute(gen)) return;
      await _dispatchSanitized(sanitized);
    });
  }

  /// Enqueues [text] after stripping any [kMacImeSentinel].
  Future<void> enqueueText(String text) {
    final sanitized = stripMacImeSentinel(text);
    if (sanitized.isEmpty) return Future<void>.value();
    return _enqueue((gen) async {
      if (!_canExecute(gen)) return;
      await _dispatchSanitized(sanitized);
    });
  }

  /// Atomically chains [deleteCount] `VK_BACK` presses strictly followed by
  /// [insertText] (when non-empty).
  Future<void> enqueueDiff({
    required int deleteCount,
    required String insertText,
  }) {
    final sanitized = stripMacImeSentinel(insertText);
    if (deleteCount <= 0 && sanitized.isEmpty) {
      return Future<void>.value();
    }
    return _enqueue((gen) async {
      for (var i = 0; i < deleteCount; i++) {
        if (!_canExecute(gen)) return;
        await sendKey('VK_BACK');
      }
      if (sanitized.isNotEmpty) {
        if (!_canExecute(gen)) return;
        await _dispatchSanitized(sanitized);
      }
    });
  }

  /// Cancels any pending queued operations without disposing the queue.
  void clear() {
    _generation++;
  }

  /// Permanently stops the queue and cancels any queued operations.
  void dispose() {
    _disposed = true;
    _generation++;
  }
}

typedef MacImePreviewState = ({String text, bool isStreamingVoice});

class MacImeInputBridge {
  final TextEditingController controller;
  final MacImeInputEngine engine;
  final MacImeInputQueue queue;
  final bool Function()? isInputActive;
  final VoidCallback? onAutoPairReset;
  final VoidCallback? onStateChanged;
  final Duration settleDelay;

  static const _emptyPreview = (text: '', isStreamingVoice: false);
  final previewText = ValueNotifier<MacImePreviewState>(_emptyPreview);

  // Includes diffs already handed to the FIFO, even if an FFI call is in flight.
  String _lastSentText = '';
  Timer? _settleTimer;
  bool _reentrantReset = false;
  bool _disposed = false;

  MacImeInputBridge({
    required this.controller,
    required MacImeSendKeyCallback sendKey,
    required MacImeSendStringCallback sendString,
    bool Function()? isAllowed,
    this.isInputActive,
    this.onAutoPairReset,
    this.onStateChanged,
    this.settleDelay = kMacImeStreamingSettleDelay,
    void Function(Object error, StackTrace stackTrace)? onError,
    int maxBufferLength = MacImeInputEngine.defaultMaxBufferLength,
  })  : engine = MacImeInputEngine(maxBufferLength: maxBufferLength),
        queue = MacImeInputQueue(
          sendKey: sendKey,
          sendString: sendString,
          isAllowed: isAllowed,
          onError: onError,
        ) {
    _applySentinelValue();
    controller.addListener(_onControllerChanged);
  }

  String get committedText => engine.committedText;

  void _applySentinelValue() {
    _reentrantReset = true;
    try {
      controller.value = MacImeInputEngine.initialEditingValue;
    } finally {
      _reentrantReset = false;
    }
  }

  void reset() {
    if (_disposed) return;
    _settleTimer?.cancel();
    _settleTimer = null;
    _lastSentText = '';
    engine.reset();
    _applySentinelValue();
    previewText.value = _emptyPreview;
    onStateChanged?.call();
  }

  void _send(MacImeInputDiff diff, String target) {
    unawaited(queue.enqueueDiff(
      deleteCount: diff.deleteCount,
      insertText: diff.insertText,
    ));
    _lastSentText = target;
  }

  void _flushStreaming(String target) {
    _settleTimer!.cancel();
    _settleTimer = null;
    _send(MacImeInputDiff.between(_lastSentText, target), target);
  }

  void flushPending() {
    if (_settleTimer == null) return;
    _flushStreaming(committedText);
    _finishUpdate();
  }

  void _finishUpdate({bool autoPair = false}) {
    final composing = engine.composingText;
    if (composing.isEmpty &&
        (autoPair ||
            controller.text.isEmpty ||
            committedText.length >= engine.maxBufferLength)) {
      reset();
      if (autoPair) onAutoPairReset?.call();
    } else {
      previewText.value = (text: composing, isStreamingVoice: false);
      onStateChanged?.call();
    }
  }

  void _onControllerChanged() {
    if (_disposed || _reentrantReset || isInputActive?.call() == false) return;
    final previous = committedText;
    final wasComposing = engine.composingText.isNotEmpty;
    final edit = engine.processValue(controller.value);
    if (edit == null) return;

    final isComposing = engine.composingText.isNotEmpty;
    if (!isComposing &&
        !wasComposing &&
        !edit.isAutoPair &&
        !edit.insertText.contains('\n') &&
        (_settleTimer != null || edit.startsStreaming)) {
      _settleTimer?.cancel();
      _settleTimer = Timer(settleDelay, flushPending);
      final pending = MacImeInputDiff.between(_lastSentText, committedText);
      previewText.value = (text: pending.insertText, isStreamingVoice: true);
      onStateChanged?.call();
      return;
    }

    // The new edit is relative to the previous IME snapshot. Queue that
    // snapshot first without compacting the field underneath the new edit.
    if (_settleTimer != null) _flushStreaming(previous);
    _send(edit, committedText);
    _finishUpdate(autoPair: !isComposing && edit.isAutoPair);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _settleTimer?.cancel();
    _settleTimer = null;
    controller.removeListener(_onControllerChanged);
    queue.dispose();
    previewText.dispose();
  }
}

class MacImePreviewPill extends StatelessWidget {
  final ValueListenable<MacImePreviewState> previewText;

  const MacImePreviewPill({super.key, required this.previewText});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<MacImePreviewState>(
      valueListenable: previewText,
      builder: (context, preview, _) {
        if (preview.text.isEmpty) return const SizedBox.shrink();
        return IgnorePointer(
          ignoring: true,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: const Color(0xEB1A1D24),
                borderRadius: BorderRadius.circular(14),
              ),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                reverse: true,
                physics: const NeverScrollableScrollPhysics(),
                child: Text(
                  preview.text,
                  maxLines: 1,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
