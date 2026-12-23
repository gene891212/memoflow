import 'package:flutter/material.dart';

import '../../i18n/strings.g.dart';
import '../../state/sync/memo_sync_service.dart';

/// The user said that the memos a sync held back, because so many were
/// missing on the server at once, really were deleted. Checks with the
/// server, shows how many memos will move to the recycle bin, and moves them
/// only on the user's yes. When the server's lists changed in between, the
/// new count is shown and confirmed instead. [tell] shows the user a short
/// message.
Future<void> confirmMassMissingDeletes(
  BuildContext context,
  MassMissingDeleteConfirmer confirmer, {
  required void Function(String message) tell,
}) async {
  final strings = context.t.strings.legacy;
  tell(strings.msg_sync_mass_missing_checking);
  var check = await confirmer.check();
  while (true) {
    if (!context.mounted) return;
    switch (check) {
      case MassMissingReady(:final review, :final changed):
        if (review.count == 0) {
          tell(strings.msg_sync_mass_missing_none);
          return;
        }
        final yes = await _askToMove(context, review, changed: changed);
        if (yes != true || !context.mounted) return;
        check = await confirmer.confirm(review);
      case MassMissingMoved(:final moved):
        tell(
          moved > 0
              ? strings.msg_sync_remote_deleted_moved(count: moved)
              : strings.msg_sync_mass_missing_none,
        );
        return;
      case MassMissingNoLongerHeld(:final moved):
        tell(
          moved > 0
              ? strings.msg_sync_remote_deleted_moved(count: moved)
              : strings.msg_sync_mass_missing_resolved,
        );
        return;
      case MassMissingUnconfirmed():
        tell(strings.msg_sync_mass_missing_unconfirmed);
        return;
      case MassMissingNotChecked(:final busy):
        tell(
          busy
              ? strings.msg_sync_mass_missing_busy
              : strings.msg_sync_mass_missing_failed,
        );
        return;
    }
  }
}

Future<bool?> _askToMove(
  BuildContext context,
  MassMissingReview review, {
  required bool changed,
}) {
  final strings = context.t.strings.legacy;
  final stay = review.missing.difference(review.memoUids.toSet()).length;
  final body = [
    if (changed) strings.msg_sync_mass_missing_confirm_changed,
    strings.msg_sync_mass_missing_confirm_body(count: review.count),
    if (stay > 0) strings.msg_sync_mass_missing_confirm_some_stay(count: stay),
  ].join('\n\n');
  return showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(strings.msg_sync_mass_missing_confirm_title),
      content: Text(body),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text(strings.msg_cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text(strings.msg_sync_mass_missing_confirm_action),
        ),
      ],
    ),
  );
}
