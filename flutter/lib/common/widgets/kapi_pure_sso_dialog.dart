import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' hide Dialog;
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/kapi_brand_logo.dart';
import 'package:flutter_hbb/models/kapi_account_trust.dart';
import 'package:flutter_hbb/models/kapi_assist_service.dart';
import 'package:flutter_hbb/models/kapi_client_bootstrap.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/user_model.dart';
import 'package:flutter_hbb/utils/http_service.dart'
    show
        ClientException,
        HttpTransportException,
        extractHttpTransportReason,
        formatSafeUrlEndpoint,
        isRustHttpTransportError,
        redactUrlSecrets;
import 'package:url_launcher/url_launcher.dart';

const String kKapiDefaultBrandName = 'KapiDesk';
const String kKapiSsoDefaultIdServerHost = 'uu.kapi.work';
const String kKapiSsoDefaultApiServer = 'https://kapidesk-api.kapi.work';

/// Test-only override for translations so widget tests run without FFI init.
@visibleForTesting
String Function(String)? kapiPureSsoTranslateOverride;

String kapiPureSsoTranslate(String key) => kapiPureSsoTranslateOverride != null
    ? kapiPureSsoTranslateOverride!(key)
    : translate(key);

String _ssoTranslate(String key) => kapiPureSsoTranslate(key);

bool _isKapiPureSsoZhUi() => _ssoTranslate('Login') == '登录';

String kapiPureSsoNoProvidersError({required bool isZh}) => isZh
    ? '未获取到公司 SSO 登录项，请稍后重试'
    : 'No Company SSO login options available. Please try again later.';

String kapiPureSsoInvalidStatusError({required bool isZh}) => isZh
    ? 'SSO 登录返回状态异常'
    : 'Unexpected SSO login response status.';

/// Formats login-option query errors consistently while keeping URL credentials,
/// query tokens, and fragments out of user-facing errors and logs.
String formatLoginOptionsError(
  Object error, {
  String apiServerLabel = 'API Server',
  String idRelayServerLabel = 'ID/Relay Server',
}) {
  final settingsHint = 'Check $idRelayServerLabel -> $apiServerLabel.';
  if (error is HttpTransportException) {
    return '$error. $settingsHint';
  }
  if (error is TimeoutException) {
    return 'Connection timed out. $settingsHint';
  }
  if (error is ClientException) {
    final endpoint = formatSafeUrlEndpoint(error.uri);
    final reason = isRustHttpTransportError(error.message)
        ? extractHttpTransportReason(error.message)
        : redactUrlSecrets(error.message.trim());
    final base = endpoint != null
        ? (reason.isNotEmpty
            ? 'Failed to connect to $endpoint ($reason)'
            : 'Failed to connect to $endpoint')
        : (reason.isNotEmpty
            ? 'Failed to connect to $apiServerLabel ($reason)'
            : 'Failed to connect to $apiServerLabel');
    return '$base. $settingsHint';
  }
  if (error is RequestException) {
    final cause = redactUrlSecrets(error.cause.trim());
    if (error.statusCode > 0 && cause.isNotEmpty) {
      return 'HTTP ${error.statusCode}: $cause';
    }
    if (error.statusCode > 0) {
      return 'HTTP ${error.statusCode}';
    }
    return cause.isNotEmpty ? cause : redactUrlSecrets(error.toString());
  }
  if (error is FormatException) {
    return 'Invalid response from $apiServerLabel. $settingsHint';
  }
  return redactUrlSecrets(error.toString());
}

/// Maps the upstream default `RustDesk` app name to `KapiDesk` while keeping
/// explicit third-party custom client names intact.
String resolveKapiDisplayBrandName(String? runtimeAppName) {
  final trimmed = runtimeAppName?.trim() ?? '';
  if (trimmed.isEmpty || trimmed.toLowerCase() == 'rustdesk') {
    return kKapiDefaultBrandName;
  }
  return trimmed;
}

/// Replaces literal upstream `RustDesk` mentions inside localized user prompts
/// (e.g. "验证 RustDesk 密码") with the resolved brand name ("验证 KapiDesk 密码").
String kapiBrandizePrompt(String text, {String? brandName}) {
  final resolved = resolveKapiDisplayBrandName(brandName);
  if (resolved.toLowerCase() == 'rustdesk') return text;
  return text.replaceAll('RustDesk', resolved);
}

String normalizeKapiEndpointHost(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final withScheme = trimmed.contains('://') ? trimmed : 'https://$trimmed';
  final uri = Uri.tryParse(withScheme);
  final host = (uri != null && uri.host.isNotEmpty)
      ? uri.host
      : trimmed.split('/').first.split(':').first;
  return host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
}

