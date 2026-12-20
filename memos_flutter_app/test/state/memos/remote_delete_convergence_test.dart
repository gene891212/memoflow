import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// A synced local memo leaves the device because of the server only when an
/// exact read of that memo, as the signed-in author, returns the answer the
/// release gives for a memo that does not exist. A memo missing from a list
/// is a reason to read it, nothing more. What leaves goes to the recycle bin.

Future<void> _reply(HttpRequest request, int status, Object? body) async {
  request.response
    ..statusCode = status
    ..headers.contentType = ContentType.json
    ..write(jsonEncode(body));
  await request.response.close();
}

bool _readsMemo(HttpRequest request, String uid) =>
    request.method == 'GET' && request.uri.path.endsWith('/memos/$uid');

/// A synced library of [uids] on the server and on the device.
Future<FamilySyncFixture> _synced(
  MemosFamily family,
  Iterable<String> uids, {
  String visibility = 'PRIVATE',
}) async {
  final f = await FamilySyncFixture.start(family);
  for (final uid in uids) {
    f.server.addMemo(uid, content: 'body of $uid', visibility: visibility);
  }
  expect(await f.sync(), isA<MemoSyncSuccess>());
  for (final uid in uids) {
    expect((await f.local(uid))?.content, 'body of $uid');
  }
  f.server.requests.clear();
  return f;
}

