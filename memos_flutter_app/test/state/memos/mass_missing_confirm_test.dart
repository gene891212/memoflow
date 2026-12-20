import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';
import 'package:memos_flutter_app/state/memos/mass_missing_check.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// When so much of the library is missing on the server that a sync moves
/// nothing, the user may say that those memos really were deleted. The app
/// then checks again with the server, says how many memos would move, and
/// moves exactly those once the user confirms, to the recycle bin a memo the
/// server deleted always goes to. Nothing moves without the user, and a
/// server whose answers cannot be trusted is never offered.

const _v024 = MemosFamily(MemoApiVersion.v024, '0.24.0');
const _families = <MemosFamily>[_v024, ...kMemosFamilies];

List<TargetPlatform> _platformsOf(MemosFamily family) =>
    family.api.index >= MemoApiVersion.v031.index
    ? const [TargetPlatform.android, TargetPlatform.windows]
    : const [TargetPlatform.windows];

List<SyncNotice> _noticesOf(MemoSyncResult result) => switch (result) {
  MemoSyncSuccess(:final notices) => notices,
  MemoSyncSuccessWithAttention(:final notices) => notices,
  _ => fail('the sync did not succeed: $result'),
};

Future<MassMissingCheck> _check(FamilySyncFixture f) =>
    HttpOverrides.runWithHttpOverrides(
      f.controller.checkMassMissingDeletes,
      RealHttp(),
    );

Future<MassMissingCheck> _confirm(
  FamilySyncFixture f,
  MassMissingReview review,
) => HttpOverrides.runWithHttpOverrides(
  () => f.controller.confirmMassMissingDeletes(review),
  RealHttp(),
);

MassMissingReview _reviewOf(MassMissingCheck check, {bool changed = false}) {
  expect(check, isA<MassMissingReady>());
  final ready = check as MassMissingReady;
  expect(ready.changed, changed, reason: 'whether the list changed');
  return ready.review;
}

Future<FamilySyncFixture> _synced(
  MemosFamily family,
  Iterable<String> uids, {
  String visibility = 'PRIVATE',
}) async {
  final f = await FamilySyncFixture.start(family);
  for (final uid in uids) {
    f.server.addMemo(uid, content: 'body of $uid', visibility: visibility);
  }
  expect(_noticesOf(await f.sync()), isEmpty);
  for (final uid in uids) {
    expect((await f.local(uid))?.content, 'body of $uid');
  }
  f.server.requests.clear();
  return f;
}

