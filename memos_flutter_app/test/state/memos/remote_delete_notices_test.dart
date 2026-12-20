import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// What a sync tells the user about memos the server deleted, and what
/// bringing one back from the recycle bin tells them and guarantees.

const _v024 = MemosFamily(MemoApiVersion.v024, '0.24.0');
const _families = <MemosFamily>[_v024, ...kMemosFamilies];

/// 0.31 and the calendar releases differ by platform (location changes
/// are held back on Android): they run on both.
List<TargetPlatform> _platformsOf(MemosFamily family) =>
    family.api.index >= MemoApiVersion.v031.index
    ? const [TargetPlatform.android, TargetPlatform.windows]
    : const [TargetPlatform.windows];

List<SyncNotice> _noticesOf(MemoSyncResult result) => switch (result) {
  MemoSyncSuccess(:final notices) => notices,
  MemoSyncSuccessWithAttention(:final notices) => notices,
  _ => fail('the sync did not succeed: $result'),
};

Future<FamilySyncFixture> _synced(
  MemosFamily family,
  Iterable<String> uids,
) async {
  final f = await FamilySyncFixture.start(family);
  for (final uid in uids) {
    f.server.addMemo(uid, content: 'body of $uid');
  }
  expect(_noticesOf(await f.sync()), isEmpty);
  for (final uid in uids) {
    expect((await f.local(uid))?.content, 'body of $uid');
  }
  f.server.requests.clear();
  return f;
}

