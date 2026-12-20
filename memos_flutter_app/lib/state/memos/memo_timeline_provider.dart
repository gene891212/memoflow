import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:saf_stream/saf_stream.dart';

import '../../application/attachments/queued_attachment_stager.dart';
import '../sync/sync_coordinator_provider.dart';
import '../../application/sync/sync_request.dart';
import '../../core/debug_ephemeral_storage.dart';
import '../../core/tags.dart';
import '../../core/uid.dart';
import '../../core/url.dart';
import '../../data/api/memo_api_version.dart';
import '../../data/api/memos_pilot_writes.dart';
import '../../data/db/app_database.dart';
import '../../data/db/update_memo_outbox_payload.dart';
import '../../data/local_library/local_attachment_store.dart';
import '../../data/local_library/local_library_naming.dart';
import '../../data/models/account.dart';
import '../../data/models/attachment.dart';
import '../../data/models/local_memo.dart';
import '../../data/models/memo_location.dart';
import '../../data/models/memo_version.dart';
import '../../data/models/recycle_bin_item.dart';
import 'memo_sync_constraints.dart';
import 'memo_queue_rules.dart';
import 'create_memo_outbox_payload.dart';
import 'memo_timeline_mutation_service.dart';
import 'memos_update_time_payload.dart';
import '../attachments/queued_attachment_stager_provider.dart';
import '../system/database_provider.dart';
import '../system/session_provider.dart';

final memoTimelineServiceProvider = Provider<MemoTimelineService>((ref) {
  final account = ref.watch(appSessionProvider).valueOrNull?.currentAccount;
  return MemoTimelineService(
    db: ref.watch(databaseProvider),
    account: account,
    triggerSync: () async {
      await ref
          .read(syncCoordinatorProvider.notifier)
          .requestSync(
            const SyncRequest(
              kind: SyncRequestKind.memos,
              reason: SyncRequestReason.manual,
            ),
          );
    },
    queuedAttachmentStager: ref.watch(queuedAttachmentStagerProvider),
    mutations: ref.watch(memoTimelineMutationServiceProvider),
    // The version the session routes with, as for every other queued write.
    keepsGuardedQueueRules: () => requiresItemScopedOutboxRetry(ref),
  );
});

final memoVersionsProvider = StreamProvider.family<List<MemoVersion>, String>((
  ref,
  memoUid,
) async* {
  final db = ref.watch(databaseProvider);
  final trimmedUid = memoUid.trim();
  if (trimmedUid.isEmpty) {
    yield const [];
    return;
  }

  Future<List<MemoVersion>> load() async {
    final rows = await db.listMemoVersionsByUid(trimmedUid, limit: 50);
    return rows.map(MemoVersion.fromDb).toList(growable: false);
  }

  yield await load();
  await for (final _ in db.changes) {
    yield await load();
  }
});

final recycleBinItemsProvider = StreamProvider<List<RecycleBinItem>>((
  ref,
) async* {
  final db = ref.watch(databaseProvider);
  final service = ref.watch(memoTimelineServiceProvider);

  Future<List<RecycleBinItem>> load() async {
    await service.purgeExpiredRecycleBin();
    final rows = await db.listRecycleBinItems();
    return rows.map(RecycleBinItem.fromDb).toList(growable: false);
  }

  yield await load();
  await for (final _ in db.changes) {
    yield await load();
  }
});

/// What became of restoring a recycle-bin entry.
class RecycleBinRestoreOutcome {
  const RecycleBinRestoreOutcome({this.missingAttachments = const <String>[]})
    : restored = true;

  /// The entry is no longer what the caller holds: the bin has it no more,
  /// or under another name. Nothing was restored and nothing changed.
  const RecycleBinRestoreOutcome.noLongerAvailable()
    : restored = false,
      missingAttachments = const <String>[];

  final bool restored;

  /// The file names of the memo's attachments whose files could not be
  /// obtained any more, in the memo's order. The memo is back without them.
  final List<String> missingAttachments;
}

class MemoTimelineService {
  MemoTimelineService({
    required this.db,
    required this.account,
    required this.triggerSync,
    MemoTimelineMutationService? mutations,
    QueuedAttachmentStager? queuedAttachmentStager,
    Future<void> Function(Duration delay)? waitForRetry,
    bool Function()? keepsGuardedQueueRules,
  }) : _keepsGuardedQueueRules = keepsGuardedQueueRules,
       _mutations = mutations ?? MemoTimelineMutationService(db: db),
       _queuedAttachmentStager =
           queuedAttachmentStager ?? QueuedAttachmentStager(),
       _waitForRetry = waitForRetry ?? Future<void>.delayed;

  final AppDatabase db;
  final Account? account;
  final bool Function()? _keepsGuardedQueueRules;

