import 'package:flutter/widgets.dart';

import '../../data/models/recycle_bin_item.dart';
import '../../i18n/strings.g.dart';
import '../../state/memos/memo_sync_constraints.dart';
import 'space_memo_notice.dart';

/// What to tell the user when a save or a restore was refused because it
/// needs a write the app does not send to the account's server yet, or null
/// when [error] is not such a refusal.
String? memoWriteNotAvailableNotice(BuildContext context, Object error) {
  final space = spaceMemoChangeNotice(context, error);
  if (space != null) return space;
  if (error is! MemoWriteNotAvailableError) return null;
  final strings = context.t.strings.legacy;
  final version = error.serverVersion;
  return switch (error.write) {
    MemoWriteNotAvailable.attachments =>
      strings.msg_write_not_available_attachments(version: version),
    MemoWriteNotAvailable.relations =>
      strings.msg_write_not_available_relations(version: version),
    MemoWriteNotAvailable.location => strings.msg_write_not_available_location(
      version: version,
    ),
  };
}

/// What to tell the user when restoring a recycle-bin entry was refused
/// because the entry has something the app does not send to the account's
/// server yet, or null when [error] is not such a refusal. The entry stays
/// in the bin and does not expire meanwhile, and the notice says so.
String? memoRestoreNotAvailableNotice(BuildContext context, Object error) {
  final space = spaceMemoChangeNotice(context, error);
  if (space != null) return space;
  if (error is! MemoWriteNotAvailableError) return null;
  final strings = context.t.strings.legacy;
  final version = error.serverVersion;
  return switch (error.write) {
    MemoWriteNotAvailable.attachments =>
      strings.msg_restore_not_available_attachments(version: version),
    MemoWriteNotAvailable.location =>
      strings.msg_restore_not_available_location(version: version),
    MemoWriteNotAvailable.relations => memoWriteNotAvailableNotice(
      context,
      error,
    ),
  };
}

/// What a recycle-bin entry shows in place of the date it expires on, or
/// null for an entry that expires on its date: one made for a memo the
/// server deleted, and one that cannot be restored on the account's server
/// yet ([restoreNotSent] names what is in the way), are kept.
String? recycleBinEntryKeptNotice(
  BuildContext context,
  RecycleBinItem item, {
  required MemoWriteNotAvailable? restoreNotSent,
}) {
  final strings = context.t.strings.legacy;
  if (item.keptUntilRemoved) return strings.msg_recycle_bin_deleted_on_server;
  if (restoreNotSent != null) {
    return strings.msg_recycle_bin_kept_not_restorable;
  }
  return null;
}
