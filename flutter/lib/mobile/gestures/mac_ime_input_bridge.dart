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
  '“”',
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

  /// Only actual rewrites / multi-grapheme erasures enter streaming coalescing.
  /// Pure multi-grapheme insertions (`deleteCount == 0`) commit immediately so
  /// third-party iOS keyboards (whose `UITextDocumentProxy` lacks
  /// `setMarkedText` composing ranges, e.g. WeChat/Sogou/Baidu) and next-word
  /// predictions never stall behind the 650ms voice settle window.
  bool get startsStreaming =>
      deleteCount >= 2 || (deleteCount == 1 && insertText.isNotEmpty);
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
      currentComposing = stripMacImeSentinel(composing.textInside(raw));
      stableText = stripMacImeSentinel(
          composing.textBefore(raw) + composing.textAfter(raw));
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

typedef MacImeModifiers = ({bool alt, bool ctrl, bool shift, bool command});
const _noModifiers = (alt: false, ctrl: false, shift: false, command: false);
typedef MacImeSendKeyCallback = Future<void> Function(
    String keyName, MacImeModifiers modifiers);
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
  final void Function(Object error, StackTrace stackTrace, bool hadInsertion)?
      onError;
  final VoidCallback? onDenied;

  Future<void> _tail = Future<void>.value();
  int _generation = 0;
  bool _disposed = false;
  int _pendingCount = 0;

  MacImeInputQueue({
    required this.sendKey,
    required this.sendString,
    this.isAllowed,
    this.onError,
    this.onDenied,
  });

  bool get isDisposed => _disposed;
  int get pendingCount => _pendingCount;

  /// Resolves when all currently queued operations have finished or cancelled.
  Future<void> get idle => _tail;

  bool _canExecute(int generation) {
    if (_disposed || _generation != generation) return false;
    if (isAllowed?.call() == false) {
      clear();
      onDenied?.call();
      return false;
    }
    return true;
  }

  Future<void> _enqueue(FutureOr<void> Function(int generation) task,
      {bool Function()? enteredInsertion, bool alwaysRunWhileLive = false}) {
    if (_disposed) return Future<void>.value();
    final gen = _generation;
    _pendingCount++;
    final next = _tail.then((_) async {
      if (_disposed || (!alwaysRunWhileLive && !_canExecute(gen))) return;
      await task(gen);
    });
    _tail = next.catchError((Object error, StackTrace stackTrace) {
      if (_disposed || gen != _generation) return;
      clear();
      if (onError != null) {
        onError!(error, stackTrace, enteredInsertion?.call() ?? false);
      } else {
        debugPrint('Mobile IME send failed: ${error.runtimeType}');
      }
    }).whenComplete(() {
      if (_pendingCount > 0) _pendingCount--;
    });
    return _tail;
  }

  Future<void> _dispatchSanitized(String text, MacImeModifiers modifiers,
      {bool asText = false}) {
    if (asText) return sendString(text);
    if (text == '\n') return sendKey('VK_RETURN', modifiers);
    if (text == ' ') return sendKey('VK_SPACE', modifiers);
    if (text.length == 1) return sendKey(text, modifiers);
    return sendString(text);
  }

  /// Enqueues a single key press by name (e.g. `'VK_BACK'`, `'VK_RETURN'`).
  Future<void> enqueueKey(String keyName,
      {MacImeModifiers modifiers = _noModifiers}) {
    final sanitized = stripMacImeSentinel(keyName);
    if (sanitized.isEmpty) return Future<void>.value();
    return _enqueue((gen) async {
      if (!_canExecute(gen)) return;
      await sendKey(sanitized, modifiers);
    });
  }

  /// Enqueues a single character, preserving `'\n' -> VK_RETURN` and
  /// `' ' -> VK_SPACE`.
  Future<void> enqueueChar(String char) {
    return enqueueDiff(deleteCount: 0, insertText: char);
  }

  /// Enqueues [text] after stripping any [kMacImeSentinel].
  Future<void> enqueueText(String text) {
    return enqueueChar(text);
  }

  /// Atomically chains [deleteCount] `VK_BACK` presses strictly followed by
  /// [insertText] (when non-empty).
  Future<void> enqueueDiff({
    required int deleteCount,
    required String insertText,
    bool asText = false,
    MacImeModifiers modifiers = _noModifiers,
  }) {
    final sanitized = stripMacImeSentinel(insertText);
    if (deleteCount <= 0 && sanitized.isEmpty) {
      return Future<void>.value();
    }
    var enteredInsertion = false;
    return _enqueue((gen) async {
      for (var i = 0; i < deleteCount; i++) {
        if (!_canExecute(gen)) return;
        await sendKey('VK_BACK', modifiers);
      }
      if (sanitized.isNotEmpty) {
        if (!_canExecute(gen)) return;
        enteredInsertion = true;
        await _dispatchSanitized(sanitized, modifiers, asText: asText);
      }
    }, enteredInsertion: () => enteredInsertion);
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
  late final MacImeInputQueue queue;
  final bool Function()? isInputActive;
  final MacImeModifiers Function()? captureModifiers;
  final VoidCallback? onAutoPairReset;
  final FocusNode? focusNode;
  final Duration settleDelay;
  final DateTime Function() now;

  static const _emptyPreview = (text: '', isStreamingVoice: false);
  final previewText = ValueNotifier<MacImePreviewState>(_emptyPreview);

  // Includes diffs already handed to the FIFO, even if an FFI call is in flight.
  String _lastSentText = '';
  ({int start, int end, String text})? _preservedMarkedSpan;
  ({MacImeModifiers modifiers, Timer timer})? _stream;
  Timer? _compactTimer;
  DateTime? _continueEraseUntil;
  bool _discardFailedBackspace = false;
  bool _reentrantReset = false;
  bool _disposed = false;

  MacImeInputBridge({
    required this.controller,
    required MacImeSendKeyCallback sendKey,
    required MacImeSendStringCallback sendString,
    bool Function()? isAllowed,
    this.isInputActive,
    this.captureModifiers,
    this.onAutoPairReset,
    this.focusNode,
    this.settleDelay = kMacImeStreamingSettleDelay,
    this.now = DateTime.now,
    void Function(Object error, StackTrace stackTrace)? onSendError,
    int maxBufferLength = MacImeInputEngine.defaultMaxBufferLength,
  }) : engine = MacImeInputEngine(maxBufferLength: maxBufferLength) {
    queue = MacImeInputQueue(
      sendKey: sendKey,
      sendString: sendString,
      isAllowed: isAllowed,
      onDenied: reset,
      onError: (error, stackTrace, hadInsertion) {
        reset();
        _discardFailedBackspace = hadInsertion;
        if (onSendError != null) {
          onSendError(error, stackTrace);
        } else {
          debugPrint('Mobile IME send failed: ${error.runtimeType}');
        }
      },
    );
    _applySentinelValue();
    focusNode?.addListener(_onFocusChanged);
    controller.addListener(_onControllerChanged);
  }

  String get committedText => engine.committedText;
  bool get hasPendingStreamingInput => _stream != null;

  void _onFocusChanged() {
    if (focusNode?.hasFocus == false) {
      flushPending();
      reset();
    }
  }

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
    _stream?.timer.cancel();
    _stream = null;
    _compactTimer?.cancel();
    _compactTimer = null;
    _continueEraseUntil = null;
    _lastSentText = '';
    _preservedMarkedSpan = null;
    _discardFailedBackspace = false;
    engine.reset();
    _applySentinelValue();
    previewText.value = _emptyPreview;
  }

  void _send(MacImeInputDiff diff, String target,
      {bool asText = false, required MacImeModifiers modifiers}) {
    unawaited(queue.enqueueDiff(
      deleteCount: diff.deleteCount,
      insertText: diff.insertText,
      asText: asText,
      modifiers: modifiers,
    ));
    _lastSentText = target;
  }

  void flushPending() => _flushPending(compactImmediately: false);

  void _flushSettled() => _flushPending(compactImmediately: true);

  void _flushPending({required bool compactImmediately}) {
    _continueEraseUntil = null;
    final stream = _stream;
    if (stream == null) return;
    stream.timer.cancel();
    _stream = null;
    if (queue.isAllowed?.call() == false) {
      queue.clear();
      reset();
      return;
    }
    _send(MacImeInputDiff.between(_lastSentText, committedText), committedText,
        asText: true, modifiers: stream.modifiers);
    _finishUpdate(compactImmediately: compactImmediately);
  }

  Future<void> flushPendingAndDrain() {
    flushPending();
    return queue.idle;
  }

  bool get _inputAvailable =>
      isInputActive?.call() != false &&
      focusNode?.hasFocus != false &&
      queue.isAllowed?.call() != false;

  // Pre-hover only positions the pointer. Its completion must precede a tap,
  // but touching down alone must not commit a provisional voice edit.
  Future<void> sendTouchMove(Future<void> Function() move) {
    if (!_disposed && queue.pendingCount == 0 && !_inputAvailable) {
      return move();
    }
    return queue._enqueue((_) => move());
  }

  /// Claims a FIFO position before later controller edits can be enqueued.
  /// Returns false when the caller can dispatch synchronously.
  bool enqueueRemoteAfterPendingIme(FutureOr<void> Function() action,
      {bool resetBaseline = false,
      bool alwaysRunWhileLive = false,
      bool serializeEvenWhenIdle = false}) {
    if (_disposed) return true;
    if (resetBaseline) _discardFailedBackspace = false;
    final reserveIdleSlot = serializeEvenWhenIdle && _inputAvailable;
    if (!hasPendingStreamingInput &&
        queue.pendingCount == 0 &&
        (!resetBaseline || controller.text == kMacImeSentinel) &&
        !reserveIdleSlot) {
      return false;
    }
    unawaited(enqueueRemoteAction(action,
        resetBaseline: resetBaseline, alwaysRunWhileLive: alwaysRunWhileLive));
    return true;
  }

  Future<void> enqueueRemoteAction(FutureOr<void> Function() action,
      {required bool resetBaseline, bool alwaysRunWhileLive = false}) {
    if (_disposed) return Future<void>.value();
    flushPending();
    if (resetBaseline) reset();
    return queue._enqueue((_) => action(),
        alwaysRunWhileLive: alwaysRunWhileLive);
  }

  bool get _canCompactCommittedBuffer =>
      engine.composingText.isEmpty &&
      !hasPendingStreamingInput &&
      committedText.length >= engine.maxBufferLength &&
      (!controller.selection.isValid ||
          (controller.selection.isCollapsed &&
              controller.selection.extentOffset == controller.text.length));

  void _cancelCompactTimer() {
    _compactTimer?.cancel();
    _compactTimer = null;
  }

  void _compactIfIdle() {
    _compactTimer = null;
    if (_disposed || !_canCompactCommittedBuffer) return;
    reset();
  }

  void _finishUpdate({bool autoPair = false, bool compactImmediately = false}) {
    final resetPair = autoPair && onAutoPairReset != null;
    final composing = engine.composingText;
    _cancelCompactTimer();
    if (composing.isEmpty &&
        (resetPair ||
            controller.text.isEmpty ||
            (compactImmediately && _canCompactCommittedBuffer))) {
      reset();
      if (resetPair) onAutoPairReset!();
    } else {
      previewText.value = (text: composing, isStreamingVoice: false);
      if (_canCompactCommittedBuffer) {
        _compactTimer = Timer(settleDelay, _compactIfIdle);
      }
    }
  }

  void _onControllerChanged() {
    if (_disposed || _reentrantReset) return;
    if (queue.isAllowed?.call() == false) {
      queue.clear();
      reset();
      return;
    }
    if (focusNode?.hasFocus == false) {
      _onFocusChanged();
      return;
    }
    if (isInputActive?.call() == false) {
      reset();
      return;
    }

    final wasComposing = engine.composingText.isNotEmpty;
    final previous = committedText;
    final edit = engine.processValue(controller.value);
    if (edit == null) {
      if (!_canCompactCommittedBuffer) {
        _cancelCompactTimer();
      } else {
        _compactTimer ??= Timer(settleDelay, _compactIfIdle);
      }
      return;
    }
    _cancelCompactTimer();
    final modifiers = captureModifiers?.call() ?? _noModifiers;
    final sentinelBackspace =
        previous.isEmpty && controller.text.isEmpty && edit.deleteCount == 1;
    final discardBackspace = _discardFailedBackspace;
    final composing = engine.composingText.isNotEmpty;
    if (!composing) _preservedMarkedSpan = null;
    if (sentinelBackspace || committedText.isNotEmpty || composing) {
      _discardFailedBackspace = false;
    }
    final inserted = edit.insertText;
    final stream = _stream;
    final eraseUntil = _continueEraseUntil;
    _continueEraseUntil = null;
    final target = composing ? _hostTargetWhileComposing() : committedText;
    var hostDiff = MacImeInputDiff.between(_lastSentText, target);
    final endsWithBoundary = inserted.endsWith('\n') || inserted.endsWith(' ');
    if (!composing && !sentinelBackspace && target == _lastSentText) {
      stream?.timer.cancel();
      _stream = null;
      // A burst erasing through the host baseline can continue deleting on
      // the next edit. Keep only its quiet-period deadline, with no pending send.
      if (stream != null &&
          edit.deleteCount > 0 &&
          inserted.isEmpty &&
          target.isNotEmpty) {
        _continueEraseUntil = now().add(settleDelay);
      }
      _finishUpdate();
      return;
    }
    final selection = controller.selection;
    final caretBeforeEnd = selection.isValid &&
        selection.isCollapsed &&
        selection.extentOffset < controller.text.length;
    final boundary = endsWithBoundary ? inserted[inserted.length - 1] : '';
    final standaloneBoundaryAppend =
        !caretBeforeEnd && edit.deleteCount == 0 && (inserted == '\n' || inserted == ' ');
    final retainedBoundary = endsWithBoundary &&
        !standaloneBoundaryAppend &&
        (caretBeforeEnd ||
            !hostDiff.insertText.endsWith(boundary) ||
            (edit.deleteCount > 0 &&
                (previous.endsWith(boundary) ||
                    (hostDiff.deleteCount > 0 &&
                        _lastSentText.endsWith(boundary)))));
    final beforeBoundary =
        endsWithBoundary ? inserted.substring(0, inserted.length - 1) : '';
    final streamingBoundary = (hasPendingStreamingInput || edit.startsStreaming) &&
        !composing &&
        endsWithBoundary &&
        !retainedBoundary &&
        !beforeBoundary.contains('\n') &&
        !beforeBoundary.endsWith(' ');
    final delimiter = !retainedBoundary &&
        (inserted.contains('\n') || inserted == ' ' || streamingBoundary);
    // An insertion at the iOS caret inside a pair must also replay the
    // unchanged right suffix because the remote cursor is at the end.
    final oldTail = previous.characters.takeLast(edit.deleteCount);
    final inlineInsertion = edit.deleteCount > 0 &&
        edit.insertText.isNotEmpty &&
        caretBeforeEnd &&
        inserted.characters.skip(1) == oldTail;
    final inlineDeletion =
        !composing && caretBeforeEnd && _deletedGraphemeAtCaret(previous);
    if (!composing &&
        !wasComposing &&
        !sentinelBackspace &&
        !edit.isAutoPair &&
        !delimiter &&
        (hasPendingStreamingInput ||
            (eraseUntil != null &&
                inserted.isEmpty &&
                now().isBefore(eraseUntil)) ||
            (edit.startsStreaming && !inlineInsertion && !inlineDeletion))) {
      stream?.timer.cancel();
      _stream = (modifiers: modifiers, timer: Timer(settleDelay, _flushSettled));
      previewText.value = (text: hostDiff.insertText, isStreamingVoice: true);
      return;
    }

    if (hasPendingStreamingInput && edit.isAutoPair && !composing) {
      _send(MacImeInputDiff.between(_lastSentText, previous), previous,
          modifiers: stream!.modifiers);
      hostDiff = MacImeInputDiff.between(previous, target);
    }
    stream?.timer.cancel();
    _stream = null;
    if (streamingBoundary) {
      final target = committedText.substring(0, committedText.length - 1);
      _send(MacImeInputDiff.between(_lastSentText, target), target,
          asText: true, modifiers: stream?.modifiers ?? modifiers);
      _send(MacImeInputDiff(0, boundary), committedText, modifiers: modifiers);
    } else {
      // A host diff can replay whitespace that the local edit never typed.
      final replayedBoundary =
          (hostDiff.insertText == ' ' || hostDiff.insertText == '\n') &&
              hostDiff.insertText != inserted;
      _send(hostDiff, target,
          asText: retainedBoundary || replayedBoundary, modifiers: modifiers);
    }
    if (sentinelBackspace && !discardBackspace) {
      unawaited(queue.enqueueKey('VK_BACK', modifiers: modifiers));
    }
    _finishUpdate(autoPair: !composing && edit.isAutoPair);
  }

  bool _deletedGraphemeAtCaret(String previous) {
    if (previous.length <= committedText.length) return false;
    // A common-prefix diff can place a deletion after the wrong repeated letter.
    final prefix = stripMacImeSentinel(
        controller.text.substring(0, controller.selection.extentOffset));
    final suffix = committedText.substring(prefix.length);
    if (suffix.isEmpty) return false;
    final removed =
        previous.substring(prefix.length, previous.length - suffix.length);
    return previous.startsWith(prefix) &&
        previous.endsWith(suffix) &&
        removed.characters.length == 1;
  }

  // Re-marking a word already on the host must not erase it. A newly
  // committed prefix inside a pair, however, must replay the closing symbol.
  String _hostTargetWhileComposing() {
    final value = controller.value;
    final prefix = stripMacImeSentinel(value.composing.textBefore(value.text));
    final suffix = stripMacImeSentinel(value.composing.textAfter(value.text));
    final marked = engine.composingText;
    var span = _preservedMarkedSpan;
    if (span == null) {
      // Fresh Pinyin inserted around untouched host text (e.g. "hi [n]name")
      // must keep the host unchanged instead of matching suffix characters.
      if (prefix + suffix == _lastSentText) {
        return _lastSentText;
      }
      if (_lastSentText.startsWith(prefix + marked)) {
        span = (
          start: prefix.length,
          end: prefix.length + marked.length,
          text: marked,
        );
        _preservedMarkedSpan = span;
      }
    }
    if (span != null) {
      var activeMarked = span.text;
      if (prefix.length >= span.start && prefix.length <= span.end) {
        final committedHead = prefix.substring(span.start);
        if (activeMarked.startsWith(committedHead)) {
          activeMarked = activeMarked.substring(committedHead.length);
        }
      }
      return prefix + activeMarked + suffix;
    }
    if (_lastSentText.length >= prefix.length + suffix.length &&
        _lastSentText.startsWith(prefix) &&
        _lastSentText.endsWith(suffix)) {
      return _lastSentText;
    }
    return committedText;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _stream?.timer.cancel();
    _stream = null;
    _cancelCompactTimer();
    focusNode?.removeListener(_onFocusChanged);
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
