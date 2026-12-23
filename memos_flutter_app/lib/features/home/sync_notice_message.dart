import '../../application/sync/sync_types.dart';
import '../../i18n/strings.g.dart';

/// The words the user is shown for [notice], or null for a notice this
/// version of the app has no words for.
String? syncNoticeMessage(Translations t, SyncNotice notice) {
  final strings = t.strings.legacy;
  return switch (notice.code) {
    SyncNotice.remoteDeletesRecycled => strings.msg_sync_remote_deleted_moved(
      count: notice.count,
    ),
    SyncNotice.remoteDeletesHeldMassMissing =>
      strings.msg_sync_many_missing_nothing_removed,
    SyncNotice.editConflictsCopied => strings.msg_sync_edit_conflicts_copied(
      count: notice.count,
    ),
    _ => null,
  };
}

/// The words for all of [notices], one notice to a line.
String syncNoticesMessage(Translations t, Iterable<SyncNotice> notices) =>
    [for (final notice in notices) ?syncNoticeMessage(t, notice)].join('\n');
