import 'package:flutter/widgets.dart';

import '../../data/api/server_route_adapter.dart';
import '../../i18n/strings.g.dart';

/// The body of the dialog that confirms deleting a memo. Where the server
/// deletes the memo's comments with it, the dialog says so. No number is
/// given: the device does not keep a count of a memo's comments.
String deleteMemoConfirmMessage(
  BuildContext context,
  MemoDeleteCommentCascade cascade,
) {
  final strings = context.t.strings.legacy;
  final base = strings.msg_removed_locally_now_deleted_server_when;
  final comments = switch (cascade) {
    MemoDeleteCommentCascade.directComments =>
      strings.msg_delete_memo_also_deletes_comments,
    MemoDeleteCommentCascade.subtreeAndAttachments =>
      strings.msg_delete_memo_also_deletes_comment_threads,
    MemoDeleteCommentCascade.memoOnly ||
    MemoDeleteCommentCascade.unverified => null,
  };
  return comments == null ? base : '$base\n\n$comments';
}
