import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/memo_relations.dart';
import '../../core/tags.dart';
import '../../application/sync/sync_error.dart';
import '../../data/api/memo_api_version.dart';
import '../../data/api/memos_pilot_writes.dart';
import '../../data/db/app_database.dart';
import '../../data/db/update_memo_outbox_payload.dart';
import '../../data/models/attachment.dart';
import '../../data/models/local_memo.dart';
import '../../data/models/memo.dart';
import '../../data/models/memo_clip_card_metadata.dart';
import '../../data/models/memo_location.dart';
import '../../data/models/memo_relation.dart';
import '../../features/share/share_clip_models.dart';
import '../attachments/queued_attachment_stager_provider.dart';
import '../system/database_provider.dart';
import '../system/reminder_scheduler.dart';
import '../system/session_provider.dart';
import 'create_memo_outbox_enqueue.dart';
import 'create_memo_outbox_payload.dart';
import 'memo_composer_state.dart';
import 'memo_queue_rules.dart';
import 'memo_sync_constraints.dart';
import 'memo_timeline_provider.dart';
import 'memos_update_time_payload.dart';

final memoMutationServiceProvider = Provider<MemoMutationService>((ref) {
  return MemoMutationService(ref: ref, db: ref.watch(databaseProvider));
});

class MemoMutationService {
  MemoMutationService({required Ref ref, required this.db}) : _ref = ref;

  final Ref _ref;
  final AppDatabase db;

  /// The version the session routes the current account with, or null when
  /// there is no account or no route.
  String? get _routedServerVersion {
    final account = _ref.read(appSessionProvider).valueOrNull?.currentAccount;
    if (account == null) return null;
    try {
      return _ref
          .read(appSessionProvider.notifier)
          .resolveEffectiveServerVersionForAccount(account: account);
    } on FormatException {
      return null;
    }
  }

  /// Whether the app sends attachment writes to the current account's
  /// server. Without an account nothing is sent, and nothing is held back.
  bool get _sendsAttachmentWrites {
    final version = _routedServerVersion;
    return version == null ||
        releasedAppSendsMemoWrite(version, MemosPilotWrite.attachments);
  }

  /// Refuses a save that needs a write the app does not send to the current
  /// account's server yet, before anything is stored or staged: such a memo
  /// could not leave the device. A memo's text, audience, pin, state and time are
  /// never refused here.
  void ensureMemoExtrasAreSent({
    required bool attachmentWork,
    required bool relationWork,
  }) {
    final version = _routedServerVersion;
    if (version == null) return;
    if (attachmentWork &&
        !releasedAppSendsMemoWrite(version, MemosPilotWrite.attachments)) {
      throw MemoWriteNotAvailableError(
        write: MemoWriteNotAvailable.attachments,
        serverVersion: version,
      );
    }
    if (relationWork &&
        !releasedAppSendsMemoWrite(version, MemosPilotWrite.relations)) {
      throw MemoWriteNotAvailableError(
        write: MemoWriteNotAvailable.relations,
        serverVersion: version,
      );
    }
  }

  /// Whether the account's server takes edits of SPACE memos from the app.
  bool get _spaceMemosEditable => appEditsSpaceMemos(_routedServerVersion);

  Future<void> _ensureMemoEditable(
    LocalMemo memo, {
    SpaceMemoChange change = SpaceMemoChange.edit,
  }) async {
    final editable = _spaceMemosEditable;
    ensureMemoVisibilityEditable(
      memo.visibility,
      change: change,
      spaceMemosEditable: editable,
    );
    // The memo's visibility may have changed on sync since the UI opened it.
    final current = await db.getMemoByUid(memo.uid);
    ensureMemoVisibilityEditable(
      current?['visibility'] as String?,
      change: change,
      spaceMemosEditable: editable,
    );
  }

  Future<void> createQuickInputMemo({
    required String uid,
    required String content,
    required String visibility,
    required int nowSec,
    required List<String> tags,
  }) async {
    final db = this.db;
    final allowed = await guardMemoContentForCurrentSyncTarget(
      read: _ref.read,
      db: db,
      memoUid: uid,
      content: content,
    );
    // The memo and its create task are stored in one transaction.
    await db.upsertMemo(
      uid: uid,
      content: content,
      visibility: visibility,
      pinned: false,
      state: 'NORMAL',
      createTimeSec: nowSec,
      updateTimeSec: nowSec,
      tags: tags,
      attachments: const <Map<String, dynamic>>[],
      location: null,
      relationCount: 0,
      syncState: 1,
      outboxItems: [
        if (allowed)
          {
            'type': 'create_memo',
            'payload': buildCreateMemoOutboxPayload(
              uid: uid,
              content: content,
              visibility: visibility,
              pinned: false,
              createTimeSec: nowSec,
              hasAttachments: false,
            ),
          },
      ],
    );
  }

  Future<void> upsertMemoClipCardMetadata(MemoClipCardMetadata metadata) {
    return db.upsertMemoClipCard(metadata);
  }

  Future<int> retryOutboxErrors({required String memoUid}) async {
    return db.retryOutboxErrors(memoUid: memoUid);
  }

  Future<int> retryOutboxErrorsFromCard({required String memoUid}) async {
    // A card has a memo UID, not the ID of the task the user wants to retry.
    // Zero directs the caller to the existing task picker without requeueing.
    if (requiresItemScopedOutboxRetry(_ref)) return 0;
    // So does a task an earlier build queued under the guarded rules: a
    // retry of the whole memo would rebuild it from the local memo.
    for (final row in await db.listOutboxByMemoUid(memoUid)) {
      if (isUpdateQueuedUnderGuardedRules(_ref, row)) return 0;
    }
    return retryOutboxErrors(memoUid: memoUid);
  }

  Future<void> retryOutboxItem({required int outboxId}) async {
    await db.retryOutboxItem(outboxId);
  }

