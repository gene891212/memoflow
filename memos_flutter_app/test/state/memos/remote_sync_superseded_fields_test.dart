import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/attachments/attachment_preprocessor.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/logs/sync_queue_progress_tracker.dart';
import 'package:memos_flutter_app/data/logs/sync_status_tracker.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/models/memo_location.dart';
import 'package:memos_flutter_app/data/repositories/image_bed_settings_repository.dart';
import 'package:memos_flutter_app/state/memos/memo_mutation_service.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/system/database_provider.dart';

import '../../test_support.dart';

const first = MemoLocation(placeholder: 'first', latitude: 1, longitude: 2);
const second = MemoLocation(placeholder: 'second', latitude: 3, longitude: 4);
const newer = MemoLocation(placeholder: 'newer', latitude: 5, longitude: 6);

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  // This suite expects location writes and inferred cleanup to remain enabled.
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final mode in [
    'set',
    'clear',
    'newer queued location',
    'newer remote location',
    'old format',
    'malformed location',
    'ignored location mask',
    'changed audience after body ACK',
  ]) {
    test('ACK and pull preserve location intent: $mode', () async {
      final f = await _Fixture.start();
      f.remote['note']!['location'] = first.toJson();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      final desired = mode == 'clear' ? null : second;
      await f.edit(
        'note',
        'old draft',
        locationChanged: true,
        location: desired,
      );
      final id = await f.hold('note');
      if (mode == 'old format' || mode == 'malformed location') {
        final sqlite = await f.db.db;
        final old = (await f.db.listOutboxByMemoUid('note')).single;
        final payload = jsonDecode(old['payload'] as String) as Map;
        if (mode == 'old format') {
          payload.remove('location_before_edit');
        } else {
          payload['location'] = {'placeholder': 'not a legal clear'};
        }
        await sqlite.update(
          'outbox',
          {'payload': jsonEncode(payload)},
          where: 'id = ?',
          whereArgs: [id],
        );
      }
      final original = (await f.db.listOutboxByMemoUid('note')).single;
      await f.edit(
        'note',
        'new body',
        locationChanged: mode == 'newer queued location',
        location: mode == 'newer queued location' ? newer : desired,
      );
      if (mode == 'newer remote location') {
        f.remote['note']!['location'] = newer.toJson();
      }
      f.ignoreLocationPatch = mode == 'ignored location mask';
      f.changeAudienceAfterBody = mode == 'changed audience after body ACK';
      f.remote['control']!['content'] = 'pull applied';
      final patchesBeforePull = <int>[];
      f.onNormalList = () => patchesBeforePull.add(f.patches.length);
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.patches.map((p) => p.body['content']).whereType<String>(), [
        'new body',
      ]);
      expect(patchesBeforePull, [f.patches.length]);
      expect((await f.db.getMemoByUid('control'))!['content'], 'pull applied');
      final local = (await f.db.getMemoByUid('note'))!;
      expect(local['content'], 'new body');
      expect(f.remote['note']!['content'], 'new body');
      final rows = await f.db.listOutboxByMemoUid('note');
      final held = rows.singleWhere((row) => row['id'] == id);
      expect(held['payload'], original['payload']);
      expect(await f.db.retryOutboxErrors(memoUid: 'note'), 0);
      if (mode == 'set' || mode == 'clear') {
        expect(f.patches.last.mask, 'location');
        final patch = f.patches.last;
        expect(patch.body, {
          'name': 'memos/note',
          'location': desired?.toJson(),
        });
        expect(f.remote['note']!['location'], desired?.toJson());
        expect(local['location_lat'], desired?.latitude);
        expect(local['sync_state'], 0);
      } else if (mode == 'newer queued location') {
        expect(f.patches, hasLength(1));
        expect(f.remote['note']!['location'], newer.toJson());
        expect(local['location_lat'], newer.latitude);
        expect(local['sync_state'], 0);
      } else {
        expect(f.patches, hasLength(mode == 'ignored location mask' ? 2 : 1));
        expect(
          f.remote['note']!['location'],
          (mode == 'newer remote location' ? newer : first).toJson(),
        );
        expect(local['location_lat'], desired!.latitude);
        expect(local['sync_state'], isNot(0));
        final count = f.patches.length;
        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        expect(f.patches, hasLength(count));
      }
    });
  }

  test('a 2xx without a body ACK does not retire older queue intent', () async {
    final f = await _Fixture.start();
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.edit('note', 'old draft', locationChanged: true, location: second);
    final oldId = await f.hold('note');
    final old = (await f.db.listOutboxByMemoUid('note')).single;
    await f.edit('note', 'new body');
    f.ignoreBodyPatch = true;
    expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
    expect(f.patches.single.body['content'], 'new body');
    expect(f.remote['note']!['content'], 'seed body');
    final rows = await f.db.listOutboxByMemoUid('note');
    final retained = rows.singleWhere((r) => r['id'] == oldId);
    expect(retained['failure_code'], old['failure_code']);
    expect(retained['payload'], old['payload']);
    expect((await f.db.getMemoByUid('note'))!['location_lat'], second.latitude);
  });

  for (final mode in ['partial', 'explicit null', 'clear confirmed']) {
    test(
      'mixed PATCH handles body and location ACK independently: $mode',
      () async {
        final f = await _Fixture.start();
        f.remote['note']!['location'] = first.toJson();
        expect(await f.sync(), isA<MemoSyncSuccess>());
        await f.edit(
          'note',
          'held body',
          locationChanged: true,
          location: second,
        );
        final oldId = await f.hold('note');
        final old = (await f.db.listOutboxByMemoUid('note')).single;
        final wanted = mode == 'partial' ? newer : null;
        await f.edit(
          'note',
          'latest body',
          locationChanged: true,
          location: wanted,
        );
        final mixedId = (await f.db.listOutboxByMemoUid(
          'note',
        )).firstWhere((row) => row['id'] != oldId)['id'];
        f.ignoreMixedLocation = mode != 'clear confirmed';
        f.nullMixedLocationAck = mode == 'explicit null';
        f.remote['control']!['content'] = 'pull applied';
        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        expect(f.patches.single.body['content'], 'latest body');
        expect(f.patches.single.mask.split(','), contains('location'));
        expect(f.patches.single.body['location'], wanted?.toJson());
        final rows = await f.db.listOutboxByMemoUid('note');
        expect(
          rows.singleWhere((row) => row['id'] == oldId)['payload'],
          old['payload'],
        );
        expect(await f.db.retryOutboxErrors(memoUid: 'note'), 0);
        final local = (await f.db.getMemoByUid('note'))!;
        if (mode == 'clear confirmed') {
          expect(rows, hasLength(1));
          expect(local['sync_state'], 0);
        } else {
          expect(rows, hasLength(2));
          final outstanding = rows.singleWhere((row) => row['id'] != oldId);
          final payload = jsonDecode(outstanding['payload'] as String) as Map;
          expect(payload['superseded_location_source'], mixedId);
          expect(payload, isNot(contains('content')));
          expect(payload, containsPair('location', wanted?.toJson()));
          expect(local['sync_state'], isNot(0));
        }
        expect(local['location_lat'], wanted?.latitude);
        expect(local['content'], 'latest body');
        expect(
          (await f.db.getMemoByUid('control'))!['content'],
          'pull applied',
        );
        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        expect(f.patches, hasLength(1));
        expect(
          (await f.db.getMemoByUid('note'))!['location_lat'],
          wanted?.latitude,
        );
      },
    );
  }

  test(
    'mixed PATCH with a verifiable baseline retries only location',
    () async {
      final f = await _Fixture.start();
      f.remote['note']!['location'] = first.toJson();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.edit('note', 'new body', locationChanged: true, location: newer);
      f.ignoreMixedLocation = true;
      f.remote['control']!['content'] = 'pull applied';
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.patches.map((p) => p.body['content']), ['new body', null]);
      expect(f.patches.last.mask, 'location');
      expect(f.patches.last.body['location'], newer.toJson());
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      expect(f.remote['note']!['location'], newer.toJson());
      final local = (await f.db.getMemoByUid('note'))!;
      expect(local['location_lat'], newer.latitude);
      expect(local['sync_state'], 0);
      expect((await f.db.getMemoByUid('control'))!['content'], 'pull applied');
    },
  );

  test(
    'location from newer edit queued in flight wins over a partial ACK',
    () async {
      final f = await _Fixture.start();
      f.remote['note']!['location'] = first.toJson();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.edit(
        'note',
        'held draft',
        locationChanged: true,
        location: second,
      );
      final oldId = await f.hold('note');
      await f.edit(
        'note',
        'middle body',
        locationChanged: true,
        location: newer,
      );
      f.ignoreMixedLocation = true;
      f.afterMixedPatch = () async {
        f.afterMixedPatch = null;
        f.ignoreMixedLocation = false;
        await f.edit(
          'note',
          'newest body',
          locationChanged: true,
          location: null,
        );
      };
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.patches.map((p) => p.body['content']), [
        'middle body',
        'newest body',
      ]);
      expect((await f.db.listOutboxByMemoUid('note')).single['id'], oldId);
      expect(f.remote['note']!.containsKey('location'), isFalse);
      final local = (await f.db.getMemoByUid('note'))!;
      expect(local['content'], 'newest body');
      expect(local['location_lat'], isNull);
      expect(local['sync_state'], 0);
    },
  );

  for (final mode in [
    'missing set location',
    'wrong set location',
    'wrong uid',
    'malformed set location',
    'null clear ACK',
    'confirmed set',
    'confirmed clear',
  ]) {
    test('fresh location-only edit needs a tagged ACK: $mode', () async {
      final f = await _Fixture.start();
      f.remote['note']!['location'] = first.toJson();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.edit('note', 'older body');
      final oldId = await f.hold('note');
      await f.edit(
        'note',
        'latest body',
        locationChanged: true,
        location: second,
      );
      final wanted = mode.contains('clear') ? null : newer;
      int? freshId;
      f.ignoreMixedLocation = true;
      f.afterMixedPatch = () async {
        await f.edit(
          'note',
          'latest body',
          locationChanged: true,
          location: wanted,
        );
        final row = (await f.db.listOutboxByMemoUid('note')).firstWhere(
          (row) =>
              (jsonDecode(row['payload'] as String)
                  as Map)['content_changed'] ==
              false,
        );
        freshId = row['id'] as int;
      };
      final confirmed = mode.startsWith('confirmed');
      f.ignoreLocationPatch = !confirmed;
      f.locationOnlyAck = (memo) => switch (mode) {
        'missing set location' => {...memo}..remove('location'),
        'wrong uid' => {
          ...memo,
          'name': 'memos/control',
          'location': wanted!.toJson(),
        },
        'malformed set location' => {
          ...memo,
          'location': {'placeholder': 1},
        },
        'null clear ACK' => {...memo, 'location': null},
        _ => memo,
      };
      f.remote['control']!['content'] = 'first pull applied';
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.patches.map((p) => p.body['content']), ['latest body', null]);
      expect(
        f.patches.last.mask.split(','),
        unorderedEquals(['update_time', 'location']),
      );
      expect(f.patches.last.body['name'], 'memos/note');
      expect(f.patches.last.body, containsPair('location', wanted?.toJson()));
      final rows = await f.db.listOutboxByMemoUid('note');
      expect(freshId, isNotNull);
      expect(
        rows.map((row) => row['id']),
        unorderedEquals([oldId, if (!confirmed) freshId]),
      );
      final local = (await f.db.getMemoByUid('note'))!;
      expect(local['content'], 'latest body');
      expect(local['location_lat'], wanted?.latitude);
      expect(local['sync_state'], confirmed ? 0 : 2);
      expect(
        (await f.db.getMemoByUid('control'))!['content'],
        'first pull applied',
      );

      if (!confirmed) {
        await f.db.retryOutboxItem(freshId!);
        f.ignoreLocationPatch = false;
        f.locationOnlyAck = null;
        f.remote['control']!['content'] = 'retry pull applied';
        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        expect(f.patches.map((p) => p.body['content']), [
          'latest body',
          null,
          null,
        ]);
        expect((await f.db.listOutboxByMemoUid('note')).single['id'], oldId);
        expect(
          (await f.db.getMemoByUid('note'))!['location_lat'],
          wanted?.latitude,
        );
        expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
        expect(
          (await f.db.getMemoByUid('control'))!['content'],
          'retry pull applied',
        );
      }
    });
  }

  test('fresh location ACK retires older held location recovery', () async {
    final f = await _Fixture.start();
    f.remote['note']!['location'] = first.toJson();
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.edit(
      'note',
      'latest body',
      locationChanged: true,
      location: second,
    );
    f.ignoreMixedLocation = true;
    f.ignoreLocationPatch = true;
    expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
    final held = (await f.db.listOutboxByMemoUid('note')).single;
    expect(
      jsonDecode(held['payload'] as String),
      contains('superseded_location_source'),
    );

    await f.edit('note', 'latest body', locationChanged: true, location: newer);
    f.ignoreLocationPatch = false;
    f.remote['control']!['content'] = 'pull after newer ACK';
    await f.sync();
    expect(f.patches.map((p) => p.body['content']), [
      'latest body',
      null,
      null,
    ]);
    expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
    expect((await f.db.getMemoByUid('note'))!['location_lat'], newer.latitude);
    expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
    expect(
      (await f.db.getMemoByUid('control'))!['content'],
      'pull after newer ACK',
    );
  });

  test(
    'unconfirmed location without a body snapshot protects the next pull',
    () async {
      final f = await _Fixture.start();
      f.remote['note']!['location'] = first.toJson();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.edit('note', 'seed body', locationChanged: true, location: newer);
      final row = (await f.db.listOutboxByMemoUid('note')).single;
      final id = row['id'] as int;
      await (await f.db.db).update(
        'outbox',
        {
          'payload': jsonEncode({'uid': 'note', 'location': newer.toJson()}),
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      f.ignoreLocationPatch = true;
      f.remote['control']!['content'] =
          'pull applied despite unconfirmed location';
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      // A persisted false-clean row must still get location protection from
      // the unfinished outbox work, not from its old sync_state flag.
      await f.db.updateMemoSyncState('note', syncState: 0);
      f.remote['control']!['content'] = 'next pull applied';
      await f.sync();
      expect(f.patches.single.mask, 'location');
      expect((await f.db.listOutboxByMemoUid('note')).single['id'], id);
      expect(
        (await f.db.getMemoByUid('note'))!['location_lat'],
        newer.latitude,
      );
      expect(
        (await f.db.getMemoByUid('control'))!['content'],
        'next pull applied',
      );
    },
  );

  for (final mode in ['first page', 'last page', 'confirmed owner']) {
    test('tagged ARCHIVED cleanup requires owner on every page: $mode', () async {
      final f = await _Fixture.start();
      final note = f.remote['note']!..['state'] = 'ARCHIVED';
      f.addRemote('clean-archive', 'also missing later');
      final clean = f.remote['clean-archive']!
        ..['state'] = 'ARCHIVED'
        ..['visibility'] = 'PUBLIC';
      final control = f.remote['control']!..['state'] = 'ARCHIVED';
      f.normalPage = (_) => {'memos': []};
      f.archivedPage = (_) => {
        'memos': [note, control, clean],
      };
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.edit('note', 'older body');
      final oldId = await f.hold('note');
      await f.edit('note', 'latest body');
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      f.remote.remove('note');
      f.remote.remove('clean-archive');
      f.reads.clear();
      f.authReads = 0;
      control['content'] = 'archive pull applied';
      final pageTokens = <String?>[];
      final firstPage = [
        for (var i = 0; i < 300; i++)
          {
            ...control,
            'name': 'memos/page-$i',
            if (i == 0 && mode == 'first page') 'creator': 'users/2',
          },
      ];
      final other = {...control, 'name': 'memos/foreign', 'creator': 'users/2'};
      // The server returns by name the memos it lists.
      for (final listed in firstPage) {
        f.remote[(listed['name'] as String).split('/').last] = listed;
      }
      f.archivedPage = (token) {
        pageTokens.add(token);
        return token == null
            ? {'memos': firstPage, 'nextPageToken': 'next'}
            : {
                'memos': [control, if (mode == 'last page') other],
              };
      };
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(pageTokens, [null, 'next']);
      expect(
        (await f.db.getMemoByUid('control'))!['content'],
        'archive pull applied',
      );
      expect(await f.db.getMemoByUid('foreign'), isNull);
      final confirmed = mode == 'confirmed owner';
      expect(await f.db.getMemoByUid('note'), confirmed ? isNull : isNotNull);
      expect(
        await f.db.getMemoByUid('clean-archive'),
        confirmed ? isNull : isNotNull,
      );
      // The clean note is read by name before it leaves; the one with review
      // history by the strict read. Then a listed memo only its author reads
      // is read: the session is still the author's.
      expect(
        f.reads,
        confirmed ? ['clean-archive', 'note', 'page-0'] : isEmpty,
      );
      expect(
        await f.serverRemovedInRecycleBin(),
        confirmed ? unorderedEquals(['clean-archive', 'note']) : isEmpty,
      );
      // One auth request verifies the session for the normal visibility policy;
      // archive history must not ask for cleanup evidence on a rejected scan.
      // Once memos read as gone, both checks are made again before any moves.
      expect(f.authReads, confirmed ? 4 : 1);
      expect((await f.db.listOutboxByMemoUid('note')).single['id'], oldId);
    });
  }

  for (final mode in [
    'HTML proxy',
    'route 404',
    'wrong detail',
    'no list',
    'null list',
    'bad entry',
    'null token',
    'numeric token',
    'bad first page',
    'duplicate memo',
    'wrong account',
    'auth identity without tagged name',
    'official empty list',
    'official final page with omitted token',
    'official normal page with another creator',
    'draft enqueued during GetMemo',
    'location enqueued during GetMemo',
  ]) {
    test('archive-only cleanup requires tagged evidence: $mode', () async {
      final f = await _Fixture.start();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.edit('note', 'held draft');
      final id = await f.hold('note');
      final original = (await f.db.listOutboxByMemoUid('note')).single;
      await f.edit('note', 'synced body');
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      await f.db.upsertMemoRelationsCache('note', relationsJson: '[{}]');
      f.remote.remove('note');
      final control = f.remote['control']!;
      control['content'] = 'pull reached SQLite';
      f.reads.clear();
      f.missingMemoMode = mode;
      if (mode == 'wrong account') f.authUser = 'users/2';
      if (mode == 'auth identity without tagged name') f.authUser = null;
      f.normalPage = (token) => switch (mode) {
        'no list' => <String, Object?>{},
        'null list' => {'memos': null},
        'bad entry' => {
          'memos': [control, 7],
        },
        'null token' => {
          'memos': [control],
          'nextPageToken': null,
        },
        'numeric token' when token == null => {
          'memos': [control],
          'nextPageToken': 7,
        },
        'bad first page' when token == null => {
          'memos': [7],
          'nextPageToken': 'second-page',
        },
        'duplicate memo' => {
          'memos': [control, control],
        },
        'official empty list' => {'memos': [], 'nextPageToken': ''},
        'official final page with omitted token' => {
          'memos': [control],
        },
        'official normal page with another creator' => {
          'memos': [
            control,
            {
              ...control,
              'name': 'memos/foreign-normal',
              'creator': 'users/2',
              'visibility': 'PUBLIC',
            },
          ],
        },
        _ => {
          'memos': [control],
          'nextPageToken': '',
        },
      };
      if (mode.endsWith('during GetMemo')) {
        f.onMissingMemo = () async {
          final isLocation = mode.startsWith('location');
          await f.edit(
            'note',
            isLocation ? 'synced body' : 'unsent body',
            locationChanged: isLocation,
            location: newer,
          );
          await f.db.updateMemoSyncState('note', syncState: 0);
        };
      }
      await f.sync();
      final note = await f.db.getMemoByUid('note');
      // A list that leaves `control` out is only a reason to read it by
      // name; the server still has it, so it stays.
      final leavesControlOut = const {
        'no list',
        'null list',
        'official empty list',
      }.contains(mode);
      expect(await f.db.getMemoByUid('control'), isNotNull);
      if (mode.startsWith('official')) {
        expect(note, isNull);
        expect(await f.db.getMemoRelationsCacheJson('note'), isNull);
        // Where the list named `control`, it is read after the note: the
        // session is still its author's.
        expect(
          f.reads,
          leavesControlOut ? ['control', 'note'] : ['note', 'control'],
        );
        expect(await f.serverRemovedInRecycleBin(), ['note']);
      } else {
        expect(note, isNotNull);
        expect(await f.db.getMemoRelationsCacheJson('note'), isNotNull);
        if (mode == 'draft enqueued during GetMemo') {
          expect(note!['content'], 'unsent body');
        } else if (mode == 'location enqueued during GetMemo') {
          expect(note!['location_lat'], newer.latitude);
        } else if (mode != 'HTML proxy' &&
            mode != 'route 404' &&
            mode != 'wrong detail') {
          expect(f.reads, [if (leavesControlOut) 'control']);
        }
        expect(await f.serverRemovedInRecycleBin(), isEmpty);
      }
      if (mode == 'bad first page') {
        expect(
          (await f.db.getMemoByUid('control'))!['content'],
          'pull reached SQLite',
        );
      }
      final retained = (await f.db.listOutboxByMemoUid(
        'note',
      )).singleWhere((row) => row['id'] == id);
      expect(retained['payload'], original['payload']);
      await f.db.retryOutboxItem(id);
      final afterRetry = (await f.db.listOutboxByMemoUid(
        'note',
      )).singleWhere((row) => row['id'] == id);
      expect(afterRetry, retained);
    });
  }

  test(
    'only completed pull prunes review-only note, not active drafts',
    () async {
      final f = await _Fixture.start();
      f.addRemote('draft', 'draft before');
      f.addRemote('metadata', 'metadata before');
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.edit('note', 'old draft');
      final oldId = await f.hold('note');
      final old = (await f.db.listOutboxByMemoUid('note')).single;
      await f.edit('note', 'new body');
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.patches.map((p) => p.body['content']), ['new body']);
      await f.db.upsertMemoRelationsCache('note', relationsJson: '[{}]');
      await f.edit('draft', 'unsent body');
      final draftId = await f.hold('draft');
      // A metadata-only edit can have no pending body and a false-clean row.
      await f.edit(
        'metadata',
        'metadata before',
        locationChanged: true,
        location: second,
      );
      final metadataId = await f.hold('metadata');
      await f.db.updateMemoSyncState('metadata', syncState: 0);
      // A full state listing can still omit an item that exists under another
      // server scope; a successful GetMemo is a non-deletion control.
      f.omitFromIndex.add('note');
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(await f.db.getMemoByUid('note'), isNotNull);
      for (final uid in ['note', 'draft', 'metadata']) {
        f.remote.remove(uid);
      }
      f.reads.clear();
      f.interruptNormalList = true;
      await f.sync();
      expect(f.interruptedRequests, greaterThan(0));
      expect(await f.db.getMemoByUid('note'), isNotNull);
      expect(await f.db.getMemoRelationsCacheJson('note'), isNotNull);
      expect(f.reads, isNot(contains('note')));
      f.interruptNormalList = false;
      f.remote['control']!['content'] = 'complete pull';
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect((await f.db.getMemoByUid('control'))!['content'], 'complete pull');
      expect(await f.db.getMemoByUid('note'), isNull);
      // `control` is read after it: the session is still its author's.
      expect(f.reads, ['note', 'control']);
      expect(await f.db.getMemoRelationsCacheJson('note'), isNull);
      final retained = (await f.db.listOutboxByMemoUid('note')).single;
      expect(retained['id'], oldId);
      expect(retained['payload'], old['payload']);
      expect(await f.db.retryOutboxErrors(memoUid: 'note'), 0);
      expect((await f.db.getMemoByUid('draft'))!['content'], 'unsent body');
      expect((await f.db.listOutboxByMemoUid('draft')).single['id'], draftId);
      expect(
        (await f.db.getMemoByUid('metadata'))!['location_lat'],
        second.latitude,
      );
      expect(
        (await f.db.listOutboxByMemoUid('metadata')).single['id'],
        metadataId,
      );
    },
  );
}

