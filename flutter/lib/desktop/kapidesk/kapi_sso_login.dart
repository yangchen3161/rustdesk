import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' hide Dialog;
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/kapi_brand_logo.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/models/kapi_account_trust.dart';
import 'package:flutter_hbb/models/kapi_assist_service.dart';
import 'package:flutter_hbb/models/kapi_client_bootstrap.dart';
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
/// - Never touches a third-party `custom-rendezvous-server` (non-empty host
///   other than `uu.kapi.work`).
/// - On passive startup ([forceForExplicitLogin] == false), only applies when
///   `custom-rendezvous-server` already points to `uu.kapi.work` and at most
///   once so public/anonymous users and explicit clears in Settings stay intact.
/// - When the user explicitly initiates Company SSO login
///   ([forceForExplicitLogin] == true), also bootstraps a fresh install where
///   both `custom-rendezvous-server` and `api-server` are blank so users can
///   drag `KapiDesk.app` from DMG and sign in directly without any `.command`
///   setup script.
String? computeKapiMacApiServerDefault({
  required String currentIdServer,
  required String currentApiServer,
  required String initFlag,
  bool forceForExplicitLogin = false,
}) {
  final trimmedApi = currentApiServer.trim();
  if (trimmedApi.isNotEmpty && !isKapiPublicRustDeskHost(trimmedApi)) {
    return null;
  }
  final trimmedId = currentIdServer.trim();
  if (trimmedId.isEmpty || isKapiPublicRustDeskHost(trimmedId)) {
    return forceForExplicitLogin ? kKapiMacDefaultApiServer : null;
  }
  if (!isKapiDefaultIdServer(trimmedId)) {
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

/// Rolls back an ephemeral `api-server` written only to open the SSO login
/// dialog when the user cancels without completing login on an unconfigured install.
Future<bool> rollbackEphemeralSsoApiServerIfCancelled({
  required bool wroteEphemeralApiServer,
  required bool loginSucceeded,
  String Function(String key)? readOption,
  Future<void> Function(String key, String value)? writeOption,
  String Function(String key)? readLocalOption,
  Future<void> Function(String key, String value)? writeLocalOption,
}) async {
  if (!wroteEphemeralApiServer || loginSucceeded) return false;
  final getOpt =
      readOption ?? ((k) => bind.mainGetOptionSync(key: k));
  final setOpt =
      writeOption ?? ((k, v) => bind.mainSetOption(key: k, value: v));
  final getLocal =
      readLocalOption ?? ((k) => bind.mainGetLocalOption(key: k));
  final setLocal =
      writeLocalOption ?? ((k, v) => bind.mainSetLocalOption(key: k, value: v));

  if (getLocal('access_token').trim().isNotEmpty) return false;
  final currentId = getOpt('custom-rendezvous-server').trim();
  if (currentId.isNotEmpty && !isKapiPublicRustDeskHost(currentId)) {
    return false;
  }
  if (normalizeKapiServerHost(getOpt('api-server')) !=
      normalizeKapiServerHost(kKapiMacDefaultApiServer)) {
    return false;
  }
  await setOpt('api-server', '');
  await setLocal(kOptionKapiMacApiServerInit, '');
  return true;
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
  final ValueChanged<KapiOidcProvider> onSelectProvider;
  final VoidCallback onCancelAuth;
  final VoidCallback onRetryLoad;
  final ValueChanged<String>? onOpenAuthUrl;
  final ValueChanged<String>? onCopyAuthUrl;
  final VoidCallback? onEnterAssistCode;
  final VoidCallback onClose;

  const KapiSsoLoginDialogContent({
    Key? key,
    this.brandName = kKapiMacDefaultBrandName,
    required this.isLoadingOptions,
    required this.providers,
    this.activeOp,
    this.authUrl,
    this.errorMessage,
    required this.onSelectProvider,
    required this.onCancelAuth,
    required this.onRetryLoad,
    this.onOpenAuthUrl,
    this.onCopyAuthUrl,
    this.onEnterAssistCode,
    required this.onClose,
  }) : super(key: key);

  bool get _isZhUi => kapiTranslate('Login') == '登录' ||
      kapiTranslate('Configure') == '配置';

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    final isZh = _isZhUi;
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
              KapiBrandLogo(
                brandName: brandName,
                size: 48,
                borderRadius: 13,
                showShadow: true,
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
          if (onEnterAssistCode != null) ...[
            const SizedBox(height: 10),
            SizedBox(
              height: 36,
              child: OutlinedButton.icon(
                key: const Key('kapi_sso_enter_assist_code_btn'),
                onPressed: onEnterAssistCode,
                style: OutlinedButton.styleFrom(
                  foregroundColor: p.textPrimary,
                  side: BorderSide(color: p.borderStrong),
                  backgroundColor: p.subtle,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                icon: Icon(Icons.vpn_key_outlined, size: 15, color: p.accentText),
                label: Text(
                  isZh ? '输入外部协助码' : 'Enter External Assist Code',
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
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
  VoidCallback? onEnterAssistCode,
}) async {
  final rawApiBefore = bind.mainGetOptionSync(key: 'api-server').trim();
  final rawIdBefore =
      bind.mainGetOptionSync(key: 'custom-rendezvous-server').trim();
  final hadEmptyBefore =
      (rawApiBefore.isEmpty || isKapiPublicRustDeskHost(rawApiBefore)) &&
          (rawIdBefore.isEmpty || isKapiPublicRustDeskHost(rawIdBefore));
  final wroteApi =
      await ensureKapiMacApiServerDefault(forceForExplicitLogin: true);
  final resolvedBrand =
      brandName ?? resolveKapiMacBrandName(bind.mainGetAppNameSync());
  if (!context.mounted) {
    await rollbackEphemeralSsoApiServerIfCancelled(
      wroteEphemeralApiServer: hadEmptyBefore && wroteApi,
      loginSucceeded: false,
    );
    return null;
  }

  var openAssistAfterClose = false;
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
        onEnterAssistCode: onEnterAssistCode == null
            ? null
            : () {
                openAssistAfterClose = true;
                Navigator.of(dialogCtx).pop(false);
              },
        onDone: (success) => Navigator.of(dialogCtx).pop(success),
      ),
    ),
  );

  if (result == true) {
    await gFFI.userModel.refreshCurrentUser(refreshOtherModels: false);
    await UserModel.updateOtherModels();
    final isZh = kapiTranslate('Login') == '登录';
    showToast(isZh ? '公司 SSO 登录成功' : translate('Successful'));
  } else {
    await rollbackEphemeralSsoApiServerIfCancelled(
      wroteEphemeralApiServer: hadEmptyBefore && wroteApi,
      loginSucceeded: false,
    );
    if (openAssistAfterClose && onEnterAssistCode != null) {
      onEnterAssistCode();
    }
  }
  return result;
}

/// Applies the OIDC `auth_body` via [parseAuthBody] and persists any fresh
/// non-empty `access_token` via [persistAccessToken], unconditionally
/// overwriting stale or expired local tokens on re-login.
Future<bool> completeKapiDesktopSsoAuthBody(
  Map<String, dynamic> authBody, {
  LoginResponse Function(Map<String, dynamic> body)? parseAuthBody,
  Future<void> Function(String token)? persistAccessToken,
  Future<void> Function(Map<String, dynamic> body)? applyTrustPayload,
  Future<bool> Function(Map<String, dynamic> body)? applyClientConfig,
  Future<void> Function()? clearGuestAssistSession,
}) async {
  final resp =
      (parseAuthBody ?? gFFI.userModel.getLoginResponseFromAuthBody)(authBody);
  final token = resp.access_token;
  if (resp.type == HttpType.kAuthResTypeToken &&
      token != null &&
      token.isNotEmpty) {
    if (persistAccessToken != null) {
      await persistAccessToken(token);
    } else {
      await bind.mainSetLocalOption(
        key: 'access_token',
        value: token,
      );
    }
    if (applyTrustPayload != null) {
      await applyTrustPayload(authBody);
    } else {
      await applyKapiAccountTrustPayload(authBody);
    }
    if (applyClientConfig != null) {
      await applyClientConfig(authBody);
    } else {
      await applyKapiClientConfigPayload(authBody);
    }
    if (clearGuestAssistSession != null) {
      await clearGuestAssistSession();
    } else {
      await KapiAssistService.instance.clearGuestSessionOnSsoLogin();
    }
    return true;
  }
  return false;
}

class _KapiSsoLoginDialogHost extends StatefulWidget {
  final String brandName;
  final VoidCallback? onEnterAssistCode;
  final ValueChanged<bool> onDone;

  const _KapiSsoLoginDialogHost({
    required this.brandName,
    this.onEnterAssistCode,
    required this.onDone,
  });

  @override
  State<_KapiSsoLoginDialogHost> createState() =>
      _KapiSsoLoginDialogHostState();
}

class _KapiSsoLoginDialogHostState extends State<_KapiSsoLoginDialogHost> {
  bool _isLoadingOptions = true;
  List<KapiOidcProvider> _providers = const [];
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
      final raw = await UserModel.queryOidcLoginOptions();
      if (!mounted) return;
      final parsed = parseKapiOidcProviders(raw);
      setState(() {
        _isLoadingOptions = false;
        _providers = parsed;
        if (parsed.isEmpty) {
          _errorMessage = '未获取到公司 SSO 登录项，请稍后重试';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoadingOptions = false;
        _providers = const [];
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
      final completed = await completeKapiDesktopSsoAuthBody(authBody);
      if (completed) {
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
      onSelectProvider: _startAuth,
      onCancelAuth: _cancelActiveAuth,
      onRetryLoad: _loadProviders,
      onOpenAuthUrl: _openBrowser,
      onCopyAuthUrl: _copyAuthUrl,
      onEnterAssistCode: widget.onEnterAssistCode,
      onClose: () {
        if (_activeOp != null) {
          unawaited(_cancelActiveAuth());
        }
        widget.onDone(false);
      },
    );
  }
}