  Future<void> deleteMemoAfterRecycleBinMove(LocalMemo memo) async {
    await _ensureMemoEditable(memo, change: SpaceMemoChange.delete);
    final memoUid = memo.uid.trim();
    if (memoUid.isEmpty) return;

    final db = this.db;
    final shouldCleanupCreateDraftAttachments = await db
        .hasPendingOutboxTaskForMemo(memoUid, types: const {'create_memo'});
    final draftAttachmentNames = shouldCleanupCreateDraftAttachments
        ? memo.attachments
              .map((attachment) => attachment.name.trim())
              .where((name) => name.isNotEmpty)
              .toList(growable: false)
        : const <String>[];

    await db.deleteMemoAfterRecycleBinMove(
      memoUid: memoUid,
      draftAttachmentNames: draftAttachmentNames,
    );
    await _ref.read(reminderSchedulerProvider).rescheduleAll();
  }

  Future<void> deleteMemoSyncTasksPreservingLocalOnly({
    required String memoUid,
    Map<String, dynamic>? existingRow,
  }) async {
    final db = this.db;
    final normalizedUid = memoUid.trim();
    if (normalizedUid.isEmpty) return;
    await db.deleteOutboxForMemo(normalizedUid);
    await _preserveMemoAsLocalOnly(db, normalizedUid, existingRow: existingRow);
  }

  Future<void> deleteSyncQueueItem({
    required int outboxId,
    String? memoUid,
    String? attachmentUid,
    bool keepDeleteTombstoneLocalOnly = false,
  }) async {
    final db = this.db;
    final normalizedUid = memoUid?.trim();
    if (normalizedUid != null &&
        normalizedUid.isNotEmpty &&
        keepDeleteTombstoneLocalOnly) {
      await db.upsertMemoDeleteTombstone(
        memoUid: normalizedUid,
        state: AppDatabase.memoDeleteTombstoneStateLocalOnly,
      );
    }

    // Deleting a task gives up what it had not delivered. When no task of
    // the memo remains, the memo is marked synced below and the next pull
    // adopts the server's version.
    if (_recordsFieldIntents &&
        normalizedUid != null &&
        normalizedUid.isNotEmpty &&
        !await _hasUpdateQueuedUnderGuardedRules(normalizedUid)) {
      await db.deleteOutboxItemsKeepingLaterSnapshots(
        memoUid: normalizedUid,
        ids: [outboxId],
      );
    } else {
      await db.deleteOutbox(outboxId);
    }

    final normalizedAttachmentUid = attachmentUid?.trim();
    if (normalizedUid != null &&
        normalizedUid.isNotEmpty &&
        normalizedAttachmentUid != null &&
        normalizedAttachmentUid.isNotEmpty) {
      await db.removePendingAttachmentPlaceholder(
        memoUid: normalizedUid,
        attachmentUid: normalizedAttachmentUid,
      );
    }

    if (normalizedUid != null && normalizedUid.isNotEmpty) {
      await _clearMemoSyncErrorIfIdle(db, normalizedUid);
    }
  }

  Future<bool> rebuildMemoSyncQueue({
    required LocalMemo memo,
    required List<int> attentionIds,
    required bool hasActiveItems,
    required String rootType,
    required List<Map<String, dynamic>> uploadPayloads,
    required List<Map<String, dynamic>> deletePayloads,
    required List<Map<String, dynamic>> relations,
    required bool shouldSyncAttachments,
  }) async {
    final db = this.db;
    // Where attachment writes are not sent, a rebuilt edit must not ask for
    // the attachment list to be written: the memo's files on the server are
    // left as they are, and the rest of the edit goes through.
    final syncsAttachments = shouldSyncAttachments && _sendsAttachmentWrites;

    if (hasActiveItems) {
      // The tasks still queued replace the failed ones.
      if (_recordsFieldIntents &&
          !await _hasUpdateQueuedUnderGuardedRules(memo.uid)) {
        await db.deleteOutboxItemsKeepingLaterSnapshots(
          memoUid: memo.uid,
          ids: attentionIds,
        );
      } else {
        await db.deleteOutboxItems(attentionIds);
      }
      await db.updateMemoSyncState(memo.uid, syncState: 1, lastError: null);
      return true;
    }

    if (rootType == 'create_memo') {
      await enqueueCreateMemoWithAttachmentUploads(
        read: _ref.read,
        createPayload: buildCreateMemoOutboxPayload(
          uid: memo.uid,
          content: memo.content,
          visibility: memo.visibility,
          pinned: memo.pinned,
          createTimeSec: memo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
          displayTimeSec: memo.displayTime == null
              ? null
              : memo.displayTime!.toUtc().millisecondsSinceEpoch ~/ 1000,
          hasAttachments: memo.attachments.isNotEmpty,
          location: memo.location,
          relations: relations,
          editIfMemoExists: await _editIfMemoExists(
            memo,
            attentionIds,
            relations: relations,
            syncsAttachments: syncsAttachments,
            hasPendingAttachments: uploadPayloads.isNotEmpty,
          ),
        ),
        attachmentPayloads: uploadPayloads,
        enqueueOutboxBatch: (items) => db.enqueueOutboxBatch(items: items),
      );
      if (deletePayloads.isNotEmpty) {
        await db.enqueueOutboxBatch(
          items: deletePayloads
              .map(
                (payload) => <String, Object?>{
                  'type': 'delete_attachment',
                  'payload': payload,
                },
              )
              .toList(growable: false),
        );
      }
    } else {
      final owed = _recordsFieldIntents
          ? await _fieldsOwedByTasks(
              memo.uid,
              attentionIds,
              // Where a memo's text goes with its files (0.31, the calendar
              // releases), retrying only its uploads or deletes owes the
              // file list alone: the text is not resent over what another
              // device wrote. An inline image upload still owes the text it
              // rewrites.
              nothingOwedWithoutEdit:
                  sendsMemoTextWithItsFiles(_routedServerVersion) &&
                  !uploadPayloads.any(_rewritesMemoText),
            )
          : null;
      final outboxItems = <Map<String, Object?>>[
        <String, Object?>{
          'type': 'update_memo',
          'payload': owed == null
              // The whole local memo, as before fields were tracked.
              ? <String, Object?>{
                  'uid': memo.uid,
                  'content': memo.content,
                  'visibility': memo.visibility,
                  'pinned': memo.pinned,
                  if (memo.state.trim().isNotEmpty && memo.state != 'NORMAL')
                    'state': memo.state,
                  if (memo.location != null)
                    'location': memo.location!.toJson(),
                  if (relations.isNotEmpty) 'relations': relations,
                  if (syncsAttachments) 'sync_attachments': true,
                  if (uploadPayloads.isNotEmpty)
                    'has_pending_attachments': true,
                }
              // Only what the replaced tasks had not delivered.
              : _updateOfOwedFields(
                  memo,
                  owed.fields,
                  // A server may refuse the time. It is sent only when no
                  // other task's work would be held back with it.
                  withTime: owed.everyTaskSetsTime,
                  syncsAttachments: syncsAttachments,
                  hasPendingAttachments: uploadPayloads.isNotEmpty,
                ),
        },
        ...uploadPayloads.map(
          (payload) => <String, Object?>{
            'type': 'upload_attachment',
            'payload': payload,
          },
        ),
        ...deletePayloads.map(
          (payload) => <String, Object?>{
            'type': 'delete_attachment',
            'payload': payload,
          },
        ),
        // A time adjustment that was left out above goes last, in a task of
        // its own: were the server to refuse it, nothing else is held back.
        // A server without a route for it would keep that task waiting in
        // front of everything queued later; there it stays left out.
        if (owed != null &&
            owed.fields.createTime &&
            !owed.everyTaskSetsTime &&
            _serverTakesTimeAdjustment)
          <String, Object?>{
            'type': 'update_memo',
            'payload': UpdateMemoOutboxPayload.build(
              uid: memo.uid,
              createTimeSec:
                  memo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
            ),
          },
      ];
      await db.enqueueOutboxBatch(
        items: orderMemoTasksForServer(
          outboxItems,
          serverVersion: _routedServerVersion,
        ),
      );
    }

    await db.deleteOutboxItems(attentionIds);
    await db.updateMemoSyncState(memo.uid, syncState: 1, lastError: null);
    return true;
  }