/// Returns `https://kapidesk-api.kapi.work` when `api-server` is blank and
/// `custom-rendezvous-server` points to `uu.kapi.work` (or is blank when
/// [allowEmptyIdServer] is true for an explicit SSO login), otherwise `null`.
String? computeKapiSsoApiServerDefault({
  required String currentIdServer,
  required String currentApiServer,
  bool allowEmptyIdServer = false,
}) {
  final trimmedApi = currentApiServer.trim();
  if (trimmedApi.isNotEmpty && !isKapiPublicRustDeskHost(trimmedApi)) {
    return null;
  }
  final trimmedId = currentIdServer.trim();
  if (trimmedId.isEmpty || isKapiPublicRustDeskHost(trimmedId)) {
    return allowEmptyIdServer ? kKapiSsoDefaultApiServer : null;
  }
  if (normalizeKapiEndpointHost(trimmedId) != kKapiSsoDefaultIdServerHost) {
    return null;
  }
  return kKapiSsoDefaultApiServer;
}

Future<bool> ensureKapiApiServerForSso() async {
  try {
    final currentId = bind.mainGetOptionSync(key: 'custom-rendezvous-server');
    final currentApi = bind.mainGetOptionSync(key: 'api-server');
    final targetApi = computeKapiSsoApiServerDefault(
      currentIdServer: currentId,
      currentApiServer: currentApi,
      allowEmptyIdServer: true,
    );
    if (targetApi != null) {
      await bind.mainSetOption(key: 'api-server', value: targetApi);
      return true;
    }
  } catch (e) {
    debugPrint('ensureKapiApiServerForSso skipped: $e');
  }
  return false;
}

@immutable
class KapiPureSsoProvider {
  final String op;
  final String displayName;

  const KapiPureSsoProvider({
    required this.op,
    required this.displayName,
  });
}

List<KapiPureSsoProvider> parseKapiPureSsoProviders(
  List<dynamic> rawOptions, {
  bool isZh = true,
}) {
  final providers = <KapiPureSsoProvider>[];
  final seen = <String>{};
  for (final item in rawOptions) {
    var op = '';
    var displayName = '';
    if (item is Map) {
      op = (item['name'] ?? '').toString().trim();
      displayName = (item['display_name'] ?? '').toString().trim();
    } else if (item is String) {
      op = item.trim();
    }
    if (op.isEmpty || !seen.add(op)) continue;
    if (displayName.isEmpty) {
      final lower = op.toLowerCase();
      if (lower == 'kapi-sso' || lower == 'sso' || lower == 'oidc') {
        displayName = isZh ? '公司 SSO' : 'Company SSO';
      } else {
        displayName = op[0].toUpperCase() + op.substring(1);
      }
    }
    providers.add(KapiPureSsoProvider(op: op, displayName: displayName));
  }
  return providers;
}

String formatKapiPureSsoLabel(
  KapiPureSsoProvider provider, {
  required bool isZh,
}) {
  final name = provider.displayName.trim();
  if (isZh) {
    if (name.contains('登录')) return name;
    final endsAscii = name.isNotEmpty && name.codeUnitAt(name.length - 1) < 128;
    return endsAscii ? '使用$name 登录' : '使用$name登录';
  }
  if (name.toLowerCase().startsWith('continue with')) return name;
  return 'Continue with $name';
}

/// Pure, cross-platform Company SSO login dialog content.
/// Contains zero username/password inputs and zero password fallback paths.
class KapiPureSsoDialogContent extends StatelessWidget {
  final String brandName;
  final bool isLoadingOptions;
  final List<KapiPureSsoProvider> providers;
  final String? activeOp;
  final String? authUrl;
  final String? errorMessage;
  final ValueChanged<KapiPureSsoProvider> onSelectProvider;
  final VoidCallback onCancelAuth;
  final VoidCallback onRetryLoad;
  final ValueChanged<String>? onOpenAuthUrl;
  final ValueChanged<String>? onCopyAuthUrl;
  final VoidCallback onClose;

  const KapiPureSsoDialogContent({
    Key? key,
    this.brandName = kKapiDefaultBrandName,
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
    required this.onClose,
  }) : super(key: key);

