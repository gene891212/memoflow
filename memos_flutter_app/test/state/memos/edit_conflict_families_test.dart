import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// Two devices, one account (phase 7d, scenario 2b). Device B edits a memo's
/// text while it is offline; device A edits the same text on the server in
/// the meantime; B comes back. B's queued edit must not silently replace the
/// newer text: the server keeps A's text, and B's text is kept as a copy of
/// the memo, as a pull keeps a local edit the server overtook. When nothing
/// changed on the server, the edit is sent as before, after one read.

const _families = <MemosFamily>[
  // The control: the same queue rules as 0.21 to 0.29.
  MemosFamily(MemoApiVersion.v030, '0.30.0'),
  MemosFamily(MemoApiVersion.v031, '0.31.0'),
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  MemosFamily(MemoApiVersion.v26113, '26.11.1'),
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];

const _uid = 'memo101';
final _offlineEdit = DateTime.utc(2026, 3, 13, 18, 30);
const _laterOnA = '2026-03-13T19:00:00Z';

Future<void> _edit(FamilySyncFixture f, String content, DateTime now) async {
  final existing = (await f.local(_uid))!;
  await f.service.saveEditedMemo(
    existing: existing,
    uid: _uid,
    content: content,
    visibility: existing.visibility,
    pinned: existing.pinned,
    state: existing.state,
    createTime: existing.createTime,
    now: now,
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
}

/// Device A writes [content] at [time], as the server records an edit.
void _writeOnA(FamilySyncFixture f, String content, {String time = _laterOnA}) {
  f.server.memos[_uid]!
    ..['content'] = content
    ..['updateTime'] = time;
}

Future<List<LocalMemo>> _localMemos(FamilySyncFixture f) async => [
  for (final row in await f.db.listMemos(limit: 50)) LocalMemo.fromDb(row),
];

List<RecordedRequest> _contentWrites(FamilySyncFixture f) => [
  for (final r in f.server.requests)
    if (r.method == 'PATCH' &&
        r.path.endsWith('/memos/$_uid') &&
        '${r.query['updateMask'] ?? r.query['update_mask']}'.contains(
          'content',
        ))
      r,
];

Future<FamilySyncFixture> _syncedDevice(
  MemosFamily family,
  TargetPlatform platform,
) async {
  debugDefaultTargetPlatformOverride = platform;
  final f = await FamilySyncFixture.start(family);
  f.server.addMemo(_uid, content: 'edit1', time: '2026-03-13T18:00:00Z');
  await f.sync();
  expect((await f.local(_uid))?.content, 'edit1');
  return f;
}

void _expectCopiedConflict(
  MemoSyncResult result,
  FamilySyncFixture f,
  List<LocalMemo> local, {
  required String kept,
}) {
  expect(result, isA<MemoSyncSuccess>());
  expect((result as MemoSyncSuccess).notices, [
    const SyncNotice(code: SyncNotice.editConflictsCopied, count: 1),
  ]);
  // The server keeps device A's text and its edit time.
  expect(f.server.memos[_uid]!['content'], 'A edit2');
  expect(f.server.memos[_uid]!['updateTime'], _laterOnA);
  expect(_contentWrites(f), isEmpty);
  // Device B's text is a memo of its own, on the device and on the server.
  final copies = [
    for (final memo in f.server.memos.values)
      if (memo['uid'] != _uid) memo,
  ];
  expect(copies.map((memo) => memo['content']), [kept]);
  expect(local.map((memo) => memo.content).toSet(), {'A edit2', kept});
  expect(local.every((memo) => memo.syncState == SyncState.synced), isTrue);
}

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final family in _families) {
    for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
      final name = '${family.server} on ${platform.name}';

      test('$name: a text edited offline does not replace the newer text '
          'another device wrote, and is kept as a copy', () async {
        final f = await _syncedDevice(family, platform);
        await _edit(f, 'B offline', _offlineEdit);
        _writeOnA(f, 'A edit2');
        f.server.requests.clear();

        final result = await f.sync();

        _expectCopiedConflict(
          result,
          f,
          await _localMemos(f),
          kept: 'B offline',
        );
        expect(await f.db.countOutboxPending(), 0);
        expect(await f.db.countOutboxAttention(), 0);
      });

      test('$name: two offline edits make one copy, with the latest '
          'text', () async {
        final f = await _syncedDevice(family, platform);
        await _edit(f, 'B first', _offlineEdit);
        await _edit(
          f,
          'B second',
          _offlineEdit.add(const Duration(minutes: 1)),
        );
        _writeOnA(f, 'A edit2');
        f.server.requests.clear();

        final result = await f.sync();

        _expectCopiedConflict(
          result,
          f,
          await _localMemos(f),
          kept: 'B second',
        );
        expect(await f.db.countOutboxPending(), 0);
      });

      test('$name: with the server text unchanged, the edit is sent after '
          'one read', () async {
        final f = await _syncedDevice(family, platform);
        await _edit(f, 'B offline', _offlineEdit);
        f.server.requests.clear();

        final result = await f.sync();

        expect(result, isA<MemoSyncSuccess>());
        expect((result as MemoSyncSuccess).notices, isEmpty);
        expect(f.server.memos[_uid]!['content'], 'B offline');
        expect(f.server.memos[_uid]!['updateTime'], '2026-03-13T18:30:00.000Z');
        final memoRequests = [
          for (final r in f.server.requests)
            if (r.path.endsWith('/memos/$_uid')) r.method,
        ];
        expect(memoRequests, ['GET', 'PATCH']);
        expect(f.server.memos.length, 1);
        expect((await f.local(_uid))?.syncState, SyncState.synced);
      });

      test('$name: an edit time older than the server\'s is not sent back '
          'over it', () async {
        final f = await _syncedDevice(family, platform);
        await _edit(f, 'B offline', _offlineEdit);
        // Device A changed something else: the text is the one B edited.
        _writeOnA(f, 'edit1');
        f.server.requests.clear();

        await f.sync();

        expect(f.server.memos[_uid]!['content'], 'B offline');
        final sent = DateTime.parse(
          f.server.memos[_uid]!['updateTime'] as String,
        );
        expect(sent.isAfter(DateTime.parse(_laterOnA)), isTrue);
        expect(f.server.memos.length, 1);
      });

      test('$name: a task queued before this build, overtaken on the '
          'server, is kept as a copy', () async {
        final f = await _syncedDevice(family, platform);
        await _edit(f, 'B offline', _offlineEdit);
        await _dropEditBase(f);
        _writeOnA(f, 'A edit2');
        f.server.requests.clear();

        final result = await f.sync();

        _expectCopiedConflict(
          result,
          f,
          await _localMemos(f),
          kept: 'B offline',
        );
      });

      test('$name: a task queued before this build is sent when the server '
          'has not changed since', () async {
        final f = await _syncedDevice(family, platform);
        await _edit(f, 'B offline', _offlineEdit);
        await _dropEditBase(f);
        f.server.requests.clear();

        await f.sync();

        expect(f.server.memos[_uid]!['content'], 'B offline');
        expect(f.server.memos.length, 1);
      });
    }
  }
}

/// The edit as a build before this one queued it: without the text it
/// started from.
Future<void> _dropEditBase(FamilySyncFixture f) async {
  final sqlite = await f.db.db;
  final rows = await sqlite.query(
    'outbox',
    where: 'type = ?',
    whereArgs: const ['update_memo'],
  );
  expect(rows, isNotEmpty);
  for (final row in rows) {
    final payload =
        (jsonDecode(row['payload'] as String) as Map).cast<String, dynamic>()
          ..remove('content_before_edit');
    await sqlite.update(
      'outbox',
      {'payload': jsonEncode(payload)},
      where: 'id = ?',
      whereArgs: [row['id']],
    );
  }
}
