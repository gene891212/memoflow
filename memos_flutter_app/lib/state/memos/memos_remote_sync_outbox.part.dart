part of 'memos_providers.dart';

bool _isInlineUpload(Map<String, dynamic> payload) {
  return switch (payload['share_inline_image']) {
    final bool value => value,
    final num value => value != 0,
    final String value => value.trim().toLowerCase() == 'true',
    _ => false,
  };
}

Future<String> _rewriteThirdPartyShareInlineUrlsForRemoteContent({
  required RemoteSyncController controller,
  required String memoUid,
  required String content,
}) async {
  final normalizedMemoUid = memoUid.trim();
  if (normalizedMemoUid.isEmpty || content.trim().isEmpty) {
    return content;
  }

  final localUrlsInContent = extractShareInlineLocalImageUrls(content).toSet();
  if (localUrlsInContent.isEmpty) {
    return content;
  }

  final row = await controller.db.getMemoByUid(normalizedMemoUid);
  final memo = row == null ? null : LocalMemo.fromDb(row);
  final sourceMappings = await controller.db.listMemoInlineImageSources(
    normalizedMemoUid,
  );

  final replacements = <String, String>{};
  final remoteLocalUrls = <String>{};
  final sourceLocalUrls = <String>{};

  if (memo != null) {
    for (final attachment in memo.attachments) {
      final localUrl = attachment.externalLink.trim();
      if (!localUrlsInContent.contains(localUrl)) continue;
      // A v1 attachments/<uid> with a local link is also the placeholder
      // shape. Deriving a server URL from that name does not prove upload.
      if (controller._pausesInlineAttachmentSync &&
          !attachment.name.startsWith('resources/')) {
        continue;
      }
      final remoteUrl = resolveShareInlineAttachmentRemoteUrl(
        attachment,
        baseUrl: controller.serverBaseUrl,
      );
      if (remoteUrl == null || remoteUrl.trim().isEmpty) continue;
      replacements[localUrl] = remoteUrl.trim();
      remoteLocalUrls.add(localUrl);
    }
  }

  if (controller._pausesInlineAttachmentSync &&
      !localUrlsInContent.every(replacements.containsKey)) {
    // Captured source URLs do not prove that a paused upload completed.
    throw const _InlineAttachmentBodySyncPaused();
  }

  for (final entry in sourceMappings.entries) {
    final localUrl = entry.key.trim();
    final sourceUrl = entry.value.trim();
    if (!localUrlsInContent.contains(localUrl)) continue;
    if (sourceUrl.isEmpty || replacements.containsKey(localUrl)) continue;
    replacements[localUrl] = sourceUrl;
    sourceLocalUrls.add(localUrl);
  }

  final removeLocalUrls = localUrlsInContent
      .where((localUrl) => !replacements.containsKey(localUrl))
      .toSet();
  final rewritten = rewriteShareInlineImageUrlsForSyncContent(
    content,
    replacements: replacements,
    removeLocalUrls: removeLocalUrls,
  );
  final remainingLocalUrls = extractShareInlineLocalImageUrls(rewritten);
  if (controller._pausesInlineAttachmentSync && remainingLocalUrls.isNotEmpty) {
    throw const _InlineAttachmentBodySyncPaused();
  }

  final rewrittenToRemoteCount = remoteLocalUrls.length;
  final rewrittenToSourceCount = sourceLocalUrls
      .where((localUrl) => !remoteLocalUrls.contains(localUrl))
      .length;
  final droppedLocalInlineImageCount = removeLocalUrls.length;
  final logContext = <String, Object?>{
    'memoUid': normalizedMemoUid,
    'rewrittenToRemoteCount': rewrittenToRemoteCount,
    'rewrittenToSourceCount': rewrittenToSourceCount,
    'droppedLocalInlineImageCount': droppedLocalInlineImageCount,
    'remainingFileUrlCount': remainingLocalUrls.length,
    'hasThirdPartyShareMarker': contentHasThirdPartyShareMarker(content),
  };

  if (remainingLocalUrls.isNotEmpty) {
    LogManager.instance.warn(
      'RemoteSync outbox: inline_image_remote_rewrite_remaining_local_urls',
      context: logContext,
    );
  } else if (rewritten != content) {
    LogManager.instance.debug(
      'RemoteSync outbox: inline_image_remote_rewrite_applied',
      context: logContext,
    );
  }

  return rewritten;
}

class _OutboxProcessResult {
  const _OutboxProcessResult({
    required this.blocked,
    required this.hasQuarantined,
  });

  final bool blocked;
  final bool hasQuarantined;
}

enum _OutboxFailureDisposition { retry, quarantine }

class _QueuedMemoPinIntentUnknown implements Exception {
  const _QueuedMemoPinIntentUnknown();

  @override
  String toString() =>
      'This older edit may also change the pin. The original task is retained.';
}

/// The server answered a create with 409, and the memo it has under that
/// id is not the one the task creates.
class _CreateMeetsAnotherMemo implements Exception {
  const _CreateMeetsAnotherMemo();

  @override
  String toString() =>
      'The server already has another memo under this id. '
      'Nothing was written to it; the local memo is retained.';
}

/// What the server has under the id of a create it answered with 409.
enum _MemoOfRefusedCreate {
  /// The memo the task creates: an earlier request arrived unanswered.
  thisCreate,

  /// A memo of the signed-in user with another text.
  anotherText,

  /// A memo of somebody else, or one the user may not read.
  notThisUsers,
}

class _QueuedMemoVisibilityConflict implements Exception {
  const _QueuedMemoVisibilityConflict();

  @override
  String toString() =>
      'Remote memo visibility or Space prevents a safe update. '
      'The local edit is retained for retry.';
}

class _QueuedMemoBodyRetryUnverified implements Exception {
  const _QueuedMemoBodyRetryUnverified();

  @override
  String toString() =>
      'This held edit no longer matches the local memo body. The original task is retained for manual review.';
}

/// The pin of an edit was to be written by a request of its own and was not,
/// after everything else the edit carried had arrived.
class _QueuedPinNotWritten implements Exception {
  const _QueuedPinNotWritten(this.cause);

  final Object cause;

  @override
  String toString() =>
      'The pin was not saved on the server; the rest of this edit was. '
      '${cause is DioException ? _detailHttpError(cause as DioException) : cause}';
}

/// Whether [error] says the request that was to write a pin failed: the
/// server refused it or did not answer. An answer the app could not read is
/// not that, and neither is anything that is not about the request.
bool _pinRequestFailed(Object? error) {
  if (error is! DioException) return false;
  final status = error.response?.statusCode;
  return status == null || status < 200 || status >= 300;
}

class _QueuedLocationUnconfirmed implements Exception {
  const _QueuedLocationUnconfirmed();

  @override
  String toString() => 'The queued memo location could not be verified.';
}

class _RecoveredLocationNeedsReview implements Exception {
  const _RecoveredLocationNeedsReview();

  @override
  String toString() =>
      'This location edit could not be safely applied. It is retained for manual review.';
}

class _InlineAttachmentBodySyncPaused implements Exception {
  const _InlineAttachmentBodySyncPaused();

  @override
  String toString() =>
      'Automatic inline image sync is paused for this server version. '
      'The local note and upload task are retained.';
}

class _OutboxFailureClassification {
  const _OutboxFailureClassification._({
    required this.disposition,
    required this.failureCode,
    required this.failureKind,
    this.retryDelay,
  });

  const _OutboxFailureClassification.retry({
    required String failureCode,
    Duration? retryDelay,
  }) : this._(
         disposition: _OutboxFailureDisposition.retry,
         failureCode: failureCode,
         failureKind: 'retryable',
         retryDelay: retryDelay,
       );

  const _OutboxFailureClassification.quarantine({
    required String failureCode,
    required String failureKind,
  }) : this._(
         disposition: _OutboxFailureDisposition.quarantine,
         failureCode: failureCode,
         failureKind: failureKind,
       );

  final _OutboxFailureDisposition disposition;
  final String failureCode;
  final String failureKind;
  final Duration? retryDelay;
}

extension _RemoteSyncOutbox on RemoteSyncController {
  /// A server whose queue keeps the rules of the build before field intents;
  /// see [keepsGuardedMemoQueueRules].
  bool get _keepsGuardedQueueRules =>
      keepsGuardedMemoQueueRules(api.effectiveServerVersion);

  /// 0.31 and the calendar releases, whose queue kept the guarded rules
  /// until their text writes were released. What those rules protected
  /// besides text stays: a queued location, and a task an earlier build
  /// queued under them.
  bool get _hadGuardedQueueRules =>
      hadGuardedMemoQueueRules(api.effectiveServerVersion);

  bool get _protectsQueuedLocations =>
      _keepsGuardedQueueRules || _hadGuardedQueueRules;

  /// v0.31, and a server of no known family: a memo that only has records
  /// kept for review is checked against the server's history as before.
  bool get _prunesReviewHistory =>
      _protectsQueuedLocations &&
      parseMemoApiVersion(api.effectiveServerVersion)?.isCalendarTextPilot !=
          true;

  bool get _pausesInlineAttachmentSync =>
      pausesInlineAttachmentSync(api.effectiveServerVersion);

  /// The servers whose tasks send only intended fields.
  bool get _recordsFieldIntents => !_keepsGuardedQueueRules;

  /// Whether a memo stays unsynced while an update of it is queued, so that
  /// a pull cannot undo a field the server is still owed: every server of a
  /// known family. One of no known family keeps the rules it had.
  bool get _keepsMemoUnsyncedWhileUpdatesQueued =>
      _recordsFieldIntents || _hadGuardedQueueRules;

  /// Whether the update task of [payload] is sent by the guarded rules:
  /// where the queue keeps them, and on 0.31 and the calendar releases for
  /// a snapshot that names no intent format. Such a snapshot was queued
  /// under those rules, which never sent an audience the user had not
  /// changed and sent a body and a pin only as its flags said; read as a
  /// payload of the other families, every value it carries would be sent.
  bool _sendsByGuardedRules(Map<String, dynamic> payload) =>
      _keepsGuardedQueueRules ||
      (_hadGuardedQueueRules &&
          UpdateMemoOutboxPayload.isSnapshotWithoutFormat(payload));

