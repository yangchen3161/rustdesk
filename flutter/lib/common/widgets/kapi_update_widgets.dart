import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/kapi_app_updater.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';

bool _kapiUpdateUseZh(BuildContext context, {bool? forceZh}) {
  if (forceZh != null) return forceZh;
  final locale = Localizations.maybeLocaleOf(context);
  if (locale != null && locale.languageCode.toLowerCase().startsWith('zh')) {
    return true;
  }
  try {
    return kapiTranslate('Login') == '登录' ||
        kapiTranslate('Configure') == '配置';
  } catch (_) {
    return false;
  }
}

/// Formats a concise one-line label for the desktop/mobile soft-update banner.
String formatKapiSoftUpdateLabel({
  required String currentVersion,
  required String latestVersion,
  required bool isZh,
}) {
  final latest = latestVersion.trim();
  final current = currentVersion.trim();
  if (isZh) {
    if (current.isNotEmpty) {
      return '发现 KapiDesk 新版本 v$latest（当前 v$current）';
    }
    return '发现 KapiDesk 新版本 v$latest';
  }
  if (current.isNotEmpty) {
    return 'KapiDesk v$latest is available (current v$current)';
  }
  return 'KapiDesk v$latest is available';
}

/// Compact top update banner for Android / iOS home screens.
class KapiMobileUpdateBanner extends StatelessWidget {
  final KapiAppUpdateController controller;
  final bool? forceZh;

  const KapiMobileUpdateBanner({
    super.key,
    required this.controller,
    this.forceZh,
  });

