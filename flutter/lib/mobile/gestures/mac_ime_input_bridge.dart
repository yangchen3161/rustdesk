import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// Zero-width space sentinel used inside the hidden direct-input text field so
/// soft-keyboard Backspace always triggers an editing delta on an empty buffer
/// without ever using printable ASCII characters (such as `'1'`).
///
/// This character is NEVER emitted to the remote peer.
const String kMacImeSentinel = '\u200B';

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

  /// Current sentinel-free active pre-edit composing text (`''` when inactive).
  final String composingText;

  /// Whether the hidden text controller should be reset back to
  /// [MacImeInputEngine.initialEditingValue].
  final bool needsSentinelReset;

  /// Whether [insertText] matched [kMacImeAutoPairedPunctuation].
  final bool autoPairDetected;

  const MacImeInputDiff({
    required this.deleteCount,
    required this.insertText,
    required this.composingText,
    required this.needsSentinelReset,
    required this.autoPairDetected,
  });

  bool get hasRemoteActions => deleteCount > 0 || insertText.isNotEmpty;
}

/// Pure, platform-unified IME state machine for mobile soft-keyboard input.
///
/// Key guarantees:
/// - Uses [kMacImeSentinel] (`\u200B`) instead of printable ASCII sentinels.
/// - Strictly isolates active `composing` ranges so Pinyin/candidate pre-edit
///   letters are never leaked to the remote host (both iOS and Android).
/// - Flushes committed prefixes immediately even if a trailing composing range
///   is active in the same platform update.
/// - Computes minimal grapheme-cluster common-prefix diffs so equal-length
///   replacements, multi-char rewrites, and surrogate-pair emojis produce exact
///   `VK_BACK` counts and never split UTF-16 surrogate pairs.
/// - Compacts the local buffer back to [kMacImeSentinel] once committed length
///   reaches [maxBufferLength] while composing is inactive.
class MacImeInputEngine {
  static const int defaultMaxBufferLength = 128;

  final int maxBufferLength;

  String _lastCommittedText = '';
  String _composingText = '';
  String _lastRawText = kMacImeSentinel;
  TextRange _lastComposing = TextRange.empty;
  bool _hadActiveComposing = false;
  bool _lastRawHadSentinel = true;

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
    _hadActiveComposing = false;
    _lastRawHadSentinel = true;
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

    final prevHadComposing = _hadActiveComposing;
    final prevRawHadSentinel = _lastRawHadSentinel;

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

    final bool hasActiveComposing = currentComposing.isNotEmpty;

    final oldClusters = _lastCommittedText.characters.toList(growable: false);
    final newClusters = stableText.characters.toList(growable: false);
    var common = 0;
    while (common < oldClusters.length &&
        common < newClusters.length &&
        oldClusters[common] == newClusters[common]) {
      common++;
    }

    var deleteCount = oldClusters.length - common;
    final insertText = common < newClusters.length
        ? newClusters.sublist(common).join()
        : '';

    var needsSentinelReset = false;
    var autoPairDetected = false;

    if (!hasActiveComposing && raw.isEmpty) {
      if (deleteCount == 0 &&
          insertText.isEmpty &&
          _lastCommittedText.isEmpty &&
          !prevHadComposing &&
          prevRawHadSentinel) {
        // User pressed Backspace on an empty buffer, deleting the sentinel.
        deleteCount = 1;
      }
      needsSentinelReset = true;
    }

    if (!hasActiveComposing &&
        deleteCount == 0 &&
        kMacImeAutoPairedPunctuation.contains(insertText)) {
      autoPairDetected = true;
      needsSentinelReset = true;
    }

    _composingText = currentComposing;
    _hadActiveComposing = hasActiveComposing;

    if (!hasActiveComposing &&
        !needsSentinelReset &&
        stableText.length >= maxBufferLength) {
      needsSentinelReset = true;
    }

    if (needsSentinelReset) {
      _lastCommittedText = '';
      _lastRawText = kMacImeSentinel;
      _lastComposing = TextRange.empty;
      _lastRawHadSentinel = true;
    } else {
      _lastCommittedText = stableText;
      _lastRawText = raw;
      _lastComposing = composing;
      _lastRawHadSentinel = raw.contains(kMacImeSentinel);
    }

    return MacImeInputDiff(
      deleteCount: deleteCount,
      insertText: insertText,
      composingText: currentComposing,
      needsSentinelReset: needsSentinelReset,
      autoPairDetected: autoPairDetected,
    );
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