  Future<void> _completeMemoOutboxTask(int id, String? syncedMemoUid) async {
    if (_keepsGuardedQueueRules) {
      // Pending includes attention/quarantined tasks, not just runnable ones.
      await _mutations.completeOutboxTask(id);
      if (syncedMemoUid != null &&
          !await db.hasPendingOutboxTaskForMemo(
            syncedMemoUid,
            includeReviewOnly: false,
          )) {
        await _mutations.updateMemoSyncState(syncedMemoUid, syncState: 0);
      }
      return;
    }
    // A queued update still owes the server a field of this memo; completing
    // that update is what marks the memo synced.
    if (syncedMemoUid != null &&
        !(_recordsFieldIntents &&
            await db.hasPendingOutboxTaskForMemo(
              syncedMemoUid,
              types: const {'update_memo'},
              includeReviewOnly: false,
            ))) {
      await _mutations.updateMemoSyncState(syncedMemoUid, syncState: 0);
    }
    await _mutations.completeOutboxTask(id);
  }

  /// The server acknowledged [fields] of the task [outboxId]. Tasks of the
  /// memo queued before it must not send their older values of those fields
  /// afterwards: no server family checks what a write replaces.
  ///
  /// The guarded families retire older bodies by their own rules.
  Future<void> _supersedeOlderIntents(
    int outboxId,
    String memoUid,
    Map<String, dynamic> payload,
    List<UpdateMemoField> fields,
  ) async {
    if (!_recordsFieldIntents || fields.isEmpty) return;
    await _mutations.supersedeOlderOutboxFieldIntents(
      outboxId,
      memoUid,
      delivered: UpdateMemoOutboxPayload.valuesOf(payload, fields),
      // A task an earlier build queued under the guarded rules is still
      // sent by them, and is left as that build wrote it.
      leaveEarlierBuildPayloads: _hadGuardedQueueRules,
    );
  }

  /// Records what a running task has left to send. Zero rows means the task
  /// was removed or reset meanwhile: a retry would resend what was sent.
  Future<void> _recordRemainingUpdate(
    int outboxId,
    Map<String, dynamic> remaining,
  ) async {
    final rewritten = await _mutations.rewriteRunningOutboxPayload(
      outboxId,
      remaining,
    );
    if (rewritten == 0) {
      LogManager.instance.warn(
        'RemoteSync outbox: update_memo_progress_not_recorded',
        context: <String, Object?>{'outboxId': outboxId},
      );
    }
  }

