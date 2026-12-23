import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/db/update_memo_outbox_payload.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/models/memo_location.dart';
import 'package:memos_flutter_app/data/models/memo_version.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_controller.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_models.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// A memo's location is set, changed and cleared on 0.31 and on the
/// calendar (26.x) releases as on 0.30, through the sync queue, on Android
/// and on desktop. 0.30 is the control.

const _uid = 'memo101';
const _control = MemosFamily(MemoApiVersion.v030, '0.30.0');
const _families = <MemosFamily>[
  _control,
  MemosFamily(MemoApiVersion.v031, '0.31.0'),
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  kMemosFamily26111,
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];
const _platforms = [TargetPlatform.android, TargetPlatform.windows];

const _home = MemoLocation(
  placeholder: 'Home',
  latitude: 25.04,
  longitude: 121.56,
);
const _office = MemoLocation(
  placeholder: 'Office',
  latitude: 25.03,
  longitude: 121.52,
);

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

Future<FamilySyncFixture> _synced(
  MemosFamily family, {
  MemoLocation? location,
}) async {
  final f = await FamilySyncFixture.start(family);
  final memo = f.server.addMemo(_uid, content: 'first body');
  if (location != null) memo['location'] = location.toJson();
  f.server.addMemo('memo900', content: 'witness');
  expect(await f.sync(), isA<MemoSyncSuccess>());
  f.server.requests.clear();
  return f;
}

Set<String> _mask(RecordedRequest request) =>
    (request.query['updateMask'] ?? request.query['update_mask'] ?? '')
        .split(',')
        .where((field) => field.isNotEmpty)
        .toSet();

