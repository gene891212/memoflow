import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../models/memo_location.dart';
import 'update_memo_outbox_payload.dart';

final class OutboxDbPersistence {
  const OutboxDbPersistence._();

  static const int statePending = 0;
  static const int stateRunning = 1;
  static const int stateRetry = 2;
  static const int stateError = 3;
  static const int stateDone = 4;
  static const int stateQuarantined = 5;
  static const String supersededMemoBody = 'superseded_memo_body';
  static const String supersededMemoMetadata =
      'superseded_memo_metadata_review';
  static const String heldRecoveredLocation = 'recovered_memo_location_review';
  /// A task an earlier build held because it carried a location that
  /// build did not send to the server (0.31 on Android, the calendar
  /// releases). It is kept until the user retries or deletes it.
  static const String androidLocationWritePaused =
      'v031_android_location_write_paused';
  static const String recoveredLocationSourceKey = 'superseded_location_source';
  static const String locationBeforeEditKey =
      UpdateMemoOutboxPayload.locationBeforeEditKey;
  static const String _reviewOnlyKind = 'superseded_review_only';

  static bool isReviewHistoryCode(Object? code) =>
      code == supersededMemoBody || code == supersededMemoMetadata;

  static bool isNonRetryableReviewCode(Object? code) =>
      isReviewHistoryCode(code) || code == heldRecoveredLocation;

  static bool hasQueuedLocationField(Map<String, dynamic> payload) =>
      payload.containsKey('location') ||
      payload.containsKey('location_changed') ||
      payload.containsKey(locationBeforeEditKey) ||
      payload.containsKey(recoveredLocationSourceKey);

  static bool _hasOtherFieldIntent(
    Map<String, dynamic> payload, {
    bool? pinned,
    bool pinSuperseded = false,
  }) {
    // Only known snapshots, intent flags and the ordinary edit timestamp are
    // excluded. Do not silently retire unfamiliar or unsupported fields.
    const bodyKeys = {
      UpdateMemoOutboxPayload.uidKey,
      UpdateMemoOutboxPayload.intentFormatKey,
      UpdateMemoOutboxPayload.contentKey,
      UpdateMemoOutboxPayload.contentChangedKey,
      UpdateMemoOutboxPayload.contentBeforeEditKey,
      UpdateMemoOutboxPayload.visibilityKey,
      UpdateMemoOutboxPayload.visibilityChangedKey,
      UpdateMemoOutboxPayload.pinnedKey,
      UpdateMemoOutboxPayload.pinnedChangedKey,
      UpdateMemoOutboxPayload.acknowledgedFieldsKey,
      ...UpdateMemoOutboxPayload.updateTimeAliases,
      UpdateMemoOutboxPayload.locationKey,
      locationBeforeEditKey,
    };
    const visibilityChanged = UpdateMemoOutboxPayload.visibilityChangedKey;
    const pinnedChanged = UpdateMemoOutboxPayload.pinnedChangedKey;
    return payload.keys.any((key) => !bodyKeys.contains(key)) ||
        (payload.containsKey(visibilityChanged) &&
            payload[visibilityChanged] != false) ||
        (!pinSuperseded &&
            (payload.containsKey(UpdateMemoOutboxPayload.pinnedKey) ||
                payload[pinnedChanged] == true) &&
            payload[pinnedChanged] != false &&
            (pinned == null ||
                payload[UpdateMemoOutboxPayload.pinnedKey] != pinned));
  }

  static bool _hasUnresolvedSupersededMetadata(
    Map<String, Object?> row,
    Map<String, dynamic> payload,
  ) {
    if (row['failure_code'] == supersededMemoMetadata) return true;
    // Earlier candidates did not distinguish mixed rows from body-only history.
    return row['failure_code'] == supersededMemoBody &&
        row['failure_kind'] != _reviewOnlyKind &&
        (payload.containsKey(UpdateMemoOutboxPayload.locationKey) ||
            _hasOtherFieldIntent(payload));
  }

  static bool _isReviewOnly(
    Map<String, Object?> row,
    Map<String, dynamic> payload,
  ) =>
      row['failure_code'] == supersededMemoBody &&
      !_hasUnresolvedSupersededMetadata(row, payload);

  static const List<int> activeStates = <int>[
    statePending,
    stateRunning,
    stateRetry,
    stateError,
    stateQuarantined,
  ];

  /// Set on a queued upload when a file of its memo reached the server and
  /// the memo's attachment list is yet to be written.
  static const String uploadOwesAttachmentListKey = 'memo_attachment_list_owed';

  static const List<int> runnableStates = <int>[
    statePending,
    stateRunning,
    stateRetry,
  ];

  static const List<int> attentionStates = <int>[stateQuarantined, stateError];

  static Future<void> ensureTable(Database db) async {
    await db.execute('''
CREATE TABLE IF NOT EXISTS outbox (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  type TEXT NOT NULL,
  payload TEXT NOT NULL,
  state INTEGER NOT NULL DEFAULT 0,
  attempts INTEGER NOT NULL DEFAULT 0,
  last_error TEXT,
  failure_code TEXT,
  failure_kind TEXT,
  retry_at INTEGER,
  quarantined_at INTEGER,
  created_time INTEGER NOT NULL
);
''');
  }

  static Future<void> ensureRetryColumnAndNormalizeLegacyStates(
    Database db,
  ) async {
    await _ensureColumnExists(
      db,
      table: 'outbox',
      column: 'retry_at',
      definition: 'retry_at INTEGER',
    );
    await db.execute('UPDATE outbox SET state = $stateError WHERE state = 2;');
    await db.execute(
      'UPDATE outbox SET state = $statePending WHERE state = 1;',
    );
    await db.execute(
      'UPDATE outbox SET state = $statePending WHERE state NOT IN ($statePending, $stateRetry, $stateError, $stateDone);',
    );
  }

  static Future<void> ensureFailureMetadataColumns(Database db) async {
    await ensureTable(db);
    await _ensureColumnExists(
      db,
      table: 'outbox',
      column: 'failure_code',
      definition: 'failure_code TEXT',
    );
    await _ensureColumnExists(
      db,
      table: 'outbox',
      column: 'failure_kind',
      definition: 'failure_kind TEXT',
    );
    await _ensureColumnExists(
      db,
      table: 'outbox',
      column: 'quarantined_at',
      definition: 'quarantined_at INTEGER',
    );
  }

