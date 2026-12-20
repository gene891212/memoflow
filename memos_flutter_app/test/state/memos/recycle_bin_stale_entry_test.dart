import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// A screen may still hold a recycle-bin entry that sync has meanwhile taken
/// out of the bin, or given another name. Acting on such an entry changes
/// nothing: no memo is overwritten, nothing is queued, nothing is orphaned.

const _v023 = MemosFamily(MemoApiVersion.v023, '0.23.0');
const _v030 = MemosFamily(MemoApiVersion.v030, '0.30.0');

/// When the memos of [_synced] were written, and another time.
const _sameTime = '2026-03-13T18:00:00Z';
const _otherTime = '2026-06-01T10:00:00Z';

/// Five private memos, the same on the server and on the device.
Future<FamilySyncFixture> _synced(MemosFamily family) async {
  final f = await FamilySyncFixture.start(family);
  for (final uid in ['101', '102', '103', '104', '105']) {
    f.server.addMemo(uid, content: 'body of $uid', time: _sameTime);
  }
  expect(await f.sync(), isA<MemoSyncSuccess>());
  f.server.requests.clear();
  return f;
}

Future<List<String>> _bin(FamilySyncFixture f) async => [
  for (final row in await f.recycledMemos()) row['memo_uid'] as String,
];

Future<List<String>> _queued(FamilySyncFixture f, String uid) async => [
  for (final row in await f.db.listOutboxByMemoUid(uid)) row['type'] as String,
];

Map<String, Object?> _onServer(FamilySyncFixture f) => {
  for (final memo in f.server.memos.values)
    memo['uid'] as String: memo['content'],
};

Future<int> _versions(FamilySyncFixture f) async =>
    (await (await f.db.db).query('memo_versions')).length;

