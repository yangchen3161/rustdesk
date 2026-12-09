import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' hide Dialog;
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/user_model.dart';
import 'package:url_launcher/url_launcher.dart';

const String kKapiMacDefaultIdServerHost = 'uu.kapi.work';
const String kKapiMacDefaultApiServer = 'https://kapidesk-api.kapi.work';
const String kOptionKapiMacApiServerInit = 'kapi-mac-api-server-init';

/// Extracts a normalized lowercase hostname from an ID or API server endpoint
/// string (ignoring scheme, path, port, and trailing root dot).
String normalizeKapiServerHost(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final withScheme =
      trimmed.contains('://') ? trimmed : 'https://$trimmed';
  final uri = Uri.tryParse(withScheme);
  final host = (uri != null && uri.host.isNotEmpty)
      ? uri.host
      : trimmed.split('/').first.split(':').first;
  return host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
}

bool isKapiDefaultIdServer(String raw) =>
    normalizeKapiServerHost(raw) == kKapiMacDefaultIdServerHost;

bool isKapiDefaultApiServer(String raw) =>
    normalizeKapiServerHost(raw) ==
    normalizeKapiServerHost(kKapiMacDefaultApiServer);

/// Decides whether macOS should automatically populate `api-server` with
/// `https://kapidesk-api.kapi.work`.
///
/// Rules:
/// - Never overrides an existing non-empty `api-server`.
/// - Only applies when `custom-rendezvous-server` points to `uu.kapi.work`, so
///   third-party / self-hosted servers and public RustDesk configs stay untouched.
/// - On passive startup ([forceForExplicitLogin] == false), runs at most once
///   so an explicit user clear in Settings is respected.
/// - When the user explicitly initiates Company SSO login on `uu.kapi.work`
///   with an empty `api-server`, restores `https://kapidesk-api.kapi.work` so
///   SSO works out of the box.
String? computeKapiMacApiServerDefault({
  required String currentIdServer,
  required String currentApiServer,
  required String initFlag,
  bool forceForExplicitLogin = false,
}) {
  if (currentApiServer.trim().isNotEmpty) {
    return null;
  }
  if (!isKapiDefaultIdServer(currentIdServer)) {
    return null;
  }
  if (!forceForExplicitLogin && initFlag.trim().isNotEmpty) {
    return null;
  }
  return kKapiMacDefaultApiServer;
}

/// Ensures `api-server` is populated on macOS when targeting `uu.kapi.work`.
/// Returns `true` if `api-server` was updated.
Future<bool> ensureKapiMacApiServerDefault({
  bool forceForExplicitLogin = false,
}) async {
  try {
    final currentId =
        bind.mainGetOptionSync(key: 'custom-rendezvous-server');
    final currentApi = bind.mainGetOptionSync(key: 'api-server');
    final initFlag =
        bind.mainGetLocalOption(key: kOptionKapiMacApiServerInit);
    final nextApi = computeKapiMacApiServerDefault(
      currentIdServer: currentId,
      currentApiServer: currentApi,
      initFlag: initFlag,
      forceForExplicitLogin: forceForExplicitLogin,
    );
    if (nextApi == null) {
      return false;
    }
    await bind.mainSetOption(key: 'api-server', value: nextApi);
    if (initFlag.trim().isEmpty) {
      await bind.mainSetLocalOption(
        key: kOptionKapiMacApiServerInit,
        value: 'Y',
      );
    }
    return true;
  } catch (e) {
    debugPrint('ensureKapiMacApiServerDefault skipped: $e');
    return false;
  }
}

@immutable
class KapiOidcProvider {
  final String op;
  final String displayName;
  final String? icon;

  const KapiOidcProvider({
    required this.op,
    required this.displayName,
    this.icon,
  });
}

/// Parses `UserModel.queryOidcLoginOptions()` entries (either JSON maps from
/// `common-oidc/[...]` or plain provider name strings).
List<KapiOidcProvider> parseKapiOidcProviders(List<dynamic> rawOptions) {
  final providers = <KapiOidcProvider>[];
  final seen = <String>{};
  for (final item in rawOptions) {
    String op = '';
    String displayName = '';
    String? icon;
    if (item is Map) {
      op = (item['name'] ?? '').toString().trim();
      displayName = (item['display_name'] ?? '').toString().trim();
      final rawIcon = item['icon'];
      if (rawIcon is String && rawIcon.trim().isNotEmpty) {
        icon = rawIcon;
      }
    } else if (item is String) {
      op = item.trim();
    }
    if (op.isEmpty || !seen.add(op)) continue;
    if (displayName.isEmpty) {
      displayName = _defaultProviderDisplayName(op);
    }
    providers.add(KapiOidcProvider(
      op: op,
      displayName: displayName,
      icon: icon,
    ));
  }
  return providers;
}

