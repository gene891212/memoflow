import 'dart:convert';
import 'dart:typed_data';

import 'package:sqflite/sqflite.dart';

import '../../core/local_only_sync_pause.dart';
import '../../core/tag_colors.dart';
import '../../core/tags.dart';
import '../ai/ai_analysis_models.dart';
import '../ai/ai_settings_models.dart';
import '../models/local_memo.dart';
import '../models/memo_clip_card_metadata.dart';
import '../models/memo_location.dart';
import '../models/quick_clip_recovery_job.dart';
import '../models/recycle_bin_item.dart';
import '../models/tag.dart';
import '../models/tag_snapshot.dart';
import 'ai_db_persistence.dart';
import 'app_database.dart';
import 'collection_db_persistence.dart';
import 'compose_draft_db_persistence.dart';
import 'memo_auxiliary_db_persistence.dart';
import 'memo_core_db_persistence.dart';
import 'memo_lifecycle_db_persistence.dart';
import 'memo_query_db_persistence.dart';
import 'memo_search_db_persistence.dart';
import 'memo_tag_reconciler.dart';
import 'memo_write_db_persistence.dart';
import 'outbox_db_persistence.dart';
import 'quick_clip_recovery_db_persistence.dart';
import 'tag_db_persistence.dart';
import 'update_memo_outbox_payload.dart';

class AppDatabaseWriteDao {
  AppDatabaseWriteDao({required AppDatabase db}) : _db = db;

  final AppDatabase _db;

  static const Object noParentChange = Object();

  static Future<T> runTransaction<T>(
    Database db,
    Future<T> Function(Transaction txn) action,
  ) {
    return db.transaction<T>(action);
  }

  Future<void> upsertAiMemoPolicy({
    required String memoUid,
    required bool allowAi,
  }) async {
    final trimmedUid = memoUid.trim();
    if (trimmedUid.isEmpty) return;
    final sqlite = await _db.db;
    await AiDbPersistence.upsertMemoPolicy(
      sqlite,
      memoUid: trimmedUid,
      allowAi: allowAi,
    );
    _db.notifyDataChanged();
  }

  Future<int> enqueueAiIndexJob({
    required String? memoUid,
    required AiIndexJobReason reason,
    required String memoContentHash,
    required String embeddingProfileKey,
    int priority = 100,
  }) async {
    final sqlite = await _db.db;
    final id = await AiDbPersistence.enqueueIndexJob(
      sqlite,
      memoUid: memoUid,
      reason: reason,
      memoContentHash: memoContentHash,
      embeddingProfileKey: embeddingProfileKey,
      priority: priority,
    );
    _db.notifyDataChanged();
    return id;
  }

  Future<void> updateAiIndexJobStatus(
    int jobId, {
    required AiIndexJobStatus status,
    int? attemptCount,
    String? errorText,
    bool markStarted = false,
    bool markFinished = false,
  }) async {
    final sqlite = await _db.db;
    await AiDbPersistence.updateIndexJobStatus(
      sqlite,
      jobId,
      status: status,
      attemptCount: attemptCount,
      errorText: errorText,
      markStarted: markStarted,
      markFinished: markFinished,
    );
    _db.notifyDataChanged();
  }