/// The server deleted 102, and a sync moved it to the recycle bin: the entry
/// as a screen opened now holds it.
Future<RecycleBinItem> _entryOfDeleted102(FamilySyncFixture f) async {
  f.server.deleteOnServer('102');
  expect(await f.sync(), isA<MemoSyncSuccess>());
  expect(await f.local('102'), isNull);
  return RecycleBinItem.fromDb((await f.recycledMemos()).single);
}

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);

  test('0.30.0: restoring an entry sync has meanwhile taken out of the bin '
      'leaves the memo as the server has it', () async {
    final f = await _synced(_v030);
    final stale = await _entryOfDeleted102(f);
    // The same memo is back on the server, edited meanwhile.
    f.server.addMemo('102', content: 'newer on the server', time: _sameTime);
    f.now = f.now.add(const Duration(days: 1));
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect((await f.local('102'))?.content, 'newer on the server');
    expect(await _bin(f), isEmpty);
    f.server.requests.clear();

    final outcome = await f.timeline.restoreRecycleBinItem(stale);

    expect(outcome.restored, isFalse);
    expect((await f.local('102'))?.content, 'newer on the server');
    expect(await _queued(f, '102'), isEmpty);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(_onServer(f)['102'], 'newer on the server');
    expect(f.server.writes, isEmpty);
  });

  test('0.23.0: restoring an entry whose number the server has meanwhile '
      'given to another memo overwrites neither memo', () async {
    final f = await _synced(_v023);
    final stale = await _entryOfDeleted102(f);
    f.server.addMemo('102', content: 'another memo', time: _otherTime);
    f.now = f.now.add(const Duration(days: 1));
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect((await f.local('102'))?.content, 'another memo');
    final renamed = (await _bin(f)).single;
    expect(renamed, isNot('102'));
    f.server.requests.clear();

    final outcome = await f.timeline.restoreRecycleBinItem(stale);

    expect(outcome.restored, isFalse);
    expect((await f.local('102'))?.content, 'another memo');
    expect(await _queued(f, '102'), isEmpty);
    // The memo the server deleted is still in the bin, whole.
    expect(await _bin(f), [renamed]);
    final kept = RecycleBinItem.fromDb((await f.recycledMemos()).single);
    expect((kept.payload['memo'] as Map)['content'], 'body of 102');
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(_onServer(f)['102'], 'another memo');
    expect(f.server.writes, isEmpty);

    // The entry as the bin shows it now can still be restored.
    final again = await f.timeline.restoreRecycleBinItem(kept);
    expect(again.restored, isTrue);
    expect((await f.local(renamed))?.content, 'body of 102');
    expect((await f.local('102'))?.content, 'another memo');
  });

  test('0.30.0: restoring the same entry twice restores it once', () async {
    final f = await _synced(_v030);
    final entry = await _entryOfDeleted102(f);

    final first = await f.timeline.restoreRecycleBinItem(entry);
    final queued = await _queued(f, '102');
    final second = await f.timeline.restoreRecycleBinItem(entry);

    expect(first.restored, isTrue);
    expect(second.restored, isFalse);
    expect(queued, ['create_memo']);
    expect(await _queued(f, '102'), queued);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(_onServer(f)['102'], 'body of 102');
    final local = await f.local('102');
    expect(local?.content, 'body of 102');
    expect(local?.syncState.index, 0);
    expect(await _bin(f), isEmpty);
  });

  test('0.30.0: two restores of the same entry at once restore it '
      'once', () async {
    final f = await _synced(_v030);
    final entry = await _entryOfDeleted102(f);

    final outcomes = await Future.wait([
      f.timeline.restoreRecycleBinItem(entry),
      f.timeline.restoreRecycleBinItem(entry),
    ]);

    expect([
      for (final outcome in outcomes) outcome.restored,
    ], unorderedEquals([true, false]));
    expect(await _queued(f, '102'), ['create_memo']);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(_onServer(f)['102'], 'body of 102');
    expect((await f.local('102'))?.syncState.index, 0);
    expect(await _bin(f), isEmpty);
  });

  for (final sameMemo in const [false, true]) {
    test('0.30.0: an entry is restored over a memo the device holds under '
        'its name only when that is the memo the entry was made from '
        '(${sameMemo ? 'it is' : 'it is not'})', () async {
      final f = await _synced(_v030);
      final entry = await _entryOfDeleted102(f);
      final madeAt = (entry.payload['memo'] as Map)['create_time'] as int;
      // However it came to be there.
      await f.db.upsertMemo(
        uid: '102',
        content: 'on the device',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: sameMemo ? madeAt : madeAt + 3600,
        updateTimeSec: madeAt + 3600,
        tags: const [],
        attachments: const [],
        location: null,
        syncState: 0,
      );

      final outcome = await f.timeline.restoreRecycleBinItem(entry);

      expect(outcome.restored, sameMemo);
      expect(
        (await f.local('102'))?.content,
        sameMemo ? 'body of 102' : 'on the device',
      );
      expect(await _queued(f, '102'), sameMemo ? isNotEmpty : isEmpty);
      expect(await _bin(f), sameMemo ? isEmpty : ['102']);
    });
  }

  for (final family in const [_v023, _v030]) {
    test('${family.server}: deleting for good an entry that has meanwhile '
        'been given another name changes nothing, and leaves no history '
        'without its entry', () async {
      final f = await _synced(family);
      await f.db.insertMemoVersion(
        memoUid: '102',
        snapshotTime: 1700000000000,
        summary: 'older',
        payloadJson: jsonEncode({
          'schema': 1,
          'memo': {'uid': '102', 'content': 'older'},
        }),
      );
      final stale = await _entryOfDeleted102(f);
      f.server.addMemo('102', content: 'another memo', time: _otherTime);
      f.now = f.now.add(const Duration(days: 1));
      expect(await f.sync(), isA<MemoSyncSuccess>());
      final renamed = (await _bin(f)).single;
      expect(renamed, isNot('102'));

      final deleted = await f.timeline.deleteRecycleBinItem(stale);

      expect(deleted, isFalse);
      expect(await _bin(f), [renamed]);
      expect([
        for (final row in await f.db.listMemoVersionsByUid(renamed)) row['id'],
      ], hasLength(1));
      expect((await f.local('102'))?.content, 'another memo');

      // The entry as the bin shows it now goes, with its history.
      final current = RecycleBinItem.fromDb((await f.recycledMemos()).single);
      expect(await f.timeline.deleteRecycleBinItem(current), isTrue);
      expect(await _bin(f), isEmpty);
      expect(await _versions(f), 0);
    });
  }
}
