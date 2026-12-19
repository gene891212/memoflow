import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/sync/sync_request.dart';
import '../../application/sync/sync_error.dart';
import '../../application/sync/sync_types.dart';
import '../../data/db/app_database.dart';
import '../../data/models/local_memo.dart';
import '../system/database_provider.dart';
import '../sync/sync_coordinator_provider.dart';
import 'memo_mutation_service.dart';
import 'memo_queue_rules.dart';
import 'memos_providers.dart';
import 'sync_queue_models.dart';

final syncQueueControllerProvider = Provider<SyncQueueController>((ref) {
  return SyncQueueController(ref);
});

class SyncQueueController {
  SyncQueueController(this._ref);

  final Ref _ref;

  /// Read the original payload in this workspace, even for a task with no UID.
  Future<String?> readCalendarDraftPayload(int outboxId) async {
    if (!_ref.read(calendarAndroidReadOnlyProvider)) return null;
    final db = _ref.read(databaseProvider);
    final raw = await db.readOutboxPayload(outboxId);
    return identical(db, _ref.read(databaseProvider)) &&
            _ref.read(calendarAndroidReadOnlyProvider)
        ? raw
        : null;
  }

  /// Read the exact saved body, not the current version of the local memo.
  Future<String?> readPausedLocationDraft(String memoUid, int outboxId) async {
    final db = _ref.read(databaseProvider);
    final rows = await db.listOutboxByMemoUid(memoUid);
    if (!identical(db, _ref.read(databaseProvider))) return null;
    final row = rows.where((item) => item['id'] == outboxId).firstOrNull;
    if (row == null) return null;
    final code = row['failure_code'];
    if (code == AppDatabase.outboxFailureCalendarTextOnly ||
        _ref.read(calendarAndroidReadOnlyProvider)) {
      final raw = row['payload'] as String?;
      if (raw == null) return null;
      try {
        final payload = jsonDecode(raw);
        if (payload is Map && payload['content'] is String) {
          return payload['content'] as String;
        }
      } on FormatException {
        // The raw payload is still recoverable when it cannot be decoded.
      }
      return raw;
    }
    if (code != AppDatabase.outboxFailureAndroidLocationWritePaused) {
      return null;
    }
    final payload = jsonDecode(row['payload'] as String) as Map;
    final content = payload['content'];
    return content is String ? content : null;
  }

  Future<void> deleteItem(SyncQueueItem item) async {
    ensureCalendarMemoMutationAllowed(_ref);
    final db = _ref.read(databaseProvider);
    final memoUid = item.memoUid?.trim();
    if (memoUid != null && memoUid.isNotEmpty) {
      final memoRow = await db.getMemoByUid(memoUid);
      final currentLastError = memoRow?['last_error'] as String?;
      final shouldPreserveLocalOnlyMemo =
          item.type == 'create_memo' ||
          isLocalOnlySyncPausedError(currentLastError);
      if (shouldPreserveLocalOnlyMemo) {
        await _ref
            .read(memoMutationServiceProvider)
            .deleteMemoSyncTasksPreservingLocalOnly(
              memoUid: memoUid,
              existingRow: memoRow,
            );
        return;
      }
      final tombstoneState = await db.getMemoDeleteTombstoneState(memoUid);
      await _ref
          .read(memoMutationServiceProvider)
          .deleteSyncQueueItem(
            outboxId: item.id,
            memoUid: memoUid,
            attachmentUid: item.type == 'upload_attachment'
                ? item.attachmentUid
                : null,
            keepDeleteTombstoneLocalOnly:
                item.type == 'delete_memo' && tombstoneState != null,
          );
      return;
    }

    await _ref
        .read(memoMutationServiceProvider)
        .deleteSyncQueueItem(outboxId: item.id);
  }