  Future<void> _dispatchSanitized(
    String sanitized, {
    required bool atomicString,
  }) async {
    if (sanitized.isEmpty) return;
    if (atomicString) {
      await sendString(sanitized);
      return;
    }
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
      await _dispatchSanitized(sanitized, atomicString: false);
    });
  }

  /// Enqueues [text] after stripping any [kMacImeSentinel].
  ///
  /// When [atomicString] is true (e.g. Draft/Voice Send), the entire text is
  /// delivered in a single `sessionInputString` call.
  Future<void> enqueueText(String text, {bool atomicString = false}) {
    final sanitized = stripMacImeSentinel(text);
    if (sanitized.isEmpty) return Future<void>.value();
    return _enqueue((gen) async {
      if (!_canExecute(gen)) return;
      await _dispatchSanitized(sanitized, atomicString: atomicString);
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
        await _dispatchSanitized(sanitized, atomicString: false);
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

/// Connects a Flutter [TextEditingController] to [MacImeInputEngine] and
/// [MacImeInputQueue], exposing live pre-edit composing text via [composingText].
class MacImeInputBridge {
  final TextEditingController controller;
  final MacImeInputEngine engine;
  final MacImeInputQueue queue;

  /// Gate evaluated on direct-mode controller updates (e.g. soft keyboard open,
  /// not in Draft/Voice mode, and keyboard input permitted).
  final bool Function()? isDirectModeActive;

  /// Optional callback fired after auto-paired punctuation (e.g. `()`) is sent
  /// and the local buffer is reset.
  final VoidCallback? onAutoPairReset;

  /// Optional callback invoked after every processed controller update.
  final VoidCallback? onStateChanged;

  final ValueNotifier<String> composingText = ValueNotifier<String>('');

  bool _reentrantReset = false;
  bool _disposed = false;

  MacImeInputBridge({
    required this.controller,
    required MacImeSendKeyCallback sendKey,
    required MacImeSendStringCallback sendString,
    bool Function()? isAllowed,
    this.isDirectModeActive,
    this.onAutoPairReset,
    this.onStateChanged,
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

  /// Resets the hidden direct-mode buffer back to [kMacImeSentinel] without
  /// dropping already-queued remote input events.
  void reset() {
    if (_disposed) return;
    engine.reset();
    if (composingText.value.isNotEmpty) {
      composingText.value = '';
    }
    _applySentinelValue();
    onStateChanged?.call();
  }

  /// Clears only the published composing preview (e.g. when entering Draft mode).
  void clearComposingPreview() {
    if (_disposed) return;
    if (composingText.value.isNotEmpty) {
      composingText.value = '';
    }
  }

  /// Sends finalized text from Draft/Voice mode in a single atomic
  /// `sessionInputString` call via [queue].
  Future<void> sendDraftText(String text) {
    if (_disposed) return Future<void>.value();
    return queue.enqueueText(text, atomicString: true);
  }

  void _onControllerChanged() {
    if (_disposed || _reentrantReset) return;
    if (isDirectModeActive != null && !isDirectModeActive!()) {
      return;
    }

    final diff = engine.processValue(controller.value);
    if (diff == null) return;

    if (composingText.value != diff.composingText) {
      composingText.value = diff.composingText;
    }

    if (diff.hasRemoteActions) {
      unawaited(
        queue.enqueueDiff(
          deleteCount: diff.deleteCount,
          insertText: diff.insertText,
        ),
      );
    }

    if (diff.needsSentinelReset) {
      _applySentinelValue();
    }

    onStateChanged?.call();

    if (diff.autoPairDetected) {
      onAutoPairReset?.call();
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    controller.removeListener(_onControllerChanged);
    queue.dispose();
    composingText.dispose();
  }
}

/// Floating pre-edit composing preview pill and one-tap Voice/Draft input bar
/// rendered directly above the mobile soft keyboard (or `MacKeyboardPanel`).
///
/// - **Direct Mode (`draftMode == false`)**:
///   - When [composingText] is non-empty, displays a compact dark glass pill
///     showing the active pre-edit Pinyin/candidate string alongside a quick
///     `草稿/语音` toggle chip.
///   - When [composingText] is empty, renders only a subtle right-aligned
///     `语音/草稿` chip so the remote viewport remains unobstructed.
/// - **Draft / Voice Mode (`draftMode == true`)**:
///   - Expands a native Flutter [TextField] so continuous voice dictation (such
///     as WeChat IME voice input) can rewrite/reorder clauses locally with zero
///     remote cursor jitter, then sends the finalized text in one atomic call.
class MacImeAssistBar extends StatefulWidget {
  final ValueNotifier<String> composingText;
  final bool draftMode;
  final ValueChanged<bool> onDraftModeChanged;
  final ValueChanged<String> onSendDraft;

  /// Optional callback receiving this widget's visible bounding [Rect] in the
  /// coordinate space of the nearest ancestor [RenderStack] (or global coords
  /// when no stack exists), used to block accidental remote canvas clicks
  /// underneath the bar.
  final ValueChanged<Rect?>? onBlockedRectChanged;

  const MacImeAssistBar({
    super.key,
    required this.composingText,
    required this.draftMode,
    required this.onDraftModeChanged,
    required this.onSendDraft,
    this.onBlockedRectChanged,
  });

  static const String draftPlaceholder = '语音/草稿输入（编辑完点发送，防语序错乱）';

  @override
  State<MacImeAssistBar> createState() => _MacImeAssistBarState();
}

class _MacImeAssistBarState extends State<MacImeAssistBar> {
  final TextEditingController _draftController = TextEditingController();
  final FocusNode _draftFocusNode = FocusNode();
  final GlobalKey _interactiveBoundsKey = GlobalKey();
  Rect? _lastReportedRect;

  @override
  void initState() {
    super.initState();
    _draftController.addListener(_onDraftChanged);
    widget.composingText.addListener(_scheduleBoundsSync);
    _scheduleBoundsSync();
    if (widget.draftMode) {
      _requestDraftFocusNextFrame();
    }
  }

  @override
  void didUpdateWidget(covariant MacImeAssistBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.composingText != widget.composingText) {
      oldWidget.composingText.removeListener(_scheduleBoundsSync);
      widget.composingText.addListener(_scheduleBoundsSync);
    }
    if (widget.draftMode && !oldWidget.draftMode) {
      _requestDraftFocusNextFrame();
    } else if (!widget.draftMode && oldWidget.draftMode) {
      _draftFocusNode.unfocus();
    }
    _scheduleBoundsSync();
  }

  @override
  void dispose() {
    widget.composingText.removeListener(_scheduleBoundsSync);
    if (_lastReportedRect != null) {
      _lastReportedRect = null;
      widget.onBlockedRectChanged?.call(null);
    }
    _draftController.removeListener(_onDraftChanged);
    _draftController.dispose();
    _draftFocusNode.dispose();
    super.dispose();
  }

  void _onDraftChanged() {
    if (mounted) {
      setState(() {});
      _scheduleBoundsSync();
    }
  }

  void _requestDraftFocusNextFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.draftMode) {
        _draftFocusNode.requestFocus();
      }
    });
  }

  void _scheduleBoundsSync() {
    if (widget.onBlockedRectChanged == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final boundsContext = _interactiveBoundsKey.currentContext;
      final box = boundsContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.attached || !box.hasSize) {
        if (_lastReportedRect != null) {
          _lastReportedRect = null;
          widget.onBlockedRectChanged?.call(null);
        }
        return;
      }
      final stackObj = context.findAncestorRenderObjectOfType<RenderStack>();
      final origin = stackObj != null
          ? box.localToGlobal(Offset.zero, ancestor: stackObj)
          : box.localToGlobal(Offset.zero);
      final rect = origin & box.size;
      if (_lastReportedRect != rect) {
        _lastReportedRect = rect;
        widget.onBlockedRectChanged?.call(rect);
      }
    });
  }

  void _handleSendDraft() {
    final sanitized = stripMacImeSentinel(_draftController.text);
    if (sanitized.isEmpty) return;
    widget.onSendDraft(sanitized);
    _draftController.clear();
    if (mounted && widget.draftMode) {
      _draftFocusNode.requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<SizeChangedLayoutNotification>(
      onNotification: (_) {
        _scheduleBoundsSync();
        return false;
      },
      child: widget.draftMode ? _buildDraftBar() : _buildDirectAssist(),
    );
  }

  Widget _buildDirectAssist() {
    return ValueListenableBuilder<String>(
      valueListenable: widget.composingText,
      builder: (context, composing, _) {
        if (composing.isEmpty) {
          return Align(
            alignment: Alignment.bottomRight,
            child: Padding(
              padding: const EdgeInsets.only(right: 8, bottom: 6),
              child: SizeChangedLayoutNotifier(
                child: KeyedSubtree(
                  key: _interactiveBoundsKey,
                  child: _buildDraftToggleChip(compact: false),
                ),
              ),
            ),
          );
        }

        return Padding(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
          child: SizeChangedLayoutNotifier(
            child: Container(
              key: _interactiveBoundsKey,
              constraints: const BoxConstraints(minHeight: 34),
              decoration: BoxDecoration(
                color: const Color(0xEB1A1D24),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: const Color(0xFF60A5FA).withOpacity(0.45),
                  width: 0.9,
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(0.32),
                    blurRadius: 10,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              child: Row(
                key: const ValueKey('mac-ime-composing-pill'),
                children: [
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: const Color(0xFF3B82F6).withOpacity(0.24),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: const Text(
                      '拼音',
                      style: TextStyle(
                        color: Color(0xFF93C5FD),
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      reverse: true,
                      child: Text(
                        composing,
                        key: const ValueKey('mac-ime-composing-text'),
                        maxLines: 1,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          letterSpacing: 0.2,
                        ),
                      ),
                    ),
                  ),
                  Container(
                    width: 0.8,
                    height: 16,
                    margin: const EdgeInsets.symmetric(horizontal: 8),
                    color: Colors.white.withOpacity(0.14),
                  ),
                  _buildDraftToggleChip(compact: true),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildDraftToggleChip({required bool compact}) {
    return Material(
      color: compact ? Colors.white.withOpacity(0.08) : const Color(0xD91A1D24),
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        key: const ValueKey('mac-ime-draft-toggle-chip'),
        borderRadius: BorderRadius.circular(16),
        onTap: () => widget.onDraftModeChanged(true),
        child: Container(
          decoration: compact
              ? null
              : BoxDecoration(
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: Colors.white.withOpacity(0.16),
                    width: 0.8,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.28),
                      blurRadius: 8,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 8 : 10,
            vertical: compact ? 4 : 5,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: const [
              Icon(
                Icons.mic_none_rounded,
                size: 14,
                color: Color(0xFF93C5FD),
              ),
              SizedBox(width: 4),
              Text(
                '语音/草稿',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDraftBar() {
    final hasText = stripMacImeSentinel(_draftController.text).isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
      child: SizeChangedLayoutNotifier(
        child: Material(
          key: _interactiveBoundsKey,
          color: const Color(0xF21A1D24),
          borderRadius: BorderRadius.circular(14),
          elevation: 6,
          child: Container(
            key: const ValueKey('mac-ime-draft-bar'),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: const Color(0xFF60A5FA).withOpacity(0.45),
                width: 0.9,
              ),
            ),
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                SizedBox(
                  height: 34,
                  child: Material(
                    color: Colors.white.withOpacity(0.08),
                    borderRadius: BorderRadius.circular(10),
                    child: InkWell(
                      key: const ValueKey('mac-ime-draft-close-btn'),
                      borderRadius: BorderRadius.circular(10),
                      onTap: () => widget.onDraftModeChanged(false),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 8),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.bolt_rounded,
                              size: 14,
                              color: Colors.white70,
                            ),
                            SizedBox(width: 2),
                            Text(
                              '直连',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 34),
                    decoration: BoxDecoration(
                      color: const Color(0xFF101218),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: Colors.white.withOpacity(0.12),
                        width: 0.8,
                      ),
                    ),
                    padding: const EdgeInsets.only(left: 10, right: 4),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: TextField(
                            key: const ValueKey('mac-ime-draft-textfield'),
                            controller: _draftController,
                            focusNode: _draftFocusNode,
                            autofocus: true,
                            minLines: 1,
                            maxLines: 3,
                            keyboardType: TextInputType.multiline,
                            textInputAction: TextInputAction.newline,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13.5,
                              height: 1.3,
                            ),
                            cursorColor: const Color(0xFF60A5FA),
                            decoration: const InputDecoration(
                              isDense: true,
                              border: InputBorder.none,
                              hintText: MacImeAssistBar.draftPlaceholder,
                              hintStyle: TextStyle(
                                color: Colors.white54,
                                fontSize: 12,
                              ),
                              contentPadding:
                                  EdgeInsets.symmetric(vertical: 8),
                            ),
                          ),
                        ),
                        if (_draftController.text.isNotEmpty)
                          SizedBox(
                            width: 28,
                            height: 34,
                            child: IconButton(
                              key: const ValueKey('mac-ime-draft-clear-btn'),
                              padding: EdgeInsets.zero,
                              iconSize: 16,
                              splashRadius: 16,
                              tooltip: '清空',
                              color: Colors.white54,
                              icon: const Icon(Icons.cancel_rounded),
                              onPressed: () {
                                _draftController.clear();
                                _draftFocusNode.requestFocus();
                              },
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                SizedBox(
                  height: 34,
                  child: Material(
                    color: hasText
                        ? const Color(0xFF2563EB)
                        : Colors.white.withOpacity(0.1),
                    borderRadius: BorderRadius.circular(10),
                    child: InkWell(
                      key: const ValueKey('mac-ime-draft-send-btn'),
                      borderRadius: BorderRadius.circular(10),
                      onTap: hasText ? _handleSendDraft : null,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: Center(
                          child: Text(
                            '发送',
                            style: TextStyle(
                              color: hasText ? Colors.white : Colors.white38,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
