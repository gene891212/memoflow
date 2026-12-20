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
      if (controller._usesV031QueuedWriteProtection &&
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

  if (controller._usesV031QueuedWriteProtection &&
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
  if (controller._usesV031QueuedWriteProtection &&
      remainingLocalUrls.isNotEmpty) {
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

class _CalendarTextOnlyWritePaused implements Exception {
  const _CalendarTextOnlyWritePaused();

  @override
  String toString() =>
      'This draft is retained: only new private text notes sync on this server.';
}

bool _isExcludedCalendarWrite(String type, Map<String, dynamic> payload) {
  if (type != 'create_memo') return true;
  final content = payload['content'];
  return payload[calendarPrivateCreateKey] != true ||
      payload['visibility'] != 'PRIVATE' ||
      payload['pinned'] != false ||
      payload['has_attachments'] != false ||
      content is! String ||
      !isCalendarPrivateText(content) ||
      payload.keys.any(
        (key) => !const {
          calendarPrivateCreateKey,
          'uid',
          'content',
          'visibility',
          'pinned',
          'has_attachments',
          'create_time',
          'display_time',
        }.contains(key),
      );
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
  bool get _usesV031QueuedWriteProtection =>
      keepsGuardedMemoQueueRules(api.effectiveServerVersion);

  bool get _usesCalendarTextOnly =>
      parseMemoApiVersion(api.effectiveServerVersion)?.isCalendarTextPilot ==
      true;

  bool get _pausesLocationWrites =>
      isV031AndroidTextPilot(api.effectiveServerVersion);

  /// The families that send only intended fields and keep a memo unsynced
  /// while an update of it is queued. The guarded families keep the rules of
  /// the build before field intents.
  bool get _recordsFieldIntents => !_usesV031QueuedWriteProtection;

  Future<void> _completeMemoOutboxTask(int id, String? syncedMemoUid) async {
    if (_usesV031QueuedWriteProtection) {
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
        if (_usesCalendarTextOnly) {
          // Earlier versions may already have attempted this request. Never
          // infer write authority from a waiting retry or let it block pull.
          await _mutations.markOutboxQuarantined(
            headId,
            error: const _CalendarTextOnlyWritePaused().toString(),
            failureCode: AppDatabase.outboxFailureCalendarTextOnly,
            failureKind: 'remote_conflict',
          );
          continue;
        }
        if (_pausesLocationWrites &&
            await _pauseLocationTaskWaitingForRetry(headId, headType, head)) {
          continue;
        }
        blockedType = headType;
        blockedReason = 'retry_waiting';
        break;
      }
      if (headState == AppDatabase.outboxStateRunning) {
        if (_usesCalendarTextOnly) {
          await _holdCalendarOutboxTask(headId);
        } else {
          await _mutations.recoverOutboxRunningTasks();
        }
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
          !_usesCalendarTextOnly &&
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
        if (_usesCalendarTextOnly &&
            (_isExcludedCalendarWrite(type, payload) || attemptsSoFar != 0)) {
          throw const _CalendarTextOnlyWritePaused();
        }
        switch (type) {
          case 'create_memo':
            if (_usesCalendarTextOnly) {
              final uid = await _createCalendarPrivateText(
                id,
                payload['uid'] as String,
                payload['content'] as String,
              );
              await _mutations.completeOutboxTask(id, memoUpdateUid: uid);
              break;
            }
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
              protectPendingLocations: _usesV031QueuedWriteProtection,
              keepUnsyncedWhileUpdatesQueued: _recordsFieldIntents,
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
                uploadLeftAttachmentList:
                    outcome == _UploadOutcome.listLeftToLaterTask,
              );
            } else {
              await _completeMemoOutboxTask(id, canMarkSynced ? memoUid : null);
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
            !_usesCalendarTextOnly &&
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
              incrementAttempts:
                  !_usesCalendarTextOnly &&
                  e is! _QueuedMemoBodyRetryUnverified &&
                  e is! _V031AndroidLocationWritePaused,
            );
            final failedMemoUid = _usesCalendarTextOnly
                ? memoUid
                : switch (type) {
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
              if (e is! _CalendarTextOnlyWritePaused &&
                  e is! _InlineAttachmentBodySyncPaused &&
                  e is! _QueuedMemoPinIntentUnknown &&
                  // Everything but the pin arrived, as it did before a
                  // failed pin was noticed: later tasks are not held back.
                  e is! _QueuedPinNotWritten &&
                  e is! _QueuedMemoBodyRetryUnverified &&
                  e is! _QueuedLocationUnconfirmed &&
                  e is! _V031AndroidLocationWritePaused &&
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

  Future<bool> _pauseLocationTaskWaitingForRetry(
    int id,
    String type,
    Map<String, dynamic> row,
  ) async {
    if (type != 'create_memo' && type != 'update_memo') return false;
    Map<String, dynamic> payload;
    try {
      payload = (jsonDecode(row['payload'] as String) as Map)
          .cast<String, dynamic>();
    } on FormatException {
      return false;
    } on TypeError {
      return false;
    }
    final uid = payload['uid'];
    if (uid is! String || uid.isEmpty) return false;
    final shouldPause = type == 'create_memo'
        ? await _createHasPausedLocation(
            uid,
            payload,
            await db.getMemoByUid(uid),
          )
        : AppDatabase.hasQueuedOutboxLocationField(payload) &&
              !_couldBeLegacyLocationSnapshot(payload);
    if (!shouldPause) return false;
    await _mutations.markOutboxQuarantined(
      id,
      error: const _V031AndroidLocationWritePaused().toString(),
      failureCode: AppDatabase.outboxFailureAndroidLocationWritePaused,
      failureKind: 'remote_conflict',
      incrementAttempts: false,
    );
    return true;
  }

  Future<bool> _createHasPausedLocation(
    String uid,
    Map<String, dynamic> payload,
    Map<String, Object?>? localRow,
  ) async {
    // A create uses both the queued payload and the current local draft.
    // A later clear can leave the row empty but still own that draft body.
    if (AppDatabase.hasQueuedOutboxLocationField(payload) ||
        localRow?['location_placeholder'] != null ||
        localRow?['location_lat'] != null ||
        localRow?['location_lng'] != null) {
      return true;
    }
    final edits = await db.listOutboxByMemoUid(
      uid,
      types: const {'update_memo'},
    );
    return edits.any((edit) {
      final queued = (jsonDecode(edit['payload'] as String) as Map)
          .cast<String, dynamic>();
      return AppDatabase.hasQueuedOutboxLocationField(queued);
    });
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
    if (_pausesLocationWrites &&
        await _createHasPausedLocation(uid, payload, localRow)) {
      throw const _V031AndroidLocationWritePaused();
    }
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
    final effectiveLocation = _pausesLocationWrites
        ? null
        : localMemo?.location ?? _parseLocationPayload(payload['location']);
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

  Future<void> _holdCalendarOutboxTask(int id) =>
      _mutations.markOutboxQuarantined(
        id,
        error: const _CalendarTextOnlyWritePaused().toString(),
        failureCode: AppDatabase.outboxFailureCalendarTextOnly,
        failureKind: 'remote_conflict',
      );

  Future<String> _createCalendarPrivateText(
    int outboxId,
    String uid,
    String content,
  ) async {
    if (await db.hasMemoDeleteMarker(uid)) {
      throw const _CalendarTextOnlyWritePaused();
    }
    final row = await db.getMemoByUid(uid);
    final local = row == null ? null : LocalMemo.fromDb(row);
    if (local == null ||
        row!['sync_state'] != 1 ||
        local.content != content ||
        local.visibility != 'PRIVATE' ||
        local.state != 'NORMAL' ||
        local.pinned ||
        local.location != null ||
        local.attachments.isNotEmpty ||
        local.relationCount != 0) {
      throw const _CalendarTextOnlyWritePaused();
    }
    // Store the attempted state before the one POST. A process exit before
    // ACK leaves the original payload held, not eligible for automatic replay.
    await _holdCalendarOutboxTask(outboxId);
    if (_isDisposed) throw const _CalendarTextOnlyWritePaused();
    try {
      final created = await api.createMemo(
        memoId: uid,
        content: content,
        visibility: 'PRIVATE',
        pinned: false,
      );
      if (created.uid != uid ||
          created.visibility != 'PRIVATE' ||
          created.creator != currentUserName ||
          created.content != content) {
        throw const _CalendarTextOnlyWritePaused();
      }
      return uid;
    } on DioException {
      throw const _CalendarTextOnlyWritePaused();
    } on FormatException {
      throw const _CalendarTextOnlyWritePaused();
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
    Map<String, dynamic> payload, {
    required int outboxId,
    required bool wasQuarantined,
  }) async {
    final uid = payload[UpdateMemoOutboxPayload.uidKey] as String?;
    if (uid == null || uid.isEmpty) {
      throw const FormatException('update_memo missing uid');
    }
    final pausedLocationField =
        _pausesLocationWrites &&
        AppDatabase.hasQueuedOutboxLocationField(payload);
    if (pausedLocationField && !_couldBeLegacyLocationSnapshot(payload)) {
      throw const _V031AndroidLocationWritePaused();
    }
    if (payload.containsKey(AppDatabase.outboxRecoveredLocationSourceKey)) {
      await _handleRecoveredLocation(uid, payload);
      return false; // A recovery's logical order is its source, not its row ID.
    }
    final snapshotContent =
        payload[UpdateMemoOutboxPayload.contentKey] as String?;
    // Elsewhere only intended fields are sent; see [UpdateMemoOutboxPayload].
    final rawContent = _usesV031QueuedWriteProtection
        ? (payload[UpdateMemoOutboxPayload.contentChangedKey] == false
              ? null
              : snapshotContent)
        : (UpdateMemoOutboxPayload.intendsContent(payload)
              ? snapshotContent
              : null);
    if (_usesV031QueuedWriteProtection &&
        wasQuarantined &&
        rawContent != null) {
      // An older build may have deleted a newer ACK without recording it.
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
    final content = rawContent == null
        ? null
        : await _rewriteThirdPartyShareInlineUrlsForRemote(
            memoUid: uid,
            content: rawContent,
          );
    final expectedVisibility = payload[UpdateMemoOutboxPayload.visibilityKey];
    final String? visibility;
    bool? remotePinned;
    if (_usesV031QueuedWriteProtection) {
      final ({String visibility, bool? pinned, MemoLocation? location}) remote;
      try {
        remote = await api.readMemoFieldsForQueuedUpdate(
          memoUid: uid,
          includeLocation: pausedLocationField,
        );
        if (pausedLocationField) {
          final snapshot = MemoLocation.decodeQueuedField(
            payload[UpdateMemoOutboxPayload.locationKey],
          );
          if (!MemoLocation.sameValue(snapshot, remote.location)) {
            throw const _V031AndroidLocationWritePaused();
          }
        }
      } on FormatException {
        if (pausedLocationField) throw const _V031AndroidLocationWritePaused();
        throw const _QueuedMemoVisibilityConflict();
      }
      // An unchanged local visibility is not proof of the current audience.
      if (!allowsV031QueuedMemoUpdate(
        sendsContent: rawContent != null,
        expectedVisibility: expectedVisibility,
        remoteVisibility: remote.visibility,
      )) {
        throw const _QueuedMemoVisibilityConflict();
      }
      // GET/PATCH are not atomic. Never include visibility in the queued PATCH.
      visibility = null;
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
    final state = payload[UpdateMemoOutboxPayload.stateKey] as String?;
    final hasLocation =
        !_pausesLocationWrites &&
        payload.containsKey(UpdateMemoOutboxPayload.locationKey);
    final verifyLocation = _usesV031QueuedWriteProtection && hasLocation;
    var sendLocation = hasLocation;
    MemoLocation? location;
    if (verifyLocation) {
      try {
        location = MemoLocation.decodeQueuedField(
          payload[UpdateMemoOutboxPayload.locationKey],
        );
      } on FormatException {
        // Never turn corrupt queued intent into a wire clear.
        if (rawContent == null) throw const _QueuedLocationUnconfirmed();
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
    final updateTime = decodeMemoUpdateTimePayload(payload);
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
    // The edit time only accompanies another field; it never sends a PATCH.
    Memo? updated;
    var locationAcknowledged = false;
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
        onV031QueuedLocationAck: verifyLocation
            ? (ack) => locationAcknowledged = ack
            : null,
        onPinnedNotWritten: onPinnedNotWritten,
      );
      if (verifyLocation && rawContent == null && !locationAcknowledged) {
        // Keep this task (and its pull protection) without blocking later edits.
        throw const _QueuedLocationUnconfirmed();
      }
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
    if (_usesV031QueuedWriteProtection && rawContent != null) {
      // Record the body ACK even if a subsequent relation or attachment
      // operation fails. Completing the whole task is a separate decision.
      if (updated == null || updated.uid != uid || updated.content != content) {
        throw const FormatException('Queued memo body was not acknowledged');
      }
      await _mutations.acknowledgeOutboxMemoBody(
        outboxId,
        uid,
        acknowledgedContent: rawContent,
        confirmedPinned: pinned == null ? remotePinned : updated.pinned,
        wrotePin: pinned != null && updated.pinned == pinned,
        locationAcknowledged: locationAcknowledged,
        pauseLocationRecovery: _pausesLocationWrites,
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
        if (sendLocation) UpdateMemoField.location,
      ]);
    }
    final syncsAttachmentsNow = syncAttachments && !hasPendingAttachments;
    var remaining = payload;
    if (writesMemo &&
        (hasRelations || syncsAttachmentsNow || unwrittenPin != null) &&
        !(_pausesLocationWrites &&
            AppDatabase.hasQueuedOutboxLocationField(payload))) {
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
      await _recordRemainingUpdate(outboxId, remaining);
    }
    if (hasRelations) {
      await _applyMemoRelations(uid, relations);
      await _supersedeOlderIntents(outboxId, uid, payload, const [
        UpdateMemoField.relations,
      ]);
      if (syncsAttachmentsNow || unwrittenPin != null) {
        remaining = UpdateMemoOutboxPayload.afterRelationsAcknowledged(
          remaining,
        );
        await _recordRemainingUpdate(outboxId, remaining);
      }
    }
    if (syncsAttachmentsNow) {
      await _syncMemoAttachments(uid);
      await _supersedeOlderIntents(outboxId, uid, payload, const [
        UpdateMemoField.attachments,
      ]);
    }
    if (unwrittenPin != null) {
      // The task stays, owing the pin and nothing else.
      if (syncsAttachmentsNow) {
        await _recordRemainingUpdate(
          outboxId,
          UpdateMemoOutboxPayload.afterAttachmentsAcknowledged(remaining),
        );
      }
      throw _QueuedPinNotWritten(unwrittenPin);
    }
    return locationAcknowledged;
  }

  Future<void> _handleRecoveredLocation(
    String uid,
    Map<String, dynamic> payload,
  ) async {
    const sourceKey = AppDatabase.outboxRecoveredLocationSourceKey;
    const baselineKey = AppDatabase.outboxLocationBeforeEditKey;
    const keys = {'uid', 'visibility', 'location', sourceKey, baselineKey};
    final source = payload[sourceKey];
    if (!_usesV031QueuedWriteProtection ||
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
    if (!_usesV031QueuedWriteProtection) return;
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

  _OutboxFailureClassification _classifyOutboxFailure({
    required String type,
    required Map<String, dynamic> payload,
    required Object error,
    required int attemptsSoFar,
  }) {
    if (error is _CalendarTextOnlyWritePaused) {
      return const _OutboxFailureClassification.quarantine(
        failureCode: AppDatabase.outboxFailureCalendarTextOnly,
        failureKind: 'remote_conflict',
      );
    }
    if (error is _V031AndroidLocationWritePaused) {
      return const _OutboxFailureClassification.quarantine(
        failureCode: AppDatabase.outboxFailureAndroidLocationWritePaused,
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
      if (type == 'update_memo' && status == 404) {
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
