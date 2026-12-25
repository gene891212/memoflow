import 'package:flutter/material.dart';

import '../../application/sync/sync_types.dart';
import '../../i18n/strings.g.dart';
import '../../state/system/server_version_change.dart';
import '../auth/login_screen.dart';

/// After a memo sync failed, finds out whether the server was upgraded to a
/// release the saved account cannot talk to, and offers to sign in again.
/// A healthy sync costs no request. Each finding is shown once per app start.
class ServerVersionChangePrompter {
  ServerVersionChangePrompter({
    required this.navigatorKey,
    required this.check,
  });

  final GlobalKey<NavigatorState> navigatorKey;
  final Future<ServerVersionChange?> Function() check;

  final _shown = <(String, String)>{};
  bool _busy = false;

  Future<void> onSyncStatus(
    SyncFlowStatus? previous,
    SyncFlowStatus next,
  ) async {
    if (previous?.running != true || next.running) return;
    if (next.lastError == null || _busy) return;
    _busy = true;
    try {
      final change = await check();
      if (change == null) return;
      final context = navigatorKey.currentContext;
      if (context == null || !context.mounted) return;
      if (!_shown.add((change.accountKey, change.reportedVersion))) return;
      final signIn = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(context.t.strings.legacy.msg_server_upgraded_title),
          content: Text(
            context.t.strings.legacy.msg_server_upgraded_sign_in_again(
              version: change.reportedVersion,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(context.t.strings.legacy.action_later),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(context.t.strings.legacy.action_sign_in_again),
            ),
          ],
        ),
      );
      if (signIn != true) return;
      await navigatorKey.currentState?.push(
        MaterialPageRoute<void>(
          builder: (_) => LoginScreen.signInAgain(serverUrl: change.baseUrl),
        ),
      );
    } finally {
      _busy = false;
    }
  }
}