class _Fixture {
  _Fixture(this.server, this.db);

  final HttpServer server;
  final AppDatabase db;
  final remote = <String, Map<String, Object?>>{};
  final patches = <({String mask, Map<String, dynamic> body})>[];
  final reads = <String>[];
  final omitFromIndex = <String>{};
  late final ProviderContainer container;
  late final RemoteSyncController controller;
  bool interruptNormalList = false;
  bool ignoreLocationPatch = false;
  bool ignoreMixedLocation = false;
  bool nullMixedLocationAck = false;
  Map<String, Object?> Function(Map<String, Object?>)? locationOnlyAck;
  bool ignoreBodyPatch = false;
  bool changeAudienceAfterBody = false;
  int interruptedRequests = 0;
  void Function()? onNormalList;
  Object Function(String? token)? normalPage;
  Object Function(String? token)? archivedPage;
  Future<void> Function()? onMissingMemo;

  /// The uids of the recycle-bin entries sync made for notes the server
  /// deleted.
  Future<List<String>> serverRemovedInRecycleBin() async => [
    for (final row in await db.listRecycleBinItems())
      if ((row['payload_json'] as String).contains('"origin":"remote_delete"'))
        row['memo_uid'] as String,
  ];
  String missingMemoMode = '';
  String? authUser = 'users/1';
  int authReads = 0;
  Future<void> Function()? afterMixedPatch;