String _defaultProviderDisplayName(String op) {
  final lower = op.toLowerCase();
  if (lower == 'kapi-sso' || lower == 'sso' || lower == 'oidc') {
    return '公司 SSO';
  }
  switch (lower) {
    case 'github':
      return 'GitHub';
    case 'gitlab':
      return 'GitLab';
    case 'azure':
      return 'Microsoft';
    default:
      if (op.isEmpty) return 'SSO';
      return op[0].toUpperCase() + op.substring(1);
  }
}

String formatKapiSsoButtonLabel(
  KapiOidcProvider provider, {
  required bool isZh,
}) {
  final name = provider.displayName.trim();
  if (isZh) {
    if (name.contains('登录')) return name;
    final endsAscii = name.isNotEmpty && name.codeUnitAt(name.length - 1) < 128;
    return endsAscii ? '使用$name 登录' : '使用$name登录';
  }
  if (name.toLowerCase().startsWith('continue with')) {
    return name;
  }
  return 'Continue with $name';
}

/// Pure presentation widget for the KapiDesk Pure Company SSO login dialog.
/// Matches the approved `compare.html` modal 1:1 with zero username/password
/// fields when Company SSO is active.
class KapiSsoLoginDialogContent extends StatelessWidget {
  final String brandName;
  final bool isLoadingOptions;
  final List<KapiOidcProvider> providers;
  final String? activeOp;
  final String? authUrl;
  final String? errorMessage;
  final bool allowLegacyPasswordFallback;
  final ValueChanged<KapiOidcProvider> onSelectProvider;
  final VoidCallback onCancelAuth;
  final VoidCallback onRetryLoad;
  final ValueChanged<String>? onOpenAuthUrl;
  final ValueChanged<String>? onCopyAuthUrl;
  final VoidCallback? onOpenLegacyLogin;
  final VoidCallback onClose;

  const KapiSsoLoginDialogContent({
    Key? key,
    this.brandName = kKapiMacDefaultBrandName,
    required this.isLoadingOptions,
    required this.providers,
    this.activeOp,
    this.authUrl,
    this.errorMessage,
    this.allowLegacyPasswordFallback = false,
    required this.onSelectProvider,
    required this.onCancelAuth,
    required this.onRetryLoad,
    this.onOpenAuthUrl,
    this.onCopyAuthUrl,
    this.onOpenLegacyLogin,
    required this.onClose,
  }) : super(key: key);

  bool get _isZhUi => kapiTranslate('Login') == '登录' ||
      kapiTranslate('Configure') == '配置';

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    final isZh = _isZhUi;
    final badgeLetter = brandName.trim().isNotEmpty
        ? brandName.trim().characters.first.toUpperCase()
        : 'K';
    final isWaiting = activeOp != null && activeOp!.isNotEmpty;

