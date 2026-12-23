/// A group of server writes that this app knows how to send to the newer
/// Memos servers, but does not send until the feature around it is ready.
///
/// Every group except [chunkedUpload] is switched on the 26.x servers only:
/// 0.31 and earlier already send those writes. [chunkedUpload] is a new
/// request on every server that offers it (0.31 and 26.x).
enum MemosPilotWrite {
  /// Creating, changing and deleting a comment.
  comments,

  /// Replacing the references of a memo.
  relations,

  /// Uploading in one request, deleting, and binding attachments to a memo.
  attachments,

  /// Uploading through `attachments:upload`.
  chunkedUpload,

  /// Creating, changing, deleting and reordering saved Views.
  views,

  /// Changing the user's general setting (locale, default visibility).
  userSettings,

  /// Marking a notification read and deleting it.
  notifications,

  /// Creating, changing and deleting the user's webhooks.
  webhooks,

  /// Adding and removing a reaction on a memo.
  reactions,
}

/// Which [MemosPilotWrite] groups a client may send. A client gets it when it
/// is built and never changes it, so a decision cannot leak from one client,
/// test, isolate or window to another.
class MemosPilotWrites {
  const MemosPilotWrites({
    this.comments = false,
    this.relations = false,
    this.attachments = false,
    this.chunkedUpload = false,
    this.views = false,
    this.userSettings = false,
    this.notifications = false,
    this.webhooks = false,
    this.reactions = false,
  });

  /// Every group on. For tests of the requests themselves.
  const MemosPilotWrites.all()
    : comments = true,
      relations = true,
      attachments = true,
      chunkedUpload = true,
      views = true,
      userSettings = true,
      notifications = true,
      webhooks = true,
      reactions = true;

  /// What the released app sends: the value every client is built with unless
  /// it is given another one, on every platform.
  ///
  /// THIS IS THE PLACE TO TURN A GROUP ON. Turn one on only when every caller
  /// of its writes is ready for the server family: the API layer is the last
  /// guard, a hidden button is not one.
  static const MemosPilotWrites released = MemosPilotWrites(
    comments: true,
    relations: true,
    attachments: true,
    chunkedUpload: true,
    views: true,
    // 26.10.0 to 26.11.3 serve the same UpsertMemoReaction and
    // DeleteMemoReaction (`memo_service.proto`, `reaction_service.go` at
    // each tag), and a real 26.11.3 took both (phase 7c).
    reactions: true,
  );

  final bool comments;
  final bool relations;
  final bool attachments;
  final bool chunkedUpload;
  final bool views;
  final bool userSettings;
  final bool notifications;
  final bool webhooks;
  final bool reactions;

  bool allows(MemosPilotWrite write) => switch (write) {
    MemosPilotWrite.comments => comments,
    MemosPilotWrite.relations => relations,
    MemosPilotWrite.attachments => attachments,
    MemosPilotWrite.chunkedUpload => chunkedUpload,
    MemosPilotWrite.views => views,
    MemosPilotWrite.userSettings => userSettings,
    MemosPilotWrite.notifications => notifications,
    MemosPilotWrite.webhooks => webhooks,
    MemosPilotWrite.reactions => reactions,
  };
}

/// A write that is not available on this server yet: the server would accept
/// it, the app does not send it. Thrown before any request is made.
class MemosWriteNotEnabledError extends UnsupportedError {
  MemosWriteNotEnabledError({required this.write, required this.serverVersion})
    : super(
        'This change is not available on Memos $serverVersion servers yet '
        '(${write.name}).',
      );

  final MemosPilotWrite write;
  final String serverVersion;
}
