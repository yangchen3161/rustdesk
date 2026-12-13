import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

const String kSessionCommonKeySyncClipboardText = 'sync-clipboard-text';
const String kSessionCommonKeyIsTextClipboardReady = 'is_text_clipboard_ready';
const String kSessionCommonKeyTextClipboardSentSeq = 'text_clipboard_sent_seq';
const int kMaxMobileClipboardTextBytes = 800 * 1024;

const Duration kIosPasteSettleDelay = Duration(milliseconds: 140);
const Duration kAndroidPasteSettleDelay = Duration(milliseconds: 420);

bool isMobilePasteKeyCombo(
  String name, {
  required bool ctrl,
  required bool command,
}) =>
    name == 'VK_V' && (command || ctrl);

bool isMobileHardwarePasteKey(
  PhysicalKeyboardKey physicalKey,
  LogicalKeyboardKey logicalKey, {
  required bool ctrl,
  required bool command,
}) =>
    (command || ctrl) &&
    (physicalKey == PhysicalKeyboardKey.keyV ||
        logicalKey == LogicalKeyboardKey.keyV);

bool _exceedsMobileClipboardByteLimit(String text) {
  // Every UTF-16 code unit encodes to at least 1 UTF-8 byte, so reject huge
  // strings before allocating a UTF-8 buffer.
  if (text.length > kMaxMobileClipboardTextBytes) {
    return true;
  }
  return utf8.encode(text).length > kMaxMobileClipboardTextBytes;
}

enum MobileClipboardSyncTrigger {
  sessionReady,
  foregroundResume,
  beforePaste,
}

enum MobileClipboardSyncOutcome {
  sent,
  alreadySynced,
  notReady,
  emptyOrDenied,
  deferred,
}

enum IosClipboardReadStatus {
  ok,
  unchanged,
  remoteEcho,
  empty,
  tooLarge,
  deniedOrEmpty,
  unsupported,
}

class IosClipboardReadResult {
  final IosClipboardReadStatus status;
  final int? changeCount;
  final String? text;

  const IosClipboardReadResult({
    required this.status,
    this.changeCount,
    this.text,
  });

  factory IosClipboardReadResult.fromChannelMap(Map<Object?, Object?>? raw) {
    if (raw == null) {
      return const IosClipboardReadResult(
        status: IosClipboardReadStatus.unsupported,
      );
    }
    final statusStr = raw['status']?.toString() ?? '';
    final changeCount = (raw['changeCount'] as num?)?.toInt();
    final text = raw['text'] as String?;
    switch (statusStr) {
      case 'ok':
        return IosClipboardReadResult(
          status: IosClipboardReadStatus.ok,
          changeCount: changeCount,
          text: text,
        );
      case 'unchanged':
        return IosClipboardReadResult(
          status: IosClipboardReadStatus.unchanged,
          changeCount: changeCount,
        );
      case 'remote_echo':
        return IosClipboardReadResult(
          status: IosClipboardReadStatus.remoteEcho,
          changeCount: changeCount,
        );
      case 'empty':
        return IosClipboardReadResult(
          status: IosClipboardReadStatus.empty,
          changeCount: changeCount,
        );
      case 'too_large':
        return IosClipboardReadResult(
          status: IosClipboardReadStatus.tooLarge,
          changeCount: changeCount,
        );
      case 'denied_or_empty':
        return IosClipboardReadResult(
          status: IosClipboardReadStatus.deniedOrEmpty,
          changeCount: changeCount,
        );
      default:
        return IosClipboardReadResult(
          status: IosClipboardReadStatus.unsupported,
          changeCount: changeCount,
        );
    }
  }
}

class MobileClipboardBridge {
  static const MethodChannel _iosChannel =
      MethodChannel('com.orbilume.lumedesk/clipboard');

  static Future<IosClipboardReadResult> readIosTextIfChanged({
    int? lastKnownChangeCount,
    String? sessionId,
  }) async {
    try {
      final raw = await _iosChannel.invokeMethod<Map<Object?, Object?>>(
        'readTextIfChanged',
        <String, Object?>{
          if (lastKnownChangeCount != null)
            'lastKnownChangeCount': lastKnownChangeCount,
          if (sessionId != null) 'sessionId': sessionId,
        },
      );
      return IosClipboardReadResult.fromChannelMap(raw);
    } on MissingPluginException {
      return const IosClipboardReadResult(
        status: IosClipboardReadStatus.unsupported,
      );
    } on PlatformException {
      return const IosClipboardReadResult(
        status: IosClipboardReadStatus.unsupported,
      );
    } catch (_) {
      return const IosClipboardReadResult(
        status: IosClipboardReadStatus.unsupported,
      );
    }
  }

