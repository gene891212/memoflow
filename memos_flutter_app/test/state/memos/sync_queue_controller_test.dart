import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:memos_flutter_app/application/attachments/attachment_preprocessor.dart';
import 'package:memos_flutter_app/application/attachments/queued_attachment_stager.dart';
import 'package:memos_flutter_app/application/sync/sync_error.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/local_library/local_attachment_store.dart';
import 'package:memos_flutter_app/data/local_library/local_library_fs.dart';
import 'package:memos_flutter_app/data/logs/sync_queue_progress_tracker.dart';
import 'package:memos_flutter_app/data/logs/sync_status_tracker.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/local_library.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/data/repositories/memoflow_bridge_settings_repository.dart';
import 'package:memos_flutter_app/features/memos/memos_list_mutation_coordinator.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_controller.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_models.dart';
import 'package:memos_flutter_app/state/sync/local_sync_controller.dart';
import 'package:memos_flutter_app/state/sync/local_sync_mutation_service.dart';
import 'package:memos_flutter_app/state/system/database_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

import '../../test_support.dart';

class _CardTestSyncAdapter implements MemosListMutationSyncAdapter {
  int requests = 0;

  @override
  Future<void> requestMemosSync() async {
    requests++;
  }
}

class _V031QueueSession extends AppSessionController {
  _V031QueueSession([this.version = '0.31.0'])
    : super(
        AsyncValue.data(
          AppSessionState(
            accounts: [
              Account(
                key: 'fixture',
                baseUrl: Uri.parse('https://example.invalid'),
                personalAccessToken: '',
                user: const User.empty(),
                instanceProfile: const InstanceProfile.empty(),
              ),
            ],
            currentKey: 'fixture',
          ),
        ),
      );

  final String version;

  @override
  String resolveEffectiveServerVersionForAccount({required Account account}) =>
      version;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late TestSupport support;

  setUpAll(() async {
    support = await initializeTestSupport();
  });

  tearDownAll(() async {
    await support.dispose();
  });

  test('reads only the exact paused draft selected in the queue', () async {
    final name = uniqueDbName('paused_location_draft');
    final db = AppDatabase(dbName: name);
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    addTearDown(() async {
      container.dispose();
      await db.close();
      await deleteTestDatabase(name);
    });
    final oldId = await db.enqueueOutbox(
      type: 'update_memo',
      payload: {
        'uid': 'draft',
        'content': 'older\nmultiline text',
        'location': null,
      },
    );
    final currentId = await db.enqueueOutbox(
      type: 'update_memo',
      payload: {'uid': 'draft', 'content': 'newer text'},
    );
    await db.markOutboxQuarantined(
      oldId,
      error: 'paused for fixture',
      failureCode: 'v031_android_location_write_paused',
      failureKind: 'remote_conflict',
    );
    final queue = container.read(syncQueueControllerProvider);
    expect(
      await queue.readPausedLocationDraft('draft', oldId),
      'older\nmultiline text',
    );
    expect(await queue.readPausedLocationDraft('draft', currentId), isNull);
    expect(await queue.readPausedLocationDraft('different', oldId), isNull);
  });

