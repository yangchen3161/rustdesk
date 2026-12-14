import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/kapi_privacy_guard.dart';

typedef KapiRemoteAutoUnlockSubmitCallback
    = Future<KapiRemoteAutoUnlockEnrollResult> Function({
  required String username,
  required String password,
  required bool saveToHost,
  required bool unlockNow,
});

/// Prompts the mobile user for the remote host's OS account & password, verifies
/// them directly on the host over the E2E-encrypted owner session, optionally
/// persists passwordless auto-unlock solely in the host's local Keychain, and
/// immediately unlocks the host lock screen if currently locked.
Future<KapiRemoteAutoUnlockEnrollResult?> showKapiRemoteAutoUnlockDialog(
  BuildContext context, {
  required KapiRemoteAutoUnlockState initialState,
  required String peerPlatform,
  required bool isZh,
  required KapiRemoteAutoUnlockSubmitCallback onSubmit,
  String peerName = '',
}) {
  return showDialog<KapiRemoteAutoUnlockEnrollResult>(
    context: context,
    barrierDismissible: false,
    useRootNavigator: false,
    builder: (ctx) => KapiRemoteAutoUnlockDialog(
      initialState: initialState,
      peerPlatform: peerPlatform,
      isZh: isZh,
      peerName: peerName,
      onSubmit: onSubmit,
    ),
  );
}

class KapiRemoteAutoUnlockDialog extends StatefulWidget {
  final KapiRemoteAutoUnlockState initialState;
  final String peerPlatform;
  final bool isZh;
  final String peerName;
  final KapiRemoteAutoUnlockSubmitCallback onSubmit;

  const KapiRemoteAutoUnlockDialog({
    super.key,
    required this.initialState,
    required this.peerPlatform,
    required this.isZh,
    required this.onSubmit,
    this.peerName = '',
  });

  @override
  State<KapiRemoteAutoUnlockDialog> createState() =>
      _KapiRemoteAutoUnlockDialogState();
}

