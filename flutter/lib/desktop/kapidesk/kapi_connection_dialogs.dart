import 'package:flutter/material.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';

/// Ultra-minimal UU-aligned desktop loading / connecting / reconnecting card.
///
/// Strips redundant descriptions and Material AlertDialog chrome down to:
/// - crisp accent spinner
/// - single concise status line
/// - optional subtle ghost Cancel button
class KapiMinimalLoadingCard extends StatelessWidget {
  final String text;
  final bool showCancel;
  final VoidCallback? onCancel;

  const KapiMinimalLoadingCard({
    Key? key,
    required this.text,
    this.showCancel = true,
    this.onCancel,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Dialog(
      key: const Key('kapi_minimal_loading_dialog'),
      backgroundColor: Colors.transparent,
      elevation: 0,
      child: Container(
        width: 244,
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
        decoration: BoxDecoration(
          color: isDark ? const Color(0xF01B1E28) : Colors.white,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: p.borderStrong, width: 0.9),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(isDark ? 0.42 : 0.14),
              blurRadius: 28,
              offset: const Offset(0, 12),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(
                strokeWidth: 2.4,
                valueColor: AlwaysStoppedAnimation<Color>(p.accent),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              text,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                color: p.textPrimary,
                height: 1.3,
              ),
            ),
            if (showCancel) ...[
              const SizedBox(height: 14),
              SizedBox(
                height: 30,
                child: TextButton(
                  key: const Key('kapi_minimal_loading_cancel_btn'),
                  onPressed: onCancel,
                  style: TextButton.styleFrom(
                    foregroundColor: p.textSecondary,
                    backgroundColor: p.subtle,
                    padding: const EdgeInsets.symmetric(horizontal: 18),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  child: Text(
                    kapiTranslate('Cancel'),
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Action descriptor for [KapiMinimalStatusDialog].
@immutable
class KapiStatusDialogAction {
  final Key? key;
  final String label;
  final bool primary;
  final bool danger;
  final VoidCallback onPressed;

  const KapiStatusDialogAction({
    this.key,
    required this.label,
    required this.onPressed,
    this.primary = false,
    this.danger = false,
  });
}

/// Ultra-minimal UU-aligned desktop status / confirmation dialog (occupied,
/// owner takeover, etc.) with zero redundant boilerplate.
class KapiMinimalStatusDialog extends StatelessWidget {
  final IconData icon;
  final Color? iconColor;
  final String title;
  final String? message;
  final List<KapiStatusDialogAction> actions;

  const KapiMinimalStatusDialog({
    Key? key,
    required this.icon,
    required this.title,
    required this.actions,
    this.iconColor,
    this.message,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final resolvedIconColor = iconColor ?? p.accent;

    return Dialog(
      key: key == null ? const Key('kapi_minimal_status_dialog') : null,
      backgroundColor: Colors.transparent,
      elevation: 0,
      child: Container(
        width: 344,
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
        decoration: BoxDecoration(
          color: isDark ? const Color(0xF51B1E28) : Colors.white,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: p.borderStrong, width: 0.9),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(isDark ? 0.42 : 0.16),
              blurRadius: 28,
              offset: const Offset(0, 12),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: resolvedIconColor.withOpacity(0.14),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  alignment: Alignment.center,
                  child: Icon(icon, size: 16, color: resolvedIconColor),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      color: p.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
            if (message != null && message!.trim().isNotEmpty) ...[
              const SizedBox(height: 10),
              Text(
                message!,
                style: TextStyle(
                  fontSize: 12.5,
                  color: p.textSecondary,
                  height: 1.45,
                ),
              ),
            ],
            const SizedBox(height: 16),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final action in actions) _buildActionButton(action, p),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildActionButton(
    KapiStatusDialogAction action,
    KapiDesktopPalette p,
  ) {
    if (action.primary) {
      return SizedBox(
        height: 32,
        child: ElevatedButton(
          key: action.key,
          onPressed: action.onPressed,
          style: ElevatedButton.styleFrom(
            backgroundColor: action.danger ? p.danger : p.accent,
            foregroundColor: Colors.white,
            elevation: 0,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
          ),
          child: Text(
            action.label,
            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
        ),
      );
    }
    return SizedBox(
      height: 32,
      child: TextButton(
        key: action.key,
        onPressed: action.onPressed,
        style: TextButton.styleFrom(
          foregroundColor: action.danger ? p.danger : p.textPrimary,
          backgroundColor: p.subtle,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: BorderSide(color: p.border, width: 0.8),
          ),
        ),
        child: Text(
          action.label,
          style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
        ),
      ),
    );
  }
}
