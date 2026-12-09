import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/kapi_pure_sso_dialog.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';

/// Live AppBar SSO entry for the mobile home page.
class MobileAppBarSsoAction extends StatelessWidget {
  const MobileAppBarSsoAction({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    if (bind.isDisableAccount()) {
      return const SizedBox.shrink();
    }
    return Obx(() {
      final isLoggedIn = gFFI.userModel.isLogin;
      final displayName = gFFI.userModel.displayNameOrUserName;
      return MobileAppBarSsoButton(
        isLoggedIn: isLoggedIn,
        displayName: displayName,
        onLogin: () {
          loginDialog();
        },
        onLogout: logOutConfirmDialog,
      );
    });
  }
}

/// Pure presentation widget for the mobile AppBar SSO button / user capsule.
class MobileAppBarSsoButton extends StatelessWidget {
  final bool isLoggedIn;
  final String displayName;
  final VoidCallback onLogin;
  final VoidCallback onLogout;

  const MobileAppBarSsoButton({
    Key? key,
    required this.isLoggedIn,
    required this.displayName,
    required this.onLogin,
    required this.onLogout,
  }) : super(key: key);

  bool get _isZhUi => kapiPureSsoTranslate('Login') == '登录';

  void _showAccountSheet(BuildContext context) {
    final isZh = _isZhUi;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final surface = isDark ? const Color(0xFF1F2430) : Colors.white;
    final textPrimary =
        isDark ? const Color(0xFFF1F5F9) : const Color(0xFF0F172A);
    final green = isDark ? const Color(0xFF34D399) : const Color(0xFF059669);
    final danger = isDark ? const Color(0xFFF87171) : const Color(0xFFDC2626);
    final dangerSoft =
        isDark ? const Color(0x21EF4444) : const Color(0x14DC2626);
    final dangerBorder =
        isDark ? const Color(0x4DEF4444) : const Color(0x3DDC2626);
    final resolvedName =
        displayName.trim().isNotEmpty ? displayName.trim() : 'SSO';
    final avatarChar = resolvedName.characters.first.toUpperCase();

    showModalBottomSheet<void>(
      context: context,
      backgroundColor: surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetCtx) => SafeArea(
        key: const Key('mobile_sso_account_sheet'),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(11),
                      gradient: const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [Color(0xFF2563EB), Color(0xFF0284C7)],
                      ),
                    ),
                    alignment: Alignment.center,
                    child: Text(
                      avatarChar,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          resolvedName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Row(
                          children: [
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: green,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Text(
                              isZh ? '公司 SSO' : 'Company SSO',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w500,
                                color: green,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              SizedBox(
                height: 42,
                child: OutlinedButton.icon(
                  key: const Key('mobile_sso_sheet_logout_btn'),
                  onPressed: () {
                    Navigator.of(sheetCtx).pop();
                    onLogout();
                  },
                  style: OutlinedButton.styleFrom(
                    foregroundColor: danger,
                    backgroundColor: dangerSoft,
                    side: BorderSide(color: dangerBorder),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  icon: const Icon(Icons.logout_rounded, size: 16),
                  label: Text(
                    isZh ? '退出登录' : 'Logout',
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isZh = _isZhUi;
    final fg = Theme.of(context).appBarTheme.foregroundColor ??
        Theme.of(context).colorScheme.onPrimary;

    if (!isLoggedIn) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 2),
        child: Material(
          color: fg.withOpacity(0.16),
          borderRadius: BorderRadius.circular(999),
          child: InkWell(
            key: const Key('mobile_home_sso_login_btn'),
            borderRadius: BorderRadius.circular(999),
            onTap: onLogin,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.verified_user_outlined, size: 14, color: fg),
                  const SizedBox(width: 4),
                  Text(
                    isZh ? 'SSO 登录' : 'SSO',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final resolvedName =
        displayName.trim().isNotEmpty ? displayName.trim() : 'SSO';
    final avatarChar = resolvedName.characters.first.toUpperCase();

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 2),
      child: Material(
        color: fg.withOpacity(0.16),
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          key: const Key('mobile_home_sso_user_btn'),
          borderRadius: BorderRadius.circular(999),
          onTap: () => _showAccountSheet(context),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(4, 3, 9, 3),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    color: fg.withOpacity(0.24),
                    shape: BoxShape.circle,
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    avatarChar,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: fg,
                    ),
                  ),
                ),
                const SizedBox(width: 5),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 72),
                  child: Text(
                    resolvedName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
