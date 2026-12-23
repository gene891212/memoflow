import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_controller.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_models.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// A server that answers a create with 409 has a memo of that id. It is the
/// memo the task meant to create only when its text is the task's (or the
/// device's) and, where the server names an author, the author is the
/// signed-in user. Then the create is done. Otherwise nothing is written to
/// that memo, the task is held for the user, and the text stays on the
/// device.
///
/// Every release that takes the id of a new memo from the app is covered:
/// 0.25 to 0.30 behave here as 0.31 and the calendar (26.x) releases do.

const _uid = 'memo101';
const _witness = 'memo900';

const _families = <MemosFamily>[
  MemosFamily(MemoApiVersion.v025, '0.25.0'),
  MemosFamily(MemoApiVersion.v029, '0.29.0'),
  MemosFamily(MemoApiVersion.v030, '0.30.0'),
  MemosFamily(MemoApiVersion.v031, '0.31.0'),
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];
const _platforms = [TargetPlatform.android, TargetPlatform.windows];

void _everywhere(
  String description,
  Future<void> Function(MemosFamily family) body,
) {
  for (final family in _families) {
    for (final platform in _platforms) {
      test('$description [$family, ${platform.name}]', () async {
        debugDefaultTargetPlatformOverride = platform;
        await body(family);
      });
    }
  }
}

Set<String> _mask(RecordedRequest request) =>
    (request.query['updateMask'] ?? request.query['update_mask'] ?? '')
        .split(',')
        .map((field) => field.trim())
        .where((field) => field.isNotEmpty)
        .toSet();

extension on FamilySyncFixture {
  Future<void> create(String uid, String content) => service.saveEditedMemo(
    existing: null,
    uid: uid,
    content: content,
    visibility: 'PRIVATE',
    pinned: false,
    state: 'NORMAL',
    createTime: DateTime.utc(2026, 12, 1, 8),
    now: DateTime.utc(2026, 12, 1, 8),
    tags: const [],
    attachments: const [],
    location: null,
    locationChanged: false,
    relationCount: 0,
    hasPrimaryChanges: true,
    attachmentsToDelete: const [],
    includeRelations: false,
    relations: const [],
    shouldSyncAttachments: false,
    hasPendingAttachments: false,
    pendingAttachments: const [],
  );

  Future<void> edit(String uid, String content) async {
    final draft = (await local(uid))!;
    await service.saveEditedMemo(
      existing: draft,
      uid: uid,
      content: content,
      visibility: draft.visibility,
      pinned: draft.pinned,
      state: draft.state,
      createTime: draft.createTime,
      now: DateTime.utc(2026, 12, 1, 9),
      tags: const [],
      attachments: [for (final a in draft.attachments) a.toJson()],
      location: draft.location,
      locationChanged: false,
      relationCount: draft.relationCount,
      hasPrimaryChanges: true,
      attachmentsToDelete: const [],
      includeRelations: false,
      relations: const [],
      shouldSyncAttachments: false,
      hasPendingAttachments: false,
      pendingAttachments: const [],
    );
  }

  Future<List<Map<String, dynamic>>> tasksOf(String uid) =>
      db.listOutboxByMemoUid(uid);

  Future<int?> syncStateOf(String uid) async =>
      (await db.getMemoByUid(uid))?['sync_state'] as int?;

  Map<String, Object?> get remote => server.memos[_uid]!;

  /// The requests that touched [_uid], in order: `POST`, `GET`, `DELETE`,
  /// or `PATCH` followed by its update mask.
  List<String> get touches => [
    for (final request in server.requests)
      if (request.method == 'POST' && request.path.endsWith('/memos'))
        'POST'
      else if (request.path.endsWith('/memos/$_uid') ||
          request.path.endsWith('/memo/$_uid'))
        [
          request.method,
          if (request.method == 'PATCH')
            (_mask(request).toList()..sort()).join(','),
        ].join(' ').trim(),
  ];