  Future<void> createInlineComposeMemo({
    required String uid,
    required String content,
    required String visibility,
    required int nowSec,
    required List<String> tags,
    required List<Map<String, dynamic>> attachments,
    required MemoLocation? location,
    required List<Map<String, dynamic>> relations,
    required List<MemoComposerPendingAttachment> pendingAttachments,
  }) async {
    ensureMemoExtrasAreSent(
      attachmentWork: attachments.isNotEmpty || pendingAttachments.isNotEmpty,
      relationWork: relations.isNotEmpty,
    );
    final db = this.db;
    final attachmentPayloads = pendingAttachments
        .map(
          (attachment) => <String, dynamic>{
            'uid': attachment.uid,
            'memo_uid': uid,
            'file_path': attachment.filePath,
            'filename': attachment.filename,
            'mime_type': attachment.mimeType,
            'file_size': attachment.size,
          },
        )
        .toList(growable: false);
    final localAttachments = mergePendingAttachmentPlaceholders(
      attachments: attachments,
      pendingAttachments: attachmentPayloads,
    );
    final cachedRelations = mergeOutgoingReferenceRelations(
      memoUid: uid,
      existingRelations: const [],
      nextRelations: relations,
      memoSnippet: content,
    );
    final relationCount = countReferenceRelations(
      memoUid: uid,
      relations: cachedRelations,
    );

    // What belongs to the memo is stored first; the memo and the tasks that
    // create it follow in one transaction.
    if (cachedRelations.isEmpty) {
      await db.deleteMemoRelationsCache(uid);
    } else {
      await db.upsertMemoRelationsCache(
        uid,
        relationsJson: encodeMemoRelationsJson(cachedRelations),
      );
    }

    final hasAttachments = pendingAttachments.isNotEmpty;
    await db.upsertMemo(
      uid: uid,
      content: content,
      visibility: visibility,
      pinned: false,
      state: 'NORMAL',
      createTimeSec: nowSec,
      updateTimeSec: nowSec,
      tags: tags,
      attachments: localAttachments,
      location: location,
      relationCount: relationCount,
      syncState: 1,
      outboxItems: createMemoOutboxItems(
        read: _ref.read,
        createPayload: buildCreateMemoOutboxPayload(
          uid: uid,
          content: content,
          visibility: visibility,
          pinned: false,
          createTimeSec: nowSec,
          hasAttachments: hasAttachments,
          location: location,
          relations: relations,
        ),
        attachmentPayloads: attachmentPayloads,
      ),
    );
  }

  Future<void> createNoteInputMemo({
    required String uid,
    required String content,
    String? syncContent,
    required String visibility,
    required DateTime now,
    required List<String> tags,
    required List<Map<String, dynamic>> attachments,
    required MemoLocation? location,
    required bool hasAttachments,
    required List<Map<String, dynamic>> relations,
    required List<Map<String, dynamic>> attachmentPayloads,
    List<Map<String, String>> inlineImageSourceMappings =
        const <Map<String, String>>[],
    ShareClipMetadataDraft? clipMetadataDraft,
  }) async {
    ensureMemoExtrasAreSent(
      attachmentWork:
          attachments.isNotEmpty ||
          hasAttachments ||
          attachmentPayloads.isNotEmpty ||
          inlineImageSourceMappings.isNotEmpty,
      relationWork: relations.isNotEmpty,
    );
    final db = this.db;
    final localAttachments = mergePendingAttachmentPlaceholders(
      attachments: attachments,
      pendingAttachments: attachmentPayloads,
    );
    final cachedRelations = mergeOutgoingReferenceRelations(
      memoUid: uid,
      existingRelations: const [],
      nextRelations: relations,
      memoSnippet: content,
    );
    final relationCount = countReferenceRelations(
      memoUid: uid,
      relations: cachedRelations,
    );

    // What belongs to the memo is stored first; the memo and the tasks that
    // create it follow in one transaction.
    if (cachedRelations.isEmpty) {
      await db.deleteMemoRelationsCache(uid);
    } else {
      await db.upsertMemoRelationsCache(
        uid,
        relationsJson: encodeMemoRelationsJson(cachedRelations),
      );
    }

    for (final mapping in inlineImageSourceMappings) {
      final localUrl = (mapping['localUrl'] ?? '').trim();
      final sourceUrl = (mapping['sourceUrl'] ?? '').trim();
      if (localUrl.isEmpty || sourceUrl.isEmpty) continue;
      await db.upsertMemoInlineImageSource(
        memoUid: uid,
        localUrl: localUrl,
        sourceUrl: sourceUrl,
      );
    }

    if (clipMetadataDraft != null) {
      await db.upsertMemoClipCard(
        clipMetadataDraft.toMemoClipCardMetadata(memoUid: uid, now: now),
      );
    }

    await db.upsertMemo(
      uid: uid,
      content: content,
      visibility: visibility,
      pinned: false,
      state: 'NORMAL',
      createTimeSec: now.toUtc().millisecondsSinceEpoch ~/ 1000,
      updateTimeSec: now.toUtc().millisecondsSinceEpoch ~/ 1000,
      tags: tags,
      attachments: localAttachments,
      location: location,
      relationCount: relationCount,
      syncState: 1,
      outboxItems: createMemoOutboxItems(
        read: _ref.read,
        createPayload: buildCreateMemoOutboxPayload(
          uid: uid,
          content: syncContent ?? content,
          visibility: visibility,
          pinned: false,
          createTimeSec: now.toUtc().millisecondsSinceEpoch ~/ 1000,
          hasAttachments: hasAttachments,
          location: location,
          relations: relations,
        ),
        attachmentPayloads: attachmentPayloads,
      ),
    );
  }

