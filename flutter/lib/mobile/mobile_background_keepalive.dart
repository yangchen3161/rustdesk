import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class MobileBackgroundKeepalive {
  static const _channel =
      MethodChannel('com.orbilume.lumedesk/background_keepalive');

  static Future<void> beginSession(String sessionId) =>
      _invoke('beginSession', sessionId);

  static Future<void> endSession(String sessionId) =>
      _invoke('endSession', sessionId);

  static Future<void> _invoke(String method, String sessionId) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
    try {
      await _channel.invokeMethod<void>(method, {'sessionId': sessionId});
    } on MissingPluginException {
      // Older runners may not have registered the lifecycle channel.
    } on PlatformException catch (error) {
      debugPrint('Background keepalive $method failed: ${error.code}');
    }
  }
}

final _accessError = RegExp(
  r'auth|password|passcode|login|credential|2fa|(?:two|2)[ -]?factor|verification|'
  r'permission|denied|reject|not allowed|approval|wait-remote-accept|refused by the peer',
  caseSensitive: false,
);
final _transientDisconnect = RegExp(
  r'\b(timeout|timed out|deadline has elapsed|reset by (the )?peer|'
  r'connection (was )?(reset|aborted|lost|dropped)|broken pipe|eof|'
  r'end of (file|stream)|network (is |was )?(down|unreachable|lost|drop|dropped)|'
  r'network connection (was )?lost|no route to host)\b',
  caseSensitive: false,
);

bool shouldUseSilentResumeReconnect({
  required bool isMobile,
  required bool hasFrame,
  bool isBackgrounded = false,
  required bool withinResumeWindow,
  required String? type,
  required String? title,
  required String? text,
}) {
  if (!isMobile || !hasFrame || !(isBackgrounded || withinResumeWindow)) {
    return false;
  }
  if (_accessError.hasMatch('$type $text')) return false;
  if (type == 'restarting-show' && title == 'Connecting...') return true;
  return title == 'Connection Error' &&
      _transientDisconnect.hasMatch(text ?? '');
}