  /// The task of [_uid] the queue screen shows as needing attention.
  Future<SyncQueueItem> attentionItem() async {
    final row = (await tasksOf(_uid)).singleWhere(
      (row) =>
          row['state'] == AppDatabase.outboxStateQuarantined ||
          row['state'] == AppDatabase.outboxStateError,
    );
    return SyncQueueItem(
      id: row['id'] as int,
      type: row['type'] as String,
      state: row['state'] as int,
      attempts: row['attempts'] as int? ?? 0,
      createdAt: DateTime.utc(2026, 12, 1),
      preview: null,
      filename: null,
      lastError: row['last_error'] as String?,
      memoUid: _uid,
      attachmentUid: null,
      retryAt: null,
      failureCode: row['failure_code'] as String?,
    );
  }

  /// Held for the user: the task is quarantined with the conflict code, the
  /// memo is not synced, and neither another sync nor its pull changes the
  /// text on the device or anything on the server.
  Future<void> expectHeldAsConflict({
    required String localContent,
    required String remoteContent,
  }) async {
    final task = (await tasksOf(_uid)).single;
    expect(task['state'], AppDatabase.outboxStateQuarantined);
    expect(task['failure_code'], AppDatabase.outboxFailureCreateConflict);
    expect((await local(_uid))?.content, localContent);
    expect(await syncStateOf(_uid), isNot(0));
    expect(remote['content'], remoteContent);
    for (var i = 0; i < 2; i++) {
      server.requests.clear();
      expect(await sync(), isA<MemoSyncSuccessWithAttention>());
      expect(server.writes, isEmpty);
      expect((await local(_uid))?.content, localContent);
      expect(remote['content'], remoteContent);
      expect((await tasksOf(_uid)).single['id'], task['id']);
    }
  }
}

Future<FamilySyncFixture> _started(MemosFamily family) async {
  final f = await FamilySyncFixture.start(family);
  f.server.addMemo(_witness, content: 'witness');
  expect(await f.sync(), isA<MemoSyncSuccess>());
  f.server.requests.clear();
  return f;
}