class _KapiRemoteAutoUnlockDialogState
    extends State<KapiRemoteAutoUnlockDialog> {
  late KapiRemoteAutoUnlockState _state;
  late final TextEditingController _usernameController;
  final TextEditingController _passwordController = TextEditingController();
  bool _obscure = true;
  bool _saveToHost = true;
  bool _busy = false;
  String? _error;

  bool get _isMacHost => widget.peerPlatform == kPeerPlatformMacOS;
  bool get _isUsernameLocked => _isMacHost && _state.osUsername.isNotEmpty;
  bool get _isLockedNow => _state.screenLocked;
  bool get _isSavedPasswordFailed =>
      _state.promptReason == kKapiRemoteAutoUnlockPromptSavedPasswordFailed;

  @override
  void initState() {
    super.initState();
    _state = widget.initialState;
    _usernameController = TextEditingController(text: _state.osUsername);
    _saveToHost = true;
  }

  @override
  void dispose() {
    _passwordController.clear();
    _passwordController.dispose();
    _usernameController.dispose();
    super.dispose();
  }

  Future<void> _handleSubmit() async {
    if (_busy) return;
    final isZh = widget.isZh;
    final username = _usernameController.text.trim();
    final password = _passwordController.text;
    if (username.isEmpty) {
      setState(() {
        _error = isZh ? '请输入系统账号名' : 'Enter the system username';
      });
      return;
    }
    if (password.isEmpty) {
      setState(() {
        _error = isZh ? '请输入系统登录密码' : 'Enter the system login password';
      });
      return;
    }
    final effectiveSave = _isLockedNow ? _saveToHost : true;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await widget.onSubmit(
        username: username,
        password: password,
        saveToHost: effectiveSave,
        unlockNow: _isLockedNow,
      );
      if (!mounted) return;
      if (result.ok) {
        _passwordController.clear();
        Navigator.of(context).pop(result);
        return;
      }
      // If host verified & saved Keychain AND screen finished unlocking right after
      // the poll budget, treat both goals as achieved and close cleanly.
      if (result.hasLiveState && result.savedToHost && !result.screenLocked) {
        _passwordController.clear();
        Navigator.of(context).pop(KapiRemoteAutoUnlockEnrollResult(
          requestId: result.requestId,
          ok: true,
          errorCode: '',
          savedToHost: true,
          unlocked: true,
          screenLocked: false,
          autoUnlockConfigured: result.autoUnlockConfigured,
          hasLiveState: true,
        ));
        return;
      }
      setState(() {
        _busy = false;
        if (result.hasLiveState) {
          _state = _state.copyWith(
            screenLocked: result.screenLocked,
            autoUnlockConfigured: result.autoUnlockConfigured,
            promptReason: result.savedToHost ? '' : _state.promptReason,
          );
          if (result.savedToHost && result.screenLocked) {
            // Keychain & host toggle are already persisted; default retry to one-shot unlock.
            _saveToHost = false;
          } else if (!result.screenLocked) {
            _saveToHost = true;
          }
        }
        _error = formatKapiRemoteAutoUnlockError(
          result.errorCode,
          isZh: isZh,
          savedToHost: result.savedToHost,
        );
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = formatKapiRemoteAutoUnlockError(
          kErrRemoteUnlockClientTimeout,
          isZh: isZh,
        );
      });
    }
  }

  String _titleText(bool isZh) {
    if (_isLockedNow) {
      if (_isSavedPasswordFailed) {
        return isZh ? '更新锁屏免密并解锁' : 'Update Auto-Unlock & Unlock';
      }
      return isZh ? '解锁远程电脑' : 'Unlock Remote Computer';
    }
    if (_state.autoUnlockConfigured) {
      return isZh ? '更新远程锁屏免密' : 'Update Remote Auto-Unlock';
    }
    return isZh ? '远程配置锁屏免密' : 'Set Up Remote Auto-Unlock';
  }

  String _subtitleText(bool isZh) {
    if (_isLockedNow && _isSavedPasswordFailed) {
      return isZh
          ? '此前保存的锁屏密码可能已变更，请重新输入以解锁并同步更新免密'
          : 'Saved lock-screen password may have changed; re-enter to unlock & update';
    }
    if (_isLockedNow) {
      return isZh
          ? '输入被控电脑的系统账号密码，勾选保存后下次将自动免密解锁'
          : 'Enter the host OS credentials; save to auto-unlock next time';
    }
    return isZh
        ? '验证后将同步开启被控端防窥与锁屏免密，下次锁屏连接自动进入桌面'
        : 'After verification, Privacy Guard & lock-screen auto-unlock will be enabled on the host';
  }

  String _primaryButtonLabel(bool isZh) {
    final effectiveSave = _isLockedNow ? _saveToHost : true;
    if (_busy) {
      if (_isLockedNow && effectiveSave) {
        return isZh ? '解锁并同步中…' : 'Unlocking & Saving…';
      }
      if (_isLockedNow) {
        return isZh ? '正在解锁…' : 'Unlocking…';
      }
      return isZh ? '校验并同步中…' : 'Verifying & Saving…';
    }
    if (_isLockedNow && effectiveSave) {
      return isZh ? '解锁并保存免密' : 'Unlock & Save';
    }
    if (_isLockedNow) {
      return isZh ? '仅本次解锁' : 'Unlock Once';
    }
    return isZh ? '验证并保存免密' : 'Verify & Save';
  }

  @override
  Widget build(BuildContext context) {
    final isZh = widget.isZh;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final surface = isDark ? const Color(0xFF1D1F27) : Colors.white;
    final fieldFill =
        isDark ? const Color(0xFF262934) : const Color(0xFFF5F7FB);
    final borderColor =
        isDark ? const Color(0xFF343846) : const Color(0xFFDDE3EE);
    final accent = isDark ? const Color(0xFF3B82F6) : const Color(0xFF0071FF);
    final mutedText =
        isDark ? const Color(0xFF9CA3AF) : const Color(0xFF6B7280);
    final effectiveSave = _isLockedNow ? _saveToHost : true;
    final isLandscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final autofocusUsername =
        !_isUsernameLocked && _usernameController.text.trim().isEmpty;

    return PopScope(
      canPop: !_busy,
      child: Dialog(
        key: const Key('kapi_remote_auto_unlock_dialog'),
        backgroundColor: surface,
        insetPadding: EdgeInsets.symmetric(
          horizontal: isLandscape ? 16 : 20,
          vertical: isLandscape ? 8 : 16,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              20,
              isLandscape ? 14 : 20,
              20,
              isLandscape ? 12 : 16,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: accent.withOpacity(isDark ? 0.18 : 0.12),
                        borderRadius: BorderRadius.circular(11),
                      ),
                      child: Icon(
                        _isLockedNow
                            ? Icons.lock_open_rounded
                            : Icons.verified_user_outlined,
                        color: accent,
                        size: 20,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _titleText(isZh),
                            style: TextStyle(
                              fontSize: 16.5,
                              fontWeight: FontWeight.w700,
                              color: isDark
                                  ? Colors.white
                                  : const Color(0xFF111827),
                            ),
                          ),
                          if (widget.peerName.trim().isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              widget.peerName.trim(),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: mutedText,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                  decoration: BoxDecoration(
                    color: _isSavedPasswordFailed
                        ? const Color(0xFFF59E0B)
                            .withOpacity(isDark ? 0.16 : 0.12)
                        : fieldFill,
                    borderRadius: BorderRadius.circular(10),
                    border: _isSavedPasswordFailed
                        ? Border.all(
                            color: const Color(0xFFF59E0B).withOpacity(0.45),
                          )
                        : null,
                  ),
                  child: Text(
                    _subtitleText(isZh),
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.4,
                      color: _isSavedPasswordFailed
                          ? (isDark
                              ? const Color(0xFFFCD34D)
                              : const Color(0xFF92400E))
                          : mutedText,
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  key: const Key('kapi_remote_unlock_username_input'),
                  controller: _usernameController,
                  autofocus: autofocusUsername,
                  readOnly: _isUsernameLocked,
                  enabled: !_busy,
                  autocorrect: false,
                  enableSuggestions: false,
                  textInputAction: TextInputAction.next,
                  onChanged: (_) {
                    if (_error != null) setState(() => _error = null);
                  },
                  decoration: InputDecoration(
                    isDense: true,
                    filled: true,
                    fillColor: fieldFill,
                    labelText: isZh ? '系统账号' : 'System Username',
                    prefixIcon: const Icon(Icons.person_outline_rounded, size: 18),
                    suffixIcon: _isUsernameLocked
                        ? Padding(
                            padding: const EdgeInsets.only(right: 10),
                            child: Center(
                              widthFactor: 1.0,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 7, vertical: 3),
                                decoration: BoxDecoration(
                                  color: accent.withOpacity(0.14),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  isZh ? '当前账号' : 'Active',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: accent,
                                  ),
                                ),
                              ),
                            ),
                          )
                        : null,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(11),
                      borderSide: BorderSide(color: borderColor),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(11),
                      borderSide: BorderSide(color: borderColor),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('kapi_remote_unlock_password_input'),
                  controller: _passwordController,
                  autofocus: !autofocusUsername,
                  enabled: !_busy,
                  obscureText: _obscure,
                  autocorrect: false,
                  enableSuggestions: false,
                  enableIMEPersonalizedLearning: false,
                  textInputAction: TextInputAction.done,
                  onChanged: (_) {
                    if (_error != null) setState(() => _error = null);
                  },
                  onSubmitted: (_) => _handleSubmit(),
                  decoration: InputDecoration(
                    isDense: true,
                    filled: true,
                    fillColor: fieldFill,
                    labelText: isZh ? '系统登录密码' : 'System Password',
                    hintText: isZh
                        ? '输入该电脑开机/锁屏密码'
                        : 'Enter host login password',
                    prefixIcon: const Icon(Icons.lock_outline_rounded, size: 18),
                    suffixIcon: IconButton(
                      key: const Key('kapi_remote_unlock_password_visibility'),
                      onPressed: _busy
                          ? null
                          : () => setState(() => _obscure = !_obscure),
                      icon: Icon(
                        _obscure ? Icons.visibility_off : Icons.visibility,
                        size: 18,
                      ),
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(11),
                      borderSide: BorderSide(color: borderColor),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(11),
                      borderSide: BorderSide(color: borderColor),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                InkWell(
                  key: const Key('kapi_remote_unlock_save_checkbox'),
                  borderRadius: BorderRadius.circular(10),
                  onTap: (_busy || !_isLockedNow)
                      ? null
                      : () => setState(() => _saveToHost = !_saveToHost),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 24,
                          height: 24,
                          child: Checkbox(
                            value: effectiveSave,
                            onChanged: (_busy || !_isLockedNow)
                                ? null
                                : (v) {
                                    if (v != null) {
                                      setState(() => _saveToHost = v);
                                    }
                                  },
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                isZh ? '保存免密解锁' : 'Save Passwordless Unlock',
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: isDark
                                      ? Colors.white
                                      : const Color(0xFF111827),
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                isZh
                                    ? '仅同步写入被控电脑本机钥匙串，手机与云端不留存'
                                    : 'Stored only in host local Keychain; never saved on phone or cloud',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  height: 1.35,
                                  color: mutedText,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 8),
                  Container(
                    key: const Key('kapi_remote_unlock_error'),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEF4444)
                          .withOpacity(isDark ? 0.18 : 0.10),
                      borderRadius: BorderRadius.circular(9),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(
                          Icons.error_outline_rounded,
                          size: 16,
                          color: Color(0xFFEF4444),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _error!,
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.35,
                              color: isDark
                                  ? const Color(0xFFFCA5A5)
                                  : const Color(0xFFB91C1C),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        key: const Key('kapi_remote_unlock_cancel_btn'),
                        onPressed: _busy
                            ? null
                            : () {
                                _passwordController.clear();
                                Navigator.of(context).pop(null);
                              },
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(11),
                          ),
                        ),
                        child: Text(
                          _isLockedNow
                              ? (isZh ? '暂不解锁' : 'Not Now')
                              : (isZh ? '取消' : 'Cancel'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: FilledButton(
                        key: const Key('kapi_remote_unlock_submit_btn'),
                        onPressed: _busy ? null : _handleSubmit,
                        style: FilledButton.styleFrom(
                          backgroundColor: accent,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(11),
                          ),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_busy) ...[
                              const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              ),
                              const SizedBox(width: 8),
                            ],
                            Flexible(
                              child: Text(
                                _primaryButtonLabel(isZh),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w600),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Decision returned by [KapiMobileLockTapAdvisor.onTap] when the mobile user
/// taps the remote canvas while the host is known to be on its lock screen.
@immutable
class KapiMobileLockTapDecision {
  final bool shouldRestoreBanner;
  final String? toastMessage;
  final bool shouldRefreshLockState;

  const KapiMobileLockTapDecision({
    required this.shouldRestoreBanner,
    required this.toastMessage,
    required this.shouldRefreshLockState,
  });

  static const noop = KapiMobileLockTapDecision(
    shouldRestoreBanner: false,
    toastMessage: null,
    shouldRefreshLockState: false,
  );
}

/// Rate-limits toast hints and lock-state refresh probes when the user taps a
/// locked remote macOS desktop from mobile (where taps alone neither wake
/// macOS authentication nor open Android's soft keyboard).
class KapiMobileLockTapAdvisor {
  final Duration toastCooldown;
  final Duration queryCooldown;
  DateTime? _lastToastAt;
  DateTime? _lastQueryAt;

  KapiMobileLockTapAdvisor({
    this.toastCooldown = const Duration(seconds: 3),
    this.queryCooldown = const Duration(milliseconds: 1500),
  });

  void reset() {
    _lastToastAt = null;
    _lastQueryAt = null;
  }

  KapiMobileLockTapDecision onTap({
    required KapiRemoteAutoUnlockState? state,
    required bool isZh,
    required bool bannerDismissed,
    required DateTime now,
  }) {
    if (state == null || !state.supported || !state.screenLocked) {
      return KapiMobileLockTapDecision.noop;
    }

    final shouldQuery = _lastQueryAt == null ||
        now.difference(_lastQueryAt!) >= queryCooldown;
    if (shouldQuery) {
      _lastQueryAt = now;
    }

    String? toast;
    final canToast = _lastToastAt == null ||
        now.difference(_lastToastAt!) >= toastCooldown;
    if (canToast) {
      _lastToastAt = now;
      if (state.isPrelogin) {
        toast = isZh
            ? '被控端重启后待登录，请点击上方「打开键盘」输入系统密码'
            : 'Host is at the login screen. Tap "Keyboard" above to enter the password.';
      } else {
        toast = isZh
            ? '被控端已锁屏，请点击上方「解锁电脑」或「键盘」输入密码'
            : 'Remote screen is locked. Tap "Unlock" or "Keyboard" above.';
      }
    }

    return KapiMobileLockTapDecision(
      shouldRestoreBanner: bannerDismissed,
      toastMessage: toast,
      shouldRefreshLockState: shouldQuery,
    );
  }
}

/// Non-blocking top floating pill shown on mobile while the remote macOS host
/// is locked, giving one-tap access to remote auto-unlock and the soft keyboard
/// even after dismissing the initial unlock modal or locking mid-session.
class KapiMobileLockScreenBanner extends StatelessWidget {
  final KapiRemoteAutoUnlockState state;
  final bool isZh;
  final VoidCallback? onUnlock;
  final VoidCallback onOpenKeyboard;
  final VoidCallback onDismiss;

  const KapiMobileLockScreenBanner({
    super.key,
    required this.state,
    required this.isZh,
    required this.onOpenKeyboard,
    required this.onDismiss,
    this.onUnlock,
  });

  @override
  Widget build(BuildContext context) {
    final isPrelogin = state.isPrelogin;
    final showUnlockAction = !isPrelogin && onUnlock != null;
    final titleText = isPrelogin
        ? (isZh ? '重启后待登录' : 'Pre-login screen')
        : (isZh ? '被控端已锁屏' : 'Screen locked');
    final keyboardLabel = isPrelogin
        ? (isZh ? '打开键盘' : 'Keyboard')
        : (isZh ? '键盘' : 'Keyboard');
    final unlockLabel = isZh ? '解锁电脑' : 'Unlock';

    return Positioned(
      top: 8,
      left: 12,
      right: 12,
      child: SafeArea(
        bottom: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Material(
              key: const Key('kapi_mobile_lock_screen_banner'),
              color: const Color(0xE6181E2C),
              elevation: 4,
              shadowColor: Colors.black.withOpacity(0.45),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(22),
                side: BorderSide(
                  color: Colors.white.withOpacity(0.16),
                  width: 0.9,
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.lock_outline_rounded,
                      size: 16,
                      color: Color(0xFFFBBF24),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        titleText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (showUnlockAction) ...[
                      _LockBannerPillButton(
                        key: const Key('kapi_mobile_lock_banner_unlock_btn'),
                        label: unlockLabel,
                        primary: true,
                        onTap: onUnlock!,
                      ),
                      const SizedBox(width: 6),
                    ],
                    _LockBannerPillButton(
                      key: const Key('kapi_mobile_lock_banner_keyboard_btn'),
                      label: keyboardLabel,
                      primary: !showUnlockAction,
                      onTap: onOpenKeyboard,
                    ),
                    const SizedBox(width: 2),
                    InkWell(
                      key: const Key('kapi_mobile_lock_banner_dismiss_btn'),
                      borderRadius: BorderRadius.circular(14),
                      onTap: onDismiss,
                      child: const Padding(
                        padding: EdgeInsets.all(5),
                        child: Icon(
                          Icons.close_rounded,
                          size: 15,
                          color: Colors.white70,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LockBannerPillButton extends StatelessWidget {
  final String label;
  final bool primary;
  final VoidCallback onTap;

  const _LockBannerPillButton({
    super.key,
    required this.label,
    required this.primary,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: primary
          ? const Color(0xFF2563EB)
          : Colors.white.withOpacity(0.14),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Text(
            label,
            maxLines: 1,
            softWrap: false,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}