Future<RecycleBinItem> _entryOf(FamilySyncFixture f, String uid) async {
  for (final row in await f.recycledMemos()) {
    if (row['memo_uid'] == uid) return RecycleBinItem.fromDb(row);
  }
  fail('no recycle-bin entry of $uid');
}

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  const five = ['101', '102', '103', '104', '105'];

  for (final family in _families) {
    for (final platform in _platformsOf(family)) {
      final where = _platformsOf(family).length == 1
          ? '$family'
          : '$family $platform';
      group(where, () {
        setUp(() => debugDefaultTargetPlatformOverride = platform);

        test('the sync that moves memos the server deleted says how many, '
            'and later syncs say nothing', () async {
          final f = await _synced(family, five);
          f.server
            ..deleteOnServer('101')
            ..deleteOnServer('102');

          expect(_noticesOf(await f.sync()), const [
            SyncNotice(code: SyncNotice.remoteDeletesRecycled, count: 2),
          ]);
          expect(await f.recycledMemos(), hasLength(2));

          expect(_noticesOf(await f.sync()), isEmpty);
          expect(f.server.writes, isEmpty);
        });

        test('when much of the library is missing the sync says that nothing '
            'was removed: once, and again only after the library was '
            'whole', () async {
          final f = await _synced(family, five);
          final gone = five.take(4).toList();
          gone.forEach(f.server.deleteOnServer);

          expect(_noticesOf(await f.sync()), const [
            SyncNotice(code: SyncNotice.remoteDeletesHeldMassMissing, count: 4),
          ]);
          expect(await f.recycledMemos(), isEmpty);
          for (final uid in five) {
            expect(await f.local(uid), isNotNull);
          }
          expect(f.takeMemoReads(), isEmpty);

          expect(_noticesOf(await f.sync()), isEmpty);
          expect(await f.recycledMemos(), isEmpty);

          for (final uid in gone) {
            f.server.addMemo(uid, content: 'body of $uid');
          }
          expect(_noticesOf(await f.sync()), isEmpty);
          gone.forEach(f.server.deleteOnServer);
          expect(_noticesOf(await f.sync()), const [
            SyncNotice(code: SyncNotice.remoteDeletesHeldMassMissing, count: 4),
          ]);
          expect(await f.recycledMemos(), isEmpty);
          expect(f.server.writes, isEmpty);
        });

        test('a sync that could not tell whose session it is moves nothing '
            'and says nothing', () async {
          final f = await FamilySyncFixture.start(family);
          f.server.addMemo('101', content: 'body of 101');
          for (final uid in five.skip(1)) {
            f.server.addMemo(
              uid,
              content: 'body of $uid',
              visibility: 'PUBLIC',
            );
          }
          expect(_noticesOf(await f.sync()), isEmpty);
          f.server.deleteOnServer('101');
          // The server stopped accepting the token: it answers as it does a
          // visitor, who is shown the public memos.
          f.server.anonymous = true;

          final result = await f.sync();

          if (result is! MemoSyncFailure) {
            expect(_noticesOf(result), isEmpty);
          }
          expect(await f.recycledMemos(), isEmpty);
          expect(await f.local('101'), isNotNull);
        });

        test('a session the server no longer accepts, which hides the whole '
            'library, is told as a library that is missing', () async {
          final f = await _synced(family, five);
          f.server.anonymous = true;

          final result = await f.sync();

          if (result is! MemoSyncFailure) {
            expect(_noticesOf(result), const [
              SyncNotice(
                code: SyncNotice.remoteDeletesHeldMassMissing,
                count: 5,
              ),
            ]);
          }
          expect(await f.recycledMemos(), isEmpty);
          for (final uid in five) {
            expect(await f.local(uid), isNotNull);
          }
        });
      });
    }
  }

  // Restoring is available on every family. 0.31 and the calendar releases
  // were a pilot that kept it blocked on Android: they run there too.
  final restorable = <(MemosFamily, TargetPlatform)>[
    for (final family in _families) (family, TargetPlatform.windows),
    for (final family in _families)
      if (family.api.index >= MemoApiVersion.v031.index)
        (family, TargetPlatform.android),
  ];
  for (final (family, platform) in restorable) {
    group('$family on ${platform.name}', () {
      setUp(() => debugDefaultTargetPlatformOverride = platform);

      test('restoring a memo whose attachment files can no longer be '
          'obtained names them, and brings the memo back without '
          'them', () async {
        final f = await FamilySyncFixture.start(family);
        f.server
          ..addMemo('101', content: 'kept')
          ..addMemo('102', content: 'had a file')
          ..addMemo('103', content: 'kept too')
          ..addAttachment('attachments/gone', memo: '102');
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect((await f.local('102'))?.attachments, hasLength(1));
        f.server.deleteOnServer('102');
        expect(await f.sync(), isA<MemoSyncSuccess>());
        final entry = await _entryOf(f, '102');

        if (family.calendar) {
          // Attachment changes are not sent to the calendar releases yet:
          // an entry with files stays in the recycle bin, whole.
          await expectLater(
            f.timeline.restoreRecycleBinItem(entry),
            throwsA(
              isA<MemoWriteNotAvailableError>().having(
                (error) => error.write,
                'write',
                MemoWriteNotAvailable.attachments,
              ),
            ),
          );
          expect(await f.local('102'), isNull);
          expect(await f.recycledMemos(), hasLength(1));
          expect(await f.db.listOutboxByMemoUid('102'), isEmpty);
          return;
        }
        final outcome = await f.timeline.restoreRecycleBinItem(entry);

        expect(outcome.missingAttachments, ['a.txt']);
        final restored = await f.local('102');
        expect(restored?.content, 'had a file');
        expect(restored?.attachments, isEmpty);
        expect(await f.recycledMemos(), isEmpty);
      });

      test('restoring a memo that had no attachments names none', () async {
        final f = await _synced(family, ['101', '102', '103']);
        f.server.deleteOnServer('102');
        expect(await f.sync(), isA<MemoSyncSuccess>());

        final outcome = await f.timeline.restoreRecycleBinItem(
          await _entryOf(f, '102'),
        );

        expect(outcome.missingAttachments, isEmpty);
        expect((await f.local('102'))?.content, 'body of 102');
      });

      test('a restore that cannot queue its tasks changes nothing: the memo '
          'stays in the recycle bin and stays deleted', () async {
        final f = await _synced(family, ['101', '102', '103']);
        final memo = (await f.local('102'))!;
        await f.timeline.moveMemoToRecycleBin(memo);
        await f.db.deleteMemoAfterRecycleBinMove(
          memoUid: '102',
          draftAttachmentNames: const [],
        );
        final entry = await _entryOf(f, '102');
        final queuedBefore = await f.db.listOutboxByMemoUid('102');
        expect(queuedBefore, isNotEmpty);
        expect(await f.db.listMemoDeleteMarkerUids(), contains('102'));

        await expectLater(
          f.db.restoreMemoFromRecycleBin(
            recycleBinItemId: entry.id,
            entryMemoUid: entry.memoUid,
            replacesLocalMemo: false,
            uid: '102',
            content: memo.content,
            visibility: memo.visibility,
            pinned: memo.pinned,
            state: memo.state,
            createTimeSec: memo.createTime.millisecondsSinceEpoch ~/ 1000,
            updateTimeSec: memo.updateTime.millisecondsSinceEpoch ~/ 1000,
            tags: const [],
            attachments: const [],
            location: null,
            syncState: 1,
            outboxItems: [
              {
                'type': 'update_memo',
                // Cannot be written: the last step of the restore fails.
                'payload': {'uid': '102', 'content': Object()},
              },
            ],
          ),
          throwsA(anything),
        );

        expect(await f.local('102'), isNull);
        expect((await _entryOf(f, '102')).id, entry.id);
        expect(await f.db.listMemoDeleteMarkerUids(), contains('102'));
        expect(
          [for (final row in await f.db.listOutboxByMemoUid('102')) row['id']],
          [for (final row in queuedBefore) row['id']],
        );
      });
    });
  }
}