/// The memos the last sync read by name, without the one it read last to
/// see that the session is still the author's: a release that hides memos
/// has it read one memo only the author reads, which the server still has,
/// before any memo that read as gone is moved.
List<String> _readsOfMissingMemos(FamilySyncFixture f) {
  final reads = f.takeMemoReads();
  if (reads.isEmpty || !f.server.family.masksUnreadableArchive) return reads;
  expect(f.server.memos[reads.last]?['visibility'], isNot('PUBLIC'));
  return reads.sublist(0, reads.length - 1);
}

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final family in kMemosFamilies) {
    // The guarded families run their pilot on Android only.
    final platforms = keepsGuardedMemoQueueRules(family.server)
        ? const [TargetPlatform.android, TargetPlatform.windows]
        : const [TargetPlatform.windows];
    for (final platform in platforms) {
      final where = platforms.length == 1 ? '$family' : '$family $platform';
      group(where, () {
        setUp(() => debugDefaultTargetPlatformOverride = platform);

        for (final visibility in const ['PRIVATE', 'PUBLIC']) {
          test('a $visibility memo deleted on the server goes to the recycle '
              'bin once an exact read says it does not exist', () async {
            final f = await _synced(family, [
              '101',
              '102',
              '103',
            ], visibility: visibility);
            if (visibility == 'PUBLIC') {
              // One memo only its author reads: without it a release that
              // hides memos cannot tell whose session this is.
              f.server.addMemo('100', content: 'body of 100');
              expect(await f.sync(), isA<MemoSyncSuccess>());
              f.server.requests.clear();
            }
            f.server.deleteOnServer('102');

            expect(await f.sync(), isA<MemoSyncSuccess>());

            expect(await f.local('102'), isNull);
            expect((await f.local('101'))?.content, 'body of 101');
            expect((await f.local('103'))?.content, 'body of 103');
            final recycled = await f.recycled('102');
            expect(recycled?['origin'], 'remote_delete');
            expect((recycled?['memo'] as Map)['content'], 'body of 102');
            expect((recycled?['memo'] as Map)['visibility'], visibility);
            expect(await f.recycledMemos(), hasLength(1));
            // Nothing is sent to the server, and nothing is queued for it.
            expect(f.server.writes, isEmpty);
            expect(await f.db.listOutboxByMemoUid('102'), isEmpty);
            expect(await f.db.getMemoDeleteTombstoneState('102'), isNull);
            expect(_readsOfMissingMemos(f), ['102']);

            // The entry stays where it is on later syncs.
            expect(await f.sync(), isA<MemoSyncSuccess>());
            expect(await f.recycledMemos(), hasLength(1));
            expect(f.takeMemoReads(), isEmpty);
          });
        }

        test('a memo archived on the server is not a delete', () async {
          final f = await _synced(family, ['101', '102']);
          f.server.memos['102']!['state'] = 'ARCHIVED';

          expect(await f.sync(), isA<MemoSyncSuccess>());

          expect((await f.local('102'))?.state, 'ARCHIVED');
          expect((await f.local('102'))?.content, 'body of 102');
          expect(await f.recycledMemos(), isEmpty);
          expect(f.takeMemoReads(), isEmpty, reason: 'both lists were read');

          f.server.memos['102']!['state'] = 'NORMAL';
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect((await f.local('102'))?.state, 'NORMAL');
          expect(await f.recycledMemos(), isEmpty);
        });

        test('a deleted memo leaves while the account also has archived '
            'memos', () async {
          final f = await _synced(family, ['101', '102', '103', '104']);
          f.server.memos['103']!['state'] = 'ARCHIVED';
          f.server.memos['104']!['state'] = 'ARCHIVED';
          expect(await f.sync(), isA<MemoSyncSuccess>());
          f.server.requests.clear();
          f.server.deleteOnServer('102');
          f.server.deleteOnServer('104');

          expect(await f.sync(), isA<MemoSyncSuccess>());

          expect(_readsOfMissingMemos(f)..sort(), ['102', '104']);
          expect(await f.local('102'), isNull);
          expect(await f.local('104'), isNull);
          expect((await f.local('103'))?.state, 'ARCHIVED');
          expect((await f.recycled('104'))?['memo']['state'], 'ARCHIVED');
          expect(await f.recycledMemos(), hasLength(2));
        });

        if (family.api == MemoApiVersion.v031 &&
            platform == TargetPlatform.windows) {
          test('a memo whose only queued rows are records kept for review '
              'leaves after the strict read, on a server that names users '
              'by username', () async {
            final f = await _synced(family, ['101', '102', '103']);
            f.server.memos['103']!['state'] = 'ARCHIVED';
            expect(await f.sync(), isA<MemoSyncSuccess>());
            final id = await f.db.enqueueOutbox(
              type: 'update_memo',
              payload: {'uid': '102', 'content': 'superseded body'},
            );
            await f.db.markOutboxQuarantined(
              id,
              error: 'fixture history',
              failureCode: AppDatabase.outboxFailureSupersededMemoBody,
              failureKind: 'superseded_review_only',
            );
            f.server.requests.clear();
            f.server.deleteOnServer('102');

            await f.sync();

            expect(await f.local('102'), isNull);
            expect(
              (await f.recycled('102'))?['memo']['content'],
              'body of 102',
            );
            // The record stays for the user to review.
            expect(await f.db.listOutboxByMemoUid('102'), hasLength(1));
            expect(f.server.writes, isEmpty);
          });
        }

        test('a memo a list leaves out but the server still has stays, and '
            'is not read again on every sync', () async {
          final f = await _synced(family, ['101', '102']);
          // The list hides the memo (as 0.24 does with private memos at
          // times, or a changed audience does); the memo itself is there.
          f.server.hiddenFromLists.add('102');

          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect((await f.local('102'))?.content, 'body of 102');
          expect(await f.recycledMemos(), isEmpty);
          expect(f.takeMemoReads(), ['102']);

          for (var i = 0; i < 3; i++) {
            expect(await f.sync(), isA<MemoSyncSuccess>());
          }
          expect(f.takeMemoReads(), isEmpty, reason: 'read once, then spaced');

          f.now = f.now.add(const Duration(days: 2));
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(f.takeMemoReads(), ['102']);
          expect((await f.local('102'))?.content, 'body of 102');
        });

        test("another user's memos are never taken in, and their coming and "
            'going removes nothing', () async {
          final f = await _synced(family, ['101']);
          f.server.addMemo(
            '201',
            content: 'public of bob',
            owner: kOtherId,
            visibility: 'PUBLIC',
          );

          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(await f.local('201'), isNull);
          f.server.deleteOnServer('201');
          expect(await f.sync(), isA<MemoSyncSuccess>());

          expect((await f.local('101'))?.content, 'body of 101');
          expect(await f.recycledMemos(), isEmpty);
          expect(f.takeMemoReads(), isEmpty);
        });

        test('a memo the account may no longer read stays (403)', () async {
          final f = await _synced(family, ['101', '102']);
          // The memo now belongs to someone else and is private.
          f.server.memos['102']!['owner'] = kOtherId;

          expect(await f.sync(), isA<MemoSyncSuccess>());

          expect((await f.local('102'))?.content, 'body of 102');
          expect(await f.recycledMemos(), isEmpty);
          expect(f.takeMemoReads(), ['102']);
        });

        test('signed in as someone else, nothing is read as deleted, not '
            'even an archived memo the server hides as not found', () async {
          final f = await _synced(family, ['101', '102']);
          f.server.memos['102']!['state'] = 'ARCHIVED';
          expect(await f.sync(), isA<MemoSyncSuccess>());
          f.server.requests.clear();
          // The token now belongs to another user of the server.
          f.server.viewerId = kOtherId;

          await f.sync();
          await f.sync();

          expect((await f.local('101'))?.content, 'body of 101');
          expect((await f.local('102'))?.content, 'body of 102');
          expect(await f.recycledMemos(), isEmpty);
          expect(f.takeMemoReads(), isEmpty, reason: 'not the author');
        });

        final unclear = <String, Future<void> Function(HttpRequest)>{
          'not signed in (401)': (r) => _reply(r, 401, {
            'code': 16,
            'message': 'user not authenticated',
            'details': const <Object?>[],
          }),
          'a server error (500)': (r) => _reply(r, 500, {
            'code': 13,
            'message': 'failed to list reactions',
            'details': const <Object?>[],
          }),
          'a route that is not there (404 Not Found)': (r) => _reply(r, 404, {
            'code': 5,
            'message': 'Not Found',
            'details': const <Object?>[],
          }),
          'a page from a proxy (404 html)': (r) async {
            r.response
              ..statusCode = 404
              ..headers.contentType = ContentType.html
              ..write('<html>not found</html>');
            await r.response.close();
          },
          'something that is not a memo (200)': (r) =>
              _reply(r, 200, {'memos': const <Object?>[]}),
          'a dropped connection': (r) async {
            final socket = await r.response.detachSocket(writeHeaders: false);
            socket.destroy();
          },
        };
        for (final entry in unclear.entries) {
          test('an exact read answered with ${entry.key} removes '
              'nothing', () async {
            final f = await _synced(family, ['101', '102']);
            f.server.deleteOnServer('102');
            f.server.intercept = (request) async {
              if (!_readsMemo(request, '102')) return false;
              await entry.value(request);
              return true;
            };

            expect(await f.sync(), isA<MemoSyncSuccess>());

            expect((await f.local('102'))?.content, 'body of 102');
            expect(await f.recycledMemos(), isEmpty);
            expect(f.takeMemoReads(), ['102']);
            expect(await f.sync(), isA<MemoSyncSuccess>());
            expect(f.takeMemoReads(), isEmpty, reason: 'spaced out');

            // Once the server answers plainly, the memo converges.
            f.server.intercept = null;
            f.now = f.now.add(const Duration(days: 2));
            expect(await f.sync(), isA<MemoSyncSuccess>());
            expect(await f.local('102'), isNull);
            expect(await f.recycled('102'), isNotNull);
          });
        }

        test('a list that fails or is cut short removes nothing', () async {
          final f = await _synced(family, ['101', '102', '103', '104']);
          f.server.deleteOnServer('103');
          f.server.pageSizeLimit = 2;
          f.server.intercept = (request) async {
            final listing =
                request.method == 'GET' &&
                request.uri.path.endsWith('/memos') &&
                (request.uri.queryParameters['pageToken'] ?? '').isNotEmpty;
            if (!listing) return false;
            await _reply(request, 502, {'message': 'bad gateway'});
            return true;
          };

          expect(await f.sync(), isA<MemoSyncFailure>());

          expect((await f.local('103'))?.content, 'body of 103');
          expect(await f.recycledMemos(), isEmpty);
          expect(f.takeMemoReads(), isEmpty);
        });

        test('a memo is found on whichever page holds it; only the one '
            'the server no longer has is read', () async {
          final f = await _synced(family, [
            for (var i = 101; i <= 107; i++) '$i',
          ]);
          f.server.pageSizeLimit = 3;
          // The last memo of a page and the first of the next one.
          f.server.deleteOnServer('103');
          f.server.deleteOnServer('104');

          expect(await f.sync(), isA<MemoSyncSuccess>());

          expect(_readsOfMissingMemos(f)..sort(), ['103', '104']);
          expect(await f.local('103'), isNull);
          expect(await f.local('104'), isNull);
          for (final uid in ['101', '102', '105', '106', '107']) {
            expect((await f.local(uid))?.content, 'body of $uid');
          }
          expect(await f.recycledMemos(), hasLength(2));
        });

        test('a memo with a queued edit is kept when the server deleted '
            'it', () async {
          final f = await _synced(family, ['101', '102']);
          await f.db.upsertMemo(
            uid: '102',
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
            payload: {'uid': '102', 'content': 'edited offline'},
          );
          // Held for the user, as a write the server refused is.
          await f.db.markOutboxQuarantined(
            id,
            error: 'fixture hold',
            failureCode: 'remote_missing_memo',
            failureKind: 'fatal_immediate',
          );
          f.server.deleteOnServer('102');

          await f.sync();
          await f.sync();

          expect((await f.local('102'))?.content, 'edited offline');
          expect(await f.recycledMemos(), isEmpty);
          expect(await f.db.listOutboxByMemoUid('102'), hasLength(1));
          expect(f.takeMemoReads(), isEmpty);
          expect(f.server.writes, isEmpty);
        });

        test('a memo that is not synced, or has a record left for review, '
            'is kept', () async {
          final f = await _synced(family, ['101', '102', '103']);
          await f.db.updateMemoSyncState('102', syncState: 2, lastError: 'x');
          final id = await f.db.enqueueOutbox(
            type: 'update_memo',
            payload: {'uid': '103', 'content': 'superseded body'},
          );
          await f.db.markOutboxQuarantined(
            id,
            error: 'fixture history',
            failureCode: AppDatabase.outboxFailureSupersededMemoBody,
            failureKind: 'superseded_review_only',
          );
          f.server.deleteOnServer('102');
          f.server.deleteOnServer('103');

          await f.sync();

          // v0.31 off Android confirms a memo that has only review records
          // with its strict read, as it did before; nowhere else does such a
          // memo leave.
          final strictHistory =
              family.api == MemoApiVersion.v031 &&
              platform != TargetPlatform.android;
          expect((await f.local('102'))?.content, 'body of 102');
          expect(
            (await f.local('103'))?.content,
            strictHistory ? null : 'body of 103',
          );
          expect(await f.recycledMemos(), hasLength(strictHistory ? 1 : 0));
          expect(await f.db.listOutboxByMemoUid('103'), hasLength(1));
          expect(_readsOfMissingMemos(f), [if (strictHistory) '103']);
        });

        test('a sync reads at most a fixed number of missing memos, and '
            'the rest on later syncs', () async {
          final all = [for (var i = 101; i <= 170; i++) '$i'];
          final f = await _synced(family, all);
          final gone = all.take(30).toList();
          gone.forEach(f.server.deleteOnServer);

          expect(await f.sync(), isA<MemoSyncSuccess>());
          final first = _readsOfMissingMemos(f);
          expect(first, hasLength(20));
          expect(await f.recycledMemos(), hasLength(20));

          expect(await f.sync(), isA<MemoSyncSuccess>());
          final second = _readsOfMissingMemos(f);
          expect({...first, ...second}, gone.toSet());
          expect(second, hasLength(10));
          expect(await f.recycledMemos(), hasLength(30));
          for (final uid in all.skip(30)) {
            expect(await f.local(uid), isNotNull);
          }
          expect(f.server.writes, isEmpty);
        });

        test('when most of the library is missing at once, nothing is '
            'removed', () async {
          final all = [for (var i = 101; i <= 130; i++) '$i'];
          final f = await _synced(family, all);
          // As after pointing the app at a server that lost its data.
          all.take(25).forEach(f.server.deleteOnServer);

          for (var i = 0; i < 3; i++) {
            expect(await f.sync(), isA<MemoSyncSuccess>());
          }

          for (final uid in all) {
            expect((await f.local(uid))?.content, 'body of $uid');
          }
          expect(await f.recycledMemos(), isEmpty);
          expect(f.takeMemoReads(), isEmpty);
        });

        test('a memo the server brings back (restored from a backup) '
            'returns from the recycle bin', () async {
          final f = await _synced(family, ['101', '102']);
          f.server.deleteOnServer('102');
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(await f.local('102'), isNull);
          expect(await f.recycled('102'), isNotNull);

          f.server.addMemo('102', content: 'body from the backup');
          expect(await f.sync(), isA<MemoSyncSuccess>());

          expect((await f.local('102'))?.content, 'body from the backup');
          expect((await f.local('102'))?.syncState.index, 0);
          if (family.namesMemosById) {
            // A server that numbers its memos gives a number again: this
            // may be another memo, so the one in the recycle bin stays too.
            final kept = (await f.recycledMemos()).single;
            expect(kept['memo_uid'], isNot('102'));
            expect(
              (RecycleBinItem.fromDb(kept).payload['memo'] as Map)['content'],
              'body of 102',
            );
          } else {
            expect(await f.recycledMemos(), isEmpty);
          }
          expect(f.server.writes, isEmpty);
        });

        test('a memo the user deleted here is not brought back by a '
            'list that still shows it', () async {
          final f = await _synced(family, ['101', '102']);
          final now = DateTime.now().toUtc().millisecondsSinceEpoch;
          await f.db.insertRecycleBinItem(
            itemType: 'memo',
            memoUid: '102',
            summary: 'body of 102',
            payloadJson: jsonEncode({
              'schema': 1,
              'memo': {'uid': '102', 'content': 'body of 102'},
            }),
            deletedTime: now,
            expireTime: now + const Duration(days: 30).inMilliseconds,
          );
          await f.db.deleteMemoByUid('102');

          expect(await f.sync(), isA<MemoSyncSuccess>());

          expect(await f.local('102'), isNull);
          expect(await f.recycledMemos(), hasLength(1));
        });

        test('the attachments of a removed memo go with it; a memo that '
            'still exists keeps its own', () async {
          final f = await FamilySyncFixture.start(family);
          f.server
            ..addMemo('101', content: 'kept')
            ..addMemo('102', content: 'deleted with its comments')
            ..addMemo('103', content: 'a comment', parent: '102')
            ..addAttachment('attachments/kept', memo: '101')
            ..addAttachment('attachments/gone', memo: '102')
            ..addAttachment('attachments/of-comment', memo: '103');
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect((await f.local('102'))?.attachments, hasLength(1));
          expect(await f.local('103'), isNull, reason: 'comments are not kept');
          f.server.requests.clear();

          f.server.deleteOnServer('102');
          expect(await f.sync(), isA<MemoSyncSuccess>());

          expect(await f.local('102'), isNull);
          expect(await f.local('103'), isNull);
          final kept = await f.local('101');
          expect(kept?.attachments.single.name, 'attachments/kept');
          expect(await f.db.listOutboxByMemoUid('102'), isEmpty);
          expect(f.server.writes, isEmpty);
          final recycled = await f.recycled('102');
          expect(
            ((recycled?['memo'] as Map)['attachments'] as List).map(
              (attachment) => (attachment as Map)['name'],
            ),
            ['attachments/gone'],
          );
        });
      });
    }
  }

  test('MemoApiVersion families covered', () {
    expect(kMemosFamilies.map((f) => f.api).toSet(), {
      MemoApiVersion.v023,
      MemoApiVersion.v025,
      MemoApiVersion.v029,
      MemoApiVersion.v030,
      MemoApiVersion.v031,
      MemoApiVersion.v2610,
      MemoApiVersion.v26113,
    });
  });
}