  static Future<void> migrateLegacyErrorChains(Database db) async {
    final rows = await db.query(
      'outbox',
      columns: const ['id', 'type', 'payload', 'state'],
      orderBy: 'id ASC',
    );
    if (rows.isEmpty) return;

    final legacyErrorIds = <int>[];
    final dependentIds = <int>[];
    final blockedMemoUids = <String>{};

    for (final row in rows) {
      final id = _readInt(row['id']);
      if (id == null || id <= 0) continue;

      final state = _readInt(row['state']);
      if (state == null) continue;

      final memoUid = extractMemoUidFromRow(row['type'], row['payload']);
      if (state == stateError) {
        legacyErrorIds.add(id);
        if (memoUid != null && memoUid.isNotEmpty) {
          blockedMemoUids.add(memoUid);
        }
        continue;
      }

      if (memoUid == null ||
          memoUid.isEmpty ||
          !blockedMemoUids.contains(memoUid)) {
        continue;
      }
      if (state == statePending ||
          state == stateRunning ||
          state == stateRetry) {
        dependentIds.add(id);
      }
    }

    for (final id in legacyErrorIds) {
      await db.rawUpdate(
        'UPDATE outbox SET state = ?, retry_at = NULL, failure_code = COALESCE(NULLIF(TRIM(failure_code), \'\'), ?), failure_kind = COALESCE(NULLIF(TRIM(failure_kind), \'\'), ?), quarantined_at = COALESCE(quarantined_at, created_time) WHERE id = ?',
        [stateQuarantined, 'legacy_error_migrated', 'fatal_immediate', id],
      );
    }

    for (final id in dependentIds) {
      await db.rawUpdate(
        'UPDATE outbox SET state = ?, retry_at = NULL, last_error = COALESCE(NULLIF(TRIM(last_error), \'\'), ?), failure_code = COALESCE(NULLIF(TRIM(failure_code), \'\'), ?), failure_kind = COALESCE(NULLIF(TRIM(failure_kind), \'\'), ?), quarantined_at = COALESCE(quarantined_at, created_time) WHERE id = ?',
        [
          stateQuarantined,
          'Blocked by quarantined memo root task',
          'blocked_by_quarantined_memo_root',
          'fatal_immediate',
          id,
        ],
      );
    }
  }

  static Future<List<Map<String, dynamic>>> listPending(
    DatabaseExecutor executor, {
    int limit = 50,
  }) {
    return executor.query(
      'outbox',
      where: 'state IN (?, ?, ?)',
      whereArgs: runnableStates,
      orderBy: 'id ASC',
      limit: limit,
    );
  }

  static Future<List<Map<String, dynamic>>> listAttention(
    DatabaseExecutor executor, {
    int limit = 50,
  }) async {
    final rows = await executor.query(
      'outbox',
      where: 'state IN (?, ?)',
      whereArgs: attentionStates,
      orderBy: 'COALESCE(quarantined_at, created_time) DESC, id DESC',
      limit: limit,
    );
    return rows.map(withDerivedAttentionFields).toList(growable: false);
  }

  static Future<int> countAttention(DatabaseExecutor executor) {
    return _countWhere(executor, 'state IN ($stateQuarantined, $stateError)');
  }

  static Future<int> countPending(DatabaseExecutor executor) {
    return _countWhere(
      executor,
      'state IN ($statePending, $stateRunning, $stateRetry)',
    );
  }

  static Future<int> countRetryable(DatabaseExecutor executor) {
    return _countWhere(
      executor,
      'state IN ($statePending, $stateRunning, $stateRetry)',
    );
  }

  static Future<int> countFailed(DatabaseExecutor executor) {
    return _countWhere(executor, 'state = $stateError');
  }

  static Future<int> countQuarantined(DatabaseExecutor executor) {
    return _countWhere(executor, 'state = $stateQuarantined');
  }

  static Future<List<Map<String, dynamic>>> listPendingByType(
    DatabaseExecutor executor,
    String type,
  ) {
    return executor.query(
      'outbox',
      columns: const ['id', 'payload'],
      where: 'state IN (?, ?, ?, ?, ?) AND type = ?',
      whereArgs: <Object?>[...activeStates, type],
      orderBy: 'id ASC',
    );
  }

  static Future<String?> readPayload(DatabaseExecutor executor, int id) async {
    final rows = await executor.query(
      'outbox',
      columns: const ['payload'],
      where: 'id = ? AND state IN (?, ?, ?, ?, ?)',
      whereArgs: [id, ...activeStates],
      limit: 1,
    );
    final raw = rows.firstOrNull?['payload'];
    return raw is String ? raw : null;
  }

  static Future<List<Map<String, dynamic>>> listByMemoUid(
    DatabaseExecutor executor,
    String memoUid, {
    Set<String>? types,
    Set<int>? states,
  }) async {
    final trimmed = memoUid.trim();
    if (trimmed.isEmpty) return const [];
    final rows = await executor.query(
      'outbox',
      columns: const [
        'id',
        'type',
        'payload',
        'state',
        'attempts',
        'last_error',
        'failure_code',
        'failure_kind',
        'retry_at',
        'quarantined_at',
        'created_time',
      ],
      orderBy: 'id ASC',
    );
    final matched = <Map<String, dynamic>>[];
    for (final row in rows) {
      final type = row['type'];
      final payloadRaw = row['payload'];
      final state = row['state'];
      if (type is! String || payloadRaw is! String) continue;
      if (types != null && !types.contains(type)) continue;
      if (states != null) {
        final normalizedState = _readInt(state);
        if (normalizedState == null || !states.contains(normalizedState)) {
          continue;
        }
      }
      final payload = decodePayload(payloadRaw);
      if (payload == null) continue;
      final targetUid = extractMemoUid(type, payload);
      if (targetUid == null || targetUid.trim() != trimmed) continue;
      matched.add(row.map((key, value) => MapEntry(key, value)));
    }
    return matched;
  }

