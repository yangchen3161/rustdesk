import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/kapi_privacy_guard.dart';

/// Prompts the user for their local macOS login password, verifies it in-process
/// via OpenDirectory, and stores it exclusively in local macOS Login Keychain.
Future<bool> showKapiAutoUnlockPasswordDialog(
  BuildContext context, {
  required bool isZh,
  KapiPrivacyGuardBindings? bindings,
}) async {
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => KapiAutoUnlockPasswordDialog(
      isZh: isZh,
      bindings: bindings,
    ),
  );
  return result == true;
}

class KapiAutoUnlockPasswordDialog extends StatefulWidget {
  final bool isZh;
  final KapiPrivacyGuardBindings? bindings;

  const KapiAutoUnlockPasswordDialog({
    super.key,
    required this.isZh,
    this.bindings,
  });

  @override
  State<KapiAutoUnlockPasswordDialog> createState() =>
      _KapiAutoUnlockPasswordDialogState();
}

class _KapiAutoUnlockPasswordDialogState
    extends State<KapiAutoUnlockPasswordDialog> {
  final TextEditingController _controller = TextEditingController();
  bool _obscure = true;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final password = _controller.text;
    if (password.isEmpty) {
      setState(() {
        _error = widget.isZh ? '请输入 Mac 登录密码' : 'Enter macOS login password';
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await saveKapiAutoUnlockPassword(password, bindings: widget.bindings);
      _controller.clear();
      if (mounted) {
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = formatKapiAutoUnlockError(e, isZh: widget.isZh);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isZh = widget.isZh;
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        key: const Key('kapi_auto_unlock_password_dialog'),
        title: Text(
          isZh ? '配置本机锁屏解锁密码' : 'Configure Auto-Unlock Password',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        content: SizedBox(
          width: 360,
          child: TextField(
            key: const Key('kapi_auto_unlock_password_input'),
            controller: _controller,
            autofocus: true,
            enabled: !_busy,
            obscureText: _obscure,
            textInputAction: TextInputAction.done,
            onChanged: (_) {
              if (_error != null) {
                setState(() => _error = null);
              }
            },
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              isDense: true,
              labelText: isZh ? 'Mac 登录密码' : 'macOS Login Password',
              hintText: isZh ? '输入当前 Mac 登录密码' : 'Enter macOS login password',
              errorText: _error,
              prefixIcon: const Icon(Icons.lock_outline_rounded, size: 18),
              suffixIcon: IconButton(
                onPressed: _busy
                    ? null
                    : () => setState(() => _obscure = !_obscure),
                icon: Icon(
                  _obscure ? Icons.visibility_off : Icons.visibility,
                  size: 18,
                ),
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.of(context).pop(false),
            child: Text(isZh ? '取消' : 'Cancel'),
          ),
          FilledButton(
            key: const Key('kapi_auto_unlock_password_save_btn'),
            onPressed: _busy ? null : _submit,
            child: Text(
              _busy
                  ? (isZh ? '校验中…' : 'Verifying…')
                  : (isZh ? '验证并存入钥匙串' : 'Verify & Save'),
            ),
          ),
        ],
      ),
    );
  }
}
