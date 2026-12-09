import 'package:flutter_hbb/mobile/mobile_peer_close_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('isPeerManualDisconnectReason', () {
    test('matches canonical host and web console manual close reasons', () {
      expect(
          isPeerManualDisconnectReason('Closed manually by the peer'), isTrue);
      expect(isPeerManualDisconnectReason('  closed manually by the peer  '),
          isTrue);
      expect(isPeerManualDisconnectReason('Closed manually by web console'),
          isTrue);
      expect(isPeerManualDisconnectReason('Connection reset by peer'), isFalse);
      expect(isPeerManualDisconnectReason('Remote desktop is offline'), isFalse);
      expect(isPeerManualDisconnectReason(null), isFalse);
      expect(isPeerManualDisconnectReason(''), isFalse);
    });
  });

  group('isPostAuthEarlyReturnNotice', () {
    test('matches post-auth No displays, No cameras, and login-screen notices',
        () {
      expect(
        isPostAuthEarlyReturnNotice(
          type: 'error',
          title: 'Error',
          text: 'No displays',
        ),
        isTrue,
      );
      expect(
        isPostAuthEarlyReturnNotice(
          type: 'error',
          title: 'Error',
          text: 'No cameras',
        ),
        isTrue,
      );
      expect(
        isPostAuthEarlyReturnNotice(
          type: 'error',
          title: 'Error',
          text:
              'No active console user logged on, please connect and logon first.',
        ),
        isTrue,
      );
      expect(
        isPostAuthEarlyReturnNotice(
          type: 'error',
          title: 'Connection Error',
          text: 'No displays',
        ),
        isFalse,
      );
      expect(
        isPostAuthEarlyReturnNotice(
          type: 'error',
          title: 'Error',
          text: 'Closed manually by the peer',
        ),
        isFalse,
      );
    });
  });

  group('isPreAuthChallengeMsgBoxType', () {
    test('matches authentication and host-approval prompt types only', () {
      for (final type in const [
        're-input-password',
        'input-2fa',
        'input-password',
        'terminal-admin-login',
        'terminal-admin-login-request-approval',
        'terminal-admin-login-password',
        'wait-remote-accept-nook',
      ]) {
        expect(isPreAuthChallengeMsgBoxType(type), isTrue);
      }
      expect(isPreAuthChallengeMsgBoxType('error'), isFalse);
      expect(isPreAuthChallengeMsgBoxType('custom'), isFalse);
      expect(isPreAuthChallengeMsgBoxType(null), isFalse);
    });
  });

  group('shouldAutoCloseOnPeerManualDisconnect', () {
    test('returns true for established mobile host manual disconnect', () {
      expect(
        shouldAutoCloseOnPeerManualDisconnect(
          isMobilePlatform: true,
          isEstablishedSession: true,
          type: 'error',
          title: 'Connection Error',
          text: 'Closed manually by the peer',
          link: '',
          hasRetry: false,
          allowAuditNote: false,
        ),
        isTrue,
      );
    });

    test('returns false before login / host approval even with identical text',
        () {
      expect(
        shouldAutoCloseOnPeerManualDisconnect(
          isMobilePlatform: true,
          isEstablishedSession: false,
          type: 'error',
          title: 'Connection Error',
          text: 'Closed manually by the peer',
          link: '',
          hasRetry: false,
          allowAuditNote: false,
        ),
        isFalse,
      );
    });

    test('matches web console close reason case-insensitively when established',
        () {
      expect(
        shouldAutoCloseOnPeerManualDisconnect(
          isMobilePlatform: true,
          isEstablishedSession: true,
          type: 'error',
          title: 'Connection Error',
          text: '  CLOSED MANUALLY BY WEB CONSOLE ',
          link: null,
          hasRetry: false,
          allowAuditNote: false,
        ),
        isTrue,
      );
    });

    test('returns false on desktop platform', () {
      expect(
        shouldAutoCloseOnPeerManualDisconnect(
          isMobilePlatform: false,
          isEstablishedSession: true,
          type: 'error',
          title: 'Connection Error',
          text: 'Closed manually by the peer',
          link: '',
          hasRetry: false,
          allowAuditNote: false,
        ),
        isFalse,
      );
    });

    test('returns false for transient or non-manual errors including No displays',
        () {
      for (final reason in const [
        'Connection reset by peer',
        'Remote desktop is offline',
        'Login error',
        'No displays',
        'No cameras',
        '',
      ]) {
        expect(
          shouldAutoCloseOnPeerManualDisconnect(
            isMobilePlatform: true,
            isEstablishedSession: true,
            type: 'error',
            title: reason.startsWith('No ') ? 'Error' : 'Connection Error',
            text: reason,
            link: '',
            hasRetry: false,
            allowAuditNote: false,
          ),
          isFalse,
          reason: 'Unexpected auto-close for "$reason"',
        );
      }
    });

    test('returns false when retry, audit note, or external link is present',
        () {
      expect(
        shouldAutoCloseOnPeerManualDisconnect(
          isMobilePlatform: true,
          isEstablishedSession: true,
          type: 'error',
          title: 'Connection Error',
          text: 'Closed manually by the peer',
          link: '',
          hasRetry: true,
          allowAuditNote: false,
        ),
        isFalse,
      );
      expect(
        shouldAutoCloseOnPeerManualDisconnect(
          isMobilePlatform: true,
          isEstablishedSession: true,
          type: 'error',
          title: 'Connection Error',
          text: 'Closed manually by the peer',
          link: '',
          hasRetry: false,
          allowAuditNote: true,
        ),
        isFalse,
      );
      expect(
        shouldAutoCloseOnPeerManualDisconnect(
          isMobilePlatform: true,
          isEstablishedSession: true,
          type: 'error',
          title: 'Connection Error',
          text: 'Closed manually by the peer',
          link: 'https://example.com',
          hasRetry: false,
          allowAuditNote: false,
        ),
        isFalse,
      );
      expect(
        shouldAutoCloseOnPeerManualDisconnect(
          isMobilePlatform: true,
          isEstablishedSession: true,
          type: 'warning',
          title: 'Connection Error',
          text: 'Closed manually by the peer',
          link: '',
          hasRetry: false,
          allowAuditNote: false,
        ),
        isFalse,
      );
    });
  });

  group('MobilePeerCloseGuard & dispatchMobilePeerManualClose', () {
    test('runs ordered teardown once and marks session no longer live immediately',
        () {
      final guard = MobilePeerCloseGuard();
      final gen = guard.beginSession();
      guard.markEstablished(gen);
      expect(guard.isEstablished(gen), isTrue);
      expect(guard.isSessionLive(gen), isTrue);

      final events = <String>[];

      final first = dispatchMobilePeerManualClose(
        guard: guard,
        generation: gen,
        isSessionAlreadyClosed: false,
        reasonText: 'Closed manually by the peer',
        cancelTimersAndResetState: () => events.add('cancelTimers'),
        releaseRelativeMouse: () => events.add('releaseRelativeMouse'),
        dismissDialogs: () => events.add('dismissDialogs'),
        closeConnectionPage: () => events.add('closeConnection'),
        notifyUser: (reason) => events.add('toast:$reason'),
      );

      final duplicate = dispatchMobilePeerManualClose(
        guard: guard,
        generation: gen,
        isSessionAlreadyClosed: false,
        reasonText: 'Closed manually by the peer',
        cancelTimersAndResetState: () => events.add('cancelTimers2'),
        releaseRelativeMouse: () => events.add('releaseRelativeMouse2'),
        dismissDialogs: () => events.add('dismissDialogs2'),
        closeConnectionPage: () => events.add('closeConnection2'),
        notifyUser: (reason) => events.add('toast2:$reason'),
      );

      expect(first, isTrue);
      expect(duplicate, isFalse);
      expect(guard.dispatched, isTrue);
      // Async continuations (e.g. Android document picker) see session dead
      // immediately even before route disposal sets `gFFI.closed = true`.
      expect(guard.isSessionLive(gen), isFalse);
      expect(
        events,
        equals([
          'cancelTimers',
          'releaseRelativeMouse',
          'dismissDialogs',
          'closeConnection',
          'toast:Closed manually by the peer',
        ]),
      );
    });

    test('established -> reconnect -> approval declined keeps blocking dialog',
        () {
      final guard = MobilePeerCloseGuard();
      final gen = guard.beginSession();
      guard.markEstablished(gen);
      expect(guard.isEstablished(gen), isTrue);

      // Reconnect re-enters authentication on the same FFI listener.
      guard.clearEstablished(gen);
      expect(guard.isEstablished(gen), isFalse);
      expect(guard.isCurrentGeneration(gen), isTrue);

      // Host presses Cancel on the new approval request -> keep error dialog.
      expect(
        shouldAutoCloseOnPeerManualDisconnect(
          isMobilePlatform: true,
          isEstablishedSession: guard.isEstablished(gen),
          type: 'error',
          title: 'Connection Error',
          text: 'Closed manually by the peer',
          link: '',
          hasRetry: false,
          allowAuditNote: false,
        ),
        isFalse,
      );

      // If reconnect succeeds and new peer_info arrives, later manual close works.
      guard.markEstablished(gen);
      expect(
        shouldAutoCloseOnPeerManualDisconnect(
          isMobilePlatform: true,
          isEstablishedSession: guard.isEstablished(gen),
          type: 'error',
          title: 'Connection Error',
          text: 'Closed manually by the peer',
          link: '',
          hasRetry: false,
          allowAuditNote: false,
        ),
        isTrue,
      );
    });

    test('authenticated No displays session preserves notice then auto-closes on disconnect',
        () {
      final guard = MobilePeerCloseGuard();
      final gen = guard.beginSession();
      expect(guard.isEstablished(gen), isFalse);

      // Host authenticates with 0 displays: emits Error / No displays before peer_info.
      expect(
        isPostAuthEarlyReturnNotice(
          type: 'error',
          title: 'Error',
          text: 'No displays',
        ),
        isTrue,
      );
      guard.markEstablished(gen);

      // Initial No displays dialog itself must stay intact.
      expect(
        shouldAutoCloseOnPeerManualDisconnect(
          isMobilePlatform: true,
          isEstablishedSession: guard.isEstablished(gen),
          type: 'error',
          title: 'Error',
          text: 'No displays',
          link: '',
          hasRetry: false,
          allowAuditNote: false,
        ),
        isFalse,
      );

      // Operator later clicks Disconnect -> auto-close back to home.
      expect(
        shouldAutoCloseOnPeerManualDisconnect(
          isMobilePlatform: true,
          isEstablishedSession: guard.isEstablished(gen),
          type: 'error',
          title: 'Connection Error',
          text: 'Closed manually by the peer',
          link: '',
          hasRetry: false,
          allowAuditNote: false,
        ),
        isTrue,
      );
    });

    test('delayed close and raw stream close from Session A cannot affect Session B',
        () {
      final guard = MobilePeerCloseGuard();
      final genA = guard.beginSession();
      guard.markEstablished(genA);

      // User leaves A and immediately opens Session B (even during A's 180ms lock delay).
      final genB = guard.beginSession();
      expect(guard.isCurrentGeneration(genA), isFalse);
      expect(guard.isEstablished(genA), isFalse);
      expect(guard.isSessionLive(genA), isFalse);
      expect(guard.isCurrentGeneration(genB), isTrue);
      expect(guard.isEstablished(genB), isFalse);
      expect(guard.isSessionLive(genB), isTrue);

      // Raw `"close"` event delivered to Session A's old stream is dropped before
      // mutating Session B's `FFI.closed` flag.
      expect(
        shouldDropStaleMobileStreamEvent(guard: guard, generation: genA),
        isTrue,
      );
      expect(
        shouldDropStaleMobileStreamEvent(guard: guard, generation: genB),
        isFalse,
      );
      expect(
        shouldDropStaleMobileStreamEvent(guard: guard, generation: null),
        isFalse,
      );

      // Stale clearEstablished/markEstablished from Session A cannot touch Session B.
      guard.markEstablished(genA);
      expect(guard.isEstablished(genB), isFalse);

      // Delayed msgbox close from Session A is rejected and never pops Session B.
      var popped = false;
      final staleExecuted = dispatchMobilePeerManualClose(
        guard: guard,
        generation: genA,
        isSessionAlreadyClosed: false,
        reasonText: 'Closed manually by the peer',
        cancelTimersAndResetState: () => fail('must not run for stale session'),
        releaseRelativeMouse: () => fail('must not run for stale session'),
        dismissDialogs: () => fail('must not run for stale session'),
        closeConnectionPage: () => popped = true,
        notifyUser: (_) => fail('must not notify for stale session'),
      );
      expect(staleExecuted, isFalse);
      expect(popped, isFalse);

      // Once Session B completes authentication, Session B's own close executes.
      guard.markEstablished(genB);
      guard.clearEstablished(genA);
      expect(guard.isEstablished(genB), isTrue);
      final currentExecuted = dispatchMobilePeerManualClose(
        guard: guard,
        generation: genB,
        isSessionAlreadyClosed: false,
        reasonText: 'Closed manually by the peer',
        cancelTimersAndResetState: () {},
        releaseRelativeMouse: () {},
        dismissDialogs: () {},
        closeConnectionPage: () => popped = true,
        notifyUser: (_) {},
      );
      expect(currentExecuted, isTrue);
      expect(popped, isTrue);
    });

    test('re-entrant session switch before closeConnectionPage skips pop', () {
      final guard = MobilePeerCloseGuard();
      final genA = guard.beginSession();
      guard.markEstablished(genA);
      var popped = false;

      dispatchMobilePeerManualClose(
        guard: guard,
        generation: genA,
        isSessionAlreadyClosed: false,
        reasonText: 'Closed manually by the peer',
        cancelTimersAndResetState: () {},
        releaseRelativeMouse: () {},
        dismissDialogs: () {
          // Simulate a replacement session beginning before navigation runs.
          guard.beginSession();
        },
        closeConnectionPage: () => popped = true,
        notifyUser: (_) {},
      );

      expect(popped, isFalse);
    });

    test('no-ops if the mobile session is already closed', () {
      final guard = MobilePeerCloseGuard();
      final gen = guard.beginSession();
      guard.markEstablished(gen);
      var called = false;

      final executed = dispatchMobilePeerManualClose(
        guard: guard,
        generation: gen,
        isSessionAlreadyClosed: true,
        reasonText: 'Closed manually by the peer',
        cancelTimersAndResetState: () => called = true,
        releaseRelativeMouse: () => called = true,
        dismissDialogs: () => called = true,
        closeConnectionPage: () => called = true,
        notifyUser: (_) => called = true,
      );

      expect(executed, isFalse);
      expect(called, isFalse);
      expect(guard.dispatched, isFalse);
    });
  });

  group('MobilePeerCloseScope', () {
    test('intercepts synchronous msgBox once and restores outer scope', () {
      final calls = <String>[];

      final outerResult = MobilePeerCloseScope.runWithMsgBoxIntercept(
        ({
          required String type,
          required String title,
          required String text,
          required String link,
          required bool hasRetry,
          required bool hasCustomSubmit,
        }) {
          calls.add('outer:$text');
          return true;
        },
        () {
          // Simulate platform keepalive teardown running before intercept.
          calls.add('platformKeepaliveEnd');
          final intercepted = MobilePeerCloseScope.tryInterceptMsgBox(
            type: 'error',
            title: 'Connection Error',
            text: 'Closed manually by the peer',
            link: '',
            hasRetry: false,
            hasCustomSubmit: false,
          );
          // Re-entrant nested msgBox inside teardown must not re-fire intercept.
          final nested = MobilePeerCloseScope.tryInterceptMsgBox(
            type: 'error',
            title: 'Connection Error',
            text: 'Closed manually by the peer',
            link: '',
            hasRetry: false,
            hasCustomSubmit: false,
          );
          return (intercepted, nested);
        },
      );

      expect(outerResult.$1, isTrue);
      expect(outerResult.$2, isFalse);
      expect(
        calls,
        equals([
          'platformKeepaliveEnd',
          'outer:Closed manually by the peer',
        ]),
      );
      // Outside the scope, tryInterceptMsgBox is a no-op.
      expect(
        MobilePeerCloseScope.tryInterceptMsgBox(
          type: 'error',
          title: 'Connection Error',
          text: 'Closed manually by the peer',
          link: '',
          hasRetry: false,
          hasCustomSubmit: false,
        ),
        isFalse,
      );
    });

    test('restores previous scope even when action throws', () {
      expect(
        () => MobilePeerCloseScope.runWithMsgBoxIntercept(
          ({
            required String type,
            required String title,
            required String text,
            required String link,
            required bool hasRetry,
            required bool hasCustomSubmit,
          }) =>
              true,
          () => throw StateError('boom'),
        ),
        throwsStateError,
      );
      expect(
        MobilePeerCloseScope.tryInterceptMsgBox(
          type: 'error',
          title: 'Connection Error',
          text: 'Closed manually by the peer',
          link: '',
          hasRetry: false,
          hasCustomSubmit: false,
        ),
        isFalse,
      );
    });
  });
}
