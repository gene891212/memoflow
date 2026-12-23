import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/api/memo_comment_error.dart';
import '../../data/api/memos_pilot_writes.dart';
import '../../i18n/strings.g.dart';
import '../../state/memos/memos_providers.dart';

/// Whether the current account's client may send [MemosPilotWrite] to its
/// server. While there is no client for the account nothing is hidden: the
/// action then fails as it always did, and the API stays the last guard.
final serverWriteAllowedProvider = Provider.autoDispose
    .family<bool, MemosPilotWrite>((ref, write) {
      try {
        return ref.watch(memosApiProvider).allowsWrite(write);
      } catch (_) {
        return true;
      }
    });

/// [error] as a screen shows it: a change this app does not send to the
/// account's server version yet ([MemosWriteNotEnabledError]), and a
/// comment the server refused or did not keep as a comment, become a
/// sentence in the user's language; any other error is returned unchanged.
Object presentServerWriteError(BuildContext context, Object error) {
  final strings = context.t.strings.legacy;
  return switch (error) {
    MemosWriteNotEnabledError() =>
      strings.msg_change_not_available_server_version,
    MemoCommentWriteDeniedException(newComment: true) =>
      strings.msg_comment_create_denied,
    MemoCommentWriteDeniedException() => strings.msg_comment_write_denied,
    MemoCommentNotRecordedException() => strings.msg_comment_not_recorded,
    _ => error,
  };
}