  Future<_OutboxProcessResult> _processOutbox() async {
    var processedCount = 0;
    var successCount = 0;
    var failedCount = 0;
    final typeCounts = <String, int>{};
    String? blockedType;
    String? blockedReason;
    while (true) {
      final headItems = await db.listOutboxPending(limit: 1);
      if (headItems.isEmpty) {
        final hasAttention = await db.countOutboxAttention() > 0;
        LogManager.instance.info(
          'RemoteSync outbox: summary',
          context: <String, Object?>{
            'processed': processedCount,
            'succeeded': successCount,
            'failed': failedCount,
            'blocked': false,
            'hasQuarantined': hasAttention,
            if (typeCounts.isNotEmpty) 'typeCounts': typeCounts,
          },
        );
        return _OutboxProcessResult(
          blocked: false,
          hasQuarantined: hasAttention,
        );
      }

      final head = headItems.first;
      final headId = head['id'] as int?;
      final headType = head['type'] as String?;
      final headState =
          (head['state'] as int?) ?? AppDatabase.outboxStatePending;
      final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final retryAtRaw = head['retry_at'];
      final retryAtMs = switch (retryAtRaw) {
        int v => v,
        num v => v.toInt(),
        String v => int.tryParse(v.trim()),
        _ => null,
      };
      if (headId == null || headType == null) continue;
      if (headState == AppDatabase.outboxStateRetry &&
          retryAtMs != null &&
          retryAtMs > nowMs) {
        blockedType = headType;
        blockedReason = 'retry_waiting';
        break;
      }
      if (headState == AppDatabase.outboxStateRunning) {
        await _mutations.recoverOutboxRunningTasks();
        continue;
      }

      final row = await _mutations.claimOutboxTaskById(headId, nowMs: nowMs);
      if (row == null) continue;
      final id = row['id'] as int?;
      final type = row['type'] as String?;
      final payloadRaw = row['payload'] as String?;
      final attemptsSoFar = (row['attempts'] as int?) ?? 0;
      if (id == null || type == null || payloadRaw == null) continue;

      Map<String, dynamic> payload;
      try {
        payload = (jsonDecode(payloadRaw) as Map).cast<String, dynamic>();
      } catch (e) {
        await _mutations.markOutboxQuarantined(
          id,
          error: 'Invalid payload: $e',
          failureCode: 'invalid_payload',
          failureKind: 'fatal_immediate',
        );
        processedCount++;
        failedCount++;
        typeCounts[type] = (typeCounts[type] ?? 0) + 1;
        LogManager.instance.warn(
          'RemoteSync outbox: invalid_payload',
          error: e,
          context: <String, Object?>{'id': id, 'type': type},
        );
        _maybeLogOutboxProgress(
          processedCount: processedCount,
          successCount: successCount,
          failedCount: failedCount,
          typeCounts: typeCounts,
          currentType: type,
        );
        syncQueueProgressTracker.updateCompletedTasks(
          successCount + failedCount,
        );
        continue;
      }

      processedCount++;
      typeCounts[type] = (typeCounts[type] ?? 0) + 1;
      final memoUid = _outboxMemoUid(type, payload);
      final shouldLogTaskDetail = _shouldLogOutboxTaskDetail(
        type: type,
        processedCount: processedCount,
      );
      if (shouldLogTaskDetail) {
        LogManager.instance.debug(
          'RemoteSync outbox: task_start',
          context: <String, Object?>{
            'id': id,
            'type': type,
            if (memoUid != null && memoUid.isNotEmpty) 'memoUid': memoUid,
          },
        );
      }

      var shouldStop = false;
      final isUploadTask = type == 'upload_attachment';
      final taskStartAt = DateTime.now();
      syncQueueProgressTracker.markTaskStarted(id);
      final suppressDeletedMemoTask =
          memoUid != null &&
          memoUid.isNotEmpty &&
          type != 'delete_memo' &&
          type != 'delete_attachment' &&
          await db.hasMemoDeleteMarker(memoUid);
      if (suppressDeletedMemoTask) {
        await _mutations.completeOutboxTask(id);
        successCount++;
        if (isUploadTask) {
          await syncQueueProgressTracker.markTaskCompleted(outboxId: id);
        }
        syncQueueProgressTracker.clearCurrentTask(outboxId: id);
        final elapsedMs = DateTime.now().difference(taskStartAt).inMilliseconds;
        LogManager.instance.info(
          'RemoteSync outbox: discard_deleted_memo_task',
          context: <String, Object?>{
            'id': id,
            'type': type,
            'memoUid': memoUid,
            'elapsedMs': elapsedMs,
          },
        );
        _maybeLogOutboxProgress(
          processedCount: processedCount,
          successCount: successCount,
          failedCount: failedCount,
          typeCounts: typeCounts,
          currentType: type,
        );
        syncQueueProgressTracker.updateCompletedTasks(
          successCount + failedCount,
        );
        continue;
      }
      try {
        switch (type) {
          case 'create_memo':
            final uid = await _handleCreateMemo(payload);
            final hasAttachments = payload['has_attachments'] as bool? ?? false;
            String? syncedMemoUid;
            if (uid != null && uid.isNotEmpty) {
              final hasFollowUpOutbox =
                  hasAttachments &&
                  await db.hasPendingOutboxTaskForMemo(
                    uid,
                    types: const {'upload_attachment', 'update_memo'},
                  );
              if (!hasFollowUpOutbox) {
                syncedMemoUid = uid;
              }
            }
            await _completeMemoOutboxTask(id, syncedMemoUid);
            break;
          case 'update_memo':
            final locationAcknowledged = await _handleUpdateMemo(
              payload,
              outboxId: id,
              wasQuarantined: row['quarantined_at'] != null,
            );
            final uid = payload['uid'] as String?;
            final hasPendingAttachments =
                payload['has_pending_attachments'] as bool? ?? false;
            await _mutations.completeOutboxTask(
              id,
              memoUpdateUid: hasPendingAttachments ? null : uid,
              // The user may have removed its uploads while it was sent.
              memoUpdateUidUnlessWaitingForUploads:
                  hasPendingAttachments && _recordsFieldIntents ? uid : null,
              locationAckUid: locationAcknowledged ? uid : null,
              protectPendingLocations: _protectsQueuedLocations,
              keepUnsyncedWhileUpdatesQueued:
                  _keepsMemoUnsyncedWhileUpdatesQueued,
            );
            break;
          case 'delete_memo':
            await _handleDeleteMemo(payload);
            final uid = payload['uid'] as String?;
            if (uid != null && uid.trim().isNotEmpty) {
              await _mutations.deleteMemoDeleteTombstone(uid);
            }
            await _mutations.completeOutboxTask(id);
            break;
          case 'upload_attachment':
            final outcome = await _handleUploadAttachment(
              payload,
              currentOutboxId: id,
            );
            final isFinalized = outcome == _UploadOutcome.finalized;
            final memoUid = payload['memo_uid'] as String?;
            final canMarkSynced =
                isFinalized && memoUid != null && memoUid.isNotEmpty;
            if (_recordsFieldIntents && memoUid != null && memoUid.isNotEmpty) {
              // An edit of the memo that left "synced" to its uploads stops
              // waiting once none is queued. In one step with that, this
              // upload leaves "synced" to an edit that is still queued.
              await _mutations.completeOutboxTask(
                id,
                uploadOfMemo: memoUid,
                uploadMarksMemoSynced: isFinalized,
                // The list is owed when a later upload is to write it. An
                // edit queued after this upload writes it with the memo's
                // text ([_UploadOutcome.listLeftToLaterEdit]): nothing is
                // owed then.
                uploadLeftAttachmentList:
                    outcome == _UploadOutcome.listLeftToLaterTask,
              );
            } else {
              await _completeMemoOutboxTask(id, canMarkSynced ? memoUid : null);
            }
            if (outcome == _UploadOutcome.listLeftToLaterEdit) {
              // The file is on the server, and the edit after it binds it:
              // no task sends this copy again.
              await _deleteUploadedCopyUnlessQueued(payload);
            }
            break;
          case 'delete_attachment':
            await _handleDeleteAttachment(payload);
            final memoUid = payload['memo_uid'] as String?;
            String? syncedMemoUid;
            if (memoUid != null && memoUid.isNotEmpty) {
              final pendingUploads = await _countPendingAttachmentUploads(
                memoUid,
              );
              if (pendingUploads <= 0) {
                syncedMemoUid = memoUid;
              }
            }
            await _completeMemoOutboxTask(id, syncedMemoUid);
            break;
          case 'submit_log_report':
            LogManager.instance.info(
              'RemoteSync outbox: submit_log_report_discarded',
              context: <String, Object?>{
                'id': id,
                'reason': 'feature_disabled',
              },
            );
            await _mutations.completeOutboxTask(id);
            break;
          default:
            throw StateError('Unknown op type: $type');
        }
        successCount++;
        final elapsedMs = DateTime.now().difference(taskStartAt).inMilliseconds;
        final isSlowTask =
            elapsedMs >=
            RemoteSyncController._slowOutboxTaskThreshold.inMilliseconds;
        if (shouldLogTaskDetail || isSlowTask) {
          LogManager.instance.debug(
            'RemoteSync outbox: task_done',
            context: <String, Object?>{
              'id': id,
              'type': type,
              if (memoUid != null && memoUid.isNotEmpty) 'memoUid': memoUid,
              'elapsedMs': elapsedMs,
              if (isSlowTask) 'slow': true,
            },
          );
        }
      } catch (e) {
        failedCount++;
        final elapsedMs = DateTime.now().difference(taskStartAt).inMilliseconds;
        final discardedMissingSourceUpload =
            type == 'upload_attachment' &&
            await _discardMissingSourceUploadTaskIfNeeded(
              outboxId: id,
              payload: payload,
              error: e,
              elapsedMs: elapsedMs,
            );
        if (!discardedMissingSourceUpload) {
          final memoError = e is DioException
              ? _summarizeHttpError(e)
              : SyncError(
                  code: SyncErrorCode.unknown,
                  retryable: false,
                  message: e.toString(),
                );
          final outboxError = e is DioException
              ? _detailHttpError(e)
              : e.toString();
          final classification = _classifyOutboxFailure(
            type: type,
            payload: payload,
            error: e,
            attemptsSoFar: attemptsSoFar,
            deniedByMemoSpace: await _deniedByMemoSpace(e, memoUid),
          );
          final transientNetworkError =
              classification.disposition == _OutboxFailureDisposition.retry;
          if (transientNetworkError) {
            final delay =
                classification.retryDelay ??
                _retryDelayForOutboxAttempt(attemptsSoFar);
            final retryAt =
                DateTime.now().toUtc().millisecondsSinceEpoch +
                delay.inMilliseconds;
            await _mutations.markOutboxRetryScheduled(
              id,
              error: outboxError,
              retryAtMs: retryAt,
            );
            blockedReason = 'retry_scheduled';
            if (memoUid != null && memoUid.isNotEmpty) {
              await _mutations.updateMemoSyncState(memoUid, syncState: 1);
            }
          } else {
            await _mutations.markOutboxQuarantined(
              id,
              error: outboxError,
              failureCode: classification.failureCode,
              failureKind: classification.failureKind,
              incrementAttempts: e is! _QueuedMemoBodyRetryUnverified,
            );
            final failedMemoUid = switch (type) {
              'create_memo' => payload['uid'] as String?,
              'update_memo' => payload['uid'] as String?,
              'upload_attachment' => payload['memo_uid'] as String?,
              'delete_attachment' => payload['memo_uid'] as String?,
              _ => null,
            };
            if (failedMemoUid != null && failedMemoUid.isNotEmpty) {
              final memoErrorMessage = _memoSyncErrorMessageForFailure(
                failureCode: classification.failureCode,
                fallbackMessage: memoError.message?.trim(),
                rawError: outboxError,
              );
              final syncError = SyncError(
                code: SyncErrorCode.unknown,
                retryable: false,
                message: memoErrorMessage,
                presentationKey: 'legacy.msg_sync_failed',
                presentationParams: {'type': type},
                cause: memoError,
              );
              await _mutations.updateMemoSyncState(
                failedMemoUid,
                syncState: 2,
                lastError: encodeSyncError(syncError),
              );
              if (e is! _InlineAttachmentBodySyncPaused &&
                  e is! _QueuedMemoPinIntentUnknown &&
                  // Everything but the pin arrived, as it did before a
                  // failed pin was noticed: later tasks are not held back.
                  e is! _QueuedPinNotWritten &&
                  e is! _QueuedMemoBodyRetryUnverified &&
                  e is! _QueuedLocationUnconfirmed &&
                  // A file the app does not send to this server yet is
                  // held by itself: the memo's text is still created and
                  // edited there.
                  !_isAttachmentWriteNotSentYet(type, e) &&
                  !_isFileRefusedByServerLimit(
                    type,
                    classification.failureCode,
                  ) &&
                  !payload.containsKey(
                    AppDatabase.outboxRecoveredLocationSourceKey,
                  )) {
                await _cascadeMemoQuarantine(
                  rootOutboxId: id,
                  memoUid: failedMemoUid,
                  failureKind: classification.failureKind,
                );
              }
            }
          }
          if (type == 'delete_memo' && memoUid != null && memoUid.isNotEmpty) {
            final currentState = await db.getMemoDeleteTombstoneState(memoUid);
            await _mutations.upsertMemoDeleteTombstone(
              memoUid: memoUid,
              state:
                  currentState ??
                  AppDatabase.memoDeleteTombstoneStatePendingRemoteDelete,
              lastError: outboxError,
            );
          }
          LogManager.instance.warn(
            'RemoteSync outbox: task_failed',
            error: e,
            context: <String, Object?>{
              'id': id,
              'type': type,
              if (memoUid != null && memoUid.isNotEmpty) 'memoUid': memoUid,
              'transientNetworkError': transientNetworkError,
              'failureCode': classification.failureCode,
              'elapsedMs': elapsedMs,
            },
          );
          if (classification.disposition == _OutboxFailureDisposition.retry) {
            blockedType = type;
            shouldStop = true;
          }
        }
      } finally {
        if (!shouldStop && isUploadTask) {
          await syncQueueProgressTracker.markTaskCompleted(outboxId: id);
        }
        syncQueueProgressTracker.clearCurrentTask(outboxId: id);
      }
      _maybeLogOutboxProgress(
        processedCount: processedCount,
        successCount: successCount,
        failedCount: failedCount,
        typeCounts: typeCounts,
        currentType: type,
      );
      syncQueueProgressTracker.updateCompletedTasks(successCount + failedCount);

      if (shouldStop) {
        blockedType = blockedType ?? type;
        break;
      }
    }
    final blockedOnType = blockedType;
    final hasAttention = await db.countOutboxAttention() > 0;
    LogManager.instance.info(
      'RemoteSync outbox: summary',
      context: <String, Object?>{
        'processed': processedCount,
        'succeeded': successCount,
        'failed': failedCount,
        'blocked': true,
        'hasQuarantined': hasAttention,
        'blockedOnType': blockedOnType,
        if (blockedReason != null) 'blockedReason': blockedReason,
        if (typeCounts.isNotEmpty) 'typeCounts': typeCounts,
      },
    );
    return _OutboxProcessResult(blocked: true, hasQuarantined: hasAttention);
  }

  Future<bool> _discardMissingSourceUploadTaskIfNeeded({
    required int outboxId,
    required Map<String, dynamic> payload,
    required Object error,
    required int elapsedMs,
  }) async {
    if (!_isMissingSourceUploadError(error)) {
      return false;
    }

    final memoUid = (payload['memo_uid'] as String? ?? '').trim();
    final attachmentUid = (payload['uid'] as String? ?? '').trim();
    final filePath = (payload['file_path'] as String? ?? '').trim();

    if (_recordsFieldIntents && memoUid.isNotEmpty) {
      await _mutations.deleteUploadOutbox(outboxId, memoUid: memoUid);
    } else {
      await _mutations.deleteOutbox(outboxId);
    }
    if (memoUid.isNotEmpty && attachmentUid.isNotEmpty) {
      await _mutations.removePendingAttachmentPlaceholder(
        memoUid: memoUid,
        attachmentUid: attachmentUid,
      );
    }
    if (filePath.isNotEmpty) {
      final stager = QueuedAttachmentStager();
      if (stager.isManagedPath(filePath)) {
        try {
          await stager.deleteManagedFile(filePath);
        } catch (_) {}
      }
    }
    if (memoUid.isNotEmpty) {
      // An edit kept only for review sends nothing; it counts where the
      // guarded families have always counted it.
      final hasMorePending = await db.hasPendingOutboxTaskForMemo(
        memoUid,
        includeReviewOnly: !_recordsFieldIntents,
      );
      await _mutations.updateMemoSyncState(
        memoUid,
        syncState: hasMorePending ? 1 : 0,
        lastError: null,
      );
    }
    LogManager.instance.warn(
      'RemoteSync outbox: discard_missing_source_upload',
      error: error,
      context: <String, Object?>{
        'id': outboxId,
        if (memoUid.isNotEmpty) 'memoUid': memoUid,
        if (attachmentUid.isNotEmpty) 'attachmentUid': attachmentUid,
        if (filePath.isNotEmpty) 'filePath': filePath,
        'elapsedMs': elapsedMs,
      },
    );
    return true;
  }