  final Future<void> Function() triggerSync;
  final MemoTimelineMutationService _mutations;
  final QueuedAttachmentStager _queuedAttachmentStager;
  final Future<void> Function(Duration delay) _waitForRetry;

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 30),
      sendTimeout: const Duration(seconds: 20),
    ),
  );
  final SafStream _safStream = SafStream();
  final LocalAttachmentStore _attachmentStore = LocalAttachmentStore();

  static const int historyMaxVersions = 10;
  static const Duration recycleRetention = RecycleBinItem.retention;
  static const int _databaseBusyRetryAttempts = 3;
  static const Duration _databaseBusyRetryBaseDelay = Duration(
    milliseconds: 120,
  );
  static const String _storageRootName = 'memo_timeline_storage';
  static const String _versionsRootName = 'versions';
  static const String _recycleRootName = 'recycle_bin';

  /// The version the account's server reports, as it routes the account.
  String? get _serverVersion {
    final account = this.account;
    if (account == null) return null;
    return (account.serverVersionOverride ?? account.instanceProfile.version)
        .trim();
  }

  /// Whether the app sends attachment writes to the account's server. Where
  /// it does not, a restore leaves the files the server has for the memo as
  /// they are. Nothing is sent without an account, and nothing is held back.
  bool get _sendsAttachmentWrites {
    final version = _serverVersion;
    return version == null ||
        releasedAppSendsMemoWrite(version, MemosPilotWrite.attachments);
  }

  /// A server whose queue keeps the guarded rules reads a restore as before
  /// field intents: a snapshot whose pin is compared with the server's
  /// before it is sent. Its audience is sent when the restore changes it.
  bool get _keepsSnapshotRestorePayload {
    final account = this.account;
    if (account == null) return false;
    return _keepsGuardedQueueRules?.call() ??
        keepsGuardedMemoQueueRules(
          account.serverVersionOverride ?? account.instanceProfile.version,
        );
  }

  bool get _shouldEnqueueAttachmentUploadsBeforeCreate {
    final rawVersion =
        (account?.serverVersionOverride ??
                account?.instanceProfile.version ??
                '')
            .trim();
    final version = parseMemoApiVersion(rawVersion);
    return switch (version) {
      MemoApiVersion.v023 ||
      MemoApiVersion.v024 ||
      MemoApiVersion.v025 ||
      MemoApiVersion.v026 ||
      MemoApiVersion.v027 ||
      MemoApiVersion.v028 ||
      MemoApiVersion.v029 ||
      MemoApiVersion.v030 => true,
      // The text of a memo may show its images: they are bound when it is
      // created, as a new memo's files are.
      _ => sendsMemoTextWithItsFiles(rawVersion),
    };
  }

  /// Releases that number the memos themselves: a create never meets the
  /// memo it restores, and a memo of the server has a number for its uid.
  bool get _serverAssignsMemoIds {
    final version = parseMemoApiVersion(
      (account?.serverVersionOverride ?? account?.instanceProfile.version ?? '')
          .trim(),
    );
    return switch (version) {
      MemoApiVersion.v021 || MemoApiVersion.v022 || MemoApiVersion.v023 => true,
      _ => false,
    };
  }

  /// The tasks that create a restored memo on the server, with its files
  /// uploaded on the side of the create where the release attaches them.
  Future<List<Map<String, Object?>>> _createTasksOfRestoredMemo({
    required String memoUid,
    required String content,
    required String visibility,
    required bool pinned,
    required int createTimeSec,
    required MemoLocation? location,
    required List<Attachment> restoredAttachments,
    bool fullEditFollows = false,
  }) async {
    final uploads = [
      for (final payload in await _queuedAttachmentStager.stageUploadPayloads(
        restoredAttachments
            .map(
              (attachment) => <String, dynamic>{
                'uid': attachment.uid,
                'memo_uid': memoUid,
                'file_path': _readLocalFilePathFromAttachment(attachment),
                'filename': attachment.filename,
                'mime_type': attachment.type,
                'file_size': attachment.size,
              },
            )
            .toList(growable: false),
        scopeKey: memoUid,
      ))
        <String, Object?>{'type': 'upload_attachment', 'payload': payload},
    ];
    final uploadBeforeCreate = _shouldEnqueueAttachmentUploadsBeforeCreate;
    return [
      if (uploadBeforeCreate) ...uploads,
      {
        'type': 'create_memo',
        'payload': buildCreateMemoOutboxPayload(
          uid: memoUid,
          content: content,
          visibility: visibility,
          pinned: pinned,
          createTimeSec: createTimeSec,
          hasAttachments: restoredAttachments.isNotEmpty,
          location: location,
          fullEditFollows: fullEditFollows,
        ),
      },
      if (!uploadBeforeCreate) ...uploads,
    ];
  }

  /// The tasks that upload the files of a restored memo the server has.
  Future<List<Map<String, Object?>>> _uploadTasksOfRestoredMemo({
    required String memoUid,
    required List<Attachment> restoredAttachments,
  }) async => [
    for (final attachment in restoredAttachments)
      {
        'type': 'upload_attachment',
        'payload': await _queuedAttachmentStager.stageUploadPayload({
          'uid': attachment.uid,
          'memo_uid': memoUid,
          'file_path': _readLocalFilePathFromAttachment(attachment),
          'filename': attachment.filename,
          'mime_type': attachment.type,
          'file_size': attachment.size,
        }, scopeKey: memoUid),
      },
  ];

  List<Map<String, Object?>> _deleteAttachmentTasks({
    required String memoUid,
    required List<Attachment> attachments,
  }) => [
    for (final attachment in attachments)
      if ((attachment.name.isNotEmpty ? attachment.name : attachment.uid)
          case final name when name.isNotEmpty)
        {
          'type': 'delete_attachment',
          'payload': {'attachment_name': name, 'memo_uid': memoUid},
        },
  ];

  Future<void> captureMemoVersion(LocalMemo memo) async {
    final memoUid = memo.uid.trim();
    if (memoUid.isEmpty) return;

    final storageKey = _buildStorageKey(prefix: 'version', memoUid: memoUid);
    final backedAttachments = await _backupAttachments(
      attachments: memo.attachments,
      storageRoot: _versionsRootName,
      storageKey: storageKey,
    );

    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    final payload = {
      'schema': 1,
      'storageRoot': _versionsRootName,
      'storageKey': storageKey,
      'memo': _memoPayload(memo: memo, attachments: backedAttachments),
    };

    try {
      await _withDatabaseBusyRetry(() {
        return _mutations.insertMemoVersion(
          memoUid: memoUid,
          snapshotTime: now,
          summary: _memoSummary(memo.content),
          payloadJson: jsonEncode(payload),
        );
      });
    } catch (error) {
      if (_isDatabaseBusyError(error)) {
        await _deleteVersionStorage(payload);
        return;
      }
      rethrow;
    }

    try {
      await _withDatabaseBusyRetry(() => _pruneMemoVersions(memoUid));
    } catch (error) {
      if (_isDatabaseBusyError(error)) {
        return;
      }
      rethrow;
    }
  }

  /// Brings the text, audience and pin of [version] back. Its files and its
  /// location come back with them where the app sends such changes to the
  /// account's server; elsewhere the memo keeps the ones it has now, which
  /// are the ones the server has.
  Future<void> restoreMemoVersion(MemoVersion version) async {
    final memoUid = version.memoUid.trim();
    if (memoUid.isEmpty) {
      throw const FormatException('version memo uid missing');
    }
    final row = await db.getMemoByUid(memoUid);
    if (row == null) {
      throw StateError('Memo not found');
    }
    final current = LocalMemo.fromDb(row);
    ensureMemoVisibilityEditable(
      current.visibility,
      change: SpaceMemoChange.restore,
    );
    final payloadMemo = _payloadMemo(version.payload);
    ensureMemoVisibilityEditable(
      payloadMemo['visibility'] as String?,
      change: SpaceMemoChange.restore,
    );
    await captureMemoVersion(current);
    // Overwrite semantics: discard pending sync ops for this memo first.
    final discardsQueuedWork = await db.hasPendingOutboxTaskForMemo(
      current.uid,
      includeReviewOnly: false,
    );
    // The server has not seen a memo whose create is still queued: the
    // restore has to create it. The guarded families keep their rules.
    final createsMemo =
        !_keepsSnapshotRestorePayload &&
        await db.hasPendingOutboxTaskForMemo(
          current.uid,
          types: const {'create_memo'},
        );
    await _mutations.deleteOutboxForMemo(current.uid);

    final restoredContent = (payloadMemo['content'] as String?) ?? '';
    final restoredVisibility =
        (payloadMemo['visibility'] as String?) ?? current.visibility;
    final restoredPinned = (payloadMemo['pinned'] as bool?) ?? current.pinned;
    final keepsAttachments = !_sendsAttachmentWrites;
    final restoredLocation = _parseLocation(payloadMemo['location']);
    final (restoredAttachments, uploadsOfRestore, _) = keepsAttachments
        ? (current.attachments, const <Attachment>[], const <String>[])
        : await _restoreAttachmentsOf(
            memoUid: current.uid,
            rawAttachments: payloadMemo['attachments'],
            current: current.attachments,
          );
    final syncPolicy = resolveMemoSyncMutationPolicy(
      currentLastError: current.lastError,
    );

    final now = DateTime.now().toUtc();
    final tags = extractTags(restoredContent);
    await _mutations.upsertMemo(
      uid: current.uid,
      content: restoredContent,
      visibility: restoredVisibility,
      pinned: restoredPinned,
      state: current.state,
      createTimeSec: current.createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      updateTimeSec: now.millisecondsSinceEpoch ~/ 1000,
      tags: tags,
      attachments: restoredAttachments
          .map((attachment) => attachment.toJson())
          .toList(growable: false),
      location: restoredLocation,
      relationCount: current.relationCount,
      syncState: syncPolicy.syncState,
      lastError: syncPolicy.lastError,
    );

    final hasPendingAttachments = uploadsOfRestore.isNotEmpty;
    final allowed =
        syncPolicy.allowRemoteSync &&
        await guardMemoContentForRemoteSync(
          db: db,
          enabled: account != null,
          memoUid: current.uid,
          content: restoredContent,
        );
    if (allowed) {
      // Restoring discarded this memo's queued work. A field is part of the
      // write when it differs from the synced memo. The local row is not that
      // memo when work was queued or the row is unsynced: then every field
      // is, so the discarded edits are not lost.
      final all = current.syncState != SyncState.synced || discardsQueuedWork;
      final deletes = keepsAttachments
          ? const <Map<String, Object?>>[]
          : _deleteAttachmentTasks(
              memoUid: current.uid,
              attachments: _notKept(current.attachments, restoredAttachments),
            );
      // Queued in one transaction: an edit that waits for uploads is queued
      // with them or not at all.
      await _mutations.enqueueOutboxBatch(
        orderMemoTasksForServer(serverVersion: _serverVersion, [
          if (createsMemo) ...[
            ...await _createTasksOfRestoredMemo(
              memoUid: current.uid,
              content: restoredContent,
              visibility: restoredVisibility,
              pinned: restoredPinned,
              createTimeSec:
                  current.createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
              location: restoredLocation,
              restoredAttachments: uploadsOfRestore,
            ),
            if (current.state == 'ARCHIVED')
              {
                'type': 'update_memo',
                'payload': UpdateMemoOutboxPayload.build(
                  uid: current.uid,
                  state: 'ARCHIVED',
                ),
              },
            ...deletes,
          ] else ...[
            {
              'type': 'update_memo',
              'payload': _keepsSnapshotRestorePayload
                  ? <String, Object?>{
                      'uid': current.uid,
                      'content': restoredContent,
                      'visibility': restoredVisibility,
                      if (restoredVisibility != current.visibility)
                        UpdateMemoOutboxPayload.visibilityChangedKey: true,
                      'pinned': restoredPinned,
                      'location': restoredLocation?.toJson(),
                      'sync_attachments': true,
                      if (hasPendingAttachments)
                        'has_pending_attachments': true,
                      ...memoUpdateTimePayload(now),
                    }
                  : UpdateMemoOutboxPayload.build(
                      uid: current.uid,
                      content: restoredContent,
                      contentChanged: all || restoredContent != current.content,
                      visibility: restoredVisibility,
                      visibilityChanged:
                          all || restoredVisibility != current.visibility,
                      pinned: restoredPinned,
                      pinnedChanged: all || restoredPinned != current.pinned,
                      locationChanged:
                          all ||
                          !MemoLocation.sameValue(
                            restoredLocation,
                            current.location,
                          ),
                      location: restoredLocation,
                      syncAttachments: !keepsAttachments,
                      hasPendingAttachments: hasPendingAttachments,
                      updateTimeSec: encodeMemoUpdateTimePayload(now),
                    ),
            },
            ...deletes,
            ...await _uploadTasksOfRestoredMemo(
              memoUid: current.uid,
              restoredAttachments: uploadsOfRestore,
            ),
          ],
        ]),
      );
    }

    unawaited(triggerSync());
  }

  Future<void> moveMemoToRecycleBin(LocalMemo memo) async {
    ensureMemoVisibilityEditable(
      memo.visibility,
      change: SpaceMemoChange.delete,
    );
    final memoUid = memo.uid.trim();
    if (memoUid.isEmpty) return;
    await purgeExpiredRecycleBin();

    final storageKey = _buildStorageKey(prefix: 'memo', memoUid: memoUid);
    final backedAttachments = await _backupAttachments(
      attachments: memo.attachments,
      storageRoot: _recycleRootName,
      storageKey: storageKey,
    );

    final deletedAt = DateTime.now().toUtc();
    final expireAt = deletedAt.add(recycleRetention);
    final payload = {
      'schema': 1,
      'storageRoot': _recycleRootName,
      'storageKey': storageKey,
      'memo': _memoPayload(memo: memo, attachments: backedAttachments),
    };

    await _mutations.insertRecycleBinItem(
      itemType: 'memo',
      memoUid: memoUid,
      summary: _memoSummary(memo.content),
      payloadJson: jsonEncode(payload),
      deletedTime: deletedAt.millisecondsSinceEpoch,
      expireTime: expireAt.millisecondsSinceEpoch,
    );
  }

  Future<void> moveAttachmentToRecycleBin({
    required LocalMemo memo,
    required Attachment attachment,
    required int index,
  }) async {
    final memoUid = memo.uid.trim();
    if (memoUid.isEmpty) return;
    await purgeExpiredRecycleBin();

    final storageKey = _buildStorageKey(prefix: 'attachment', memoUid: memoUid);
    final backed = await _backupAttachments(
      attachments: [attachment],
      storageRoot: _recycleRootName,
      storageKey: storageKey,
    );
    if (backed.isEmpty) {
      throw StateError('Attachment backup failed');
    }

    final payload = {
      'schema': 1,
      'storageRoot': _recycleRootName,
      'storageKey': storageKey,
      'memo_uid': memoUid,
      'index': index,
      'attachment': backed.first.toJson(),
    };
    final deletedAt = DateTime.now().toUtc();
    final expireAt = deletedAt.add(recycleRetention);
    await _mutations.insertRecycleBinItem(
      itemType: 'attachment',
      memoUid: memoUid,
      summary: '${attachment.filename} (${attachment.type})',
      payloadJson: jsonEncode(payload),
      deletedTime: deletedAt.millisecondsSinceEpoch,
      expireTime: expireAt.millisecondsSinceEpoch,
    );
  }

  /// A memo that left the device comes back whole or not at all: its files
  /// and its location would otherwise be on this device only, and the next
  /// sync would take them away. Where the app does not send one of them to
  /// the account's server yet, the entry stays in the bin, untouched.
  void _ensureRestoreIsSent(RecycleBinItem item) {
    final version = _serverVersion;
    final write = restoreNotSent(item);
    if (version == null || write == null) return;
    throw MemoWriteNotAvailableError(write: write, serverVersion: version);
  }

  /// The write [item] needs to come back that the app does not send to the
  /// account's server yet, or null when the entry can be restored. While
  /// there is one, the entry cannot be restored, and it does not expire.
  MemoWriteNotAvailable? restoreNotSent(RecycleBinItem item) {
    if (_serverVersion == null) return null;
    final memo = item.type == RecycleBinItemType.memo
        ? _payloadMemo(item.payload)
        : const <String, dynamic>{};
    final attachments = memo['attachments'];
    final needsAttachments =
        item.type != RecycleBinItemType.memo ||
        (attachments is List && attachments.isNotEmpty);
    if (needsAttachments && !_sendsAttachmentWrites) {
      return MemoWriteNotAvailable.attachments;
    }
    return null;
  }

  /// Brings [item] back. The outcome names what could not come with it.
  Future<RecycleBinRestoreOutcome> restoreRecycleBinItem(
    RecycleBinItem item,
  ) async {
    _ensureRestoreIsSent(item);
    // The screen may hold an entry sync has meanwhile taken out of the bin
    // or given another name, or one it has restored already: nothing is
    // prepared for such an entry.
    if (!await _isStillInBin(item)) {
      return const RecycleBinRestoreOutcome.noLongerAvailable();
    }
    var missingAttachments = const <String>[];
    if (item.type == RecycleBinItemType.memo) {
      final missing = await _restoreMemoFromRecycleItem(item);
      if (missing == null) {
        return const RecycleBinRestoreOutcome.noLongerAvailable();
      }
      missingAttachments = missing;
    } else {
      await _restoreAttachmentFromRecycleItem(item);
      await _mutations.deleteRecycleBinItemById(item.id);
    }
    await _deleteRecycleItemStorage(item.payload);
    unawaited(triggerSync());
    return RecycleBinRestoreOutcome(missingAttachments: missingAttachments);
  }

  /// The user removes [item] for good. Returns false, and changes nothing,
  /// when the bin no longer holds [item] as the caller does.
  Future<bool> deleteRecycleBinItem(RecycleBinItem item) async {
    if (!await _mutations.deleteRecycleBinItemIfCurrent(
      id: item.id,
      memoUid: item.memoUid,
    )) {
      return false;
    }
    await _deleteRecycleItemStorage(item.payload);
    await _deleteHistoryKeptFor(item);
    return true;
  }

  Future<bool> _isStillInBin(RecycleBinItem item) async {
    final row = await db.getRecycleBinItemById(item.id);
    final current = row?['memo_uid'];
    return current is String && current.trim() == item.memoUid.trim();
  }

  /// Removes the entries whose retention is over. An entry sync made for a
  /// memo the server deleted has none: the user did not delete that memo, so
  /// only the user removes it, whatever date its row carries.
  ///
  /// An entry that cannot be restored on the account's server right now
  /// ([restoreNotSent]) is not removed either, and its retention does not
  /// run meanwhile: the user could not have brought it back in that time.
  /// Its date is kept a whole retention ahead, so that the entry is still
  /// there, with that long to go, once the app can restore it.
  Future<void> purgeExpiredRecycleBin() async {
    final rows = await db.listRecycleBinItems();
    if (rows.isEmpty) return;
    for (final row in rows) {
      final item = RecycleBinItem.fromDb(row);
      if (!item.keptUntilRemoved && restoreNotSent(item) != null) {
        final now = DateTime.now().toUtc();
        // Written at most once a day for an entry.
        if (item.expireTime.isBefore(
          now.add(recycleRetention - const Duration(days: 1)),
        )) {
          await _mutations.setRecycleBinItemExpireTime(
            id: item.id,
            expireTime: now.add(recycleRetention),
          );
        }
        continue;
      }
      if (!item.isExpired) continue;
      await _deleteRecycleItemStorage(item.payload);
      await _mutations.deleteRecycleBinItemById(item.id);
    }
  }

  /// The user empties the bin.
  Future<void> clearRecycleBin() async {
    final rows = await db.listRecycleBinItems();
    final items = [for (final row in rows) RecycleBinItem.fromDb(row)];
    for (final item in items) {
      await _deleteRecycleItemStorage(item.payload);
    }
    await _mutations.clearRecycleBinItems();
    for (final item in items) {
      await _deleteHistoryKeptFor(item);
    }
  }

  /// The version history of a memo the server deleted stays while its entry
  /// does (see [RecycleBinItem.keptUntilRemoved]) and goes with it, unless
  /// the memo is on the device again.
  Future<void> _deleteHistoryKeptFor(RecycleBinItem item) async {
    if (item.type != RecycleBinItemType.memo || !item.removedByServer) return;
    final memoUid = item.memoUid.trim();
    if (memoUid.isEmpty ||
        await db.getMemoByUid(memoUid) != null ||
        await db.hasRecycleBinMemoItem(memoUid)) {
      return;
    }
    for (final id in await db.listMemoVersionIdsExceedLimit(memoUid, keep: 0)) {
      final row = await db.getMemoVersionById(id);
      if (row != null) {
        await _deleteVersionStorage(
          _decodePayload((row['payload_json'] as String?) ?? '{}'),
        );
      }
      await _mutations.deleteMemoVersionById(id);
    }
  }

  /// Returns the file names of the attachments that could not be restored,
  /// and null when the entry was no longer there to restore.
  Future<List<String>?> _restoreMemoFromRecycleItem(RecycleBinItem item) async {
    final payloadMemo = _payloadMemo(item.payload);
    final memoUid = (payloadMemo['uid'] as String?)?.trim().isNotEmpty == true
        ? (payloadMemo['uid'] as String).trim()
        : item.memoUid.trim();
    if (memoUid.isEmpty) {
      throw const FormatException('memo uid missing');
    }

    final existingRow = await db.getMemoByUid(memoUid);
    final existing = existingRow == null ? null : LocalMemo.fromDb(existingRow);
    ensureMemoVisibilityEditable(
      existing?.visibility,
      change: SpaceMemoChange.restore,
    );
    ensureMemoVisibilityEditable(
      payloadMemo['visibility'] as String?,
      change: SpaceMemoChange.restore,
    );
    final content = (payloadMemo['content'] as String?) ?? '';
    final visibility = (payloadMemo['visibility'] as String?) ?? 'PRIVATE';
    final pinned = (payloadMemo['pinned'] as bool?) ?? false;
    final state = (payloadMemo['state'] as String?) ?? 'NORMAL';
    final createTimeSec = _readInt(payloadMemo['create_time']);
    // An entry that needs a write the app does not send was refused before
    // this. A memo that is still here keeps the files the server has for it
    // where their changes are not sent.
    final keepsAttachments = !_sendsAttachmentWrites;
    final location = _parseLocation(payloadMemo['location']);
    final (
      restoredAttachments,
      uploadsOfRestore,
      missingAttachments,
    ) = keepsAttachments
        ? (
            existing?.attachments ?? const <Attachment>[],
            const <Attachment>[],
            const <String>[],
          )
        : await _restoreAttachmentsOf(
            memoUid: memoUid,
            rawAttachments: payloadMemo['attachments'],
            current: existing?.attachments ?? const <Attachment>[],
          );
    final syncPolicy = resolveMemoSyncMutationPolicy(
      currentLastError: existing?.lastError,
    );
    final now = DateTime.now().toUtc();
    final safeCreateTimeSec = createTimeSec > 0
        ? createTimeSec
        : now.millisecondsSinceEpoch ~/ 1000;

    final discardsQueuedWork = await db.hasPendingOutboxTaskForMemo(
      memoUid,
      includeReviewOnly: false,
    );
    // A delete that is still queued was not confirmed: the server may hold
    // the memo, with the body it had before the edits that were never sent.
    // The guarded families keep their rules.
    final queuedDeletes = _keepsSnapshotRestorePayload || existing != null
        ? const <Map<String, dynamic>>[]
        : await db.listOutboxByMemoUid(memoUid, types: const {'delete_memo'});
    final deleteUnconfirmed = queuedDeletes.isNotEmpty;
    // Where the server numbers its memos, a number for a uid is a memo of
    // the server, and a delete that was never sent left it there.
    final serverHoldsMemo =
        deleteUnconfirmed &&
        _serverAssignsMemoIds &&
        int.tryParse(memoUid) != null &&
        queuedDeletes.every(
          (row) =>
              row['state'] == AppDatabase.outboxStatePending &&
              row['attempts'] == 0,
        );

    final hasPendingAttachments = uploadsOfRestore.isNotEmpty;
    // Read before the memo is written: the row a memo keeps here while it
    // is paused for this device only carries that mark already.
    final allowed =
        syncPolicy.allowRemoteSync &&
        await guardMemoContentForRemoteSync(
          db: db,
          enabled: account != null,
          memoUid: memoUid,
          content: content,
        );
    // Every task is made ready, files included, before anything is written:
    // the memo's row, the removal of its entry and the tasks are then one
    // transaction, queued in this order.
    final tasks = <Map<String, Object?>>[];
    if (!allowed) {
      // Kept on this device only: nothing is queued.
    } else if (existing == null && !serverHoldsMemo) {
      tasks.addAll(
        await _createTasksOfRestoredMemo(
          memoUid: memoUid,
          content: content,
          visibility: visibility,
          pinned: pinned,
          createTimeSec: safeCreateTimeSec,
          location: location,
          restoredAttachments: restoredAttachments,
          fullEditFollows: deleteUnconfirmed && !_serverAssignsMemoIds,
        ),
      );
      if (deleteUnconfirmed && !_serverAssignsMemoIds) {
        // The create is refused when the server still holds the memo, and
        // then leaves the memo's fields as they are there: this edit sends
        // every one of them. After a create that went through it repeats
        // what the create sent.
        tasks.add({
          'type': 'update_memo',
          'payload': UpdateMemoOutboxPayload.build(
            uid: memoUid,
            content: content,
            contentChanged: true,
            visibility: visibility,
            visibilityChanged: true,
            pinned: pinned,
            pinnedChanged: true,
            state: state,
            locationChanged: true,
            location: location,
            updateTimeSec: encodeMemoUpdateTimePayload(now),
          ),
        });
      } else if (state == 'ARCHIVED') {
        tasks.add({
          'type': 'update_memo',
          'payload': UpdateMemoOutboxPayload.build(
            uid: memoUid,
            state: 'ARCHIVED',
          ),
        });
      }
    } else {
      // As for a version restore: queued work was discarded above. A memo
      // that left the device has no synced row to compare with.
      final all =
          existing == null ||
          existing.syncState != SyncState.synced ||
          discardsQueuedWork;
      tasks.add({
        'type': 'update_memo',
        'payload': _keepsSnapshotRestorePayload
            ? <String, Object?>{
                'uid': memoUid,
                'content': content,
                'visibility': visibility,
                if (existing != null && visibility != existing.visibility)
                  UpdateMemoOutboxPayload.visibilityChangedKey: true,
                'pinned': pinned,
                'state': state,
                'location': location?.toJson(),
                'sync_attachments': true,
                if (hasPendingAttachments) 'has_pending_attachments': true,
                ...memoUpdateTimePayload(now),
              }
            : UpdateMemoOutboxPayload.build(
                uid: memoUid,
                content: content,
                contentChanged: all || content != existing.content,
                visibility: visibility,
                visibilityChanged: all || visibility != existing.visibility,
                pinned: pinned,
                pinnedChanged: all || pinned != existing.pinned,
                state: all || state != existing.state ? state : null,
                locationChanged:
                    all || !MemoLocation.sameValue(location, existing.location),
                location: location,
                syncAttachments: !keepsAttachments,
                hasPendingAttachments: hasPendingAttachments,
                updateTimeSec: encodeMemoUpdateTimePayload(now),
              ),
      });
      if (existing != null && hasPendingAttachments) {
        tasks.addAll(
          _deleteAttachmentTasks(
            memoUid: memoUid,
            attachments: _notKept(existing.attachments, restoredAttachments),
          ),
        );
      }
      if (!keepsAttachments) {
        tasks.addAll(
          await _uploadTasksOfRestoredMemo(
            memoUid: memoUid,
            restoredAttachments: uploadsOfRestore,
          ),
        );
      }
    }
    // One transaction: the memo's older queued work and delete marker go,
    // its row and what the entry kept for it come back, the entry leaves the
    // bin and the tasks are queued. A sync under way sees all of it or none,
    // and so never meets a task of a memo that is still marked as deleted.
    final restored = await _mutations.restoreMemoFromRecycleBin(
      recycleBinItemId: item.id,
      entryMemoUid: item.memoUid,
      replacesLocalMemo: existing != null,
      uid: memoUid,
      content: content,
      visibility: visibility,
      pinned: pinned,
      state: state,
      createTimeSec: safeCreateTimeSec,
      updateTimeSec: now.millisecondsSinceEpoch ~/ 1000,
      tags: extractTags(content),
      attachments: restoredAttachments
          .map((attachment) => attachment.toJson())
          .toList(growable: false),
      location: location,
      relationCount: existing?.relationCount ?? 0,
      syncState: syncPolicy.syncState,
      lastError: syncPolicy.lastError,
      outboxItems: orderMemoTasksForServer(
        tasks,
        serverVersion: _serverVersion,
      ),
    );
    return restored ? missingAttachments : null;
  }

  Future<void> _restoreAttachmentFromRecycleItem(RecycleBinItem item) async {
    final payload = item.payload;
    final memoUid = (payload['memo_uid'] as String?)?.trim().isNotEmpty == true
        ? (payload['memo_uid'] as String).trim()
        : item.memoUid.trim();
    if (memoUid.isEmpty) {
      throw const FormatException('memo uid missing');
    }

    final row = await db.getMemoByUid(memoUid);
    if (row == null) {
      throw StateError('Memo not found');
    }
    final memo = LocalMemo.fromDb(row);
    ensureMemoVisibilityEditable(
      memo.visibility,
      change: SpaceMemoChange.restore,
    );
    // Read before the row is touched: an unsynced row without a task sends
    // the body and audience it carries, as before fields were tracked.
    final wholeMemo = await db.memoHasUnsentChangesWithoutTask(memoUid);
    final attachmentRaw = payload['attachment'];
    if (attachmentRaw is! Map) {
      throw const FormatException('attachment payload missing');
    }
    final (restored, _) = await _materializeRestoredAttachments(
      memoUid: memoUid,
      rawAttachments: [attachmentRaw],
    );
    if (restored.isEmpty) {
      throw StateError('Attachment restore failed');
    }
    final restoredAttachment = restored.first;

    final insertIndex = _readInt(payload['index']);
    final nextAttachments = memo.attachments
        .map((attachment) => attachment.toJson())
        .toList(growable: true);
    final targetIndex = insertIndex.clamp(0, nextAttachments.length);
    nextAttachments.insert(targetIndex, restoredAttachment.toJson());
    final syncPolicy = resolveMemoSyncMutationPolicy(
      currentLastError: memo.lastError,
    );

    final now = DateTime.now().toUtc();
    await _mutations.upsertMemo(
      uid: memo.uid,
      content: memo.content,
      visibility: memo.visibility,
      pinned: memo.pinned,
      state: memo.state,
      createTimeSec: memo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      updateTimeSec: now.millisecondsSinceEpoch ~/ 1000,
      tags: memo.tags,
      attachments: nextAttachments,
      location: memo.location,
      relationCount: memo.relationCount,
      syncState: syncPolicy.syncState,
      lastError: syncPolicy.lastError,
    );

    final allowed =
        syncPolicy.allowRemoteSync &&
        await guardMemoContentForRemoteSync(
          db: db,
          enabled: account != null,
          memoUid: memo.uid,
          content: memo.content,
        );
    if (allowed) {
      await _mutations.enqueueOutbox(
        type: 'update_memo',
        payload: _keepsSnapshotRestorePayload
            ? <String, Object?>{
                'uid': memo.uid,
                'content': memo.content,
                'visibility': memo.visibility,
                'pinned': memo.pinned,
                'sync_attachments': true,
                'has_pending_attachments': true,
                ...memoUpdateTimePayload(now),
              }
            : UpdateMemoOutboxPayload.build(
                uid: memo.uid,
                content: memo.content,
                contentChanged: wholeMemo,
                visibility: memo.visibility,
                visibilityChanged: wholeMemo,
                syncAttachments: true,
                hasPendingAttachments: true,
                updateTimeSec: encodeMemoUpdateTimePayload(now),
              ),
      );

      final stagedPayload = await _queuedAttachmentStager.stageUploadPayload({
        'uid': restoredAttachment.uid,
        'memo_uid': memo.uid,
        'file_path': _readLocalFilePathFromAttachment(restoredAttachment),
        'filename': restoredAttachment.filename,
        'mime_type': restoredAttachment.type,
        'file_size': restoredAttachment.size,
      }, scopeKey: memo.uid);
      await _mutations.enqueueOutbox(
        type: 'upload_attachment',
        payload: stagedPayload,
      );
    }
  }

  Future<void> _pruneMemoVersions(String memoUid) async {
    final overflowIds = await db.listMemoVersionIdsExceedLimit(
      memoUid,
      keep: historyMaxVersions,
    );
    for (final id in overflowIds) {
      final row = await db.getMemoVersionById(id);
      if (row == null) {
        await _mutations.deleteMemoVersionById(id);
        continue;
      }
      final payload = _decodePayload((row['payload_json'] as String?) ?? '{}');
      await _deleteVersionStorage(payload);
      await _mutations.deleteMemoVersionById(id);
    }
  }

  Future<List<Attachment>> _backupAttachments({
    required List<Attachment> attachments,
    required String storageRoot,
    required String storageKey,
  }) async {
    if (attachments.isEmpty) return const [];
    final dir = await _ensureStorageDir(
      storageRoot: storageRoot,
      key: storageKey,
    );
    final backed = <Attachment>[];
    try {
      for (final attachment in attachments) {
        try {
          final archiveName = attachmentArchiveName(attachment);
          final destination = File(p.join(dir.path, archiveName));
          await _copyAttachmentSnapshot(
            attachment: attachment,
            destination: destination,
          );
          final size = destination.existsSync() ? destination.lengthSync() : 0;
          backed.add(
            Attachment(
              name: attachment.name,
              filename: attachment.filename,
              type: attachment.type,
              size: size,
              externalLink: Uri.file(destination.path).toString(),
              width: attachment.width,
              height: attachment.height,
              hash: attachment.hash,
            ),
          );
        } catch (_) {
          backed.add(attachment);
        }
      }
      return backed;
    } catch (_) {
      if (dir.existsSync()) {
        await dir.delete(recursive: true);
      }
      rethrow;
    }
  }

  /// The attachments whose files could be copied back for [memoUid], and the
  /// file names of those whose files could not be obtained any more.
  /// The files of a restored memo, the ones of them to upload, and the
  /// names of those that could not be read back. Every file is a new copy
  /// of the snapshot, as before; where [sendsMemoTextWithItsFiles], a file
  /// the memo still has is kept as it is instead (a copy under another name
  /// would not be the image its text shows).
  Future<(List<Attachment>, List<Attachment>, List<String>)>
  _restoreAttachmentsOf({
    required String memoUid,
    required dynamic rawAttachments,
    required List<Attachment> current,
  }) async {
    if (!sendsMemoTextWithItsFiles(_serverVersion) || rawAttachments is! List) {
      final (restored, missing) = await _materializeRestoredAttachments(
        memoUid: memoUid,
        rawAttachments: rawAttachments,
      );
      return (restored, restored, missing);
    }
    final restored = <Attachment>[];
    final uploads = <Attachment>[];
    final missing = <String>[];
    for (final item in rawAttachments) {
      if (item is! Map) continue;
      final name = (item['name'] as String? ?? '').trim();
      final kept = name.isEmpty
          ? null
          : current.where((a) => a.name == name).firstOrNull;
      if (kept != null) {
        restored.add(kept);
        continue;
      }
      // Under its own name: the memo's text may show it by that name.
      final (copies, unread) = await _materializeRestoredAttachments(
        memoUid: memoUid,
        rawAttachments: [item],
        keepNames: true,
      );
      restored.addAll(copies);
      uploads.addAll(copies);
      missing.addAll(unread);
    }
    return (restored, uploads, missing);
  }

  /// [current] without the files [restored] keeps.
  static List<Attachment> _notKept(
    List<Attachment> current,
    List<Attachment> restored,
  ) {
    final kept = {
      for (final attachment in restored)
        if (attachment.name.isNotEmpty) attachment.name,
    };
    return [
      for (final attachment in current)
        if (attachment.name.isEmpty || !kept.contains(attachment.name))
          attachment,
    ];
  }

  /// Copies the files of a snapshot to this device, each under a new name;
  /// with [keepNames], under the name it had.
  Future<(List<Attachment>, List<String>)> _materializeRestoredAttachments({
    required String memoUid,
    required dynamic rawAttachments,
    bool keepNames = false,
  }) async {
    if (rawAttachments is! List) {
      return (const <Attachment>[], const <String>[]);
    }
    final restored = <Attachment>[];
    final missing = <String>[];
    for (final item in rawAttachments) {
      if (item is! Map) continue;
      final attachment = Attachment.fromJson(item.cast<String, dynamic>());
      final newUid = keepNames && attachment.uid.trim().isNotEmpty
          ? attachment.uid.trim()
          : generateUid();
      final archiveName = attachmentArchiveNameFromPayload(
        attachmentUid: newUid,
        filename: attachment.filename,
      );
      final destinationPath = await _attachmentStore.resolveAttachmentPath(
        memoUid,
        archiveName,
      );
      final destination = File(destinationPath);
      if (!destination.parent.existsSync()) {
        destination.parent.createSync(recursive: true);
      }
      try {
        await _copyAttachmentSnapshot(
          attachment: attachment,
          destination: destination,
        );
      } catch (_) {
        final filename = attachment.filename.trim();
        missing.add(
          filename.isNotEmpty
              ? filename
              : attachment.name.trim().isNotEmpty
              ? attachment.name.trim()
              : attachment.uid,
        );
        continue;
      }
      final size = destination.existsSync() ? destination.lengthSync() : 0;
      restored.add(
        Attachment(
          name: 'attachments/$newUid',
          filename: attachment.filename,
          type: attachment.type,
          size: size,
          externalLink: Uri.file(destination.path).toString(),
          width: attachment.width,
          height: attachment.height,
          hash: attachment.hash,
        ),
      );
    }
    return (restored, missing);
  }

  Future<void> _copyAttachmentSnapshot({
    required Attachment attachment,
    required File destination,
  }) async {
    if (!destination.parent.existsSync()) {
      destination.parent.createSync(recursive: true);
    }
    final external = attachment.externalLink.trim();
    if (external.startsWith('content://')) {
      await _safStream.copyToLocalFile(external, destination.path);
      return;
    }

    final directPath = _resolveLocalPath(external);
    if (directPath != null && directPath.trim().isNotEmpty) {
      final srcFile = File(directPath);
      if (!srcFile.existsSync()) {
        throw StateError('Attachment file not found: $directPath');
      }
      await srcFile.copy(destination.path);
      return;
    }

    final downloadUrl = _resolveDownloadUrl(attachment: attachment);
    if (downloadUrl.isEmpty) {
      throw StateError('Cannot resolve attachment source');
    }
    final response = await _dio.get<List<int>>(
      downloadUrl,
      options: Options(
        responseType: ResponseType.bytes,
        headers: _buildAuthHeaders(),
      ),
    );
    final statusCode = response.statusCode ?? 200;
    if (statusCode >= 400 || response.data == null || response.data!.isEmpty) {
      throw StateError('Failed to download attachment');
    }
    await destination.writeAsBytes(response.data!, flush: true);
  }

  Map<String, dynamic> _memoPayload({
    required LocalMemo memo,
    required List<Attachment> attachments,
  }) {
    return RecycleBinItem.memoPayload(memo, attachments: attachments);
  }

  Map<String, dynamic> _payloadMemo(Map<String, dynamic> payload) {
    final memo = payload['memo'];
    if (memo is Map) {
      return memo.cast<String, dynamic>();
    }
    return const <String, dynamic>{};
  }

  Future<Directory> _ensureStorageDir({
    required String storageRoot,
    required String key,
  }) async {
    final root = await _storageRootDir();
    final dir = Directory(p.join(root.path, storageRoot, key));
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    return dir;
  }

  Future<Directory> _storageRootDir() async {
    final base = await resolveAppSupportDirectory();
    final root = Directory(p.join(base.path, _storageRootName));
    if (!root.existsSync()) {
      root.createSync(recursive: true);
    }
    return root;
  }

  Future<void> _deleteVersionStorage(Map<String, dynamic> payload) async {
    await _deleteStorageByPayload(payload);
  }

  Future<void> _deleteRecycleItemStorage(Map<String, dynamic> payload) async {
    await _deleteStorageByPayload(payload);
  }

  Future<void> _deleteStorageByPayload(Map<String, dynamic> payload) async {
    final storageRoot = (payload['storageRoot'] as String?)?.trim() ?? '';
    final storageKey = (payload['storageKey'] as String?)?.trim() ?? '';
    if (storageRoot.isEmpty || storageKey.isEmpty) return;
    final root = await _storageRootDir();
    final dir = Directory(p.join(root.path, storageRoot, storageKey));
    if (dir.existsSync()) {
      await dir.delete(recursive: true);
    }
  }

  Future<T> _withDatabaseBusyRetry<T>(Future<T> Function() action) async {
    for (var attempt = 0; attempt < _databaseBusyRetryAttempts; attempt++) {
      try {
        return await action();
      } catch (error) {
        final shouldRetry =
            _isDatabaseBusyError(error) &&
            attempt < _databaseBusyRetryAttempts - 1;
        if (!shouldRetry) rethrow;
        final delay = Duration(
          milliseconds:
              _databaseBusyRetryBaseDelay.inMilliseconds * (1 << attempt),
        );
        await _waitForRetry(delay);
      }
    }
    throw StateError('unreachable');
  }

  bool _isDatabaseBusyError(Object error) {
    final message = error.toString().toLowerCase();
    return message.contains('database is locked') ||
        message.contains('sqlite_busy');
  }

  String _buildStorageKey({required String prefix, required String memoUid}) {
    final uidPart = sanitizePathSegment(memoUid, fallback: 'memo');
    final ts = DateTime.now().toUtc().microsecondsSinceEpoch;
    return '${prefix}_${uidPart}_$ts';
  }

  String _memoSummary(String content) => RecycleBinItem.memoSummary(content);

  MemoLocation? _parseLocation(dynamic raw) {
    if (raw is Map) {
      return MemoLocation.fromJson(raw.cast<String, dynamic>());
    }
    return null;
  }

  String _resolveDownloadUrl({required Attachment attachment}) {
    final external = attachment.externalLink.trim();
    if (external.isNotEmpty) {
      if (isAbsoluteUrl(external)) return external;
      if (account != null) {
        return resolveMaybeRelativeUrl(account!.baseUrl, external);
      }
    }
    if (account != null &&
        attachment.name.trim().isNotEmpty &&
        attachment.filename.trim().isNotEmpty) {
      return joinBaseUrl(
        account!.baseUrl,
        'file/${attachment.name}/${attachment.filename}',
      );
    }
    return '';
  }

  Map<String, String> _buildAuthHeaders() {
    final token = account?.personalAccessToken.trim() ?? '';
    if (token.isEmpty) return const <String, String>{};
    return <String, String>{'Authorization': 'Bearer $token'};
  }

  String? _resolveLocalPath(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('file://')) {
      final uri = Uri.tryParse(trimmed);
      if (uri == null) return null;
      return uri.toFilePath();
    }
    final parsed = Uri.tryParse(trimmed);
    if (parsed != null && parsed.hasScheme) {
      final scheme = parsed.scheme.toLowerCase();
      final looksLikeWindowsDrive = scheme.length == 1;
      if (!looksLikeWindowsDrive && scheme != 'file') {
        return null;
      }
    }
    if (trimmed.startsWith('/')) {
      if (_looksLikeServerRelativePath(trimmed)) {
        return null;
      }
      return trimmed;
    }
    if (trimmed.contains(':\\') || trimmed.contains(':/')) return trimmed;
    return null;
  }

  bool _looksLikeServerRelativePath(String rawPath) {
    final normalized = rawPath.trim().toLowerCase();
    // v0.21 resource binary route: /o/r/{uid}
    if (normalized.startsWith('/o/r/')) return true;
    // v0.22-v0.24 resource binary route: /file/resources/{id}[/{filename}]
    if (RegExp(r'^/file/resources/\d+($|[/?#])').hasMatch(normalized)) {
      return true;
    }
    // v0.25+ attachment binary route: /file/attachments/{uid}/{filename}
    if (RegExp(r'^/file/attachments/[^/?#]+($|[/?#])').hasMatch(normalized)) {
      return true;
    }
    return false;
  }

  String _readLocalFilePathFromAttachment(Attachment attachment) {
    final path = _resolveLocalAttachmentPath(attachment);
    if (path == null || path.trim().isEmpty) {
      throw StateError('Attachment local file path missing');
    }
    return path;
  }

  String? _resolveLocalAttachmentPath(Attachment attachment) {
    final external = attachment.externalLink.trim();
    return _resolveLocalPath(external);
  }

  int _readInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim()) ?? 0;
    return 0;
  }

  Map<String, dynamic> _decodePayload(String raw) {
    if (raw.trim().isEmpty) return const <String, dynamic>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.cast<String, dynamic>();
      }
    } catch (_) {}
    return const <String, dynamic>{};
  }
}
