import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// What must hold around a memo that sync moves to the recycle bin because
/// the server deleted it:
///
/// * such an entry is never destroyed by the app on its own;
/// * "not found" counts only while the session is the account's own, before
///   and after the reads, so a memo the server still has never leaves;
/// * what the device alone knew about the memo comes back with it.

const _v024 = MemosFamily(MemoApiVersion.v024, '0.24.0');

/// Every family the convergence runs on, 0.24 with its late identity check
/// included.
const _families = <MemosFamily>[_v024, ...kMemosFamilies];

List<TargetPlatform> _platformsOf(MemosFamily family) =>
    keepsGuardedMemoQueueRules(family.server)
    ? const [TargetPlatform.android, TargetPlatform.windows]
    : const [TargetPlatform.windows];

Future<void> _reply(HttpRequest request, int status, Object? body) async {
  request.response
    ..statusCode = status
    ..headers.contentType = ContentType.json
    ..write(jsonEncode(body));
  await request.response.close();
}

/// A synced library of [uids] on the server and on the device. The memos are
/// private unless [visibility] says otherwise for one of them.
Future<FamilySyncFixture> _synced(
  MemosFamily family,
  Iterable<String> uids, {
  Map<String, String> visibility = const {},
  Set<String> archived = const {},
}) async {
  final f = await FamilySyncFixture.start(family);
  for (final uid in uids) {
    f.server.addMemo(
      uid,
      content: 'body of $uid',
      visibility: visibility[uid] ?? 'PRIVATE',
      state: archived.contains(uid) ? 'ARCHIVED' : 'NORMAL',
    );
  }
  expect(await f.sync(), isA<MemoSyncSuccess>());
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

bool _isIdentityCheck(RecordedRequest r) => r.path.contains('/auth/');

bool _isMemoRead(RecordedRequest r) =>
    r.method == 'GET' && RegExp(r'/memos?/[^/]+$').hasMatch(r.path);

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final family in _families) {
    for (final platform in _platformsOf(family)) {
      final where = _platformsOf(family).length == 1
          ? '$family'
          : '$family $platform';
      // The calendar pilot on Android changes nothing a synced memo has.
      final readOnly = family.calendar && platform == TargetPlatform.android;
      final masks = family.masksUnreadableArchive;

      group(where, () {
        setUp(() => debugDefaultTargetPlatformOverride = platform);

        // ---- B1: the entry is kept until the user removes it ---------------

        test('an entry made for a memo the server deleted has no expiry, and '
            'the purge of expired entries leaves it even when an old row '
            'carries one', () async {
          final f = await _synced(family, ['101', '102', '103']);
          f.server.deleteOnServer('102');
          expect(await f.sync(), isA<MemoSyncSuccess>());
          final entry = await _entryOf(f, '102');
          expect(entry.payload['origin'], 'remote_delete');
          expect(
            entry.expireTime.isAfter(
              DateTime.now().add(const Duration(days: 365 * 100)),
            ),
            isTrue,
            reason: 'no expiry is set',
          );
          expect(entry.isExpired, isFalse);

          // A row written by an earlier build, long past its date, next to an
          // expired entry the user made.
          final sqlite = await f.db.db;
          await sqlite.update('recycle_bin_items', {'expire_time': 1});
          await f.db.insertRecycleBinItem(
            itemType: 'memo',
            memoUid: 'user-deleted',
            summary: 'deleted here',
            payloadJson: jsonEncode({
              'schema': 1,
              'memo': {'uid': 'user-deleted', 'content': 'deleted here'},
            }),
            deletedTime: 1,
            expireTime: 2,
          );
          expect(
            RecycleBinItem.fromDb(
              (await f.recycledMemos()).firstWhere(
                (row) => row['memo_uid'] == '102',
              ),
            ).isExpired,
            isFalse,
          );

          await f.timeline.purgeExpiredRecycleBin();

          expect(await f.local('102'), isNull);
          expect(
            ((await f.recycled('102'))?['memo'] as Map?)?['content'],
            'body of 102',
            reason: 'never destroyed automatically',
          );
          // The retention of what the user deleted is as it was.
          expect(await f.recycled('user-deleted'), readOnly ? isNotNull : null);
        });

        test('the entry leaves only when the user deletes it for good or '
            'empties the bin', () async {
          final f = await _synced(family, ['101', '102', '103', '104', '105']);
          f.server.deleteOnServer('102');
          f.server.deleteOnServer('103');
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(await f.recycledMemos(), hasLength(2));

          if (readOnly) {
            // The calendar pilot on Android removes nothing at all.
            await expectLater(
              f.timeline.deleteRecycleBinItem(await _entryOf(f, '102')),
              throwsStateError,
            );
            await expectLater(f.timeline.clearRecycleBin(), throwsStateError);
            expect(await f.recycledMemos(), hasLength(2));
            return;
          }
          await f.timeline.deleteRecycleBinItem(await _entryOf(f, '102'));
          expect(await f.recycled('102'), isNull);
          expect(await f.recycled('103'), isNotNull);
          await f.timeline.clearRecycleBin();
          expect(await f.recycledMemos(), isEmpty);
          expect(f.server.writes, isEmpty);
        });

        if (keepsGuardedMemoQueueRules(family.server) &&
            platform == TargetPlatform.android) {
          test('the pilot keeps restore blocked as before, and the entry '
              'still holds the whole memo', () async {
            final f = await _synced(family, ['101', '102', '103']);
            final long = 'a long body ${'x' * 4000} end';
            f.server.memos['102']!['content'] = long;
            expect(await f.sync(), isA<MemoSyncSuccess>());
            f.server.deleteOnServer('102');
            expect(await f.sync(), isA<MemoSyncSuccess>());
            f.server.requests.clear();

            final entry = await _entryOf(f, '102');
            await expectLater(
              f.timeline.restoreRecycleBinItem(entry),
              throwsA(readOnly ? isA<StateError>() : isA<UnsupportedError>()),
            );

            expect((entry.payload['memo'] as Map)['content'], long);
            expect(await f.local('102'), isNull);
            expect(await f.recycled('102'), isNotNull);
            expect(await f.db.listOutboxByMemoUid('102'), isEmpty);
            expect(await f.sync(), isA<MemoSyncSuccess>());
            expect(f.server.writes, isEmpty, reason: 'no write is reachable');
          });
        }

        // ---- B2: a "not found" counts only for the account's own session ----

        test('whenever the server stops accepting the token during a sync, '
            'no memo it still has leaves the device', () async {
          // What a healthy run asks: who is signed in, two lists, the read
          // of the missing memo, who is signed in again, one more read.
          for (var answered = 0; answered <= 7; answered++) {
            final f = await _synced(
              family,
              [for (var i = 101; i <= 112; i++) '$i'],
              visibility: {
                for (var i = 101; i <= 106; i++) '$i': 'PUBLIC',
                '109': 'PROTECTED',
                '110': 'PUBLIC',
                '112': 'PUBLIC',
              },
              archived: {'110', '111'},
            );
            f.server.deleteOnServer('112');
            f.server.tokenDropsAfter = answered;

            await f.sync();

            for (var i = 101; i <= 111; i++) {
              expect(
                await f.local('$i'),
                isNotNull,
                reason: 'memo $i is on the server; token gone after $answered',
              );
              expect(await f.recycled('$i'), isNull);
            }
            expect(f.server.writes, isEmpty);

            // With the token accepted again the memo that is gone converges.
            f.server
              ..anonymous = false
              ..tokenDropsAfter = null;
            f.now = f.now.add(const Duration(days: 2));
            expect(await f.sync(), isA<MemoSyncSuccess>());
            expect(await f.local('112'), isNull, reason: 'after $answered');
            expect(await f.recycled('112'), isNotNull);
            for (var i = 101; i <= 111; i++) {
              expect(await f.local('$i'), isNotNull);
            }
            expect(await f.recycledMemos(), hasLength(1));
          }
        });

        test('an account of public memos only: the archive the server hides '
            'from a dropped token stays (the reviewer\'s P1)', () async {
          for (var answered = 0; answered <= 7; answered++) {
            final f = await _synced(
              family,
              ['101', '102', '103', '104'],
              visibility: {
                for (final uid in ['101', '102', '103', '104']) uid: 'PUBLIC',
              },
              archived: {'103', '104'},
            );
            f.server.tokenDropsAfter = answered;

            await f.sync();

            for (final uid in ['101', '102', '103', '104']) {
              expect(
                await f.local(uid),
                isNotNull,
                reason: 'token gone after $answered',
              );
            }
            expect(await f.recycledMemos(), isEmpty);
          }
        });

        test('the same when the server still says who is signed in but '
            'lists and reads as a visitor', () async {
          final f = await _synced(
            family,
            ['101', '102', '103', '104'],
            visibility: {
              for (final uid in ['101', '102', '103', '104']) uid: 'PUBLIC',
            },
            archived: {'103', '104'},
          );
          var dropped = false;
          f.server.intercept = (request) async {
            final identity = request.uri.path.contains('/auth/');
            f.server.anonymous = dropped && !identity;
            if (identity) dropped = true;
            return false;
          };
          if (family.api == MemoApiVersion.v024) dropped = true;

          await f.sync();
          await f.sync();

          for (final uid in ['101', '102', '103', '104']) {
            expect(await f.local(uid), isNotNull);
          }
          expect(await f.recycledMemos(), isEmpty);
        });

        test('the server goes on saying who is signed in while it lists '
            'and reads as a visitor, sync after sync: a memo archived on '
            'another device stays', () async {
          // 102 is the one memo a visitor is not shown; 103 was archived on
          // another device, so the device still holds it as a normal memo.
          final f = await _synced(
            family,
            ['101', '102', '103', '105', '106', '107', '108'],
            visibility: {
              for (final uid in ['101', '103', '105', '106', '107', '108'])
                uid: 'PUBLIC',
            },
          );
          f.server.memos['103']!['state'] = 'ARCHIVED';
          f.server.deleteOnServer('106');
          f.server.intercept = (request) async {
            f.server.anonymous = true;
            final path = request.uri.path;
            if (!path.contains('/auth/')) return false;
            await _reply(
              request,
              200,
              path.endsWith('/auth/status')
                  ? f.server.userJson(kOwnerId)
                  : {'user': f.server.userJson(kOwnerId)},
            );
            return true;
          };

          for (var round = 1; round <= 4; round++) {
            await f.sync();

            for (final uid in ['101', '102', '103', '105', '107', '108']) {
              expect(
                await f.local(uid),
                isNotNull,
                reason: '$uid, sync $round',
              );
              expect(await f.recycled(uid), isNull);
            }
            f.now = f.now.add(const Duration(minutes: 10));
          }
          expect(f.server.writes, isEmpty);
        });

        test('the server names another user once the reads are done: the '
            'whole batch is dropped', () async {
          final f = await _synced(family, ['101', '102', '103', '104']);
          f.server.deleteOnServer('102');
          f.server.deleteOnServer('104');
          var identityChecks = 0;
          f.server.intercept = (request) async {
            if (request.uri.path.contains('/auth/')) {
              identityChecks++;
              // The check before the reads is answered for the account.
              if (identityChecks >= 2) f.server.viewerId = kOtherId;
            }
            return false;
          };

          await f.sync();

          expect(identityChecks, 2, reason: 'asked again after the reads');
          expect((await f.local('102'))?.content, 'body of 102');
          expect((await f.local('104'))?.content, 'body of 104');
          expect(await f.recycledMemos(), isEmpty);

          // Not read again at once: the answers were not to be trusted.
          f.server
            ..intercept = null
            ..viewerId = kOwnerId
            ..requests.clear();
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(f.takeMemoReads(), isEmpty);
          expect(await f.recycledMemos(), isEmpty);

          f.now = f.now.add(const Duration(days: 2));
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(await f.local('102'), isNull);
          expect(await f.local('104'), isNull);
          expect(await f.recycledMemos(), hasLength(2));
        });

        test('a read the server refuses (403) holds back the whole sync, '
            'and the memo that is gone leaves on the next one', () async {
          final f = await _synced(family, [
            for (var i = 101; i <= 106; i++) '$i',
          ]);
          // One memo now belongs to someone else and is private; another is
          // deleted.
          f.server.memos['102']!['owner'] = kOtherId;
          f.server.deleteOnServer('104');

          expect(await f.sync(), isA<MemoSyncSuccess>());

          expect((await f.local('102'))?.content, 'body of 102');
          expect(
            (await f.local('104'))?.content,
            'body of 104',
            reason: 'a refusal anywhere in the sync moves nothing',
          );
          expect(await f.recycledMemos(), isEmpty);

          f.server.requests.clear();
          expect(await f.sync(), isA<MemoSyncSuccess>());

          expect(await f.local('104'), isNull);
          expect(await f.recycled('104'), isNotNull);
          expect((await f.local('102'))?.content, 'body of 102');
          expect(
            f.takeMemoReads().where((uid) => uid == '102'),
            isEmpty,
            reason: 'the refused memo waits its turn',
          );
        });

        test('a healthy sync asks who is signed in again after the reads'
            '${masks ? ', and reads one memo only the author can read' : ''}, '
            'before anything is moved', () async {
          final f = await _synced(family, ['101', '102', '103']);
          f.server.deleteOnServer('102');

          expect(await f.sync(), isA<MemoSyncSuccess>());

          final requests = f.server.requests;
          final firstRead = requests.indexWhere(_isMemoRead);
          expect(requests[firstRead].path, endsWith('/102'));
          final after = requests.skip(firstRead + 1).toList();
          expect(after.where(_isIdentityCheck), hasLength(1));
          expect(_isIdentityCheck(after.first), isTrue);
          expect([
            for (final r in after.where(_isMemoRead)) r.path.split('/').last,
          ], masks ? ['101'] : isEmpty);
          expect(await f.local('102'), isNull);
          expect(await f.recycled('102'), isNotNull);
          expect(f.server.writes, isEmpty);
        });

        // ---- S3: when much of the library is missing nothing moves ---------

        for (final (library, missing, moves) in const [
          (5, 5, false),
          (2, 2, false),
          (3, 2, false),
          (5, 3, false),
          (4, 2, true),
          (1, 1, true),
          (5, 1, true),
        ]) {
          test(
            '$missing of $library memos missing: '
            '${moves ? 'read and moved' : 'nothing is read or moved'}',
            () async {
              final all = [for (var i = 1; i <= library; i++) '${100 + i}'];
              final f = await _synced(family, all);
              // The last ones stay, so one only the author reads is listed.
              all.take(missing).forEach(f.server.deleteOnServer);

              for (var i = 0; i < 2; i++) {
                expect(await f.sync(), isA<MemoSyncSuccess>());
              }

              final kept = moves ? library - missing : library;
              expect([
                for (final uid in all)
                  if (await f.local(uid) != null) uid,
              ], hasLength(kept));
              expect(await f.recycledMemos(), hasLength(library - kept));
              if (!moves) expect(f.takeMemoReads(), isEmpty);
            },
          );
        }

        // ---- What only the device knew comes back with the memo ------------

        test('the version history of a memo the server deleted stays with '
            'its entry and is back when the server lists the memo '
            'again', () async {
          final f = await _synced(family, ['101', '102', '103']);
          await f.db.insertMemoVersion(
            memoUid: '102',
            snapshotTime: 1700000000000,
            summary: 'an older body',
            payloadJson: jsonEncode({
              'schema': 1,
              'memo': {'uid': '102', 'content': 'an older body'},
            }),
          );
          await f.db.upsertMemoReminder(
            memoUid: '102',
            mode: 'once',
            timesJson: '[1900000000000]',
          );
          f.server.deleteOnServer('102');
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(await f.local('102'), isNull);
          expect(await f.recycled('102'), isNotNull);

          expect(
            await f.db.listMemoVersionsByUid('102'),
            hasLength(1),
            reason: 'kept while the entry is',
          );

          // Restored from a backup: the same memo, as the server had it.
          f.server.addMemo('102', content: 'body of 102');
          expect(await f.sync(), isA<MemoSyncSuccess>());

          if (family.namesMemosById) {
            // A number may be another memo's by now: both are kept, and the
            // history stays with the entry.
            expect(await f.recycledMemos(), hasLength(1));
            expect((await f.local('102'))?.content, 'body of 102');
            return;
          }
          expect((await f.local('102'))?.content, 'body of 102');
          expect(await f.recycledMemos(), isEmpty);
          final versions = await f.db.listMemoVersionsByUid('102');
          expect(versions.single['summary'], 'an older body');
          final reminder = await f.db.getMemoReminderByUid('102');
          expect(reminder?['times_json'], '[1900000000000]');
        });

        test('deleting the entry for good removes the history kept with '
            'it', () async {
          if (readOnly) return;
          final f = await _synced(family, ['101', '102', '103']);
          await f.db.insertMemoVersion(
            memoUid: '102',
            snapshotTime: 1700000000000,
            summary: 'an older body',
            payloadJson: jsonEncode({
              'schema': 1,
              'memo': {'uid': '102', 'content': 'an older body'},
            }),
          );
          await f.db.insertMemoVersion(
            memoUid: '103',
            snapshotTime: 1700000000000,
            summary: 'of a memo that stays',
            payloadJson: jsonEncode({
              'schema': 1,
              'memo': {'uid': '103', 'content': 'x'},
            }),
          );
          f.server.deleteOnServer('102');
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(await f.db.listMemoVersionsByUid('102'), hasLength(1));

          await f.timeline.deleteRecycleBinItem(await _entryOf(f, '102'));

          expect(await f.db.listMemoVersionsByUid('102'), isEmpty);
          expect(await f.db.listMemoVersionsByUid('103'), hasLength(1));
        });

        // ---- S2: a memo that comes back under the same name ----------------

        test('the server lists the name of a recycled memo again with '
            'another memo behind it: both are kept', () async {
          final f = await _synced(family, ['101', '102', '103']);
          f.server.deleteOnServer('102');
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(await f.local('102'), isNull);

          // Another memo: written at another time.
          f.server.addMemo(
            '102',
            content: 'a different note',
            time: '2026-05-01T09:30:00Z',
          );
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(await f.sync(), isA<MemoSyncSuccess>());

          expect((await f.local('102'))?.content, 'a different note');
          final entries = await f.recycledMemos();
          expect(entries, hasLength(1), reason: 'the old memo is not lost');
          final entry = RecycleBinItem.fromDb(entries.single);
          expect((entry.payload['memo'] as Map)['content'], 'body of 102');
          expect(entry.payload['origin'], 'remote_delete');
          expect(entry.memoUid, isNot('102'), reason: 'no longer that name');
          expect(f.server.writes, isEmpty);
          expect(f.server.memos['102']!['content'], 'a different note');
        });
      });
    }
  }

  // ---- S1: 0.24 asks who is signed in only when there is a memo to read ----

  group('$_v024 identity', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);

    for (final visibility in const ['PRIVATE', 'PROTECTED', 'PUBLIC']) {
      test('a $visibility memo deleted on the server goes to the recycle '
          'bin, with the identity asked before and after the read', () async {
        final f = await _synced(
          _v024,
          ['101', '102', '103'],
          visibility: {'102': visibility},
        );
        f.server.deleteOnServer('102');

        expect(await f.sync(), isA<MemoSyncSuccess>());

        expect(await f.local('102'), isNull);
        final entry = await f.recycled('102');
        expect(entry?['origin'], 'remote_delete');
        expect((entry?['memo'] as Map)['visibility'], visibility);
        expect(
          [
            for (final r in f.server.requests)
              if (_isIdentityCheck(r))
                'identity'
              else if (_isMemoRead(r))
                'read ${r.path.split('/').last}'
              else
                'list',
          ],
          ['list', 'list', 'identity', 'read 102', 'identity'],
        );
        expect(f.server.writes, isEmpty);
      });
    }

    test('with nothing missing the identity is not asked at all', () async {
      final f = await _synced(_v024, ['101', '102', '103']);

      expect(await f.sync(), isA<MemoSyncSuccess>());

      expect(f.server.requests.where(_isIdentityCheck), isEmpty);
      expect(f.takeMemoReads(), isEmpty);
    });

    test('signed in as someone else, nothing is read or moved', () async {
      final f = await _synced(_v024, ['101', '102', '103']);
      f.server.deleteOnServer('102');
      f.server.viewerId = kOtherId;

      await f.sync();
      await f.sync();

      expect((await f.local('102'))?.content, 'body of 102');
      expect(await f.recycledMemos(), isEmpty);
      expect(f.takeMemoReads(), isEmpty);
    });

    test('the identity check failing, nothing is read or moved', () async {
      final f = await _synced(_v024, ['101', '102', '103']);
      f.server.deleteOnServer('102');
      f.server.intercept = (request) async {
        if (!request.uri.path.contains('/auth/')) return false;
        await _reply(request, 500, {'code': 13, 'message': 'internal'});
        return true;
      };

      expect(await f.sync(), isA<MemoSyncSuccess>());

      expect((await f.local('102'))?.content, 'body of 102');
      expect(await f.recycledMemos(), isEmpty);
      expect(f.takeMemoReads(), isEmpty);
    });
  });

  group('a release that hides memos from anyone but their author', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);

    for (final family in kMemosFamilies) {
      final masks = family.masksUnreadableArchive;

      test('$family: an account of public memos still converges; with no '
          'memo only its author reads there is none to read after', () async {
        final f = await _synced(
          family,
          ['101', '102', '103'],
          visibility: {'101': 'PUBLIC', '102': 'PUBLIC', '103': 'PUBLIC'},
        );
        f.server.deleteOnServer('102');

        expect(await f.sync(), isA<MemoSyncSuccess>());

        expect(await f.local('102'), isNull);
        expect(await f.recycled('102'), isNotNull);
        expect(f.takeMemoReads(), ['102']);
      });

      test('$family: an archived memo deleted on the server '
          '${masks ? 'stays while the lists show nothing only the author '
                    'reads, and leaves once they do' : 'leaves'}', () async {
        final f = await _synced(
          family,
          ['101', '102', '103'],
          visibility: {'101': 'PUBLIC', '102': 'PUBLIC', '103': 'PUBLIC'},
          archived: {'103'},
        );
        f.server.deleteOnServer('103');

        expect(await f.sync(), isA<MemoSyncSuccess>());

        if (!masks) {
          expect(await f.local('103'), isNull);
          expect(await f.recycled('103'), isNotNull);
          return;
        }
        // Not found is also what a visitor is told of an archived memo.
        expect((await f.local('103'))?.state, 'ARCHIVED');
        expect(await f.recycledMemos(), isEmpty);
        expect(f.takeMemoReads(), isEmpty);

        f.server.addMemo('104', content: 'body of 104');
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.takeMemoReads(), ['103', '104']);
        expect(await f.local('103'), isNull);
        expect(await f.recycled('103'), isNotNull);
      });

      test('$family: the only memo of an account, deleted on the server, '
          'leaves', () async {
        final f = await _synced(family, ['101']);
        f.server.deleteOnServer('101');

        expect(await f.sync(), isA<MemoSyncSuccess>());

        expect(await f.local('101'), isNull);
        expect(await f.recycled('101'), isNotNull);
        expect(f.takeMemoReads(), ['101']);
      });
    }
  });
}