  static Future<bool> hasPendingTaskForMemo(
    DatabaseExecutor executor,
    String memoUid, {
    Set<String>? types,
    bool includeReviewOnly = true,
  }) async {
    final trimmed = memoUid.trim();
    if (trimmed.isEmpty) return false;
    final rows = await executor.query(
      'outbox',
      columns: const ['type', 'payload', 'failure_code', 'failure_kind'],
      where: 'state IN (?, ?, ?, ?, ?)',
      whereArgs: activeStates,
    );

    for (final row in rows) {
      final type = row['type'];
      final payloadRaw = row['payload'];
      if (type is! String || payloadRaw is! String) continue;
      if (types != null && !types.contains(type)) continue;
      final payload = decodePayload(payloadRaw);
      if (payload == null ||
          (!includeReviewOnly && _isReviewOnly(row, payload))) {
        continue;
      }
      final targetUid = extractMemoUid(type, payload);
      if (targetUid is String && targetUid.trim() == trimmed) {
        return true;
      }
    }

    return false;
  }

  /// Whether a memo row with [memoSyncState] has local changes while nothing
  /// is queued for it: a task was removed, or a save was interrupted. No task
  /// says which fields those are, so the next queued update has to carry the
  /// whole memo.
  static Future<bool> memoHasUnsentChangesWithoutTask(
    DatabaseExecutor executor,
    String memoUid, {
    required Object? memoSyncState,
  }) async {
    if (memoSyncState == null || memoSyncState == 0) return false;
    return !await hasPendingTaskForMemo(
      executor,
      memoUid,
      includeReviewOnly: false,
    );
  }

  /// Whether the memo's local body may be ahead of the server with no queued
  /// task that sends it: an attachment upload rewrites the body of an
  /// unsynced memo locally (inline image links) and sends it only when the
  /// last upload finishes.
  static Future<bool> memoBodyRewriteHasNoTask(
    DatabaseExecutor executor,
    String memoUid, {
    required Object? memoSyncState,
  }) async {
    if (memoSyncState == null || memoSyncState == 0) return false;
    final rows = await listByMemoUid(
      executor,
      memoUid,
      states: activeStates.toSet(),
    );
    if (!rows.any((row) => row['type'] == 'upload_attachment')) return false;
    return !rows.any(
      (row) =>
          row['type'] == 'create_memo' ||
          (isCarriableUpdateMemo(row) &&
              UpdateMemoOutboxPayload.intendsContent(
                decodePayload(row['payload'] as String)!,
              )),
    );
  }

  /// Whether [row] is an `update_memo` task that is still to be sent as the
  /// user queued it.
  static bool isCarriableUpdateMemo(Map<String, dynamic> row) {
    if (row['type'] != 'update_memo' ||
        isNonRetryableReviewCode(row['failure_code'])) {
      return false;
    }
    final payload = decodePayload(row['payload'] as String);
    return payload != null && !payload.containsKey(recoveredLocationSourceKey);
  }

  /// Draft ownership from unfinished body writes or protected recovery fields.
  /// A review-only body snapshot never owns the local memo.
  static Future<Map<String, int>> listPendingMemoContentSyncStates(
    DatabaseExecutor executor, {
    bool includeLocations = false,
  }) async {
    final rows = await executor.query(
      'outbox',
      columns: const ['payload', 'state', 'failure_code', 'failure_kind'],
      where:
          "state IN (?, ?, ?, ?, ?) AND (type = 'update_memo'"
          " OR (? = 1 AND type = 'create_memo' AND failure_code = ?))",
      whereArgs: [
        ...activeStates,
        includeLocations ? 1 : 0,
        androidLocationWritePaused,
      ],
    );
    final states = <String, int>{};
    for (final row in rows) {
      final payload = decodePayload(row['payload'] as String);
      if (payload == null || _isReviewOnly(row, payload)) continue;
      if (payload['content'] is! String &&
          !payload.containsKey(recoveredLocationSourceKey) &&
          !(includeLocations &&
              (row['failure_code'] == androidLocationWritePaused ||
                  payload.containsKey('location')))) {
        continue;
      }
      final uid = payload['uid'];
      if (uid is! String || uid.trim().isEmpty) continue;
      final state = row['state'];
      if (state == stateError || state == stateQuarantined) {
        states[uid.trim()] = 2;
      } else {
        states.putIfAbsent(uid.trim(), () => 1);
      }
    }
    return states;
  }

  static Future<Set<String>> listPendingMemoUids(
    DatabaseExecutor executor, {
    bool includeReviewOnly = true,
  }) async {
    final rows = await executor.query(
      'outbox',
      columns: const ['type', 'payload', 'failure_code', 'failure_kind'],
      where: 'state IN (?, ?, ?, ?, ?)',
      whereArgs: activeStates,
    );

    final uids = <String>{};
    for (final row in rows) {
      final type = row['type'];
      final payloadRaw = row['payload'];
      if (type is! String || payloadRaw is! String) continue;
      final payload = decodePayload(payloadRaw);
      if (payload == null ||
          (!includeReviewOnly && _isReviewOnly(row, payload))) {
        continue;
      }
      final uid = extractMemoUid(type, payload);
      if (uid is String && uid.trim().isNotEmpty) {
        uids.add(uid.trim());
      }
    }
    return uids;
  }

  static Future<int> insertItem(
    DatabaseExecutor executor, {
    required String type,
    required Map<Object?, Object?> payload,
    required int createdTimeMs,
  }) {
    return executor.insert('outbox', {
      'type': type,
      'payload': jsonEncode(
        payload.map<String, Object?>(
          (mapKey, mapValue) => MapEntry(mapKey.toString(), mapValue),
        ),
      ),
      'state': statePending,
      'attempts': 0,
      'last_error': null,
      'failure_code': null,
      'failure_kind': null,
      'retry_at': null,
      'quarantined_at': null,
      'created_time': createdTimeMs,
    });
  }

  static Future<int> enqueueBatch(
    DatabaseExecutor executor, {
    required List<Map<String, Object?>> items,
    required int createdTimeMs,
  }) async {
    var insertedCount = 0;
    for (final item in items) {
      final type = (item['type'] as String? ?? '').trim();
      final payload = item['payload'];
      if (type.isEmpty || payload is! Map) continue;
      await insertItem(
        executor,
        type: type,
        payload: Map<Object?, Object?>.from(payload),
        createdTimeMs: createdTimeMs,
      );
      insertedCount++;
    }
    return insertedCount;
  }