/// Whether the queue of [family] is retried one selected task at a time.
bool _guarded(MemosFamily family) => keepsGuardedMemoQueueRules(family.server);

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  group('a create the server answers with 409', () {
    _everywhere('is done when the server has this very memo', (family) async {
      final f = await _started(family);
      await f.create(_uid, 'my text');
      // The first request arrived and its answer was lost.
      f.server.addMemo(_uid, content: 'my text');

      expect(await f.sync(), isA<MemoSyncSuccess>());

      final touches = f.touches;
      expect(touches.take(2), ['POST', 'GET'], reason: '$touches');
      expect(touches.where((t) => t == 'GET'), hasLength(1));
      expect(f.remote['content'], 'my text');
      expect(await f.tasksOf(_uid), isEmpty);
      expect(await f.syncStateOf(_uid), 0);
      expect((await f.local(_uid))?.content, 'my text');
    });

    _everywhere('is done when the text was edited on the device since', (
      family,
    ) async {
      final f = await _started(family);
      await f.create(_uid, 'my text');
      f.server.addMemo(_uid, content: 'my text');
      await f.edit(_uid, 'my text, edited');

      expect(await f.sync(), isA<MemoSyncSuccess>());

      expect(f.remote['content'], 'my text, edited');
      expect(await f.tasksOf(_uid), isEmpty);
      expect(await f.syncStateOf(_uid), 0);
      expect((await f.local(_uid))?.content, 'my text, edited');
    });

    _everywhere('is held when the memo of that id has another text', (
      family,
    ) async {
      final f = await _started(family);
      await f.create(_uid, 'my text');
      f.server.addMemo(
        _uid,
        content: 'other device text',
        visibility: 'PUBLIC',
        time: '2026-01-01T00:00:00Z',
      );

      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());

      // Read once, and never written: not even its time.
      expect(f.touches, ['POST', 'GET']);
      expect(f.remote['createTime'], '2026-01-01T00:00:00Z');
      expect(f.remote['visibility'], 'PUBLIC');
      await f.expectHeldAsConflict(
        localContent: 'my text',
        remoteContent: 'other device text',
      );
    });

    for (final visibility in const ['PUBLIC', 'PRIVATE']) {
      _everywhere('is held when the memo of that id is another user\'s '
          '($visibility), whatever its text', (family) async {
        final f = await _started(family);
        await f.create(_uid, 'my text');
        f.server.addMemo(
          _uid,
          content: 'my text',
          owner: kOtherId,
          visibility: visibility,
          time: '2026-01-01T00:00:00Z',
        );

        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());

        expect(f.touches, ['POST', 'GET']);
        expect(f.remote['createTime'], '2026-01-01T00:00:00Z');
        expect(f.remote['owner'], kOtherId);
        await f.expectHeldAsConflict(
          localContent: 'my text',
          remoteContent: 'my text',
        );
      });
    }
  });

  group('a held edit of a memo the server no longer had, retried from the '
      'queue screen', () {
    /// The device has an unsent edit of a memo another device deleted; the
    /// edit is held as `remote_missing_memo`.
    Future<FamilySyncFixture> heldEdit(MemosFamily family) async {
      final f = await FamilySyncFixture.start(family);
      f.server.addMemo(_uid, content: 'first body');
      f.server.addMemo(_witness, content: 'witness');
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.edit(_uid, 'MY UNSENT EDIT');
      f.server.memos.remove(_uid);
      await f.sync();
      await f.sync();
      final task = (await f.tasksOf(_uid)).single;
      expect(task['failure_code'], 'remote_missing_memo');
      expect((await f.local(_uid))?.content, 'MY UNSENT EDIT');
      f.server.requests.clear();
      return f;
    }

    _everywhere('reaches the server when the memo is there again with '
        'another text', (family) async {
      final f = await heldEdit(family);
      f.server.addMemo(
        _uid,
        content: 'other device text',
        visibility: 'PUBLIC',
      );
      final queue = f.container.read(syncQueueControllerProvider);

      await queue.retryItem(await f.attentionItem());
      final result = await f.sync();

      if (_guarded(family)) {
        // Sent one selected task at a time, after a read of the audience:
        // the edit stays held, as before.
        expect(result, isA<MemoSyncSuccessWithAttention>());
        expect((await f.local(_uid))?.content, 'MY UNSENT EDIT');
        expect(await f.tasksOf(_uid), hasLength(1));
        expect(f.remote['content'], 'other device text');
        return;
      }
      expect(result, isA<MemoSyncSuccess>());
      // The text is written as an edit of the memo, and nothing else is.
      // The body is sent after a read of the memo (phase 7d): the retried
      // edit names no text it started from, and the server's memo is older
      // than the edit, so the user's retry is not kept as a copy.
      expect(f.touches, ['POST', 'GET', 'GET', 'PATCH content']);
      expect(f.remote['content'], 'MY UNSENT EDIT');
      expect(f.remote['visibility'], 'PUBLIC');
      expect((await f.local(_uid))?.content, 'MY UNSENT EDIT');
      expect(await f.tasksOf(_uid), isEmpty);
      expect(await f.syncStateOf(_uid), 0);
    });

    _everywhere('stays held when the memo there now is another user\'s', (
      family,
    ) async {
      final f = await heldEdit(family);
      f.server.addMemo(
        _uid,
        content: 'someone else',
        owner: kOtherId,
        visibility: 'PUBLIC',
      );
      final queue = f.container.read(syncQueueControllerProvider);

      await queue.retryItem(await f.attentionItem());
      await f.sync();

      expect(f.server.writes.where((r) => r.method == 'PATCH'), isEmpty);
      expect(f.remote['content'], 'someone else');
      expect((await f.local(_uid))?.content, 'MY UNSENT EDIT');
      expect(await f.tasksOf(_uid), hasLength(1));
      expect(await f.syncStateOf(_uid), isNot(0));
      if (!_guarded(family)) {
        await f.expectHeldAsConflict(
          localContent: 'MY UNSENT EDIT',
          remoteContent: 'someone else',
        );
      }
    });

    _everywhere('creates the memo again when the server still has none', (
      family,
    ) async {
      final f = await heldEdit(family);
      final queue = f.container.read(syncQueueControllerProvider);

      await queue.retryItem(await f.attentionItem());
      final result = await f.sync();

      if (_guarded(family)) {
        expect(result, isA<MemoSyncSuccessWithAttention>());
        expect((await f.local(_uid))?.content, 'MY UNSENT EDIT');
        return;
      }
      expect(result, isA<MemoSyncSuccess>());
      // As before: one create, and no read of a memo that was made.
      expect(f.touches.first, 'POST');
      expect(f.touches, isNot(contains('GET')));
      expect(f.remote['content'], 'MY UNSENT EDIT');
      expect(await f.tasksOf(_uid), isEmpty);
      expect(await f.syncStateOf(_uid), 0);
    });
  });

  group('an entry restored from the recycle bin', () {
    _everywhere('is held, with its text on the device, when the server has '
        'a memo of that id with another text', (family) async {
      final f = await FamilySyncFixture.start(family);
      f.server.addMemo(_uid, content: 'first body');
      f.server.addMemo(_witness, content: 'witness');
      expect(await f.sync(), isA<MemoSyncSuccess>());
      // Another device deletes the memo; this device takes it to the bin.
      f.server.deleteOnServer(_uid);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(await f.local(_uid), isNull);
      final entry = RecycleBinItem.fromDb(
        (await f.recycledMemos()).singleWhere((r) => r['memo_uid'] == _uid),
      );
      // The other device puts a memo of that id back before this one syncs.
      f.server.addMemo(_uid, content: 'other device text');
      f.server.requests.clear();

      final outcome = await f.timeline.restoreRecycleBinItem(entry);
      expect(outcome.restored, isTrue);
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());

      expect(f.touches, ['POST', 'GET']);
      await f.expectHeldAsConflict(
        localContent: 'first body',
        remoteContent: 'other device text',
      );
    });
  });

  group('a memo deleted here and restored before its delete was sent', () {
    Future<FamilySyncFixture> deletedAndRestored(MemosFamily family) async {
      final f = await FamilySyncFixture.start(family);
      f.server.addMemo(_uid, content: 'first body');
      f.server.addMemo(_witness, content: 'witness');
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.timeline.moveMemoToRecycleBin((await f.local(_uid))!);
      await f.db.deleteMemoAfterRecycleBinMove(
        memoUid: _uid,
        draftAttachmentNames: const [],
      );
      return f;
    }

    Future<void> restore(FamilySyncFixture f) async {
      final entry = RecycleBinItem.fromDb(
        (await f.recycledMemos()).singleWhere((r) => r['memo_uid'] == _uid),
      );
      f.server.requests.clear();
      expect((await f.timeline.restoreRecycleBinItem(entry)).restored, isTrue);
    }

    // The server still has the memo: the delete never reached it. Another
    // device has changed its text meanwhile. The restore is the user's
    // choice of what the memo is, as a restore of a version is: its create
    // is refused, and the edit queued behind it writes the memo.
    _everywhere('is written to the user\'s own memo the server still has', (
      family,
    ) async {
      final f = await deletedAndRestored(family);
      f.remote['content'] = 'other device text';
      await restore(f);

      final result = await f.sync();

      if (_guarded(family)) {
        // The guarded rules queue the create alone, with no edit behind
        // it: nothing says the memo found is the one restored, so it is
        // held, and the restored text stays on the device.
        expect(result, isA<MemoSyncSuccessWithAttention>());
        expect(f.touches, ['POST', 'GET']);
        await f.expectHeldAsConflict(
          localContent: 'first body',
          remoteContent: 'other device text',
        );
        return;
      }
      expect(result, isA<MemoSyncSuccess>());
      expect(f.touches.take(2), ['POST', 'GET']);
      expect(f.touches.where((t) => t.startsWith('PATCH')), isNotEmpty);
      expect(f.remote['content'], 'first body');
      expect((await f.local(_uid))?.content, 'first body');
      expect(await f.tasksOf(_uid), isEmpty);
      expect(await f.syncStateOf(_uid), 0);
      expect(await f.recycledMemos(), isEmpty);
    });

    // The memo of that id is no longer the user's: nothing is written to
    // it, and the restored text stays on the device.
    _everywhere('is held when the memo of that id is another user\'s', (
      family,
    ) async {
      final f = await deletedAndRestored(family);
      f.server.deleteOnServer(_uid);
      f.server.addMemo(
        _uid,
        content: 'someone else\'s text',
        owner: kOtherId,
        visibility: 'PUBLIC',
      );
      await restore(f);

      await f.sync();

      expect(f.touches, ['POST', 'GET']);
      expect(f.remote['content'], 'someone else\'s text');
      expect(f.remote['owner'], kOtherId);
      expect((await f.local(_uid))?.content, 'first body');
      expect(await f.syncStateOf(_uid), isNot(0));
      expect(await f.tasksOf(_uid), isNotEmpty);
    });
  });

  group('a held create', () {
    _everywhere('removed from the queue leaves the text on the device and '
        'the server as it is', (family) async {
      final f = await _started(family);
      await f.create(_uid, 'my text');
      f.server.addMemo(_uid, content: 'other device text');
      await f.sync();
      final queue = f.container.read(syncQueueControllerProvider);

      await queue.deleteItem(await f.attentionItem());

      expect(await f.tasksOf(_uid), isEmpty);
      for (var i = 0; i < 2; i++) {
        f.server.requests.clear();
        await f.sync();
        expect(f.server.writes, isEmpty);
        expect((await f.local(_uid))?.content, 'my text');
        expect(f.remote['content'], 'other device text');
      }
    });

    _everywhere('retried from the memo\'s card is held again', (family) async {
      final f = await _started(family);
      await f.create(_uid, 'my text');
      f.server.addMemo(_uid, content: 'other device text');
      await f.sync();
      f.server.requests.clear();

      await f.service.retryOutboxErrorsFromCard(memoUid: _uid);
      await f.sync();

      expect(f.server.writes.where((r) => r.method == 'PATCH'), isEmpty);
      await f.expectHeldAsConflict(
        localContent: 'my text',
        remoteContent: 'other device text',
      );
    });
  });

  // A calendar (26.x) release answers a create with the memo it stored.
  // An answer that is not that memo leaves it open whether one was stored.
  group('a create whose answer does not confirm the memo', () {
    for (final family in _families.where((f) => f.calendar)) {
      for (final platform in _platforms) {
        test('is held under its own code, and a retry settles it '
            '[$family, ${platform.name}]', () async {
          debugDefaultTargetPlatformOverride = platform;
          final f = await _started(family);
          await f.create(_uid, 'my text');
          // The server stores the memo and answers without its name.
          f.server.intercept = (request) async {
            if (request.method != 'POST') return false;
            f.server.addMemo(_uid, content: 'my text');
            request.response
              ..statusCode = 200
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({'content': 'my text'}));
            await request.response.close();
            return true;
          };

          expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());

          final task = (await f.tasksOf(_uid)).single;
          expect(task['state'], AppDatabase.outboxStateQuarantined);
          expect(
            task['failure_code'],
            AppDatabase.outboxFailureCreateUnconfirmed,
          );
          expect((await f.local(_uid))?.content, 'my text');
          // Not sent again unasked.
          f.server.intercept = null;
          f.server.requests.clear();
          expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
          expect(f.server.writes, isEmpty);

          final queue = f.container.read(syncQueueControllerProvider);
          await queue.retryItem(await f.attentionItem());
          expect(await f.sync(), isA<MemoSyncSuccess>());

          expect(f.touches.take(2), ['POST', 'GET']);
          expect(
            f.server.memos.values.where((m) => m['content'] == 'my text'),
            hasLength(1),
          );
          expect(await f.tasksOf(_uid), isEmpty);
          expect(await f.syncStateOf(_uid), 0);
        });
      }
    }
  });

  test('the texts of the conflict are decoded from the queued task', () async {
    // The held task itself carries the text the user may still need.
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final f = await _started(_families.last);
    await f.create(_uid, 'my text');
    f.server.addMemo(_uid, content: 'other device text');
    await f.sync();
    final task = (await f.tasksOf(_uid)).single;
    expect(
      (jsonDecode(task['payload'] as String) as Map)['content'],
      'my text',
    );
  });
}
