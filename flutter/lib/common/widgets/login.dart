import 'package:flutter/material.dart';

import '../../common.dart';
import './kapi_pure_sso_dialog.dart';

export './kapi_pure_sso_dialog.dart' show formatLoginOptionsError;

/// Opens the pure Company SSO login dialog across all platforms.
/// Username/password login is intentionally removed; anonymous usage remains
/// unblocked.
Future<bool?> loginDialog() => showKapiPureSsoLoginDialog();

void logOutConfirmDialog() {
  gFFI.dialogManager.show((setState, close, context) {
    submit() {
      close();
      gFFI.userModel.logOut();
    }

    return CustomAlertDialog(
      content: Text(translate("logout_tip")),
      actions: [
        dialogButton(translate("Cancel"), onPressed: close, isOutline: true),
        dialogButton(translate("OK"), onPressed: submit),
      ],
      onSubmit: submit,
      onCancel: close,
    );
  });
}