  bool _isMissingSourceUploadError(Object error) {
    if (error is FileSystemException) {
      return true;
    }
    final message = error.toString().toLowerCase();
    return message.contains('file not found');
  }

  Future<List<String>> _listCreateMemoAttachmentNames(String memoUid) async {
    final row = await db.getMemoByUid(memoUid);
    final raw = row?['attachments_json'];
    if (raw is! String || raw.trim().isEmpty) return const [];

    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final names = <String>{};
      for (final item in decoded) {
        if (item is! Map) continue;
        final map = item.cast<String, dynamic>();
        final name = (map['name'] as String? ?? '').trim();
        if (name.isEmpty) continue;
        final externalLink = (map['externalLink'] as String? ?? '').trim();
        if (_isAttachmentReadyForCreateMemo(
          name: name,
          externalLink: externalLink,
        )) {
          names.add(name);
        }
      }
      return names.toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  bool _isAttachmentReadyForCreateMemo({
    required String name,
    required String externalLink,
  }) {
    final normalizedName = name.trim();
    if (normalizedName.isEmpty) return false;
    final normalizedExternalLink = externalLink.trim().toLowerCase();
    if (normalizedName.startsWith('resources/')) {
      return true;
    }
    if (!normalizedName.startsWith('attachments/')) {
      return false;
    }
    if (normalizedExternalLink.isEmpty) return false;
    if (normalizedExternalLink.startsWith('file:')) return false;
    if (normalizedExternalLink.startsWith('content:')) return false;
    return true;
  }

  Future<String?> _handleCreateMemo(Map<String, dynamic> payload) async {
    final uid = payload['uid'] as String?;
    final rawContent = payload['content'] as String?;
    final payloadVisibility = payload['visibility'] as String? ?? 'PRIVATE';
    final payloadPinned = payload['pinned'] as bool? ?? false;
    final payloadCreateTime = _parsePayloadTime(
      payload['create_time'] ??
          payload['createTime'] ??
          payload['display_time'] ??
          payload['displayTime'],
    );
    final payloadDisplayTime = _parsePayloadTime(
      payload['display_time'] ?? payload['displayTime'],
    );
    final payloadResolvedDisplayTime = payloadDisplayTime ?? payloadCreateTime;
    final relationsRaw = payload['relations'];
    final relations = <Map<String, dynamic>>[];
    if (relationsRaw is List) {
      for (final item in relationsRaw) {
        if (item is Map) {
          relations.add(item.cast<String, dynamic>());
        }
      }
    }
    if (uid == null || uid.isEmpty || rawContent == null) {
      throw const FormatException('create_memo missing fields');
    }
    final localRow = await db.getMemoByUid(uid);
    final localMemo = localRow == null ? null : LocalMemo.fromDb(localRow);
    final effectiveRawContent = localMemo?.content ?? rawContent;
    await _checkPausedInlineDependency(
      memoUid: uid,
      content: effectiveRawContent,
      attachmentWork:
          api.supportsCreateMemoAttachmentsInCreateBody &&
          payload['has_attachments'] == true,
    );
    final effectiveVisibility = localMemo?.visibility ?? payloadVisibility;
    final effectivePinned = localMemo?.pinned ?? payloadPinned;
    final effectiveLocation =
        localMemo?.location ?? _parseLocationPayload(payload['location']);
    final effectiveCreateTime =
        localMemo?.createTime.toUtc() ?? payloadCreateTime;
    final effectiveDisplayTime =
        localMemo?.displayTime?.toUtc() ??
        payloadResolvedDisplayTime ??
        effectiveCreateTime;
    final content = await _rewriteThirdPartyShareInlineUrlsForRemote(
      memoUid: uid,
      content: effectiveRawContent,
    );
    final normalizedRelations = normalizeReferenceRelationPayloads(
      memoUid: uid,
      relations: relations,
    );
    final attachmentNames = await _listCreateMemoAttachmentNames(uid);
    final followUpDisplayTime = resolveCreateMemoFollowUpDisplayTime(
      supportsCreateMemoTimestampsInCreateBody:
          api.supportsCreateMemoTimestampsInCreateBody,
      createTime: effectiveCreateTime,
      displayTime: effectiveDisplayTime,
    );
    final followUpCreateTime = resolveCreateMemoFollowUpCreateTime(
      supportsCreateMemoTimestampsInCreateBody:
          api.supportsCreateMemoTimestampsInCreateBody,
      supportsMemoCreateTimeUpdate: api.supportsMemoCreateTimeUpdate,
      createTime: effectiveCreateTime,
    );
    try {
      final created = await api.createMemo(
        memoId: uid,
        content: content,
        visibility: effectiveVisibility,
        pinned: effectivePinned,
        location: effectiveLocation,
        createTime: api.supportsCreateMemoTimestampsInCreateBody
            ? effectiveCreateTime
            : null,
        displayTime: api.supportsCreateMemoTimestampsInCreateBody
            ? effectiveDisplayTime
            : null,
        attachmentNames: attachmentNames,
        relations: normalizedRelations,
      );
      final remoteUid = created.uid;
      final targetUid = remoteUid.isNotEmpty ? remoteUid : uid;
      if (remoteUid.isNotEmpty && remoteUid != uid) {
        await _mutations.renameMemoUidAndRewriteOutboxMemoUids(
          oldUid: uid,
          newUid: remoteUid,
        );
      }
      if (normalizedRelations.isNotEmpty &&
          !api.supportsCreateMemoRelationsInCreateBody) {
        await _applyMemoRelations(targetUid, normalizedRelations);
      } else if (normalizedRelations.isNotEmpty) {
        _notifyRelationsSynced(targetUid, normalizedRelations);
      }
      if (effectivePinned && api.setsPinAfterCreate) {
        await api.updateMemo(memoUid: targetUid, pinned: true);
      }
      if (followUpCreateTime != null || followUpDisplayTime != null) {
        try {
          await api.updateMemo(
            memoUid: targetUid,
            createTime: followUpCreateTime,
            displayTime: followUpDisplayTime,
          );
        } on DioException catch (e) {
          final status = e.response?.statusCode ?? 0;
          if (status != 400 && status != 404 && status != 405) {
            rethrow;
          }
        }
      }
      return targetUid;
    } on DioException catch (e) {
      final status = e.response?.statusCode ?? 0;
      if (status == 409) {
        // The id is taken. Nothing is written to the memo that has it until
        // it is known to be the one this task creates.
        switch (await _readMemoOfRefusedCreate(uid, {
          rawContent,
          effectiveRawContent,
          content,
        })) {
          case _MemoOfRefusedCreate.thisCreate:
            break;
          case _MemoOfRefusedCreate.anotherText:
            // The memo was deleted here and restored before the delete was
            // confirmed: the server still has it, and the edit queued
            // behind this create writes every field of it.
            if (payload[createMemoFullEditFollowsKey] == true) break;
            final edit = payload[createMemoEditIfMemoExistsKey];
            if (edit is! Map) throw const _CreateMeetsAnotherMemo();
            // This create stands for held edits of a memo the server had
            // lost; it has the memo again. The edits are sent as edits, as
            // a retry of them from the memo's card sends them.
            await _mutations.enqueueOutbox(
              type: 'update_memo',
              payload: edit.cast<String, dynamic>(),
            );
            return uid;
          case _MemoOfRefusedCreate.notThisUsers:
            throw const _CreateMeetsAnotherMemo();
        }
        if (effectivePinned && api.setsPinAfterCreate) {
          await api.updateMemo(memoUid: uid, pinned: true);
        }
        if (api.supportsMemoCreateTimeUpdate &&
            (effectiveCreateTime != null || effectiveDisplayTime != null)) {
          await api.updateMemo(
            memoUid: uid,
            createTime: effectiveCreateTime,
            displayTime: effectiveDisplayTime,
          );
        } else if (followUpDisplayTime != null) {
          try {
            await api.updateMemo(
              memoUid: uid,
              displayTime: followUpDisplayTime,
            );
          } on DioException catch (e) {
            final retryStatus = e.response?.statusCode ?? 0;
            if (retryStatus != 400 &&
                retryStatus != 404 &&
                retryStatus != 405) {
              rethrow;
            }
          }
        }
        if (attachmentNames.isNotEmpty) {
          await api.setMemoAttachments(
            memoUid: uid,
            attachmentNames: attachmentNames,
          );
        }
        if (normalizedRelations.isNotEmpty) {
          await _applyMemoRelations(uid, normalizedRelations);
        }
        return uid;
      }
      rethrow;
    }
  }

  /// Reads the memo the server has under [uid] after it refused to create
  /// one there. It is the memo of the refused create when its text is one
  /// of [texts] (what the task carries, what the device has now, what was
  /// sent) and, where the server names its author, the author is the
  /// signed-in user.
  Future<_MemoOfRefusedCreate> _readMemoOfRefusedCreate(
    String uid,
    Set<String> texts,
  ) async {
    final Memo memo;
    try {
      memo = await api.getMemo(memoUid: uid);
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      // Not readable by this user, or gone again: not a memo to write to.
      if (status == 403 || status == 404) {
        return _MemoOfRefusedCreate.notThisUsers;
      }
      rethrow;
    }
    final creator = memo.creator.trim();
    if (creator.isNotEmpty &&
        !_isCurrentUserName(creator) &&
        !await _isNameOfAuthenticatedUser(creator)) {
      return _MemoOfRefusedCreate.notThisUsers;
    }
    final stored = memo.content.trim();
    return texts.any((text) => text.trim() == stored)
        ? _MemoOfRefusedCreate.thisCreate
        : _MemoOfRefusedCreate.anotherText;
  }

  /// Whether the account the token signs in to is named [name] by the
  /// server: the name the device stored may be of an earlier release.
  Future<bool> _isNameOfAuthenticatedUser(String name) async {
    try {
      return (await api.getCurrentUser()).name.trim() == name;
    } on DioException {
      return false;
    }
  }

  DateTime? _parsePayloadTime(dynamic raw) {
    return parseMemoPayloadTime(raw);
  }

  MemoLocation? _parseLocationPayload(dynamic raw) {
    if (raw is Map) {
      return MemoLocation.fromJson(raw.cast<String, dynamic>());
    }
    return null;
  }

  Future<bool> _handleUpdateMemo(
    Map<String, dynamic> queuedPayload, {
    required int outboxId,
    required bool wasQuarantined,
  }) async {
    var payload = queuedPayload;
    final uid = payload[UpdateMemoOutboxPayload.uidKey] as String?;
    if (uid == null || uid.isEmpty) {
      throw const FormatException('update_memo missing uid');
    }
    if (payload.containsKey(AppDatabase.outboxRecoveredLocationSourceKey)) {
      await _handleRecoveredLocation(uid, payload);
      return false; // A recovery's logical order is its source, not its row ID.
    }
    final guarded = _sendsByGuardedRules(payload);
    final snapshotContent =
        payload[UpdateMemoOutboxPayload.contentKey] as String?;
    // Elsewhere only intended fields are sent; see [UpdateMemoOutboxPayload].
    final rawContent = guarded
        ? (payload[UpdateMemoOutboxPayload.contentChangedKey] == false
              ? null
              : snapshotContent)
        : (UpdateMemoOutboxPayload.intendsContent(payload)
              ? snapshotContent
              : null);
    if ((guarded || _hadGuardedQueueRules) &&
        wasQuarantined &&
        rawContent != null) {
      // An older build may have deleted a newer ACK without recording it:
      // on 0.31 and the calendar releases no build recorded it before text
      // writes were released there, whatever the format of the payload.
      // A mismatching snapshot cannot prove it still owns the current draft.
      // Do not infer order from remote timestamps or substitute another body.
      final local = await db.getMemoByUid(uid);
      if (local?['content'] != rawContent) {
        throw const _QueuedMemoBodyRetryUnverified();
      }
    }
    var pinned = payload[UpdateMemoOutboxPayload.pinnedKey] as bool?;
    await _checkPausedInlineDependency(
      memoUid: uid,
      content: rawContent,
      attachmentWork:
          payload[UpdateMemoOutboxPayload.hasPendingAttachmentsKey] == true ||
          payload[UpdateMemoOutboxPayload.syncAttachmentsKey] == true,
    );
    var content = rawContent == null
        ? null
        : await _rewriteThirdPartyShareInlineUrlsForRemote(
            memoUid: uid,
            content: rawContent,
          );
    final expectedVisibility = payload[UpdateMemoOutboxPayload.visibilityKey];
    final String? visibility;
    bool? remotePinned;
    // The memo as the server has it, read before a body is sent.
    ({String? content, DateTime? updateTime})? serverText;
    if (guarded) {
      final ({
        String visibility,
        bool? pinned,
        MemoLocation? location,
        String? content,
        DateTime? updateTime,
      })
      remote;
      try {
        remote = await api.readMemoFieldsForQueuedUpdate(memoUid: uid);
      } on FormatException {
        throw const _QueuedMemoVisibilityConflict();
      }
      serverText = (content: remote.content, updateTime: remote.updateTime);
      // The user changed the audience with this task: it is what the task
      // is to write, not what the server is expected to have. A memo in a
      // Space is still left alone.
      final changesAudience =
          expectedVisibility is String &&
          payload[UpdateMemoOutboxPayload.visibilityChangedKey] == true;
      if (changesAudience) {
        if (!const {
          'PRIVATE',
          'PROTECTED',
          'PUBLIC',
        }.contains(remote.visibility)) {
          throw const _QueuedMemoVisibilityConflict();
        }
        visibility = expectedVisibility;
      } else {
        // An unchanged local visibility is not proof of the current
        // audience.
        if (!allowsV031QueuedMemoUpdate(
          sendsContent: rawContent != null,
          expectedVisibility: expectedVisibility,
          remoteVisibility: remote.visibility,
        )) {
          throw const _QueuedMemoVisibilityConflict();
        }
        // GET/PATCH are not atomic. An audience the user did not change is
        // never part of the queued PATCH.
        visibility = null;
      }
      remotePinned = remote.pinned;
      if (payload[UpdateMemoOutboxPayload.pinnedChangedKey] == false) {
        pinned = null;
      } else if (snapshotContent != null &&
          pinned != null &&
          payload[UpdateMemoOutboxPayload.pinnedChangedKey] != true) {
        // An old mixed snapshot does not say if the user edited the pin.
        // If the value differs or cannot be read, retain the original task.
        if (remote.pinned != pinned) throw const _QueuedMemoPinIntentUnknown();
        pinned = null;
      }
    } else {
      visibility = UpdateMemoOutboxPayload.intendsVisibility(payload)
          ? expectedVisibility as String?
          : null;
      if (!UpdateMemoOutboxPayload.intendsPinned(payload)) pinned = null;
    }
    var updateTime = decodeMemoUpdateTimePayload(payload);
    if (content != null) {
      serverText ??= await _readServerTextBeforeBody(uid);
      if (serverText != null &&
          await _serverTextChangedSinceEdit(
            uid,
            outboxId: outboxId,
            payload: payload,
            sending: {rawContent!, content},
            server: serverText,
          )) {
        // Another device changed the text since this edit started: the
        // server keeps it, and the device's text becomes a memo of its own.
        payload = await _keepQueuedTextAsCopy(
          uid,
          outboxId: outboxId,
          payload: payload,
          serverContent: serverText.content!,
        );
        content = null;
      } else {
        updateTime = _editTimeNotBefore(updateTime, serverText?.updateTime);
      }
    }
    final state = payload[UpdateMemoOutboxPayload.stateKey] as String?;
    final hasLocation = payload.containsKey(
      UpdateMemoOutboxPayload.locationKey,
    );
    // A location is confirmed from the answer wherever it was before text
    // writes were released: this build changes nothing about locations.
    final verifyLocation = _protectsQueuedLocations && hasLocation;
    var sendLocation = hasLocation;
    MemoLocation? location;
    if (verifyLocation) {
      try {
        location = MemoLocation.decodeQueuedField(
          payload[UpdateMemoOutboxPayload.locationKey],
        );
      } on FormatException {
        // Never turn corrupt queued intent into a wire clear.
        if (content == null) throw const _QueuedLocationUnconfirmed();
        sendLocation = false;
      }
    } else if (hasLocation) {
      location = _parseLocationPayload(
        payload[UpdateMemoOutboxPayload.locationKey],
      );
    }
    final createTime = _parsePayloadTime(
      payload['create_time'] ?? payload['createTime'],
    );
    final displayTime = _parsePayloadTime(
      payload['display_time'] ?? payload['displayTime'],
    );
    if (createTime != null && !api.supportsMemoCreateTimeUpdate) {
      throw StateError(
        'Remote memo createTime update is unsupported by this server version',
      );
    }
    final syncAttachments =
        payload[UpdateMemoOutboxPayload.syncAttachmentsKey] as bool? ?? false;
    final hasPendingAttachments =
        payload[UpdateMemoOutboxPayload.hasPendingAttachmentsKey] as bool? ??
        false;
    final hasRelations = payload.containsKey(
      UpdateMemoOutboxPayload.relationsKey,
    );
    final relationsRaw = payload[UpdateMemoOutboxPayload.relationsKey];
    final relations = <Map<String, dynamic>>[];
    if (relationsRaw is List) {
      for (final item in relationsRaw) {
        if (item is Map) {
          relations.add(item.cast<String, dynamic>());
        }
      }
    }
    final writesMemo =
        content != null ||
        visibility != null ||
        pinned != null ||
        state != null ||
        createTime != null ||
        displayTime != null ||
        sendLocation;
    // On a server that takes a memo's text and its attachment list as one
    // change (0.31, the calendar releases), the list goes with the text:
    // the text may show an image the list binds, or stop showing one it
    // drops, and neither may go first.
    final syncsAttachmentsNow = syncAttachments && !hasPendingAttachments;
    final listWithMemo =
        writesMemo && syncsAttachmentsNow && api.updatesAttachmentsWithMemo;
    final attachmentNames = listWithMemo
        ? await _listAttachmentNamesToWrite(uid)
        : null;
    // The edit time only accompanies another field; it never sends a PATCH.
    Memo? updated;
    var locationAcknowledged = false;
    var locationUnconfirmed = false;
    // Some servers write the pin apart from the rest of the memo and report
    // the memo as written when only the pin was not.
    Object? pinNotWritten;
    final onPinnedNotWritten = _recordsFieldIntents
        ? (Object error) => pinNotWritten = error
        : null;
    if (!writesMemo) {
      // Nothing left to write to the memo itself.
    } else if (sendLocation) {
      updated = await api.updateMemo(
        memoUid: uid,
        content: content,
        visibility: visibility,
        pinned: pinned,
        state: state,
        createTime: createTime,
        displayTime: displayTime,
        updateTime: updateTime,
        location: location,
        attachmentNames: attachmentNames,
        onV031QueuedLocationAck: verifyLocation
            ? (ack) => locationAcknowledged = ack
            : null,
        onPinnedNotWritten: onPinnedNotWritten,
      );
      if (verifyLocation && content == null && !locationAcknowledged) {
        // Keep this task (and its pull protection) without blocking later edits.
        throw const _QueuedLocationUnconfirmed();
      }
      // With a body, the guarded rules keep an unconfirmed location with the
      // body's acknowledgement below. The other rules keep it with the task.
      locationUnconfirmed = !guarded && verifyLocation && !locationAcknowledged;
    } else {
      updated = await api.updateMemo(
        memoUid: uid,
        content: content,
        visibility: visibility,
        pinned: pinned,
        state: state,
        createTime: createTime,
        displayTime: displayTime,
        updateTime: updateTime,
        attachmentNames: attachmentNames,
        onPinnedNotWritten: onPinnedNotWritten,
      );
    }
    final pinWritten = pinned != null && pinNotWritten == null;
    // Only a task that says the user changed the pin keeps owing it. A
    // payload of an earlier build sends the pin with every other value,
    // changed or not, and completes as it always did. So does a task whose
    // pin request was not seen to fail: the server may have written it.
    final unwrittenPin =
        payload[UpdateMemoOutboxPayload.pinnedChangedKey] == true &&
            _pinRequestFailed(pinNotWritten)
        ? pinNotWritten
        : null;
    if (guarded && content != null) {
      // Record the body ACK even if a subsequent relation or attachment
      // operation fails. Completing the whole task is a separate decision.
      if (updated == null || updated.uid != uid || updated.content != content) {
        throw const FormatException('Queued memo body was not acknowledged');
      }
      await _mutations.acknowledgeOutboxMemoBody(
        outboxId,
        uid,
        acknowledgedContent: rawContent!,
        confirmedPinned: pinned == null ? remotePinned : updated.pinned,
        wrotePin: pinned != null && updated.pinned == pinned,
        locationAcknowledged: locationAcknowledged,
        pauseLocationRecovery: false,
      );
    } else if (_hadGuardedQueueRules && content != null && updated != null) {
      // An older body an earlier build queued under the guarded rules is
      // still sent by them and is not rewritten below: it is retired as
      // those rules retire it, so that it never replaces this body.
      await _mutations.acknowledgeOutboxMemoBody(
        outboxId,
        uid,
        acknowledgedContent: rawContent!,
        confirmedPinned: updated.pinned,
        wrotePin: pinWritten,
        locationAcknowledged: locationAcknowledged,
        pauseLocationRecovery: true,
        onlySnapshotsWithoutFormat: true,
      );
    }
    if (writesMemo) {
      // Before this task records its own progress: were the app to stop in
      // between, the task would be sent again and get here again.
      await _supersedeOlderIntents(outboxId, uid, payload, [
        if (content != null) UpdateMemoField.content,
        if (visibility != null) UpdateMemoField.visibility,
        if (pinWritten) UpdateMemoField.pinned,
        if (state != null) UpdateMemoField.state,
        if (createTime != null || displayTime != null)
          UpdateMemoField.createTime,
        if (updateTime != null) UpdateMemoField.updateTime,
        if (sendLocation && !locationUnconfirmed) UpdateMemoField.location,
      ]);
    }
    var remaining = payload;
    if (writesMemo &&
        (hasRelations ||
            syncsAttachmentsNow ||
            unwrittenPin != null ||
            locationUnconfirmed)) {
      // A retry after a later step fails must not resend acknowledged fields.
      remaining = UpdateMemoOutboxPayload.afterMemoWriteAcknowledged(
        payload,
        contentSent: content != null,
        visibilitySent: visibility != null,
        pinnedSent: pinned != null && unwrittenPin == null,
        pinnedOwed: unwrittenPin != null,
        locationSent: sendLocation,
        locationAcknowledged: !verifyLocation || locationAcknowledged,
      );
      if (guarded && !_keepsGuardedQueueRules) {
        // A task an earlier build queued under the guarded rules, on a
        // server whose queue records field intents now. What is left of it
        // names no intent format, so that a retry is sent by those rules
        // again.
        remaining.remove(UpdateMemoOutboxPayload.intentFormatKey);
      }
      await _recordRemainingUpdate(outboxId, remaining);
    }
    if (hasRelations) {
      await _applyMemoRelations(uid, relations);
      await _supersedeOlderIntents(outboxId, uid, payload, const [
        UpdateMemoField.relations,
      ]);
      if (syncsAttachmentsNow || unwrittenPin != null || locationUnconfirmed) {
        remaining = UpdateMemoOutboxPayload.afterRelationsAcknowledged(
          remaining,
        );
        await _recordRemainingUpdate(outboxId, remaining);
      }
    }
    if (syncsAttachmentsNow) {
      if (!listWithMemo) await _syncMemoAttachments(uid);
      await _supersedeOlderIntents(outboxId, uid, payload, const [
        UpdateMemoField.attachments,
      ]);
    }
    if (unwrittenPin != null || locationUnconfirmed) {
      // The task stays, owing the pin or the location and nothing else.
      if (syncsAttachmentsNow) {
        await _recordRemainingUpdate(
          outboxId,
          UpdateMemoOutboxPayload.afterAttachmentsAcknowledged(remaining),
        );
      }
      if (unwrittenPin != null) throw _QueuedPinNotWritten(unwrittenPin);
      throw const _QueuedLocationUnconfirmed();
    }
    return locationAcknowledged;
  }

  /// The text and edit time of the memo [uid] as the server has them, read
  /// before a queued body is sent; null when the read fails, and the body is
  /// then sent as it was before this read was made: the write itself says
  /// what went wrong.
  Future<({String? content, DateTime? updateTime})?> _readServerTextBeforeBody(
    String uid,
  ) async {
    try {
      final memo = await api.getMemo(memoUid: uid);
      return (content: memo.content, updateTime: memo.updateTime.toUtc());
    } catch (e) {
      LogManager.instance.debug(
        'RemoteSync outbox: read_before_body_failed',
        error: e,
        context: <String, Object?>{'memoUid': uid},
      );
      return null;
    }
  }

  /// Whether the text the server has for [uid] changed since the text the
  /// queued edit [payload] started from: it is none this device's queue
  /// knows of. Those are what this task sends ([sending]), the text it
  /// started from, and the texts of the memo's other tasks and the texts
  /// they started from (a held edit may never have reached the server).
  ///
  /// A task queued by an earlier build, or by a path that knows no such
  /// text, names no text it started from; so may an earlier task of the
  /// memo, whose own start this task's start then follows. The server's
  /// text then counts as changed only when the server also edited the memo
  /// after this device did, as a pull decides for a local edit.
  Future<bool> _serverTextChangedSinceEdit(
    String uid, {
    required int outboxId,
    required Map<String, dynamic> payload,
    required Set<String> sending,
    required ({String? content, DateTime? updateTime}) server,
  }) async {
    final serverContent = server.content?.trim();
    if (serverContent == null) return false;
    final known = <String>{for (final text in sending) text.trim()};
    if (known.contains(serverContent)) return false;
    final base = payload[UpdateMemoOutboxPayload.contentBeforeEditKey];
    var startKnown = base is String;
    if (base is String) {
      known
        ..add(base.trim())
        ..add(
          (await _rewriteThirdPartyShareInlineUrlsForRemote(
            memoUid: uid,
            content: base,
          )).trim(),
        );
    }
    for (final row in await db.listOutboxByMemoUid(uid)) {
      final id = row['id'];
      if (id == outboxId) continue;
      final raw = row['payload'];
      if (raw is! String) continue;
      final Object? other;
      try {
        other = jsonDecode(raw);
      } on FormatException {
        continue;
      }
      if (other is! Map) continue;
      for (final key in const [
        UpdateMemoOutboxPayload.contentKey,
        UpdateMemoOutboxPayload.contentBeforeEditKey,
      ]) {
        final text = other[key];
        if (text is String) known.add(text.trim());
      }
      if (row['type'] == 'update_memo' &&
          id is int &&
          id < outboxId &&
          other[UpdateMemoOutboxPayload.contentKey] is String &&
          other[UpdateMemoOutboxPayload.contentBeforeEditKey] is! String) {
        startKnown = false;
      }
    }
    if (known.contains(serverContent)) return false;
    if (startKnown) return true;
    final editedAt = decodeMemoUpdateTimePayload(payload);
    final serverEditedAt = server.updateTime;
    return editedAt != null &&
        serverEditedAt != null &&
        serverEditedAt.millisecondsSinceEpoch ~/ 1000 >
            editedAt.millisecondsSinceEpoch ~/ 1000;
  }

  /// Keeps the device's text of [uid] as a memo of its own, queued to be
  /// created, and stops every queued task of [uid] from sending a body, in
  /// one transaction. Returns what the running task [outboxId] still sends.
  Future<Map<String, dynamic>> _keepQueuedTextAsCopy(
    String uid, {
    required int outboxId,
    required Map<String, dynamic> payload,
    required String serverContent,
  }) async {
    final row = await db.getMemoByUid(uid);
    final local = row == null ? null : LocalMemo.fromDb(row);
    final content =
        local?.content ??
        payload[UpdateMemoOutboxPayload.contentKey] as String? ??
        '';
    final copyUid = generateUid();
    final createTimeSec = local == null
        ? DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000
        : local.createTime.toUtc().millisecondsSinceEpoch ~/ 1000;
    final displayTimeSec = local?.displayTime == null
        ? null
        : local!.displayTime!.toUtc().millisecondsSinceEpoch ~/ 1000;
    final visibility =
        local?.visibility ??
        payload[UpdateMemoOutboxPayload.visibilityKey] as String? ??
        'PRIVATE';
    // The copy's audience is one this app may set; a SPACE memo's copy is
    // the user's own.
    final copyVisibility =
        const {'PRIVATE', 'PROTECTED', 'PUBLIC'}.contains(visibility)
        ? visibility
        : 'PRIVATE';
    final createAllowed = await guardMemoContentForRemoteSync(
      db: db,
      enabled: true,
      memoUid: copyUid,
      content: content,
    );
    final remaining = await _mutations.keepQueuedMemoBodiesAsCopy(
      memoUid: uid,
      runningOutboxId: outboxId,
      serverContent: serverContent,
      copy: <String, dynamic>{
        'uid': copyUid,
        'content': content,
        'visibility': copyVisibility,
        'pinned': local?.pinned ?? false,
        'state': local?.state ?? 'NORMAL',
        'create_time': createTimeSec,
        'display_time': displayTimeSec,
        'update_time': local == null
            ? createTimeSec
            : local.updateTime.toUtc().millisecondsSinceEpoch ~/ 1000,
        'tags': local?.tags ?? extractTags(content),
        'attachments': [
          for (final attachment in local?.attachments ?? const <Attachment>[])
            attachment.toJson(),
        ],
        'location': local?.location?.toJson(),
        'relation_count': local?.relationCount ?? 0,
      },
      createPayload: createAllowed
          ? buildCreateMemoOutboxPayload(
              uid: copyUid,
              content: content,
              visibility: copyVisibility,
              pinned: local?.pinned ?? false,
              createTimeSec: createTimeSec,
              displayTimeSec: displayTimeSec,
              hasAttachments: false,
              location: local?.location,
            )
          : null,
      leaveEarlierBuildFlags: _protectsQueuedLocations,
    );
    _editConflictsCopied++;
    LogManager.instance.info(
      'RemoteSync outbox: edit_conflict_copied',
      context: <String, Object?>{
        'id': outboxId,
        'memoUid': uid,
        'copyUid': copyUid,
        'copyQueued': createAllowed,
      },
    );
    return remaining ??
        (Map<String, dynamic>.from(payload)
          ..[UpdateMemoOutboxPayload.contentChangedKey] = false);
  }

  /// The edit time to send with a body: never one older than the server's
  /// own edit time [serverEditedAt]. A queued edit made before another
  /// device's would otherwise set the memo's time back. Such an edit is
  /// sent with the time it is sent at, or just after the server's when this
  /// device's clock is behind.
  DateTime? _editTimeNotBefore(DateTime? editedAt, DateTime? serverEditedAt) {
    if (editedAt == null || serverEditedAt == null) return editedAt;
    final editedSec = editedAt.millisecondsSinceEpoch ~/ 1000;
    final serverSec = serverEditedAt.millisecondsSinceEpoch ~/ 1000;
    if (editedSec >= serverSec) return editedAt;
    final now = DateTime.now().toUtc();
    final justAfter = DateTime.fromMillisecondsSinceEpoch(
      (serverSec + 1) * 1000,
      isUtc: true,
    );
    return now.isAfter(justAfter) ? now : justAfter;
  }

  Future<void> _handleRecoveredLocation(
    String uid,
    Map<String, dynamic> payload,
  ) async {
    const sourceKey = AppDatabase.outboxRecoveredLocationSourceKey;
    const baselineKey = AppDatabase.outboxLocationBeforeEditKey;
    const keys = {'uid', 'visibility', 'location', sourceKey, baselineKey};
    final source = payload[sourceKey];
    if (!_protectsQueuedLocations ||
        source is! int ||
        source <= 0 ||
        payload.length != keys.length ||
        !payload.keys.every(keys.contains)) {
      throw const _RecoveredLocationNeedsReview();
    }
    try {
      final desired = MemoLocation.decodeQueuedField(payload['location']);
      final baseline = MemoLocation.decodeQueuedField(payload[baselineKey]);
      final remote = await api.readMemoFieldsForQueuedUpdate(
        memoUid: uid,
        includeLocation: true,
      );
      if (!allowsV031QueuedMemoUpdate(
        sendsContent:
            true, // Location data also requires a known, unchanged audience.
        expectedVisibility: payload['visibility'],
        remoteVisibility: remote.visibility,
      )) {
        throw const _RecoveredLocationNeedsReview();
      }
      final row = await db.getMemoByUid(uid);
      if (row == null ||
          row['visibility'] != payload['visibility'] ||
          !MemoLocation.sameValue(LocalMemo.fromDb(row).location, desired)) {
        throw const _RecoveredLocationNeedsReview();
      }
      if (MemoLocation.sameValue(remote.location, desired)) return;
      if (!MemoLocation.sameValue(remote.location, baseline)) {
        throw const _RecoveredLocationNeedsReview();
      }
      await api.patchV031QueuedMemoLocation(memoUid: uid, location: desired);
    } on FormatException {
      throw const _RecoveredLocationNeedsReview();
    }
  }

  Future<void> _checkPausedInlineDependency({
    required String memoUid,
    required String? content,
    required bool attachmentWork,
  }) async {
    if (!_pausesInlineAttachmentSync) return;
    final localUrls = content == null
        ? const <String>[]
        : extractShareInlineLocalImageUrls(content);
    final hasShareMarker =
        content != null && contentHasThirdPartyShareMarker(content);
    if (!attachmentWork && localUrls.isEmpty && !hasShareMarker) return;
    final uploads = await db.listOutboxByMemoUid(
      memoUid,
      types: const {'upload_attachment'},
      states: const {
        AppDatabase.outboxStatePending,
        AppDatabase.outboxStateRunning,
        AppDatabase.outboxStateRetry,
        AppDatabase.outboxStateError,
        AppDatabase.outboxStateQuarantined,
      },
    );
    for (final row in uploads) {
      final Object? decoded;
      try {
        decoded = jsonDecode(row['payload'] as String);
      } on FormatException {
        throw const _InlineAttachmentBodySyncPaused();
      }
      if (decoded is! Map<String, dynamic>) {
        throw const _InlineAttachmentBodySyncPaused();
      }
      if (!_isInlineUpload(decoded)) continue;
      final localUrl = decoded['share_inline_local_url'];
      // Historical attachment work has no per-upload dependency list.
      if (attachmentWork ||
          (localUrl is String && localUrls.contains(localUrl.trim())) ||
          ((localUrl is! String || localUrl.trim().isEmpty) &&
              (hasShareMarker || localUrls.isNotEmpty))) {
        throw const _InlineAttachmentBodySyncPaused();
      }
    }
  }

  Future<String> _rewriteThirdPartyShareInlineUrlsForRemote({
    required String memoUid,
    required String content,
  }) async {
    return _rewriteThirdPartyShareInlineUrlsForRemoteContent(
      controller: this,
      memoUid: memoUid,
      content: content,
    );
  }

  Future<void> _applyMemoRelations(
    String memoUid,
    List<Map<String, dynamic>> relations,
  ) async {
    final normalizedUid = _normalizeMemoUid(memoUid);
    if (normalizedUid.isEmpty) return;
    final patch = prepareReferenceRelationPatch(
      memoUid: normalizedUid,
      relations: relations,
    );
    if (!patch.shouldSync) {
      return;
    }

    await api.setMemoRelations(
      memoUid: normalizedUid,
      relations: patch.relations,
    );
    _notifyRelationsSynced(normalizedUid, patch.relations);
  }

  void _notifyRelationsSynced(
    String memoUid,
    List<Map<String, dynamic>> relations,
  ) {
    final uids = _collectRelationUids(memoUid: memoUid, relations: relations);
    if (uids.isEmpty) return;
    onRelationsSynced?.call(uids);
  }

  Set<String> _collectRelationUids({
    required String memoUid,
    required List<Map<String, dynamic>> relations,
  }) {
    final uids = <String>{};
    final normalized = _normalizeMemoUid(memoUid);
    if (normalized.isNotEmpty) {
      uids.add(normalized);
    }
    final normalizedRelations = normalizeReferenceRelationPayloads(
      memoUid: normalized,
      relations: relations,
    );
    for (final relation in normalizedRelations) {
      final relatedRaw = relation['relatedMemo'];
      final relatedName = relatedRaw is Map
          ? ((relatedRaw['name'] as String?) ?? '')
          : '';
      final relatedUid = _normalizeMemoUid(relatedName);
      if (relatedUid.isNotEmpty) {
        uids.add(relatedUid);
      }
    }
    return uids;
  }

  String _normalizeMemoUid(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('memos/')) {
      return trimmed.substring('memos/'.length);
    }
    return trimmed;
  }

