import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/main.dart';
import 'package:flutter_hbb/common.dart';

enum SystemWindowTheme { light, dark }

/// The platform channel for RustDesk.
class RdPlatformChannel {
  RdPlatformChannel._();

  static final RdPlatformChannel _windowUtil = RdPlatformChannel._();

  static RdPlatformChannel get instance => _windowUtil;

  final MethodChannel _hostMethodChannel =
      MethodChannel("org.rustdesk.rustdesk/host");

  /// Bump the position of the mouse cursor, if applicable
  Future<bool> bumpMouse({required int dx, required int dy}) async {
    // No debug output; this call is too chatty.

    bool? result = await _hostMethodChannel
      .invokeMethod("bumpMouse", {"dx": dx, "dy": dy});

    return result ?? false;
  }

  /// Change the theme of the system window
  Future<void> changeSystemWindowTheme(SystemWindowTheme theme) {
    assert(isMacOS);
    if (kDebugMode) {
      print(
          "[Window ${kWindowId ?? 'Main'}] change system window theme to ${theme.name}");
    }
    return _hostMethodChannel
        .invokeMethod("setWindowTheme", {"themeName": theme.name});
  }

  /// Terminate .app manually.
  Future<void> terminate() {
    assert(isMacOS);
    return _hostMethodChannel.invokeMethod("terminate");
  }

  /// Bring the macOS main window to the foreground (including out of minimized
  /// or Stage Manager background state).
  Future<void> activateMainWindow() async {
    if (!isMacOS) return;
    try {
      await _hostMethodChannel.invokeMethod("activateMainWindow");
    } catch (_) {
      // Ignore in unit tests or headless environments without native plugins.
    }
  }

  /// Exclude the current top-level window from remote screen capture on
  /// Windows (Win10 2004+ via `SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)`).
  Future<bool> setExcludeFromCapture(bool enabled) async {
    if (!isWindows) return false;
    try {
      final result = await _hostMethodChannel.invokeMethod<bool>(
        "setExcludeFromCapture",
        {"enabled": enabled},
      );
      return result ?? false;
    } catch (_) {
      // Ignore in unit tests or environments without the native plugin.
      return false;
    }
  }
}