  static Future<void> writeRemoteText({
    required String text,
    String? sessionId,
  }) async {
    try {
      await _iosChannel.invokeMethod<Object?>(
        'writeRemoteText',
        <String, Object?>{
          'text': text,
          if (sessionId != null) 'sessionId': sessionId,
        },
      );
    } catch (_) {
      try {
        await Clipboard.setData(ClipboardData(text: text));
      } catch (_) {}
    }
  }
}

typedef MobileClipboardDelay = Future<void> Function(Duration duration);
typedef MobileClipboardNow = DateTime Function();
typedef IosClipboardReader = Future<IosClipboardReadResult> Function({
  int? lastKnownChangeCount,
  String? sessionId,
});
typedef IosFallbackClipboardReader = Future<String?> Function();
typedef AndroidClipboardSyncer = Future<String> Function({required bool force});

class MobileClipboardSyncController {
  final bool isIOS;
  final bool isAndroid;
  final String sessionId;
  final bool Function() isSessionClipboardReady;
  final String Function() readSentSeq;
  final Future<void> Function(String text) sendTextToRemote;
  final IosClipboardReader readIosClipboard;
  final IosFallbackClipboardReader readFallbackClipboard;
  final AndroidClipboardSyncer syncAndroidClipboard;
  final MobileClipboardDelay delay;
  final MobileClipboardNow now;
  final Duration iosPasteSettleDelay;
  final Duration androidPasteSettleDelay;

  int? _lastSyncedIosChangeCount;
  int? _lastDeniedIosChangeCount;
  String? _lastFallbackSyncedText;
  bool _hasSyncedAndroidInCurrentRound = false;
  DateTime? _lastSentAt;
  Duration? _pendingAndroidSettleRemaining;
  int _generation = 0;
  bool _disposed = false;
  Future<MobileClipboardSyncOutcome>? _inFlight;
  int _inFlightGeneration = -1;
  MobileClipboardSyncTrigger? _inFlightTrigger;

  MobileClipboardSyncController({
    required this.isIOS,
    required this.isAndroid,
    required this.sessionId,
    required this.isSessionClipboardReady,
    required this.readSentSeq,
    required this.sendTextToRemote,
    IosClipboardReader? readIosClipboard,
    IosFallbackClipboardReader? readFallbackClipboard,
    required this.syncAndroidClipboard,
    MobileClipboardDelay? delay,
    MobileClipboardNow? now,
    this.iosPasteSettleDelay = kIosPasteSettleDelay,
    this.androidPasteSettleDelay = kAndroidPasteSettleDelay,
  })  : readIosClipboard =
            readIosClipboard ?? MobileClipboardBridge.readIosTextIfChanged,
        readFallbackClipboard = readFallbackClipboard ?? _defaultFallbackRead,
        delay = delay ?? Future<void>.delayed,
        now = now ?? DateTime.now;