  Future<void> _handleUpdateTap(BuildContext context) async {
    await controller.performUpdate();
    if (!context.mounted) return;
    if (controller.installProgress.phase == KapiUpdateInstallPhase.error) {
      unawaited(showKapiUpdateDialog(
        context,
        controller: controller,
        autoStart: false,
        forceZh: forceZh,
        preserveExistingProgress: true,
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        if (!controller.shouldShowSoftBanner) {
          return const SizedBox.shrink();
        }
        final entry = controller.remote;
        if (entry == null) return const SizedBox.shrink();

        final isZh = _kapiUpdateUseZh(context, forceZh: forceZh);
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final bg = isDark ? const Color(0xFF172554) : const Color(0xFFEFF6FF);
        final border =
            isDark ? const Color(0xFF1D4ED8) : const Color(0xFFBFDBFE);
        final fg = isDark ? const Color(0xFFBFDBFE) : const Color(0xFF1D4ED8);
        final accent =
            isDark ? const Color(0xFF3B82F6) : const Color(0xFF2563EB);

        return Container(
          key: const Key('kapi_mobile_update_banner'),
          margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: border),
          ),
          child: Row(
            children: [
              Icon(Icons.system_update_alt_rounded, size: 18, color: fg),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  formatKapiSoftUpdateLabel(
                    currentVersion: controller.currentVersion,
                    latestVersion: entry.version,
                    isZh: isZh,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: fg,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                height: 28,
                child: ElevatedButton(
                  key: const Key('kapi_mobile_update_action_btn'),
                  onPressed: () {
                    unawaited(_handleUpdateTap(context));
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: accent,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    minimumSize: const Size(0, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(7),
                    ),
                  ),
                  child: Text(
                    isZh ? '更新' : 'Update',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              InkWell(
                key: const Key('kapi_mobile_update_dismiss_btn'),
                borderRadius: BorderRadius.circular(6),
                onTap: controller.dismissOptionalUpdate,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(Icons.close_rounded, size: 16, color: fg),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Modal dialog for both blocking `minVersion` force updates and macOS in-app
/// download/verify/install progress.
class KapiUpdateDialog extends StatelessWidget {
  final KapiAppUpdateController controller;
  final bool? forceZh;
  final VoidCallback? onClose;

  const KapiUpdateDialog({
    super.key,
    required this.controller,
    this.forceZh,
    this.onClose,
  });

  String _primaryActionLabel(
    KapiUpdatePlatform platform,
    KapiUpdateInstallPhase phase,
    bool isZh,
  ) {
    if (phase == KapiUpdateInstallPhase.error) {
      return isZh ? '重试更新' : 'Retry Update';
    }
    if (phase == KapiUpdateInstallPhase.openedExternal &&
        platform == KapiUpdatePlatform.macos) {
      return isZh ? '再次打开安装包' : 'Open DMG Again';
    }
    switch (platform) {
      case KapiUpdatePlatform.macos:
        return isZh ? '立即更新并重启' : 'Update & Restart';
      case KapiUpdatePlatform.android:
        return isZh ? '前往 PKGM 更新' : 'Update via PKGM';
      case KapiUpdatePlatform.ios:
        return isZh ? '前往 TestFlight 更新' : 'Update via TestFlight';
      case KapiUpdatePlatform.other:
        return isZh ? '立即更新' : 'Update Now';
    }
  }

  String _optionalUpdateSummary({
    required KapiUpdatePlatform platform,
    required String currentVer,
    required String latestVer,
    required bool isZh,
  }) {
    final fromZh = currentVer.isNotEmpty ? ' 从 v$currentVer' : '';
    final fromEn = currentVer.isNotEmpty ? ' from v$currentVer' : '';
    if (platform == KapiUpdatePlatform.macos) {
      return isZh
          ? '即将把 KapiDesk$fromZh 更新至 v$latestVer，校验通过后会自动重启。'
          : 'Update KapiDesk$fromEn to v$latestVer. The app will restart automatically after verification.';
    }
    if (platform == KapiUpdatePlatform.android) {
      return isZh
          ? '发现 KapiDesk 新版本 v$latestVer${currentVer.isNotEmpty ? '（当前 v$currentVer）' : ''}，将前往 PKGM 下载安装。'
          : 'KapiDesk v$latestVer is available${currentVer.isNotEmpty ? ' (current v$currentVer)' : ''}. Continue in PKGM to install.';
    }
    if (platform == KapiUpdatePlatform.ios) {
      return isZh
          ? '发现 KapiDesk 新版本 v$latestVer${currentVer.isNotEmpty ? '（当前 v$currentVer）' : ''}，将前往 TestFlight 更新。'
          : 'KapiDesk v$latestVer is available${currentVer.isNotEmpty ? ' (current v$currentVer)' : ''}. Continue in TestFlight to update.';
    }
    return isZh
        ? '发现 KapiDesk 新版本 v$latestVer。'
        : 'KapiDesk v$latestVer is available.';
  }

  String _phaseDescription(
    KapiUpdateInstallProgress progress,
    KapiUpdatePlatform platform,
    bool isZh,
  ) {
    switch (progress.phase) {
      case KapiUpdateInstallPhase.idle:
        return '';
      case KapiUpdateInstallPhase.downloading:
        final pct = progress.fraction != null
            ? ' ${(progress.fraction! * 100).round()}%'
            : '';
        return isZh
            ? '正在下载 KapiDesk 安装包$pct…'
            : 'Downloading KapiDesk package$pct…';
      case KapiUpdateInstallPhase.verifying:
        return isZh
            ? '正在校验 SHA-256 与 Apple 公证签名…'
            : 'Verifying SHA-256 & Apple signature…';
      case KapiUpdateInstallPhase.installing:
        return isZh
            ? '正在替换应用程序并准备重启…'
            : 'Installing update & preparing restart…';
      case KapiUpdateInstallPhase.restarting:
        return isZh
            ? '更新已就绪，正在重启 KapiDesk…'
            : 'Update ready, restarting KapiDesk…';
      case KapiUpdateInstallPhase.openedExternal:
        if (platform == KapiUpdatePlatform.macos) {
          return isZh
              ? '安装包已校验并打开，请将 KapiDesk 拖入「应用程序」覆盖后重新启动。'
              : 'Verified DMG opened. Drag KapiDesk into Applications to finish updating.';
        }
        return isZh
            ? '已打开下载页面，完成安装后重新打开 KapiDesk 即可。'
            : 'Download page opened. Reopen KapiDesk after installing the new version.';
      case KapiUpdateInstallPhase.error:
        final detail = progress.message?.trim() ?? '';
        if (detail.isEmpty) {
          return isZh
              ? '更新失败，请重试或从浏览器下载页安装。'
              : 'Update failed. Please retry or use the browser download page.';
        }
        return isZh ? '更新失败：$detail' : 'Update failed: $detail';
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final isZh = _kapiUpdateUseZh(context, forceZh: forceZh);
        final p = KapiDesktopPalette.of(context);
        final entry = controller.remote;
        final hasUpdate = controller.evaluation.hasUpdate && entry != null;
        final isForce = controller.shouldShowForceModal;
        final progress = controller.installProgress;
        final busy = controller.isInstalling;
        final canClose = !isForce &&
            progress.phase != KapiUpdateInstallPhase.verifying &&
            progress.phase != KapiUpdateInstallPhase.installing &&
            progress.phase != KapiUpdateInstallPhase.restarting;

        final currentVer = controller.currentVersion.trim();
        final latestVer = entry?.version ?? '';
        final minVer = entry?.minVersion;
        final platform = entry?.platform ?? KapiUpdatePlatform.other;
        final notes = entry?.releaseNotes;
        final statusText = _phaseDescription(progress, platform, isZh);

        final viewport = MediaQuery.sizeOf(context);
        final compact = viewport.width < 420 || viewport.height < 420;
        final inset = compact ? 12.0 : 20.0;
        final maxDialogWidth =
            (viewport.width - inset * 2).clamp(240.0, 440.0);
        final maxDialogHeight =
            (viewport.height - inset * 2).clamp(180.0, 680.0);

        return PopScope(
          canPop: canClose,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) {
              controller.cancelActiveInstall();
            }
          },
          child: Dialog(
            backgroundColor: Colors.transparent,
            elevation: 0,
            insetPadding: EdgeInsets.all(inset),
            child: RepaintBoundary(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minWidth: maxDialogWidth,
                  maxWidth: maxDialogWidth,
                  maxHeight: maxDialogHeight,
                ),
                child: Container(
                key: Key(
                  isForce
                      ? 'kapi_force_update_dialog'
                      : 'kapi_optional_update_dialog',
                ),
                decoration: BoxDecoration(
                  color: p.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: isForce ? p.amberBorder : p.borderStrong,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.28),
                      blurRadius: 36,
                      offset: const Offset(0, 16),
                    ),
                  ],
                ),
                padding: EdgeInsets.all(compact ? 14 : 20),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Container(
                            width: 32,
                            height: 32,
                            decoration: BoxDecoration(
                              color: isForce ? p.amberSoft : p.accentSoft,
                              borderRadius: BorderRadius.circular(9),
                            ),
                            alignment: Alignment.center,
                            child: Icon(
                              isForce
                                  ? Icons.security_update_warning_rounded
                                  : Icons.system_update_alt_rounded,
                              size: 19,
                              color: isForce ? p.amber : p.accentText,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              isForce
                                  ? (isZh ? '需要更新 KapiDesk' : 'Update Required')
                                  : (isZh ? '更新 KapiDesk' : 'Update KapiDesk'),
                              style: TextStyle(
                                fontSize: 15.5,
                                fontWeight: FontWeight.w700,
                                color: p.textPrimary,
                              ),
                            ),
                          ),
                          if (canClose)
                            InkWell(
                              key: const Key('kapi_update_dialog_close_btn'),
                              borderRadius: BorderRadius.circular(7),
                              onTap: () {
                                controller.cancelActiveInstall();
                                if (onClose != null) {
                                  onClose!();
                                } else {
                                  Navigator.of(context).maybePop();
                                }
                              },
                              child: Padding(
                                padding: const EdgeInsets.all(4),
                                child: Icon(
                                  Icons.close_rounded,
                                  size: 18,
                                  color: p.textMuted,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Text(
                        !hasUpdate
                            ? (isZh
                                ? '当前已是最新版本${currentVer.isNotEmpty ? ' v$currentVer' : ''}。'
                                : 'KapiDesk is up to date${currentVer.isNotEmpty ? ' (v$currentVer)' : ''}.')
                            : (isForce
                                ? (isZh
                                    ? '当前版本${currentVer.isNotEmpty ? ' v$currentVer' : ''} 已低于最低可用版本${minVer != null ? ' v$minVer' : ''}，请更新至最新版本 v$latestVer 后继续使用。'
                                    : 'Current version${currentVer.isNotEmpty ? ' v$currentVer' : ''} is below the minimum required${minVer != null ? ' v$minVer' : ''}. Please update to v$latestVer to continue.')
                                : _optionalUpdateSummary(
                                    platform: platform,
                                    currentVer: currentVer,
                                    latestVer: latestVer,
                                    isZh: isZh,
                                  )),
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.45,
                          color: p.textSecondary,
                        ),
                      ),
                      if (hasUpdate && latestVer.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            if (currentVer.isNotEmpty)
                              _VersionChip(
                                label: isZh
                                    ? '当前 v$currentVer'
                                    : 'Current v$currentVer',
                                bg: p.subtle,
                                fg: p.textSecondary,
                              ),
                            _VersionChip(
                              label: isZh
                                  ? '最新 v$latestVer'
                                  : 'Latest v$latestVer',
                              bg: p.accentSoft,
                              fg: p.accentText,
                            ),
                            if (isForce && minVer != null)
                              _VersionChip(
                                label: isZh
                                    ? '最低要求 v$minVer'
                                    : 'Min v$minVer',
                                bg: p.amberSoft,
                                fg: p.amber,
                              ),
                          ],
                        ),
                      ],
                      if (hasUpdate && notes != null && notes.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Container(
                          constraints: BoxConstraints(
                            maxHeight: compact ? 80 : 120,
                          ),
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: p.windowBg,
                            borderRadius: BorderRadius.circular(9),
                            border: Border.all(color: p.border),
                          ),
                          child: SingleChildScrollView(
                            child: Text(
                              notes,
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.45,
                                color: p.textSecondary,
                              ),
                            ),
                          ),
                        ),
                      ],
                      if (statusText.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        if (busy) ...[
                          ClipRRect(
                            borderRadius: BorderRadius.circular(999),
                            child: LinearProgressIndicator(
                              key: const Key('kapi_update_progress_bar'),
                              value: progress.phase ==
                                      KapiUpdateInstallPhase.downloading
                                  ? progress.fraction
                                  : null,
                              minHeight: 6,
                              backgroundColor: p.subtle,
                              valueColor:
                                  AlwaysStoppedAnimation<Color>(p.accent),
                            ),
                          ),
                          const SizedBox(height: 8),
                        ],
                        Container(
                          key: const Key('kapi_update_status_text'),
                          padding:
                              progress.phase == KapiUpdateInstallPhase.error
                                  ? const EdgeInsets.all(10)
                                  : EdgeInsets.zero,
                          decoration:
                              progress.phase == KapiUpdateInstallPhase.error
                                  ? BoxDecoration(
                                      color: p.dangerSoft,
                                      borderRadius: BorderRadius.circular(8),
                                      border: Border.all(color: p.dangerBorder),
                                    )
                                  : null,
                          child: Text(
                            statusText,
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.4,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                              color:
                                  progress.phase == KapiUpdateInstallPhase.error
                                      ? p.danger
                                      : p.textSecondary,
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 14),
                      Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          if (progress.phase ==
                              KapiUpdateInstallPhase.downloading)
                            OutlinedButton(
                              key:
                                  const Key('kapi_update_cancel_download_btn'),
                              onPressed: () {
                                controller.cancelActiveInstall();
                                if (!isForce) {
                                  if (onClose != null) {
                                    onClose!();
                                  } else {
                                    Navigator.of(context).maybePop();
                                  }
                                }
                              },
                              style: OutlinedButton.styleFrom(
                                foregroundColor: p.textSecondary,
                                side: BorderSide(color: p.borderStrong),
                              ),
                              child: Text(isZh ? '取消下载' : 'Cancel'),
                            ),
                          TextButton(
                            key: const Key('kapi_update_fallback_page_btn'),
                            onPressed: () {
                              unawaited(controller.openFallbackDownloadPage());
                            },
                            child: Text(
                              isZh ? '打开下载页' : 'Download Page',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: p.accentText,
                              ),
                            ),
                          ),
                          ElevatedButton(
                            key: const Key('kapi_update_primary_btn'),
                            onPressed: busy || !hasUpdate
                                ? null
                                : () {
                                    unawaited(controller.performUpdate());
                                  },
                            style: ElevatedButton.styleFrom(
                              backgroundColor: p.accent,
                              foregroundColor: Colors.white,
                              elevation: 0,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 10,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                            child: Text(
                              _primaryActionLabel(
                                platform,
                                progress.phase,
                                isZh,
                              ),
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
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
            ),
          ),
        );
      },
    );
  }
}

class _VersionChip extends StatelessWidget {
  final String label;
  final Color bg;
  final Color fg;

  const _VersionChip({
    required this.label,
    required this.bg,
    required this.fg,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
    );
  }
}

final Set<KapiAppUpdateController> _activeUpdateDialogControllers =
    <KapiAppUpdateController>{};

/// Opens a single-instance [KapiUpdateDialog] bound to [controller].
/// Concurrent calls for the same controller are safely ignored (or trigger
/// [controller.performUpdate] if [autoStart] is true and idle).
Future<void> showKapiUpdateDialog(
  BuildContext context, {
  required KapiAppUpdateController controller,
  bool autoStart = false,
  bool? forceZh,
  bool preserveExistingProgress = false,
  void Function(BuildContext? dialogContext, ModalRoute<dynamic>? route)?
      onDialogRouteChanged,
}) async {
  if (_activeUpdateDialogControllers.contains(controller)) {
    if (autoStart && !controller.isInstalling) {
      unawaited(controller.performUpdate());
    }
    return;
  }
  _activeUpdateDialogControllers.add(controller);
  try {
    if (!preserveExistingProgress) {
      controller.clearInstallError();
    }
    if (autoStart) {
      unawaited(controller.performUpdate());
    }
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      useRootNavigator: true,
      barrierColor: Colors.black.withOpacity(0.48),
      builder: (dialogCtx) {
        onDialogRouteChanged?.call(dialogCtx, ModalRoute.of(dialogCtx));
        return KapiUpdateDialog(
          controller: controller,
          forceZh: forceZh,
          onClose: () {
            if (dialogCtx.mounted) {
              Navigator.of(dialogCtx).pop();
            }
          },
        );
      },
    );
  } finally {
    controller.cancelActiveInstall();
    _activeUpdateDialogControllers.remove(controller);
    onDialogRouteChanged?.call(null, null);
  }
}

/// Host wrapper that automatically presents a single non-dismissible
/// [KapiUpdateDialog] whenever [controller.shouldShowForceModal] becomes true,
/// and automatically closes it if a later manifest check clears the force gate.
class KapiForceUpdateGate extends StatefulWidget {
  final KapiAppUpdateController controller;
  final Widget child;
  final bool? forceZh;
  final VoidCallback? onForceModalPresenting;

  const KapiForceUpdateGate({
    super.key,
    required this.controller,
    required this.child,
    this.forceZh,
    this.onForceModalPresenting,
  });

  @override
  State<KapiForceUpdateGate> createState() => KapiForceUpdateGateState();
}

class KapiForceUpdateGateState extends State<KapiForceUpdateGate> {
  bool _dialogOpen = false;
  bool _openedForForce = false;
  bool _dismissScheduled = false;
  BuildContext? _dialogContext;
  ModalRoute<dynamic>? _dialogRoute;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_syncForceModal);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncForceModal();
    });
  }

  @override
  void didUpdateWidget(covariant KapiForceUpdateGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_syncForceModal);
      widget.controller.addListener(_syncForceModal);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncForceModal();
      });
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncForceModal);
    _dialogContext = null;
    _dialogRoute = null;
    super.dispose();
  }

  /// Opens the interactive update dialog for an optional update (e.g. when
  /// the user taps "立即更新" on macOS) and starts installation immediately if
  /// [autoStart] is true.
  Future<void> openUpdateDialog({bool autoStart = false}) async {
    if (!mounted) return;
    if (_dialogOpen) {
      if (autoStart && !widget.controller.isInstalling) {
        unawaited(widget.controller.performUpdate());
      }
      return;
    }
    _dialogOpen = true;
    _openedForForce = widget.controller.shouldShowForceModal;
    if (_openedForForce) {
      widget.onForceModalPresenting?.call();
    }
    try {
      await showKapiUpdateDialog(
        context,
        controller: widget.controller,
        autoStart: autoStart,
        forceZh: widget.forceZh,
        onDialogRouteChanged: (ctx, route) {
          _dialogContext = ctx;
          _dialogRoute = route;
        },
      );
    } finally {
      _dialogOpen = false;
      _openedForForce = false;
      _dismissScheduled = false;
      _dialogContext = null;
      _dialogRoute = null;
    }
  }

  void _syncForceModal() {
    if (!mounted) return;
    final needForce = widget.controller.shouldShowForceModal;
    if (needForce &&
        !_dialogOpen &&
        !_activeUpdateDialogControllers.contains(widget.controller)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            _dialogOpen ||
            !widget.controller.shouldShowForceModal ||
            _activeUpdateDialogControllers.contains(widget.controller)) {
          return;
        }
        unawaited(openUpdateDialog(autoStart: false));
      });
    } else if (!needForce &&
        _dialogOpen &&
        _openedForForce &&
        !_dismissScheduled &&
        !widget.controller.isInstalling) {
      _dismissScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _dismissScheduled = false;
        if (!mounted ||
            !_dialogOpen ||
            !_openedForForce ||
            widget.controller.shouldShowForceModal ||
            widget.controller.isInstalling) {
          return;
        }
        final ctx = _dialogContext;
        final route = _dialogRoute;
        if (ctx != null && ctx.mounted && route != null && route.isActive) {
          Navigator.of(ctx, rootNavigator: true).removeRoute(route);
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Compact About & Check-for-Updates modal triggered from the subtle bottom-left
/// version bar in KapiDesk's desktop sidebar. Displays the full minor release
/// version (e.g. `v1.5.3-kapi.25` / `v1.5.5-kapi.6`) and live update status.
Future<void> showKapiAboutUpdateDialog(
  BuildContext context, {
  required KapiAppUpdateController controller,
  required String currentVersion,
  String? buildDate,
  String? platformLabel,
  bool? forceZh,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    useRootNavigator: true,
    barrierColor: Colors.black.withOpacity(0.42),
    builder: (dialogCtx) => KapiAboutUpdateDialog(
      controller: controller,
      currentVersion: currentVersion,
      buildDate: buildDate,
      platformLabel: platformLabel,
      forceZh: forceZh,
      onClose: () {
        if (dialogCtx.mounted) {
          Navigator.of(dialogCtx).pop();
        }
      },
      onLaunchUpdateDialog: () {
        if (dialogCtx.mounted) {
          Navigator.of(dialogCtx).pop();
        }
        unawaited(showKapiUpdateDialog(
          context,
          controller: controller,
          autoStart: !controller.isInstalling,
          forceZh: forceZh,
          preserveExistingProgress: controller.isInstalling,
        ));
      },
    ),
  );
}

class KapiAboutUpdateDialog extends StatefulWidget {
  final KapiAppUpdateController controller;
  final String currentVersion;
  final String? buildDate;
  final String? platformLabel;
  final bool? forceZh;
  final VoidCallback? onClose;
  final VoidCallback? onLaunchUpdateDialog;

  const KapiAboutUpdateDialog({
    super.key,
    required this.controller,
    required this.currentVersion,
    this.buildDate,
    this.platformLabel,
    this.forceZh,
    this.onClose,
    this.onLaunchUpdateDialog,
  });

  @override
  State<KapiAboutUpdateDialog> createState() => _KapiAboutUpdateDialogState();
}

class _KapiAboutUpdateDialogState extends State<KapiAboutUpdateDialog> {
  bool _checking = false;
  String? _statusFeedback;
  bool _feedbackIsError = false;

  Future<void> _checkNow(bool isZh) async {
    if (_checking) return;
    setState(() {
      _checking = true;
      _statusFeedback = null;
      _feedbackIsError = false;
    });
    try {
      final eval = await widget.controller.checkNow(userInitiated: true);
      if (!mounted) return;
      if (eval.hasUpdate) {
        setState(() {
          _statusFeedback = null;
          _feedbackIsError = false;
        });
      } else if (widget.controller.lastCheckFailed) {
        setState(() {
          _statusFeedback = isZh
              ? '检查更新失败，请检查网络后重试'
              : 'Failed to check for updates. Please retry.';
          _feedbackIsError = true;
        });
      } else {
        final ver = eval.currentVersion.trim().isNotEmpty
            ? eval.currentVersion.trim()
            : widget.currentVersion.trim();
        setState(() {
          _statusFeedback = isZh
              ? '检查完成：当前已是最新版本${ver.isNotEmpty ? ' v$ver' : ''}'
              : 'Up to date${ver.isNotEmpty ? ' (v$ver)' : ''}';
          _feedbackIsError = false;
        });
      }
    } finally {
      if (mounted) {
        setState(() => _checking = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final isZh = _kapiUpdateUseZh(context, forceZh: widget.forceZh);
        final p = KapiDesktopPalette.of(context);
        final controllerVer = widget.controller.currentVersion.trim();
        final fullVer = controllerVer.isNotEmpty
            ? controllerVer
            : widget.currentVersion.trim();
        final entry = widget.controller.remote;
        final hasUpdate = widget.controller.evaluation.hasUpdate && entry != null;
        final isChecking = _checking || widget.controller.isChecking;
        final isInstalling = widget.controller.isInstalling;
        final viewport = MediaQuery.sizeOf(context);
        final dialogWidth = (viewport.width - 32).clamp(280.0, 440.0);

        return Dialog(
          backgroundColor: Colors.transparent,
          elevation: 0,
          insetPadding: const EdgeInsets.all(16),
          child: RepaintBoundary(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: dialogWidth,
                maxWidth: dialogWidth,
              ),
              child: Container(
                key: const Key('kapi_about_update_dialog'),
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: p.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: p.borderStrong),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.26),
                      blurRadius: 32,
                      offset: const Offset(0, 14),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(10),
                            gradient: const LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: [Color(0xFF3B82F6), Color(0xFF1D4ED8)],
                            ),
                          ),
                          alignment: Alignment.center,
                          child: const Text(
                            'K',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 19,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'KapiDesk',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                  color: p.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 2),
                              SelectableText(
                                fullVer.isNotEmpty
                                    ? '${isZh ? '当前版本' : 'Version'} v$fullVer${widget.platformLabel != null && widget.platformLabel!.isNotEmpty ? ' · ${widget.platformLabel}' : ''}'
                                    : (widget.platformLabel ?? ''),
                                key: const Key('kapi_about_version_text'),
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: p.textSecondary,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                              if (widget.buildDate != null &&
                                  widget.buildDate!.trim().isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  '${isZh ? '构建时间' : 'Built'}: ${widget.buildDate!.trim()}',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: p.textMuted,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        InkWell(
                          key: const Key('kapi_about_close_btn'),
                          borderRadius: BorderRadius.circular(7),
                          onTap: () {
                            if (widget.onClose != null) {
                              widget.onClose!();
                            } else {
                              Navigator.of(context).maybePop();
                            }
                          },
                          child: Padding(
                            padding: const EdgeInsets.all(4),
                            child: Icon(
                              Icons.close_rounded,
                              size: 18,
                              color: p.textMuted,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: hasUpdate ? p.accentSoft : p.windowBg,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: hasUpdate
                              ? p.accent.withOpacity(0.32)
                              : p.border,
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (hasUpdate) ...[
                            Text(
                              isZh
                                  ? '发现新版本 v${entry.version}'
                                  : 'New version v${entry.version} available',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: p.accentText,
                              ),
                            ),
                            if (entry.releaseNotes != null &&
                                entry.releaseNotes!.trim().isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                entry.releaseNotes!.trim(),
                                maxLines: 4,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  height: 1.45,
                                  color: p.textSecondary,
                                ),
                              ),
                            ],
                          ] else ...[
                            Row(
                              children: [
                                Container(
                                  width: 7,
                                  height: 7,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: _feedbackIsError
                                        ? p.danger
                                        : p.green,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    _statusFeedback ??
                                        (isZh
                                            ? '当前已是最新版本${fullVer.isNotEmpty ? ' v$fullVer' : ''}'
                                            : 'Up to date${fullVer.isNotEmpty ? ' (v$fullVer)' : ''}'),
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      color: _feedbackIsError
                                          ? p.danger
                                          : p.textPrimary,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton(
                          key: const Key('kapi_about_download_page_btn'),
                          onPressed: () {
                            unawaited(
                                widget.controller.openFallbackDownloadPage());
                          },
                          child: Text(
                            isZh ? '打开下载页' : 'Download Page',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: p.accentText,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (hasUpdate)
                          ElevatedButton(
                            key: const Key('kapi_about_update_now_btn'),
                            onPressed: widget.onLaunchUpdateDialog ??
                                () {
                                  unawaited(widget.controller.performUpdate());
                                },
                            style: ElevatedButton.styleFrom(
                              backgroundColor: p.accent,
                              foregroundColor: Colors.white,
                              elevation: 0,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 9,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                            child: Text(
                              isInstalling
                                  ? (isZh ? '查看更新进度' : 'View Progress')
                                  : (isZh ? '立即更新并重启' : 'Update & Restart'),
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          )
                        else
                          ElevatedButton(
                            key: const Key('kapi_about_check_now_btn'),
                            onPressed: isChecking
                                ? null
                                : () => unawaited(_checkNow(isZh)),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: p.accent,
                              foregroundColor: Colors.white,
                              elevation: 0,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 9,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                            child: Text(
                              isChecking
                                  ? (isZh ? '正在检查…' : 'Checking…')
                                  : (isZh ? '检查更新' : 'Check for Updates'),
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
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
      },
    );
  }
}