  Future<void> retryItem(SyncQueueItem item) async {
    ensureCalendarMemoMutationAllowed(_ref);
    final memoUid = item.memoUid?.trim();
    if (item.needsAttention) {
      if (memoUid != null && memoUid.isNotEmpty) {
        final rebuilt = await retryQuarantinedMemoItem(item);
        if (rebuilt) {
          return;
        }
        final retried = await _ref
            .read(memoMutationServiceProvider)
            .retryOutboxErrors(memoUid: memoUid);
        if (retried > 0) {
          return;
        }
      }
      await _ref
          .read(memoMutationServiceProvider)
          .retryOutboxItem(outboxId: item.id);
      return;
    }
    if (memoUid != null && memoUid.isNotEmpty) {
      final mutations = _ref.read(memoMutationServiceProvider);
      if (_shouldRetryOriginalPayload(item)) {
        await mutations.retryOutboxItem(outboxId: item.id);
      } else {
        await mutations.retryOutboxErrors(memoUid: memoUid);
      }
      return;
    }
    await _ref
        .read(memoMutationServiceProvider)
        .retryOutboxItem(outboxId: item.id);
  }

  Future<bool> retryQuarantinedMemoItem(SyncQueueItem item) async {
    ensureCalendarMemoMutationAllowed(_ref);
    final memoUid = item.memoUid?.trim();
    if (memoUid == null || memoUid.isEmpty) return false;
    // Card metadata can predate the ACK that retired this row.
    final rows = await _ref.read(databaseProvider).listOutboxByMemoUid(memoUid);
    final current = rows.where((row) => row['id'] == item.id).firstOrNull;
    if (AppDatabase.isOutboxNonRetryableReview(current?['failure_code'])) {
      return true;
    }
    if (_shouldRetryOriginalPayload(item)) {
      // Retry just the selected task. A pin retry must not resend a held edit.
      await _ref
          .read(memoMutationServiceProvider)
          .retryOutboxItem(outboxId: item.id);
      return true;
    }
    return _rebuildMemoSyncTasks(
      memoUid,
      preferredRootType:
          item.type == 'create_memo' ||
              item.failureCode?.trim() == 'remote_missing_memo'
          ? 'create_memo'
          : null,
    );
  }

  bool _shouldRetryOriginalPayload(SyncQueueItem item) {
    if (AppDatabase.isOutboxNonRetryableReview(item.failureCode) ||
        item.failureCode == 'unverified_queued_memo_body_retry' ||
        item.failureCode == 'remote_memo_visibility_conflict' ||
        item.failureCode == 'inline_attachment_body_sync_paused' ||
        item.failureCode == 'inline_attachment_dependency_pending' ||
        item.failureCode == 'ambiguous_queued_pin_intent') {
      return true;
    }
    return requiresItemScopedOutboxRetry(_ref);
  }

  Future<bool> _rebuildMemoSyncTasks(
    String memoUid, {
    String? preferredRootType,
  }) async {
    final db = _ref.read(databaseProvider);
    final normalizedMemoUid = memoUid.trim();
    if (normalizedMemoUid.isEmpty) return false;

    final row = await db.getMemoByUid(normalizedMemoUid);
    if (row == null) {
      return false;
    }
    final memo = LocalMemo.fromDb(row);
    final existingItems = (await db.listOutboxByMemoUid(normalizedMemoUid))
        .where(
          (row) => !AppDatabase.isOutboxNonRetryableReview(row['failure_code']),
        )
        .toList();
    final attentionIds = existingItems
        .where((row) => _isAttentionState(_stateFromOutboxRow(row)))
        .map((row) => row['id'])
        .whereType<int>()
        .toList(growable: false);
    if (attentionIds.isEmpty) {
      return false;
    }
    final hasActiveItems = existingItems.any(
      (row) => _isActiveState(_stateFromOutboxRow(row)),
    );
    final rootType = _resolveRebuildRootType(
      existingItems: existingItems,
      preferredRootType: preferredRootType,
    );
    final uploadPayloads = _collectUploadAttachmentPayloads(existingItems);
    final deletePayloads = _collectDeleteAttachmentPayloads(existingItems);
    final relations = await _loadMemoRelationsPayload(db, normalizedMemoUid);
    final shouldSyncAttachments =
        memo.attachments.isNotEmpty || _hasAttachmentTaskChanges(existingItems);

    return _ref
        .read(memoMutationServiceProvider)
        .rebuildMemoSyncQueue(
          memo: memo,
          attentionIds: attentionIds,
          hasActiveItems: hasActiveItems,
          rootType: rootType,
          uploadPayloads: uploadPayloads,
          deletePayloads: deletePayloads,
          relations: relations,
          shouldSyncAttachments: shouldSyncAttachments,
        );
  }

