import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/memo_location.dart';
import 'package:memos_flutter_app/data/models/memo_version.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';
import 'package:memos_flutter_app/state/memos/memo_timeline_mutation_service.dart';
import 'package:memos_flutter_app/state/memos/memo_timeline_provider.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// Restoring a memo from its history or from the recycle bin queues ordinary
/// tasks. Whatever the server holds when they run, it ends up with the memo
/// the user restored, once, and the memo is synced.

const _uid = '101';

/// A second memo of the account that only its author reads. A release that
/// hides memos takes no memo for deleted unless the server still returns one
/// such memo, so an account that had a single memo keeps it.
const _witness = '900';

/// One memo of the account, the same on the server and on the device.
Future<FamilySyncFixture> _synced(
  MemosFamily family, {
  String content = 'first body',
  String visibility = 'PRIVATE',
  bool pinned = false,
}) async {
  final f = await FamilySyncFixture.start(family);
  f.server.addMemo(
    _uid,
    content: content,
    visibility: visibility,
    pinned: pinned,
  );
  expect(await f.sync(), isA<MemoSyncSuccess>());
  expect((await f.local(_uid))?.content, content);
  f.server.requests.clear();
  return f;
}

extension on FamilySyncFixture {
  /// One save in the editor.
  Future<void> edit(
    String uid, {
    String? content,
    String? visibility,
    bool? pinned,
  }) async {
    final draft = (await local(uid))!;
    await service.saveEditedMemo(
      existing: draft,
      uid: uid,
      content: content ?? draft.content,
      visibility: visibility ?? draft.visibility,
      pinned: pinned ?? draft.pinned,
      state: draft.state,
      createTime: draft.createTime,
      now: DateTime.utc(2026, 12, 1, 9),
      tags: const [],
      attachments: const [],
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

  /// A memo written on this device that no sync has sent yet.
  Future<void> createOffline(String uid, String content) =>
      service.saveEditedMemo(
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

  /// What deleting a memo in the app does to the database.
  Future<void> deleteInApp(String uid) async {
    await timeline.moveMemoToRecycleBin((await local(uid))!);
    await db.deleteMemoAfterRecycleBinMove(
      memoUid: uid,
      draftAttachmentNames: const [],
    );
  }

  Future<RecycleBinItem> recycleItem(String uid) async => RecycleBinItem.fromDb(
    (await recycledMemos()).singleWhere((row) => row['memo_uid'] == uid),
  );

  Future<MemoVersion> oldestVersion(String uid) async =>
      MemoVersion.fromDb((await db.listMemoVersionsByUid(uid, limit: 50)).last);

  Future<List<Map<String, dynamic>>> queued() => db.listOutboxPending();

  Future<List<String>> queuedTypes() async => [
    for (final row in await queued()) row['type'] as String,
  ];

  /// The memos of the account on the server whose body is [content].
  List<Map<String, Object?>> onServer(String content) => [
    for (final memo in server.memos.values)
      if (memo['content'] == content) memo,
  ];

  /// The memos of the account on the device, without [_witness].
  Future<List<Map<String, Object?>>> memoRows() async => [
    for (final row in await (await db.db).query('memos'))
      if (row['uid'] != _witness) row,
  ];

  /// The names of the memos of the account on the server, without
  /// [_witness].
  List<String> get serverNames => [
    for (final name in server.memos.keys)
      if (name != _witness) name,
  ];

  /// Every sync leaves the device and the server agreeing on one memo with
  /// [content] (and on [_witness], where a test added it), and nothing
  /// queued.
  Future<void> expectOneSettledMemo(
    String content, {
    String visibility = 'PRIVATE',
    bool pinned = false,
  }) async {
    expect(await sync(), isA<MemoSyncSuccess>());
    expect(await queued(), isEmpty);
    expect(serverNames, hasLength(1));
    final remote = onServer(content).single;
    expect(remote['visibility'], visibility);
    expect(remote['pinned'], pinned);
    final rows = await memoRows();
    expect(rows, hasLength(1));
    expect(rows.single['uid'], remote['uid']);
    expect(rows.single['content'], content);
    expect(rows.single['sync_state'], 0);
    expect(rows.single['last_error'], isNull);
    expect(await recycledMemos(), isEmpty);
    expect(await db.listMemoDeleteMarkerUids(), isEmpty);
    // A second sync changes nothing and sends nothing.
    server.requests.clear();
    expect(await sync(), isA<MemoSyncSuccess>());
    expect(server.writes, isEmpty);
    expect((await memoRows()).single['content'], content);
  }

  /// The server deletes [_uid], and a sync moves it to the recycle bin.
  Future<RecycleBinItem> deleteOnServerAndSync() async {
    if (server.family.masksUnreadableArchive) {
      server.addMemo(_witness, content: 'witness', visibility: 'PRIVATE');
      expect(await sync(), isA<MemoSyncSuccess>());
    }
    server.deleteOnServer(_uid);
    expect(await sync(), isA<MemoSyncSuccess>());
    expect(await local(_uid), isNull);
    final item = await recycleItem(_uid);
    expect(item.removedByServer, isTrue);
    return item;
  }
}

/// Runs a sync as soon as the first task of a restore is queued, as a sync
/// that is already under way does. A restore from the recycle bin writes the
/// memo and queues its tasks in one transaction: the sync runs right after
/// it.
class _SyncsOnFirstTask extends MemoTimelineMutationService {
  _SyncsOnFirstTask(this.fixture) : super(db: fixture.db);

  final FamilySyncFixture fixture;
  var _ran = false;

  Future<void> _syncOnce() async {
    if (_ran) return;
    _ran = true;
    expect(await fixture.sync(), isA<MemoSyncSuccess>());
  }

  @override
  Future<int> enqueueOutbox({
    required String type,
    required Map<String, dynamic> payload,
  }) async {
    final id = await super.enqueueOutbox(type: type, payload: payload);
    await _syncOnce();
    return id;
  }

  @override
  Future<int> enqueueOutboxBatch(List<Map<String, Object?>> items) async {
    final count = await super.enqueueOutboxBatch(items);
    await _syncOnce();
    return count;
  }

  @override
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
    int relationCount = 0,
    required int syncState,
    String? lastError,
    required List<Map<String, Object?>> outboxItems,
  }) async {
    final restored = await super.restoreMemoFromRecycleBin(
      recycleBinItemId: recycleBinItemId,
      entryMemoUid: entryMemoUid,
      replacesLocalMemo: replacesLocalMemo,
      uid: uid,
      content: content,
      visibility: visibility,
      pinned: pinned,
      state: state,
      createTimeSec: createTimeSec,
      updateTimeSec: updateTimeSec,
      tags: tags,
      attachments: attachments,
      location: location,
      relationCount: relationCount,
      syncState: syncState,
      lastError: lastError,
      outboxItems: outboxItems,
    );
    await _syncOnce();
    return restored;
  }
}

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  // 0.31 and the calendar (26.x) releases were a pilot that paused
  // restores; they restore through the queue like every older family now.
  bool wasPilot(MemosFamily family) =>
      family.api.index >= MemoApiVersion.v031.index;
  // The queue of 0.31 keeps the guarded rules where location changes are
  // sent to it (every platform but Android); everything else records field
  // intents. The older families are run on desktop, the former pilot on
  // both.
  final writable = <(MemosFamily, TargetPlatform)>[
    for (final family in kMemosFamilies)
      if (family.api != MemoApiVersion.v031) (family, TargetPlatform.windows),
    for (final family in kMemosFamilies)
      if (wasPilot(family)) (family, TargetPlatform.android),
  ];
  final formerPilot = <(MemosFamily, TargetPlatform)>[
    for (final family in kMemosFamilies)
      if (wasPilot(family)) ...[
        (family, TargetPlatform.android),
        (family, TargetPlatform.windows),
      ],
  ];