  Future<void> invalidateAiActiveChunksForMemo(String memoUid) async {
    final trimmedUid = memoUid.trim();
    if (trimmedUid.isEmpty) return;
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      await AiDbPersistence.invalidateActiveChunksForMemo(txn, trimmedUid);
    });
    _db.notifyDataChanged();
  }

  Future<List<int>> insertAiActiveChunks({
    required String memoUid,
    required List<AiChunkDraft> chunks,
  }) async {
    final trimmedUid = memoUid.trim();
    if (trimmedUid.isEmpty || chunks.isEmpty) return const <int>[];
    final sqlite = await _db.db;
    late List<int> ids;
    await sqlite.transaction((txn) async {
      ids = await AiDbPersistence.insertActiveChunks(
        txn,
        memoUid: trimmedUid,
        chunks: chunks,
      );
    });
    _db.notifyDataChanged();
    return ids;
  }

  Future<void> insertAiEmbeddingRecord({
    required int chunkId,
    required AiEmbeddingProfile profile,
    required AiEmbeddingStatus status,
    Float32List? vector,
    String? errorText,
  }) async {
    final sqlite = await _db.db;
    await AiDbPersistence.insertEmbeddingRecord(
      sqlite,
      chunkId: chunkId,
      profile: profile,
      status: status,
      vector: vector,
      errorText: errorText,
    );
    _db.notifyDataChanged();
  }

  Future<int> createAiAnalysisTask({
    required String taskUid,
    required AiAnalysisType analysisType,
    required AiTaskStatus status,
    required int rangeStart,
    required int rangeEndExclusive,
    required bool includePublic,
    required bool includePrivate,
    required bool includeProtected,
    required String promptTemplate,
    AiAnalysisTemplateKind templateKind = AiAnalysisTemplateKind.legacy,
    String templateId = '',
    String templateTitleSnapshot = '',
    String templateIconKeySnapshot = '',
    required String generationProfileKey,
    required String embeddingProfileKey,
    required Map<String, dynamic> retrievalProfile,
  }) async {
    final sqlite = await _db.db;
    final id = await AiDbPersistence.createAnalysisTask(
      sqlite,
      taskUid: taskUid,
      analysisType: analysisType,
      status: status,
      rangeStart: rangeStart,
      rangeEndExclusive: rangeEndExclusive,
      includePublic: includePublic,
      includePrivate: includePrivate,
      includeProtected: includeProtected,
      promptTemplate: promptTemplate,
      templateKind: templateKind,
      templateId: templateId,
      templateTitleSnapshot: templateTitleSnapshot,
      templateIconKeySnapshot: templateIconKeySnapshot,
      generationProfileKey: generationProfileKey,
      embeddingProfileKey: embeddingProfileKey,
      retrievalProfile: retrievalProfile,
    );
    _db.notifyDataChanged();
    return id;
  }

  Future<void> updateAiAnalysisTaskStatus(
    int taskId, {
    required AiTaskStatus status,
    String? errorText,
    bool markCompleted = false,
  }) async {
    final sqlite = await _db.db;
    await AiDbPersistence.updateAnalysisTaskStatus(
      sqlite,
      taskId,
      status: status,
      errorText: errorText,
      markCompleted: markCompleted,
    );
    _db.notifyDataChanged();
  }

  Future<void> saveAiAnalysisResult({
    required int taskId,
    required AiStructuredAnalysisResult result,
  }) async {
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      await AiDbPersistence.saveAnalysisResult(
        txn,
        taskId: taskId,
        result: result,
      );
    });
    _db.notifyDataChanged();
  }

  Future<void> markAiResultsStaleForMemo(String memoUid) async {
    final trimmedUid = memoUid.trim();
    if (trimmedUid.isEmpty) return;
    final sqlite = await _db.db;
    await AiDbPersistence.markResultsStaleForMemo(sqlite, trimmedUid);
    _db.notifyDataChanged();
  }

  Future<void> upsertMemo({
    required String uid,
    required String content,
    required String visibility,
    required bool pinned,
    required String state,
    required int createTimeSec,
    required Object? displayTimeSec,
    required int updateTimeSec,
    required List<String> tags,
    required List<Map<String, dynamic>> attachments,
    required MemoLocation? location,
    int relationCount = 0,
    required int syncState,
    String? lastError,
    List<Map<String, Object?>> outboxItems = const <Map<String, Object?>>[],
  }) async {
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      await _upsertMemo(
        txn,
        uid: uid,
        content: content,
        visibility: visibility,
        pinned: pinned,
        state: state,
        createTimeSec: createTimeSec,
        displayTimeSec: displayTimeSec,
        preserveDisplayTime: _db.isDisplayTimeUnspecified(displayTimeSec),
        updateTimeSec: updateTimeSec,
        tags: tags,
        attachments: attachments,
        location: location,
        relationCount: relationCount,
        syncState: syncState,
        lastError: lastError,
      );
      // The memo and the tasks that sync it are stored together or not at
      // all: a memo is never left waiting for a task that was not queued.
      if (outboxItems.isNotEmpty) {
        await OutboxDbPersistence.enqueueBatch(
          txn,
          items: outboxItems,
          createdTimeMs: DateTime.now().toUtc().millisecondsSinceEpoch,
        );
      }
    });
    _db.notifyDataChanged();
  }

  /// [allowSpaceMemo]: the account's server takes edits of SPACE memos
  /// from the app; otherwise a SPACE memo is refused unchanged.
  Future<void> updateMemoMetadata({
    required String uid,
    required int updateTimeSec,
    bool? pinned,
    String? state,
    int? createTimeSec,
    bool allowSpaceMemo = false,
  }) async {
    if (pinned == null && state == null && createTimeSec == null) return;
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      final current = await MemoWriteDbPersistence.readMemoMetadataWriteState(
        txn,
        uid,
      );
      ensureMemoVisibilityEditable(
        current?['visibility'] as String?,
        spaceMemosEditable: allowSpaceMemo,
      );
      final paused = isLocalOnlySyncPausedError(
        current?['last_error'] as String?,
      );
      if (current != null) {
        final affectsStats = state != null || createTimeSec != null;
        final before = affectsStats
            ? await _db.loadMemoSnapshotPayload(txn, uid)
            : null;
        await MemoWriteDbPersistence.updateMemoMetadataRow(
          txn,
          uid: uid,
          pinned: pinned,
          state: state,
          createTimeSec: createTimeSec,
          updateTimeSec: updateTimeSec,
          syncState: !paused && current['sync_state'] == SyncState.synced.index
              ? SyncState.pending.index
              : null,
        );
        if (affectsStats) {
          await _db.applyMemoCacheDeltaPayload(
            txn,
            before: before,
            after: await _db.loadMemoSnapshotPayload(txn, uid),
          );
        }
      }
      // A View can contain uncached memos. Queue their metadata without
      // creating a local row from a display snapshot.
      if (!paused) {
        await OutboxDbPersistence.insertItem(
          txn,
          type: 'update_memo',
          payload: UpdateMemoOutboxPayload.build(
            uid: uid,
            pinned: pinned,
            pinnedChanged: pinned != null,
            state: state,
            createTimeSec: createTimeSec,
            updateTimeSec: updateTimeSec,
          ),
          createdTimeMs: DateTime.now().toUtc().millisecondsSinceEpoch,
        );
      }
    });
    _db.notifyDataChanged();
  }

  Future<void> updateMemoSyncState(
    String uid, {
    required int syncState,
    String? lastError,
  }) async {
    final sqlite = await _db.db;
    await MemoWriteDbPersistence.updateMemoSyncState(
      sqlite,
      uid,
      syncState: syncState,
      lastError: lastError,
    );
    _db.notifyDataChanged();
  }

  Future<void> updateMemoAttachmentsJson(
    String uid, {
    required String attachmentsJson,
  }) async {
    final sqlite = await _db.db;
    await MemoWriteDbPersistence.updateMemoAttachmentsJson(
      sqlite,
      uid,
      attachmentsJson: attachmentsJson,
    );
    _db.notifyDataChanged();
  }

  Future<void> removePendingAttachmentPlaceholder({
    required String memoUid,
    required String attachmentUid,
  }) async {
    final trimmedMemoUid = memoUid.trim();
    final trimmedAttachmentUid = attachmentUid.trim();
    if (trimmedMemoUid.isEmpty || trimmedAttachmentUid.isEmpty) {
      return;
    }

    final sqlite = await _db.db;
    final changed =
        await MemoWriteDbPersistence.removePendingAttachmentPlaceholder(
          sqlite,
          memoUid: trimmedMemoUid,
          attachmentUid: trimmedAttachmentUid,
        );
    if (!changed) return;
    _db.notifyDataChanged();
  }

  Future<void> discardMissingSourceUploadTask({
    required int outboxId,
    required String memoUid,
    required String attachmentUid,
  }) async {
    final trimmedMemoUid = memoUid.trim();
    final trimmedAttachmentUid = attachmentUid.trim();
    final sqlite = await _db.db;

    await sqlite.transaction((txn) async {
      await OutboxDbPersistence.deleteById(txn, outboxId);

      if (trimmedMemoUid.isNotEmpty && trimmedAttachmentUid.isNotEmpty) {
        await _removePendingAttachmentPlaceholder(
          txn,
          memoUid: trimmedMemoUid,
          attachmentUid: trimmedAttachmentUid,
        );
      }

      if (trimmedMemoUid.isEmpty) return;

      final hasMorePending = await OutboxDbPersistence.hasPendingTaskForMemo(
        txn,
        trimmedMemoUid,
      );
      await MemoWriteDbPersistence.updateMemoSyncState(
        txn,
        trimmedMemoUid,
        syncState: hasMorePending ? 1 : 0,
      );
    });

    _db.notifyDataChanged();
  }

  Future<void> upsertMemoRelationsCache(
    String memoUid, {
    required String relationsJson,
  }) async {
    final sqlite = await _db.db;
    await MemoLifecycleDbPersistence.upsertMemoRelationsCache(
      sqlite,
      memoUid,
      relationsJson: relationsJson,
    );
    _db.notifyDataChanged();
  }

  Future<void> deleteMemoRelationsCache(String memoUid) async {
    final sqlite = await _db.db;
    await MemoLifecycleDbPersistence.deleteMemoRelationsCache(sqlite, memoUid);
    _db.notifyDataChanged();
  }

  Future<int> insertMemoVersion({
    required String memoUid,
    required int snapshotTime,
    required String summary,
    required String payloadJson,
  }) async {
    final sqlite = await _db.db;
    final id = await MemoLifecycleDbPersistence.insertMemoVersion(
      sqlite,
      memoUid: memoUid,
      snapshotTime: snapshotTime,
      summary: summary,
      payloadJson: payloadJson,
    );
    _db.notifyDataChanged();
    return id;
  }

  Future<void> deleteMemoVersionById(int id) async {
    final sqlite = await _db.db;
    await MemoLifecycleDbPersistence.deleteMemoVersionById(sqlite, id);
    _db.notifyDataChanged();
  }

  Future<void> deleteMemoVersionsByMemoUid(String memoUid) async {
    final sqlite = await _db.db;
    await MemoLifecycleDbPersistence.deleteMemoVersionsByMemoUid(
      sqlite,
      memoUid,
    );
    _db.notifyDataChanged();
  }

  Future<void> upsertMemoDeleteTombstone({
    required String memoUid,
    required String state,
    String? lastError,
    int? deletedTime,
  }) async {
    final sqlite = await _db.db;
    await MemoLifecycleDbPersistence.upsertMemoDeleteTombstone(
      sqlite,
      memoUid: memoUid,
      state: state,
      lastError: lastError,
      deletedTime: deletedTime,
    );
    _db.notifyDataChanged();
  }

  Future<void> upsertMemoInlineImageSource({
    required String memoUid,
    required String localUrl,
    required String sourceUrl,
  }) async {
    final sqlite = await _db.db;
    await MemoLifecycleDbPersistence.upsertMemoInlineImageSource(
      sqlite,
      memoUid: memoUid,
      localUrl: localUrl,
      sourceUrl: sourceUrl,
    );
    _db.notifyDataChanged();
  }

  Future<void> deleteMemoInlineImageSources(String memoUid) async {
    final sqlite = await _db.db;
    await MemoLifecycleDbPersistence.deleteMemoInlineImageSources(
      sqlite,
      memoUid,
    );
    _db.notifyDataChanged();
  }

  Future<void> rebuildMemoTagsFromContent() async {
    final sqlite = await _db.db;
    var lastId = 0;
    var changed = false;
    while (true) {
      final rows = await MemoQueryDbPersistence.listMemoTagBackfillRows(
        sqlite,
        afterId: lastId,
        limit: AppDatabase.maintenanceBatchSize,
      );
      if (rows.isEmpty) break;
      lastId = _readInt(rows.last['id']) ?? lastId;
      await sqlite.transaction((txn) async {
        for (final row in rows) {
          final uid = row['uid'];
          if (uid is! String || uid.trim().isEmpty) continue;
          final content = (row['content'] as String?) ?? '';
          final reconciled = await MemoTagReconciler.reconcile(
            txn,
            extractTags(content),
          );
          await TagDbPersistence.updateMemoTagsMapping(
            txn,
            uid,
            reconciled.tagIds,
          );
          await _db.updateMemoTagsText(txn, uid, reconciled.canonicalPaths);
          changed = true;
        }
      });
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    if (changed) {
      _db.notifyDataChanged();
    }
  }

  Future<int> pruneOrphanTags() async {
    final sqlite = await _db.db;
    late final int prunedCount;
    await sqlite.transaction((txn) async {
      prunedCount = await TagDbPersistence.pruneOrphanTags(txn);
    });
    if (prunedCount > 0) {
      _db.notifyDataChanged();
    }
    return prunedCount;
  }

  Future<void> deleteMemoDeleteTombstone(String memoUid) async {
    final sqlite = await _db.db;
    await MemoLifecycleDbPersistence.deleteMemoDeleteTombstone(sqlite, memoUid);
    _db.notifyDataChanged();
  }

  Future<void> renameMemoUid({
    required String oldUid,
    required String newUid,
  }) async {
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      await _renameMemoUid(txn, oldUid: oldUid, newUid: newUid);
    });
    _db.notifyDataChanged();
  }

  Future<int> rewriteOutboxMemoUids({
    required String oldUid,
    required String newUid,
  }) async {
    final sqlite = await _db.db;
    final changedCount = await OutboxDbPersistence.rewriteMemoUids(
      sqlite,
      oldUid: oldUid,
      newUid: newUid,
    );
    if (changedCount > 0) {
      _db.notifyDataChanged();
    }
    return changedCount;
  }

  Future<int> renameMemoUidAndRewriteOutboxMemoUids({
    required String oldUid,
    required String newUid,
  }) async {
    final sqlite = await _db.db;
    late int changedCount;
    await sqlite.transaction((txn) async {
      await _renameMemoUid(txn, oldUid: oldUid, newUid: newUid);
      changedCount = await OutboxDbPersistence.rewriteMemoUids(
        txn,
        oldUid: oldUid,
        newUid: newUid,
      );
    });
    _db.notifyDataChanged();
    return changedCount;
  }

  Future<void> deleteMemoByUid(String uid) async {
    final normalizedUid = uid.trim();
    if (normalizedUid.isEmpty) return;
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      await _deleteMemoByUid(txn, normalizedUid);
    });
    _db.notifyDataChanged();
  }

  /// Only full remote sync calls this, for memos an exact read said the server
  /// no longer has. In one write transaction each memo is checked again: it
  /// must still be a synced row with nothing queued for it and no delete
  /// marker. It then moves to the recycle bin as a memo deleted here does,
  /// but with no tombstone and no task: nothing about it is sent anywhere.
  ///
  /// The user did not delete these memos, so the entry has no expiry, and
  /// what only this device knows of the memo stays with it: the version
  /// history is left in place, and the rows that go with the memo's row are
  /// written into the entry.
  ///
  /// A memo of [historyOnlyUids] may still have records kept for review; any
  /// other queued row keeps a memo where it is. Returns how many moved.
  Future<int> recycleRemotelyDeletedMemos({
    required List<String> memoUids,
    required List<String> historyOnlyUids,
    required int deletedTimeMs,
  }) async {
    final sqlite = await _db.db;
    final count = await sqlite.transaction((txn) async {
      final queued = await OutboxDbPersistence.listPendingMemoUids(txn);
      if (historyOnlyUids.isNotEmpty) {
        final drafts = await OutboxDbPersistence.listPendingMemoUids(
          txn,
          includeReviewOnly: false,
        );
        queued.removeAll(historyOnlyUids.toSet().difference(drafts));
      }
      final marked = <String>{
        ...await MemoLifecycleDbPersistence.listMemoDeleteTombstoneUids(txn),
        ...await MemoLifecycleDbPersistence.listRecycleBinMemoUids(txn),
      };
      var moved = 0;
      for (final uid in <String>{...memoUids, ...historyOnlyUids}) {
        if (uid.trim().isEmpty ||
            queued.contains(uid) ||
            marked.contains(uid)) {
          continue;
        }
        final row = await MemoQueryDbPersistence.getMemoByUid(txn, uid);
        if (row == null || row['sync_state'] != 0) continue;
        final memo = LocalMemo.fromDb(row);
        final kept = await MemoLifecycleDbPersistence.readRowsKeptWithMemo(
          txn,
          uid,
        );
        await MemoLifecycleDbPersistence.insertRecycleBinItem(
          txn,
          itemType: 'memo',
          memoUid: uid,
          summary: RecycleBinItem.memoSummary(memo.content),
          payloadJson: jsonEncode(<String, Object?>{
            'schema': 1,
            'origin': RecycleBinItem.originRemoteDelete,
            'memo': RecycleBinItem.memoPayload(memo),
            if (kept.isNotEmpty) RecycleBinItem.keptRowsKey: kept,
          }),
          deletedTime: deletedTimeMs,
          expireTime: RecycleBinItem.noExpiryMs,
        );
        await _deleteMemoByUid(txn, uid, keepVersions: true);
        moved++;
      }
      return moved;
    });
    if (count > 0) _db.notifyDataChanged();
    return count;
  }

  /// The server lists [memoUid] again, as the memo sync moved to the recycle
  /// bin when the server no longer had it, and its row is back. Puts back
  /// the rows its entry kept and removes the entry, in one transaction.
  /// Returns false, and changes nothing, while the user's own delete of the
  /// memo is recorded or its row is not there.
  Future<bool> readoptServerRemovedMemo(String memoUid) async {
    final uid = memoUid.trim();
    if (uid.isEmpty) return false;
    final sqlite = await _db.db;
    final readopted = await sqlite.transaction((txn) async {
      final returnable =
          await MemoLifecycleDbPersistence.listReturnableServerRemovedMemos(
            txn,
          );
      if (!returnable.containsKey(uid) ||
          await MemoQueryDbPersistence.getMemoByUid(txn, uid) == null) {
        return false;
      }
      final entries =
          await MemoLifecycleDbPersistence.listServerRemovedRecycleBinMemos(
            txn,
            memoUid: uid,
          );
      await MemoLifecycleDbPersistence.restoreRowsKeptWithMemo(
        txn,
        uid,
        kept: entries.values.last.payload[RecycleBinItem.keptRowsKey],
      );
      for (final id in entries.keys) {
        await MemoLifecycleDbPersistence.deleteRecycleBinItemById(txn, id);
      }
      return true;
    });
    if (readopted) _db.notifyDataChanged();
    return readopted;
  }

  /// The server lists the name [memoUid] again, but not for the memo sync
  /// moved to the recycle bin under it: a server that numbers its memos
  /// gives a number again, and a memo written at another time is another
  /// memo. The entry, and the history kept for it, take the name [newUid],
  /// so the memo the server lists can be taken in beside it. Returns false,
  /// and changes nothing, while the user's own delete of the memo is
  /// recorded.
  Future<bool> detachServerRemovedRecycleBinMemo(
    String memoUid, {
    required String newUid,
  }) async {
    final uid = memoUid.trim();
    final renamed = newUid.trim();
    if (uid.isEmpty || renamed.isEmpty || uid == renamed) return false;
    final sqlite = await _db.db;
    final detached = await sqlite.transaction((txn) async {
      final returnable =
          await MemoLifecycleDbPersistence.listReturnableServerRemovedMemos(
            txn,
          );
      if (!returnable.containsKey(uid) ||
          await MemoQueryDbPersistence.getMemoByUid(txn, uid) != null) {
        return false;
      }
      return await MemoLifecycleDbPersistence.renameServerRemovedRecycleBinMemo(
            txn,
            memoUid: uid,
            newUid: renamed,
          ) >
          0;
    });
    if (detached) _db.notifyDataChanged();
    return detached;
  }

  /// Brings a memo back from its recycle-bin entry [recycleBinItemId] in one
  /// transaction: the memo's queued work and delete marker go, its row is
  /// written, the rows the entry kept are put back, the entry is removed and
  /// [outboxItems] are queued in their order. Either all of it happens or
  /// none.
  ///
  /// The caller read the entry, as that of [entryMemoUid], and whether the
  /// device holds a memo named [uid] ([replacesLocalMemo]), before it made
  /// [outboxItems]. Returns false, and changes nothing, when that no longer
  /// holds: the entry is gone or has another name (sync took the memo in
  /// again, or the entry was restored already), a memo of that name came or
  /// went meanwhile, or the memo the device holds under it was not written
  /// when the entry's memo was, and so is another memo.
  Future<bool> restoreMemoFromRecycleBin({
    required int recycleBinItemId,
    required String entryMemoUid,
    required bool replacesLocalMemo,
    required String uid,
    required String content,
    required String visibility,
    required bool pinned,
    required String state,
    required int createTimeSec,
    required int updateTimeSec,
    required List<String> tags,
    required List<Map<String, dynamic>> attachments,
    required MemoLocation? location,
    required int relationCount,
    required int syncState,
    required String? lastError,
    required List<Map<String, Object?>> outboxItems,
  }) async {
    final sqlite = await _db.db;
    final restored = await sqlite.transaction((txn) async {
      final entry = await MemoLifecycleDbPersistence.getRecycleBinItemById(
        txn,
        recycleBinItemId,
      );
      if (entry == null ||
          entry['item_type'] != 'memo' ||
          !MemoLifecycleDbPersistence.isRecycleBinItemOf(entry, entryMemoUid)) {
        return false;
      }
      Object? kept;
      Object? madeAtSec;
      final raw = entry['payload_json'];
      if (raw is String) {
        try {
          final payload = jsonDecode(raw);
          if (payload is Map) {
            kept = payload[RecycleBinItem.keptRowsKey];
            final memo = payload['memo'];
            if (memo is Map) madeAtSec = memo['create_time'];
          }
        } on FormatException {
          // An entry that cannot be read keeps nothing.
        }
      }
      final live = await MemoQueryDbPersistence.getMemoByUid(txn, uid);
      if ((live != null) != replacesLocalMemo) return false;
      if (live != null &&
          madeAtSec is num &&
          madeAtSec.toInt() != live['create_time']) {
        return false;
      }
      await OutboxDbPersistence.deleteForMemo(txn, uid);
      await MemoLifecycleDbPersistence.deleteMemoDeleteTombstone(txn, uid);
      await _upsertMemo(
        txn,
        uid: uid,
        content: content,
        visibility: visibility,
        pinned: pinned,
        state: state,
        createTimeSec: createTimeSec,
        displayTimeSec: null,
        preserveDisplayTime: true,
        updateTimeSec: updateTimeSec,
        tags: tags,
        attachments: attachments,
        location: location,
        relationCount: relationCount,
        syncState: syncState,
        lastError: lastError,
      );
      await MemoLifecycleDbPersistence.restoreRowsKeptWithMemo(
        txn,
        uid,
        kept: kept,
      );
      await MemoLifecycleDbPersistence.deleteRecycleBinItemById(
        txn,
        recycleBinItemId,
      );
      if (outboxItems.isNotEmpty) {
        await OutboxDbPersistence.enqueueBatch(
          txn,
          items: outboxItems,
          createdTimeMs: DateTime.now().toUtc().millisecondsSinceEpoch,
        );
      }
      return true;
    });
    if (restored) _db.notifyDataChanged();
    return restored;
  }

  Future<void> replaceMemoFromLocalLibrary({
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
    bool clearOutbox = false,
    String relationsMode = 'none',
    String? relationsJson,
  }) async {
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      if (clearOutbox) {
        await OutboxDbPersistence.deleteForMemo(txn, uid);
      }

      await _upsertMemo(
        txn,
        uid: uid,
        content: content,
        visibility: visibility,
        pinned: pinned,
        state: state,
        createTimeSec: createTimeSec,
        displayTimeSec: displayTimeSec,
        preserveDisplayTime: !displayTimeSpecified,
        updateTimeSec: updateTimeSec,
        tags: tags,
        attachments: attachments,
        location: location,
        relationCount: relationCount,
        syncState: syncState,
        lastError: lastError,
      );

      switch (relationsMode) {
        case 'clear':
          await MemoLifecycleDbPersistence.deleteMemoRelationsCache(txn, uid);
          break;
        case 'set':
          final normalizedRelationsJson = (relationsJson ?? '').trim();
          if (normalizedRelationsJson.isNotEmpty) {
            await MemoLifecycleDbPersistence.upsertMemoRelationsCache(
              txn,
              uid,
              relationsJson: normalizedRelationsJson,
            );
          }
          break;
        case 'none':
        default:
          break;
      }
    });
    _db.notifyDataChanged();
  }

  Future<void> deleteMemoFromLocalLibrary({required String memoUid}) async {
    final normalizedMemoUid = memoUid.trim();
    if (normalizedMemoUid.isEmpty) return;

    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      await OutboxDbPersistence.deleteForMemo(txn, normalizedMemoUid);
      await _deleteMemoByUid(txn, normalizedMemoUid);
    });
    _db.notifyDataChanged();
  }

  Future<void> deleteMemoAfterRecycleBinMove({
    required String memoUid,
    required List<String> draftAttachmentNames,
  }) async {
    final normalizedMemoUid = memoUid.trim();
    if (normalizedMemoUid.isEmpty) return;

    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      await MemoLifecycleDbPersistence.upsertMemoDeleteTombstone(
        txn,
        memoUid: normalizedMemoUid,
        state: AppDatabase.memoDeleteTombstoneStatePendingRemoteDelete,
      );
      await OutboxDbPersistence.deleteForMemo(txn, normalizedMemoUid);

      final now = DateTime.now().toUtc().millisecondsSinceEpoch;
      final attachmentItems = <Map<String, Object?>>[
        for (final attachmentName in draftAttachmentNames)
          if (attachmentName.trim().isNotEmpty)
            <String, Object?>{
              'type': 'delete_attachment',
              'payload': <String, Object?>{
                'attachment_name': attachmentName.trim(),
                'memo_uid': normalizedMemoUid,
              },
            },
      ];
      if (attachmentItems.isNotEmpty) {
        await OutboxDbPersistence.enqueueBatch(
          txn,
          items: attachmentItems,
          createdTimeMs: now,
        );
      }

      await _deleteMemoByUid(txn, normalizedMemoUid);
      await OutboxDbPersistence.insertItem(
        txn,
        type: 'delete_memo',
        payload: <String, Object?>{'uid': normalizedMemoUid, 'force': false},
        createdTimeMs: now,
      );
    });
    _db.notifyDataChanged();
  }

  Future<void> upsertMemoReminder({
    required String memoUid,
    required String mode,
    required String timesJson,
  }) async {
    final sqlite = await _db.db;
    await MemoAuxiliaryDbPersistence.upsertMemoReminder(
      sqlite,
      memoUid: memoUid,
      mode: mode,
      timesJson: timesJson,
    );
    _db.notifyDataChanged();
  }

  Future<void> deleteMemoReminder(String memoUid) async {
    final sqlite = await _db.db;
    await MemoAuxiliaryDbPersistence.deleteMemoReminder(sqlite, memoUid);
    _db.notifyDataChanged();
  }

  Future<void> upsertComposeDraftRow(Map<String, Object?> row) async {
    final sqlite = await _db.db;
    await ComposeDraftDbPersistence.upsertRow(sqlite, row);
    _db.notifyDataChanged();
  }

  Future<void> replaceComposeDraftRows({
    required String workspaceKey,
    required List<Map<String, Object?>> rows,
  }) async {
    final sqlite = await _db.db;
    await sqlite.transaction(
      (txn) => ComposeDraftDbPersistence.replaceRowsInExecutor(
        txn,
        workspaceKey: workspaceKey,
        rows: rows,
      ),
    );
    _db.notifyDataChanged();
  }

  Future<void> deleteComposeDraft(String uid) async {
    final sqlite = await _db.db;
    await ComposeDraftDbPersistence.deleteRow(sqlite, uid);
    _db.notifyDataChanged();
  }

  Future<void> deleteComposeDraftsByWorkspace(String workspaceKey) async {
    final sqlite = await _db.db;
    await ComposeDraftDbPersistence.deleteRowsByWorkspace(sqlite, workspaceKey);
    _db.notifyDataChanged();
  }

  Future<void> upsertCollectionReaderProgressRow(
    Map<String, Object?> row,
  ) async {
    final sqlite = await _db.db;
    await CollectionDbPersistence.upsertReaderProgressRow(sqlite, row);
  }

  Future<void> deleteCollectionReaderProgress(String collectionId) async {
    final sqlite = await _db.db;
    await CollectionDbPersistence.deleteReaderProgress(sqlite, collectionId);
  }

  Future<void> upsertCollectionArticleFlowProgressRow(
    Map<String, Object?> row,
  ) async {
    final sqlite = await _db.db;
    await CollectionDbPersistence.upsertArticleFlowProgressRow(sqlite, row);
  }

  Future<void> deleteCollectionArticleFlowProgress(String collectionId) async {
    final sqlite = await _db.db;
    await CollectionDbPersistence.deleteArticleFlowProgress(
      sqlite,
      collectionId,
    );
  }

  Future<int> insertRecycleBinItem({
    required String itemType,
    required String memoUid,
    required String summary,
    required String payloadJson,
    required int deletedTime,
    required int expireTime,
  }) async {
    final sqlite = await _db.db;
    final id = await MemoLifecycleDbPersistence.insertRecycleBinItem(
      sqlite,
      itemType: itemType,
      memoUid: memoUid,
      summary: summary,
      payloadJson: payloadJson,
      deletedTime: deletedTime,
      expireTime: expireTime,
    );
    _db.notifyDataChanged();
    return id;
  }

  Future<void> deleteRecycleBinItemById(int id) async {
    final sqlite = await _db.db;
    await MemoLifecycleDbPersistence.deleteRecycleBinItemById(sqlite, id);
    _db.notifyDataChanged();
  }

  Future<void> setRecycleBinItemExpireTime({
    required int id,
    required int expireTimeMs,
  }) async {
    final sqlite = await _db.db;
    await MemoLifecycleDbPersistence.setRecycleBinItemExpireTime(
      sqlite,
      id: id,
      expireTimeMs: expireTimeMs,
    );
    _db.notifyDataChanged();
  }

  /// Removes the entry [id] if the bin still holds it under [memoUid], the
  /// name a caller read on it. Returns whether it did.
  Future<bool> deleteRecycleBinItemIfCurrent({
    required int id,
    required String memoUid,
  }) async {
    final sqlite = await _db.db;
    final deleted = await sqlite.transaction(
      (txn) => MemoLifecycleDbPersistence.deleteRecycleBinItemIfCurrent(
        txn,
        id: id,
        memoUid: memoUid,
      ),
    );
    if (deleted) _db.notifyDataChanged();
    return deleted;
  }

  Future<void> clearRecycleBinItems() async {
    final sqlite = await _db.db;
    await MemoLifecycleDbPersistence.clearRecycleBinItems(sqlite);
    _db.notifyDataChanged();
  }

  Future<int> upsertImportHistory({
    required String source,
    required String fileMd5,
    required String fileName,
    required int status,
    required int memoCount,
    required int attachmentCount,
    required int failedCount,
    String? error,
  }) async {
    final sqlite = await _db.db;
    final id = await MemoAuxiliaryDbPersistence.upsertImportHistory(
      sqlite,
      source: source,
      fileMd5: fileMd5,
      fileName: fileName,
      status: status,
      memoCount: memoCount,
      attachmentCount: attachmentCount,
      failedCount: failedCount,
      error: error,
    );
    _db.notifyDataChanged();
    return id;
  }

  Future<void> updateImportHistory({
    required int id,
    required int status,
    required int memoCount,
    required int attachmentCount,
    required int failedCount,
    String? error,
  }) async {
    final sqlite = await _db.db;
    await MemoAuxiliaryDbPersistence.updateImportHistory(
      sqlite,
      id: id,
      status: status,
      memoCount: memoCount,
      attachmentCount: attachmentCount,
      failedCount: failedCount,
      error: error,
    );
    _db.notifyDataChanged();
  }

  Future<int> enqueueOutbox({
    required String type,
    required Map<String, dynamic> payload,
  }) async {
    final sqlite = await _db.db;
    final id = await OutboxDbPersistence.insertItem(
      sqlite,
      type: type,
      payload: payload,
      createdTimeMs: DateTime.now().toUtc().millisecondsSinceEpoch,
    );
    _db.notifyDataChanged();
    return id;
  }

  Future<int> enqueueOutboxBatch({
    required List<Map<String, Object?>> items,
  }) async {
    if (items.isEmpty) return 0;
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      await OutboxDbPersistence.enqueueBatch(
        txn,
        items: items,
        createdTimeMs: DateTime.now().toUtc().millisecondsSinceEpoch,
      );
    });
    _db.notifyDataChanged();
    return items.length;
  }

  Future<Map<String, dynamic>?> claimNextOutboxRunnable({int? nowMs}) async {
    final sqlite = await _db.db;
    final now = nowMs ?? DateTime.now().toUtc().millisecondsSinceEpoch;
    final claimed = await sqlite.transaction<Map<String, dynamic>?>((
      txn,
    ) async {
      return OutboxDbPersistence.claimNextRunnable(txn, nowMs: now);
    });
    if (claimed != null) {
      _db.notifyDataChanged();
    }
    return claimed;
  }

  Future<Map<String, dynamic>?> claimOutboxTaskById(
    int id, {
    int? nowMs,
  }) async {
    final sqlite = await _db.db;
    final now = nowMs ?? DateTime.now().toUtc().millisecondsSinceEpoch;
    final claimed = await sqlite.transaction<Map<String, dynamic>?>((
      txn,
    ) async {
      return OutboxDbPersistence.claimTaskById(txn, id, nowMs: now);
    });
    if (claimed != null) {
      _db.notifyDataChanged();
    }
    return claimed;
  }

  Future<int> recoverOutboxRunningTasks() async {
    final sqlite = await _db.db;
    final updated = await OutboxDbPersistence.recoverRunningTasks(sqlite);
    if (updated > 0) {
      _db.notifyDataChanged();
    }
    return updated;
  }

  Future<void> markOutboxDone(int id) async {
    final sqlite = await _db.db;
    await OutboxDbPersistence.markDone(sqlite, id);
    _db.notifyDataChanged();
  }

  Future<void> acknowledgeOutboxMemoBody(
    int id,
    String memoUid, {
    required String acknowledgedContent,
    required bool? confirmedPinned,
    required bool wrotePin,
    required bool locationAcknowledged,
    bool pauseLocationRecovery = false,
    bool onlySnapshotsWithoutFormat = false,
  }) async {
    final uid = memoUid.trim();
    if (uid.isEmpty) return;
    final sqlite = await _db.db;
    final changed = await sqlite.transaction(
      (txn) => OutboxDbPersistence.supersedeOlderMemoBodies(
        txn,
        acknowledgedId: id,
        memoUid: uid,
        acknowledgedContent: acknowledgedContent,
        confirmedPinned: confirmedPinned,
        wrotePin: wrotePin,
        locationAcknowledged: locationAcknowledged,
        pauseLocationRecovery: pauseLocationRecovery,
        onlySnapshotsWithoutFormat: onlySnapshotsWithoutFormat,
      ),
    );
    if (changed) _db.notifyDataChanged();
  }

  Future<void> supersedeOlderOutboxFieldIntents(
    int id,
    String memoUid, {
    required Map<String, dynamic> delivered,
    bool leaveEarlierBuildPayloads = false,
  }) async {
    final uid = memoUid.trim();
    if (uid.isEmpty || delivered.isEmpty) return;
    final sqlite = await _db.db;
    final changed = await sqlite.transaction(
      (txn) => OutboxDbPersistence.supersedeOlderFieldIntents(
        txn,
        acknowledgedId: id,
        memoUid: uid,
        delivered: delivered,
        leaveEarlierBuildPayloads: leaveEarlierBuildPayloads,
      ),
    );
    if (changed) _db.notifyDataChanged();
  }

  /// In one transaction: stores [copy] (a memo row, see
  /// [AppDatabase.keepQueuedMemoBodiesAsCopy]) with [createPayload], the task
  /// that creates it on the server, and gives up the bodies queued for
  /// [memoUid] ([OutboxDbPersistence.giveUpQueuedMemoBodies]). Returns the
  /// running task's payload as it now is.
  Future<Map<String, dynamic>?> keepQueuedMemoBodiesAsCopy({
    required String memoUid,
    required int runningOutboxId,
    required String serverContent,
    required Map<String, dynamic> copy,
    Map<String, dynamic>? createPayload,
    bool leaveEarlierBuildFlags = false,
  }) async {
    final sqlite = await _db.db;
    final running = await sqlite.transaction((txn) async {
      final location = copy['location'];
      final displayTimeSec = copy['display_time'];
      await _upsertMemo(
        txn,
        uid: copy['uid'] as String,
        content: copy['content'] as String,
        visibility: copy['visibility'] as String,
        pinned: copy['pinned'] == true,
        state: copy['state'] as String,
        createTimeSec: copy['create_time'] as int,
        displayTimeSec: displayTimeSec,
        preserveDisplayTime: false,
        updateTimeSec: copy['update_time'] as int,
        tags: [
          for (final tag in (copy['tags'] as List? ?? const []))
            if (tag is String) tag,
        ],
        attachments: [
          for (final attachment in (copy['attachments'] as List? ?? const []))
            if (attachment is Map) attachment.cast<String, dynamic>(),
        ],
        location: location is Map
            ? MemoLocation.fromJson(location.cast<String, dynamic>())
            : null,
        relationCount: copy['relation_count'] as int? ?? 0,
        syncState: 1,
      );
      if (createPayload != null) {
        await OutboxDbPersistence.enqueueBatch(
          txn,
          items: [
            {'type': 'create_memo', 'payload': createPayload},
          ],
          createdTimeMs: DateTime.now().toUtc().millisecondsSinceEpoch,
        );
      }
      return OutboxDbPersistence.giveUpQueuedMemoBodies(
        txn,
        memoUid: memoUid,
        runningId: runningOutboxId,
        serverContent: serverContent,
        leaveEarlierBuildFlags: leaveEarlierBuildFlags,
      );
    });
    _db.notifyDataChanged();
    return running;
  }

  Future<int> rewriteRunningOutboxPayload(
    int id,
    Map<String, dynamic> payload,
  ) async {
    final sqlite = await _db.db;
    final rewritten = await sqlite.transaction(
      (txn) => OutboxDbPersistence.rewriteRunningPayload(txn, id, payload),
    );
    if (rewritten > 0) _db.notifyDataChanged();
    return rewritten;
  }

  /// [memoUpdateUid] is the memo of a completed `update_memo` that is free
  /// to mark it synced. A task that left that to its uploads passes the memo
  /// as [memoUpdateUidUnlessWaitingForUploads] instead: it counts when the
  /// row stopped waiting while the task ran.
  ///
  /// [uploadOfMemo] is the memo of a completed `upload_attachment`; see
  /// [OutboxDbPersistence.releaseEditsWaitingForUploads]. With
  /// [uploadMarksMemoSynced], the upload was the one to mark the memo
  /// synced, which it leaves to an edit of the memo that is still queued.
  /// With [uploadLeftAttachmentList], its file is on the server and the
  /// memo's attachment list is left to a task that is still queued.
  Future<void> completeOutboxTask(
    int id, {
    String? memoUpdateUid,
    String? memoUpdateUidUnlessWaitingForUploads,
    String? uploadOfMemo,
    bool uploadMarksMemoSynced = false,
    bool uploadLeftAttachmentList = false,
    String? locationAckUid,
    bool protectPendingLocations = false,
    bool keepUnsyncedWhileUpdatesQueued = false,
  }) async {
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      if (locationAckUid != null) {
        await OutboxDbPersistence.retireOlderLocationOnlyTasks(
          txn,
          acknowledgedId: id,
          memoUid: locationAckUid,
        );
      }
      var uid = memoUpdateUid?.trim();
      if (memoUpdateUidUnlessWaitingForUploads != null) {
        final stored = await OutboxDbPersistence.readPayload(txn, id);
        final payload = stored == null
            ? null
            : OutboxDbPersistence.decodePayload(stored);
        if (payload != null &&
            payload[UpdateMemoOutboxPayload.hasPendingAttachmentsKey] != true) {
          uid = memoUpdateUidUnlessWaitingForUploads.trim();
        }
      }
      await OutboxDbPersistence.completeTask(txn, id);
      if (uploadOfMemo != null) {
        await OutboxDbPersistence.releaseEditsWaitingForUploads(
          txn,
          memoUid: uploadOfMemo,
          uploadId: id,
          attachmentListOwed: uploadLeftAttachmentList,
          nowMs: DateTime.now().toUtc().millisecondsSinceEpoch,
        );
        if (uploadMarksMemoSynced &&
            !await OutboxDbPersistence.hasPendingTaskForMemo(
              txn,
              uploadOfMemo,
              types: const {'update_memo'},
              includeReviewOnly: false,
            )) {
          await MemoWriteDbPersistence.updateMemoSyncState(
            txn,
            uploadOfMemo.trim(),
            syncState: 0,
          );
        }
      }
      if (uid == null || uid.isEmpty) return;
      // The ACK belongs to this task; later queued body edits belong to the
      // local row. Decide after removing the acknowledged task, atomically
      // with its removal and with local edits that enqueue a new body update.
      final hasPendingAttachments =
          await OutboxDbPersistence.hasPendingTaskForMemo(
            txn,
            uid,
            types: const {'upload_attachment', 'delete_attachment'},
          );
      if (hasPendingAttachments) return;
      // Another queued write of this memo still owes the server a field. The
      // row stays unsynced so that a pull cannot undo that field locally.
      // The guarded families do not ask for this: there a queued metadata
      // write does not hold back a pull.
      if (keepUnsyncedWhileUpdatesQueued &&
          await OutboxDbPersistence.hasPendingTaskForMemo(
            txn,
            uid,
            types: const {'update_memo'},
            includeReviewOnly: false,
          )) {
        return;
      }
      final pendingContent =
          await OutboxDbPersistence.listPendingMemoContentSyncStates(
            txn,
            includeLocations: protectPendingLocations,
          );
      if (!pendingContent.containsKey(uid)) {
        await MemoWriteDbPersistence.updateMemoSyncState(
          txn,
          uid,
          syncState: 0,
        );
      }
    });
    _db.notifyDataChanged();
  }

  Future<void> markOutboxError(int id, {required String error}) async {
    final sqlite = await _db.db;
    await OutboxDbPersistence.markError(sqlite, id, error: error);
    _db.notifyDataChanged();
  }

  Future<void> markOutboxRetryScheduled(
    int id, {
    required String error,
    required int retryAtMs,
  }) async {
    final sqlite = await _db.db;
    await OutboxDbPersistence.markRetryScheduled(
      sqlite,
      id,
      error: error,
      retryAtMs: retryAtMs,
    );
    _db.notifyDataChanged();
  }

  Future<void> markOutboxQuarantined(
    int id, {
    required String error,
    required String failureCode,
    required String failureKind,
    bool incrementAttempts = true,
  }) async {
    final sqlite = await _db.db;
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    await OutboxDbPersistence.markQuarantined(
      sqlite,
      id,
      error: error,
      failureCode: failureCode,
      failureKind: failureKind,
      quarantinedAtMs: now,
      incrementAttempts: incrementAttempts,
    );
    _db.notifyDataChanged();
  }

  Future<void> markOutboxRetryPending(int id, {required String error}) async {
    await markOutboxRetryScheduled(
      id,
      error: error,
      retryAtMs: DateTime.now().toUtc().millisecondsSinceEpoch,
    );
  }

  Future<int> retryOutboxErrors({String? memoUid}) async {
    final sqlite = await _db.db;
    final retried = await OutboxDbPersistence.retryErrors(
      sqlite,
      memoUid: memoUid,
    );
    if (retried > 0) {
      _db.notifyDataChanged();
    }
    return retried;
  }

  Future<void> retryOutboxItem(int id) async {
    final sqlite = await _db.db;
    await OutboxDbPersistence.retryItem(sqlite, id);
    _db.notifyDataChanged();
  }

  Future<void> deleteOutbox(int id) async {
    final sqlite = await _db.db;
    await OutboxDbPersistence.deleteById(sqlite, id);
    _db.notifyDataChanged();
  }

  Future<int> deleteOutboxItems(List<int> ids) async {
    if (ids.isEmpty) return 0;
    final sqlite = await _db.db;
    final deleted = await OutboxDbPersistence.deleteItems(sqlite, ids);
    if (deleted > 0) {
      _db.notifyDataChanged();
    }
    return deleted;
  }

  /// Deletes queued tasks of [memoUid], as the user asked. Deleting gives up
  /// what those tasks had not delivered, with one exception that keeps the
  /// result of the build before field intents: a body, audience or pin stays
  /// to be sent when a later task of the memo already carries that value.
  /// That build sent every value a task carried, so there the later task
  /// delivered it.
  ///
  /// The later task is told to send the value it carries. When it is being
  /// sent already, its row no longer decides what goes out; then a task
  /// queued behind it sends that value. No value is rewritten.
  Future<void> deleteOutboxItemsKeepingLaterSnapshots({
    required String memoUid,
    required List<int> ids,
  }) async {
    if (ids.isEmpty) return;
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      final rows = await OutboxDbPersistence.listByMemoUid(
        txn,
        memoUid.trim(),
        states: OutboxDbPersistence.activeStates.toSet(),
      );
      final removedUploads = [
        for (final row in rows)
          if (row['type'] == 'upload_attachment' && ids.contains(row['id']))
            row['id'] as int,
      ];
      final tasks =
          <
            ({int id, bool removed, bool running, Map<String, dynamic> payload})
          >[
            for (final row in rows)
              if (OutboxDbPersistence.isCarriableUpdateMemo(row))
                (
                  id: row['id'] as int,
                  removed: ids.contains(row['id']),
                  running: row['state'] == OutboxDbPersistence.stateRunning,
                  payload: OutboxDbPersistence.decodePayload(
                    row['payload'] as String,
                  )!,
                ),
          ];
      await OutboxDbPersistence.deleteItems(txn, ids);

      final rewritten = <int, Map<String, dynamic>>{};
      // Fields to send behind a running task, by the id of that task.
      final behindRunning = <int, Set<UpdateMemoSnapshotField>>{};
      Map<String, dynamic> payloadOf(
        ({int id, bool removed, bool running, Map<String, dynamic> payload})
        task,
      ) => rewritten[task.id] ?? task.payload;
      for (final field in UpdateMemoOutboxPayload.snapshotFields) {
        for (final removed in tasks.where((task) => task.removed)) {
          if (!UpdateMemoOutboxPayload.intends(removed.payload, field)) {
            continue;
          }
          final later = tasks.where(
            (task) => !task.removed && task.id > removed.id,
          );
          if (later.any(
            (task) => UpdateMemoOutboxPayload.intends(payloadOf(task), field),
          )) {
            continue; // A later task sends the field anyway.
          }
          final carriers = later.where(
            (task) =>
                UpdateMemoOutboxPayload.carriesUnsent(payloadOf(task), field),
          );
          final carrier = carriers.where((task) => !task.running).firstOrNull;
          if (carrier != null) {
            rewritten[carrier.id] = UpdateMemoOutboxPayload.sendingCarried(
              payloadOf(carrier),
              field,
            );
            continue;
          }
          // The sync worker already read a running task: it sends the field
          // neither now nor, having read the same row, after a restart.
          final running = carriers.firstOrNull;
          if (running != null) {
            (behindRunning[running.id] ??= {}).add(field);
          }
        }
      }
      for (final entry in rewritten.entries) {
        await OutboxDbPersistence.rewritePayload(txn, entry.key, entry.value);
      }
      for (final task in tasks) {
        final fields = behindRunning[task.id];
        if (fields == null) continue;
        await OutboxDbPersistence.insertItem(
          txn,
          type: 'update_memo',
          payload: UpdateMemoOutboxPayload.sendingCarriedAfter(
            task.payload,
            fields,
          ),
          createdTimeMs: DateTime.now().toUtc().millisecondsSinceEpoch,
        );
      }
      if (removedUploads.isNotEmpty) {
        await OutboxDbPersistence.releaseEditsWaitingForUploads(
          txn,
          memoUid: memoUid,
          uploadId: removedUploads.reduce((a, b) => a > b ? a : b),
          attachmentListOwed: rows.any(
            (row) =>
                removedUploads.contains(row['id']) &&
                OutboxDbPersistence.decodePayload(
                      row['payload'] as String,
                    )?[OutboxDbPersistence.uploadOwesAttachmentListKey] ==
                    true,
          ),
          nowMs: DateTime.now().toUtc().millisecondsSinceEpoch,
        );
      }
    });
    _db.notifyDataChanged();
  }

  Future<void> deleteOutboxForMemo(String memoUid) async {
    final sqlite = await _db.db;
    final deleted = await OutboxDbPersistence.deleteForMemo(sqlite, memoUid);
    if (deleted > 0) {
      _db.notifyDataChanged();
    }
  }

  Future<void> clearOutbox() async {
    final sqlite = await _db.db;
    await OutboxDbPersistence.clear(sqlite);
    _db.notifyDataChanged();
  }

  Future<TagEntity> createTag({
    required String name,
    int? parentId,
    bool pinned = false,
    String? colorHex,
  }) async {
    final normalizedName = _normalizeTagName(name);
    final normalizedColor = normalizeTagColorHex(colorHex);
    final sqlite = await _db.db;
    late TagEntity created;
    await sqlite.transaction((txn) async {
      if (parentId != null) {
        final parent = await TagDbPersistence.loadTag(txn, parentId);
        if (parent == null) {
          throw StateError('Parent tag not found');
        }
      }
      await TagDbPersistence.ensureUniqueName(
        txn,
        name: normalizedName,
        parentId: parentId,
        excludeId: null,
      );
      final parentPath = parentId == null
          ? null
          : (await TagDbPersistence.loadTag(txn, parentId))?.path;
      if (parentId != null && (parentPath == null || parentPath.isEmpty)) {
        throw StateError('Parent tag not found');
      }
      final path = parentPath == null || parentPath.isEmpty
          ? normalizedName
          : '$parentPath/$normalizedName';
      final now = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
      final id = await TagDbPersistence.insertTagRow(
        txn,
        name: normalizedName,
        parentId: parentId,
        path: path,
        pinned: pinned,
        colorHex: normalizedColor,
        createTimeSec: now,
        updateTimeSec: now,
      );
      created = TagEntity(
        id: id,
        name: normalizedName,
        path: path,
        parentId: parentId,
        pinned: pinned,
        colorHex: normalizedColor,
        createTimeSec: now,
        updateTimeSec: now,
      );
    });
    _db.notifyDataChanged();
    return created;
  }

  Future<TagEntity> updateTag({
    required int id,
    String? name,
    Object? parentId = noParentChange,
    bool? pinned,
    String? colorHex,
  }) async {
    final sqlite = await _db.db;
    late TagEntity updated;
    await sqlite.transaction((txn) async {
      final current = await TagDbPersistence.loadTag(txn, id);
      if (current == null) {
        throw StateError('Tag not found');
      }
      final nextName = name == null ? current.name : _normalizeTagName(name);
      final nextParentId = identical(parentId, noParentChange)
          ? current.parentId
          : parentId as int?;
      final nextPinned = pinned ?? current.pinned;
      final nextColor = colorHex == null
          ? current.colorHex
          : normalizeTagColorHex(colorHex);

      await TagDbPersistence.assertNoCycle(txn, id, nextParentId);
      await TagDbPersistence.ensureUniqueName(
        txn,
        name: nextName,
        parentId: nextParentId,
        excludeId: id,
      );

      final parentPath = nextParentId == null
          ? null
          : (await TagDbPersistence.loadTag(txn, nextParentId))?.path;
      if (nextParentId != null && (parentPath == null || parentPath.isEmpty)) {
        throw StateError('Parent tag not found');
      }
      final newPath = parentPath == null || parentPath.isEmpty
          ? nextName
          : '$parentPath/$nextName';
      final now = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;

      if (newPath == current.path) {
        await TagDbPersistence.updateTagValues(txn, id, {
          'name': nextName,
          'parent_id': nextParentId,
          'pinned': nextPinned ? 1 : 0,
          'color_hex': nextColor,
          'update_time': now,
        });
      } else {
        final descendants = await TagDbPersistence.listSubtreeRows(
          txn,
          current.path,
        );
        final subtreeIds = <int>{};
        final newPaths = <int, String>{};
        for (final row in descendants) {
          final tagId = _readInt(row['id']) ?? 0;
          final oldPath = row['path'] as String? ?? '';
          if (tagId <= 0 || oldPath.isEmpty) continue;
          subtreeIds.add(tagId);
          final suffix = oldPath == current.path
              ? ''
              : oldPath.substring(current.path.length);
          final updatedPath = '$newPath$suffix';
          newPaths[tagId] = updatedPath;
        }

        for (final entry in newPaths.entries) {
          final existingId = await TagDbPersistence.findTagIdByPath(
            txn,
            entry.value,
          );
          if (existingId > 0 && !subtreeIds.contains(existingId)) {
            throw StateError('Tag path already exists');
          }
        }

        for (final row in descendants) {
          final tagId = _readInt(row['id']) ?? 0;
          final oldPath = row['path'] as String? ?? '';
          if (tagId <= 0 || oldPath.isEmpty) continue;
          await TagDbPersistence.insertAliasRow(
            txn,
            tagId: tagId,
            alias: oldPath,
            createdTimeSec: now,
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }

        final newPathForTag = newPaths[id] ?? newPath;
        await TagDbPersistence.updateTagValues(txn, id, {
          'name': nextName,
          'parent_id': nextParentId,
          'path': newPathForTag,
          'pinned': nextPinned ? 1 : 0,
          'color_hex': nextColor,
          'update_time': now,
        });

        for (final entry in newPaths.entries) {
          final tagId = entry.key;
          if (tagId == id) continue;
          await TagDbPersistence.updateTagValues(txn, tagId, {
            'path': entry.value,
            'update_time': now,
          });
        }

        final memoUids = await TagDbPersistence.listMemoUidsByTagIds(
          txn,
          subtreeIds.toList(growable: false),
        );
        for (final memoUid in memoUids) {
          final paths = await TagDbPersistence.listTagPathsForMemo(
            txn,
            memoUid,
          );
          await _db.updateMemoTagsText(txn, memoUid, paths);
        }
      }

      updated = (await TagDbPersistence.loadTag(txn, id)) ?? current;
    });
    _db.notifyDataChanged();
    return updated;
  }

  Future<void> deleteTag(int id) async {
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      final current = await TagDbPersistence.loadTag(txn, id);
      if (current == null) return;
      final parentId = current.parentId;
      final parentPath = parentId == null
          ? ''
          : (await TagDbPersistence.loadTag(txn, parentId))?.path ?? '';

      final descendants = await TagDbPersistence.listDescendantRows(
        txn,
        current.path,
      );

      final affectedIds = <int>{id};
      final newPaths = <int, String>{};
      for (final row in descendants) {
        final tagId = _readInt(row['id']) ?? 0;
        final oldPath = row['path'] as String? ?? '';
        if (tagId <= 0 || oldPath.isEmpty) continue;
        affectedIds.add(tagId);
        final suffix = oldPath.substring(current.path.length + 1);
        final updatedPath = parentPath.isEmpty ? suffix : '$parentPath/$suffix';
        newPaths[tagId] = updatedPath;
      }

      for (final entry in newPaths.entries) {
        final existingId = await TagDbPersistence.findTagIdByPath(
          txn,
          entry.value,
        );
        if (existingId > 0 && !affectedIds.contains(existingId)) {
          throw StateError('Tag path already exists');
        }
      }

      final now = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
      for (final row in descendants) {
        final tagId = _readInt(row['id']) ?? 0;
        final oldPath = row['path'] as String? ?? '';
        if (tagId <= 0 || oldPath.isEmpty) continue;
        await TagDbPersistence.insertAliasRow(
          txn,
          tagId: tagId,
          alias: oldPath,
          createdTimeSec: now,
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }

      final directChildren = <int>{};
      for (final row in descendants) {
        final tagId = _readInt(row['id']) ?? 0;
        final parent = _readInt(row['parent_id']) ?? 0;
        if (tagId > 0 && parent == id) {
          directChildren.add(tagId);
        }
      }
      for (final entry in newPaths.entries) {
        final tagId = entry.key;
        final isDirectChild = directChildren.contains(tagId);
        await TagDbPersistence.updateTagValues(txn, tagId, {
          'path': entry.value,
          'update_time': now,
          if (isDirectChild) 'parent_id': parentId,
        });
      }

      final memoUids = await TagDbPersistence.listMemoUidsByTagIds(
        txn,
        affectedIds.toList(growable: false),
      );

      await TagDbPersistence.deleteTagById(txn, id);

      for (final memoUid in memoUids) {
        final paths = await TagDbPersistence.listTagPathsForMemo(txn, memoUid);
        await _db.updateMemoTagsText(txn, memoUid, paths);
      }
    });
    _db.notifyDataChanged();
  }

  Future<void> applyTagSnapshot(TagSnapshot snapshot) async {
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      final existingSnapshot = await TagDbPersistence.readSnapshot(txn);
      final existingTags = existingSnapshot.tags;
      final existingAliases = existingSnapshot.aliases;
      final existingTagsByPath = <String, TagEntity>{
        for (final tag in existingTags)
          if (tag.path.trim().isNotEmpty) tag.path: tag,
      };
      final existingTagsById = <int, TagEntity>{
        for (final tag in existingTags)
          if (tag.id > 0) tag.id: tag,
      };
      final existingAliasesByPath = <String, List<TagAliasRecord>>{};
      for (final alias in existingAliases) {
        final tag = existingTagsById[alias.tagId];
        if (tag == null || tag.path.trim().isEmpty) continue;
        existingAliasesByPath
            .putIfAbsent(tag.path, () => <TagAliasRecord>[])
            .add(alias);
      }

      await TagDbPersistence.deleteAllRowsForSnapshot(txn);

      for (final tag in snapshot.tags) {
        await TagDbPersistence.insertTagEntity(
          txn,
          tag,
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      for (final alias in snapshot.aliases) {
        await TagDbPersistence.insertAliasRecord(
          txn,
          alias,
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }

      final memos = await MemoQueryDbPersistence.listMemoUidTagRows(txn);
      for (final row in memos) {
        final uid = row['uid'];
        if (uid is! String || uid.trim().isEmpty) continue;
        final tagsText = (row['tags'] as String?) ?? '';
        final tags = tagsText
            .split(' ')
            .map((t) => t.trim())
            .where((t) => t.isNotEmpty)
            .toList(growable: false);
        final resolved = <String, int>{};
        for (final tag in tags) {
          var entry = await TagDbPersistence.findResolvedTag(txn, tag);
          entry ??= await TagDbPersistence.restoreTagFromExisting(
            txn,
            tag,
            existingTagsByPath: existingTagsByPath,
            existingTagsById: existingTagsById,
            existingAliasesByPath: existingAliasesByPath,
          );
          entry ??= await TagDbPersistence.resolvePath(txn, tag);
          if (entry == null) continue;
          final resolvedEntry = entry;
          resolved.putIfAbsent(resolvedEntry.path, () => resolvedEntry.id);
        }
        await TagDbPersistence.updateMemoTagsMapping(
          txn,
          uid,
          resolved.values.toList(growable: false),
        );
        await _db.updateMemoTagsText(
          txn,
          uid,
          resolved.keys.toList(growable: false),
        );
      }
    });
    _db.notifyDataChanged();
  }

  String _normalizeTagName(String raw) {
    final normalized = normalizeTagPath(raw);
    if (normalized.isEmpty) {
      throw StateError('Tag name is empty');
    }
    if (normalized.contains('/')) {
      throw StateError('Tag name cannot contain "/"');
    }
    return normalized;
  }

  int? _readInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  Future<void> _renameMemoUid(
    DatabaseExecutor executor, {
    required String oldUid,
    required String newUid,
  }) async {
    await MemoWriteDbPersistence.renameMemoUidRow(
      executor,
      oldUid: oldUid,
      newUid: newUid,
    );
    await MemoAuxiliaryDbPersistence.renameMemoReminderUid(
      executor,
      oldUid: oldUid,
      newUid: newUid,
    );
    await MemoCoreDbPersistence.renameAttachmentMemoUid(
      executor,
      oldUid: oldUid,
      newUid: newUid,
    );
    await MemoLifecycleDbPersistence.renameMemoUid(
      executor,
      oldUid: oldUid,
      newUid: newUid,
    );
  }

  Future<int> updatePendingCreateMemoContent({
    required String memoUid,
    required String content,
    String? visibility,
  }) async {
    final sqlite = await _db.db;
    final updatedCount =
        await OutboxDbPersistence.updatePendingCreateMemoContent(
          sqlite,
          memoUid: memoUid,
          content: content,
          visibility: visibility,
        );
    if (updatedCount > 0) {
      _db.notifyDataChanged();
    }
    return updatedCount;
  }

  Future<void> _removePendingAttachmentPlaceholder(
    DatabaseExecutor executor, {
    required String memoUid,
    required String attachmentUid,
  }) async {
    await MemoWriteDbPersistence.removePendingAttachmentPlaceholder(
      executor,
      memoUid: memoUid,
      attachmentUid: attachmentUid,
    );
  }

  Future<void> _upsertMemo(
    DatabaseExecutor executor, {
    required String uid,
    required String content,
    required String visibility,
    required bool pinned,
    required String state,
    required int createTimeSec,
    required Object? displayTimeSec,
    required bool preserveDisplayTime,
    required int updateTimeSec,
    required List<String> tags,
    required List<Map<String, dynamic>> attachments,
    required MemoLocation? location,
    int relationCount = 0,
    required int syncState,
    String? lastError,
  }) async {
    final locationPlaceholder = location?.placeholder;
    final locationLat = location?.latitude;
    final locationLng = location?.longitude;
    final normalizedDisplayTimeSec = _db.normalizeDisplayTimeSec(
      preserveDisplayTime ? null : displayTimeSec,
    );

    final reconciled = await MemoTagReconciler.reconcile(executor, tags);
    final canonicalTags = reconciled.canonicalPaths;
    final tagsText = reconciled.tagsText;

    final before = await _db.loadMemoSnapshotPayload(executor, uid);
    final rowId = await MemoWriteDbPersistence.upsertMemoRow(
      executor,
      MemoWriteRowDraft(
        uid: uid,
        content: content,
        visibility: visibility,
        pinned: pinned,
        state: state,
        createTimeSec: createTimeSec,
        displayTimeSec: normalizedDisplayTimeSec,
        preserveDisplayTime: preserveDisplayTime,
        updateTimeSec: updateTimeSec,
        tagsText: tagsText,
        attachments: attachments,
        locationPlaceholder: locationPlaceholder,
        locationLat: locationLat,
        locationLng: locationLng,
        relationCount: relationCount,
        syncState: syncState,
        lastError: lastError,
      ),
    );
    if (rowId <= 0) return;

    await MemoSearchDbPersistence.refreshFtsEntryForMemo(
      executor,
      rowId: rowId,
      memoUid: uid,
      content: content,
      tags: tagsText,
    );
    await MemoSearchDbPersistence.markDirty(
      executor,
      rowId: rowId,
      memoUid: uid,
    );

    await TagDbPersistence.updateMemoTagsMapping(
      executor,
      uid,
      reconciled.tagIds,
    );

    final after = _db.createMemoSnapshotPayload(
      state: state,
      createTimeSec: createTimeSec,
      content: content,
      tags: canonicalTags,
    );
    await _db.applyMemoCacheDeltaPayload(
      executor,
      before: before,
      after: after,
    );
  }

  /// With [keepVersions] the memo's version history stays: its recycle-bin
  /// entry answers for it.
  Future<void> _deleteMemoByUid(
    DatabaseExecutor executor,
    String uid, {
    bool keepVersions = false,
  }) async {
    final normalizedUid = uid.trim();
    if (normalizedUid.isEmpty) return;
    final before = await _db.loadMemoSnapshotPayload(executor, normalizedUid);
    final rowId = await MemoWriteDbPersistence.deleteMemoRowByUid(
      executor,
      normalizedUid,
    );
    if (keepVersions) {
      await MemoLifecycleDbPersistence.deleteMemoRelationsCache(
        executor,
        normalizedUid,
      );
    } else {
      await MemoLifecycleDbPersistence.deleteMemoLifecycleRowsForMemo(
        executor,
        normalizedUid,
      );
    }
    if (rowId != null && rowId > 0) {
      await MemoSearchDbPersistence.deleteFtsEntry(executor, rowId: rowId);
      await MemoSearchDbPersistence.deleteIndexEntry(
        executor,
        rowId: rowId,
        memoUid: normalizedUid,
      );
    }
    await _db.applyMemoCacheDeltaPayload(executor, before: before, after: null);
  }

  Future<void> _upsertMemoClipCard(
    DatabaseExecutor executor,
    MemoClipCardMetadata metadata,
  ) async {
    final memoUid = metadata.memoUid.trim();
    if (memoUid.isEmpty) return;

    await MemoAuxiliaryDbPersistence.upsertMemoClipCard(executor, metadata);

    final memoRow = await MemoWriteDbPersistence.getMemoSearchRefreshRow(
      executor,
      memoUid,
    );
    if (memoRow == null) return;
    await MemoSearchDbPersistence.refreshFtsEntryForMemo(
      executor,
      rowId: memoRow.rowId,
      memoUid: memoUid,
      content: memoRow.content,
      tags: memoRow.tags,
    );
    await MemoSearchDbPersistence.markDirty(
      executor,
      rowId: memoRow.rowId,
      memoUid: memoUid,
    );
  }

  Future<void> _deleteMemoClipCard(
    DatabaseExecutor executor,
    String memoUid,
  ) async {
    final normalizedUid = memoUid.trim();
    if (normalizedUid.isEmpty) return;

    await MemoAuxiliaryDbPersistence.deleteMemoClipCard(
      executor,
      normalizedUid,
    );

    final memoRow = await MemoWriteDbPersistence.getMemoSearchRefreshRow(
      executor,
      normalizedUid,
    );
    if (memoRow == null) return;
    await MemoSearchDbPersistence.refreshFtsEntryForMemo(
      executor,
      rowId: memoRow.rowId,
      memoUid: normalizedUid,
      content: memoRow.content,
      tags: memoRow.tags,
    );
    await MemoSearchDbPersistence.markDirty(
      executor,
      rowId: memoRow.rowId,
      memoUid: normalizedUid,
    );
  }

  Future<void> upsertMemoClipCard(MemoClipCardMetadata metadata) async {
    final trimmedMemoUid = metadata.memoUid.trim();
    if (trimmedMemoUid.isEmpty) return;
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      await _upsertMemoClipCard(txn, metadata);
    });
    _db.notifyDataChanged();
  }

  Future<void> deleteMemoClipCard(String memoUid) async {
    final trimmedMemoUid = memoUid.trim();
    if (trimmedMemoUid.isEmpty) return;
    final sqlite = await _db.db;
    await sqlite.transaction((txn) async {
      await _deleteMemoClipCard(txn, trimmedMemoUid);
    });
    _db.notifyDataChanged();
  }

  Future<void> upsertQuickClipRecoveryJob(QuickClipRecoveryJob job) async {
    final sqlite = await _db.db;
    await QuickClipRecoveryDbPersistence.upsertJob(sqlite, job);
    _db.notifyDataChanged();
  }

  Future<int> markQuickClipRecoveryJobRunning({
    required String memoUid,
    required DateTime now,
    String? lastError,
  }) async {
    final sqlite = await _db.db;
    final updated = await QuickClipRecoveryDbPersistence.markRunning(
      sqlite,
      memoUid: memoUid,
      now: now,
      lastError: lastError,
    );
    if (updated > 0) {
      _db.notifyDataChanged();
    }
    return updated;
  }

  Future<int> markQuickClipRecoveryJobCompleted({
    required String memoUid,
    required DateTime now,
  }) async {
    final sqlite = await _db.db;
    final updated = await QuickClipRecoveryDbPersistence.markCompleted(
      sqlite,
      memoUid: memoUid,
      now: now,
    );
    if (updated > 0) {
      _db.notifyDataChanged();
    }
    return updated;
  }

  Future<int> markQuickClipRecoveryJobAbandoned({
    required String memoUid,
    required DateTime now,
    String? lastError,
  }) async {
    final sqlite = await _db.db;
    final updated = await QuickClipRecoveryDbPersistence.markAbandoned(
      sqlite,
      memoUid: memoUid,
      now: now,
      lastError: lastError,
    );
    if (updated > 0) {
      _db.notifyDataChanged();
    }
    return updated;
  }

  Future<int> markQuickClipRecoveryJobFailed({
    required String memoUid,
    required DateTime now,
    String? lastError,
  }) async {
    final sqlite = await _db.db;
    final updated = await QuickClipRecoveryDbPersistence.markFailed(
      sqlite,
      memoUid: memoUid,
      now: now,
      lastError: lastError,
    );
    if (updated > 0) {
      _db.notifyDataChanged();
    }
    return updated;
  }

  Future<int> deleteTerminalQuickClipRecoveryJobs({
    required DateTime completedBefore,
    int limit = 100,
  }) async {
    final sqlite = await _db.db;
    final deleted =
        await QuickClipRecoveryDbPersistence.deleteTerminalJobsOlderThan(
          sqlite,
          completedBefore: completedBefore,
          limit: limit,
        );
    if (deleted > 0) {
      _db.notifyDataChanged();
    }
    return deleted;
  }
}
