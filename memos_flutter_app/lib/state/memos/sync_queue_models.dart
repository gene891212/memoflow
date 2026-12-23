import '../../data/db/app_database.dart';

class SyncQueueOutboxState {
  const SyncQueueOutboxState._();

  static const int pending = AppDatabase.outboxStatePending;
  static const int running = AppDatabase.outboxStateRunning;
  static const int retry = AppDatabase.outboxStateRetry;
  static const int error = AppDatabase.outboxStateError;
  static const int quarantined = AppDatabase.outboxStateQuarantined;
}

class SyncQueueItem {
  const SyncQueueItem({
    required this.id,
    required this.type,
    required this.state,
    required this.attempts,
    required this.createdAt,
    required this.preview,
    required this.filename,
    required this.lastError,
    required this.memoUid,
    required this.attachmentUid,
    required this.retryAt,
    this.failureCode,
  });

  final int id;
  final String type;
  final int state;
  final int attempts;
  final DateTime createdAt;
  final String? preview;
  final String? filename;
  final String? lastError;
  final String? memoUid;
  final String? attachmentUid;
  final DateTime? retryAt;
  final String? failureCode;

  bool get isFailed => state == SyncQueueOutboxState.error;
  bool get isQuarantined => state == SyncQueueOutboxState.quarantined;
  bool get needsAttention => isFailed || isQuarantined;
  bool get isRetrying => state == SyncQueueOutboxState.retry;

  /// Held by an earlier build instead of being sent: on a calendar (26.x)
  /// server, which it sent nothing but new private text notes to; because
  /// it carried a location that build did not send; or because it needed
  /// an attachment or relation write that build did not send to the
  /// server. This build sends all of them: the user retries or deletes
  /// it; it is not sent unasked.
  bool get isHeldByEarlierVersion =>
      failureCode == AppDatabase.outboxFailureCalendarTextOnly ||
      failureCode == AppDatabase.outboxFailureAndroidLocationWritePaused ||
      failureCode == AppDatabase.outboxFailureWriteNotEnabled;

  /// Needs a write the app does not send to its server yet.
  bool get needsWriteNotEnabled =>
      failureCode == AppDatabase.outboxFailureWriteNotEnabled;

  /// Refused by the server because of the memo's Space.
  bool get isSpaceWriteDenied =>
      failureCode == AppDatabase.outboxFailureSpaceWriteDenied;

  /// The server has another memo under the id this task creates.
  bool get isCreateConflict =>
      failureCode == AppDatabase.outboxFailureCreateConflict;

  /// The server's answer did not confirm the memo this task creates.
  bool get isCreateUnconfirmed =>
      failureCode == AppDatabase.outboxFailureCreateUnconfirmed;

  /// The server takes no file this large: its upload size limit (0.31).
  bool get isAttachmentTooLarge =>
      failureCode == AppDatabase.outboxFailureAttachmentTooLarge;

  bool get isAndroidLocationWritePaused =>
      failureCode == AppDatabase.outboxFailureAndroidLocationWritePaused;
}