  bool _shouldLogOutboxTaskDetail({
    required String type,
    required int processedCount,
  }) {
    if (!_isBulkOutboxTaskType(type)) {
      return true;
    }
    if (processedCount <= RemoteSyncController._bulkOutboxTaskLogHeadCount) {
      return true;
    }
    return processedCount % RemoteSyncController._bulkOutboxTaskLogEvery == 0;
  }

  bool _isBulkOutboxTaskType(String type) {
    return type == 'create_memo' || type == 'update_memo';
  }

  void _maybeLogOutboxProgress({
    required int processedCount,
    required int successCount,
    required int failedCount,
    required Map<String, int> typeCounts,
    required String currentType,
  }) {
    if (processedCount <= 0 ||
        processedCount % RemoteSyncController._outboxProgressLogEvery != 0) {
      return;
    }
    LogManager.instance.info(
      'RemoteSync outbox: progress',
      context: <String, Object?>{
        'processed': processedCount,
        'succeeded': successCount,
        'failed': failedCount,
        'currentType': currentType,
        if (typeCounts.isNotEmpty) 'typeCounts': typeCounts,
      },
    );
  }

  Duration _retryDelayForOutboxAttempt(int attemptsSoFar) {
    if (RemoteSyncController._retryBackoffSteps.isEmpty) {
      return const Duration(seconds: 5);
    }
    final normalizedAttempts = attemptsSoFar < 0 ? 0 : attemptsSoFar;
    final index =
        normalizedAttempts >= RemoteSyncController._retryBackoffSteps.length
        ? RemoteSyncController._retryBackoffSteps.length - 1
        : normalizedAttempts;
    return RemoteSyncController._retryBackoffSteps[index];
  }