  Future<void> updateMemo(LocalMemo memo, {bool? pinned, String? state}) async {
    final spaceMemosEditable = _spaceMemosEditable;
    ensureMemoVisibilityEditable(
      memo.visibility,
      spaceMemosEditable: spaceMemosEditable,
    );
    await db.updateMemoMetadata(
      uid: memo.uid,
      allowSpaceMemo: spaceMemosEditable,
      pinned: pinned,
      state: state,
      updateTimeSec: encodeMemoUpdateTimePayload(DateTime.now()),
    );
  }

  Future<void> adjustMemoTime({
    required LocalMemo memo,
    required DateTime selectedTime,
  }) async {
    final spaceMemosEditable = _spaceMemosEditable;
    ensureMemoVisibilityEditable(
      memo.visibility,
      spaceMemosEditable: spaceMemosEditable,
    );
    await db.updateMemoMetadata(
      uid: memo.uid,
      allowSpaceMemo: spaceMemosEditable,
      createTimeSec: encodeMemoUpdateTimePayload(selectedTime),
      updateTimeSec: encodeMemoUpdateTimePayload(DateTime.now()),
    );
  }

  Future<void> updateMemoContent(
    LocalMemo memo,
    String content, {
    bool preserveUpdateTime = false,
  }) async {
    if (content == memo.content) return;
    await _ensureMemoEditable(memo);
    final updateTime = preserveUpdateTime ? memo.updateTime : DateTime.now();
    final db = this.db;
    final timelineService = _ref.read(memoTimelineServiceProvider);
    final tags = extractTags(content);
    final syncPolicy = resolveMemoSyncMutationPolicy(
      currentLastError: memo.lastError,
    );
    final wholeMemo = await _sendsCarriedSnapshots(memo.uid);

    await timelineService.captureMemoVersion(memo);

    await db.upsertMemo(
      uid: memo.uid,
      content: content,
      visibility: memo.visibility,
      pinned: memo.pinned,
      state: memo.state,
      createTimeSec: memo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      updateTimeSec: updateTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      tags: tags,
      attachments: memo.attachments
          .map((attachment) => attachment.toJson())
          .toList(growable: false),
      location: memo.location,
      relationCount: memo.relationCount,
      syncState: syncPolicy.syncState,
      lastError: syncPolicy.lastError,
    );

    final allowed =
        syncPolicy.allowRemoteSync &&
        await guardMemoContentForCurrentSyncTarget(
          read: _ref.read,
          db: db,
          memoUid: memo.uid,
          content: content,
        );
    if (!allowed) return;

    final updatedPendingCreateCount = await db.updatePendingCreateMemoContent(
      memoUid: memo.uid,
      content: content,
      visibility: memo.visibility,
    );
    if (updatedPendingCreateCount > 0) {
      return;
    }

    await db.enqueueOutbox(
      type: 'update_memo',
      payload: UpdateMemoOutboxPayload.build(
        uid: memo.uid,
        content: content,
        contentChanged: true,
        contentBeforeEdit: memo.content,
        visibility: memo.visibility,
        visibilityChanged: wholeMemo,
        updateTimeSec: preserveUpdateTime
            ? null
            : encodeMemoUpdateTimePayload(updateTime),
      ),
    );
  }

  Future<void> updateMemoContentForTaskToggle({
    required LocalMemo memo,
    required String content,
    required DateTime updateTime,
    required List<String> tags,
  }) async {
    await _ensureMemoEditable(memo);
    final db = this.db;
    final timelineService = _ref.read(memoTimelineServiceProvider);
    final syncPolicy = resolveMemoSyncMutationPolicy(
      currentLastError: memo.lastError,
    );
    final wholeMemo = await _sendsCarriedSnapshots(memo.uid);

    await timelineService.captureMemoVersion(memo);
    await db.upsertMemo(
      uid: memo.uid,
      content: content,
      visibility: memo.visibility,
      pinned: memo.pinned,
      state: memo.state,
      createTimeSec: memo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      updateTimeSec: updateTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      tags: tags,
      attachments: memo.attachments
          .map((attachment) => attachment.toJson())
          .toList(growable: false),
      location: memo.location,
      relationCount: memo.relationCount,
      syncState: syncPolicy.syncState,
      lastError: syncPolicy.lastError,
    );

    final allowed =
        syncPolicy.allowRemoteSync &&
        await guardMemoContentForCurrentSyncTarget(
          read: _ref.read,
          db: db,
          memoUid: memo.uid,
          content: content,
        );
    if (!allowed) return;
    await db.enqueueOutbox(
      type: 'update_memo',
      payload: UpdateMemoOutboxPayload.build(
        uid: memo.uid,
        content: content,
        contentChanged: wholeMemo || content != memo.content,
        contentBeforeEdit: content != memo.content ? memo.content : null,
        visibility: memo.visibility,
        visibilityChanged: wholeMemo,
      ),
    );
  }