  static Future<String?> _defaultFallbackRead() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      return data?.text;
    } catch (_) {
      return null;
    }
  }

  bool _safeIsSessionReady() {
    if (_disposed) return false;
    try {
      return isSessionClipboardReady();
    } catch (_) {
      return false;
    }
  }

  String _safeReadSentSeq() {
    try {
      return readSentSeq();
    } catch (_) {
      return '';
    }
  }

  Future<MobileClipboardSyncOutcome> sync({
    required MobileClipboardSyncTrigger trigger,
  }) async {
    if (_disposed || (!isIOS && !isAndroid)) {
      return MobileClipboardSyncOutcome.notReady;
    }
    if (!_safeIsSessionReady()) {
      return MobileClipboardSyncOutcome.notReady;
    }

    while (_inFlight != null) {
      final existing = _inFlight!;
      final existingGen = _inFlightGeneration;
      final existingTrigger = _inFlightTrigger;
      final MobileClipboardSyncOutcome result;
      try {
        result = await existing;
      } catch (_) {
        if (_disposed || !_safeIsSessionReady()) {
          return MobileClipboardSyncOutcome.notReady;
        }
        continue;
      }
      if (_disposed || !_safeIsSessionReady()) {
        return MobileClipboardSyncOutcome.notReady;
      }
      final sameGen = existingGen == _generation;
      if (sameGen &&
          (trigger != MobileClipboardSyncTrigger.beforePaste ||
              result == MobileClipboardSyncOutcome.sent ||
              existingTrigger == MobileClipboardSyncTrigger.beforePaste)) {
        return result;
      }
    }

    final gen = _generation;
    final task = _runSyncSafe(trigger: trigger, gen: gen);
    _inFlight = task;
    _inFlightGeneration = gen;
    _inFlightTrigger = trigger;
    try {
      return await task;
    } finally {
      if (identical(_inFlight, task)) {
        _inFlight = null;
        _inFlightGeneration = -1;
        _inFlightTrigger = null;
      }
    }
  }

  Future<MobileClipboardSyncOutcome> _runSyncSafe({
    required MobileClipboardSyncTrigger trigger,
    required int gen,
  }) async {
    try {
      if (isIOS) {
        return await _syncIos(trigger: trigger, gen: gen);
      }
      if (isAndroid) {
        return await _syncAndroid(trigger: trigger, gen: gen);
      }
      return MobileClipboardSyncOutcome.notReady;
    } catch (_) {
      return MobileClipboardSyncOutcome.notReady;
    }
  }

  Future<MobileClipboardSyncOutcome> _syncIos({
    required MobileClipboardSyncTrigger trigger,
    required int gen,
  }) async {
    // On automatic triggers (connect / foreground resume), skip a changeCount
    // the user previously denied so we don't nag with repeated iOS 16+ prompts.
    // On explicit paste, allow retrying once so the user can tap Allow Paste.
    final int? lastKnown = trigger == MobileClipboardSyncTrigger.beforePaste
        ? _lastSyncedIosChangeCount
        : (_lastDeniedIosChangeCount ?? _lastSyncedIosChangeCount);

    final res = await readIosClipboard(
      lastKnownChangeCount: lastKnown,
      sessionId: sessionId,
    );
    if (_disposed || gen != _generation || !_safeIsSessionReady()) {
      return MobileClipboardSyncOutcome.notReady;
    }

    switch (res.status) {
      case IosClipboardReadStatus.remoteEcho:
        if (res.changeCount != null) {
          _lastSyncedIosChangeCount = res.changeCount;
          _lastDeniedIosChangeCount = null;
        }
        return MobileClipboardSyncOutcome.alreadySynced;
      case IosClipboardReadStatus.unchanged:
        return MobileClipboardSyncOutcome.alreadySynced;
      case IosClipboardReadStatus.empty:
      case IosClipboardReadStatus.tooLarge:
        if (res.changeCount != null) {
          _lastSyncedIosChangeCount = res.changeCount;
          _lastDeniedIosChangeCount = null;
        }
        return MobileClipboardSyncOutcome.emptyOrDenied;
      case IosClipboardReadStatus.deniedOrEmpty:
        if (res.changeCount != null) {
          _lastDeniedIosChangeCount = res.changeCount;
        }
        return MobileClipboardSyncOutcome.emptyOrDenied;
      case IosClipboardReadStatus.unsupported:
        // Fallback only for explicit paste when running without the native bridge.
        if (trigger != MobileClipboardSyncTrigger.beforePaste) {
          return MobileClipboardSyncOutcome.notReady;
        }
        final text = await readFallbackClipboard();
        if (_disposed || gen != _generation || !_safeIsSessionReady()) {
          return MobileClipboardSyncOutcome.notReady;
        }
        if (text == null || text.isEmpty) {
          return MobileClipboardSyncOutcome.emptyOrDenied;
        }
        if (text == _lastFallbackSyncedText) {
          return MobileClipboardSyncOutcome.alreadySynced;
        }
        if (_exceedsMobileClipboardByteLimit(text)) {
          return MobileClipboardSyncOutcome.emptyOrDenied;
        }
        final sent = await _dispatchText(text, gen: gen);
        if (sent) {
          _lastFallbackSyncedText = text;
          return MobileClipboardSyncOutcome.sent;
        }
        return MobileClipboardSyncOutcome.notReady;
      case IosClipboardReadStatus.ok:
        final text = res.text ?? '';
        if (text.isEmpty || _exceedsMobileClipboardByteLimit(text)) {
          if (res.changeCount != null) {
            _lastSyncedIosChangeCount = res.changeCount;
            _lastDeniedIosChangeCount = null;
          }
          return MobileClipboardSyncOutcome.emptyOrDenied;
        }
        final sent = await _dispatchText(text, gen: gen);
        if (sent) {
          if (res.changeCount != null) {
            _lastSyncedIosChangeCount = res.changeCount;
            _lastDeniedIosChangeCount = null;
          }
          return MobileClipboardSyncOutcome.sent;
        }
        return MobileClipboardSyncOutcome.notReady;
    }
  }

  Future<bool> _dispatchText(String text, {required int gen}) async {
    final beforeSeq = _safeReadSentSeq();
    try {
      await sendTextToRemote(text);
    } catch (_) {
      return false;
    }
    if (_disposed || gen != _generation) {
      return false;
    }
    final afterSeq = _safeReadSentSeq();
    if (afterSeq.isNotEmpty && afterSeq != beforeSeq) {
      _lastSentAt = now();
      return true;
    }
    return false;
  }

  Future<MobileClipboardSyncOutcome> _syncAndroid({
    required MobileClipboardSyncTrigger trigger,
    required int gen,
  }) async {
    final force = trigger == MobileClipboardSyncTrigger.sessionReady &&
        !_hasSyncedAndroidInCurrentRound;
    final status = await syncAndroidClipboard(force: force);
    if (_disposed || gen != _generation) {
      return MobileClipboardSyncOutcome.notReady;
    }
    if (status == 'sent') {
      _hasSyncedAndroidInCurrentRound = true;
      _pendingAndroidSettleRemaining = null;
      _lastSentAt = now();
      return MobileClipboardSyncOutcome.sent;
    }
    if (status == 'sent_recently' || status.startsWith('sent_recently:')) {
      _hasSyncedAndroidInCurrentRound = true;
      final parsedMs = status.startsWith('sent_recently:')
          ? int.tryParse(status.substring('sent_recently:'.length))
          : null;
      final maxMs = androidPasteSettleDelay.inMilliseconds;
      final clampedMs = parsedMs == null
          ? maxMs
          : parsedMs.clamp(0, maxMs).toInt();
      _pendingAndroidSettleRemaining = Duration(milliseconds: clampedMs);
      return MobileClipboardSyncOutcome.alreadySynced;
    }
    switch (status) {
      case 'unchanged':
        _hasSyncedAndroidInCurrentRound = true;
        _pendingAndroidSettleRemaining = null;
        return MobileClipboardSyncOutcome.alreadySynced;
      case 'empty':
        _pendingAndroidSettleRemaining = null;
        return MobileClipboardSyncOutcome.emptyOrDenied;
      case 'deferred':
        return MobileClipboardSyncOutcome.deferred;
      default:
        return MobileClipboardSyncOutcome.notReady;
    }
  }

  Future<void> ensureSyncedBeforePaste() async {
    if (_disposed || (!isIOS && !isAndroid)) return;
    try {
      final outcome = await sync(trigger: MobileClipboardSyncTrigger.beforePaste);
      if (_disposed) return;
      final settle = isIOS ? iosPasteSettleDelay : androidPasteSettleDelay;
      if (outcome == MobileClipboardSyncOutcome.sent) {
        if (settle > Duration.zero) {
          await delay(settle);
        }
        return;
      }
      final pendingAndroidRemaining = _pendingAndroidSettleRemaining;
      _pendingAndroidSettleRemaining = null;
      if (isAndroid &&
          pendingAndroidRemaining != null &&
          pendingAndroidRemaining > Duration.zero) {
        await delay(pendingAndroidRemaining);
        return;
      }
      final lastSent = _lastSentAt;
      if (lastSent != null && settle > Duration.zero) {
        final elapsed = now().difference(lastSent);
        if (elapsed >= Duration.zero && elapsed < settle) {
          await delay(settle - elapsed);
        }
      }
    } catch (_) {}
  }

  void onSessionTransportReset() {
    _generation++;
    _lastSyncedIosChangeCount = null;
    _lastFallbackSyncedText = null;
    _hasSyncedAndroidInCurrentRound = false;
    _lastSentAt = null;
    _pendingAndroidSettleRemaining = null;
  }

  void onClipboardPermissionMaybeChanged() {
    if (_disposed) return;
    // Invalidate any in-flight sync so stale reads cannot commit dedupe state
    // across a permission toggle.
    _generation++;
    _lastSyncedIosChangeCount = null;
    _lastFallbackSyncedText = null;
    _hasSyncedAndroidInCurrentRound = false;
    _pendingAndroidSettleRemaining = null;
    if (!_safeIsSessionReady()) return;
    unawaited(sync(trigger: MobileClipboardSyncTrigger.sessionReady));
  }

  void dispose() {
    _disposed = true;
    _generation++;
  }
}