  /// Whether the server refused [error]'s write because of the Space of the
  /// memo [memoUid]. A member who lost access is refused with a bare 403;
  /// only the memo's placement, which the device does not store, tells that
  /// refusal from any other.
  Future<bool> _deniedByMemoSpace(Object error, String? memoUid) async {
    if (memoSpaceWriteDenialOf(error) != null) return true;
    if (error is! DioException ||
        error.response?.statusCode != 403 ||
        !api.supportsSpaces ||
        memoUid == null ||
        memoUid.trim().isEmpty) {
      return false;
    }
    try {
      final memo = await api.getMemo(memoUid: memoUid.trim());
      return memoSpaceWriteDenialOf(error, memoSpace: memo.space) != null;
    } catch (_) {
      return false; // Not readable either: the refusal stays unexplained.
    }
  }

  _OutboxFailureClassification _classifyOutboxFailure({
    required String type,
    required Map<String, dynamic> payload,
    required Object error,
    required int attemptsSoFar,
    bool deniedByMemoSpace = false,
  }) {
    if (error is MemosWriteNotEnabledError) {
      // The app does not send this kind of write to the server yet. Asking
      // again changes nothing: the task is kept for the user, and the queue
      // goes on.
      return const _OutboxFailureClassification.quarantine(
        failureCode: AppDatabase.outboxFailureWriteNotEnabled,
        failureKind: 'remote_conflict',
      );
    }
    if (deniedByMemoSpace) {
      // The memo is in a Space the user may not write any more. The edit is
      // kept for the user to review; it is not sent again unasked.
      return const _OutboxFailureClassification.quarantine(
        failureCode: AppDatabase.outboxFailureSpaceWriteDenied,
        failureKind: 'remote_conflict',
      );
    }
    if (payload.containsKey(AppDatabase.outboxRecoveredLocationSourceKey)) {
      if (error is DioException) {
        final status = error.response?.statusCode;
        if (_isTransientOutboxNetworkError(error) ||
            status == 429 ||
            (status != null && status >= 500)) {
          return _OutboxFailureClassification.retry(
            failureCode: 'recovered_location_network_retryable',
            retryDelay: _retryDelayForOutboxAttempt(attemptsSoFar),
          );
        }
      }
      return const _OutboxFailureClassification.quarantine(
        failureCode: AppDatabase.outboxFailureRecoveredLocationReview,
        failureKind: 'remote_conflict',
      );
    }
    if (error is _QueuedLocationUnconfirmed) {
      return const _OutboxFailureClassification.quarantine(
        failureCode: 'unconfirmed_queued_memo_location',
        failureKind: 'remote_conflict',
      );
    }
    if (error is _QueuedMemoBodyRetryUnverified) {
      return const _OutboxFailureClassification.quarantine(
        failureCode: 'unverified_queued_memo_body_retry',
        failureKind: 'remote_conflict',
      );
    }
    if (error is _InlineAttachmentBodySyncPaused) {
      return _OutboxFailureClassification.quarantine(
        failureCode: type == 'upload_attachment'
            ? 'inline_attachment_body_sync_paused'
            : 'inline_attachment_dependency_pending',
        failureKind: 'fatal_immediate',
      );
    }
    if (error is _QueuedMemoPinIntentUnknown) {
      return const _OutboxFailureClassification.quarantine(
        failureCode: 'ambiguous_queued_pin_intent',
        failureKind: 'remote_conflict',
      );
    }
    if (error is _QueuedPinNotWritten) {
      // Kept for the user to retry. Sending it again unasked would add
      // requests to an edit that was complete before pins were tracked.
      final cause = error.cause;
      final status = cause is DioException ? cause.response?.statusCode : null;
      return status != null && status >= 400 && status < 500
          ? const _OutboxFailureClassification.quarantine(
              failureCode: 'http_client_fatal',
              failureKind: 'fatal_immediate',
            )
          : const _OutboxFailureClassification.quarantine(
              failureCode: 'unknown_non_retryable',
              failureKind: 'fatal_after_threshold',
            );
    }
    if (error is _QueuedMemoVisibilityConflict) {
      return const _OutboxFailureClassification.quarantine(
        failureCode: 'remote_memo_visibility_conflict',
        failureKind: 'remote_conflict',
      );
    }
    if (error is _CreateMeetsAnotherMemo) {
      // Asking again gets the same answer. The task and the local memo are
      // kept for the user to decide.
      return const _OutboxFailureClassification.quarantine(
        failureCode: AppDatabase.outboxFailureCreateConflict,
        failureKind: 'remote_conflict',
      );
    }
    if (error is UnconfirmedMemoCreateException) {
      // The server may or may not have stored the memo. It is not sent
      // again unasked: a retry is answered with 409 where it was stored,
      // and the memo found there is compared before anything is written.
      return const _OutboxFailureClassification.quarantine(
        failureCode: AppDatabase.outboxFailureCreateUnconfirmed,
        failureKind: 'fatal_immediate',
      );
    }
    if (error is FormatException) {
      return const _OutboxFailureClassification.quarantine(
        failureCode: 'invalid_payload',
        failureKind: 'fatal_immediate',
      );
    }
    if (looksLikeRemoteMemoTooLongError(error)) {
      return const _OutboxFailureClassification.quarantine(
        failureCode: 'content_too_long',
        failureKind: 'fatal_immediate',
      );
    }
    if (isMemosQuotaExceeded(error)) {
      // A usage limit of the server (26.10 and later), not a rate limit: it
      // does not lift with time. The task is kept for the user to retry
      // once space is freed or the limit raised, and the queue goes on.
      return const _OutboxFailureClassification.quarantine(
        failureCode: AppDatabase.outboxFailureQuotaExceeded,
        failureKind: 'remote_conflict',
      );
    }
    if (isMemosUploadSizeExceeded(error)) {
      // 0.31 refuses a file over its upload size limit with a bare 429: not
      // a rate limit, it does not lift with time. The upload is kept for
      // the user to retry once the limit is raised, and the queue goes on.
      return const _OutboxFailureClassification.quarantine(
        failureCode: AppDatabase.outboxFailureAttachmentTooLarge,
        failureKind: 'remote_conflict',
      );
    }
    if (error is DioException) {
      final status = error.response?.statusCode;
      if (_isTransientOutboxNetworkError(error) ||
          status == 429 ||
          (status != null && status >= 500)) {
        return _OutboxFailureClassification.retry(
          failureCode: status == 429 ? 'rate_limited' : 'network_retryable',
          retryDelay: _retryDelayForOutboxAttempt(attemptsSoFar),
        );
      }
      // A list naming a file the server lacks is refused with 404 too; the
      // memo itself is there.
      if (type == 'update_memo' &&
          status == 404 &&
          !isMemosAttachmentNotFound(error)) {
        return const _OutboxFailureClassification.quarantine(
          failureCode: 'remote_missing_memo',
          failureKind: 'fatal_immediate',
        );
      }
      if (status != null && status >= 400 && status < 500) {
        return const _OutboxFailureClassification.quarantine(
          failureCode: 'http_client_fatal',
          failureKind: 'fatal_immediate',
        );
      }
    }
    if (attemptsSoFar >= 2) {
      return const _OutboxFailureClassification.quarantine(
        failureCode: 'unknown_non_retryable',
        failureKind: 'fatal_after_threshold',
      );
    }
    return _OutboxFailureClassification.retry(
      failureCode: 'unknown_retryable',
      retryDelay: _retryDelayForOutboxAttempt(attemptsSoFar),
    );
  }

