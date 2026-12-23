import '../../data/db/app_database.dart';
import '../../data/models/memo_location.dart';

class RemoteSyncMutationService {
  RemoteSyncMutationService({required this.db});

  final AppDatabase db;

  Future<int> recoverOutboxRunningTasks() {
    return db.recoverOutboxRunningTasks();
  }

  Future<Map<String, dynamic>?> claimOutboxTaskById(
    int outboxId, {
    required int nowMs,
  }) {
    return db.claimOutboxTaskById(outboxId, nowMs: nowMs);
  }

  Future<void> markOutboxQuarantined(
    int outboxId, {
    required String error,
    required String failureCode,
    required String failureKind,
    bool incrementAttempts = true,
  }) {
    return db.markOutboxQuarantined(
      outboxId,
      error: error,
      failureCode: failureCode,
      failureKind: failureKind,
      incrementAttempts: incrementAttempts,
    );
  }

  Future<void> markOutboxDone(int outboxId) {
    return db.markOutboxDone(outboxId);
  }

  Future<void> acknowledgeOutboxMemoBody(
    int outboxId,
    String memoUid, {
    required String acknowledgedContent,
    required bool? confirmedPinned,
    required bool wrotePin,
    required bool locationAcknowledged,
    bool pauseLocationRecovery = false,
    bool onlySnapshotsWithoutFormat = false,
  }) {
    return db.acknowledgeOutboxMemoBody(
      outboxId,
      memoUid,
      acknowledgedContent: acknowledgedContent,
      confirmedPinned: confirmedPinned,
      wrotePin: wrotePin,
      locationAcknowledged: locationAcknowledged,
      pauseLocationRecovery: pauseLocationRecovery,
      onlySnapshotsWithoutFormat: onlySnapshotsWithoutFormat,
    );
  }

  Future<void> supersedeOlderOutboxFieldIntents(
    int outboxId,
    String memoUid, {
    required Map<String, dynamic> delivered,
    bool leaveEarlierBuildPayloads = false,
  }) {
    return db.supersedeOlderOutboxFieldIntents(
      outboxId,
      memoUid,
      delivered: delivered,
      leaveEarlierBuildPayloads: leaveEarlierBuildPayloads,
    );
  }

  Future<Map<String, dynamic>?> keepQueuedMemoBodiesAsCopy({
    required String memoUid,
    required int runningOutboxId,
    required String serverContent,
    required Map<String, dynamic> copy,
    Map<String, dynamic>? createPayload,
    bool leaveEarlierBuildFlags = false,
  }) {
    return db.keepQueuedMemoBodiesAsCopy(
      memoUid: memoUid,
      runningOutboxId: runningOutboxId,
      serverContent: serverContent,
      copy: copy,
      createPayload: createPayload,
      leaveEarlierBuildFlags: leaveEarlierBuildFlags,
    );
  }

  Future<int> rewriteRunningOutboxPayload(
    int outboxId,
    Map<String, dynamic> payload,
  ) {
    return db.rewriteRunningOutboxPayload(outboxId, payload);
  }

  Future<void> completeOutboxTask(
    int outboxId, {
    String? memoUpdateUid,
    String? memoUpdateUidUnlessWaitingForUploads,
    String? uploadOfMemo,
    bool uploadMarksMemoSynced = false,
    bool uploadLeftAttachmentList = false,
    String? locationAckUid,
    bool protectPendingLocations = false,
    bool keepUnsyncedWhileUpdatesQueued = false,
  }) {
    return db.completeOutboxTask(
      outboxId,
      memoUpdateUid: memoUpdateUid,
      memoUpdateUidUnlessWaitingForUploads:
          memoUpdateUidUnlessWaitingForUploads,
      uploadOfMemo: uploadOfMemo,
      uploadMarksMemoSynced: uploadMarksMemoSynced,
      uploadLeftAttachmentList: uploadLeftAttachmentList,
      locationAckUid: locationAckUid,
      protectPendingLocations: protectPendingLocations,
      keepUnsyncedWhileUpdatesQueued: keepUnsyncedWhileUpdatesQueued,
    );
  }

  Future<void> deleteOutbox(int outboxId) {
    return db.deleteOutbox(outboxId);
  }

  /// Removes the upload task [outboxId] of [memoUid], which is not going to
  /// run; see [AppDatabase.deleteOutboxItemsKeepingLaterSnapshots].
  Future<void> deleteUploadOutbox(int outboxId, {required String memoUid}) {
    return db.deleteOutboxItemsKeepingLaterSnapshots(
      memoUid: memoUid,
      ids: [outboxId],
    );
  }