  test(
    'local sync upload rewrites share-inline queued urls to private attachment file',
    () async {
      final dbName = uniqueDbName('local_sync_share_inline_private_url');
      final db = AppDatabase(dbName: dbName);
      final libraryDir = await support.createTempDir('local_library');
      final fileSystem = LocalLibraryFileSystem(
        LocalLibrary(key: 'local', name: 'Local', rootPath: libraryDir.path),
      );
      final attachmentStore = LocalAttachmentStore();
      final managedDir = Directory(
        p.join(
          support.root.path,
          QueuedAttachmentStager.managedRootDirName,
          'share_inline',
        ),
      );
      final sourceFile = File(p.join(managedDir.path, 'photo.png'));
      final now = DateTime.utc(2026, 5);
      const memoUid = 'memo-share-inline-local';
      const attachmentUid = 'att-share-inline';

      addTearDown(() async {
        await db.close();
        await attachmentStore.clearAll();
        await deleteTestDatabase(dbName);
      });

      await managedDir.create(recursive: true);
      await sourceFile.writeAsBytes(const <int>[1, 2, 3, 4]);
      await fileSystem.ensureStructure();

      final localUrl = Uri.file(sourceFile.path).toString();
      final originalContent =
          '<p>intro</p>\n<img src="$localUrl">\n![](<$localUrl>)';

      await db.upsertMemo(
        uid: memoUid,
        content: originalContent,
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: now.millisecondsSinceEpoch ~/ 1000,
        updateTimeSec: now.millisecondsSinceEpoch ~/ 1000,
        tags: const <String>[],
        attachments: [
          {
            'name': 'attachments/$attachmentUid',
            'filename': 'photo.png',
            'type': 'image/png',
            'size': sourceFile.lengthSync(),
            'externalLink': localUrl,
          },
        ],
        location: null,
        relationCount: 0,
        syncState: 1,
        lastError: null,
      );
      await db.enqueueOutbox(
        type: 'upload_attachment',
        payload: {
          'uid': attachmentUid,
          'memo_uid': memoUid,
          'file_path': sourceFile.path,
          'filename': 'photo.png',
          'mime_type': 'image/png',
          'skip_compression': true,
          'share_inline_image': true,
          'share_inline_local_url': localUrl,
        },
      );

      final controller = LocalSyncController(
        db: db,
        mutations: LocalSyncMutationService(db: db),
        fileSystem: fileSystem,
        attachmentStore: attachmentStore,
        bridgeSettingsRepository: MemoFlowBridgeSettingsRepository(
          const FlutterSecureStorage(),
          accountKey: null,
        ),
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await controller.syncNow();

      expect(result, isA<MemoSyncSuccess>());
      final row = await db.getMemoByUid(memoUid);
      final updatedContent = row?['content'] as String? ?? '';
      final attachments =
          (jsonDecode(row?['attachments_json'] as String) as List)
              .cast<Map<String, dynamic>>();
      final privateUrl = attachments.single['externalLink'] as String;

      expect(privateUrl, startsWith('file://'));
      expect(privateUrl, contains('local_attachments'));
      expect(updatedContent, contains(privateUrl));
      expect(updatedContent, isNot(contains(localUrl)));
      expect(await sourceFile.exists(), isFalse);

      final markdown = await fileSystem.readText('memos/$memoUid.md');
      expect(markdown, contains(privateUrl));
      expect(markdown, isNot(contains(localUrl)));
      expect(LocalMemo.fromDb(row!).updateTime, now.toLocal());
    },
  );

  for (final (retryBody, pinDeferred) in [
    (true, false),
    (false, false),
    (false, true),
  ]) {
    test(
      '0.31.0 retry preserves ${retryBody ? 'body' : 'metadata'} payload${pinDeferred ? ' while isolating other work' : ''}',
      () async {
        final dbName = uniqueDbName('queue_intent');
        final db = AppDatabase(dbName: dbName);
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            appSessionProvider.overrideWith((_) => _V031QueueSession()),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await db.close();
          await deleteTestDatabase(dbName);
        });
        const uid = 'fixture-memo';
        await db.upsertMemo(
          uid: uid,
          content: 'different local row',
          visibility: 'PUBLIC',
          pinned: false,
          state: 'NORMAL',
          createTimeSec: 1,
          updateTimeSec: 1,
          tags: [],
          attachments: [],
          location: null,
          syncState: 2,
        );
        const body = {
          'uid': uid,
          'content': 'queued draft',
          'visibility': 'PRIVATE',
        };
        const metadata = {'uid': uid, 'pinned': true};
        final bodyId = await db.enqueueOutbox(
          type: 'update_memo',
          payload: body,
        );
        final pinId = await db.enqueueOutbox(
          type: 'update_memo',
          payload: metadata,
        );
        for (final id in [bodyId, pinId]) {
          if (id == pinId && pinDeferred) {
            await db.markOutboxRetryScheduled(
              id,
              error: 'synthetic retry',
              retryAtMs: DateTime.utc(2099).millisecondsSinceEpoch,
            );
            continue;
          }
          await db.markOutboxQuarantined(
            id,
            error: 'synthetic fixture',
            failureCode: id == bodyId
                ? 'remote_memo_visibility_conflict'
                : 'http_client_fatal',
            failureKind: 'fatal_immediate',
          );
        }
        final selectedId = retryBody ? bodyId : pinId;
        await container
            .read(syncQueueControllerProvider)
            .retryItem(
              SyncQueueItem(
                id: selectedId,
                type: 'update_memo',
                state: pinDeferred
                    ? SyncQueueOutboxState.retry
                    : SyncQueueOutboxState.quarantined,
                attempts: 1,
                createdAt: DateTime.utc(2026),
                preview: null,
                filename: null,
                lastError: 'synthetic fixture',
                memoUid: uid,
                attachmentUid: null,
                retryAt: null,
              ),
            );
        final rows = await db.listOutboxByMemoUid(uid);
        expect(rows, hasLength(2));
        for (final (id, original) in [(bodyId, body), (pinId, metadata)]) {
          final row = rows.singleWhere((row) => row['id'] == id);
          expect(jsonDecode(row['payload'] as String), original);
          expect(
            row['state'],
            id == selectedId
                ? AppDatabase.outboxStatePending
                : AppDatabase.outboxStateQuarantined,
          );
        }
      },
    );
  }

  for (final version in ['0.31.0', '0.30.0']) {
    test('$version card retry with no task ID follows route policy', () async {
      final dbName = uniqueDbName('card_retry_route');
      final db = AppDatabase(dbName: dbName);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          appSessionProvider.overrideWith((_) => _V031QueueSession(version)),
        ],
      );
      final sync = _CardTestSyncAdapter();
      final coordinator = MemosListMutationCoordinator(
        read: container.read,
        syncOverride: sync,
      );
      addTearDown(() async {
        coordinator.dispose();
        container.dispose();
        await db.close();
        await deleteTestDatabase(dbName);
      });
      const uid = 'shared-card';
      for (final payload in [
        {
          'uid': uid,
          'content': 'ordinary retained body',
          'visibility': 'PRIVATE',
        },
        {'uid': uid, 'pinned': true},
      ]) {
        final id = await db.enqueueOutbox(
          type: 'update_memo',
          payload: payload,
        );
        await db.markOutboxQuarantined(
          id,
          error: 'fixture',
          failureCode: 'fixture',
          failureKind: 'remote_conflict',
        );
      }
      final original = await db.listOutboxByMemoUid(uid);
      final result = await coordinator.retryFailedMemoSync(uid);
      if (version == '0.31.0') {
        expect(result.kind, MemosListRetryFailedSyncResultKind.openSyncQueue);
        expect(await db.listOutboxByMemoUid(uid), original);
        expect(sync.requests, 0);
      } else {
        expect(result.kind, MemosListRetryFailedSyncResultKind.retryStarted);
        expect(result.retriedCount, 2);
        expect(sync.requests, 1);
      }
    });
  }

  test('retry rebuilds remote missing memo as create_memo', () async {
    final dbName = uniqueDbName('sync_queue_retry_remote_missing');
    final db = AppDatabase(dbName: dbName);
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    final controller = container.read(syncQueueControllerProvider);
    final now = DateTime.utc(2026, 3, 13, 18, 0);
    final displayTime = now.add(const Duration(hours: 6));

    addTearDown(() async {
      container.dispose();
      await db.close();
      await deleteTestDatabase(dbName);
    });

    await db.upsertMemo(
      uid: 'memo-remote-missing',
      content: 'memo content',
      visibility: 'PRIVATE',
      pinned: false,
      state: 'NORMAL',
      createTimeSec: now.millisecondsSinceEpoch ~/ 1000,
      displayTimeSec: displayTime.millisecondsSinceEpoch ~/ 1000,
      updateTimeSec: now.millisecondsSinceEpoch ~/ 1000,
      tags: const <String>[],
      attachments: const <Map<String, dynamic>>[],
      location: null,
      relationCount: 0,
      syncState: 2,
      lastError: 'memo not found on remote server',
    );
    final outboxId = await db.enqueueOutbox(
      type: 'update_memo',
      payload: {
        'uid': 'memo-remote-missing',
        'content': 'memo content',
        'visibility': 'PRIVATE',
        'pinned': false,
      },
    );
    await db.markOutboxQuarantined(
      outboxId,
      error: 'memo not found',
      failureCode: 'remote_missing_memo',
      failureKind: 'fatal_immediate',
    );

    await controller.retryItem(
      SyncQueueItem(
        id: outboxId,
        type: 'update_memo',
        state: SyncQueueOutboxState.quarantined,
        attempts: 1,
        createdAt: now,
        preview: 'memo content',
        filename: null,
        lastError: 'memo not found',
        memoUid: 'memo-remote-missing',
        attachmentUid: null,
        retryAt: null,
        failureCode: 'remote_missing_memo',
      ),
    );

    final rows = await db.listOutboxByMemoUid('memo-remote-missing');

    expect(rows, hasLength(1));
    expect(rows.single['type'], 'create_memo');
    expect(rows.single['state'], AppDatabase.outboxStatePending);
    final payload = jsonDecode(rows.single['payload'] as String) as Map;
    expect(payload['uid'], 'memo-remote-missing');
    expect(payload['content'], 'memo content');
    expect(payload['display_time'], displayTime.millisecondsSinceEpoch ~/ 1000);
  });

  test('retry falls back to requeue when memo cannot be rebuilt', () async {
    final dbName = uniqueDbName('sync_queue_retry_missing_local_memo');
    final db = AppDatabase(dbName: dbName);
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    final controller = container.read(syncQueueControllerProvider);
    final now = DateTime.utc(2026, 3, 13, 18, 0);

    addTearDown(() async {
      container.dispose();
      await db.close();
      await deleteTestDatabase(dbName);
    });

    final outboxId = await db.enqueueOutbox(
      type: 'delete_memo',
      payload: {'uid': 'memo-deleted-locally', 'force': false},
    );
    await db.markOutboxQuarantined(
      outboxId,
      error: 'request rejected',
      failureCode: 'http_client_fatal',
      failureKind: 'fatal_immediate',
    );

    await controller.retryItem(
      SyncQueueItem(
        id: outboxId,
        type: 'delete_memo',
        state: SyncQueueOutboxState.quarantined,
        attempts: 1,
        createdAt: now,
        preview: null,
        filename: null,
        lastError: 'request rejected',
        memoUid: 'memo-deleted-locally',
        attachmentUid: null,
        retryAt: null,
        failureCode: 'http_client_fatal',
      ),
    );

    final rows = await db.listOutboxByMemoUid('memo-deleted-locally');

    expect(rows, hasLength(1));
    expect(rows.single['type'], 'delete_memo');
    expect(rows.single['state'], AppDatabase.outboxStatePending);
    expect(rows.single['failure_code'], isNull);
  });

  test('retry rebuild keeps delete_attachment tasks for local memo', () async {
    final dbName = uniqueDbName('sync_queue_retry_keeps_delete_attachment');
    final db = AppDatabase(dbName: dbName);
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    final controller = container.read(syncQueueControllerProvider);
    final now = DateTime.utc(2026, 3, 13, 18, 0);

    addTearDown(() async {
      container.dispose();
      await db.close();
      await deleteTestDatabase(dbName);
    });

    await db.upsertMemo(
      uid: 'memo-delete-attachment',
      content: 'memo content',
      visibility: 'PRIVATE',
      pinned: false,
      state: 'NORMAL',
      createTimeSec: now.millisecondsSinceEpoch ~/ 1000,
      updateTimeSec: now.millisecondsSinceEpoch ~/ 1000,
      tags: const <String>[],
      attachments: const <Map<String, dynamic>>[],
      location: null,
      relationCount: 0,
      syncState: 2,
      lastError: 'attachment delete failed',
    );
    final outboxId = await db.enqueueOutbox(
      type: 'delete_attachment',
      payload: {
        'attachment_name': 'resources/att-old',
        'memo_uid': 'memo-delete-attachment',
      },
    );
    await db.markOutboxQuarantined(
      outboxId,
      error: 'server rejected delete',
      failureCode: 'http_client_fatal',
      failureKind: 'fatal_immediate',
    );

    await controller.retryItem(
      SyncQueueItem(
        id: outboxId,
        type: 'delete_attachment',
        state: SyncQueueOutboxState.quarantined,
        attempts: 1,
        createdAt: now,
        preview: null,
        filename: null,
        lastError: 'server rejected delete',
        memoUid: 'memo-delete-attachment',
        attachmentUid: null,
        retryAt: null,
        failureCode: 'http_client_fatal',
      ),
    );

    final rows = await db.listOutboxByMemoUid('memo-delete-attachment');

    expect(rows, hasLength(2));
    expect(
      rows.map((row) => row['type']),
      containsAll(<String>['update_memo', 'delete_attachment']),
    );

    final deleteRow = rows.firstWhere(
      (row) => row['type'] == 'delete_attachment',
    );
    expect(deleteRow['state'], AppDatabase.outboxStatePending);
    expect(deleteRow['failure_code'], isNull);
    final deletePayload = jsonDecode(deleteRow['payload'] as String) as Map;
    expect(deletePayload['attachment_name'], 'resources/att-old');
  });

  test('deleteItem keeps failed create_memo as local-only memo', () async {
    final dbName = uniqueDbName('sync_queue_delete_local_only_create_memo');
    final db = AppDatabase(dbName: dbName);
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    final controller = container.read(syncQueueControllerProvider);
    final now = DateTime.utc(2026, 4, 2, 3, 0);

    addTearDown(() async {
      container.dispose();
      await db.close();
      await deleteTestDatabase(dbName);
    });

    await db.upsertMemo(
      uid: 'memo-local-only',
      content: 'memo stays local',
      visibility: 'PRIVATE',
      pinned: false,
      state: 'NORMAL',
      createTimeSec: now.millisecondsSinceEpoch ~/ 1000,
      updateTimeSec: now.millisecondsSinceEpoch ~/ 1000,
      tags: const <String>[],
      attachments: const <Map<String, dynamic>>[],
      location: null,
      relationCount: 0,
      syncState: 2,
      lastError: 'content too long (max 8192 characters)',
    );
    final outboxId = await db.enqueueOutbox(
      type: 'create_memo',
      payload: {
        'uid': 'memo-local-only',
        'content': 'memo stays local',
        'visibility': 'PRIVATE',
        'pinned': false,
      },
    );

    await controller.deleteItem(
      SyncQueueItem(
        id: outboxId,
        type: 'create_memo',
        state: SyncQueueOutboxState.error,
        attempts: 1,
        createdAt: now,
        preview: 'memo stays local',
        filename: null,
        lastError: 'content too long (max 8192 characters)',
        memoUid: 'memo-local-only',
        attachmentUid: null,
        retryAt: null,
        failureCode: 'content_too_long',
      ),
    );

    final row = await db.getMemoByUid('memo-local-only');
    expect(row, isNotNull);
    expect(row?['sync_state'], 2);
    expect(isLocalOnlySyncPausedError(row?['last_error'] as String?), isTrue);
    expect(await db.listOutboxByMemoUid('memo-local-only'), isEmpty);
  });

  test(
    'deleteItem marks active create_memo as local-only error instead of pending',
    () async {
      final dbName = uniqueDbName('sync_queue_delete_active_local_only_create');
      final db = AppDatabase(dbName: dbName);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      final controller = container.read(syncQueueControllerProvider);
      final now = DateTime.utc(2026, 4, 2, 3, 0);

      addTearDown(() async {
        container.dispose();
        await db.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-active-local-only',
        content: 'memo becomes local only',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: now.millisecondsSinceEpoch ~/ 1000,
        updateTimeSec: now.millisecondsSinceEpoch ~/ 1000,
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[],
        location: null,
        relationCount: 0,
        syncState: 1,
        lastError: null,
      );
      final outboxId = await db.enqueueOutbox(
        type: 'create_memo',
        payload: {
          'uid': 'memo-active-local-only',
          'content': 'memo becomes local only',
          'visibility': 'PRIVATE',
          'pinned': false,
        },
      );

      await controller.deleteItem(
        SyncQueueItem(
          id: outboxId,
          type: 'create_memo',
          state: SyncQueueOutboxState.pending,
          attempts: 0,
          createdAt: now,
          preview: 'memo becomes local only',
          filename: null,
          lastError: null,
          memoUid: 'memo-active-local-only',
          attachmentUid: null,
          retryAt: null,
          failureCode: null,
        ),
      );

      final row = await db.getMemoByUid('memo-active-local-only');
      expect(row, isNotNull);
      expect(row?['sync_state'], 2);
      expect(isLocalOnlySyncPausedError(row?['last_error'] as String?), isTrue);
      expect(await db.listOutboxByMemoUid('memo-active-local-only'), isEmpty);
    },
  );

  test(
    'deleteItem clears sibling upload tasks for local-only create_memo',
    () async {
      final dbName = uniqueDbName(
        'sync_queue_delete_local_only_create_memo_attachments',
      );
      final db = AppDatabase(dbName: dbName);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      final controller = container.read(syncQueueControllerProvider);
      final now = DateTime.utc(2026, 4, 2, 3, 0);

      addTearDown(() async {
        container.dispose();
        await db.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-local-only-attachments',
        content: 'memo keeps local attachments',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: now.millisecondsSinceEpoch ~/ 1000,
        updateTimeSec: now.millisecondsSinceEpoch ~/ 1000,
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[
          {
            'name': 'attachments/att-local-only',
            'filename': 'sample.png',
            'type': 'image/png',
            'size': 42,
            'externalLink': 'file:///tmp/sample.png',
          },
        ],
        location: null,
        relationCount: 0,
        syncState: 2,
        lastError: 'content too long (max 8192 characters)',
      );
      final createOutboxId = await db.enqueueOutbox(
        type: 'create_memo',
        payload: {
          'uid': 'memo-local-only-attachments',
          'content': 'memo keeps local attachments',
          'visibility': 'PRIVATE',
          'pinned': false,
        },
      );
      await db.enqueueOutbox(
        type: 'upload_attachment',
        payload: {
          'uid': 'att-local-only',
          'memo_uid': 'memo-local-only-attachments',
          'file_path': '/tmp/sample.png',
          'filename': 'sample.png',
          'mime_type': 'image/png',
          'file_size': 42,
        },
      );

      await controller.deleteItem(
        SyncQueueItem(
          id: createOutboxId,
          type: 'create_memo',
          state: SyncQueueOutboxState.error,
          attempts: 1,
          createdAt: now,
          preview: 'memo keeps local attachments',
          filename: null,
          lastError: 'content too long (max 8192 characters)',
          memoUid: 'memo-local-only-attachments',
          attachmentUid: null,
          retryAt: null,
          failureCode: 'content_too_long',
        ),
      );

      final row = await db.getMemoByUid('memo-local-only-attachments');
      expect(row, isNotNull);
      expect(row?['sync_state'], 2);
      expect(isLocalOnlySyncPausedError(row?['last_error'] as String?), isTrue);
      expect(
        jsonDecode(row?['attachments_json'] as String) as List,
        hasLength(1),
      );
      expect(
        await db.listOutboxByMemoUid('memo-local-only-attachments'),
        isEmpty,
      );
    },
  );

  test(
    'deleteItem keeps attachment placeholder for local-only upload',
    () async {
      final dbName = uniqueDbName(
        'sync_queue_delete_local_only_upload_attachment',
      );
      final db = AppDatabase(dbName: dbName);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      final controller = container.read(syncQueueControllerProvider);
      final now = DateTime.utc(2026, 4, 2, 3, 0);

      addTearDown(() async {
        container.dispose();
        await db.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-local-only-upload',
        content: 'memo keeps pending upload locally',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: now.millisecondsSinceEpoch ~/ 1000,
        updateTimeSec: now.millisecondsSinceEpoch ~/ 1000,
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[
          {
            'name': 'attachments/att-local-only-upload',
            'filename': 'sample.png',
            'type': 'image/png',
            'size': 42,
            'externalLink': 'file:///tmp/sample.png',
          },
        ],
        location: null,
        relationCount: 0,
        syncState: 2,
        lastError: markLocalOnlySyncPausedError(
          'attachment upload paused for local-only memo',
        ),
      );
      final uploadOutboxId = await db.enqueueOutbox(
        type: 'upload_attachment',
        payload: {
          'uid': 'att-local-only-upload',
          'memo_uid': 'memo-local-only-upload',
          'file_path': '/tmp/sample.png',
          'filename': 'sample.png',
          'mime_type': 'image/png',
          'file_size': 42,
        },
      );

      await controller.deleteItem(
        SyncQueueItem(
          id: uploadOutboxId,
          type: 'upload_attachment',
          state: SyncQueueOutboxState.error,
          attempts: 1,
          createdAt: now,
          preview: 'memo keeps pending upload locally',
          filename: 'sample.png',
          lastError: 'file missing',
          memoUid: 'memo-local-only-upload',
          attachmentUid: 'att-local-only-upload',
          retryAt: null,
          failureCode: 'file_not_found',
        ),
      );

      final row = await db.getMemoByUid('memo-local-only-upload');
      expect(row, isNotNull);
      expect(isLocalOnlySyncPausedError(row?['last_error'] as String?), isTrue);
      expect(
        jsonDecode(row?['attachments_json'] as String) as List,
        hasLength(1),
      );
      expect(await db.listOutboxByMemoUid('memo-local-only-upload'), isEmpty);
    },
  );
}

class _PassThroughAttachmentPreprocessor implements AttachmentPreprocessor {
  @override
  Future<AttachmentPreprocessResult> preprocess(
    AttachmentPreprocessRequest request,
  ) async {
    final file = File(request.filePath);
    return AttachmentPreprocessResult(
      filePath: request.filePath,
      filename: request.filename,
      mimeType: request.mimeType,
      size: await file.length(),
      width: 1,
      height: 1,
      hash: 'test-hash',
      sourceSize: await file.length(),
      sourceWidth: 1,
      sourceHeight: 1,
      sourceDisplayWidth: 1,
      sourceDisplayHeight: 1,
    );
  }
}
