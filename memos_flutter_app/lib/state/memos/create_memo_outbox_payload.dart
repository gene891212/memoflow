import '../../data/models/memo_location.dart';

/// Key of the `update_memo` payload a create carries when it stands for
/// held edits of a memo the server no longer had. Should the server have a
/// memo of the signed-in user under that id again, with another text, the
/// edits are sent to it as that update; nothing else of the create is.
const String createMemoEditIfMemoExistsKey = 'edit_if_memo_exists';

/// Key of the mark a create carries when the task queued behind it is an
/// edit that writes every field of the memo: the create of a memo that was
/// deleted on this device and restored before the delete was confirmed.
/// The server may still have the memo, as it was before edits that were
/// never sent. A memo of the signed-in user found under the id is then that
/// memo, whatever its text, and the edit behind the create writes it.
const String createMemoFullEditFollowsKey = 'full_edit_follows';

Map<String, dynamic> buildCreateMemoOutboxPayload({
  required String uid,
  required String content,
  required String visibility,
  required bool pinned,
  required int createTimeSec,
  int? displayTimeSec,
  required bool hasAttachments,
  MemoLocation? location,
  List<Map<String, dynamic>> relations = const <Map<String, dynamic>>[],
  Map<String, Object?>? editIfMemoExists,
  bool fullEditFollows = false,
}) {
  return <String, dynamic>{
    'uid': uid,
    'content': content,
    'visibility': visibility,
    'pinned': pinned,
    'has_attachments': hasAttachments,
    'create_time': createTimeSec,
    'display_time': displayTimeSec ?? createTimeSec,
    if (location != null) 'location': location.toJson(),
    if (relations.isNotEmpty) 'relations': relations,
    if (editIfMemoExists != null)
      createMemoEditIfMemoExistsKey: editIfMemoExists,
    if (fullEditFollows) createMemoFullEditFollowsKey: true,
  };
}