extension on FamilySyncFixture {
  Future<void> setLocation(String uid, MemoLocation? location) async {
    final draft = (await local(uid))!;
    await service.saveEditedMemo(
      existing: draft,
      uid: uid,
      content: draft.content,
      visibility: draft.visibility,
      pinned: draft.pinned,
      state: draft.state,
      createTime: draft.createTime,
      now: DateTime.utc(2026, 12, 1, 9),
      tags: const [],
      attachments: [for (final a in draft.attachments) a.toJson()],
      location: location,
      locationChanged: true,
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

  Future<void> createWithLocation(String uid, MemoLocation location) =>
      service.saveEditedMemo(
        existing: null,
        uid: uid,
        content: 'with a place',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTime: DateTime.utc(2026, 12, 1, 8),
        now: DateTime.utc(2026, 12, 1, 8),
        tags: const [],
        attachments: const [],
        location: location,
        locationChanged: true,
        relationCount: 0,
        hasPrimaryChanges: true,
        attachmentsToDelete: const [],
        includeRelations: false,
        relations: const [],
        shouldSyncAttachments: false,
        hasPendingAttachments: false,
        pendingAttachments: const [],
      );

  Future<void> expectSyncedWith(String uid, MemoLocation? location) async {
    expect(await db.listOutboxByMemoUid(uid), isEmpty);
    final memo = (await local(uid))!;
    expect(memo.syncState, SyncState.synced);
    expect(MemoLocation.sameValue(memo.location, location), isTrue);
    expect(server.memos[uid]?['location'], location?.toJson());
  }
}

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  _everywhere('setting a location sends it alone', (family) async {
    final f = await _synced(family);
    await f.setLocation(_uid, _home);
    expect(await f.sync(), isA<MemoSyncSuccess>());

    final patches = [
      for (final w in f.server.writes)
        if (w.method == 'PATCH') w,
    ];
    expect(patches, hasLength(1));
    expect(patches.single.path, '${family.prefix}/memos/$_uid');
    expect(_mask(patches.single), contains('location'));
    expect(_mask(patches.single), isNot(contains('content')));
    expect(_mask(patches.single), isNot(contains('visibility')));
    expect((patches.single.body as Map)['location'], _home.toJson());
    await f.expectSyncedWith(_uid, _home);
    // No read of the memo comes before the write where the queue records
    // what the user changed, as on 0.30. 0.31 on desktop keeps the guarded
    // rules, which compare the memo on the server before writing to it.
    final guarded =
        family.api == MemoApiVersion.v031 &&
        debugDefaultTargetPlatformOverride != TargetPlatform.android;
    expect(
      f.server.memoReads.where((r) => r.path.endsWith(_uid)),
      guarded ? isNotEmpty : isEmpty,
    );
  });

  _everywhere('changing a location replaces it', (family) async {
    final f = await _synced(family, location: _home);
    expect(
      MemoLocation.sameValue((await f.local(_uid))!.location, _home),
      isTrue,
    );
    await f.setLocation(_uid, _office);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.expectSyncedWith(_uid, _office);
  });

  _everywhere('clearing a location removes it on the server', (family) async {
    final f = await _synced(family, location: _home);
    await f.setLocation(_uid, null);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    final patch = f.server.writes.singleWhere((w) => w.method == 'PATCH');
    expect(_mask(patch), contains('location'));
    expect((patch.body as Map)['location'], isNull);
    await f.expectSyncedWith(_uid, null);
  });

  _everywhere('a new memo with a location is created with it', (family) async {
    final f = await _synced(family);
    await f.createWithLocation('new1', _home);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    final create = f.server.writes.firstWhere((w) => w.method == 'POST');
    expect((create.body as Map)['location'], _home.toJson());
    await f.expectSyncedWith('new1', _home);
  });

  _everywhere('restoring a version brings its location back', (family) async {
    final f = await _synced(family, location: _home);
    await f.setLocation(_uid, _office);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.expectSyncedWith(_uid, _office);

    final versions = await f.db.listMemoVersionsByUid(_uid, limit: 50);
    await f.timeline.restoreMemoVersion(MemoVersion.fromDb(versions.last));
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.expectSyncedWith(_uid, _home);
  });

  _everywhere('a memo with a location comes back from the recycle bin', (
    family,
  ) async {
    final f = await _synced(family, location: _home);
    await f.timeline.moveMemoToRecycleBin((await f.local(_uid))!);
    await f.db.deleteMemoAfterRecycleBinMove(
      memoUid: _uid,
      draftAttachmentNames: const [],
    );
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(f.server.memos, isNot(contains(_uid)));

    final row = (await f.recycledMemos()).singleWhere(
      (row) => row['memo_uid'] == _uid,
    );
    await f.timeline.restoreRecycleBinItem(RecycleBinItem.fromDb(row));
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.expectSyncedWith(_uid, _home);
  });

  // A task an earlier build held because it carried a location: it is not
  // sent unasked, and the user can send it now.
  _everywhere('a location task an earlier build held waits for the user, '
      'and a retry sends it', (family) async {
    final f = await _synced(family);
    await f.db.upsertMemo(
      uid: _uid,
      content: 'first body',
      visibility: 'PRIVATE',
      pinned: false,
      state: 'NORMAL',
      createTimeSec: 1773424800,
      updateTimeSec: 1773424900,
      tags: const [],
      attachments: const [],
      location: _home,
      syncState: 2,
    );
    final id = await f.db.enqueueOutbox(
      type: 'update_memo',
      payload: UpdateMemoOutboxPayload.build(
        uid: _uid,
        content: 'first body',
        visibility: 'PRIVATE',
        pinned: false,
        locationChanged: true,
        location: _home,
        includeLocationBaseline: true,
        updateTimeSec: 1773424900,
      ),
    );
    await f.db.markOutboxQuarantined(
      id,
      error: 'held',
      failureCode: AppDatabase.outboxFailureAndroidLocationWritePaused,
      failureKind: 'remote_conflict',
    );

    for (var i = 0; i < 2; i++) {
      if (i == 1) await f.restart();
      f.server.requests.clear();
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.server.writes, isEmpty);
    }

    final held = (await f.db.listOutboxByMemoUid(_uid)).single;
    await f.container
        .read(syncQueueControllerProvider)
        .retryItem(
          SyncQueueItem(
            id: held['id'] as int,
            type: 'update_memo',
            state: held['state'] as int,
            attempts: 0,
            createdAt: DateTime.utc(2026, 12, 1),
            preview: null,
            filename: null,
            lastError: held['last_error'] as String?,
            memoUid: _uid,
            attachmentUid: null,
            retryAt: null,
            failureCode: held['failure_code'] as String?,
          ),
        );
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.expectSyncedWith(_uid, _home);
    final patch = f.server.writes.singleWhere((w) => w.method == 'PATCH');
    expect(_mask(patch), contains('location'));
    expect(jsonEncode((patch.body as Map)['location']), jsonEncode(_home));
  });
}