  bool get _isZhUi => _isKapiPureSsoZhUi();

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final surface = isDark ? const Color(0xFF202533) : Colors.white;
    final border = isDark ? const Color(0x29FFFFFF) : const Color(0x220F172A);
    final textPrimary =
        isDark ? const Color(0xFFF1F5F9) : const Color(0xFF0F172A);
    final textSecondary =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF475569);
    final textMuted =
        isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8);
    final accent = isDark ? const Color(0xFF3B82F6) : const Color(0xFF2563EB);
    final accentText =
        isDark ? const Color(0xFF93C5FD) : const Color(0xFF1D4ED8);
    final danger = isDark ? const Color(0xFFF87171) : const Color(0xFFDC2626);
    final dangerSoft =
        isDark ? const Color(0x21EF4444) : const Color(0x14DC2626);
    final dangerBorder =
        isDark ? const Color(0x4DEF4444) : const Color(0x3DDC2626);

    final isZh = _isZhUi;
    final isWaiting = activeOp != null && activeOp!.isNotEmpty;

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 340),
      child: Container(
        key: const Key('kapi_pure_sso_dialog'),
        decoration: BoxDecoration(
          color: surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: border),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(isDark ? 0.45 : 0.18),
              blurRadius: 30,
              offset: const Offset(0, 12),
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
                  isZh ? '登录' : _ssoTranslate('Login'),
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: textPrimary,
                  ),
                ),
                const Spacer(),
                InkWell(
                  key: const Key('kapi_pure_sso_close_btn'),
                  borderRadius: BorderRadius.circular(7),
                  onTap: onClose,
                  child: SizedBox(
                    width: 28,
                    height: 28,
                    child: Icon(Icons.close_rounded, size: 17, color: textMuted),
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
                    color: textPrimary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            if (isLoadingOptions)
              SizedBox(
                height: 44,
                child: Center(
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: accent,
                    ),
                  ),
                ),
              )
            else if (providers.isNotEmpty) ...[
              for (var i = 0; i < providers.length; i++) ...[
                if (i > 0) const SizedBox(height: 8),
                _buildProviderButton(
                  provider: providers[i],
                  isPrimary: i == 0,
                  isZh: isZh,
                  isWaitingAny: isWaiting,
                  isWaitingThis: activeOp == providers[i].op,
                  accent: accent,
                  accentText: accentText,
                  border: border,
                  textPrimary: textPrimary,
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
                        key: const Key('kapi_pure_sso_open_browser_btn'),
                        onPressed: () => onOpenAuthUrl!(authUrl!),
                        style: TextButton.styleFrom(
                          foregroundColor: accentText,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 4),
                          minimumSize: const Size(0, 28),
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
                        key: const Key('kapi_pure_sso_copy_url_btn'),
                        onPressed: () => onCopyAuthUrl!(authUrl!),
                        style: TextButton.styleFrom(
                          foregroundColor: textSecondary,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 4),
                          minimumSize: const Size(0, 28),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: Text(
                          isZh ? '复制链接' : 'Copy link',
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    TextButton(
                      key: const Key('kapi_pure_sso_cancel_auth_btn'),
                      onPressed: onCancelAuth,
                      style: TextButton.styleFrom(
                        foregroundColor: danger,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                        minimumSize: const Size(0, 28),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(
                        isZh ? '取消授权' : _ssoTranslate('Cancel'),
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ],
            ] else
              SizedBox(
                height: 42,
                child: OutlinedButton.icon(
                  key: const Key('kapi_pure_sso_retry_btn'),
                  onPressed: onRetryLoad,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: accentText,
                    side: BorderSide(color: accent.withOpacity(0.4)),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  icon: const Icon(Icons.refresh_rounded, size: 16),
                  label: Text(
                    isZh ? '重试加载 SSO' : _ssoTranslate('Retry'),
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            if (errorMessage != null && errorMessage!.trim().isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                key: const Key('kapi_pure_sso_error_box'),
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: dangerSoft,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: dangerBorder),
                ),
                child: Text(
                  errorMessage!,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: danger),
                ),
              ),
            ],
            const SizedBox(height: 12),
            Center(
              child: TextButton(
                key: const Key('kapi_pure_sso_skip_btn'),
                onPressed: onClose,
                style: TextButton.styleFrom(
                  foregroundColor: textMuted,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  minimumSize: const Size(0, 28),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(
                  isZh ? '暂不登录' : 'Skip for now',
                  style: const TextStyle(fontSize: 12.5),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildProviderButton({
    required KapiPureSsoProvider provider,
    required bool isPrimary,
    required bool isZh,
    required bool isWaitingAny,
    required bool isWaitingThis,
    required Color accent,
    required Color accentText,
    required Color border,
    required Color textPrimary,
  }) {
    final label = isWaitingThis
        ? (isZh ? '正在等待浏览器 SSO 授权…' : 'Waiting for browser SSO…')
        : formatKapiPureSsoLabel(provider, isZh: isZh);
    final key = isPrimary
        ? const Key('kapi_pure_sso_primary_btn')
        : Key('kapi_pure_sso_provider_${provider.op}');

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
              color: isPrimary ? Colors.white : accentText,
            ),
          )
        else
          Icon(
            Icons.verified_user_outlined,
            size: 16,
            color: isPrimary ? Colors.white : accentText,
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
        height: 44,
        child: ElevatedButton(
          key: key,
          onPressed: isWaitingAny ? null : () => onSelectProvider(provider),
          style: ElevatedButton.styleFrom(
            backgroundColor: accent,
            disabledBackgroundColor: accent.withOpacity(0.65),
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
          foregroundColor: textPrimary,
          side: BorderSide(color: border),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
        child: child,
      ),
    );
  }
}

Future<bool?>? _activePureSsoDialog;

/// Opens the cross-platform pure Company SSO login dialog via `dialogManager`.
Future<bool?> showKapiPureSsoLoginDialog() {
  if (_activePureSsoDialog != null) {
    return _activePureSsoDialog!;
  }
  final future = _runPureSsoDialog();
  _activePureSsoDialog = future;
  future.whenComplete(() {
    if (identical(_activePureSsoDialog, future)) {
      _activePureSsoDialog = null;
    }
  });
  return future;
}

Future<bool?> _runPureSsoDialog() async {
  final rawApiBefore = bind.mainGetOptionSync(key: 'api-server').trim();
  final rawIdBefore =
      bind.mainGetOptionSync(key: 'custom-rendezvous-server').trim();
  final hadEmptyBefore =
      (rawApiBefore.isEmpty || isKapiPublicRustDeskHost(rawApiBefore)) &&
          (rawIdBefore.isEmpty || isKapiPublicRustDeskHost(rawIdBefore));
  final wroteApi = await ensureKapiApiServerForSso();
  final brandName = resolveKapiDisplayBrandName(bind.mainGetAppNameSync());

  final res = await gFFI.dialogManager.show<bool>((setState, close, context) {
    return CustomAlertDialog(
      contentPadding: 0,
      contentBoxConstraints: const BoxConstraints(maxWidth: 340),
      content: _KapiPureSsoDialogHost(
        brandName: brandName,
        onDone: (success) => close(success),
      ),
      onCancel: () => close(false),
    );
  });

  if (res == true) {
    await gFFI.userModel.refreshCurrentUser(refreshOtherModels: false);
    await UserModel.updateOtherModels();
    final isZh = _isKapiPureSsoZhUi();
    showToast(isZh ? '公司 SSO 登录成功' : _ssoTranslate('Successful'));
  } else if (hadEmptyBefore && wroteApi) {
    try {
      final currentId =
          bind.mainGetOptionSync(key: 'custom-rendezvous-server').trim();
      if (bind.mainGetLocalOption(key: 'access_token').trim().isEmpty &&
          (currentId.isEmpty || isKapiPublicRustDeskHost(currentId)) &&
          normalizeKapiEndpointHost(bind.mainGetOptionSync(key: 'api-server')) ==
              normalizeKapiEndpointHost(kKapiSsoDefaultApiServer)) {
        await bind.mainSetOption(key: 'api-server', value: '');
      }
    } catch (e) {
      debugPrint('pure SSO api-server rollback skipped: $e');
    }
  }
  return res;
}

/// Starts backend OIDC authentication for [op].
///
/// On Web, `bind.mainAccountAuth` must be invoked synchronously before any
/// `await` so the browser popup blocker permits opening the OAuth window under
/// the original user gesture.
@visibleForTesting
Future<void> startKapiPureSsoBackendAuth({
  required String op,
  bool? webOverride,
  bool Function()? shouldContinue,
}) async {
  final useWebFastPath = webOverride ?? isWeb;
  if (useWebFastPath) {
    await bind.mainAccountAuth(op: op, rememberMe: true);
    return;
  }
  await bind.mainAccountAuthCancel();
  if (shouldContinue != null && !shouldContinue()) return;
  await bind.mainAccountAuth(op: op, rememberMe: true);
}

/// Applies the OIDC `auth_body` to [UserModel] and persists any fresh non-empty
/// `access_token`, overwriting stale or expired local tokens on re-login.
@visibleForTesting
Future<bool> completeKapiPureSsoAuthBody(
  Map<String, dynamic> authBody, {
  UserModel? userModel,
}) async {
  final resp =
      (userModel ?? gFFI.userModel).getLoginResponseFromAuthBody(authBody);
  final token = resp.access_token;
  if (resp.type == HttpType.kAuthResTypeToken &&
      token != null &&
      token.isNotEmpty) {
    await bind.mainSetLocalOption(
      key: 'access_token',
      value: token,
    );
    await applyKapiAccountTrustPayload(authBody);
    await applyKapiClientConfigPayload(authBody);
    await KapiAssistService.instance.clearGuestSessionOnSsoLogin();
    return true;
  }
  return false;
}

class _KapiPureSsoDialogHost extends StatefulWidget {
  final String brandName;
  final ValueChanged<bool> onDone;

  const _KapiPureSsoDialogHost({
    required this.brandName,
    required this.onDone,
  });

  @override
  State<_KapiPureSsoDialogHost> createState() => _KapiPureSsoDialogHostState();
}

class _KapiPureSsoDialogHostState extends State<_KapiPureSsoDialogHost> {
  bool _isLoadingOptions = true;
  List<KapiPureSsoProvider> _providers = const [];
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
      debugPrint(redactUrlSecrets('KapiPureSSO cancel failed: $e'));
    }
  }

  Future<void> _loadProviders() async {
    setState(() {
      _isLoadingOptions = true;
      _errorMessage = null;
    });
    try {
      await ensureKapiApiServerForSso();
      final raw = await UserModel.queryOidcLoginOptions();
      if (!mounted) return;
      final isZh = _isKapiPureSsoZhUi();
      final parsed = parseKapiPureSsoProviders(raw, isZh: isZh);
      setState(() {
        _isLoadingOptions = false;
        _providers = parsed;
        if (parsed.isEmpty) {
          _errorMessage = kapiPureSsoNoProvidersError(isZh: isZh);
        }
      });
    } catch (e) {
      if (e is HttpTransportException) {
        debugPrint('queryOidcLoginOptions failed: $e\n${e.detail}');
      } else {
        debugPrint(
            'queryOidcLoginOptions failed: ${formatLoginOptionsError(e)}');
      }
      if (!mounted) return;
      setState(() {
        _isLoadingOptions = false;
        _providers = const [];
        _errorMessage = formatLoginOptionsError(
          e,
          apiServerLabel: _ssoTranslate('API Server'),
          idRelayServerLabel: _ssoTranslate('ID/Relay Server'),
        );
      });
    }
  }

  Future<void> _startAuth(KapiPureSsoProvider provider) async {
    final attempt = ++_attemptId;
    _pollTimer?.cancel();
    setState(() {
      _activeOp = provider.op;
      _authUrl = null;
      _openedUrl = null;
      _errorMessage = null;
    });
    try {
      await startKapiPureSsoBackendAuth(
        op: provider.op,
        shouldContinue: () => mounted && attempt == _attemptId,
      );
      if (!mounted || attempt != _attemptId) return;
      _beginPolling(attempt);
    } catch (e) {
      if (!mounted || attempt != _attemptId) return;
      setState(() {
        _activeOp = null;
        _errorMessage = redactUrlSecrets(e.toString());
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
          _errorMessage = _ssoTranslate(failedMsg);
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
        _errorMessage = redactUrlSecrets(e.toString());
      });
      unawaited(_cancelBackendQuietly());
    } finally {
      _pollInFlight = false;
    }
  }

  Future<void> _completeLogin(Map<String, dynamic> authBody) async {
    try {
      final ok = await completeKapiPureSsoAuthBody(authBody);
      if (ok) {
        if (mounted) {
          setState(() => _activeOp = null);
          widget.onDone(true);
        }
        return;
      }
      if (mounted) {
        setState(() {
          _activeOp = null;
          _errorMessage =
              kapiPureSsoInvalidStatusError(isZh: _isKapiPureSsoZhUi());
        });
      }
    } catch (e) {
      debugPrint('Failed to parse OIDC login body');
      if (mounted) {
        setState(() {
          _activeOp = null;
          _errorMessage = redactUrlSecrets(e.toString());
        });
      }
    }
  }

  Future<void> _openBrowser(String url) async {
    try {
      await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('KapiPureSSO open browser failed (${e.runtimeType})');
    }
  }

  Future<void> _copyAuthUrl(String url) async {
    try {
      await Clipboard.setData(ClipboardData(text: url));
      showToast(_ssoTranslate('Copied'));
    } catch (_) {
      showToast(_ssoTranslate('Failed'));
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
    return KapiPureSsoDialogContent(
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
      onClose: () {
        if (_activeOp != null) {
          unawaited(_cancelActiveAuth());
        }
        widget.onDone(false);
      },
    );
  }
}
