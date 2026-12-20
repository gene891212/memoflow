/// The server did not store a new comment as a comment on [parent].
///
/// Comments are memos with a parent on 26.11.2 and later. A server that is
/// older than the app was told ignores the parent and would keep the text as
/// a memo of its own, so the app asks first and creates nothing there.
class MemoCommentNotRecordedException implements Exception {
  const MemoCommentNotRecordedException({required this.parent, this.strayMemo});

  /// The memo the comment was for (`memos/{id}`).
  final String parent;

  /// A memo the server created in place of the comment and that could not be
  /// deleted again (`memos/{id}`). Null when nothing is left on the server.
  final String? strayMemo;

  @override
  String toString() => strayMemo == null
      ? 'The server did not record the comment on $parent.'
      : 'The server did not record the comment on $parent and kept '
            '$strayMemo instead.';
}

/// The server refused to add, change or delete a comment for this user
/// (403): the comment is someone else's, or the memo is in a Space the user
/// may no longer write to. Only its author or an instance admin may change
/// or delete a comment (`CanManageMemo`, `core/access/memo.go@26.11.2`).
class MemoCommentWriteDeniedException implements Exception {
  const MemoCommentWriteDeniedException({
    required this.memo,
    this.newComment = false,
  });

  /// The comment that was to change, or for a new comment the memo it was
  /// for (`memos/{id}`).
  final String memo;

  /// Whether the refused write was a new comment on [memo].
  final bool newComment;

  @override
  String toString() => 'The server did not let this user change $memo.';
}
