import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:memos_flutter_app/application/attachments/queued_attachment_stager.dart';
import 'package:memos_flutter_app/core/memo_relations.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/models/memo_relation.dart';
import 'package:memos_flutter_app/state/attachments/queued_attachment_stager_provider.dart';
import 'package:memos_flutter_app/state/memos/memo_editor_controller.dart';
import 'package:memos_flutter_app/state/memos/memo_editor_providers.dart';
import 'package:memos_flutter_app/state/memos/memo_timeline_provider.dart';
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

  Future<File> createAttachmentFile(String prefix) async {
    final dir = await support.createTempDir(prefix);
    final file = File('${dir.path}${Platform.pathSeparator}sample.png');
    await file.writeAsBytes(const <int>[137, 80, 78, 71, 1, 2, 3, 4]);
    return file;
  }

  test(
    'MemoEditorController enqueues upload_attachment with skip_compression',
    () async {
      final dbName = uniqueDbName('memo_editor_skip_compression');
      final db = AppDatabase(dbName: dbName);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          memoTimelineServiceProvider.overrideWithValue(
            MemoTimelineService(
              db: db,
              account: null,
              triggerSync: () async {},
            ),
          ),
        ],
      );
      final controller = container.read(memoEditorControllerProvider);
      final now = DateTime.utc(2026, 3, 13, 18, 0);

      addTearDown(() async {
        container.dispose();
        await db.close();
        await deleteTestDatabase(dbName);
      });
      final attachmentFile = await createAttachmentFile(
        'memo_editor_skip_compression',
      );

      await controller.saveMemo(
        existing: null,
        uid: 'memo-1',
        content: 'offline memo',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTime: now,
        now: now,
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[],
        location: null,
        locationChanged: false,
        relationCount: 0,
        hasPrimaryChanges: false,
        attachmentsToDelete: const [],
        includeRelations: false,
        relations: const <Map<String, dynamic>>[],
        shouldSyncAttachments: false,
        hasPendingAttachments: true,
        pendingAttachments: [
          MemoEditorPendingAttachment(
            uid: 'att-1',
            filePath: attachmentFile.path,
            filename: 'sample.png',
            mimeType: 'image/png',
            size: await attachmentFile.length(),
            skipCompression: true,
          ),
        ],
      );

      final outbox = await db.listOutboxPendingByType('upload_attachment');
      expect(outbox, hasLength(1));

      final payload =
          jsonDecode(outbox.single['payload'] as String)
              as Map<String, dynamic>;
      expect(payload['uid'], 'att-1');
      expect(payload['memo_uid'], 'memo-1');
      expect(payload['skip_compression'], isTrue);
      expect(
        payload['file_path'] as String,
        contains(QueuedAttachmentStager.managedRootDirName),
      );
    },
  );

  test(
    'MemoEditorController preserves inbound relations in local cache',
    () async {
      final dbName = uniqueDbName('memo_editor_relations_cache');
      final db = AppDatabase(dbName: dbName);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          memoTimelineServiceProvider.overrideWithValue(
            MemoTimelineService(
              db: db,
              account: null,
              triggerSync: () async {},
            ),
          ),
        ],
      );
      final controller = container.read(memoEditorControllerProvider);
      final createdAt = DateTime.utc(2026, 3, 13, 18, 0);
      final updatedAt = createdAt.add(const Duration(minutes: 5));

      addTearDown(() async {
        container.dispose();
        await db.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-1',
        content: 'memo one',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: createdAt.millisecondsSinceEpoch ~/ 1000,
        updateTimeSec: createdAt.millisecondsSinceEpoch ~/ 1000,
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[],
        location: null,
        relationCount: 1,
        syncState: 1,
      );
      await db.upsertMemoRelationsCache(
        'memo-1',
        relationsJson: encodeMemoRelationsJson(const <MemoRelation>[
          MemoRelation(
            memo: MemoRelationMemo(name: 'memos/memo-3', snippet: 'memo three'),
            relatedMemo: MemoRelationMemo(
              name: 'memos/memo-1',
              snippet: 'memo one',
            ),
            type: 'REFERENCE',
          ),
        ]),
      );

      final existingRow = await db.getMemoByUid('memo-1');
      expect(existingRow, isNotNull);

      await controller.saveMemo(
        existing: LocalMemo.fromDb(existingRow!),
        uid: 'memo-1',
        content: 'memo one updated',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTime: createdAt,
        now: updatedAt,
        tags: const <String>[],
        attachments: const <Map<String, dynamic>>[],
        location: null,
        locationChanged: false,
        relationCount: 0,
        hasPrimaryChanges: false,
        attachmentsToDelete: const [],
        includeRelations: true,
        relations: const <Map<String, dynamic>>[
          {
            'relatedMemo': {'name': 'memos/memo-2', 'snippet': 'memo two'},
            'type': 'REFERENCE',
          },
        ],
        shouldSyncAttachments: false,
        hasPendingAttachments: false,
        pendingAttachments: const [],
      );

      final row = await db.getMemoByUid('memo-1');
      expect(row, isNotNull);
      expect(row?['relation_count'], 2);

      final relationsJson = await db.getMemoRelationsCacheJson('memo-1');
      final cachedRelations = decodeMemoRelationsJson(relationsJson ?? '');
      expect(cachedRelations, hasLength(2));
      expect(
        cachedRelations.any(
          (relation) =>
              relation.memo.name == 'memos/memo-1' &&
              relation.relatedMemo.name == 'memos/memo-2',
        ),
        isTrue,
      );
      expect(
        cachedRelations.any(
          (relation) =>
              relation.memo.name == 'memos/memo-1' &&
              relation.memo.snippet == 'memo one updated' &&
              relation.relatedMemo.name == 'memos/memo-2',
        ),
        isTrue,
      );
      expect(
        cachedRelations.any(
          (relation) =>
              relation.memo.name == 'memos/memo-3' &&
              relation.relatedMemo.name == 'memos/memo-1',
        ),
        isTrue,
      );
    },
  );

  group('a save of an existing memo with new files', () {
    Future<({AppDatabase db, MemoEditorController editor, _Stager stager})>
    start() async {
      final dbName = uniqueDbName('memo_editor_save_queue');
      final db = AppDatabase(dbName: dbName);
      final stager = _Stager(db);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          queuedAttachmentStagerProvider.overrideWithValue(stager),
          memoTimelineServiceProvider.overrideWithValue(
            MemoTimelineService(
              db: db,
              account: null,
              triggerSync: () async {},
            ),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await db.close();
        await deleteTestDatabase(dbName);
      });
      await db.upsertMemo(
        uid: 'memo-1',
        content: 'memo one',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1773424800,
        updateTimeSec: 1773424800,
        tags: const <String>[],
        attachments: const [
          {
            'name': 'attachments/old',
            'filename': 'old.png',
            'type': 'image/png',
            'size': 3,
            'externalLink': '',
          },
        ],
        location: null,
        relationCount: 0,
        syncState: 0,
      );
      return (
        db: db,
        editor: container.read(memoEditorControllerProvider),
        stager: stager,
      );
    }

    Future<void> save(
      AppDatabase db,
      MemoEditorController editor, {
      bool removeOld = false,
    }) async {
      final existing = LocalMemo.fromDb((await db.getMemoByUid('memo-1'))!);
      await editor.saveMemo(
        existing: existing,
        uid: 'memo-1',
        content: 'memo one with files',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTime: existing.createTime,
        now: DateTime.utc(2026, 3, 13, 19),
        tags: const <String>[],
        attachments: [
          if (!removeOld)
            for (final attachment in existing.attachments) attachment.toJson(),
          for (final uid in const ['first', 'second'])
            {
              'name': 'attachments/$uid',
              'filename': '$uid.png',
              'type': 'image/png',
              'size': 3,
              'externalLink': 'file:///picked/$uid.png',
            },
        ],
        location: null,
        locationChanged: false,
        relationCount: 0,
        hasPrimaryChanges: true,
        attachmentsToDelete: [if (removeOld) ...existing.attachments],
        includeRelations: false,
        relations: const <Map<String, dynamic>>[],
        shouldSyncAttachments: true,
        hasPendingAttachments: true,
        pendingAttachments: [
          for (final uid in const ['first', 'second'])
            MemoEditorPendingAttachment(
              uid: uid,
              filePath: '/picked/$uid.png',
              filename: '$uid.png',
              mimeType: 'image/png',
              size: 3,
            ),
        ],
      );
    }

    test('queues the edit, its uploads and its attachment deletes in one '
        'step, after every file is ready', () async {
      final f = await start();

      await save(f.db, f.editor, removeOld: true);

      expect(
        f.stager.queuedWhileStaging,
        everyElement(isEmpty),
        reason: 'an edit queued before its files waits for uploads alone',
      );
      final rows = await f.db.listOutboxByMemoUid('memo-1');
      expect(rows.map((row) => row['type']), [
        'update_memo',
        'upload_attachment',
        'upload_attachment',
        'delete_attachment',
      ]);
      expect(rows.map((row) => row['created_time']).toSet(), hasLength(1));
      final edit = jsonDecode(rows.first['payload'] as String) as Map;
      expect(edit['has_pending_attachments'], true);
      expect(edit['sync_attachments'], true);
      expect(
        [for (final row in rows.skip(1).take(2)) jsonDecode(row['payload'])],
        [
          for (final uid in const ['first', 'second'])
            {
              'uid': uid,
              'memo_uid': 'memo-1',
              'file_path': '/picked/$uid.png',
              'filename': '$uid.png',
              'mime_type': 'image/png',
              'file_size': 3,
              'skip_compression': false,
            },
        ],
      );
      expect(jsonDecode(rows.last['payload'] as String), {
        'attachment_name': 'attachments/old',
        'memo_uid': 'memo-1',
      });
    });

    test('queues nothing and leaves the memo as it was when a file cannot '
        'be made ready', () async {
      final f = await start();
      f.stager.failFor = 'second';

      await expectLater(
        save(f.db, f.editor),
        throwsA(isA<FileSystemException>()),
      );

      expect(await f.db.listOutboxByMemoUid('memo-1'), isEmpty);
      final row = (await f.db.getMemoByUid('memo-1'))!;
      expect(row['content'], 'memo one');
      expect(row['sync_state'], 0);
      expect(jsonDecode(row['attachments_json'] as String), hasLength(1));
    });
  });
}

/// Hands every file back as it came, and records what the queue held of the
/// memo while the file was made ready.
class _Stager extends QueuedAttachmentStager {
  _Stager(this.db);

  final AppDatabase db;
  final queuedWhileStaging = <List<Object?>>[];
  String? failFor;

  @override
  Future<Map<String, dynamic>> stageUploadPayload(
    Map<String, dynamic> payload, {
    required String scopeKey,
  }) async {
    queuedWhileStaging.add([
      for (final row in await db.listOutboxByMemoUid(scopeKey)) row['type'],
    ]);
    if (payload['uid'] == failFor) {
      throw FileSystemException('cannot copy', payload['file_path'] as String);
    }
    return payload;
  }
}