  Future<void> replaceMemoAttachment({
    required LocalMemo memo,
    required Attachment oldAttachment,
    required List<Attachment> updatedAttachments,
    required int index,
    required String newUid,
    required String filePath,
    required String filename,
    required String mimeType,
    required int size,
    required DateTime now,
  }) async {
    await _ensureMemoEditable(memo);
    final db = this.db;
    final timelineService = _ref.read(memoTimelineServiceProvider);
    final queuedAttachmentStager = _ref.read(queuedAttachmentStagerProvider);
    final syncPolicy = resolveMemoSyncMutationPolicy(
      currentLastError: memo.lastError,
    );
    final wholeMemo = await _sendsCarriedSnapshots(memo.uid);
    final stagedPayload = await queuedAttachmentStager.stageUploadPayload({
      'uid': newUid,
      'memo_uid': memo.uid,
      'file_path': filePath,
      'filename': filename,
      'mime_type': mimeType,
      'file_size': size,
    }, scopeKey: memo.uid);
    final stagedFilePath = (stagedPayload['file_path'] as String? ?? '').trim();
    final stagedFilename = (stagedPayload['filename'] as String? ?? '').trim();
    final stagedMimeType =
        (stagedPayload['mime_type'] as String? ?? 'application/octet-stream')
            .trim();
    final stagedSize = switch (stagedPayload['file_size']) {
      int value => value,
      num value => value.toInt(),
      String value => int.tryParse(value.trim()) ?? size,
      _ => size,
    };
    final stagedAttachments = <Attachment>[...updatedAttachments];
    stagedAttachments[index] = Attachment(
      name: 'attachments/$newUid',
      filename: stagedFilename.isEmpty ? filename : stagedFilename,
      type: stagedMimeType,
      size: stagedSize,
      externalLink: Uri.file(stagedFilePath).toString(),
    );

    await timelineService.captureMemoVersion(memo);
    await timelineService.moveAttachmentToRecycleBin(
      memo: memo,
      attachment: oldAttachment,
      index: index,
    );
    await db.upsertMemo(
      uid: memo.uid,
      content: memo.content,
      visibility: memo.visibility,
      pinned: memo.pinned,
      state: memo.state,
      createTimeSec: memo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      updateTimeSec: now.toUtc().millisecondsSinceEpoch ~/ 1000,
      tags: memo.tags,
      attachments: stagedAttachments
          .map((attachment) => attachment.toJson())
          .toList(growable: false),
      location: memo.location,
      relationCount: memo.relationCount,
      syncState: syncPolicy.syncState,
      lastError: syncPolicy.lastError,
    );

    final allowed =
        syncPolicy.allowRemoteSync &&
        await guardMemoContentForCurrentSyncTarget(
          read: _ref.read,
          db: db,
          memoUid: memo.uid,
          content: memo.content,
        );
    if (!allowed) return;
    final oldName = oldAttachment.name.isNotEmpty
        ? oldAttachment.name
        : oldAttachment.uid;
    // One transaction: the edit waits for the upload queued with it.
    await db.enqueueOutboxBatch(
      items: [
        {
          'type': 'update_memo',
          'payload': UpdateMemoOutboxPayload.build(
            uid: memo.uid,
            content: memo.content,
            contentChanged: wholeMemo,
            visibility: memo.visibility,
            visibilityChanged: wholeMemo,
            syncAttachments: true,
            hasPendingAttachments: true,
            updateTimeSec: encodeMemoUpdateTimePayload(now),
          ),
        },
        {'type': 'upload_attachment', 'payload': stagedPayload},
        if (oldName.isNotEmpty)
          {
            'type': 'delete_attachment',
            'payload': {'attachment_name': oldName, 'memo_uid': memo.uid},
          },
      ],
    );
  }

