import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// Answers 0.31 and the calendar (26.x) releases give that the releases
/// before them do not, and what the app does with each: a delete refused
/// because the memo's Space takes no writes, a delete answered "memo
/// changed or no longer exists", and a create refused by the write limit.
///
/// In none of them is anything lost: what the user deleted stays in the
/// recycle bin, what the user wrote stays on the device, and nothing is
/// sent again unasked that the server refused for good.

const _families = <MemosFamily>[
  MemosFamily(MemoApiVersion.v031, '0.31.0'),
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  kMemosFamily26111,
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];
const _platforms = [TargetPlatform.android, TargetPlatform.windows];
const _uid = 'memo101';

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

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  Future<FamilySyncFixture> deletedInApp(MemosFamily family) async {
    final f = await FamilySyncFixture.start(family);
    f.server.addMemo(_uid, content: 'first body');
    f.server.addMemo('memo900', content: 'witness');
    expect(await f.sync(), isA<MemoSyncSuccess>());
    return f;
  }

  Future<void> deleteInApp(FamilySyncFixture f) async {
    await f.timeline.moveMemoToRecycleBin((await f.local(_uid))!);
    await f.db.deleteMemoAfterRecycleBinMove(
      memoUid: _uid,
      draftAttachmentNames: const [],
    );
    f.server.requests.clear();
  }

  /// The delete was asked once and is held under [code]; the server still
  /// has the memo; the device has it in the recycle bin, not in the list;
  /// another sync and a restart send nothing more.
  Future<void> expectDeleteHeld(FamilySyncFixture f, String code) async {
    expect([for (final write in f.server.writes) write.method], ['DELETE']);
    for (var i = 0; i < 3; i++) {
      final task = (await f.db.listOutboxByMemoUid(_uid)).single;
      expect(task['type'], 'delete_memo');
      expect(task['state'], AppDatabase.outboxStateQuarantined);
      expect(task['failure_code'], code);
      expect(f.server.memos[_uid]?['content'], 'first body');
      expect(await f.local(_uid), isNull);
      expect(
        [
          for (final row in await f.recycledMemos())
            if (row['memo_uid'] == _uid) row['summary'],
        ],
        ['first body'],
      );
      // The memo is not taken in again while its delete is owed.
      expect(
        await f.db.getMemoDeleteTombstoneState(_uid),
        AppDatabase.memoDeleteTombstoneStatePendingRemoteDelete,
      );
      if (i == 1) await f.restart();
      f.server.requests.clear();
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.server.writes, isEmpty);
    }
  }

  for (final refusal in const ['not_member', 'not_writable']) {
    _everywhere('a delete the memo\'s Space refuses is held, and the memo is '
        'in the recycle bin ($refusal)', (family) async {
      final f = await deletedInApp(family);
      f.server.memos[_uid]!['space'] = 'spaces/team';
      f.server.spaceWrites = refusal;
      await deleteInApp(f);

      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());

      await expectDeleteHeld(f, AppDatabase.outboxFailureSpaceWriteDenied);
    });
  }

  _everywhere('a delete answered "memo changed or no longer exists" is held, '
      'and the memo is in the recycle bin', (family) async {
    final f = await deletedInApp(family);
    f.server.changedOnDelete.add(_uid);
    await deleteInApp(f);

    expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());

    await expectDeleteHeld(f, 'http_client_fatal');
  });

  _everywhere('creates the write limit refuses wait and are sent later, '
      'each once', (family) async {
    final f = await FamilySyncFixture.start(family);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    const uids = ['memo201', 'memo202', 'memo203', 'memo204'];
    for (final (i, uid) in uids.indexed) {
      await f.service.createQuickInputMemo(
        uid: uid,
        content: 'note $uid',
        visibility: 'PRIVATE',
        nowSec: 1700000000 + i,
        tags: const [],
      );
    }
    f.server.createsBeforeRateLimit = 2;
    f.server.requests.clear();

    // Two are taken; the third is refused with 429, and the queue stops
    // there instead of asking for the fourth.
    expect(await f.sync(), isA<MemoSyncFailure>());
    expect(
      [for (final write in f.server.writes) write.method],
      ['POST', 'POST', 'POST'],
    );
    expect(f.server.memos.keys, ['memo201', 'memo202']);
    final waiting = await (await f.db.db).query('outbox', orderBy: 'id ASC');
    // It waits to be sent again; it is not held for the user.
    expect(
      [for (final task in waiting) task['state']],
      [AppDatabase.outboxStateRetry, AppDatabase.outboxStatePending],
    );
    expect(waiting.first['retry_at'], isNotNull);
    for (final uid in uids.skip(2)) {
      expect((await f.local(uid))?.content, 'note $uid');
    }

    // The limit is over and the wait has passed: the rest are created,
    // and none a second time.
    f.server.createsBeforeRateLimit = null;
    await (await f.db.db).update('outbox', {'retry_at': 0});
    f.server.requests.clear();
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(
      [for (final write in f.server.writes) write.query['memoId']],
      ['memo203', 'memo204'],
    );
    expect(f.server.memos.keys, uids);
    for (final uid in uids) {
      expect(f.server.memos[uid]?['content'], 'note $uid');
      expect(await f.db.listOutboxByMemoUid(uid), isEmpty);
    }
  });
}