  String _memoSyncErrorMessageForFailure({
    required String failureCode,
    String? fallbackMessage,
    required String rawError,
  }) {
    final fallback = (fallbackMessage ?? '').trim();
    switch (failureCode) {
      case 'content_too_long':
        return buildRemoteMemoTooLongUserMessage(
          maxChars: tryParseRemoteMemoLengthLimit(
            '$rawError${fallback.isEmpty ? '' : ' | $fallback'}',
          ),
        );
      case 'remote_missing_memo':
        return 'memo not found on remote server';
      case 'blocked_by_quarantined_memo_root':
        return 'blocked by quarantined memo root task';
      case 'inline_attachment_dependency_pending':
        return 'Waiting for an inline attachment; the local draft is retained.';
      case 'invalid_payload':
        return 'invalid sync payload';
      default:
        if (fallback.isNotEmpty) {
          return fallback;
        }
        return rawError;
    }
  }

  /// Whether [error] is the app's own refusal to send the attachment task
  /// of [type] to this server ([MemosWriteNotEnabledError]): nothing was
  /// asked of the server, and nothing about the memo's other tasks depends
  /// on an answer.
  bool _isAttachmentWriteNotSentYet(String type, Object error) =>
      error is MemosWriteNotEnabledError &&
      (type == 'upload_attachment' || type == 'delete_attachment');