  Future<void> saveEditedMemo({
    required LocalMemo? existing,
    required String uid,
    required String content,
    required String visibility,
    required bool pinned,
    required String state,
    required DateTime createTime,
    required DateTime now,
    required List<String> tags,
    required List<Map<String, dynamic>> attachments,
    required MemoLocation? location,
    required bool locationChanged,
    required int relationCount,
    required bool hasPrimaryChanges,
    required List<Attachment> attachmentsToDelete,
    required bool includeRelations,
    required List<Map<String, dynamic>> relations,
    required bool shouldSyncAttachments,
    required bool hasPendingAttachments,
    required List<MemoComposerPendingAttachment> pendingAttachments,
  }) async {
    // The files and links a synced memo already has are not work: only a
    // change of them is.
    ensureMemoExtrasAreSent(
      attachmentWork:
          attachmentsToDelete.isNotEmpty ||
          shouldSyncAttachments ||
          hasPendingAttachments ||
          pendingAttachments.isNotEmpty ||
          (existing == null && attachments.isNotEmpty),
      relationWork: includeRelations,
    );
    // The app never chooses a Space: a memo becomes SPACE on the server
    // only. A SPACE memo keeps that audience until the user picks another.
    if (existing == null || !existing.isSpaceMemo) {
      ensureMemoVisibilityEditable(
        visibility,
        change: SpaceMemoChange.makeSpace,
      );
    }
    if (existing != null) await _ensureMemoEditable(existing);
    if (existing != null &&
        _isUnchangedSyncedEdit(
          existing,
          content: content,
          visibility: visibility,
          pinned: pinned,
          state: state,
          createTime: createTime,
          attachments: attachments,
          relationCount: relationCount,
          locationChanged: locationChanged,
          hasOtherWork:
              includeRelations ||
              shouldSyncAttachments ||
              hasPendingAttachments ||
              attachmentsToDelete.isNotEmpty ||
              pendingAttachments.isNotEmpty,
        )) {
      return; // Nothing to save locally or to queue.
    }
    final db = this.db;
    final timelineService = _ref.read(memoTimelineServiceProvider);
    final queuedAttachmentStager = _ref.read(queuedAttachmentStagerProvider);
    // Both are read before this save touches the row or the queue.
    final wholeMemo = existing != null && await _sendsCarriedSnapshots(uid);
    final bodyUnsent =
        existing != null &&
        _recordsFieldIntents &&
        await db.memoBodyRewriteHasNoTask(uid);

    final syncPolicy = resolveMemoSyncMutationPolicy(
      currentLastError: existing?.lastError,
    );
    // Every file is made ready before the save changes anything: an edit
    // that waits for uploads is queued with them or not at all.
    final uploadPayloads = <Map<String, dynamic>>[
      if (existing != null && syncPolicy.allowRemoteSync)
        for (final attachment in pendingAttachments)
          await queuedAttachmentStager.stageUploadPayload({
            'uid': attachment.uid,
            'memo_uid': uid,
            'file_path': attachment.filePath,
            'filename': attachment.filename,
            'mime_type': attachment.mimeType,
            'file_size': attachment.size,
            'skip_compression': attachment.skipCompression,
          }, scopeKey: uid),
    ];

    if (existing != null && hasPrimaryChanges) {
      await timelineService.captureMemoVersion(existing);
    }
    if (existing != null && attachmentsToDelete.isNotEmpty) {
      for (final attachment in attachmentsToDelete) {
        final index = existing.attachments.indexWhere(
          (candidate) =>
              candidate.name == attachment.name ||
              candidate.uid == attachment.uid,
        );
        await timelineService.moveAttachmentToRecycleBin(
          memo: existing,
          attachment: attachment,
          index: index < 0 ? 0 : index,
        );
      }
    }
    final attachmentPayloads = existing == null
        ? await queuedAttachmentStager.stageUploadPayloads(
            pendingAttachments
                .map(
                  (attachment) => <String, dynamic>{
                    'uid': attachment.uid,
                    'memo_uid': uid,
                    'file_path': attachment.filePath,
                    'filename': attachment.filename,
                    'mime_type': attachment.mimeType,
                    'file_size': attachment.size,
                    'skip_compression': attachment.skipCompression,
                  },
                )
                .toList(growable: false),
            scopeKey: uid,
          )
        : const <Map<String, dynamic>>[];
    final localAttachments = existing == null
        ? mergePendingAttachmentPlaceholders(
            attachments: attachments,
            pendingAttachments: attachmentPayloads,
          )
        : attachments;
    List<MemoRelation>? cachedRelations;
    var nextRelationCount = relationCount;
    if (includeRelations) {
      final existingRelationsJson = await db.getMemoRelationsCacheJson(uid);
      cachedRelations = mergeOutgoingReferenceRelations(
        memoUid: uid,
        existingRelations: existingRelationsJson == null
            ? const <MemoRelation>[]
            : decodeMemoRelationsJson(existingRelationsJson),
        nextRelations: relations,
        memoSnippet: content,
      );
      nextRelationCount = countReferenceRelations(
        memoUid: uid,
        relations: cachedRelations,
      );
    }

    final attachmentDeletes = <Map<String, Object?>>[
      if (hasPendingAttachments && syncPolicy.allowRemoteSync)
        for (final attachment in attachmentsToDelete)
          if ((attachment.name.isNotEmpty ? attachment.name : attachment.uid)
              case final name when name.isNotEmpty)
            {
              'type': 'delete_attachment',
              'payload': {'attachment_name': name, 'memo_uid': uid},
            },
    ];
    Future<void> storeRelations() async {
      if (!includeRelations) return;
      if (cachedRelations!.isEmpty) {
        await db.deleteMemoRelationsCache(uid);
      } else {
        await db.upsertMemoRelationsCache(
          uid,
          relationsJson: encodeMemoRelationsJson(cachedRelations),
        );
      }
    }

    // A new memo: what belongs to it is stored first, and the memo follows
    // with the tasks that create it, in one transaction.
    if (existing == null) await storeRelations();
    await db.upsertMemo(
      uid: uid,
      content: content,
      visibility: visibility,
      pinned: pinned,
      state: state,
      createTimeSec: createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      updateTimeSec: now.toUtc().millisecondsSinceEpoch ~/ 1000,
      tags: tags,
      attachments: localAttachments,
      location: location,
      relationCount: nextRelationCount,
      syncState: syncPolicy.syncState,
      lastError: syncPolicy.lastError,
      outboxItems: existing != null
          ? const <Map<String, Object?>>[]
          : [
              ...createMemoOutboxItems(
                read: _ref.read,
                createPayload: buildCreateMemoOutboxPayload(
                  uid: uid,
                  content: content,
                  visibility: visibility,
                  pinned: pinned,
                  createTimeSec:
                      createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
                  hasAttachments: localAttachments.isNotEmpty,
                  location: location,
                  relations: includeRelations ? relations : const [],
                ),
                attachmentPayloads: attachmentPayloads,
              ),
              ...attachmentDeletes,
            ],
    );
    if (existing != null) {
      await storeRelations();
      final allowed =
          syncPolicy.allowRemoteSync &&
          await guardMemoContentForCurrentSyncTarget(
            read: _ref.read,
            db: db,
            memoUid: uid,
            content: content,
          );
      // One transaction: were the edit queued alone, nothing would release
      // it from waiting for uploads that never joined the queue.
      await db.enqueueOutboxBatch(
        items: orderMemoTasksForServer(serverVersion: _routedServerVersion, [
          if (allowed)
            {
              'type': 'update_memo',
              'payload': UpdateMemoOutboxPayload.build(
                uid: uid,
                content: content,
                contentChanged:
                    wholeMemo || bodyUnsent || existing.content != content,
                // A body the user did not change here, or one whose last
                // change was never queued, names no text it started from.
                contentBeforeEdit: existing.content != content && !bodyUnsent
                    ? existing.content
                    : null,
                visibility: visibility,
                visibilityChanged:
                    wholeMemo || existing.visibility != visibility,
                pinned: pinned,
                pinnedChanged: wholeMemo || existing.pinned != pinned,
                locationChanged: locationChanged,
                location: location,
                includeLocationBaseline: true,
                locationBeforeEdit: existing.location,
                relations: includeRelations ? relations : null,
                syncAttachments: shouldSyncAttachments,
                hasPendingAttachments: hasPendingAttachments,
                updateTimeSec: encodeMemoUpdateTimePayload(now),
              ),
            },
          for (final payload in uploadPayloads)
            {'type': 'upload_attachment', 'payload': payload},
          ...attachmentDeletes,
        ]),
      );
    }
  }