const _held = SyncNotice.remoteDeletesHeldMassMissing;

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

        test('the notice offers to confirm; checking says how many would '
            'move and moves none; confirming moves exactly those to the '
            'recycle bin', () async {
          final f = await _synced(family, five);
          final gone = five.take(4).toList();
          gone.forEach(f.server.deleteOnServer);

          expect(_noticesOf(await f.sync()), const [
            SyncNotice(code: _held, count: 4, canConfirm: true),
          ]);
          // The sync itself read no memo and moved none, as before.
          expect(f.takeMemoReads(), isEmpty);
          expect(await f.recycledMemos(), isEmpty);

          final review = _reviewOf(await _check(f));
          expect(review.count, 4);
          expect(review.memoUids.toSet(), gone.toSet());
          for (final uid in five) {
            expect(await f.local(uid), isNotNull, reason: uid);
          }
          expect(await f.recycledMemos(), isEmpty);

          final done = await _confirm(f, review);

          expect(done, isA<MassMissingMoved>());
          expect((done as MassMissingMoved).moved, 4);
          for (final uid in gone) {
            expect(await f.local(uid), isNull, reason: uid);
            expect(
              ((await f.recycled(uid))?['memo'] as Map?)?['content'],
              'body of $uid',
            );
          }
          expect((await f.local('105'))?.content, 'body of 105');
          expect(await f.recycledMemos(), hasLength(4));
          for (final row in await f.recycledMemos()) {
            expect(row['expire_time'], RecycleBinItem.noExpiryMs);
          }
          expect(f.server.writes, isEmpty);

          // Later syncs leave it as it is.
          expect(_noticesOf(await f.sync()), isEmpty);
          expect(await f.recycledMemos(), hasLength(4));
        });

        test('only memos that read as not found, and have nothing queued, '
            'are counted and moved', () async {
          final f = await _synced(family, [...five, '106']);
          for (final uid in ['101', '102', '103']) {
            f.server.deleteOnServer(uid);
          }
          // Still on the server, though no list returns it.
          f.server.hiddenFromLists.add('104');
          // Edited here, and deleted on the server.
          await f.db.upsertMemo(
            uid: '105',
            content: 'edited offline',
            visibility: 'PRIVATE',
            pinned: false,
            state: 'NORMAL',
            createTimeSec: 1773424800,
            updateTimeSec: 1773424900,
            tags: const [],
            attachments: const [],
            location: null,
            syncState: 1,
          );
          final id = await f.db.enqueueOutbox(
            type: 'update_memo',
            payload: {'uid': '105', 'content': 'edited offline'},
          );
          await f.db.markOutboxQuarantined(
            id,
            error: 'fixture hold',
            failureCode: 'remote_missing_memo',
            failureKind: 'fatal_immediate',
          );
          f.server.deleteOnServer('105');
          expect(_noticesOf(await f.sync()), const [
            SyncNotice(code: _held, count: 4, canConfirm: true),
          ]);

          final review = _reviewOf(await _check(f));
          expect(review.memoUids.toSet(), {'101', '102', '103'});

          final done = await _confirm(f, review);

          expect((done as MassMissingMoved).moved, 3);
          for (final uid in ['101', '102', '103']) {
            expect(await f.local(uid), isNull, reason: uid);
          }
          expect((await f.local('104'))?.content, 'body of 104');
          expect((await f.local('105'))?.content, 'edited offline');
          expect((await f.local('106'))?.content, 'body of 106');
          expect(await f.db.listOutboxByMemoUid('105'), hasLength(1));
          expect(await f.recycledMemos(), hasLength(3));
          expect(f.server.writes, isEmpty);
        });

        test('a list that changed since the check is checked again, and '
            'the new count is shown instead of acting', () async {
          final f = await _synced(family, [...five, '106', '107']);
          final gone = five.take(4).toList();
          gone.forEach(f.server.deleteOnServer);
          await f.sync();
          final first = _reviewOf(await _check(f));
          expect(first.count, 4);

          // One came back (restored from a backup), and another went.
          f.server.addMemo('101', content: 'body of 101');
          f.server
            ..deleteOnServer('105')
            ..deleteOnServer('106');

          final again = await _confirm(f, first);

          final second = _reviewOf(again, changed: true);
          expect(second.memoUids.toSet(), {'102', '103', '104', '105', '106'});
          for (final uid in [...five, '106', '107']) {
            expect(await f.local(uid), isNotNull, reason: uid);
          }
          expect(await f.recycledMemos(), isEmpty);

          final done = await _confirm(f, second);

          expect((done as MassMissingMoved).moved, 5);
          expect((await f.local('101'))?.content, 'body of 101');
          expect((await f.local('107'))?.content, 'body of 107');
          expect(await f.recycledMemos(), hasLength(5));
        });

        test('a review from before the app restarted is checked again, not '
            'acted on', () async {
          final f = await _synced(family, five);
          five.take(4).forEach(f.server.deleteOnServer);
          await f.sync();
          final review = _reviewOf(await _check(f));

          await f.restart();
          final again = await _confirm(f, review);

          expect(_reviewOf(again, changed: true).count, 4);
          expect(await f.recycledMemos(), isEmpty);
        });

        test('a library that is no longer mostly missing needs no '
            'confirmation: the sync moves what it moves on its own', () async {
          final f = await _synced(family, five);
          five.take(4).forEach(f.server.deleteOnServer);
          await f.sync();
          for (final uid in ['102', '103', '104']) {
            f.server.addMemo(uid, content: 'body of $uid');
          }

          final check = await _check(f);

          expect(check, isA<MassMissingNoLongerHeld>());
          expect((check as MassMissingNoLongerHeld).moved, 1);
          expect(await f.local('101'), isNull);
          expect(await f.recycledMemos(), hasLength(1));
        });

        test('a session the server no longer accepts is never offered, and '
            'checking moves nothing', () async {
          final f = await _synced(family, five);
          f.server.anonymous = true;

          final result = await f.sync();
          if (result is! MemoSyncFailure) {
            expect(_noticesOf(result), const [
              SyncNotice(code: _held, count: 5),
            ]);
          }

          final check = await _check(f);

          expect(check, isNot(isA<MassMissingReady>()));
          expect(check, isNot(isA<MassMissingMoved>()));
          expect(await f.recycledMemos(), isEmpty);
          for (final uid in five) {
            expect(await f.local(uid), isNotNull, reason: uid);
          }
          expect(f.server.writes, isEmpty);
        });

        test('an empty list is never offered, and checking moves '
            'nothing', () async {
          final f = await _synced(family, five);
          five.forEach(f.server.deleteOnServer);

          expect(_noticesOf(await f.sync()), const [
            SyncNotice(code: _held, count: 5),
          ]);

          expect(await _check(f), isA<MassMissingUnconfirmed>());
          expect(await f.recycledMemos(), isEmpty);
          for (final uid in five) {
            expect(await f.local(uid), isNotNull, reason: uid);
          }
          expect(f.takeMemoReads(), isEmpty);
        });

        test('a session that stops being accepted between the check and the '
            'confirmation moves nothing', () async {
          final f = await _synced(family, five);
          five.take(4).forEach(f.server.deleteOnServer);
          await f.sync();
          final review = _reviewOf(await _check(f));
          f.server.requests.clear();

          // The token is refused part way through the reads of the
          // confirmation.
          f.server.tokenDropsAfter = 6;
          final done = await _confirm(f, review);

          expect(done, isNot(isA<MassMissingMoved>()));
          expect(await f.recycledMemos(), isEmpty);
          for (final uid in five) {
            expect(await f.local(uid), isNotNull, reason: uid);
          }
        });

        test('signed in as someone else, nothing is offered or '
            'moved', () async {
          final f = await _synced(family, five);
          five.take(4).forEach(f.server.deleteOnServer);
          f.server.viewerId = kOtherId;

          final result = await f.sync();
          if (result is! MemoSyncFailure) {
            for (final notice in _noticesOf(result)) {
              expect(notice.canConfirm, isFalse);
            }
          }

          final check = await _check(f);
          expect(check, isNot(isA<MassMissingReady>()));
          expect(await f.recycledMemos(), isEmpty);
          for (final uid in five) {
            expect(await f.local(uid), isNotNull, reason: uid);
          }
        });
      });
    }
  }

  test('a notice keeps whether it may be confirmed through JSON', () {
    const offered = SyncNotice(code: _held, count: 4, canConfirm: true);
    const plain = SyncNotice(code: _held, count: 4);

    expect(SyncNotice.fromJson(offered.toJson()), offered);
    expect(SyncNotice.fromJson(plain.toJson()), plain);
    expect(offered, isNot(plain));
    // A notice written before the action existed is not offered.
    expect(plain.toJson().containsKey('canConfirm'), isFalse);
  });
}