  /// Whether the upload task of [type] was held because the server takes
  /// no file that large, or none more for the account ([failureCode]). The
  /// file is held by itself, as one not sent yet is: the memo's text and
  /// the files that do upload are still written, since the attachment list
  /// leaves out a file that is not on the server (0.31 and later, which
  /// alone answer so).
  bool _isFileRefusedByServerLimit(String type, String failureCode) =>
      type == 'upload_attachment' &&
      (failureCode == AppDatabase.outboxFailureQuotaExceeded ||
          failureCode == AppDatabase.outboxFailureAttachmentTooLarge);

  Future<void> _cascadeMemoQuarantine({
    required int rootOutboxId,
    required String memoUid,
    required String failureKind,
  }) async {
    final normalizedUid = memoUid.trim();
    if (normalizedUid.isEmpty) return;
    final rows = await db.listOutboxByMemoUid(
      normalizedUid,
      types: const {
        'create_memo',
        'update_memo',
        'upload_attachment',
        'delete_attachment',
      },
      states: const {
        AppDatabase.outboxStatePending,
        AppDatabase.outboxStateRunning,
        AppDatabase.outboxStateRetry,
      },
    );
    for (final row in rows) {
      final id = row['id'] as int?;
      if (id == null || id <= rootOutboxId) continue;
      await _mutations.markOutboxQuarantined(
        id,
        error: 'Blocked by quarantined memo root task',
        failureCode: 'blocked_by_quarantined_memo_root',
        failureKind: failureKind,
        incrementAttempts: false,
      );
    }
  }

  String? _outboxMemoUid(String type, Map<String, dynamic> payload) {
    final uid = switch (type) {
      'create_memo' || 'update_memo' || 'delete_memo' => payload['uid'],
      'upload_attachment' || 'delete_attachment' => payload['memo_uid'],
      _ => null,
    };
    return uid is String ? uid : null;
  }

  Future<void> _handleDeleteMemo(Map<String, dynamic> payload) async {
    final uid = payload['uid'] as String?;
    final force = payload['force'] as bool? ?? false;
    if (uid == null || uid.isEmpty) {
      throw const FormatException('delete_memo missing uid');
    }
    try {
      await api.deleteMemo(memoUid: uid, force: force);
    } on DioException catch (e) {
      final status = e.response?.statusCode ?? 0;
      if (status == 404) return;
      rethrow;
    }
  }
}