    return Container(
      key: const Key('kapi_sso_dialog'),
      width: 360,
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.borderStrong),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.24),
            blurRadius: 36,
            offset: const Offset(0, 16),
          ),
        ],
      ),
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                isZh ? '登录' : kapiTranslate('Login'),
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
              const Spacer(),
              InkWell(
                key: const Key('kapi_sso_close_btn'),
                borderRadius: BorderRadius.circular(7),
                onTap: onClose,
                child: SizedBox(
                  width: 26,
                  height: 26,
                  child: Icon(
                    Icons.close_rounded,
                    size: 16,
                    color: p.textMuted,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(13),
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [Color(0xFF3B82F6), Color(0xFF1D4ED8)],
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFF2563EB).withOpacity(0.28),
                      blurRadius: 16,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                alignment: Alignment.center,
                child: Text(
                  badgeLetter,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 22,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Text(
                brandName,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          if (isLoadingOptions)
            SizedBox(
              height: 42,
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: p.accent,
                  ),
                ),
              ),
            )
          else if (providers.isNotEmpty) ...[
            for (var i = 0; i < providers.length; i++) ...[
              if (i > 0) const SizedBox(height: 8),
              _buildProviderButton(
                p: p,
                provider: providers[i],
                isPrimary: i == 0,
                isZh: isZh,
                isWaitingAny: isWaiting,
                isWaitingThis: activeOp == providers[i].op,
              ),
            ],
            if (isWaiting) ...[
              const SizedBox(height: 10),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 4,
                children: [
                  if (authUrl != null &&
                      authUrl!.isNotEmpty &&
                      onOpenAuthUrl != null)
                    TextButton(
                      key: const Key('kapi_sso_open_browser_btn'),
                      onPressed: () => onOpenAuthUrl!(authUrl!),
                      style: TextButton.styleFrom(
                        foregroundColor: p.accentText,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                        minimumSize: const Size(0, 26),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(
                        isZh ? '重新打开浏览器' : 'Open browser',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  if (authUrl != null &&
                      authUrl!.isNotEmpty &&
                      onCopyAuthUrl != null)
                    TextButton(
                      key: const Key('kapi_sso_copy_url_btn'),
                      onPressed: () => onCopyAuthUrl!(authUrl!),
                      style: TextButton.styleFrom(
                        foregroundColor: p.textSecondary,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                        minimumSize: const Size(0, 26),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(
                        isZh ? '复制链接' : 'Copy link',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  TextButton(
                    key: const Key('kapi_sso_cancel_auth_btn'),
                    onPressed: onCancelAuth,
                    style: TextButton.styleFrom(
                      foregroundColor: p.danger,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      minimumSize: const Size(0, 26),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: Text(
                      isZh ? '取消授权' : kapiTranslate('Cancel'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
            ],
          ] else if (allowLegacyPasswordFallback &&
              onOpenLegacyLogin != null) ...[
            SizedBox(
              height: 42,
              child: ElevatedButton(
                key: const Key('kapi_sso_legacy_fallback_btn'),
                onPressed: onOpenLegacyLogin,
                style: ElevatedButton.styleFrom(
                  backgroundColor: p.accent,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                child: Text(
                  isZh ? '使用服务器账号登录' : kapiTranslate('Login'),
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ] else ...[
            SizedBox(
              height: 40,
              child: OutlinedButton.icon(
                key: const Key('kapi_sso_retry_btn'),
                onPressed: onRetryLoad,
                style: OutlinedButton.styleFrom(
                  foregroundColor: p.accentText,
                  side: BorderSide(color: p.accent.withOpacity(0.4)),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: Text(
                  isZh ? '重试加载 SSO' : kapiTranslate('Retry'),
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
          if (errorMessage != null && errorMessage!.trim().isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              key: const Key('kapi_sso_error_box'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: p.dangerSoft,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: p.dangerBorder),
              ),
              child: Text(
                errorMessage!,
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: p.danger),
              ),
            ),
          ],
          const SizedBox(height: 12),
          Center(
            child: TextButton(
              key: const Key('kapi_sso_skip_btn'),
              onPressed: onClose,
              style: TextButton.styleFrom(
                foregroundColor: p.textMuted,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                minimumSize: const Size(0, 26),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                isZh ? '暂不登录' : 'Skip for now',
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProviderButton({
    required KapiDesktopPalette p,
    required KapiOidcProvider provider,
    required bool isPrimary,
    required bool isZh,
    required bool isWaitingAny,
    required bool isWaitingThis,
  }) {
    final label = isWaitingThis
        ? (isZh ? '正在等待浏览器 SSO 授权…' : 'Waiting for browser SSO…')
        : formatKapiSsoButtonLabel(provider, isZh: isZh);
    final key = isPrimary
        ? const Key('kapi_sso_primary_btn')
        : Key('kapi_sso_provider_${provider.op}');

    final child = Row(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (isWaitingThis)
          SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: isPrimary ? Colors.white : p.accentText,
            ),
          )
        else
          Icon(
            Icons.verified_user_outlined,
            size: 16,
            color: isPrimary ? Colors.white : p.accentText,
          ),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );

    if (isPrimary) {
      return SizedBox(
        height: 42,
        child: ElevatedButton(
          key: key,
          onPressed: isWaitingAny ? null : () => onSelectProvider(provider),
          style: ElevatedButton.styleFrom(
            backgroundColor: p.accent,
            disabledBackgroundColor: p.accent.withOpacity(0.65),
            foregroundColor: Colors.white,
            disabledForegroundColor: Colors.white,
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          child: child,
        ),
      );
    }

    return SizedBox(
      height: 40,
      child: OutlinedButton(
        key: key,
        onPressed: isWaitingAny ? null : () => onSelectProvider(provider),
        style: OutlinedButton.styleFrom(
          foregroundColor: p.textPrimary,
          side: BorderSide(color: p.borderStrong),
          backgroundColor: p.subtle,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
        child: child,
      ),
    );
  }
}

/// Opens the pure Company SSO login dialog for KapiDesk on macOS.
/// Returns `true` when login succeeded and models were synced.
Future<bool?> showKapiSsoLoginDialog(
  BuildContext context, {
  String? brandName,
}) async {
  await ensureKapiMacApiServerDefault(forceForExplicitLogin: true);
  final resolvedBrand =
      brandName ?? resolveKapiMacBrandName(bind.mainGetAppNameSync());
  if (!context.mounted) return null;

  bool openLegacyAfterClose = false;
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: true,
    barrierColor: Colors.black.withOpacity(0.36),
    builder: (dialogCtx) => Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.all(24),
      child: _KapiSsoLoginDialogHost(
        brandName: resolvedBrand,
        onRequestLegacyLogin: () {
          openLegacyAfterClose = true;
          Navigator.of(dialogCtx).pop(false);
        },
        onDone: (success) => Navigator.of(dialogCtx).pop(success),
      ),
    ),
  );

  if (openLegacyAfterClose) {
    return await loginDialog();
  }
  if (result == true) {
    await UserModel.updateOtherModels();
    final isZh = kapiTranslate('Login') == '登录';
    showToast(isZh ? '公司 SSO 登录成功' : translate('Successful'));
  }
  return result;
}

class _KapiSsoLoginDialogHost extends StatefulWidget {
  final String brandName;
  final VoidCallback onRequestLegacyLogin;
  final ValueChanged<bool> onDone;

  const _KapiSsoLoginDialogHost({
    required this.brandName,
    required this.onRequestLegacyLogin,
    required this.onDone,
  });

  @override
  State<_KapiSsoLoginDialogHost> createState() =>
      _KapiSsoLoginDialogHostState();
}

class _KapiSsoLoginDialogHostState extends State<_KapiSsoLoginDialogHost> {
  bool _isLoadingOptions = true;
  List<KapiOidcProvider> _providers = const [];
  bool _allowLegacyFallback = false;
  String? _activeOp;
  String? _authUrl;
  String? _openedUrl;
  String? _errorMessage;
  Timer? _pollTimer;
  bool _pollInFlight = false;
  int _attemptId = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadProviders());
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    if (_activeOp != null) {
      unawaited(_cancelBackendQuietly());
    }
    super.dispose();
  }

  Future<void> _cancelBackendQuietly() async {
    try {
      await bind.mainAccountAuthCancel();
    } catch (e) {
      debugPrint('KapiSSO cancel auth failed: $e');
    }
  }

  Future<void> _loadProviders() async {
    setState(() {
      _isLoadingOptions = true;
      _errorMessage = null;
    });
    try {
      await ensureKapiMacApiServerDefault(forceForExplicitLogin: true);
      final apiServer = await bind.mainGetApiServer();
      final raw = await UserModel.queryOidcLoginOptions();
      if (!mounted) return;
      final parsed = parseKapiOidcProviders(raw);
      final isKapiApi = isKapiDefaultApiServer(apiServer);
      setState(() {
        _isLoadingOptions = false;
        _providers = parsed;
        _allowLegacyFallback = parsed.isEmpty && !isKapiApi;
        if (parsed.isEmpty && isKapiApi) {
          _errorMessage = '未获取到公司 SSO 登录项，请稍后重试';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoadingOptions = false;
        _providers = const [];
        _allowLegacyFallback = false;
        _errorMessage = e.toString();
      });
    }
  }

  Future<void> _startAuth(KapiOidcProvider provider) async {
    final attempt = ++_attemptId;
    _pollTimer?.cancel();
    setState(() {
      _activeOp = provider.op;
      _authUrl = null;
      _openedUrl = null;
      _errorMessage = null;
    });
    try {
      await bind.mainAccountAuthCancel();
      if (!mounted || attempt != _attemptId) return;
      await bind.mainAccountAuth(op: provider.op, rememberMe: true);
      if (!mounted || attempt != _attemptId) return;
      _beginPolling(attempt);
    } catch (e) {
      if (!mounted || attempt != _attemptId) return;
      setState(() {
        _activeOp = null;
        _errorMessage = e.toString();
      });
    }
  }

  void _beginPolling(int attempt) {
    _pollTimer?.cancel();
    unawaited(_pollOnce(attempt));
    _pollTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_pollOnce(attempt));
    });
  }

  Future<void> _pollOnce(int attempt) async {
    if (_pollInFlight || !mounted || attempt != _attemptId) return;
    _pollInFlight = true;
    try {
      final rawResult = await bind.mainAccountAuthResult();
      if (!mounted || attempt != _attemptId || rawResult.isEmpty) return;
      final decoded = jsonDecode(rawResult);
      if (decoded is! Map<String, dynamic>) return;

      final authBody = decoded['auth_body'];
      if (authBody is Map<String, dynamic>) {
        _pollTimer?.cancel();
        _attemptId++;
        await _completeLogin(authBody);
        return;
      }

      final failedMsg = (decoded['failed_msg'] ?? '').toString().trim();
      final url = (decoded['url'] ?? '').toString().trim();
      final urlLaunched = decoded['url_launched'] == true;

      if (failedMsg.isNotEmpty) {
        _pollTimer?.cancel();
        setState(() {
          _activeOp = null;
          _authUrl = null;
          _errorMessage = translate(failedMsg);
        });
        return;
      }

      if (url.isNotEmpty && url != _authUrl) {
        setState(() => _authUrl = url);
      }
      if (url.isNotEmpty && !urlLaunched && _openedUrl != url) {
        _openedUrl = url;
        unawaited(_openBrowser(url));
      }
    } catch (e) {
      if (!mounted || attempt != _attemptId) return;
      _pollTimer?.cancel();
      setState(() {
        _activeOp = null;
        _errorMessage = e.toString();
      });
      unawaited(_cancelBackendQuietly());
    } finally {
      _pollInFlight = false;
    }
  }

  Future<void> _completeLogin(Map<String, dynamic> authBody) async {
    try {
      final resp = gFFI.userModel.getLoginResponseFromAuthBody(authBody);
      if (resp.type == HttpType.kAuthResTypeToken &&
          resp.access_token != null &&
          resp.access_token!.isNotEmpty) {
        if (bind.mainGetLocalOption(key: 'access_token').isEmpty) {
          await bind.mainSetLocalOption(
            key: 'access_token',
            value: resp.access_token!,
          );
        }
        if (mounted) {
          setState(() => _activeOp = null);
          widget.onDone(true);
        }
        return;
      }
      if (mounted) {
        setState(() {
          _activeOp = null;
          _errorMessage = 'SSO 登录返回状态异常';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _activeOp = null;
          _errorMessage = e.toString();
        });
      }
    }
  }

  Future<void> _openBrowser(String url) async {
    try {
      await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      );
    } catch (e) {
      debugPrint('KapiSSO open browser failed: $e');
    }
  }

  Future<void> _copyAuthUrl(String url) async {
    try {
      await Clipboard.setData(ClipboardData(text: url));
      showToast(translate('Copied'));
    } catch (_) {
      showToast(translate('Failed'));
    }
  }

  Future<void> _cancelActiveAuth() async {
    _attemptId++;
    _pollTimer?.cancel();
    setState(() {
      _activeOp = null;
      _authUrl = null;
      _openedUrl = null;
    });
    await _cancelBackendQuietly();
  }

  @override
  Widget build(BuildContext context) {
    return KapiSsoLoginDialogContent(
      brandName: widget.brandName,
      isLoadingOptions: _isLoadingOptions,
      providers: _providers,
      activeOp: _activeOp,
      authUrl: _authUrl,
      errorMessage: _errorMessage,
      allowLegacyPasswordFallback: _allowLegacyFallback,
      onSelectProvider: _startAuth,
      onCancelAuth: _cancelActiveAuth,
      onRetryLoad: _loadProviders,
      onOpenAuthUrl: _openBrowser,
      onCopyAuthUrl: _copyAuthUrl,
      onOpenLegacyLogin: widget.onRequestLegacyLogin,
      onClose: () {
        if (_activeOp != null) {
          unawaited(_cancelActiveAuth());
        }
        widget.onDone(false);
      },
    );
  }
}
