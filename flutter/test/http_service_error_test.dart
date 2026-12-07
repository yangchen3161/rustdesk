import 'dart:async';
import 'dart:convert';

import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/utils/http_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('parseRustHttpResponse', () {
    final loginOptionsUrl =
        Uri.parse('http://uu.kapi.work:21114/api/login-options');

    test('parses valid Rust HTTP JSON envelope even if body mentions error text',
        () {
      final raw = jsonEncode({
        'status_code': 200,
        'headers': {'content-type': 'application/json'},
        'body': '["oidc/sso","Connection refused"]',
      });
      final resp = parseRustHttpResponse(raw, url: loginOptionsUrl);
      expect(resp.statusCode, 200);
      expect(resp.headers['content-type'], 'application/json');
      expect(resp.body, '["oidc/sso","Connection refused"]');
    });

    test('classifies Rust reqwest ConnectionRefused as HttpTransportException',
        () {
      const rustError =
          'reqwest::Error { kind: Request, url: Url { scheme: "http", '
          'host: Some(Domain("uu.kapi.work")), port: Some(21114), '
          'path: "/api/login-options" }, source: hyper::Error(Connect, '
          'ConnectError("tcp connect error", Os { code: 61, '
          'kind: ConnectionRefused, message: "Connection refused" })) }';

      expect(
        () => parseRustHttpResponse(rustError, url: loginOptionsUrl),
        throwsA(
          isA<HttpTransportException>()
              .having((e) => e.reason, 'reason', 'Connection refused')
              .having((e) => e.detail, 'detail', rustError)
              .having(
                (e) => e.toString(),
                'toString',
                'Failed to connect to http://uu.kapi.work:21114 (Connection refused)',
              )
              .having(
                (e) => e.toString(),
                'no parse wording',
                isNot(contains('Failed to parse response')),
              ),
        ),
      );
    });

    test('classifies timeout, DNS, and TLS Rust transport errors cleanly', () {
      const cases = <String, String>{
        'reqwest::Error { kind: Request, source: TimedOut }':
            'Connection timed out',
        'error sending request for url (https://api.example.test): dns error: failed to lookup address information':
            'DNS lookup failed',
        'reqwest::Error { kind: Request, source: rustls invalid certificate }':
            'TLS handshake failed',
      };

      for (final entry in cases.entries) {
        expect(
          () => parseRustHttpResponse(
            entry.key,
            url: Uri.parse('https://api.example.test/api/login-options'),
          ),
          throwsA(
            isA<HttpTransportException>()
                .having((e) => e.reason, 'reason', entry.value),
          ),
          reason: entry.key,
        );
      }
    });

    test('keeps parse error for genuinely malformed response payloads', () {
      for (final bad in ['<html>502 Bad Gateway</html>', '{"status_code":"x"}']) {
        expect(
          () => parseRustHttpResponse(bad, url: loginOptionsUrl),
          throwsA(
            isA<Exception>()
                .having((e) => e, 'not transport', isNot(isA<HttpTransportException>()))
                .having((e) => e.toString(), 'message',
                    contains('Failed to parse response')),
          ),
          reason: bad,
        );
      }
    });
  });

  group('formatLoginOptionsError', () {
    test('formats HttpTransportException concisely with settings hint', () {
      final err = HttpTransportException(
        url: Uri.parse('http://uu.kapi.work:21114/api/login-options'),
        detail: 'reqwest::Error { kind: Request, ... ConnectionRefused }',
        reason: 'Connection refused',
      );
      final msg = formatLoginOptionsError(
        err,
        apiServerLabel: 'API 服务器',
        idRelayServerLabel: 'ID/中继服务器',
      );
      expect(
        msg,
        'Failed to connect to http://uu.kapi.work:21114 (Connection refused). '
        'Check ID/中继服务器 -> API 服务器.',
      );
      expect(msg, isNot(contains('reqwest::Error')));
      expect(msg, isNot(contains('Failed to parse response')));
    });

    test('formats ClientException, TimeoutException, and RequestException cleanly',
        () {
      final clientErr = ClientException(
        'Connection refused',
        Uri.parse('http://uu.kapi.work:21114/api/login-options'),
      );
      expect(
        formatLoginOptionsError(clientErr),
        'Failed to connect to http://uu.kapi.work:21114 (Connection refused). '
        'Check ID/Relay Server -> API Server.',
      );

      expect(
        formatLoginOptionsError(TimeoutException('timed out')),
        'Connection timed out. Check ID/Relay Server -> API Server.',
      );

      expect(
        formatLoginOptionsError(RequestException(502, 'Bad Gateway')),
        'HTTP 502: Bad Gateway',
      );
    });
  });
}
