import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/state/memos/memo_mutation_service.dart';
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

  for (final action in [
    'pin',
    'archive',
    'restore',
    'adjust time',
    'uncached pin',
    'paused pin',
  ]) {
    test(
      'metadata $action does not persist a remote display snapshot',
      () async {
        final dbName = uniqueDbName('memo_view_metadata');
        final db = AppDatabase(dbName: dbName);
        final container = ProviderContainer(
          overrides: [databaseProvider.overrideWithValue(db)],
        );
        addTearDown(() async {
          container.dispose();
          await db.close();
          await deleteTestDatabase(dbName);
        });
        const uid = 'shared-fixture-uid';
        final paused = action == 'paused pin';
        final uncached = action == 'uncached pin';
        final snapshot = LocalMemo.fromDb({
          'uid': uid,
          'content': 'older remote snapshot',
          'visibility': 'PUBLIC',
          'pinned': 0,
          'state': 'NORMAL',
          'create_time': 1700000000,
          'update_time': 1700000000,
        });
        if (!uncached) {
          await db.upsertMemo(
            uid: uid,
            content: 'local pending draft',
            visibility: 'PRIVATE',
            pinned: action == 'adjust time',
            state: action == 'restore' ? 'ARCHIVED' : 'NORMAL',
            createTimeSec: 1735689600,
            displayTimeSec: 1735689610,
            updateTimeSec: 1735689620,
            tags: const ['draft'],
            attachments: const [
              {'name': 'attachments/draft', 'filename': 'draft.txt'},
            ],
            relationCount: 3,
            syncState: paused ? 2 : 1,
            lastError: paused ? 'LOCAL_ONLY_SYNC_PAUSED:fixture' : null,
            location: null,
          );
          if (!paused) {
            await db.enqueueOutbox(
              type: 'update_memo',
              payload: {'uid': uid, 'content': 'local pending draft'},
            );
          }
        }
        final before = await db.getMemoByUid(uid);
        final queuedBefore = await db.listOutboxPending(limit: 10);
        final service = container.read(memoMutationServiceProvider);
        const adjusted = 1720000000;
        final fields = switch (action) {
          'archive' => {'state': 'ARCHIVED'},
          'restore' => {'state': 'NORMAL'},
          'adjust time' => {'create_time': adjusted, 'display_time': adjusted},
          _ => {'pinned': true},
        };
        if (action == 'adjust time') {
          await service.adjustMemoTime(
            memo: snapshot,
            selectedTime: DateTime.fromMillisecondsSinceEpoch(
              adjusted * 1000,
              isUtc: true,
            ),
          );
        } else {
          await service.updateMemo(
            snapshot,
            pinned: fields['pinned'] as bool?,
            state: fields['state'] as String?,
          );
        }
        final after = await db.getMemoByUid(uid);
        if (uncached) {
          expect(after, isNull);
        } else {
          expect(after!['update_time'], greaterThanOrEqualTo(1735689620));
          expect(after, {
            ...before!,
            ...fields,
            if (fields.containsKey('pinned')) 'pinned': 1,
            'update_time': after['update_time'],
          });
        }
        final queue = await db.listOutboxPending(limit: 10);
        expect(queue.take(queuedBefore.length), queuedBefore);
        if (paused) {
          expect(queue, queuedBefore);
        } else {
          expect(queue, hasLength(queuedBefore.length + 1));
          expect(queue.last['type'], 'update_memo');
          final payload =
              jsonDecode(queue.last['payload'] as String)
                  as Map<String, dynamic>;
          expect(payload, {'uid': uid, ...fields, 'update_time': isA<int>()});
        }
      },
    );
  }

  test(
    'a SPACE memo cannot be rewritten through direct memo actions',
    () async {
      final dbName = uniqueDbName('space_memo_mutation');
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
      addTearDown(() async {
        container.dispose();
        await db.close();
        await deleteTestDatabase(dbName);
      });
      await db.upsertMemo(
        uid: 'fixture-space',
        content: 'original',
        visibility: 'SPACE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1735689600,
        updateTimeSec: 1735689600,
        tags: const [],
        attachments: const [],
        relationCount: 0,
        syncState: 0,
        location: null,
      );
      final before = (await db.getMemoByUid('fixture-space'))!;
      final memo = LocalMemo.fromDb(before);
      final service = container.read(memoMutationServiceProvider);
      await expectLater(
        service.updateMemoContent(memo, 'new'),
        throwsUnsupportedError,
      );
      await expectLater(
        service.updateMemo(memo, pinned: true),
        throwsUnsupportedError,
      );
      expect(await db.getMemoByUid(memo.uid), before);
      expect(await db.listOutboxPending(limit: 10), isEmpty);
      expect(await db.listMemoVersionsByUid(memo.uid), isEmpty);
    },
  );

  test('createQuickInputMemo writes memo and create outbox', () async {
    final dbName = uniqueDbName('memo_mutation_quick_input');
    final db = AppDatabase(dbName: dbName);
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );

    addTearDown(() async {
      container.dispose();
      await db.close();
      await deleteTestDatabase(dbName);
    });

    await container
        .read(memoMutationServiceProvider)
        .createQuickInputMemo(
          uid: 'memo-quick',
          content: 'hello #quick',
          visibility: 'PRIVATE',
          nowSec: 1735689600,
          tags: const ['quick'],
        );

    final row = await db.getMemoByUid('memo-quick');
    expect(row, isNotNull);
    expect(row!['content'], 'hello #quick');

    final pending = await db.listOutboxPending(limit: 10);
    expect(pending, hasLength(1));
    expect(pending.single['type'], 'create_memo');
    final payload =
        jsonDecode(pending.single['payload'] as String) as Map<String, dynamic>;
    expect(payload['uid'], 'memo-quick');
    expect(payload['content'], 'hello #quick');
  });

  test(
    'updateMemoContent captures version and enqueues remote update',
    () async {
      final dbName = uniqueDbName('memo_mutation_update_content');
      final db = AppDatabase(dbName: dbName);
      final timelineService = MemoTimelineService(
        db: db,
        account: null,
        triggerSync: () async {},
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          memoTimelineServiceProvider.overrideWithValue(timelineService),
        ],
      );

      addTearDown(() async {
        container.dispose();
        await db.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-update',
        content: 'old content',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1735689600,
        updateTimeSec: 1735689600,
        tags: const ['old'],
        attachments: const [],
        location: null,
        relationCount: 0,
        syncState: 1,
      );
      final before = LocalMemo.fromDb((await db.getMemoByUid('memo-update'))!);
      const updatedContent = '#fresh\n\nnew content';

      await container
          .read(memoMutationServiceProvider)
          .updateMemoContent(before, updatedContent);

      final after = await db.getMemoByUid('memo-update');
      expect(after, isNotNull);
      expect(after!['content'], updatedContent);
      expect(after['tags'], contains('fresh'));

      final versions = await db.listMemoVersionsByUid('memo-update');
      expect(versions, hasLength(1));
      expect(versions.single['summary'], contains('old content'));

      final pending = await db.listOutboxPending(limit: 10);
      expect(pending, hasLength(1));
      expect(pending.single['type'], 'update_memo');
      final payload =
          jsonDecode(pending.single['payload'] as String)
              as Map<String, dynamic>;
      expect(payload['uid'], 'memo-update');
      expect(payload['content'], updatedContent);
      expect(payload['update_time'], isA<int>());
    },
  );

  test(
    'preserveUpdateTime content updates do not enqueue update_time',
    () async {
      final dbName = uniqueDbName('memo_mutation_preserve_update_time');
      final db = AppDatabase(dbName: dbName);
      final timelineService = MemoTimelineService(
        db: db,
        account: null,
        triggerSync: () async {},
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          memoTimelineServiceProvider.overrideWithValue(timelineService),
        ],
      );

      addTearDown(() async {
        container.dispose();
        await db.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-preserve',
        content: 'old task text',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1735689600,
        updateTimeSec: 1735689600,
        tags: const [],
        attachments: const [],
        location: null,
        relationCount: 0,
        syncState: 1,
      );
      final before = LocalMemo.fromDb(
        (await db.getMemoByUid('memo-preserve'))!,
      );

      await container
          .read(memoMutationServiceProvider)
          .updateMemoContent(before, 'new task text', preserveUpdateTime: true);

      final after = LocalMemo.fromDb((await db.getMemoByUid('memo-preserve'))!);
      expect(after.updateTime, before.updateTime);

      final pending = await db.listOutboxPending(limit: 10);
      expect(pending, hasLength(1));
      final payload =
          jsonDecode(pending.single['payload'] as String)
              as Map<String, dynamic>;
      expect(payload['uid'], 'memo-preserve');
      expect(payload.containsKey('update_time'), isFalse);
      expect(payload.containsKey('updateTime'), isFalse);
    },
  );

  test(
    'updateMemoContent refreshes pending create payload instead of enqueuing update',
    () async {
      final dbName = uniqueDbName('memo_mutation_update_pending_create');
      final db = AppDatabase(dbName: dbName);
      final timelineService = MemoTimelineService(
        db: db,
        account: null,
        triggerSync: () async {},
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          memoTimelineServiceProvider.overrideWithValue(timelineService),
        ],
      );

      addTearDown(() async {
        container.dispose();
        await db.close();
        await deleteTestDatabase(dbName);
      });

      await db.upsertMemo(
        uid: 'memo-create-pending',
        content: '剪藏中...',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1735689600,
        updateTimeSec: 1735689600,
        tags: const ['clipping'],
        attachments: const [],
        location: null,
        relationCount: 0,
        syncState: 1,
      );
      await db.enqueueOutbox(
        type: 'create_memo',
        payload: {
          'uid': 'memo-create-pending',
          'content': '剪藏中...',
          'visibility': 'PRIVATE',
          'pinned': false,
          'create_time': 1735689600,
          'display_time': 1735689600,
        },
      );
      final before = LocalMemo.fromDb(
        (await db.getMemoByUid('memo-create-pending'))!,
      );

      await container
          .read(memoMutationServiceProvider)
          .updateMemoContent(before, '# 标题\n\n正文内容');

      final pending = await db.listOutboxPending(limit: 10);
      expect(pending, hasLength(1));
      expect(pending.single['type'], 'create_memo');
      final payload =
          jsonDecode(pending.single['payload'] as String)
              as Map<String, dynamic>;
      expect(payload['uid'], 'memo-create-pending');
      expect(payload['content'], '# 标题\n\n正文内容');
    },
  );
}
