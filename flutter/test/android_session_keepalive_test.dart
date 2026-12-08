import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/mobile/android_session_keepalive.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  const channel =
      MethodChannel('com.orbilume.lumedesk/android_session_keepalive');
  final calls = <MethodCall>[];

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'beginSession' ? true : null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('overlapping remote pages release only their own keepalive token',
      () async {
    final first = AndroidSessionKeepalive.nextToken();
    final second = AndroidSessionKeepalive.nextToken();
    expect(first, isNot(second));
    await AndroidSessionKeepalive.beginSession(first, sessionId: 'shared');
    await AndroidSessionKeepalive.beginSession(second, sessionId: 'shared');
    await AndroidSessionKeepalive.endSession(first, second);
    await AndroidSessionKeepalive.endSession(first);
    expect(calls.map((call) => [call.method, call.arguments]), [
      [
        'beginSession',
        {'sessionId': first}
      ],
      [
        'beginSession',
        {'sessionId': second}
      ],
      [
        'endSession',
        {'sessionId': first, 'successorToken': second}
      ],
    ]);
    await AndroidSessionKeepalive.endSession(second);
    expect(calls.last.arguments, {'sessionId': second});
  });

  test('terminal peer close releases every matching page before disposal',
      () async {
    final first = AndroidSessionKeepalive.nextToken();
    final second = AndroidSessionKeepalive.nextToken();
    final other = AndroidSessionKeepalive.nextToken();
    await AndroidSessionKeepalive.beginSession(first, sessionId: 'closed');
    await AndroidSessionKeepalive.beginSession(other, sessionId: 'open');
    await AndroidSessionKeepalive.beginSession(second, sessionId: 'closed');
    calls.clear();
    await AndroidSessionKeepalive.endSessionsForSessionId('closed');
    await AndroidSessionKeepalive.endSession(first);
    await AndroidSessionKeepalive.endSession(second);
    expect(calls.map((call) => [call.method, call.arguments]), [
      [
        'endSession',
        {'sessionId': first}
      ],
      [
        'endSession',
        {'sessionId': second}
      ],
    ]);
    await AndroidSessionKeepalive.endSession(other);
    expect(calls.last.arguments, {'sessionId': other});
  });

  test('only terminal connection errors release keepalive from msgBox', () {
    bool ends(String type, String title, String text, {bool retry = false}) =>
        AndroidSessionKeepalive.shouldEndOnMsgBox(
            type: type, title: title, text: text, hasReconnect: retry);
    expect(ends('error', 'Connection Error', 'Closed manually by the peer'),
        isTrue);
    expect(
        ends('error', 'Login Error', 'Your ip is blocked by the peer'), isTrue);
    expect(
        ends('error', 'Login Error',
            'Login screen using Wayland is not supported'),
        isFalse);
    expect(
        ends('error', 'Connecting...', 'Privacy mode is turned on.'), isTrue);
    expect(ends('error', 'Error', 'Connection failed'), isTrue);
    expect(ends('error', 'Error', 'No displays'), isFalse);
    expect(ends('error', 'Error', 'No cameras'), isFalse);
    expect(ends('nocancel-error', 'Error', 'No Displays'), isFalse);
    expect(ends('error', 'Connection Error', 'Timeout', retry: true), isFalse);
  });

  test('retry hints and cancelable audit dialogs keep the session alive', () {
    expect(
        AndroidSessionKeepalive.shouldEndOnAuditDialog(
            type: 'error', title: 'Connection Error'),
        isTrue);
    expect(
        AndroidSessionKeepalive.shouldEndOnAuditDialog(
            type: 'error', title: 'Error'),
        isFalse);
    for (final type in [null, '', 'relay-hint', 'relay-hint2']) {
      expect(
          AndroidSessionKeepalive.shouldEndOnAuditDialog(
              type: type, title: 'Connection Error'),
          isFalse);
    }
  });

  test('a denied start retries on resume and a confirmed start stays active',
      () async {
    var allow = false;
    final token = AndroidSessionKeepalive.nextToken();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'beginSession' ? allow : null;
    });
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await AndroidSessionKeepalive.beginSession(token, sessionId: 'peer');
    allow = true;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await Future<void>.delayed(Duration.zero);
    await AndroidSessionKeepalive.beginSession(token, sessionId: 'peer');
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await AndroidSessionKeepalive.endSession(token);
    expect(calls.map((c) => c.method),
        ['beginSession', 'beginSession', 'endSession']);
  });

  test('closing denied tokens by page or session cancels their resume retry',
      () async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return false;
    });
    final first = AndroidSessionKeepalive.nextToken();
    final second = AndroidSessionKeepalive.nextToken();
    await AndroidSessionKeepalive.beginSession(first, sessionId: 'one');
    await AndroidSessionKeepalive.beginSession(second, sessionId: 'two');
    await AndroidSessionKeepalive.endSession(first);
    await AndroidSessionKeepalive.endSessionsForSessionId('two');
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await Future<void>.delayed(Duration.zero);
    expect(calls.map((c) => c.method), ['beginSession', 'beginSession']);
  });

  test(
      'a close during start releases a late success and never retries a late denial',
      () async {
    for (final accepted in [true, false]) {
      calls.clear();
      final reply = Completer<bool>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'beginSession' ? await reply.future : null;
      });
      final token = AndroidSessionKeepalive.nextToken();
      final pending =
          AndroidSessionKeepalive.beginSession(token, sessionId: 'closing');
      if (accepted) {
        await AndroidSessionKeepalive.endSessionsForSessionId('closing');
      } else {
        await AndroidSessionKeepalive.endSession(token);
      }
      reply.complete(accepted);
      await pending;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await AndroidSessionKeepalive.endSession(token);
      expect(calls.map((c) => c.method),
          ['beginSession', 'endSession', if (accepted) 'endSession']);
    }
  });

  test('a pause and resume during the first foreground start retries once',
      () async {
    final reply = Completer<bool>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (calls.length == 1) return await reply.future;
      return call.method == 'beginSession' ? true : null;
    });
    final token = AndroidSessionKeepalive.nextToken();
    expect(binding.lifecycleState, AppLifecycleState.resumed);
    final pending = AndroidSessionKeepalive.beginSession(token);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    reply.complete(false);
    await pending;
    await AndroidSessionKeepalive.endSession(token);
    expect(calls.map((c) => c.method),
        ['beginSession', 'beginSession', 'endSession']);
  });

  test('another resume while a retry is in flight is honored after denial',
      () async {
    final retrySent = Completer<void>();
    final retryReply = Completer<bool>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (calls.length == 1) return false;
      if (calls.length == 2) {
        retrySent.complete();
        return await retryReply.future;
      }
      return call.method == 'beginSession' ? true : null;
    });
    final token = AndroidSessionKeepalive.nextToken();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await AndroidSessionKeepalive.beginSession(token);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await retrySent.future;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    retryReply.complete(false);
    await Future<void>.delayed(Duration.zero);
    await AndroidSessionKeepalive.endSession(token);
    expect(calls.map((c) => c.method),
        ['beginSession', 'beginSession', 'beginSession', 'endSession']);
  });

  test('a cancelled start reply cannot release a newer start for the token',
      () async {
    final reply = Completer<bool>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (calls.length == 1) return await reply.future;
      return call.method == 'beginSession' ? true : null;
    });
    final token = AndroidSessionKeepalive.nextToken();
    final old = AndroidSessionKeepalive.beginSession(token);
    await AndroidSessionKeepalive.endSession(token);
    await AndroidSessionKeepalive.beginSession(token);
    reply.complete(true);
    await old;
    expect(calls.map((c) => c.method),
        ['beginSession', 'endSession', 'beginSession']);
    await AndroidSessionKeepalive.endSession(token);
    expect(calls.last.method, 'endSession');
  });

  test('consumed watchdog expiry clears only the expired page', () async {
    final expired = AndroidSessionKeepalive.nextToken();
    final live = AndroidSessionKeepalive.nextToken();
    await AndroidSessionKeepalive.beginSession(expired);
    await AndroidSessionKeepalive.beginSession(live);
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'consumeExpiredSessions' ? [expired] : null;
    });
    expect(await AndroidSessionKeepalive.consumeExpiredSessions(), {expired});
    await AndroidSessionKeepalive.endSession(expired);
    await AndroidSessionKeepalive.endSession(live);
    expect(
        calls.map((c) => c.method), ['consumeExpiredSessions', 'endSession']);
    expect(calls.last.arguments, {'sessionId': live});
  });

  test('native expiry cancels denied retries and ignores an in-flight denial',
      () async {
    final denied = AndroidSessionKeepalive.nextToken();
    final starting = AndroidSessionKeepalive.nextToken();
    final reply = Completer<bool>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'consumeExpiredSessions') return [denied, starting];
      return call.arguments['sessionId'] == starting ? reply.future : false;
    });
    await AndroidSessionKeepalive.beginSession(denied);
    final pending = AndroidSessionKeepalive.beginSession(starting);
    expect(await AndroidSessionKeepalive.consumeExpiredSessions(),
        {denied, starting});
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    reply.complete(false);
    await pending;
    expect(calls.map((c) => c.method),
        ['beginSession', 'beginSession', 'consumeExpiredSessions']);
  });

  test('iOS skips the Android channel', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(await AndroidSessionKeepalive.consumeExpiredSessions(), isEmpty);
    await AndroidSessionKeepalive.beginSession('first');
    await AndroidSessionKeepalive.endSession('first');
    expect(calls, isEmpty);
  });

  test('missing channel and native cleanup errors allow disposal', () async {
    final token = AndroidSessionKeepalive.nextToken();
    messenger.setMockMethodCallHandler(channel, null);
    await AndroidSessionKeepalive.beginSession(token);
    await AndroidSessionKeepalive.endSession(token);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'beginSession') return true;
      throw PlatformException(code: 'denied');
    });
    await AndroidSessionKeepalive.beginSession(token);
    await AndroidSessionKeepalive.endSession(token);
    await AndroidSessionKeepalive.endSession(token);
    expect(calls.map((c) => c.method), ['beginSession', 'endSession']);
  });

  test('setAppBackgrounded forwards background state and timeout on Android',
      () async {
    await AndroidSessionKeepalive.setAppBackgrounded(true);
    await AndroidSessionKeepalive.setAppBackgrounded(
      true,
      timeout: const Duration(seconds: 10),
    );
    await AndroidSessionKeepalive.setAppBackgrounded(false);
    expect(calls.map((c) => [c.method, c.arguments]), [
      [
        'setAppBackgrounded',
        {'backgrounded': true, 'timeoutMs': 30000}
      ],
      [
        'setAppBackgrounded',
        {'backgrounded': true, 'timeoutMs': 10000}
      ],
      [
        'setAppBackgrounded',
        {'backgrounded': false, 'timeoutMs': 30000}
      ],
    ]);
  });

  test('setAppBackgrounded skips non-Android and swallows channel errors',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await AndroidSessionKeepalive.setAppBackgrounded(true);
    expect(calls, isEmpty);

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(channel, null);
    await AndroidSessionKeepalive.setAppBackgrounded(true);

    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      throw PlatformException(code: 'unavailable');
    });
    await AndroidSessionKeepalive.setAppBackgrounded(true);
    await AndroidSessionKeepalive.setAppBackgrounded(false);
    expect(calls.map((c) => c.method), [
      'setAppBackgrounded',
      'setAppBackgrounded',
    ]);
  });
}