  for (final (family, platform) in writable) {
    group('$family on ${platform.name}', () {
      setUp(() {
        debugDefaultTargetPlatformOverride = platform;
        expect(keepsGuardedMemoQueueRules(family.server), isFalse);
      });

      test('restoring a version queues one edit that sends the body it '
          'changes and nothing else', () async {
        final f = await _synced(family, visibility: 'PUBLIC', pinned: true);
        await f.edit(_uid, content: 'second body');
        expect(await f.sync(), isA<MemoSyncSuccess>());
        f.server.requests.clear();

        await f.timeline.restoreMemoVersion(await f.oldestVersion(_uid));

        final task = (await f.queued()).single;
        expect(task['type'], 'update_memo');
        final payload = jsonDecode(task['payload'] as String) as Map;
        expect(payload['content'], 'first body');
        expect(payload['content_changed'], true);
        expect(payload['visibility_changed'], false);
        expect(payload['pinned_changed'], false);
        await f.expectOneSettledMemo(
          'first body',
          visibility: 'PUBLIC',
          pinned: true,
        );
      });

      test('restoring a version also sends the audience the version '
          'changes', () async {
        final f = await _synced(family);
        await f.edit(_uid, content: 'second body', visibility: 'PUBLIC');
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.server.memos[_uid]!['visibility'], 'PUBLIC');

        await f.timeline.restoreMemoVersion(await f.oldestVersion(_uid));

        final payload =
            jsonDecode((await f.queued()).single['payload'] as String) as Map;
        expect(payload['content_changed'], true);
        expect(payload['visibility_changed'], true);
        expect(payload['pinned_changed'], false);
        await f.expectOneSettledMemo('first body');
      });

      test('restoring a version while an edit is still queued sends every '
          'field of the version, and the queued edit is not sent', () async {
        final f = await _synced(family);
        await f.edit(_uid, content: 'second body');
        expect(await f.sync(), isA<MemoSyncSuccess>());
        await f.edit(_uid, content: 'third body', visibility: 'PUBLIC');

        await f.timeline.restoreMemoVersion(await f.oldestVersion(_uid));

        final payload =
            jsonDecode((await f.queued()).single['payload'] as String) as Map;
        expect(payload['content_changed'], true);
        expect(payload['visibility_changed'], true);
        expect(payload['pinned_changed'], true);
        await f.expectOneSettledMemo('first body');
        expect([
          for (final write in f.server.writes) jsonEncode(write.body),
        ], everyElement(isNot(contains('third body'))));
      });

      test('restoring a version of a memo the server has not seen yet still '
          'creates the memo, with the restored body', () async {
        final f = await FamilySyncFixture.start(family);
        await f.createOffline('local-1', 'first body');
        await f.edit('local-1', content: 'second body');

        await f.timeline.restoreMemoVersion(await f.oldestVersion('local-1'));

        expect(await f.queuedTypes(), contains('create_memo'));
        await f.expectOneSettledMemo('first body');
      });

      test('a memo deleted in the app and on the server comes back from the '
          'recycle bin as a new memo on the server', () async {
        final f = await _synced(family);
        await f.deleteInApp(_uid);
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.server.memos, isEmpty);
        expect(await f.queued(), isEmpty);

        await f.timeline.restoreRecycleBinItem(await f.recycleItem(_uid));

        expect(await f.queuedTypes(), ['create_memo']);
        await f.expectOneSettledMemo('first body');
        // Where the release lets a client name a memo, it keeps its name.
        expect(
          f.server.memos.keys.single,
          family.namesMemosById ? isNot(_uid) : _uid,
        );
      });

      test('a memo the server deleted comes back from the recycle bin as a '
          'new memo on the server, and is not removed again', () async {
        final f = await _synced(family);
        final item = await f.deleteOnServerAndSync();

        await f.timeline.restoreRecycleBinItem(item);

        expect(await f.queuedTypes(), ['create_memo']);
        await f.expectOneSettledMemo('first body');
        expect(
          f.serverNames.single,
          family.namesMemosById ? isNot(_uid) : _uid,
        );
      });

      test('a memo restored before its delete was sent stays the one memo '
          'the server has', () async {
        final f = await _synced(family);
        await f.deleteInApp(_uid);
        expect(await f.queuedTypes(), ['delete_memo']);

        await f.timeline.restoreRecycleBinItem(await f.recycleItem(_uid));

        expect(await f.queuedTypes(), isNot(contains('delete_memo')));
        await f.expectOneSettledMemo('first body');
        expect(f.server.memos.keys.single, _uid);
      });

      test('a memo edited, deleted and restored before any of it was sent '
          'ends up on the server once, with the edit', () async {
        final f = await _synced(family);
        await f.edit(_uid, content: 'second body', visibility: 'PUBLIC');
        await f.deleteInApp(_uid);

        await f.timeline.restoreRecycleBinItem(await f.recycleItem(_uid));

        await f.expectOneSettledMemo('second body', visibility: 'PUBLIC');
        expect(f.server.memos.keys.single, _uid);
      });

      test('a memo written offline, deleted and restored before any of it '
          'was sent is created on the server', () async {
        final f = await FamilySyncFixture.start(family);
        await f.createOffline('local-1', 'first body');
        await f.deleteInApp('local-1');

        await f.timeline.restoreRecycleBinItem(await f.recycleItem('local-1'));

        await f.expectOneSettledMemo('first body');
      });

      test('a sync that picks up the first task of a restore sends it: the '
          'memo is no longer marked as deleted by then', () async {
        final f = await _synced(family);
        await f.deleteInApp(_uid);
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.server.memos, isEmpty);
        final timeline = MemoTimelineService(
          db: f.db,
          account: f.account,
          triggerSync: () async {},
          mutations: _SyncsOnFirstTask(f),
        );

        await timeline.restoreRecycleBinItem(await f.recycleItem(_uid));

        expect(f.onServer('first body'), hasLength(1));
        await f.expectOneSettledMemo('first body');
      });
    });
  }

  for (final (family, platform) in formerPilot) {
    group('$family on ${platform.name}, once a pilot', () {
      setUp(() => debugDefaultTargetPlatformOverride = platform);

      test('restoring from the recycle bin is available: the memo the '
          'server deleted is on the server again, once', () async {
        final f = await _synced(family);
        final item = await f.deleteOnServerAndSync();
        f.server.requests.clear();

        final outcome = await f.timeline.restoreRecycleBinItem(item);

        expect(outcome.restored, isTrue);
        expect(await f.queuedTypes(), ['create_memo']);
        expect((await f.local(_uid))?.content, 'first body');
        expect(await f.recycledMemos(), isEmpty);
        await f.expectOneSettledMemo('first body');
        expect(f.serverNames.single, _uid);
      });

      test('restoring a version is available: the server gets the body of '
          'the version', () async {
        final f = await _synced(family);
        await f.edit(_uid, content: 'second body');
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.onServer('second body'), hasLength(1));
        f.server.requests.clear();

        await f.timeline.restoreMemoVersion(await f.oldestVersion(_uid));

        expect(await f.queuedTypes(), ['update_memo']);
        expect((await f.local(_uid))?.content, 'first body');
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.server.writes.map((request) => request.method).toSet(), {
          'PATCH',
        });
        await f.expectOneSettledMemo('first body');
      });
    });
  }
}