  Future<void> updateMemoSyncState(
    String memoUid, {
    required int syncState,
    String? lastError,
  }) {
    return db.updateMemoSyncState(
      memoUid,
      syncState: syncState,
      lastError: lastError,
    );
  }

  Future<void> deleteMemoDeleteTombstone(String memoUid) {
    return db.deleteMemoDeleteTombstone(memoUid);
  }

  Future<void> markOutboxRetryScheduled(
    int outboxId, {
    required String error,
    required int retryAtMs,
  }) {
    return db.markOutboxRetryScheduled(
      outboxId,
      error: error,
      retryAtMs: retryAtMs,
    );
  }

  Future<void> upsertMemoDeleteTombstone({
    required String memoUid,
    required String state,
    String? lastError,
    int? deletedTime,
  }) {
    return db.upsertMemoDeleteTombstone(
      memoUid: memoUid,
      state: state,
      lastError: lastError,
      deletedTime: deletedTime,
    );
  }

  Future<void> removePendingAttachmentPlaceholder({
    required String memoUid,
    required String attachmentUid,
  }) {
    return db.removePendingAttachmentPlaceholder(
      memoUid: memoUid,
      attachmentUid: attachmentUid,
    );
  }

  Future<void> upsertMemo({
    required String uid,
    required String content,
    required String visibility,
    required bool pinned,
    required String state,
    required int createTimeSec,
    Object? displayTimeSec,
    bool displayTimeSpecified = false,
    required int updateTimeSec,
    required List<String> tags,
    required List<Map<String, dynamic>> attachments,
    required MemoLocation? location,
    int relationCount = 0,
    required int syncState,
    String? lastError,
  }) {
    if (displayTimeSpecified) {
      return db.upsertMemo(
        uid: uid,
        content: content,
        visibility: visibility,
        pinned: pinned,
        state: state,
        createTimeSec: createTimeSec,
        displayTimeSec: displayTimeSec,
        updateTimeSec: updateTimeSec,
        tags: tags,
        attachments: attachments,
        location: location,
        relationCount: relationCount,
        syncState: syncState,
        lastError: lastError,
      );
    }
    return db.upsertMemo(
      uid: uid,
      content: content,
      visibility: visibility,
      pinned: pinned,
      state: state,
      createTimeSec: createTimeSec,
      updateTimeSec: updateTimeSec,
      tags: tags,
      attachments: attachments,
      location: location,
      relationCount: relationCount,
      syncState: syncState,
      lastError: lastError,
    );
  }

  Future<int> enqueueOutbox({
    required String type,
    required Map<String, dynamic> payload,
  }) {
    return db.enqueueOutbox(type: type, payload: payload);
  }

  Future<void> upsertMemoRelationsCache(
    String memoUid, {
    required String relationsJson,
  }) {
    return db.upsertMemoRelationsCache(memoUid, relationsJson: relationsJson);
  }

  Future<void> deleteMemoByUid(String memoUid) {
    return db.deleteMemoByUid(memoUid);
  }

  Future<int> recycleRemotelyDeletedMemos({
    required List<String> memoUids,
    required List<String> historyOnlyUids,
    required int deletedTimeMs,
  }) => db.recycleRemotelyDeletedMemos(
    memoUids: memoUids,
    historyOnlyUids: historyOnlyUids,
    deletedTimeMs: deletedTimeMs,
  );

  Future<bool> readoptServerRemovedMemo(String memoUid) =>
      db.readoptServerRemovedMemo(memoUid);

  Future<bool> detachServerRemovedRecycleBinMemo(
    String memoUid, {
    required String newUid,
  }) => db.detachServerRemovedRecycleBinMemo(memoUid, newUid: newUid);

  Future<void> updateMemoAttachmentsJson(
    String memoUid, {
    required String attachmentsJson,
  }) {
    return db.updateMemoAttachmentsJson(
      memoUid,
      attachmentsJson: attachmentsJson,
    );
  }

  Future<void> renameMemoUid({required String oldUid, required String newUid}) {
    return db.renameMemoUid(oldUid: oldUid, newUid: newUid);
  }

  Future<int> renameMemoUidAndRewriteOutboxMemoUids({
    required String oldUid,
    required String newUid,
  }) {
    return db.renameMemoUidAndRewriteOutboxMemoUids(
      oldUid: oldUid,
      newUid: newUid,
    );
  }

  Future<int> rewriteOutboxMemoUids({
    required String oldUid,
    required String newUid,
  }) {
    return db.rewriteOutboxMemoUids(oldUid: oldUid, newUid: newUid);
  }
}