  Future<SyncRunResult> requestSync() async {
    return _ref
        .read(syncCoordinatorProvider.notifier)
        .requestSync(
          const SyncRequest(
            kind: SyncRequestKind.memos,
            reason: SyncRequestReason.manual,
          ),
        );
  }

  String _resolveRebuildRootType({
    required List<Map<String, dynamic>> existingItems,
    String? preferredRootType,
  }) {
    if (preferredRootType == 'create_memo') {
      return 'create_memo';
    }
    for (final row in existingItems) {
      final failureCode = (row['failure_code'] as String?)?.trim();
      if (failureCode == 'remote_missing_memo') {
        return 'create_memo';
      }
    }
    for (final row in existingItems) {
      final type = (row['type'] as String?)?.trim();
      if (type == 'create_memo') {
        return 'create_memo';
      }
    }
    return 'update_memo';
  }

  List<Map<String, dynamic>> _collectUploadAttachmentPayloads(
    List<Map<String, dynamic>> existingItems,
  ) {
    final uploads = <Map<String, dynamic>>[];
    final seenKeys = <String>{};
    for (final row in existingItems) {
      final type = (row['type'] as String?)?.trim();
      if (type != 'upload_attachment') continue;
      final payload = _decodePayload(row['payload']);
      if (payload == null) continue;
      final key =
          (payload['uid'] as String?)?.trim() ??
          (payload['file_path'] as String?)?.trim() ??
          '';
      if (key.isEmpty || seenKeys.contains(key)) continue;
      seenKeys.add(key);
      uploads.add(payload);
    }
    return uploads;
  }

  List<Map<String, dynamic>> _collectDeleteAttachmentPayloads(
    List<Map<String, dynamic>> existingItems,
  ) {
    final deletes = <Map<String, dynamic>>[];
    final seenKeys = <String>{};
    for (final row in existingItems) {
      final type = (row['type'] as String?)?.trim();
      if (type != 'delete_attachment') continue;
      final payload = _decodePayload(row['payload']);
      if (payload == null) continue;
      final key =
          (payload['attachment_name'] as String?)?.trim() ??
          (payload['attachmentName'] as String?)?.trim() ??
          (payload['name'] as String?)?.trim() ??
          '';
      if (key.isEmpty || seenKeys.contains(key)) continue;
      seenKeys.add(key);
      deletes.add(payload);
    }
    return deletes;
  }

  Future<List<Map<String, dynamic>>> _loadMemoRelationsPayload(
    AppDatabase db,
    String memoUid,
  ) async {
    final raw = await db.getMemoRelationsCacheJson(memoUid);
    if (raw == null || raw.trim().isEmpty) {
      return const <Map<String, dynamic>>[];
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <Map<String, dynamic>>[];
      return decoded
          .whereType<Map>()
          .map((item) => item.cast<String, dynamic>())
          .toList(growable: false);
    } catch (_) {
      return const <Map<String, dynamic>>[];
    }
  }

  Map<String, dynamic>? _decodePayload(Object? raw) {
    if (raw is Map) {
      return raw.cast<String, dynamic>();
    }
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          return decoded.cast<String, dynamic>();
        }
      } catch (_) {}
    }
    return null;
  }

  int? _stateFromOutboxRow(Map<String, dynamic> row) {
    final raw = row['state'];
    return switch (raw) {
      int value => value,
      num value => value.toInt(),
      String value => int.tryParse(value.trim()),
      _ => null,
    };
  }

  bool _isAttentionState(int? state) {
    return state == AppDatabase.outboxStateError ||
        state == AppDatabase.outboxStateQuarantined;
  }

  bool _isActiveState(int? state) {
    return state == AppDatabase.outboxStatePending ||
        state == AppDatabase.outboxStateRunning ||
        state == AppDatabase.outboxStateRetry;
  }

  bool _hasAttachmentTaskChanges(List<Map<String, dynamic>> existingItems) {
    for (final row in existingItems) {
      final type = (row['type'] as String?)?.trim();
      if (type == 'upload_attachment' || type == 'delete_attachment') {
        return true;
      }
    }
    return false;
  }
}