  static Future<Map<String, dynamic>?> claimNextRunnable(
    DatabaseExecutor executor, {
    required int nowMs,
  }) async {
    final rows = await executor.query(
      'outbox',
      where: '(state = ? OR state = ?) AND (retry_at IS NULL OR retry_at <= ?)',
      whereArgs: [statePending, stateRetry, nowMs],
      orderBy: 'id ASC',
      limit: 1,
    );
    if (rows.isEmpty) return null;

    final id = _readInt(rows.first['id']);
    if (id == null) return null;

    final updated = await executor.update(
      'outbox',
      {'state': stateRunning},
      where: 'id = ? AND (state = ? OR state = ?)',
      whereArgs: [id, statePending, stateRetry],
    );
    if (updated <= 0) return null;

    final claimedRows = await executor.query(
      'outbox',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (claimedRows.isEmpty) return null;
    return Map<String, dynamic>.from(claimedRows.first);
  }

  static Future<Map<String, dynamic>?> claimTaskById(
    DatabaseExecutor executor,
    int id, {
    required int nowMs,
  }) async {
    final updated = await executor.rawUpdate(
      '''
UPDATE outbox
SET state = ?
WHERE id = ?
  AND (
    state = ?
    OR (state = ? AND (retry_at IS NULL OR retry_at <= ?))
  );
''',
      [stateRunning, id, statePending, stateRetry, nowMs],
    );
    if (updated <= 0) return null;
    final rows = await executor.query(
      'outbox',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return Map<String, dynamic>.from(rows.first);
  }

  static Future<int> recoverRunningTasks(DatabaseExecutor executor) {
    return executor.rawUpdate(
      'UPDATE outbox SET state = ?, retry_at = NULL WHERE state = ?',
      [statePending, stateRunning],
    );
  }

  static Future<void> markDone(DatabaseExecutor executor, int id) {
    return executor.rawUpdate(
      'UPDATE outbox SET state = ?, retry_at = NULL, last_error = NULL, failure_code = NULL, failure_kind = NULL, quarantined_at = NULL WHERE id = ?',
      [stateDone, id],
    );
  }

  /// Returns the number of rows rewritten: 0 when the task is gone or is no
  /// longer running.
  /// Called in a write transaction. [payload] is what the sync worker has
  /// left of the task it read when it started; an upload that left the queue
  /// since then is not undone by it, see [releaseEditsWaitingForUploads].
  static Future<int> rewriteRunningPayload(
    DatabaseExecutor executor,
    int id,
    Map<String, dynamic> payload,
  ) async {
    final current = await readPayload(executor, id);
    final stored = current == null ? null : decodePayload(current);
    final released =
        stored != null &&
        stored[UpdateMemoOutboxPayload.hasPendingAttachmentsKey] != true;
    return executor.update(
      'outbox',
      {
        'payload': jsonEncode(
          released
              ? UpdateMemoOutboxPayload.afterUploadsLeftQueue(payload) ??
                    payload
              : payload,
        ),
      },
      where: 'id = ? AND state = ?',
      whereArgs: [id, stateRunning],
    );
  }

  /// Called in a write transaction after the upload task [uploadId] of
  /// [memoUid] left the queue: it went through, its file was gone, or the
  /// user removed it.
  ///
  /// An edit that queued uploads leaves marking the memo synced, and the
  /// attachment list, to the last of them, and that upload leaves "synced"
  /// to an edit still queued. Once no upload of the memo is queued, the
  /// edits queued before [uploadId] therefore stop waiting for one: each
  /// would otherwise complete without anything marking the memo synced. An
  /// edit queued after [uploadId] may belong to a save whose uploads are
  /// yet to be queued, and keeps waiting.
  ///
  /// An edit that has nothing left to send then is removed, as if it had
  /// run: a failed one would keep the memo unsynced for nothing. A record
  /// kept for review stays, and so does a task the sync worker is sending.
  ///
  /// With [attachmentListOwed], a file of the memo reached the server and
  /// [uploadId] left without writing the memo's attachment list. The list
  /// is then left to an upload of the memo that is still queued; with none,
  /// to an edit that waited for the uploads, or to a task queued for it.
  /// A memo that is yet to be created attaches its files when it is.
  static Future<bool> releaseEditsWaitingForUploads(
    DatabaseExecutor executor, {
    required String memoUid,
    required int uploadId,
    bool attachmentListOwed = false,
    required int nowMs,
  }) async {
    final uid = memoUid.trim();
    if (uid.isEmpty) return false;
    final listOwed =
        attachmentListOwed &&
        !await hasPendingTaskForMemo(
          executor,
          uid,
          types: const {'create_memo'},
        );
    final uploads = await listByMemoUid(
      executor,
      uid,
      types: const {'upload_attachment'},
      states: activeStates.toSet(),
    );
    if (uploads.isNotEmpty) {
      if (!listOwed) return false;
      var marked = false;
      for (final row in uploads) {
        final payload = decodePayload(row['payload'] as String);
        if (payload == null || payload[uploadOwesAttachmentListKey] == true) {
          continue;
        }
        await rewritePayload(executor, row['id'] as int, {
          ...payload,
          uploadOwesAttachmentListKey: true,
        });
        marked = true;
      }
      return marked;
    }
    final rows = await executor.query(
      'outbox',
      columns: const ['id', 'payload', 'state', 'failure_code'],
      where: "type = 'update_memo' AND id < ? AND state IN (?, ?, ?, ?, ?)",
      whereArgs: [uploadId, ...activeStates],
    );
    var changed = false;
    var listLeftToEdit = false;
    for (final row in rows) {
      final payload = decodePayload(row['payload'] as String);
      if (payload == null ||
          extractMemoUid('update_memo', payload)?.trim() != uid) {
        continue;
      }
      // The sync worker read a running task before this: it does not write
      // the list, whatever its row says afterwards. A record kept for review
      // sends nothing.
      final keepsList =
          listOwed &&
          row['state'] != stateRunning &&
          !isNonRetryableReviewCode(row['failure_code']);
      final released = UpdateMemoOutboxPayload.afterUploadsLeftQueue(
        payload,
        attachmentListOwed: keepsList,
      );
      if (released == null) continue;
      if (keepsList &&
          released[UpdateMemoOutboxPayload.syncAttachmentsKey] == true) {
        listLeftToEdit = true;
      }
      final id = row['id'] as int;
      if (row['state'] != stateRunning &&
          !isNonRetryableReviewCode(row['failure_code']) &&
          !released.containsKey(recoveredLocationSourceKey) &&
          UpdateMemoOutboxPayload.unsentFields(released).isEmpty) {
        await deleteById(executor, id);
      } else {
        await rewritePayload(executor, id, released);
      }
      changed = true;
    }
    if (listOwed && !listLeftToEdit) {
      await insertItem(
        executor,
        type: 'update_memo',
        payload: UpdateMemoOutboxPayload.attachmentListOnly(uid),
        createdTimeMs: nowMs,
      );
      changed = true;
    }
    return changed;
  }

  static Future<int> rewritePayload(
    DatabaseExecutor executor,
    int id,
    Map<String, dynamic> payload,
  ) {
    return executor.update(
      'outbox',
      {'payload': jsonEncode(payload)},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  static Future<void> completeTask(DatabaseExecutor executor, int id) async {
    await markDone(executor, id);
    await executor.delete('outbox', where: 'id = ?', whereArgs: [id]);
  }

  /// A confirmed newer location replaces older location-only work. Preserve
  /// mixed payloads: their independent fields may still need attention.
  static Future<void> retireOlderLocationOnlyTasks(
    DatabaseExecutor executor, {
    required int acknowledgedId,
    required String memoUid,
  }) async {
    final rows = await executor.query(
      'outbox',
      columns: const ['id', 'payload', 'failure_code'],
      where: "type = 'update_memo' AND state IN (?, ?, ?, ?, ?)",
      whereArgs: activeStates,
    );
    for (final row in rows) {
      final payload = decodePayload(row['payload'] as String);
      if (payload == null ||
          payload[UpdateMemoOutboxPayload.uidKey] != memoUid ||
          !payload.containsKey(UpdateMemoOutboxPayload.locationKey) ||
          isReviewHistoryCode(row['failure_code']) ||
          (payload[UpdateMemoOutboxPayload.contentKey] is String &&
              payload[UpdateMemoOutboxPayload.contentChangedKey] != false)) {
        continue;
      }
      final id = row['id'] as int;
      final source = payload[recoveredLocationSourceKey];
      final locationOnly = source is int
          ? payload.keys.every(
              const {
                UpdateMemoOutboxPayload.uidKey,
                UpdateMemoOutboxPayload.visibilityKey,
                UpdateMemoOutboxPayload.locationKey,
                recoveredLocationSourceKey,
                locationBeforeEditKey,
              }.contains,
            )
          : !_hasOtherFieldIntent(payload);
      if (locationOnly && (source is int ? source : id) < acknowledgedId) {
        await completeTask(executor, id);
      }
    }
  }

  /// Called in a write transaction after the newer body's PATCH. Validate
  /// the running task, then retire old bodies and queue any safe recovery
  /// work atomically without changing the retained payloads.
  ///
  /// With [onlySnapshotsWithoutFormat], only the older bodies an earlier
  /// build queued under these rules are retired (see
  /// [UpdateMemoOutboxPayload.isSnapshotWithoutFormat]), and no location is
  /// recovered: the acknowledged task itself is one that records field
  /// intents, and the other tasks that do are retired by
  /// [supersedeOlderFieldIntents].
  static Future<bool> supersedeOlderMemoBodies(
    DatabaseExecutor executor, {
    required int acknowledgedId,
    required String memoUid,
    required String acknowledgedContent,
    required bool? confirmedPinned,
    required bool wrotePin,
    required bool locationAcknowledged,
    bool pauseLocationRecovery = false,
    bool onlySnapshotsWithoutFormat = false,
  }) async {
    final rows = await executor.query(
      'outbox',
      columns: const ['id', 'payload', 'state', 'failure_code'],
      where: "type = 'update_memo' AND state IN (?, ?, ?, ?, ?)",
      whereArgs: activeStates,
      orderBy: 'id DESC',
    );
    final forMemo =
        <
          ({int id, Map<String, dynamic> payload, Object? state, Object? code})
        >[];
    for (final row in rows) {
      final payload = decodePayload(row['payload'] as String);
      if (payload != null &&
          extractMemoUid('update_memo', payload)?.trim() == memoUid) {
        forMemo.add((
          id: row['id'] as int,
          payload: payload,
          state: row['state'],
          code: row['failure_code'],
        ));
      }
    }
    final ack = forMemo.where((row) => row.id == acknowledgedId).firstOrNull;
    if (ack == null ||
        ack.state != stateRunning ||
        ack.payload[UpdateMemoOutboxPayload.contentKey] !=
            acknowledgedContent ||
        ack.payload[UpdateMemoOutboxPayload.contentChangedKey] == false) {
      return false;
    }

    // A location in this row sets precedence, not proof of delivery. Also
    // keep a malformed latest intent for review rather than replaying A.
    var locationOrder =
        ack.payload.containsKey(UpdateMemoOutboxPayload.locationKey)
        ? ack.id
        : 0;
    for (final row in forMemo) {
      if (isReviewHistoryCode(row.code) ||
          !row.payload.containsKey(UpdateMemoOutboxPayload.locationKey) ||
          !_hasValidLocation(
            row.payload[UpdateMemoOutboxPayload.locationKey],
          )) {
        continue;
      }
      final source = row.payload[recoveredLocationSourceKey];
      final order = source is int ? source : row.id;
      if (order > locationOrder) locationOrder = order;
    }
    final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    var superseded = false;
    if (!onlySnapshotsWithoutFormat &&
        !pauseLocationRecovery &&
        locationOrder == ack.id &&
        !locationAcknowledged &&
        !forMemo.any(
          (row) => row.payload[recoveredLocationSourceKey] == ack.id,
        )) {
      await _retainUnconfirmedLocation(
        executor,
        memoUid,
        ack.id,
        ack.payload,
        nowMs,
      );
      superseded = true;
    }
    for (final row in forMemo) {
      final payload = row.payload;
      if (row.id >= acknowledgedId ||
          isReviewHistoryCode(row.code) ||
          (pauseLocationRecovery &&
              (row.code == androidLocationWritePaused ||
                  hasQueuedLocationField(payload))) ||
          payload[UpdateMemoOutboxPayload.contentKey] is! String ||
          payload[UpdateMemoOutboxPayload.contentChangedKey] == false ||
          (onlySnapshotsWithoutFormat &&
              !UpdateMemoOutboxPayload.isSnapshotWithoutFormat(payload))) {
        continue;
      }
      var needsReview = _hasOtherFieldIntent(
        payload,
        pinned: confirmedPinned,
        pinSuperseded: wrotePin,
      );
      if (payload.containsKey(UpdateMemoOutboxPayload.locationKey) &&
          row.id >= locationOrder) {
        if (_canRecoverLocation(payload)) {
          await _retainUnconfirmedLocation(
            executor,
            memoUid,
            row.id,
            payload,
            nowMs,
          );
        } else {
          needsReview = true;
        }
      }
      await markQuarantined(
        executor,
        row.id,
        error: needsReview
            ? 'A newer body has synced. Earlier fields still need manual review; the old body will not be retried.'
            : 'A newer edit to this memo has already synced. This edit is retained for manual review.',
        failureCode: needsReview ? supersededMemoMetadata : supersededMemoBody,
        failureKind: needsReview ? 'remote_conflict' : _reviewOnlyKind,
        quarantinedAtMs: nowMs,
        incrementAttempts: false,
      );
      superseded = true;
    }
    return superseded;
  }

  /// Called in a write transaction once the server acknowledged [delivered]
  /// (field values, see [UpdateMemoOutboxPayload.valuesOf]) for the task
  /// [acknowledgedId] of [memoUid].
  ///
  /// Every task of the memo queued before it stops owing those fields: sent
  /// later, its older value would replace the newer one unnoticed. A task
  /// with other fields keeps them and its state; when its value was not the
  /// acknowledged one, a review-only row shows what was not sent. A task
  /// with nothing else to send becomes that review-only row itself, payload
  /// unchanged. Queue order (the row id) decides what is older, never a
  /// clock.
  ///
  /// The older tasks are rewritten here rather than checked when they are
  /// sent: the acknowledged task is removed once it completes, and nothing
  /// else records what it delivered.
  static Future<bool> supersedeOlderFieldIntents(
    DatabaseExecutor executor, {
    required int acknowledgedId,
    required String memoUid,
    required Map<String, dynamic> delivered,
    bool leaveEarlierBuildPayloads = false,
  }) async {
    final rows = await executor.query(
      'outbox',
      columns: const ['id', 'payload', 'failure_code', 'created_time'],
      where: "type = 'update_memo' AND id < ? AND state IN (?, ?, ?, ?, ?)",
      whereArgs: [acknowledgedId, ...activeStates],
      orderBy: 'id ASC',
    );
    final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    Future<void> keepForReview(int id, {bool unreadable = false}) =>
        markQuarantined(
          executor,
          id,
          error: unreadable
              ? 'A newer edit to this memo has already synced. This edit '
                    'cannot be compared with it and is retained for manual '
                    'review.'
              : 'A newer edit to this memo has already synced. This edit is '
                    'retained for manual review.',
          failureCode: unreadable ? supersededMemoMetadata : supersededMemoBody,
          failureKind: unreadable ? 'remote_conflict' : _reviewOnlyKind,
          quarantinedAtMs: nowMs,
          incrementAttempts: false,
        );
    var changed = false;
    for (final row in rows) {
      if (isNonRetryableReviewCode(row['failure_code'])) continue;
      final payload = decodePayload(row['payload'] as String);
      if (payload == null ||
          extractMemoUid('update_memo', payload)?.trim() != memoUid ||
          payload.containsKey(recoveredLocationSourceKey)) {
        continue;
      }
      if (leaveEarlierBuildPayloads &&
          UpdateMemoOutboxPayload.isSnapshotWithoutFormat(payload)) {
        // Queued under the guarded rules, which still send it: its flags
        // do not mean what this would read from them.
        continue;
      }
      final superseded = UpdateMemoOutboxPayload.supersededBy(
        payload,
        delivered,
      );
      if (superseded == null) continue;
      changed = true;
      final id = row['id'] as int;
      if (superseded.unreadable || superseded.sendsNothing) {
        await keepForReview(id, unreadable: superseded.unreadable);
        continue;
      }
      await rewritePayload(executor, id, superseded.remaining);
      if (!superseded.differs) continue;
      await keepForReview(
        await insertItem(
          executor,
          type: 'update_memo',
          payload: superseded.givenUp,
          createdTimeMs: _readInt(row['created_time']) ?? nowMs,
        ),
      );
    }
    return changed;
  }

  /// Called in a write transaction once the text of [memoUid] on the server
  /// ([serverContent]) was found changed since the text a queued edit
  /// started from, and the device's text was kept as a memo of its own. No
  /// task of the memo sends a body any more: sent, it would replace the
  /// server's text unnoticed.
  ///
  /// A body given up stays as a snapshot that is not to be sent, as after a
  /// newer edit was acknowledged ([UpdateMemoOutboxPayload.supersededBy]); a
  /// task left with nothing to send is removed, since the copy holds its
  /// text. The running task [runningId] is rewritten and never removed:
  /// its worker finishes it. Returns that task's payload as it now is, or
  /// null when it sends no body.
  ///
  /// With [leaveEarlierBuildFlags], a payload that names no intent format
  /// only stops sending its body: it is still sent by the guarded rules,
  /// which read nothing else from its flags.
  static Future<Map<String, dynamic>?> giveUpQueuedMemoBodies(
    DatabaseExecutor executor, {
    required String memoUid,
    required int runningId,
    required String serverContent,
    bool leaveEarlierBuildFlags = false,
  }) async {
    final rows = await executor.query(
      'outbox',
      columns: const ['id', 'payload', 'failure_code'],
      where: "type = 'update_memo' AND state IN (?, ?, ?, ?, ?)",
      whereArgs: activeStates,
      orderBy: 'id ASC',
    );
    Map<String, dynamic>? running;
    for (final row in rows) {
      if (isNonRetryableReviewCode(row['failure_code'])) continue;
      final payload = decodePayload(row['payload'] as String);
      if (payload == null ||
          extractMemoUid('update_memo', payload)?.trim() != memoUid ||
          payload.containsKey(recoveredLocationSourceKey) ||
          !UpdateMemoOutboxPayload.intendsContent(payload)) {
        continue;
      }
      final id = row['id'] as int;
      if (leaveEarlierBuildFlags &&
          UpdateMemoOutboxPayload.isSnapshotWithoutFormat(payload)) {
        final remaining = Map<String, dynamic>.from(payload)
          ..[UpdateMemoOutboxPayload.contentChangedKey] = false;
        await rewritePayload(executor, id, remaining);
        if (id == runningId) running = remaining;
        continue;
      }
      final superseded = UpdateMemoOutboxPayload.supersededBy(payload, {
        UpdateMemoOutboxPayload.contentKey: serverContent,
      });
      if (superseded == null || superseded.unreadable) continue;
      if (id == runningId) {
        await rewritePayload(executor, id, superseded.remaining);
        running = superseded.remaining;
      } else if (superseded.sendsNothing) {
        await completeTask(executor, id);
      } else {
        await rewritePayload(executor, id, superseded.remaining);
      }
    }
    return running;
  }

  static bool _canRecoverLocation(Map<String, dynamic> payload) =>
      const {
        'PRIVATE',
        'PROTECTED',
        'PUBLIC',
      }.contains(payload[UpdateMemoOutboxPayload.visibilityKey]) &&
      payload[UpdateMemoOutboxPayload.visibilityChangedKey] != true &&
      payload.containsKey(locationBeforeEditKey) &&
      _hasValidLocation(payload[UpdateMemoOutboxPayload.locationKey]) &&
      _hasValidLocation(payload[locationBeforeEditKey]);

  static Future<void> _retainUnconfirmedLocation(
    DatabaseExecutor executor,
    String memoUid,
    int source,
    Map<String, dynamic> payload,
    int nowMs,
  ) async {
    final id = await insertItem(
      executor,
      type: 'update_memo',
      createdTimeMs: nowMs,
      payload: {
        UpdateMemoOutboxPayload.uidKey: memoUid,
        recoveredLocationSourceKey: source,
        UpdateMemoOutboxPayload.visibilityKey:
            payload[UpdateMemoOutboxPayload.visibilityKey],
        UpdateMemoOutboxPayload.locationKey:
            payload[UpdateMemoOutboxPayload.locationKey],
        if (payload.containsKey(locationBeforeEditKey))
          locationBeforeEditKey: payload[locationBeforeEditKey],
      },
    );
    if (!_canRecoverLocation(payload)) {
      await markQuarantined(
        executor,
        id,
        error: 'The memo location could not be verified and needs review.',
        failureCode: heldRecoveredLocation,
        failureKind: 'remote_conflict',
        quarantinedAtMs: nowMs,
        incrementAttempts: false,
      );
    }
  }

  static bool _hasValidLocation(Object? raw) {
    try {
      MemoLocation.decodeQueuedField(raw);
      return true;
    } on FormatException {
      return false;
    }
  }

  static Future<void> markError(
    DatabaseExecutor executor,
    int id, {
    required String error,
  }) {
    return executor.rawUpdate(
      'UPDATE outbox SET state = ?, attempts = attempts + 1, retry_at = NULL, last_error = ?, failure_code = NULL, failure_kind = NULL, quarantined_at = NULL WHERE id = ?',
      [stateError, error, id],
    );
  }

  static Future<void> markRetryScheduled(
    DatabaseExecutor executor,
    int id, {
    required String error,
    required int retryAtMs,
  }) {
    return executor.rawUpdate(
      'UPDATE outbox SET state = ?, attempts = attempts + 1, retry_at = ?, last_error = ?, failure_code = NULL, failure_kind = ?, quarantined_at = CASE WHEN type = \'update_memo\' THEN quarantined_at ELSE NULL END WHERE id = ?',
      [stateRetry, retryAtMs, error, 'retryable', id],
    );
  }

  static Future<void> markQuarantined(
    DatabaseExecutor executor,
    int id, {
    required String error,
    required String failureCode,
    required String failureKind,
    required int quarantinedAtMs,
    bool incrementAttempts = true,
  }) {
    if (incrementAttempts) {
      return executor.rawUpdate(
        'UPDATE outbox SET state = ?, attempts = attempts + 1, retry_at = NULL, last_error = ?, failure_code = ?, failure_kind = ?, quarantined_at = ? WHERE id = ?',
        [
          stateQuarantined,
          error,
          failureCode,
          failureKind,
          quarantinedAtMs,
          id,
        ],
      );
    }
    return executor.rawUpdate(
      'UPDATE outbox SET state = ?, retry_at = NULL, last_error = ?, failure_code = ?, failure_kind = ?, quarantined_at = ? WHERE id = ?',
      [stateQuarantined, error, failureCode, failureKind, quarantinedAtMs, id],
    );
  }

  // Preserve quarantine provenance for body retries; the sender only checks
  // whether it exists, never the timestamp's ordering.
  static Future<int> retryItem(DatabaseExecutor executor, int id) {
    return executor.rawUpdate(
      '''
UPDATE outbox
SET state = ?, retry_at = NULL, last_error = NULL, failure_code = NULL,
    failure_kind = NULL,
    quarantined_at = CASE
      WHEN type <> 'update_memo' THEN NULL
      WHEN state IN (?, ?) THEN COALESCE(quarantined_at, created_time)
      ELSE quarantined_at END
WHERE id = ? AND COALESCE(failure_code, '') NOT IN (?, ?, ?)
''',
      [
        statePending,
        stateQuarantined,
        stateError,
        id,
        supersededMemoBody,
        supersededMemoMetadata,
        heldRecoveredLocation,
      ],
    );
  }

  static Future<int> retryErrors(
    DatabaseExecutor executor, {
    String? memoUid,
  }) async {
    final normalizedMemoUid = (memoUid ?? '').trim();
    final rows = await executor.query(
      'outbox',
      columns: const ['id', 'type', 'payload'],
      where: 'state IN (?, ?)',
      whereArgs: attentionStates.reversed.toList(growable: false),
      orderBy: 'id ASC',
    );

    final ids = <int>[];
    for (final row in rows) {
      final id = _readInt(row['id']);
      if (id == null) continue;
      if (normalizedMemoUid.isEmpty) {
        ids.add(id);
        continue;
      }
      final type = row['type'];
      final payloadRaw = row['payload'];
      if (type is! String || payloadRaw is! String) continue;
      final payload = decodePayload(payloadRaw);
      if (payload == null) continue;
      final targetUid = extractMemoUid(type, payload);
      if (targetUid == null || targetUid.trim() != normalizedMemoUid) {
        continue;
      }
      ids.add(id);
    }

    if (ids.isEmpty) return 0;
    var retried = 0;
    for (final id in ids) {
      retried += await retryItem(executor, id);
    }
    return retried;
  }

  static Future<void> deleteById(DatabaseExecutor executor, int id) {
    return executor.delete('outbox', where: 'id = ?', whereArgs: [id]);
  }

  static Future<int> deleteItems(
    DatabaseExecutor executor,
    List<int> ids,
  ) async {
    if (ids.isEmpty) return 0;
    final normalizedIds = ids.where((id) => id > 0).toList(growable: false);
    if (normalizedIds.isEmpty) return 0;
    final placeholders = List.filled(normalizedIds.length, '?').join(', ');
    return executor.delete(
      'outbox',
      where: 'id IN ($placeholders)',
      whereArgs: normalizedIds,
    );
  }

  static Future<void> clear(DatabaseExecutor executor) {
    return executor.delete('outbox');
  }

  static Future<int> deleteForMemo(
    DatabaseExecutor executor,
    String memoUid,
  ) async {
    final trimmed = memoUid.trim();
    if (trimmed.isEmpty) return 0;

    final rows = await executor.query(
      'outbox',
      columns: const ['id', 'type', 'payload'],
      where: 'state IN (?, ?, ?, ?, ?)',
      whereArgs: activeStates,
    );
    final ids = <int>[];
    for (final row in rows) {
      final id = _readInt(row['id']);
      final type = row['type'];
      final payloadRaw = row['payload'];
      if (id == null || type is! String || payloadRaw is! String) continue;
      final payload = decodePayload(payloadRaw);
      if (payload == null) continue;
      final target = extractMemoUid(type, payload);
      if (target is String && target.trim() == trimmed) {
        ids.add(id);
      }
    }
    if (ids.isEmpty) return 0;
    for (final id in ids) {
      await deleteById(executor, id);
    }
    return ids.length;
  }

  static Future<int> rewriteMemoUids(
    DatabaseExecutor executor, {
    required String oldUid,
    required String newUid,
  }) async {
    var changedCount = 0;
    final rows = await executor.query(
      'outbox',
      columns: const ['id', 'type', 'payload', 'failure_code'],
    );
    for (final row in rows) {
      if (isReviewHistoryCode(row['failure_code'])) continue;
      final id = _readInt(row['id']);
      final type = row['type'];
      final payloadRaw = row['payload'];
      if (id == null || type is! String || payloadRaw is! String) continue;

      final payload = decodePayload(payloadRaw);
      if (payload == null) continue;

      var changed = false;
      switch (type) {
        case 'create_memo':
        case 'update_memo':
        case 'delete_memo':
          if (payload['uid'] == oldUid) {
            payload['uid'] = newUid;
            changed = true;
          }
          break;
        case 'upload_attachment':
        case 'delete_attachment':
          if (payload['memo_uid'] == oldUid) {
            payload['memo_uid'] = newUid;
            changed = true;
          }
          break;
      }
      if (!changed) continue;

      await executor.update(
        'outbox',
        {'payload': jsonEncode(payload)},
        where: 'id = ?',
        whereArgs: [id],
      );
      changedCount++;
    }
    return changedCount;
  }

  static Future<int> updatePendingCreateMemoContent(
    DatabaseExecutor executor, {
    required String memoUid,
    required String content,
    String? visibility,
  }) async {
    final trimmedMemoUid = memoUid.trim();
    if (trimmedMemoUid.isEmpty) return 0;

    final rows = await executor.query(
      'outbox',
      columns: const ['id', 'payload'],
      where: 'type = ? AND state IN (?, ?, ?, ?, ?)',
      whereArgs: const [
        'create_memo',
        statePending,
        stateRunning,
        stateRetry,
        stateError,
        stateQuarantined,
      ],
    );

    var updatedCount = 0;
    for (final row in rows) {
      final id = _readInt(row['id']);
      final payloadRaw = row['payload'];
      if (id == null || payloadRaw is! String) continue;

      final payload = decodePayload(payloadRaw);
      if (payload == null) continue;
      final payloadUid = (payload['uid'] as String? ?? '').trim();
      if (payloadUid != trimmedMemoUid) continue;

      var changed = false;
      if (payload['content'] != content) {
        payload['content'] = content;
        changed = true;
      }
      if (visibility != null && payload['visibility'] != visibility) {
        payload['visibility'] = visibility;
        changed = true;
      }
      if (!changed) continue;

      await executor.update(
        'outbox',
        {'payload': jsonEncode(payload)},
        where: 'id = ?',
        whereArgs: [id],
      );
      updatedCount++;
    }
    return updatedCount;
  }

  static Map<String, dynamic>? decodePayload(String raw) {
    if (raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return decoded.cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic> withDerivedAttentionFields(
    Map<String, Object?> row,
  ) {
    final copy = row.map((key, value) => MapEntry(key, value));
    final type = copy['type'] as String?;
    final payloadRaw = copy['payload'] as String?;
    if (type != null && payloadRaw != null) {
      final payload = decodePayload(payloadRaw);
      if (payload != null) {
        copy['memo_uid'] = extractMemoUid(type, payload);
      }
    }
    copy['occurred_at'] = copy['quarantined_at'] ?? copy['created_time'];
    return copy;
  }

  static String? extractMemoUid(String type, Map<String, dynamic> payload) {
    return switch (type) {
      'create_memo' ||
      'update_memo' ||
      'delete_memo' => payload['uid'] as String?,
      'upload_attachment' ||
      'delete_attachment' => payload['memo_uid'] as String?,
      _ => null,
    };
  }

  static String? extractMemoUidFromRow(Object? type, Object? payloadRaw) {
    if (type is! String || payloadRaw is! String) return null;
    final payload = decodePayload(payloadRaw);
    if (payload == null) return null;
    final uid = extractMemoUid(type, payload);
    final trimmed = uid?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }

  static Future<int> _countWhere(
    DatabaseExecutor executor,
    String where,
  ) async {
    final rows = await executor.rawQuery(
      'SELECT COUNT(*) AS count FROM outbox WHERE $where',
    );
    if (rows.isEmpty) return 0;
    return _readInt(rows.first['count']) ?? 0;
  }

  static int? _readInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  static Future<void> _ensureColumnExists(
    Database db, {
    required String table,
    required String column,
    required String definition,
  }) async {
    if (await _tableHasColumn(db, table, column)) {
      return;
    }
    await db.execute(
      'ALTER TABLE ${_quoteIdentifier(table)} ADD COLUMN $definition;',
    );
  }

  static Future<bool> _tableHasColumn(
    Database db,
    String table,
    String column,
  ) async {
    final rows = await db.rawQuery(
      'PRAGMA table_info(${_quoteIdentifier(table)});',
    );
    return rows.any((row) => row['name'] == column);
  }

  static String _quoteIdentifier(String identifier) {
    final escaped = identifier.replaceAll('"', '""');
    return '"$escaped"';
  }
}