  Future<void> appendDeferredThirdPartyShareInlineImage({
    required LocalMemo memo,
    required String updatedContent,
    required List<Map<String, dynamic>> updatedAttachments,
    required String localUrl,
    required String normalizedSourceUrl,
    required Map<String, dynamic> stagedUploadPayload,
  }) async {
    await appendThirdPartyShareAttachment(
      memo: memo,
      updatedContent: updatedContent,
      updatedAttachments: updatedAttachments,
      localUrl: localUrl,
      normalizedSourceUrl: normalizedSourceUrl,
      stagedUploadPayload: stagedUploadPayload,
    );
  }

  Future<void> appendThirdPartyShareAttachment({
    required LocalMemo memo,
    required String updatedContent,
    required List<Map<String, dynamic>> updatedAttachments,
    String localUrl = '',
    String normalizedSourceUrl = '',
    required Map<String, dynamic> stagedUploadPayload,
  }) async {
    await _ensureMemoEditable(memo);
    final contentChanged = updatedContent != memo.content;
    final attachmentsChanged =
        updatedAttachments.length != memo.attachments.length;
    if (!contentChanged && !attachmentsChanged) return;
    final db = this.db;
    final now = DateTime.now().toUtc();
    final syncPolicy = resolveMemoSyncMutationPolicy(
      currentLastError: memo.lastError,
    );
    final wholeMemo = await _sendsCarriedSnapshots(memo.uid);

    await db.upsertMemo(
      uid: memo.uid,
      content: updatedContent,
      visibility: memo.visibility,
      pinned: memo.pinned,
      state: memo.state,
      createTimeSec: memo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      updateTimeSec: now.millisecondsSinceEpoch ~/ 1000,
      tags: extractTags(updatedContent),
      attachments: updatedAttachments,
      location: memo.location,
      relationCount: memo.relationCount,
      syncState: syncPolicy.syncState,
      lastError: syncPolicy.lastError,
    );

    if (normalizedSourceUrl.isNotEmpty && localUrl.trim().isNotEmpty) {
      await db.upsertMemoInlineImageSource(
        memoUid: memo.uid,
        localUrl: localUrl.trim(),
        sourceUrl: normalizedSourceUrl,
      );
    }

    final allowed =
        syncPolicy.allowRemoteSync &&
        await guardMemoContentForCurrentSyncTarget(
          read: _ref.read,
          db: db,
          memoUid: memo.uid,
          content: updatedContent,
        );
    if (!allowed) return;
    await db.enqueueOutboxBatch(
      items: [
        <String, Object?>{
          'type': 'update_memo',
          'payload': UpdateMemoOutboxPayload.build(
            uid: memo.uid,
            content: updatedContent,
            contentChanged: wholeMemo || contentChanged,
            contentBeforeEdit: contentChanged ? memo.content : null,
            visibility: memo.visibility,
            visibilityChanged: wholeMemo,
            hasPendingAttachments: true,
            updateTimeSec: encodeMemoUpdateTimePayload(now),
          ),
        },
        <String, Object?>{
          'type': 'upload_attachment',
          'payload': stagedUploadPayload,
        },
      ],
    );
  }

  /// A save of a synced memo that changes no field queues nothing. Anything
  /// unclear (pending work, other attachment or relation work) is not
  /// treated as unchanged.
  static bool _isUnchangedSyncedEdit(
    LocalMemo existing, {
    required String content,
    required String visibility,
    required bool pinned,
    required String state,
    required DateTime createTime,
    required List<Map<String, dynamic>> attachments,
    required int relationCount,
    required bool locationChanged,
    required bool hasOtherWork,
  }) {
    if (existing.syncState != SyncState.synced ||
        hasOtherWork ||
        locationChanged ||
        existing.content != content ||
        existing.visibility != visibility ||
        existing.pinned != pinned ||
        existing.state != state ||
        existing.relationCount != relationCount ||
        !existing.createTime.toUtc().isAtSameMomentAs(createTime.toUtc())) {
      return false;
    }
    final before = jsonEncode(
      existing.attachments
          .map((attachment) => attachment.toJson())
          .toList(growable: false),
    );
    return before == jsonEncode(attachments);
  }

  Future<void> cacheRemoteMemoForOpen({
    required Memo remoteMemo,
    required String fallbackUid,
    required String remoteVersion,
  }) async {
    if (parseMemoApiVersion(remoteVersion) == MemoApiVersion.v26113 &&
        !remoteMemo.isTopLevel) {
      return;
    }
    final remoteUid = remoteMemo.uid.isNotEmpty ? remoteMemo.uid : fallbackUid;
    final db = this.db;
    // A draft of the memo that arrived while it was fetched stays.
    if (keepsUnsentMemoOverFetched(remoteVersion) &&
        await hasUnsentMemoWork(db, remoteUid)) {
      return;
    }
    await db.upsertMemo(
      uid: remoteUid,
      content: remoteMemo.content,
      visibility: remoteMemo.visibility,
      pinned: remoteMemo.pinned,
      state: remoteMemo.state,
      createTimeSec:
          remoteMemo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      updateTimeSec:
          remoteMemo.updateTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      tags: remoteMemo.tags,
      attachments: remoteMemo.attachments
          .map((attachment) => attachment.toJson())
          .toList(growable: false),
      location: remoteMemo.location,
      relationCount: countReferenceRelations(
        memoUid: remoteUid,
        relations: remoteMemo.relations,
      ),
      syncState: 0,
    );
  }

  /// What the `update_memo` tasks among [ids] have not delivered, or null
  /// when that is not on record: none of them is an `update_memo`, or one
  /// carries the flags of an earlier build.
  ///
  /// An edit that was given up for a newer one is on record: with none of
  /// [ids] an `update_memo`, it says that nothing is owed. Sending the whole
  /// local memo instead would write over fields that no task was to send.
  /// So, with [nothingOwedWithoutEdit], does none of [ids] an `update_memo`.
  Future<({UpdateMemoUnsentFields fields, bool everyTaskSetsTime})?>
  _fieldsOwedByTasks(
    String memoUid,
    List<int> ids, {
    bool nothingOwedWithoutEdit = false,
  }) async {
    final rows = await db.listOutboxByMemoUid(
      memoUid,
      types: const {'update_memo'},
    );
    UpdateMemoUnsentFields? owed;
    var everyTaskSetsTime = true;
    var hasGivenUpEdit = false;
    for (final row in rows) {
      if (!ids.contains(row['id'])) {
        hasGivenUpEdit =
            hasGivenUpEdit ||
            AppDatabase.isOutboxNonRetryableReview(row['failure_code']);
        continue;
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(row['payload'] as String);
      } on FormatException {
        return null;
      }
      if (decoded is! Map) return null;
      final payload = decoded.cast<String, dynamic>();
      if (UpdateMemoOutboxPayload.hasFlagsOfEarlierBuild(payload)) return null;
      final fields = UpdateMemoOutboxPayload.unsentFields(payload);
      owed = owed == null ? fields : owed.followedBy(fields);
      everyTaskSetsTime = everyTaskSetsTime && fields.createTime;
    }
    if (owed == null) {
      return hasGivenUpEdit || nothingOwedWithoutEdit
          ? (fields: const UpdateMemoUnsentFields(), everyTaskSetsTime: false)
          : null;
    }
    return (fields: owed, everyTaskSetsTime: everyTaskSetsTime);
  }