  static Future<_Fixture> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final name = uniqueDbName('v031_superseded_fields');
    final db = AppDatabase(dbName: name);
    final f = _Fixture(server, db);
    f.addRemote('note', 'seed body');
    f.addRemote('control', 'before pull');
    server.listen(f.handle);
    f.container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    f.controller = RemoteSyncController(
      db: db,
      api: MemoApiFacade.authenticated(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        personalAccessToken: 'fixture-only',
        version: MemoApiVersion.v031,
      ),
      currentUserName: 'users/1',
      syncStatusTracker: SyncStatusTracker(),
      syncQueueProgressTracker: SyncQueueProgressTracker(),
      imageBedRepository: ImageBedSettingsRepository(
        const FlutterSecureStorage(),
        accountKey: 'fixture',
      ),
      attachmentPreprocessor: _NoAttachmentWork(),
    );
    addTearDown(() async {
      f.controller.dispose();
      f.container.dispose();
      await server.close(force: true);
      await db.close();
      await deleteTestDatabase(name);
    });
    return f;
  }

  void addRemote(String uid, String content) {
    remote[uid] = {
      'name': 'memos/$uid',
      'content': content,
      'creator': 'users/1',
      'visibility': 'PRIVATE',
      'pinned': false,
      'state': 'NORMAL',
      'createTime': '2026-03-13T18:00:00Z',
      'updateTime': '2026-03-13T18:00:00Z',
    };
  }

  Future<MemoSyncResult> sync() =>
      HttpOverrides.runWithHttpOverrides(controller.syncNow, _RealHttp());

  Future<void> edit(
    String uid,
    String content, {
    bool locationChanged = false,
    MemoLocation? location,
  }) async {
    final draft = LocalMemo.fromDb((await db.getMemoByUid(uid))!);
    await container
        .read(memoMutationServiceProvider)
        .saveEditedMemo(
          existing: draft,
          uid: uid,
          content: content,
          visibility: draft.visibility,
          pinned: draft.pinned,
          state: draft.state,
          createTime: draft.createTime,
          now: DateTime.utc(2026, 11),
          tags: const [],
          attachments: const [],
          location: locationChanged ? location : draft.location,
          locationChanged: locationChanged,
          relationCount: 0,
          hasPrimaryChanges: false,
          attachmentsToDelete: const [],
          includeRelations: false,
          relations: const [],
          shouldSyncAttachments: false,
          hasPendingAttachments: false,
          pendingAttachments: const [],
        );
  }

  Future<int> hold(String uid) async {
    final row = (await db.listOutboxByMemoUid(uid)).single;
    final id = row['id'] as int;
    await db.markOutboxQuarantined(
      id,
      error: 'fixture hold',
      failureCode: 'remote_memo_visibility_conflict',
      failureKind: 'remote_conflict',
    );
    return id;
  }

  Future<void> handle(HttpRequest request) async {
    final path = request.uri.path;
    final query = request.uri.queryParameters;
    Object body = <String, Object?>{};
    var status = 200;
    var contentType = ContentType.json;
    if (path == '/api/v1/auth/me') {
      authReads++;
      body = {
        'user': {
          if (authUser == null) 'id': 1 else 'name': authUser,
          'username': 'fixture',
        },
      };
    } else if (path == '/api/v1/memos') {
      final archived =
          query['state'] == 'ARCHIVED' ||
          (query['filter']?.contains('ARCHIVED') ?? false);
      if (!archived) onNormalList?.call();
      if (archived) {
        body = archivedPage?.call(query['pageToken']) ?? {'memos': []};
      } else if (normalPage case final page?) {
        body = page(query['pageToken']);
      } else if (query['pageToken'] == 'not-complete') {
        interruptedRequests++;
        status = 503;
      } else {
        body = {
          'memos': [
            for (final entry in remote.entries)
              if (!omitFromIndex.contains(entry.key)) entry.value,
          ],
          if (interruptNormalList) 'nextPageToken': 'not-complete',
        };
      }
    } else if (path.startsWith('/api/v1/memos/')) {
      final uid = request.uri.pathSegments.last;
      final memo = remote[uid];
      if (request.method == 'GET') reads.add(uid);
      if (memo == null) {
        status = 404;
        await onMissingMemo?.call();
        body = switch (missingMemoMode) {
          'route 404' => {'code': 5, 'message': 'Not Found', 'details': []},
          'wrong detail' => {
            'code': 5,
            'message': 'memo not found',
            'details': [{}],
          },
          _ => {'code': 5, 'message': 'memo not found', 'details': []},
        };
        if (missingMemoMode == 'HTML proxy') {
          contentType = ContentType.html;
          body = '<html>Not Found</html>';
        }
      } else {
        if (request.method == 'PATCH') {
          final patch =
              jsonDecode(await utf8.decoder.bind(request).join())
                  as Map<String, dynamic>;
          final mask = query['updateMask']!;
          patches.add((mask: mask, body: patch));
          final mixed =
              patch.containsKey('content') && patch.containsKey('location');
          final locationOnly = !mixed && patch.containsKey('location');
          if (!(ignoreLocationPatch && locationOnly) &&
              !(ignoreBodyPatch && patch.containsKey('content'))) {
            memo.addAll({...patch}..remove('location'));
            if (patch.containsKey('location') &&
                !(mixed && ignoreMixedLocation)) {
              if (patch['location'] == null) {
                memo.remove('location');
              } else {
                memo['location'] = patch['location'];
              }
            }
          }
          if (changeAudienceAfterBody && patch.containsKey('content')) {
            memo['visibility'] = 'PUBLIC';
          }
          if (mixed) await afterMixedPatch?.call();
          body = mixed && nullMixedLocationAck
              ? {...memo, 'location': null}
              : locationOnly && locationOnlyAck != null
              ? locationOnlyAck!(memo)
              : memo;
        } else {
          body = memo;
        }
      }
    } else {
      status = 404;
    }
    request.response
      ..statusCode = status
      ..headers.contentType = contentType
      ..write(contentType == ContentType.json ? jsonEncode(body) : body);
    await request.response.close();
  }
}

class _RealHttp extends HttpOverrides {}

class _NoAttachmentWork implements AttachmentPreprocessor {
  @override
  Future<AttachmentPreprocessResult> preprocess(
    AttachmentPreprocessRequest request,
  ) async => fail('No attachment work is expected');
}
