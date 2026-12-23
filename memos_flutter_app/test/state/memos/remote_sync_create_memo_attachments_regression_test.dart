import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:memos_flutter_app/application/attachments/attachment_preprocessor.dart';
import 'package:memos_flutter_app/application/sync/sync_error.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/logs/sync_queue_progress_tracker.dart';
import 'package:memos_flutter_app/data/logs/sync_status_tracker.dart';
import 'package:memos_flutter_app/data/models/image_bed_settings.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/models/memo_sort_order.dart';
import 'package:memos_flutter_app/data/repositories/image_bed_settings_repository.dart';
import 'package:memos_flutter_app/features/share/share_inline_image_content.dart';
import 'package:memos_flutter_app/state/memos/memo_editor_providers.dart';
import 'package:memos_flutter_app/state/memos/memo_mutation_service.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/memos/note_input_providers.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_controller.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_models.dart';
import 'package:memos_flutter_app/state/system/database_provider.dart';

import '../../test_support.dart';

void main() {
  late TestSupport support;

  setUpAll(() async {
    support = await initializeTestSupport();
  });

  tearDownAll(() async {
    await support.dispose();
  });

  group('v0.31 queued update audience guard', () {
    for (final (expected, remote) in <(Object?, String?)>[
      ('PRIVATE', 'PUBLIC'),
      ('PRIVATE', 'PROTECTED'),
      ('PUBLIC', 'PRIVATE'),
      ('PRIVATE', null),
      ('PRIVATE', 'SPACE'),
      ('SPACE', 'SPACE'),
      ('UNKNOWN', 'UNKNOWN'),
      (0, 'PRIVATE'),
      (null, 'PRIVATE'),
    ]) {
      test('holds queued text: expected $expected, remote $remote', () {
        expect(
          allowsV031QueuedMemoUpdate(
            sendsContent: true,
            expectedVisibility: expected,
            remoteVisibility: remote,
          ),
          isFalse,
        );
      });
    }

    for (final audience in ['PRIVATE', 'PROTECTED', 'PUBLIC']) {
      test('permits queued text when $audience matches', () {
        expect(
          allowsV031QueuedMemoUpdate(
            sendsContent: true,
            expectedVisibility: audience,
            remoteVisibility: audience,
          ),
          isTrue,
        );
      });
    }

    test('permits metadata-only updates without a text audience', () {
      expect(
        allowsV031QueuedMemoUpdate(
          sendsContent: false,
          expectedVisibility: null,
          remoteVisibility: 'PRIVATE',
        ),
        isTrue,
      );
    });

    test('still holds a differing explicit visibility without text', () {
      expect(
        allowsV031QueuedMemoUpdate(
          sendsContent: false,
          expectedVisibility: 'PRIVATE',
          remoteVisibility: 'PUBLIC',
        ),
        isFalse,
      );
    });
  });

  for (final version in [MemoApiVersion.v031, MemoApiVersion.v030]) {
    test(
      '${version.versionString} sync pushes and pulls edits on the same private text memo',
      () async {
        final server = await _RemoteSyncAttachmentRegressionServer.start();
        final dbName = uniqueDbName('remote_sync_${version.name}_text');
        final db = AppDatabase(dbName: dbName);
        addTearDown(() async {
          await db.close();
          await server.close();
          await deleteTestDatabase(dbName);
        });
        final api = MemoApiFacade.authenticated(
          baseUrl: server.baseUrl,
          personalAccessToken: 'test-pat',
          version: version,
        );
        final controller = RemoteSyncController(
          db: db,
          api: api,
          currentUserName: 'users/1',
          syncStatusTracker: SyncStatusTracker(),
          syncQueueProgressTracker: SyncQueueProgressTracker(),
          imageBedRepository: _FakeImageBedSettingsRepository(),
          attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
        );
        addTearDown(controller.dispose);
        Future<void> sync() async {
          expect(
            await HttpOverrides.runWithHttpOverrides(
              controller.syncNow,
              _PassthroughHttpOverrides(),
            ),
            isA<MemoSyncSuccess>(),
          );
        }

        const uid = 'fixture-text';
        const path = '/api/v1/memos/$uid';
        await db.enqueueOutbox(
          type: 'create_memo',
          payload: {
            'uid': uid,
            'content': 'app created',
            'visibility': 'PRIVATE',
          },
        );
        await sync();
        final post = server.requests.singleWhere((r) => r.method == 'POST');
        expect(post.path, '/api/v1/memos');
        expect(post.queryParameters['memoId'], uid);
        expect(post.jsonBody?['visibility'], 'PRIVATE');
        expect(post.jsonBody?['content'], 'app created');
        expect(server.createdMemo?['name'], 'memos/$uid');

        await db.enqueueOutbox(
          type: 'update_memo',
          payload: {
            'uid': uid,
            'content': 'app edited',
            'visibility': 'PRIVATE',
            if (version == MemoApiVersion.v031) 'visibility_changed': false,
          },
        );
        await sync();
        final patch = server.requests.singleWhere((r) => r.method == 'PATCH');
        expect(patch.path, path);
        final v031 = version == MemoApiVersion.v031;
        expect(
          patch.queryParameters['updateMask'],
          v031 ? 'content' : 'content,visibility',
        );
        expect(patch.jsonBody, {
          'name': 'memos/$uid',
          'content': 'app edited',
          if (!v031) 'visibility': 'PRIVATE',
        });
        // A body is sent after one read of the memo: a text another device
        // wrote since is not replaced.
        expect(
          server.requests.where((r) => r.method == 'GET' && r.path == path),
          hasLength(1),
        );
        expect(server.createdMemo?['content'], 'app edited');
        expect(server.createdMemo?['visibility'], 'PRIVATE');

        if (v031) {
          final local = (await db.getMemoByUid(uid))!;
          await db.upsertMemo(
            uid: uid,
            content: 'queued text',
            visibility: 'PRIVATE',
            pinned: false,
            state: 'NORMAL',
            createTimeSec: local['create_time'] as int,
            updateTimeSec: (local['update_time'] as int) + 1,
            tags: [],
            attachments: [],
            location: null,
            syncState: 1,
          );
          await db.enqueueOutbox(
            type: 'update_memo',
            payload: {
              'uid': uid,
              'content': 'queued text',
              'visibility': 'PRIVATE',
            },
          );
          server.setVisibility('SPACE');
          final result = await HttpOverrides.runWithHttpOverrides(
            controller.syncNow,
            _PassthroughHttpOverrides(),
          );
          expect(result, isA<MemoSyncSuccessWithAttention>());
          expect(
            server.requests.where((r) => r.method == 'PATCH'),
            hasLength(1),
          );
          expect(server.createdMemo?['visibility'], 'SPACE');
          final held = await db.getLatestOutboxAttention();
          expect(held, isNotNull);
          final queued = await (await db.db).query(
            'outbox',
            where: 'id = ?',
            whereArgs: [held!['id']],
          );
          expect(queued.single['payload'], contains('queued text'));
          final pending = (await db.getMemoByUid(uid))!;
          expect(pending['sync_state'], isNot(0));
          expect(pending['content'], 'queued text');
          for (final unverified in ['PUBLIC', null]) {
            // A differing old visibility could be an explicit user edit; a
            // missing one must not inherit the read model's PRIVATE default.
            server.setVisibility(unverified);
            await db.retryOutboxItem(held['id'] as int);
            expect(
              await HttpOverrides.runWithHttpOverrides(
                controller.syncNow,
                _PassthroughHttpOverrides(),
              ),
              isA<MemoSyncSuccessWithAttention>(),
            );
            expect(
              server.requests.where((r) => r.method == 'PATCH'),
              hasLength(1),
            );
            expect((await db.getLatestOutboxAttention())?['id'], held['id']);
            final retained = await db.getMemoByUid(uid);
            expect(retained?['sync_state'], 2);
            expect(retained?['content'], 'queued text');
          }
          server.setVisibility('PRIVATE');
          await db.retryOutboxItem(held['id'] as int);
          await sync();
          expect(server.createdMemo?['content'], 'queued text');
          final retry = server.requests.lastWhere((r) => r.method == 'PATCH');
          expect(retry.queryParameters['updateMask'], 'content');
          expect(retry.jsonBody, isNot(contains('visibility')));

          await db.enqueueOutbox(
            type: 'update_memo',
            payload: {'uid': uid, 'pinned': true},
          );
          await sync();
          final pin = server.requests.lastWhere((r) => r.method == 'PATCH');
          expect(pin.queryParameters['updateMask'], 'pinned');
          expect(pin.jsonBody, {'name': 'memos/$uid', 'pinned': true});
        }

        server.editFromServer('server edited');
        await sync();
        final pulled = await db.getMemoByUid(uid);
        expect(pulled?['content'], 'server edited');
        expect(pulled?['visibility'], 'PRIVATE');
        expect(pulled?['sync_state'], 0);

        if (v031) {
          // Seed an already isolated edit. This fixture only sends a pin.
          const localText = 'synthetic local draft';
          await db.upsertMemo(
            uid: uid,
            content: localText,
            visibility: 'PRIVATE',
            pinned: false,
            state: 'NORMAL',
            createTimeSec: pulled!['create_time'] as int,
            updateTimeSec: pulled['update_time'] as int,
            tags: [],
            attachments: [],
            location: null,
            syncState: 2,
            lastError: 'held edit fixture',
          );
          final heldId = await db.enqueueOutbox(
            type: 'update_memo',
            payload: {
              'uid': uid,
              'content': localText,
              'visibility': 'PRIVATE',
            },
          );
          await db.markOutboxQuarantined(
            heldId,
            error: 'held edit fixture',
            failureCode: 'remote_memo_visibility_conflict',
            failureKind: 'remote_conflict',
          );
          server.editFromServer('newer synthetic server text');
          await db.enqueueOutbox(
            type: 'update_memo',
            payload: {'uid': uid, 'pinned': false},
          );
          expect(
            await HttpOverrides.runWithHttpOverrides(
              controller.syncNow,
              _PassthroughHttpOverrides(),
            ),
            isA<MemoSyncSuccessWithAttention>(),
          );
          final pin = server.requests.lastWhere((r) => r.method == 'PATCH');
          expect(pin.queryParameters['updateMask'], 'pinned');
          expect(pin.jsonBody, {'name': 'memos/$uid', 'pinned': false});
          final retained = await db.getMemoByUid(uid);
          expect(retained?['sync_state'], 2);
          expect(retained?['last_error'], 'held edit fixture');
          expect(retained?['content'], localText);
          final queued = await db.listOutboxByMemoUid(
            uid,
            states: {AppDatabase.outboxStateQuarantined},
          );
          expect(queued.single['id'], heldId);
          expect(jsonDecode(queued.single['payload'] as String), {
            'uid': uid,
            'content': localText,
            'visibility': 'PRIVATE',
          });
        }
      },
    );
  }

  test(
    '0.30.0 sync follows pagination and only imports the current user’s memos',
    () async {
      final server = await _RemoteSyncTagCompatibilityServer.start(
        pageOneAtATime: true,
        memos: [
          for (final (uid, creator) in [
            ('other-memo', 'users/other'),
            ('owned-memo', 'users/demo'),
          ])
            {
              'name': 'memos/$uid',
              'creator': creator,
              'content': 'fixture $uid',
              'visibility': creator == 'users/demo' ? 'PRIVATE' : 'PUBLIC',
              'state': 'NORMAL',
              'createTime': '2024-01-01T00:00:00Z',
              'updateTime': '2024-01-01T00:01:00Z',
            },
        ],
      );
      final dbName = uniqueDbName('remote_sync_v030_text');
      final db = AppDatabase(dbName: dbName);
      addTearDown(() async {
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });
      await _runTagCompatibilitySync(
        server: server,
        db: db,
        version: MemoApiVersion.v030,
      );
      expect(
        server.listRequests,
        containsAllInOrder([('NORMAL', ''), ('NORMAL', 'fixture-page-2')]),
      );
      expect(server.listRequests.map((r) => r.$1), contains('ARCHIVED'));
      final memo = await db.getMemoByUid('owned-memo');
      expect(memo?['content'], 'fixture owned-memo');
      expect(memo?['sync_state'], 0);
      expect(await db.getMemoByUid('other-memo'), isNull);
    },
  );

  test(
    'RemoteSyncController persists v0.27 backend-compatible tags into local tag tables',
    () async {
      const memoUid = 'remote-tags-1';
      const ampersandTag = 'science&tech';
      const emojiTag = 'watch\u{1F441}\uFE0F';
      final server = await _RemoteSyncTagCompatibilityServer.start(
        memos: const <Map<String, Object?>>[
          <String, Object?>{
            'name': 'memos/$memoUid',
            'creator': 'users/demo',
            'content': 'Backend payload tags should be preserved.',
            'visibility': 'PRIVATE',
            'pinned': false,
            'state': 'NORMAL',
            'createTime': '2026-03-13T18:00:00Z',
            'updateTime': '2026-03-13T18:00:00Z',
            'tags': <String>[ampersandTag, emojiTag],
            'attachments': <Object>[],
          },
        ],
      );
      final dbName = uniqueDbName('remote_sync_v027_tags');
      final db = AppDatabase(dbName: dbName);
      addTearDown(() async {
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await _runTagCompatibilitySync(server: server, db: db);

      await _expectLocalTag(db, memoUid: memoUid, tag: ampersandTag);
      await _expectLocalTag(db, memoUid: memoUid, tag: emojiTag);
    },
  );

  test(
    'RemoteSyncController ignores middle-line fallback tags when v0.27 payload tags are empty',
    () async {
      const memoUid = 'remote-tags-2';
      const middleTag = 'middle-tag';
      final server = await _RemoteSyncTagCompatibilityServer.start(
        memos: const <Map<String, Object?>>[
          <String, Object?>{
            'name': 'memos/$memoUid',
            'creator': 'users/demo',
            'content': 'first line\nmiddle line #middle-tag\nlast line',
            'visibility': 'PRIVATE',
            'pinned': false,
            'state': 'NORMAL',
            'createTime': '2026-03-13T18:00:00Z',
            'updateTime': '2026-03-13T18:00:00Z',
            'tags': <String>[],
            'attachments': <Object>[],
          },
        ],
      );
      final dbName = uniqueDbName('remote_sync_v027_middle_tag');
      final db = AppDatabase(dbName: dbName);
      addTearDown(() async {
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await _runTagCompatibilitySync(server: server, db: db);

      await _expectNoLocalTag(db, memoUid: memoUid, tag: middleTag);
    },
  );

  test(
    'memo time adjustment updates local timestamps and enqueues payload',
    () async {
      final dbName = uniqueDbName('memo_mutation_adjust_time');
      final db = AppDatabase(dbName: dbName);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );

      addTearDown(() async {
        container.dispose();
        await db.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-old',
        content: 'old time',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1735689600,
        displayTimeSec: 1735689600,
        updateTimeSec: 1735689600,
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[],
        location: null,
        relationCount: 0,
        syncState: 0,
      );
      await db.upsertMemo(
        uid: 'memo-newer',
        content: 'newer time',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1735776000,
        displayTimeSec: 1735776000,
        updateTimeSec: 1735776000,
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[],
        location: null,
        relationCount: 0,
        syncState: 0,
      );

      final before = LocalMemo.fromDb((await db.getMemoByUid('memo-old'))!);
      final selectedTime = DateTime.fromMillisecondsSinceEpoch(
        1735862400 * 1000,
        isUtc: true,
      ).toLocal();

      await container
          .read(memoMutationServiceProvider)
          .adjustMemoTime(memo: before, selectedTime: selectedTime);

      final after = await db.getMemoByUid('memo-old');
      expect(after, isNotNull);
      expect(after!['create_time'], 1735862400);
      expect(after['display_time'], 1735862400);
      expect(after['sync_state'], SyncState.pending.index);

      final rows = await db.listMemos(limit: 10);
      expect(rows.first['uid'], 'memo-old');

      final pending = await db.listOutboxPending(limit: 10);
      expect(pending, hasLength(1));
      expect(pending.single['type'], 'update_memo');
      final payload =
          jsonDecode(pending.single['payload'] as String)
              as Map<String, dynamic>;
      expect(payload['uid'], 'memo-old');
      expect(payload['create_time'], 1735862400);
      expect(payload['display_time'], 1735862400);
    },
  );

  test(
    'RemoteSyncController keeps memo pending for update_memo when attachment tasks remain',
    () async {
      final server = await _RemoteSyncAttachmentRegressionServer.start();
      final dbName = uniqueDbName('remote_sync_update_waits_for_attachment');
      final db = AppDatabase(dbName: dbName);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'test-pat',
        version: MemoApiVersion.v023,
      );

      addTearDown(() async {
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-1',
        content: 'memo updated before upload',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1773424800,
        updateTimeSec: 1773424800,
        tags: const <String>[],
        attachments: const [
          {
            'name': 'attachments/att-1',
            'filename': 'sample.png',
            'type': 'image/png',
            'size': 42,
            'externalLink': 'file:///tmp/sample.png',
          },
        ],
        location: null,
        relationCount: 0,
        syncState: 1,
        lastError: null,
      );
      await db.enqueueOutbox(
        type: 'update_memo',
        payload: {
          'uid': 'memo-1',
          'content': 'memo updated before upload',
          'visibility': 'PRIVATE',
          'pinned': false,
        },
      );
      final uploadOutboxId = await db.enqueueOutbox(
        type: 'upload_attachment',
        payload: {
          'uid': 'att-1',
          'memo_uid': 'memo-1',
          'file_path': '/tmp/sample.png',
          'filename': 'sample.png',
          'mime_type': 'image/png',
          'file_size': 42,
        },
      );
      final sqlite = await db.db;
      await sqlite.rawUpdate('UPDATE outbox SET state = ? WHERE id = ?', [
        AppDatabase.outboxStateError,
        uploadOutboxId,
      ]);

      final controller = RemoteSyncController(
        db: db,
        api: api,
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await HttpOverrides.runWithHttpOverrides(
        () => controller.syncNow(),
        _PassthroughHttpOverrides(),
      );

      expect(result, isA<MemoSyncSuccessWithAttention>());
      final row = await db.getMemoByUid('memo-1');
      expect(row?['sync_state'], 1);
    },
  );

  test('RemoteSyncController sends timestamp fields for update_memo', () async {
    final server = await _RemoteSyncAttachmentRegressionServer.start();
    final dbName = uniqueDbName('remote_sync_update_memo_time');
    final db = AppDatabase(dbName: dbName);
    final api = MemoApiFacade.authenticated(
      baseUrl: server.baseUrl,
      personalAccessToken: 'test-pat',
      version: MemoApiVersion.v027,
    );

    addTearDown(() async {
      await db.close();
      await server.close();
      await deleteTestDatabase(dbName);
    });

    final adjusted = DateTime.utc(2026, 1, 2, 3, 4, 5);
    final adjustedSec = adjusted.millisecondsSinceEpoch ~/ 1000;
    final refreshed = DateTime.utc(2026, 3, 14, 4, 5, 6);
    final refreshedSec = refreshed.millisecondsSinceEpoch ~/ 1000;

    await db.upsertMemo(
      uid: 'memo-time',
      content: 'memo time update',
      visibility: 'PRIVATE',
      pinned: false,
      state: 'NORMAL',
      createTimeSec: 1773424800,
      displayTimeSec: 1773424800,
      updateTimeSec: refreshedSec,
      tags: const <String>[],
      attachments: const <Map<String, dynamic>>[],
      location: null,
      relationCount: 0,
      syncState: 1,
      lastError: null,
    );
    await db.upsertMemo(
      uid: 'memo-older-update',
      content: 'older updated memo',
      visibility: 'PRIVATE',
      pinned: false,
      state: 'NORMAL',
      createTimeSec: 1773424900,
      displayTimeSec: 1773424900,
      updateTimeSec: 1773424900,
      tags: const <String>[],
      attachments: const <Map<String, dynamic>>[],
      location: null,
      relationCount: 0,
      syncState: 0,
      lastError: null,
    );
    await db.enqueueOutbox(
      type: 'update_memo',
      payload: {
        'uid': 'memo-time',
        'create_time': adjustedSec,
        'display_time': adjustedSec,
        'update_time': refreshedSec,
      },
    );

    final controller = RemoteSyncController(
      db: db,
      api: api,
      currentUserName: 'users/1',
      syncStatusTracker: SyncStatusTracker(),
      syncQueueProgressTracker: SyncQueueProgressTracker(),
      imageBedRepository: _FakeImageBedSettingsRepository(),
      attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
    );
    addTearDown(controller.dispose);

    final result = await HttpOverrides.runWithHttpOverrides(
      () => controller.syncNow(),
      _PassthroughHttpOverrides(),
    );

    expect(result, isA<MemoSyncSuccess>());
    final patchRequest = server.requests.singleWhere(
      (request) =>
          request.method == 'PATCH' &&
          request.path == '/api/v1/memos/memo-time',
    );
    expect(
      DateTime.parse(patchRequest.jsonBody?['createTime'] as String).toUtc(),
      adjusted,
    );
    expect(
      DateTime.parse(patchRequest.jsonBody?['displayTime'] as String).toUtc(),
      adjusted,
    );
    expect(
      DateTime.parse(patchRequest.jsonBody?['updateTime'] as String).toUtc(),
      refreshed,
    );
    expect(
      patchRequest.queryParameters['updateMask'],
      'create_time,display_time,update_time',
    );

    final sortedRows = await db.listMemos(
      state: 'NORMAL',
      sortOrder: MemoSortOrder.updateDesc,
      limit: 2,
    );
    expect(sortedRows.first['uid'], 'memo-time');
    expect(sortedRows.first['update_time'], refreshedSec);
  });

  test(
    'RemoteSyncController keeps memo pending when later attachment tasks remain',
    () async {
      final server = await _RemoteSyncAttachmentRegressionServer.start();
      final dbName = uniqueDbName(
        'remote_sync_create_waits_for_attachment_tasks',
      );
      final db = AppDatabase(dbName: dbName);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'test-pat',
        version: MemoApiVersion.v023,
      );

      addTearDown(() async {
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-1',
        content: 'memo waiting for upload retry',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1773424800,
        updateTimeSec: 1773424800,
        tags: const <String>[],
        attachments: const [
          {
            'name': 'attachments/att-1',
            'filename': 'sample.png',
            'type': 'image/png',
            'size': 42,
            'externalLink': 'file:///tmp/sample.png',
          },
        ],
        location: null,
        relationCount: 0,
        syncState: 1,
        lastError: null,
      );
      await db.enqueueOutbox(
        type: 'create_memo',
        payload: {
          'uid': 'memo-1',
          'content': 'memo waiting for upload retry',
          'visibility': 'PRIVATE',
          'pinned': false,
          'has_attachments': true,
          'create_time': 1773424800,
          'display_time': 1773424800,
        },
      );
      final uploadOutboxId = await db.enqueueOutbox(
        type: 'upload_attachment',
        payload: {
          'uid': 'att-1',
          'memo_uid': 'memo-1',
          'file_path': '/tmp/sample.png',
          'filename': 'sample.png',
          'mime_type': 'image/png',
          'file_size': 42,
        },
      );
      final sqlite = await db.db;
      await sqlite.rawUpdate('UPDATE outbox SET state = ? WHERE id = ?', [
        AppDatabase.outboxStateError,
        uploadOutboxId,
      ]);

      final controller = RemoteSyncController(
        db: db,
        api: api,
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await HttpOverrides.runWithHttpOverrides(
        () => controller.syncNow(),
        _PassthroughHttpOverrides(),
      );

      expect(result, isA<MemoSyncSuccessWithAttention>());
      final row = await db.getMemoByUid('memo-1');
      expect(row?['sync_state'], 1);
    },
  );

  test(
    'RemoteSyncController does not prune memo after deleting failed create_memo task',
    () async {
      final server = await _RemoteSyncAttachmentRegressionServer.start();
      final dbName = uniqueDbName(
        'remote_sync_keeps_local_only_memo_after_queue_delete',
      );
      final db = AppDatabase(dbName: dbName);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'test-pat',
        version: MemoApiVersion.v023,
      );
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      final now = DateTime.utc(2026, 4, 2, 3, 0);

      addTearDown(() async {
        container.dispose();
        await db.close();
        await server.close();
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

      await container
          .read(syncQueueControllerProvider)
          .deleteItem(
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

      final controller = RemoteSyncController(
        db: db,
        api: api,
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await HttpOverrides.runWithHttpOverrides(
        () => controller.syncNow(),
        _PassthroughHttpOverrides(),
      );

      expect(result, isA<MemoSyncSuccess>());
      final row = await db.getMemoByUid('memo-local-only');
      expect(row, isNotNull);
      expect(isLocalOnlySyncPausedError(row?['last_error'] as String?), isTrue);
      expect(row?['sync_state'], isNot(0));
    },
  );

  test(
    'RemoteSyncController keeps memo pending until queued create_memo runs',
    () async {
      final server = await _RemoteSyncAttachmentRegressionServer.start();
      final dbName = uniqueDbName(
        'remote_sync_create_stays_pending_until_create_task_runs',
      );
      final db = AppDatabase(dbName: dbName);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'test-pat',
        version: MemoApiVersion.v023,
      );
      final tempDir = await support.createTempDir(
        'remote_sync_pending_until_create_task_runs',
      );
      final attachmentFile = File(
        '${tempDir.path}${Platform.pathSeparator}sample.png',
      );
      await attachmentFile.writeAsBytes(const <int>[
        137,
        80,
        78,
        71,
        1,
        2,
        3,
        4,
      ]);

      addTearDown(() async {
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-1',
        content: 'memo still waiting for create',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1773424800,
        updateTimeSec: 1773424800,
        tags: const <String>[],
        attachments: [
          {
            'name': 'attachments/att-1',
            'filename': 'sample.png',
            'type': 'image/png',
            'size': await attachmentFile.length(),
            'externalLink': Uri.file(attachmentFile.path).toString(),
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
          'uid': 'att-1',
          'memo_uid': 'memo-1',
          'file_path': attachmentFile.path,
          'filename': 'sample.png',
          'mime_type': 'image/png',
          'file_size': await attachmentFile.length(),
        },
      );
      final createOutboxId = await db.enqueueOutbox(
        type: 'create_memo',
        payload: {
          'uid': 'memo-1',
          'content': 'memo still waiting for create',
          'visibility': 'PRIVATE',
          'pinned': false,
          'has_attachments': true,
          'create_time': 1773424800,
          'display_time': 1773424800,
        },
      );
      final sqlite = await db.db;
      final retryAt = DateTime.now().toUtc().add(const Duration(hours: 1));
      await sqlite
          .rawUpdate('UPDATE outbox SET state = ?, retry_at = ? WHERE id = ?', [
            AppDatabase.outboxStateRetry,
            retryAt.millisecondsSinceEpoch,
            createOutboxId,
          ]);

      final controller = RemoteSyncController(
        db: db,
        api: api,
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await HttpOverrides.runWithHttpOverrides(
        () => controller.syncNow(),
        _PassthroughHttpOverrides(),
      );

      expect(result, isA<MemoSyncFailure>());
      final row = await db.getMemoByUid('memo-1');
      expect(row?['sync_state'], 1);
      expect(
        server.requests.where(
          (request) =>
              request.method == 'POST' && request.path == '/api/v1/resources',
        ),
        hasLength(1),
      );
      expect(
        server.requests.where(
          (request) =>
              request.method == 'POST' && request.path == '/api/v1/memos',
        ),
        isEmpty,
      );
    },
  );

  test(
    'RemoteSyncController quarantines missing update_memo and continues unrelated tasks',
    () async {
      final server = await _RemoteSyncAttachmentRegressionServer.start(
        missingMemoIds: const {'memo-missing'},
      );
      final dbName = uniqueDbName(
        'remote_sync_quarantines_missing_update_and_continues',
      );
      final db = AppDatabase(dbName: dbName);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'test-pat',
        version: MemoApiVersion.v023,
      );

      addTearDown(() async {
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-missing',
        content: 'bad memo content',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1773424800,
        updateTimeSec: 1773424800,
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[],
        location: null,
        relationCount: 0,
        syncState: 1,
        lastError: null,
      );
      await db.enqueueOutbox(
        type: 'update_memo',
        payload: {
          'uid': 'memo-missing',
          'content': 'bad memo content',
          'visibility': 'PRIVATE',
          'pinned': false,
        },
      );

      await db.upsertMemo(
        uid: 'memo-good',
        content: 'plain memo',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1773424800,
        updateTimeSec: 1773424800,
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[],
        location: null,
        relationCount: 0,
        syncState: 1,
        lastError: null,
      );
      await db.enqueueOutbox(
        type: 'create_memo',
        payload: {
          'uid': 'memo-good',
          'content': 'plain memo',
          'visibility': 'PRIVATE',
          'pinned': false,
          'has_attachments': false,
          'create_time': 1773424800,
          'display_time': 1773424800,
        },
      );

      final controller = RemoteSyncController(
        db: db,
        api: api,
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await HttpOverrides.runWithHttpOverrides(
        () => controller.syncNow(),
        _PassthroughHttpOverrides(),
      );

      expect(result, isA<MemoSyncSuccessWithAttention>());
      final attention = (result as MemoSyncSuccessWithAttention).attention;
      expect(attention?.failureCode, 'remote_missing_memo');
      expect(attention?.memoUid, 'memo-missing');
      expect(attention?.outboxId, isNotNull);
      expect(await db.countOutboxPending(), 0);
      expect(await db.countOutboxQuarantined(), 1);

      final missingRow = await db.getMemoByUid('memo-missing');
      final goodRow = await db.getMemoByUid('memo-good');
      expect(missingRow?['sync_state'], 2);
      expect(goodRow?['sync_state'], 0);

      expect(
        server.requests.where(
          (request) =>
              request.method == 'PATCH' &&
              request.path == '/api/v1/memos/memo-missing',
        ),
        hasLength(1),
      );
      expect(
        server.requests.where(
          (request) =>
              request.method == 'POST' && request.path == '/api/v1/memos',
        ),
        hasLength(1),
      );
      expect(
        server.requests
            .where(
              (request) =>
                  request.method == 'POST' && request.path == '/api/v1/memos',
            )
            .single
            .queryParameters['memoId'],
        'memo-good',
      );
    },
  );

  test(
    'RemoteSyncController still reports attention when quarantined tasks already exist',
    () async {
      final server = await _RemoteSyncAttachmentRegressionServer.start();
      final dbName = uniqueDbName('remote_sync_existing_attention_survives');
      final db = AppDatabase(dbName: dbName);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'test-pat',
        version: MemoApiVersion.v023,
      );

      addTearDown(() async {
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await db.enqueueOutbox(
        type: 'update_memo',
        payload: {
          'uid': 'memo-existing-attention',
          'content': 'stale content',
          'visibility': 'PRIVATE',
          'pinned': false,
        },
      );
      final sqlite = await db.db;
      await sqlite.rawUpdate(
        'UPDATE outbox SET state = ?, last_error = ?, failure_code = ?, failure_kind = ?, quarantined_at = ? WHERE type = ?',
        [
          AppDatabase.outboxStateQuarantined,
          'content too long (max 8192 characters)',
          'content_too_long',
          'fatal_immediate',
          DateTime.now().toUtc().millisecondsSinceEpoch,
          'update_memo',
        ],
      );

      final controller = RemoteSyncController(
        db: db,
        api: api,
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await HttpOverrides.runWithHttpOverrides(
        () => controller.syncNow(),
        _PassthroughHttpOverrides(),
      );

      expect(result, isA<MemoSyncSuccessWithAttention>());
      final attention = (result as MemoSyncSuccessWithAttention).attention;
      expect(attention?.failureCode, 'content_too_long');
      expect(attention?.outboxId, isNotNull);
      expect(await db.countOutboxAttention(), 1);
    },
  );

  test(
    'RemoteSyncController discards missing upload_attachment and continues later queue items',
    () async {
      final server = await _RemoteSyncAttachmentRegressionServer.start();
      final dbName = uniqueDbName('remote_sync_discards_missing_upload');
      final db = AppDatabase(dbName: dbName);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'test-pat',
        version: MemoApiVersion.v023,
      );
      final missingDir = await support.createTempDir(
        'remote_sync_missing_source',
      );
      final missingPath =
          '${missingDir.path}${Platform.pathSeparator}missing.png';

      addTearDown(() async {
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-bad',
        content: 'memo with missing upload',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1773424800,
        updateTimeSec: 1773424800,
        tags: const <String>[],
        attachments: const [
          {
            'name': 'attachments/att-missing',
            'filename': 'missing.png',
            'type': 'image/png',
            'size': 42,
            'externalLink': 'file:///missing.png',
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
          'uid': 'att-missing',
          'memo_uid': 'memo-bad',
          'file_path': missingPath,
          'filename': 'missing.png',
          'mime_type': 'image/png',
          'file_size': 42,
        },
      );

      await db.upsertMemo(
        uid: 'memo-plain',
        content: 'plain memo',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1773424800,
        updateTimeSec: 1773424800,
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[],
        location: null,
        relationCount: 0,
        syncState: 1,
        lastError: null,
      );
      await db.enqueueOutbox(
        type: 'create_memo',
        payload: {
          'uid': 'memo-plain',
          'content': 'plain memo',
          'visibility': 'PRIVATE',
          'pinned': false,
          'has_attachments': false,
          'create_time': 1773424800,
          'display_time': 1773424800,
        },
      );

      final controller = RemoteSyncController(
        db: db,
        api: api,
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await HttpOverrides.runWithHttpOverrides(
        () => controller.syncNow(),
        _PassthroughHttpOverrides(),
      );

      expect(result, isA<MemoSyncSuccess>());
      expect(await db.countOutboxPending(), 0);

      final badRow = await db.getMemoByUid('memo-bad');
      final plainRow = await db.getMemoByUid('memo-plain');
      expect(badRow?['sync_state'], 0);
      expect(plainRow?['sync_state'], 0);
      expect(jsonDecode(badRow?['attachments_json'] as String), isEmpty);

      expect(
        server.requests.where(
          (request) =>
              request.method == 'POST' && request.path == '/api/v1/resources',
        ),
        isEmpty,
      );
      expect(
        server.requests.where(
          (request) =>
              request.method == 'POST' && request.path == '/api/v1/memos',
        ),
        hasLength(1),
      );
      expect(
        server.requests
            .where(
              (request) =>
                  request.method == 'POST' && request.path == '/api/v1/memos',
            )
            .single
            .queryParameters['memoId'],
        'memo-plain',
      );
    },
  );

  test(
    'RemoteSyncController uploads resources before create_memo and embeds them for 0.23',
    () async {
      final server = await _RemoteSyncAttachmentRegressionServer.start();
      final dbName = uniqueDbName('remote_sync_create_with_resources_v023');
      final db = AppDatabase(dbName: dbName);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'test-pat',
        version: MemoApiVersion.v023,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          memosApiProvider.overrideWithValue(api),
        ],
      );
      final noteInputController = container.read(noteInputControllerProvider);
      final tempDir = await support.createTempDir('remote_sync_create_v023');
      final attachmentFile = File(
        '${tempDir.path}${Platform.pathSeparator}sample.png',
      );
      await attachmentFile.writeAsBytes(const <int>[
        137,
        80,
        78,
        71,
        1,
        2,
        3,
        4,
      ]);

      addTearDown(() async {
        container.dispose();
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await noteInputController.createMemo(
        uid: 'memo-1',
        content: 'memo with image',
        visibility: 'PRIVATE',
        now: DateTime.utc(2026, 3, 13, 18, 0),
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[],
        location: null,
        hasAttachments: true,
        relations: const <Map<String, dynamic>>[],
        pendingAttachments: [
          NoteInputPendingAttachment(
            uid: 'att-1',
            filePath: attachmentFile.path,
            filename: 'sample.png',
            mimeType: 'image/png',
            size: await attachmentFile.length(),
          ),
        ],
      );

      final controller = RemoteSyncController(
        db: db,
        api: api,
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await HttpOverrides.runWithHttpOverrides(
        () => controller.syncNow(),
        _PassthroughHttpOverrides(),
      );

      expect(result, isA<MemoSyncSuccess>());
      expect(await db.countOutboxPending(), 0);
      final row = await db.getMemoByUid('memo-1');
      expect(row?['sync_state'], 0);

      final uploadIndex = server.requests.indexWhere(
        (request) =>
            request.method == 'POST' && request.path == '/api/v1/resources',
      );
      final createIndex = server.requests.indexWhere(
        (request) =>
            request.method == 'POST' && request.path == '/api/v1/memos',
      );
      expect(uploadIndex, greaterThanOrEqualTo(0));
      expect(createIndex, greaterThan(uploadIndex));

      final uploadRequest = server.requests[uploadIndex];
      final createRequest = server.requests[createIndex];
      expect(uploadRequest.queryParameters['resourceId'], 'att-1');
      expect(uploadRequest.jsonBody?['memo'], isNull);
      expect(createRequest.queryParameters['memoId'], 'memo-1');
      expect(createRequest.jsonBody?['resources'], [
        {'name': 'resources/att-1'},
      ]);
    },
  );

  test(
    'RemoteSyncController rebinds uploaded resources after create_memo 409 on 0.23',
    () async {
      final server = await _RemoteSyncAttachmentRegressionServer.start(
        conflictOnCreate: true,
      );
      final dbName = uniqueDbName(
        'remote_sync_rebind_resources_after_409_v023',
      );
      final db = AppDatabase(dbName: dbName);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'test-pat',
        version: MemoApiVersion.v023,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          memosApiProvider.overrideWithValue(api),
        ],
      );
      final noteInputController = container.read(noteInputControllerProvider);
      final tempDir = await support.createTempDir(
        'remote_sync_create_409_v023',
      );
      final attachmentFile = File(
        '${tempDir.path}${Platform.pathSeparator}sample.png',
      );
      await attachmentFile.writeAsBytes(const <int>[
        137,
        80,
        78,
        71,
        1,
        2,
        3,
        4,
      ]);

      addTearDown(() async {
        container.dispose();
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await noteInputController.createMemo(
        uid: 'memo-1',
        content: 'memo with image',
        visibility: 'PRIVATE',
        now: DateTime.utc(2026, 3, 13, 18, 0),
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[],
        location: null,
        hasAttachments: true,
        relations: const <Map<String, dynamic>>[],
        pendingAttachments: [
          NoteInputPendingAttachment(
            uid: 'att-1',
            filePath: attachmentFile.path,
            filename: 'sample.png',
            mimeType: 'image/png',
            size: await attachmentFile.length(),
          ),
        ],
      );

      final controller = RemoteSyncController(
        db: db,
        api: api,
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await HttpOverrides.runWithHttpOverrides(
        () => controller.syncNow(),
        _PassthroughHttpOverrides(),
      );

      expect(result, isA<MemoSyncSuccess>());
      expect(await db.countOutboxPending(), 0);
      final row = await db.getMemoByUid('memo-1');
      expect(row?['sync_state'], 0);

      final uploadIndex = server.requests.indexWhere(
        (request) =>
            request.method == 'POST' && request.path == '/api/v1/resources',
      );
      final createIndex = server.requests.indexWhere(
        (request) =>
            request.method == 'POST' && request.path == '/api/v1/memos',
      );
      final rebindIndex = server.requests.indexWhere(
        (request) =>
            request.method == 'PATCH' &&
            request.path == '/api/v1/memos/memo-1/resources',
      );
      expect(uploadIndex, greaterThanOrEqualTo(0));
      expect(createIndex, greaterThan(uploadIndex));
      expect(rebindIndex, greaterThan(createIndex));
      expect(server.createdMemo?['resources'], [
        {'name': 'resources/att-1'},
      ]);
    },
  );

  test(
    'RemoteSyncController writes nothing to another memo that a create_memo 409 meets on 0.23',
    () async {
      final server = await _RemoteSyncAttachmentRegressionServer.start(
        conflictOnCreate: true,
        conflictingContent: 'another memo',
      );
      final dbName = uniqueDbName('remote_sync_other_memo_after_409_v023');
      final db = AppDatabase(dbName: dbName);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'test-pat',
        version: MemoApiVersion.v023,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          memosApiProvider.overrideWithValue(api),
        ],
      );
      final noteInputController = container.read(noteInputControllerProvider);
      final tempDir = await support.createTempDir(
        'remote_sync_create_409_other_v023',
      );
      final attachmentFile = File(
        '${tempDir.path}${Platform.pathSeparator}sample.png',
      );
      await attachmentFile.writeAsBytes(const <int>[
        137,
        80,
        78,
        71,
        1,
        2,
        3,
        4,
      ]);

      addTearDown(() async {
        container.dispose();
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await noteInputController.createMemo(
        uid: 'memo-1',
        content: 'memo with image',
        visibility: 'PRIVATE',
        now: DateTime.utc(2026, 3, 13, 18, 0),
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[],
        location: null,
        hasAttachments: true,
        relations: const <Map<String, dynamic>>[],
        pendingAttachments: [
          NoteInputPendingAttachment(
            uid: 'att-1',
            filePath: attachmentFile.path,
            filename: 'sample.png',
            mimeType: 'image/png',
            size: await attachmentFile.length(),
          ),
        ],
      );

      final controller = RemoteSyncController(
        db: db,
        api: api,
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await HttpOverrides.runWithHttpOverrides(
        () => controller.syncNow(),
        _PassthroughHttpOverrides(),
      );

      // The memo under that id is not the one this task creates: the task
      // is held, and neither the memo nor its files are written.
      expect(result, isA<MemoSyncSuccessWithAttention>());
      final create = (await db.listOutboxByMemoUid(
        'memo-1',
        types: const {'create_memo'},
      )).single;
      expect(create['state'], AppDatabase.outboxStateQuarantined);
      expect(create['failure_code'], AppDatabase.outboxFailureCreateConflict);
      final row = await db.getMemoByUid('memo-1');
      expect(row?['content'], 'memo with image');
      expect(row?['sync_state'], isNot(0));
      expect(
        server.requests.where(
          (request) => request.method == 'PATCH' || request.method == 'DELETE',
        ),
        isEmpty,
      );
      expect(server.createdMemo?['content'], 'another memo');
      expect(server.createdMemo?['resources'], isEmpty);
    },
  );

  test(
    'RemoteSyncController rewrites update_memo local inline image urls to source urls when no remote attachment url exists',
    () async {
      final server = await _RemoteSyncAttachmentRegressionServer.start();
      final dbName = uniqueDbName('remote_sync_update_rewrites_local_inline');
      final db = AppDatabase(dbName: dbName);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'test-pat',
        version: MemoApiVersion.v023,
      );
      final localUrl = shareInlineLocalUrlFromPath(
        '${Directory.systemTemp.path}${Platform.pathSeparator}shared-inline-source.png',
      );
      const sourceUrl = 'https://example.com/source-inline-image.png';
      final content = '<p>intro</p><img src="$localUrl">\n![]($localUrl)';

      addTearDown(() async {
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-1',
        content: content,
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1773424800,
        updateTimeSec: 1773424800,
        tags: const <String>[],
        attachments: [
          {
            'name': 'att-1',
            'filename': 'sample.png',
            'type': 'image/png',
            'size': 42,
            'externalLink': localUrl,
          },
        ],
        location: null,
        relationCount: 0,
        syncState: 1,
        lastError: null,
      );
      await db.upsertMemoInlineImageSource(
        memoUid: 'memo-1',
        localUrl: localUrl,
        sourceUrl: sourceUrl,
      );
      await db.enqueueOutbox(
        type: 'update_memo',
        payload: {
          'uid': 'memo-1',
          'content': content,
          'visibility': 'PRIVATE',
          'pinned': false,
        },
      );

      final controller = RemoteSyncController(
        db: db,
        api: api,
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await HttpOverrides.runWithHttpOverrides(
        () => controller.syncNow(),
        _PassthroughHttpOverrides(),
      );

      expect(result, isA<MemoSyncSuccess>());
      final patchRequest = server.requests.singleWhere(
        (request) =>
            request.method == 'PATCH' && request.path == '/api/v1/memos/memo-1',
      );
      final rewrittenContent =
          patchRequest.jsonBody?['content'] as String? ?? '';
      expect(rewrittenContent, contains(sourceUrl));
      expect(rewrittenContent, isNot(contains(localUrl)));
    },
  );

  test(
    'RemoteSyncController prefers remote attachment urls over source urls for create_memo',
    () async {
      final server = await _RemoteSyncAttachmentRegressionServer.start();
      final dbName = uniqueDbName('remote_sync_create_prefers_remote_inline');
      final db = AppDatabase(dbName: dbName);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'test-pat',
        version: MemoApiVersion.v023,
      );
      final localUrl = shareInlineLocalUrlFromPath(
        '${Directory.systemTemp.path}${Platform.pathSeparator}shared-inline-remote.png',
      );
      const sourceUrl = 'https://example.com/source-inline-image.png';
      final remoteUrl = '${server.baseUrl}/file/resources/att-1/sample.png';
      final content = '<p>intro</p><img src="$localUrl">';

      addTearDown(() async {
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-1',
        content: content,
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1773424800,
        updateTimeSec: 1773424800,
        tags: const <String>[],
        attachments: [
          {
            'name': 'resources/att-1',
            'filename': 'sample.png',
            'type': 'image/png',
            'size': 42,
            'externalLink': localUrl,
          },
        ],
        location: null,
        relationCount: 0,
        syncState: 1,
        lastError: null,
      );
      await db.upsertMemoInlineImageSource(
        memoUid: 'memo-1',
        localUrl: localUrl,
        sourceUrl: sourceUrl,
      );
      await db.enqueueOutbox(
        type: 'create_memo',
        payload: {
          'uid': 'memo-1',
          'content': content,
          'visibility': 'PRIVATE',
          'pinned': false,
          'has_attachments': true,
          'create_time': 1773424800,
          'display_time': 1773424800,
        },
      );

      final controller = RemoteSyncController(
        db: db,
        api: api,
        currentUserName: 'users/1',
        serverBaseUrl: server.baseUrl,
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await HttpOverrides.runWithHttpOverrides(
        () => controller.syncNow(),
        _PassthroughHttpOverrides(),
      );

      expect(result, isA<MemoSyncSuccess>());
      final createRequest = server.requests.singleWhere(
        (request) =>
            request.method == 'POST' && request.path == '/api/v1/memos',
      );
      final rewrittenContent =
          createRequest.jsonBody?['content'] as String? ?? '';
      expect(rewrittenContent, contains(remoteUrl));
      expect(rewrittenContent, isNot(contains(sourceUrl)));
      expect(rewrittenContent, isNot(contains(localUrl)));
    },
  );

  for (final mode in [
    'plain',
    'old mixed',
    'still current',
    'preexisting',
    'same body at newer FIFO ID',
  ]) {
    test('held body retry preserves acknowledged body: $mode', () async {
      final mixed = mode == 'old mixed';
      final historical = mode == 'preexisting';
      final sameBody = mode == 'same body at newer FIFO ID';
      final superseded = mode != 'still current';
      final server = await _RemoteSyncAttachmentRegressionServer.start();
      final dbName = uniqueDbName('v031_body_order');
      var db = AppDatabase(dbName: dbName);
      ProviderContainer makeContainer() => ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      var container = makeContainer();
      RemoteSyncController makeController() => RemoteSyncController(
        db: db,
        api: MemoApiFacade.authenticated(
          baseUrl: server.baseUrl,
          personalAccessToken: 'synthetic-loopback-only',
          version: MemoApiVersion.v031,
        ),
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      var controller = makeController();
      addTearDown(() async {
        controller.dispose();
        container.dispose();
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });
      Future<MemoSyncResult> sync() => HttpOverrides.runWithHttpOverrides(
        controller.syncNow,
        _PassthroughHttpOverrides(),
      );
      const uid = 'body-order-fixture';
      const oldBody = 'draft one';
      const newBody = 'draft two';
      const laterBody = 'draft three';
      const controlUid = 'body-order-pull-control';
      server.seedPrivateMemo(uid);
      server.seedPullControl(controlUid, 'before pull');
      expect(await sync(), isA<MemoSyncSuccess>());
      expect((await db.getMemoByUid(controlUid))?['content'], 'before pull');
      Future<void> save(String content) async {
        final memo = LocalMemo.fromDb((await db.getMemoByUid(uid))!);
        await container
            .read(memoMutationServiceProvider)
            .updateMemoContent(memo, content);
      }

      await save(oldBody);
      if (mixed) {
        final plain = (await db.listOutboxByMemoUid(uid)).single;
        await _seedMixedBodyPayload(db, plain['id'] as int, uid, oldBody);
      }
      final old = (await db.listOutboxByMemoUid(uid)).single;
      final oldId = old['id'] as int;
      final originalFailure = mixed
          ? 'ambiguous_queued_pin_intent'
          : 'remote_memo_visibility_conflict';
      await db.markOutboxQuarantined(
        oldId,
        error: 'fixture isolation',
        failureCode: originalFailure,
        failureKind: 'remote_conflict',
      );
      List<String> bodyWrites() => server.requests
          .where((r) => r.method == 'PATCH')
          .map((r) => r.jsonBody?['content'])
          .whereType<String>()
          .toList();
      bool hasPull() => server.requests.any(
        (r) => r.method == 'GET' && r.path == '/api/v1/memos',
      );

      final acknowledgedBody = sameBody ? oldBody : newBody;
      if (superseded) {
        await save(newBody);
        if (sameBody) await save(oldBody);
        final queued = await db.listOutboxByMemoUid(uid);
        expect(queued, hasLength(sameBody ? 3 : 2));
        final newId = queued.last['id'] as int;
        expect(newId, greaterThan(oldId));
        if (historical) {
          // Persist the result of a predecessor ACK that deleted its row
          // without recording what that ACK superseded.
          server.editFromServer(newBody);
          await db.completeOutboxTask(newId, memoUpdateUid: uid);
        } else {
          server.requests.clear();
          expect(await sync(), isA<MemoSyncSuccessWithAttention>());
          expect(bodyWrites(), [newBody, if (sameBody) oldBody]);
          final ack = server.requests.lastIndexWhere(
            (r) => r.method == 'PATCH',
          );
          final pull = server.requests.indexWhere(
            (r) => r.method == 'GET' && r.path == '/api/v1/memos',
          );
          expect(pull, greaterThan(ack));
        }
        expect(server.createdMemo?['content'], acknowledgedBody);
        expect((await db.getMemoByUid(uid))?['content'], acknowledgedBody);
        expect((await db.listOutboxByMemoUid(uid)).single['id'], oldId);
      }

      // Retry after closing SQLite and recreating all sync collaborators.
      controller.dispose();
      container.dispose();
      await db.close();
      db = AppDatabase(dbName: dbName);
      container = makeContainer();
      controller = makeController();
      // Use the original row metadata, as if it was read before the ACK.
      await container
          .read(syncQueueControllerProvider)
          .retryItem(
            SyncQueueItem(
              id: oldId,
              type: 'update_memo',
              memoUid: uid,
              state: SyncQueueOutboxState.quarantined,
              attempts: 1,
              createdAt: DateTime.utc(2026),
              preview: null,
              filename: null,
              lastError: null,
              attachmentUid: null,
              retryAt: null,
              failureCode: originalFailure,
            ),
          );
      server.seedPullControl(controlUid, 'after pull', next: true);
      server.requests.clear();
      final retryResult = await sync();
      expect(bodyWrites(), superseded ? isEmpty : [oldBody]);
      expect(hasPull(), isTrue);
      expect((await db.getMemoByUid(controlUid))?['content'], 'after pull');
      final expectedBody = superseded ? acknowledgedBody : oldBody;
      expect(server.createdMemo?['content'], expectedBody);
      expect((await db.getMemoByUid(uid))?['content'], expectedBody);
      expect((await db.getMemoByUid(uid))?['sync_state'], historical ? 2 : 0);
      if (!superseded) {
        expect(retryResult, isA<MemoSyncSuccess>());
        expect(await db.listOutboxByMemoUid(uid), isEmpty);
        return;
      }
      expect(retryResult, isA<MemoSyncSuccessWithAttention>());
      final held = (await db.listOutboxByMemoUid(uid)).single;
      expect(held['id'], oldId);
      expect(held['payload'], old['payload']);
      expect(held['state'], AppDatabase.outboxStateQuarantined);
      expect(held['attempts'], (old['attempts'] as int) + 1);
      expect(
        held['failure_code'],
        historical
            ? 'unverified_queued_memo_body_retry'
            : 'superseded_memo_body',
      );
      if (!historical) expect(await db.retryOutboxErrors(memoUid: uid), 0);

      await save(laterBody);
      expect(await sync(), isA<MemoSyncSuccessWithAttention>());
      expect(bodyWrites(), [laterBody]);
      expect(server.createdMemo?['content'], laterBody);
      expect((await db.getMemoByUid(uid))?['content'], laterBody);
      expect((await db.getMemoByUid(uid))?['sync_state'], 0);
      expect(
        (await db.listOutboxByMemoUid(uid)).single['payload'],
        old['payload'],
      );
    });
  }

  for (final mode in ['body', 'explicit pin', 'old mixed', 'legacy body']) {
    test('queued editor field intent: $mode', () async {
      final legacy = mode == 'legacy body';
      final server = await _RemoteSyncAttachmentRegressionServer.start();
      final dbName = uniqueDbName('v031_editor_field_intent');
      final db = AppDatabase(dbName: dbName);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      final controller = RemoteSyncController(
        db: db,
        api: MemoApiFacade.authenticated(
          baseUrl: server.baseUrl,
          personalAccessToken: 'test-pat',
          version: legacy ? MemoApiVersion.v030 : MemoApiVersion.v031,
        ),
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(() async {
        controller.dispose();
        container.dispose();
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });
      Future<MemoSyncResult> sync() => HttpOverrides.runWithHttpOverrides(
        controller.syncNow,
        _PassthroughHttpOverrides(),
      );
      const uid = 'editor-fixture';
      server.seedPrivateMemo(uid);
      expect(await sync(), isA<MemoSyncSuccess>());
      final memo = LocalMemo.fromDb((await db.getMemoByUid(uid))!);
      final explicitPin = mode == 'explicit pin';
      final oldMixed = mode == 'old mixed';
      const draft = 'ordinary editor draft';
      if (oldMixed) {
        // Historical editor saves had a local draft as well as a mixed row.
        await container
            .read(memoMutationServiceProvider)
            .updateMemoContent(memo, draft);
        final plain = (await db.listOutboxByMemoUid(uid)).single;
        await _seedMixedBodyPayload(db, plain['id'] as int, uid, draft);
      } else {
        await container
            .read(memoEditorControllerProvider)
            .saveMemo(
              existing: memo,
              uid: uid,
              content: explicitPin ? memo.content : draft,
              visibility: memo.visibility,
              pinned: explicitPin,
              state: memo.state,
              createTime: memo.createTime,
              now: memo.updateTime,
              tags: [],
              attachments: [],
              location: null,
              locationChanged: false,
              relationCount: 0,
              hasPrimaryChanges: true,
              attachmentsToDelete: [],
              includeRelations: false,
              relations: [],
              shouldSyncAttachments: false,
              hasPendingAttachments: false,
              pendingAttachments: [],
            );
      }
      final original = (await db.listOutboxByMemoUid(uid)).single;
      final id = original['id'] as int;
      if (!explicitPin && !legacy) {
        await db.markOutboxQuarantined(
          id,
          error: 'pending draft fixture',
          failureCode: 'fixture',
          failureKind: 'remote_conflict',
        );
        await db.enqueueOutbox(
          type: 'update_memo',
          payload: {'uid': uid, 'pinned': true},
        );
        expect(await sync(), isA<MemoSyncSuccessWithAttention>());
        expect(server.createdMemo?['pinned'], isTrue);
        await db.retryOutboxItem(id);
      }
      if (oldMixed) {
        expect(await sync(), isA<MemoSyncSuccessWithAttention>());
        final held = (await db.listOutboxByMemoUid(uid)).single;
        expect(held['id'], id);
        expect(held['payload'], original['payload']);
        expect(held['state'], AppDatabase.outboxStateQuarantined);
        expect(server.requests.where((r) => r.method == 'PATCH'), hasLength(1));
        expect(server.createdMemo?['pinned'], isTrue);
        await db.enqueueOutbox(
          type: 'update_memo',
          payload: {'uid': uid, 'pinned': false},
        );
        expect(await sync(), isA<MemoSyncSuccessWithAttention>());
        expect(server.createdMemo?['pinned'], isFalse);
        await db.retryOutboxItem(id);
        expect(await sync(), isA<MemoSyncSuccess>());
        final patch = server.requests.lastWhere((r) => r.method == 'PATCH');
        expect(patch.queryParameters['updateMask'], 'content');
        expect(server.createdMemo?['content'], draft);
        expect(await db.listOutboxByMemoUid(uid), isEmpty);
        return;
      }
      expect(await sync(), isA<MemoSyncSuccess>());
      final patch = server.requests.lastWhere((r) => r.method == 'PATCH');
      final fields = patch.queryParameters['updateMask']!.split(',');
      if (legacy) {
        // v0.30 also sends only the edited field (phase 2a field intents).
        expect(fields, ['content', 'update_time']);
        expect(patch.jsonBody, isNot(contains('pinned')));
        expect(patch.jsonBody, isNot(contains('visibility')));
        expect(server.createdMemo?['content'], draft);
        return;
      }
      expect(fields, contains(explicitPin ? 'pinned' : 'content'));
      expect(fields, isNot(contains(explicitPin ? 'content' : 'pinned')));
      expect(
        patch.jsonBody,
        isNot(contains(explicitPin ? 'content' : 'pinned')),
      );
      expect(
        server.createdMemo?['content'],
        explicitPin ? memo.content : draft,
      );
      expect(server.createdMemo?['pinned'], isTrue);
      expect(await db.listOutboxByMemoUid(uid), isEmpty);
    });
  }

  for (final create in [false, true]) {
    test(
      'v0.31 holds ${create ? 'create' : 'body'} before its inline upload and on individual retry',
      () async {
        final server = await _RemoteSyncAttachmentRegressionServer.start();
        final dbName = uniqueDbName('v031_inline_dependency');
        final db = AppDatabase(dbName: dbName);
        final container = ProviderContainer(
          overrides: [databaseProvider.overrideWithValue(db)],
        );
        final controller = RemoteSyncController(
          db: db,
          api: MemoApiFacade.authenticated(
            baseUrl: server.baseUrl,
            personalAccessToken: 'test-pat',
            version: MemoApiVersion.v031,
          ),
          currentUserName: 'users/1',
          serverBaseUrl: server.baseUrl,
          syncStatusTracker: SyncStatusTracker(),
          syncQueueProgressTracker: SyncQueueProgressTracker(),
          imageBedRepository: _FakeImageBedSettingsRepository(),
          attachmentPreprocessor: _PassThroughAttachmentPreprocessor(
            rejectUpload: true,
          ),
        );
        addTearDown(() async {
          controller.dispose();
          container.dispose();
          await db.close();
          await server.close();
          await deleteTestDatabase(dbName);
        });
        const uid = 'inline-fixture';
        const intro = 'synthetic draft';
        const sourceUrl = 'https://example.invalid/sample.png';
        final temp = await support.createTempDir('inline_dependency');
        final staged = File('${temp.path}${Platform.pathSeparator}sample.png');
        await staged.writeAsBytes([1, 2, 3]);
        final localUrl = shareInlineLocalUrlFromPath(staged.path);
        final body = '$intro\n<img src="$localUrl">';
        await db.upsertMemo(
          uid: uid,
          content: intro,
          visibility: 'PRIVATE',
          pinned: false,
          state: 'NORMAL',
          createTimeSec: 1773424800,
          updateTimeSec: 1773424800,
          tags: [],
          attachments: [],
          location: null,
          syncState: 1,
        );
        if (create) {
          // The actual create handler reads the newer local body, not just this payload.
          await db.enqueueOutbox(
            type: 'create_memo',
            payload: {
              'uid': uid,
              'content': intro,
              'visibility': 'PRIVATE',
              'has_attachments': false,
            },
          );
        } else {
          server.seedPrivateMemo(uid);
        }
        await container
            .read(memoMutationServiceProvider)
            .appendThirdPartyShareAttachment(
              memo: LocalMemo.fromDb((await db.getMemoByUid(uid))!),
              updatedContent: body,
              updatedAttachments: [
                {
                  'name': 'attachments/inline',
                  'filename': 'sample.png',
                  'type': 'image/png',
                  'size': 3,
                  'externalLink': localUrl,
                },
              ],
              localUrl: localUrl,
              normalizedSourceUrl: sourceUrl,
              stagedUploadPayload: {
                'uid': 'inline',
                'memo_uid': uid,
                'file_path': staged.path,
                'filename': 'sample.png',
                'share_inline_image': true,
                'share_inline_local_url': localUrl,
              },
            );
        if (!create) {
          await db.enqueueOutbox(
            type: 'update_memo',
            payload: {'uid': uid, 'pinned': true},
          );
        }
        final original = await db.listOutboxByMemoUid(uid);
        final originalWork = create ? original : original.take(2).toList();
        Future<void> expectHeld() async {
          expect(
            await HttpOverrides.runWithHttpOverrides(
              controller.syncNow,
              _PassthroughHttpOverrides(),
            ),
            isA<MemoSyncSuccessWithAttention>(),
          );
          final writes = server.requests.where(
            (request) => request.method != 'GET',
          );
          expect(
            writes.map((request) => request.queryParameters['updateMask']),
            create ? isEmpty : ['pinned'],
          );
          final retained = await db.listOutboxByMemoUid(uid);
          expect(
            retained.map((row) => row['id']),
            originalWork.map((row) => row['id']),
          );
          expect(
            retained.map((row) => row['payload']),
            originalWork.map((row) => row['payload']),
          );
          expect(
            retained.every(
              (row) => row['state'] == AppDatabase.outboxStateQuarantined,
            ),
            isTrue,
          );
          expect(await db.listMemoInlineImageSources(uid), {
            localUrl: sourceUrl,
          });
          expect((await db.getMemoByUid(uid))?['content'], body);
          expect(await staged.exists(), isTrue);
        }

        await expectHeld();
        final first = originalWork.first;
        await container
            .read(syncQueueControllerProvider)
            .retryItem(
              SyncQueueItem(
                id: first['id'] as int,
                type: first['type'] as String,
                state: SyncQueueOutboxState.quarantined,
                attempts: 1,
                createdAt: DateTime.utc(2026),
                preview: null,
                filename: null,
                lastError: null,
                memoUid: uid,
                attachmentUid: null,
                retryAt: null,
                failureCode:
                    (await db.listOutboxByMemoUid(uid)).first['failure_code']
                        as String?,
              ),
            );
        await expectHeld();
      },
    );
  }

  for (final version in [MemoApiVersion.v031, MemoApiVersion.v024]) {
    test(
      '${version.versionString} inline upload respects automatic body write policy',
      () async {
        final server = await _RemoteSyncAttachmentRegressionServer.start();
        final dbName = uniqueDbName(
          'remote_sync_inline_upload_rewrites_sync_current',
        );
        final db = AppDatabase(dbName: dbName);
        final api = MemoApiFacade.authenticated(
          baseUrl: server.baseUrl,
          personalAccessToken: 'test-pat',
          version: version,
        );
        final tempDir = await support.createTempDir(
          'remote_sync_inline_upload_rewrites_sync_current',
        );
        final stagedFile = File(
          '${tempDir.path}${Platform.pathSeparator}uploaded-sample.png',
        );
        await stagedFile.writeAsBytes(const <int>[137, 80, 78, 71, 1, 2, 3, 4]);
        final contentLocalUrl = shareInlineLocalUrlFromPath(
          '${tempDir.path}${Platform.pathSeparator}content-only.png',
        );
        final payloadLocalUrl = shareInlineLocalUrlFromPath(stagedFile.path);
        const sourceUrl = 'https://example.com/source-inline-image.png';
        final content = '<p>intro</p><img src="$contentLocalUrl">';

        addTearDown(() async {
          await db.close();
          await server.close();
          await deleteTestDatabase(dbName);
        });

        await db.upsertMemo(
          uid: 'memo-1',
          content: content,
          visibility: 'PRIVATE',
          pinned: false,
          state: 'NORMAL',
          createTimeSec: 1773424800,
          updateTimeSec: 1773424800,
          tags: const <String>[],
          attachments: [
            {
              'name': 'attachments/att-1',
              'filename': 'sample.png',
              'type': 'image/png',
              'size': 42,
              'externalLink': contentLocalUrl,
            },
          ],
          location: null,
          relationCount: 0,
          syncState: 1,
          lastError: null,
        );
        await db.upsertMemoInlineImageSource(
          memoUid: 'memo-1',
          localUrl: contentLocalUrl,
          sourceUrl: sourceUrl,
        );
        final uploadId = await db.enqueueOutbox(
          type: 'upload_attachment',
          payload: {
            'uid': 'att-1',
            'memo_uid': 'memo-1',
            'file_path': stagedFile.path,
            'filename': 'sample.png',
            'mime_type': 'image/png',
            'file_size': await stagedFile.length(),
            'share_inline_image': true,
            'share_inline_local_url': payloadLocalUrl,
          },
        );

        final isV031 = version == MemoApiVersion.v031;
        int? dependentId;
        int? pinId;
        if (isV031) {
          server.seedPrivateMemo('memo-1');
          pinId = await db.enqueueOutbox(
            type: 'update_memo',
            payload: {'uid': 'memo-1', 'pinned': true},
          );
          dependentId = await db.enqueueOutbox(
            type: 'update_memo',
            payload: {
              'uid': 'memo-1',
              'sync_attachments': true,
              'has_pending_attachments': true,
            },
          );
        }
        final originalQueue = await db.listOutboxByMemoUid('memo-1');

        final controller = RemoteSyncController(
          db: db,
          api: api,
          currentUserName: 'users/1',
          serverBaseUrl: server.baseUrl,
          syncStatusTracker: SyncStatusTracker(),
          syncQueueProgressTracker: SyncQueueProgressTracker(),
          imageBedRepository: _FakeImageBedSettingsRepository(),
          attachmentPreprocessor: _PassThroughAttachmentPreprocessor(
            rejectUpload: version == MemoApiVersion.v031,
          ),
        );
        addTearDown(controller.dispose);

        final result = await HttpOverrides.runWithHttpOverrides(
          () => controller.syncNow(),
          _PassthroughHttpOverrides(),
        );

        if (isV031) {
          expect(result, isA<MemoSyncSuccessWithAttention>());
          expect(await stagedFile.exists(), isTrue);
          expect(await db.listMemoInlineImageSources('memo-1'), {
            contentLocalUrl: sourceUrl,
          });
          final row = await db.getMemoByUid('memo-1');
          expect(row?['content'], content);
          expect(row?['sync_state'], 2);
          final retained = await db.listOutboxByMemoUid('memo-1');
          expect(retained.map((row) => row['id']), [uploadId, dependentId]);
          expect(retained.map((row) => row['state']), [
            AppDatabase.outboxStateQuarantined,
            AppDatabase.outboxStateQuarantined,
          ]);
          expect(retained.map((row) => row['payload']), [
            originalQueue.first['payload'],
            originalQueue.last['payload'],
          ]);
          expect(
            retained.first['failure_code'],
            'inline_attachment_body_sync_paused',
          );
          expect(
            retained.last['failure_code'],
            'inline_attachment_dependency_pending',
          );
          expect(retained.any((row) => row['id'] == pinId), isFalse);
          final writes = server.requests.where((r) => r.method != 'GET');
          final patch = writes.single;
          expect(patch.method, 'PATCH');
          expect(patch.queryParameters['updateMask'], 'pinned');
          expect(patch.jsonBody, {'name': 'memos/memo-1', 'pinned': true});
          expect(server.createdMemo?['pinned'], isTrue);
          return;
        }
        expect(result, isA<MemoSyncSuccess>());
        final patchRequest = server.requests.lastWhere(
          (request) =>
              request.method == 'PATCH' &&
              request.path == '/api/v1/memos/memo-1',
        );
        final rewrittenContent =
            patchRequest.jsonBody?['content'] as String? ?? '';
        expect(rewrittenContent, contains(sourceUrl));
        expect(rewrittenContent, isNot(contains(contentLocalUrl)));
        expect(rewrittenContent, isNot(contains(payloadLocalUrl)));
        final row = await db.getMemoByUid('memo-1');
        final updateTimeSec = row?['update_time'] as int?;
        expect(updateTimeSec, isNotNull);
        expect(
          patchRequest.queryParameters['updateMask'],
          'content,update_time',
        );
        expect(
          DateTime.parse(
            patchRequest.jsonBody?['updateTime'] as String,
          ).toUtc(),
          DateTime.fromMillisecondsSinceEpoch(
            updateTimeSec! * 1000,
            isUtc: true,
          ),
        );
      },
    );
  }

  test(
    'RemoteSyncController still runs delete_attachment with memo tombstone',
    () async {
      final server = await _RemoteSyncAttachmentRegressionServer.start();
      final dbName = uniqueDbName(
        'remote_sync_delete_attachment_with_tombstone',
      );
      final db = AppDatabase(dbName: dbName);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'test-pat',
        version: MemoApiVersion.v023,
      );

      addTearDown(() async {
        await db.close();
        await server.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemoDeleteTombstone(
        memoUid: 'memo-1',
        state: AppDatabase.memoDeleteTombstoneStatePendingRemoteDelete,
      );
      await db.enqueueOutbox(
        type: 'delete_attachment',
        payload: {'attachment_name': 'resources/att-1', 'memo_uid': 'memo-1'},
      );
      await db.enqueueOutbox(
        type: 'delete_memo',
        payload: {'uid': 'memo-1', 'force': false},
      );

      final controller = RemoteSyncController(
        db: db,
        api: api,
        currentUserName: 'users/1',
        syncStatusTracker: SyncStatusTracker(),
        syncQueueProgressTracker: SyncQueueProgressTracker(),
        imageBedRepository: _FakeImageBedSettingsRepository(),
        attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
      );
      addTearDown(controller.dispose);

      final result = await HttpOverrides.runWithHttpOverrides(
        () => controller.syncNow(),
        _PassthroughHttpOverrides(),
      );

      expect(result, isA<MemoSyncSuccess>());
      final deleteAttachmentIndex = server.requests.indexWhere(
        (request) =>
            request.method == 'DELETE' &&
            request.path == '/api/v1/resources/att-1',
      );
      final deleteMemoIndex = server.requests.indexWhere(
        (request) =>
            request.method == 'DELETE' &&
            request.path == '/api/v1/memos/memo-1',
      );
      expect(deleteAttachmentIndex, greaterThanOrEqualTo(0));
      expect(deleteMemoIndex, greaterThan(deleteAttachmentIndex));
    },
  );
}

Future<void> _runTagCompatibilitySync({
  required _RemoteSyncTagCompatibilityServer server,
  required AppDatabase db,
  MemoApiVersion version = MemoApiVersion.v027,
}) async {
  final api = MemoApiFacade.authenticated(
    baseUrl: server.baseUrl,
    personalAccessToken: 'test-pat',
    version: version,
  );
  final controller = RemoteSyncController(
    db: db,
    api: api,
    currentUserName: 'users/demo',
    syncStatusTracker: SyncStatusTracker(),
    syncQueueProgressTracker: SyncQueueProgressTracker(),
    imageBedRepository: _FakeImageBedSettingsRepository(),
    attachmentPreprocessor: _PassThroughAttachmentPreprocessor(),
  );
  addTearDown(controller.dispose);

  await HttpOverrides.runWithHttpOverrides(
    () => controller.syncNow(),
    _PassthroughHttpOverrides(),
  );
}

Future<void> _expectLocalTag(
  AppDatabase db, {
  required String memoUid,
  required String tag,
}) async {
  int readInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim()) ?? 0;
    return 0;
  }

  final memo = await db.getMemoByUid(memoUid);
  expect(memo, isNotNull);
  final tagsText = (memo?['tags'] as String?) ?? '';
  expect(tagsText.split(' '), contains(tag));

  final sqlite = await db.db;
  final tagRows = await sqlite.query(
    'tags',
    where: 'path = ?',
    whereArgs: <Object?>[tag],
  );
  expect(tagRows, hasLength(1));
  final tagId = readInt(tagRows.single['id']);
  expect(tagId, greaterThan(0));

  final linkRows = await sqlite.query(
    'memo_tags',
    where: 'memo_uid = ? AND tag_id = ?',
    whereArgs: <Object?>[memoUid, tagId],
  );
  expect(linkRows, hasLength(1));

  final statsRows = await sqlite.query(
    'tag_stats_cache',
    where: 'tag = ?',
    whereArgs: <Object?>[tag],
  );
  expect(statsRows, hasLength(1));
  expect(readInt(statsRows.single['memo_count']), 1);
}

Future<void> _expectNoLocalTag(
  AppDatabase db, {
  required String memoUid,
  required String tag,
}) async {
  final memo = await db.getMemoByUid(memoUid);
  expect(memo, isNotNull);
  final tagsText = (memo?['tags'] as String?) ?? '';
  expect(tagsText.split(' '), isNot(contains(tag)));

  final sqlite = await db.db;
  final tagRows = await sqlite.query(
    'tags',
    where: 'path = ?',
    whereArgs: <Object?>[tag],
  );
  expect(tagRows, isEmpty);
}

class _RemoteSyncTagCompatibilityServer {
  _RemoteSyncTagCompatibilityServer._(
    this._server, {
    required this.memos,
    required this.pageOneAtATime,
  });

  final HttpServer _server;
  final List<Map<String, Object?>> memos;
  final bool pageOneAtATime;
  final listRequests = <(String, String)>[];

  Uri get baseUrl =>
      Uri.parse('http://${_server.address.host}:${_server.port}/');

  static Future<_RemoteSyncTagCompatibilityServer> start({
    required List<Map<String, Object?>> memos,
    bool pageOneAtATime = false,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final harness = _RemoteSyncTagCompatibilityServer._(
      server,
      memos: memos,
      pageOneAtATime: pageOneAtATime,
    );
    server.listen(harness._handle);
    return harness;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    if (request.method == 'GET' && request.uri.path == '/api/v1/auth/me') {
      await _writeJson(request.response, <String, Object?>{
        'user': <String, Object?>{
          'name': 'users/demo',
          'username': 'demo',
          'displayName': 'Demo User',
          'avatarUrl': '',
          'description': '',
        },
      });
      return;
    }

    if (request.method == 'GET' && request.uri.path == '/api/v1/memos') {
      final state = (request.uri.queryParameters['state'] ?? 'NORMAL')
          .trim()
          .toUpperCase();
      final pageToken = request.uri.queryParameters['pageToken'] ?? '';
      listRequests.add((state, pageToken));
      final firstPage =
          pageOneAtATime && pageToken.isEmpty && state == 'NORMAL';
      await _writeJson(request.response, <String, Object?>{
        'memos': state == 'ARCHIVED'
            ? const <Object>[]
            : !pageOneAtATime
            ? memos
            : firstPage
            ? memos.take(1).toList()
            : memos.skip(1).toList(),
        'nextPageToken': firstPage ? 'fixture-page-2' : '',
      });
      return;
    }

    await _writeJson(request.response, <String, Object?>{
      'error': 'Unhandled test route',
      'method': request.method,
      'path': request.uri.path,
    }, statusCode: HttpStatus.notFound);
  }
}

class _PassthroughHttpOverrides extends HttpOverrides {}

class _PassThroughAttachmentPreprocessor implements AttachmentPreprocessor {
  _PassThroughAttachmentPreprocessor({this.rejectUpload = false});

  final bool rejectUpload;

  @override
  Future<AttachmentPreprocessResult> preprocess(
    AttachmentPreprocessRequest request,
  ) async {
    if (rejectUpload) fail('Inline upload must stop before reading a file.');
    final file = File(request.filePath);
    return AttachmentPreprocessResult(
      filePath: request.filePath,
      filename: request.filename,
      mimeType: request.mimeType,
      size: await file.length(),
    );
  }
}

class _FakeImageBedSettingsRepository extends ImageBedSettingsRepository {
  _FakeImageBedSettingsRepository()
    : super(const FlutterSecureStorage(), accountKey: 'test-account');

  @override
  Future<ImageBedSettings> read() async => ImageBedSettings.defaults;
}

class _CapturedRegressionRequest {
  const _CapturedRegressionRequest({
    required this.method,
    required this.path,
    required this.queryParameters,
    required this.jsonBody,
  });

  final String method;
  final String path;
  final Map<String, String> queryParameters;
  final Map<String, dynamic>? jsonBody;
}

Future<void> _seedMixedBodyPayload(
  AppDatabase db,
  int id,
  String uid,
  String content,
) async {
  final sqlite = await db.db;
  await sqlite.update(
    'outbox',
    {
      'payload': jsonEncode({
        'uid': uid,
        'content': content,
        'visibility': 'PRIVATE',
        'visibility_changed': false,
        'pinned': false,
      }),
    },
    where: 'id = ?',
    whereArgs: [id],
  );
}

class _RemoteSyncAttachmentRegressionServer {
  _RemoteSyncAttachmentRegressionServer._(
    this._server, {
    required this.conflictOnCreate,
    required this.missingMemoIds,
    this.conflictingContent,
  });

  final HttpServer _server;
  final bool conflictOnCreate;

  /// The text of the memo a refused create meets, when it is not the text
  /// the create sends.
  final String? conflictingContent;
  final Set<String> missingMemoIds;
  final List<_CapturedRegressionRequest> requests =
      <_CapturedRegressionRequest>[];
  Map<String, dynamic>? _createdMemo;
  Map<String, dynamic>? _pullControl;

  void seedPullControl(String uid, String content, {bool next = false}) {
    _pullControl = _buildMemo(memoId: uid, content: content);
    if (next) _pullControl!['updateTime'] = '2026-03-14T18:00:00Z';
  }

  Uri get baseUrl => Uri.parse('http://127.0.0.1:${_server.port}');
  Map<String, dynamic>? get createdMemo =>
      _createdMemo == null ? null : Map<String, dynamic>.from(_createdMemo!);

  void seedPrivateMemo(String uid) {
    _createdMemo = _buildMemo(memoId: uid, content: 'saved private fixture');
  }

  void setVisibility(String? visibility) {
    if (visibility == null) {
      _createdMemo!.remove('visibility');
    } else {
      _createdMemo!['visibility'] = visibility;
    }
  }

  void editFromServer(String content) {
    _createdMemo!['content'] = content;
    _createdMemo!['updateTime'] = DateTime.parse(
      _createdMemo!['updateTime'] as String,
    ).add(const Duration(hours: 1)).toIso8601String();
  }

  static Future<_RemoteSyncAttachmentRegressionServer> start({
    bool conflictOnCreate = false,
    Set<String> missingMemoIds = const <String>{},
    String? conflictingContent,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final harness = _RemoteSyncAttachmentRegressionServer._(
      server,
      conflictOnCreate: conflictOnCreate,
      missingMemoIds: missingMemoIds,
      conflictingContent: conflictingContent,
    );
    server.listen(harness._handleRequest);
    return harness;
  }

  Future<void> close() async {
    await _server.close(force: true);
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final bodyText = await utf8.decoder.bind(request).join();
    Map<String, dynamic>? jsonBody;
    if (bodyText.trim().isNotEmpty) {
      final decoded = jsonDecode(bodyText);
      if (decoded is Map) {
        jsonBody = decoded.cast<String, dynamic>();
      }
    }

    requests.add(
      _CapturedRegressionRequest(
        method: request.method,
        path: request.uri.path,
        queryParameters: request.uri.queryParameters,
        jsonBody: jsonBody,
      ),
    );

    if (request.method == 'POST' && request.uri.path == '/api/v1/resources') {
      final resourceId =
          request.uri.queryParameters['resourceId'] ?? 'generated';
      final filename = (jsonBody?['filename'] as String?) ?? 'sample.png';
      final type = (jsonBody?['type'] as String?) ?? 'application/octet-stream';
      await _writeJson(request.response, <String, Object?>{
        'name': 'resources/$resourceId',
        'filename': filename,
        'type': type,
        'size': 8,
        'externalLink':
            'http://127.0.0.1:${_server.port}/file/resources/$resourceId/$filename',
      });
      return;
    }

    if (request.method == 'POST' && request.uri.path == '/api/v1/memos') {
      final memoId = request.uri.queryParameters['memoId'] ?? 'generated-memo';
      if (conflictOnCreate) {
        // The memo is there from an earlier create whose answer was lost,
        // unless a test names another text for it.
        _createdMemo ??= _buildMemo(
          memoId: memoId,
          content:
              conflictingContent ?? (jsonBody?['content'] as String?) ?? '',
          resources: const <Object>[],
        );
        await _writeJson(request.response, <String, Object?>{
          'message': 'memo already exists',
        }, statusCode: HttpStatus.conflict);
        return;
      }

      _createdMemo = _buildMemo(
        memoId: memoId,
        content: (jsonBody?['content'] as String?) ?? '',
        resources: jsonBody?['resources'] ?? const <Object>[],
        visibility: (jsonBody?['visibility'] as String?) ?? 'PRIVATE',
        pinned: (jsonBody?['pinned'] as bool?) ?? false,
      );
      await _writeJson(request.response, _createdMemo!);
      return;
    }

    if (request.method == 'PATCH' &&
        RegExp(r'^/api/v1/memos/[^/]+/resources$').hasMatch(request.uri.path)) {
      final memoId = request.uri.pathSegments[3];
      _createdMemo ??= _buildMemo(memoId: memoId);
      _createdMemo!['resources'] =
          jsonBody?['resources'] as List<dynamic>? ?? const <Object>[];
      await _writeJson(request.response, _createdMemo!);
      return;
    }

    if (request.method == 'GET' &&
        RegExp(r'^/api/v1/memos/[^/]+$').hasMatch(request.uri.path) &&
        _createdMemo?['name'] ==
            request.uri.path.substring('/api/v1/'.length)) {
      await _writeJson(request.response, _createdMemo!);
      return;
    }

    if (request.method == 'PATCH' &&
        RegExp(r'^/api/v1/memos/[^/]+$').hasMatch(request.uri.path)) {
      final memoId = request.uri.pathSegments[3];
      if (missingMemoIds.contains(memoId)) {
        await _writeJson(request.response, <String, Object?>{
          'code': 5,
          'message': 'memo not found',
          'details': const <Object>[],
        }, statusCode: HttpStatus.notFound);
        return;
      }
      _createdMemo ??= _buildMemo(memoId: memoId);
      if (jsonBody != null) {
        for (final entry in jsonBody.entries) {
          _createdMemo![entry.key] = entry.value;
        }
      }
      await _writeJson(request.response, _createdMemo!);
      return;
    }

    if (request.method == 'DELETE' &&
        RegExp(r'^/api/v1/resources/[^/]+$').hasMatch(request.uri.path)) {
      await _writeJson(request.response, <String, Object?>{'ok': true});
      return;
    }

    if (request.method == 'DELETE' &&
        RegExp(r'^/api/v1/memos/[^/]+$').hasMatch(request.uri.path)) {
      await _writeJson(request.response, <String, Object?>{'ok': true});
      return;
    }

    if (request.method == 'GET' && request.uri.path == '/api/v1/memos') {
      final state = (request.uri.queryParameters['state'] ?? '')
          .trim()
          .toUpperCase();
      final filter = (request.uri.queryParameters['filter'] ?? '').trim();
      final wantsArchived = state == 'ARCHIVED' || filter.contains('ARCHIVED');
      await _writeJson(request.response, <String, Object?>{
        'memos': wantsArchived || _createdMemo == null
            ? const <Object>[]
            : <Object>[_createdMemo!, ?_pullControl],
        'nextPageToken': '',
      });
      return;
    }

    await _writeJson(request.response, <String, Object?>{
      'error': 'Unhandled test route',
      'method': request.method,
      'path': request.uri.path,
    }, statusCode: HttpStatus.notFound);
  }

  Map<String, dynamic> _buildMemo({
    required String memoId,
    String content = '',
    Object resources = const <Object>[],
    String visibility = 'PRIVATE',
    bool pinned = false,
  }) {
    return <String, dynamic>{
      'name': 'memos/$memoId',
      'creator': 'users/1',
      'content': content,
      'visibility': visibility,
      'pinned': pinned,
      'state': 'NORMAL',
      'createTime': '2026-03-13T18:00:00Z',
      'updateTime': '2026-03-13T18:00:00Z',
      'tags': const <String>[],
      'resources': resources,
    };
  }
}

Future<void> _writeJson(
  HttpResponse response,
  Object payload, {
  int statusCode = HttpStatus.ok,
}) async {
  response.statusCode = statusCode;
  response.headers.contentType = ContentType.json;
  response.write(jsonEncode(payload));
  await response.close();
}