  /// Whether the upload [payload] rewrites its memo's text when it is done
  /// (an inline image): the text is owed until then.
  static bool _rewritesMemoText(Map<String, dynamic> payload) =>
      switch (payload['share_inline_image']) {
        final bool value => value,
        final num value => value != 0,
        final String value => value.trim().toLowerCase() == 'true',
        _ => false,
      };

  /// The update that writes the fields of [memo] that [owed] names.
  Map<String, Object?> _updateOfOwedFields(
    LocalMemo memo,
    UpdateMemoUnsentFields owed, {
    required bool withTime,
    required bool syncsAttachments,
    required bool hasPendingAttachments,
  }) => UpdateMemoOutboxPayload.build(
    uid: memo.uid,
    content: memo.content,
    contentChanged: owed.content,
    visibility: memo.visibility,
    visibilityChanged: owed.visibility,
    pinned: memo.pinned,
    pinnedChanged: owed.pinned,
    state: owed.state ? memo.state : null,
    createTimeSec: withTime
        ? memo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000
        : null,
    locationChanged: owed.location,
    location: memo.location,
    // The list the task carried. An empty list was not sent by a rebuild
    // before either.
    relations: owed.relations?.isNotEmpty == true ? owed.relations : null,
    syncAttachments: syncsAttachments,
    hasPendingAttachments: hasPendingAttachments,
  );

  /// What a create that replaces the tasks [ids] of [memo] carries under
  /// [createMemoEditIfMemoExistsKey]: the edits those tasks had not
  /// delivered when the server no longer had the memo, or what a create
  /// among them already carried there. Null when they held no such edit.
  Future<Map<String, Object?>?> _editIfMemoExists(
    LocalMemo memo,
    List<int> ids, {
    required List<Map<String, dynamic>> relations,
    required bool syncsAttachments,
    required bool hasPendingAttachments,
  }) async {
    if (!_recordsFieldIntents) return null;
    final owed = await _fieldsOwedByTasks(memo.uid, ids);
    if (owed != null && !owed.fields.isEmpty) {
      return _updateOfOwedFields(
        memo,
        owed.fields,
        withTime: owed.fields.createTime,
        syncsAttachments: syncsAttachments,
        hasPendingAttachments: hasPendingAttachments,
      );
    }
    for (final row in await db.listOutboxByMemoUid(
      memo.uid,
      types: const {'create_memo'},
    )) {
      if (!ids.contains(row['id'])) continue;
      try {
        final payload = jsonDecode(row['payload'] as String);
        final edit = payload is Map
            ? payload[createMemoEditIfMemoExistsKey]
            : null;
        if (edit is Map) return edit.cast<String, Object?>();
      } on FormatException {
        continue;
      }
    }
    return null;
  }

  /// The families whose queue keeps track of fields. The guarded families
  /// keep the queue rules of the build before field intents.
  bool get _recordsFieldIntents => !requiresItemScopedOutboxRetry(_ref);

  /// Whether a task of [memoUid] was queued by an earlier build under the
  /// guarded rules. Such a task is still sent by them, and the queue of its
  /// memo is deleted from as that build did: no other task is rewritten.
  Future<bool> _hasUpdateQueuedUnderGuardedRules(String memoUid) async {
    for (final row in await db.listOutboxByMemoUid(memoUid)) {
      if (isUpdateQueuedUnderGuardedRules(_ref, row)) return true;
    }
    return false;
  }

  bool get _serverTakesTimeAdjustment =>
      serverTakesMemoTimeAdjustment(_routedServerVersion);

  /// Whether a payload queued for [memoUid] sends every snapshot it carries,
  /// as before fields were tracked: the row is unsynced and nothing is
  /// queued for it, so no task says which of its fields the server lacks.
  /// Read before the save touches the row or the queue.
  Future<bool> _sendsCarriedSnapshots(String memoUid) async =>
      _recordsFieldIntents && await db.memoHasUnsentChangesWithoutTask(memoUid);

  Future<void> _clearMemoSyncErrorIfIdle(AppDatabase db, String memoUid) async {
    final trimmed = memoUid.trim();
    if (trimmed.isEmpty) return;
    // An edit kept only for review has nothing left to send.
    final pending = await db.listPendingOutboxMemoUids(
      includeReviewOnly: !_recordsFieldIntents,
    );
    if (pending.contains(trimmed)) return;
    final row = await db.getMemoByUid(trimmed);
    final currentLastError = row?['last_error'] as String?;
    if (isLocalOnlySyncPausedError(currentLastError)) {
      await _preserveMemoAsLocalOnly(db, trimmed, existingRow: row);
      return;
    }
    await db.updateMemoSyncState(trimmed, syncState: 0, lastError: null);
  }

  Future<void> _preserveMemoAsLocalOnly(
    AppDatabase db,
    String memoUid, {
    Map<String, dynamic>? existingRow,
  }) async {
    final trimmed = memoUid.trim();
    if (trimmed.isEmpty) return;
    final row = existingRow ?? await db.getMemoByUid(trimmed);
    if (row == null) return;
    final currentLastError = row['last_error'] as String?;
    await db.updateMemoSyncState(
      trimmed,
      syncState: SyncState.error.index,
      lastError: markLocalOnlySyncPausedError(currentLastError),
    );
  }
}
