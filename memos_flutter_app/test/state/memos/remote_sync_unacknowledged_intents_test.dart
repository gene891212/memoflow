import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/attachments/attachment_preprocessor.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/db/update_memo_outbox_payload.dart';
import 'package:memos_flutter_app/data/logs/sync_queue_progress_tracker.dart';
import 'package:memos_flutter_app/data/logs/sync_status_tracker.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/attachment.dart';
import 'package:memos_flutter_app/data/models/image_bed_settings.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/models/memo_location.dart';
import 'package:memos_flutter_app/data/models/memo_version.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/data/repositories/image_bed_settings_repository.dart';
import 'package:memos_flutter_app/state/memos/memo_mutation_service.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';
import 'package:memos_flutter_app/state/memos/memo_timeline_provider.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_controller.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_models.dart';
import 'package:memos_flutter_app/state/system/database_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

import '../../test_support.dart';

part 'remote_sync_settled_queue_cases.dart';
part 'remote_sync_superseded_intents_cases.dart';

/// A locally changed field is never marked synced, and never overwritten by a
/// pull, unless a request carrying its local value was acknowledged. Removing,
/// replacing, retrying or rebuilding a queued task must not lose a field
/// intent. These tests observe the requests the sync worker actually sends.

const _here = MemoLocation(placeholder: 'here', latitude: 1, longitude: 2);

/// Families without the v0.31 guarded-write pilot, newest and oldest of the
/// `updateMask` route family.
const _unguarded = <({MemoApiVersion api, String server})>[
  (api: MemoApiVersion.v030, server: '0.30.0'),
  (api: MemoApiVersion.v025, server: '0.25.0'),
];

/// Families that write a pin through a request of its own, apart from the
/// rest of a memo.
const _pinApart = <({MemoApiVersion api, String server})>[
  (api: MemoApiVersion.v023, server: '0.23.0'),
  (api: MemoApiVersion.v022, server: '0.22.0'),
  (api: MemoApiVersion.v021, server: '0.21.0'),
];

/// Every route family that records which fields a task still owes.
const _recordingFields = <({MemoApiVersion api, String server})>[
  ..._unguarded,
  (api: MemoApiVersion.v024, server: '0.24.0'),
  ..._pinApart,
];

const _notInAVersionRestore = {
  'state',
  'create_time',
  'display_time',
  'relations',
};

/// The newest family without the pilot and the pilot itself.
const _both = <({MemoApiVersion api, String server})>[
  (api: MemoApiVersion.v030, server: '0.30.0'),
  (api: MemoApiVersion.v031, server: '0.31.0'),
];

/// Families whose queued writes were guarded while they were a pilot. On
/// desktop 0.31 keeps the queue semantics of the build before field intents;
/// the calendar releases record field intents like 0.30.
const _guarded = <({MemoApiVersion api, String server})>[
  (api: MemoApiVersion.v031, server: '0.31.0'),
  (api: MemoApiVersion.v26113, server: '26.11.3'),
];

const _relationToOther = <Map<String, dynamic>>[
  {
    'relatedMemo': {'name': 'memos/other'},
    'type': 'REFERENCE',
  },
];

Set<String> _maskOf(_Write write) => (write.query['updateMask'] ?? '')
    .split(',')
    .where((field) => field.isNotEmpty)
    .toSet();

/// Puts [item] in the recycle bin, where the screen that restores it found
/// it: an entry the bin does not hold is not restored.
Future<RecycleBinItem> _inBin(AppDatabase db, RecycleBinItem item) async {
  final id = await db.insertRecycleBinItem(
    itemType: item.type == RecycleBinItemType.memo ? 'memo' : 'attachment',
    memoUid: item.memoUid,
    summary: item.summary,
    payloadJson: jsonEncode(item.payload),
    deletedTime: item.deletedTime.millisecondsSinceEpoch,
    expireTime: item.expireTime.millisecondsSinceEpoch,
  );
  expect(id, item.id);
  return item;
}

Map<String, dynamic> _payloadOf(Map<String, dynamic> row) =>
    (jsonDecode(row['payload'] as String) as Map).cast<String, dynamic>();

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  _supersededIntentCases();
  _unwrittenPinCases();
  _attachmentRetryCases();
  _settledQueueCases(() => support);
  _serverFamilyCases();
  _imageHostCases(() => support);

  group('a failed task is retried or deleted', () {
    for (final v in _unguarded) {
      test('${v.server}: retrying a failed body edit keeps the body when a '
          'later audience edit is queued', () async {
        final f = await _Fixture.start(v.api, v.server);
        final failed = await f.failBodyEdit('edited body');
        await f.editBody('note', 'edited body', visibility: 'PUBLIC');

        await f.queue.retryItem(f.queueItem(failed));
        await f.sync();

        expect(f.remote['note']!['content'], 'edited body');
        expect(f.remote['note']!['visibility'], 'PUBLIC');
        final local = (await f.db.getMemoByUid('note'))!;
        expect(local['content'], 'edited body');
        expect(local['visibility'], 'PUBLIC');
        expect(local['sync_state'], 0);
        expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      });

      test('${v.server}: deleting a failed body edit keeps the body when a '
          'later audience edit is queued', () async {
        final f = await _Fixture.start(v.api, v.server);
        final failed = await f.failBodyEdit('edited body');
        await f.editBody('note', 'edited body', visibility: 'PUBLIC');

        await f.queue.deleteItem(f.queueItem(failed));
        final rows = await f.db.listOutboxByMemoUid('note');
        expect(rows, hasLength(1), reason: 'the later edit carries the body');
        await f.sync();

        expect(f.remote['note']!['content'], 'edited body');
        expect(f.remote['note']!['visibility'], 'PUBLIC');
        final local = (await f.db.getMemoByUid('note'))!;
        expect(local['content'], 'edited body');
        expect(local['sync_state'], 0);
        expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      });

      for (final action in const ['retrying', 'deleting']) {
        Future<void> expectBodyDeliveredOnce(_Fixture f) async {
          expect(
            [
              for (final patch in f.memoPatches)
                _maskOf(patch)..remove('update_time'),
            ],
            [
              {'visibility'},
              {'content'},
            ],
          );
          expect(f.remote['note']!['content'], 'edited body');
          expect(f.remote['note']!['visibility'], 'PUBLIC');
          final local = (await f.db.getMemoByUid('note'))!;
          expect(local['content'], 'edited body');
          expect(local['visibility'], 'PUBLIC');
          expect(local['sync_state'], 0);
          expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
        }

        test('${v.server}: $action a failed body edit keeps the body when '
            'the later audience edit is being sent', () async {
          final f = await _Fixture.start(v.api, v.server);
          final failed = await f.failBodyEdit('edited body');
          await f.editBody('note', 'edited body', visibility: 'PUBLIC');
          f.writes.clear();
          final response = f.holdNextMemoPatch();
          final syncing = f.sync();
          await f.memoPatchArrived.future;

          await f.tap(action, failed);
          response.complete();
          await syncing;
          await f.sync();

          await expectBodyDeliveredOnce(f);
        });

        test('${v.server}: $action a failed body edit keeps the body when '
            'the app was closed while the later audience edit was being '
            'sent', () async {
          final f = await _Fixture.start(v.api, v.server);
          final failed = await f.failBodyEdit('edited body');
          await f.editBody('note', 'edited body', visibility: 'PUBLIC');
          // The task stays claimed until the next sync starts.
          await (await f.db.db).update(
            'outbox',
            {'state': AppDatabase.outboxStateRunning},
            where: 'id = ?',
            whereArgs: [(await f.db.listOutboxByMemoUid('note')).last['id']],
          );
          f.writes.clear();

          await f.tap(action, failed);
          await f.sync();
          await f.sync();

          await expectBodyDeliveredOnce(f);
        });
      }

      for (final action in const ['retrying', 'deleting']) {
        test('${v.server}: $action a failed body edit sends nothing more '
            'when the later edit delivered its body and is linking its '
            'relations', () async {
          final f = await _Fixture.start(v.api, v.server);
          f.addRemote('other', 'other body');
          final failed = await f.failBodyEdit('edited body');
          await f.editBody('note', 'second body', relations: _relationToOther);
          f.writes.clear();
          final response = f.holdNextRelationWrite();
          final syncing = f.sync();
          await f.relationWriteArrived.future;
          expect(f.remote['note']!['content'], 'second body');
          // Another device edits the memo meanwhile.
          f.remote['note']!['content'] = 'other device body';

          await f.tap(action, failed);
          // The body the later edit delivered already gave the failed one
          // up. A retry finds nothing to send and leaves its record.
          final records = action == 'retrying'
              ? [AppDatabase.outboxFailureSupersededMemoBody]
              : const <String>[];
          expect(
            await f.db.listOutboxByMemoUid('note'),
            hasLength(1 + records.length),
          );
          response.complete();
          await syncing;
          await f.sync();

          expect(f.memoPatches, hasLength(1));
          expect(f.relationWrites, 1);
          expect(f.remote['note']!['content'], 'other device body');
          final local = (await f.db.getMemoByUid('note'))!;
          expect(local['content'], 'other device body');
          expect(local['sync_state'], 0);
          expect(
            (await f.db.listOutboxByMemoUid(
              'note',
            )).map((row) => row['failure_code']),
            records,
          );
        });
      }

      test('${v.server}: a body sent behind a running task does not set the '
          'edit time back behind a pin queued in between', () async {
        final f = await _Fixture.start(v.api, v.server);
        final failed = await f.failBodyEdit('edited body');
        await f.editBody('note', 'edited body', visibility: 'PUBLIC');
        f.writes.clear();
        final response = f.holdNextMemoPatch();
        final syncing = f.sync();
        await f.memoPatchArrived.future;
        await f.service.updateMemo(await f.local('note'), pinned: true);

        await f.tap('deleting', failed);
        response.complete();
        await syncing;
        await f.sync();

        expect(f.memoPatches.map(_maskOf), [
          {'visibility', 'update_time'},
          {'pinned', 'update_time'},
          {'content'},
        ]);
        expect(f.remote['note']!['content'], 'edited body');
        expect(
          f.remote['note']!['updateTime'],
          (f.memoPatches[1].body as Map)['updateTime'],
        );
        expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      });

      test('${v.server}: saving a locally changed memo that no queued task '
          'carries sends its fields', () async {
        final f = await _Fixture.start(v.api, v.server);
        await f.makeLocalOnlyChange(content: 'local only body');

        await f.editBody('note', 'local only body');
        await f.sync();

        // What the editor sent before intents were recorded, and no more.
        expect(_maskOf(f.memoPatches.single)..remove('update_time'), {
          'content',
          'visibility',
          'pinned',
        });
        expect(f.remote['note']!['content'], 'local only body');
        final local = (await f.db.getMemoByUid('note'))!;
        expect(local['content'], 'local only body');
        expect(local['sync_state'], 0);
      });
    }

    for (final v in _both) {
      test(
        '${v.server}: deleting the only failed body edit gives the edit '
        'up; the pull adopts the server and a later pin sends only the pin',
        () async {
          final f = await _Fixture.start(v.api, v.server);
          final failed = await f.failBodyEdit('edited body');

          await f.queue.deleteItem(f.queueItem(failed));
          expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
          expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
          f.remote['note']!['content'] = 'other device body';
          await f.sync();
          expect(
            (await f.db.getMemoByUid('note'))!['content'],
            'other device body',
          );
          f.writes.clear();

          await f.service.updateMemo(await f.local('note'), pinned: true);
          await f.sync();

          expect(_maskOf(f.memoPatches.single)..remove('update_time'), {
            'pinned',
          });
          expect(f.remote['note']!['content'], 'other device body');
          expect(f.remote['note']!['pinned'], true);
          final local = (await f.db.getMemoByUid('note'))!;
          expect(local['content'], 'other device body');
          expect(local['pinned'], 1);
          expect(local['sync_state'], 0);
          expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
        },
      );

      test('${v.server}: deleting a failed body edit gives it up when only a '
          'pin is queued after it', () async {
        final f = await _Fixture.start(v.api, v.server);
        final failed = await f.failBodyEdit('edited body');
        await f.service.updateMemo(await f.local('note'), pinned: true);

        await f.queue.deleteItem(f.queueItem(failed));
        final pin = (await f.db.listOutboxByMemoUid('note')).single;
        expect(_payloadOf(pin).keys, {'uid', 'pinned', 'update_time'});
        f.writes.clear();
        await f.sync();

        expect(_maskOf(f.memoPatches.single)..remove('update_time'), {
          'pinned',
        });
        expect(f.remote['note']!['content'], 'seed body');
        expect(f.remote['note']!['pinned'], true);
        final local = (await f.db.getMemoByUid('note'))!;
        expect(local['content'], 'seed body', reason: 'the pull adopts it');
        expect(local['pinned'], 1);
        expect(local['sync_state'], 0);
        expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      });
    }

    test(
      '0.30.0: deleting a failed pin after the body was accepted gives '
      'the pin up; a later audience change does not resend the body',
      () async {
        final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
        await f.service.updateMemo(await f.local('note'), pinned: true);
        f.failPatchStatus = 400;
        await f.sync();
        final failed = (await f.db.listOutboxByMemoUid('note')).single;
        await f.editBody('note', 'new body');
        await f.sync();
        expect(f.remote['note']!['content'], 'new body');
        expect((await f.db.getMemoByUid('note'))!['sync_state'], isNot(0));

        await f.queue.deleteItem(f.queueItem(failed));
        expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
        f.remote['note']!['content'] = 'other device body';
        await f.sync();
        expect(
          (await f.db.getMemoByUid('note'))!['content'],
          'other device body',
        );
        f.writes.clear();

        await f.editBody('note', 'other device body', visibility: 'PUBLIC');
        await f.sync();

        expect(_maskOf(f.memoPatches.single)..remove('update_time'), {
          'visibility',
        });
        expect(f.remote['note']!['content'], 'other device body');
        expect(f.remote['note']!['visibility'], 'PUBLIC');
      },
    );

    test('0.31.0: deleting an edit held by an audience conflict lets the memo '
        'sync again', () async {
      final f = await _Fixture.start(MemoApiVersion.v031, '0.31.0');
      f.remote['note']!['visibility'] = 'PUBLIC'; // changed on another device
      await f.service.updateMemoContent(await f.local('note'), 'edited body');
      await f.sync();
      final held = (await f.db.listOutboxByMemoUid('note')).single;
      expect(held['failure_code'], 'remote_memo_visibility_conflict');

      await f.queue.deleteItem(f.queueItem(held));
      await f.sync();
      var local = (await f.db.getMemoByUid('note'))!;
      expect(local['content'], 'seed body');
      expect(local['visibility'], 'PUBLIC');
      expect(local['sync_state'], 0);
      f.writes.clear();

      await f.service.updateMemo(await f.local('note'), pinned: true);
      await f.sync();

      expect(_maskOf(f.memoPatches.single)..remove('update_time'), {'pinned'});
      expect(f.remote['note']!['pinned'], true);
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      local = (await f.db.getMemoByUid('note'))!;
      expect(local['pinned'], 1);
      expect(local['sync_state'], 0);
    });

    for (final v in _guarded) {
      test('${v.server}: deleting a task changes no other task', () async {
        final f = await _Fixture.start(v.api, v.server);
        const failed = <String, Object?>{
          'uid': 'note',
          'intent_format': 1,
          'content': 'edited body',
          'content_changed': true,
          'visibility': 'PRIVATE',
          'visibility_changed': false,
        };
        const later = <String, Object?>{
          'uid': 'note',
          'intent_format': 1,
          'content': 'edited body',
          'content_changed': false,
          'visibility': 'PRIVATE',
          'visibility_changed': false,
          'pinned': true,
          'pinned_changed': true,
        };
        final failedId = await f.db.enqueueOutbox(
          type: 'update_memo',
          payload: failed,
        );
        await f.db.enqueueOutbox(type: 'update_memo', payload: later);
        await f.db.markOutboxQuarantined(
          failedId,
          error: 'rejected',
          failureCode: 'http_client_fatal',
          failureKind: 'fatal_immediate',
        );
        final row = (await f.db.listOutboxByMemoUid('note')).first;

        await f.queue.deleteItem(f.queueItem(row));

        final rows = await f.db.listOutboxByMemoUid('note');
        if (!keepsGuardedMemoQueueRules(v.server)) {
          // 26.x records field intents, as 0.30 does: the later task
          // carries the body of the deleted one and still owes it.
          expect(rows.map(_payloadOf), [
            {...later, 'content_changed': true},
          ]);
          return;
        }
        expect(rows.map(_payloadOf), [later]);
      });

      test('${v.server}: an editor save of an unsynced memo without a task '
          'marks only what the save changed', () async {
        final f = await _Fixture.start(v.api, v.server);
        await f.makeLocalOnlyChange(content: 'local only body');

        await f.editBody('note', 'local only body', visibility: 'PUBLIC');

        final payload = _payloadOf(
          (await f.db.listOutboxByMemoUid('note')).single,
        );
        if (!keepsGuardedMemoQueueRules(v.server)) {
          // 26.x records field intents, as 0.30 does: no queued task
          // carries the local change, so the save sends the memo's fields.
          expect(payload['content_changed'], true);
          expect(payload['visibility_changed'], true);
          expect(payload['pinned_changed'], true);
          expect(payload, isNot(contains('state')));
          await f.sync();
          expect(_maskOf(f.memoPatches.single)..remove('update_time'), {
            'content',
            'visibility',
            'pinned',
          });
          expect(f.remote['note']!['visibility'], 'PUBLIC');
          expect(f.remote['note']!['content'], 'local only body');
          return;
        }
        expect(payload['content_changed'], false);
        expect(payload['visibility_changed'], true);
        expect(payload['pinned_changed'], false);
        expect(payload, isNot(contains('state')));
      });
    }

    test('deleting a failed archive gives it up: the later text edit does not '
        'carry it', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.service.updateMemo(await f.local('note'), state: 'ARCHIVED');
      f.failPatchStatus = 400;
      await f.sync();
      final failed = (await f.db.listOutboxByMemoUid('note')).single;
      await f.service.updateMemoContent(await f.local('note'), 'later body');

      await f.queue.deleteItem(f.queueItem(failed));
      await f.sync();

      expect(f.remote['note']!['state'], 'NORMAL');
      expect(f.remote['note']!['content'], 'later body');
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      final local = (await f.db.getMemoByUid('note'))!;
      expect(local['state'], 'NORMAL', reason: 'the pull adopts the server');
      expect(local['sync_state'], 0);
    });

    test('deleting a failed pin keeps it when a later editor save carries '
        'the pin', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.service.updateMemo(await f.local('note'), pinned: true);
      f.failPatchStatus = 400;
      await f.sync();
      final failed = (await f.db.listOutboxByMemoUid('note')).single;
      await f.editBody('note', 'new body');

      await f.queue.deleteItem(f.queueItem(failed));
      await f.sync();

      expect(_maskOf(f.memoPatches.last)..remove('update_time'), {
        'content',
        'pinned',
      });
      expect(f.remote['note']!['pinned'], true);
      expect(f.remote['note']!['content'], 'new body');
      expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
    });

    test('deleting a failed body edit next to a later task of the previous '
        'build adds no task: that task sends the body anyway', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      final failed = await f.failBodyEdit('edited body');
      const previousBuild = <String, Object?>{
        'uid': 'note',
        'content': 'edited body',
        'content_changed': false,
        'visibility': 'PUBLIC',
        'visibility_changed': true,
        'pinned': false,
        'pinned_changed': false,
      };
      await f.db.enqueueOutbox(type: 'update_memo', payload: previousBuild);

      await f.queue.deleteItem(f.queueItem(failed));

      final rows = await f.db.listOutboxByMemoUid('note');
      expect(rows.map(_payloadOf), [previousBuild]);
      await f.sync();
      expect(f.remote['note']!['content'], 'edited body');
      expect(f.remote['note']!['visibility'], 'PUBLIC');
    });

    test('retrying a failed pin sends only the pin', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.service.updateMemo(await f.local('note'), pinned: true);
      f.failPatchStatus = 400;
      await f.sync();
      final failed = (await f.db.listOutboxByMemoUid('note')).single;
      f.remote['note']!['content'] = 'other device body';
      await f.sync(); // a pull in between
      f.writes.clear();

      await f.queue.retryItem(f.queueItem(failed));
      await f.sync();

      expect(_maskOf(f.memoPatches.single)..remove('update_time'), {'pinned'});
      expect(f.remote['note']!['pinned'], true);
      expect(f.remote['note']!['content'], 'other device body');
      final local = (await f.db.getMemoByUid('note'))!;
      expect(local['content'], 'other device body');
      expect(local['pinned'], 1);
      expect(local['sync_state'], 0);
    });

    test('retrying a failed time adjustment sends only the time', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.service.adjustMemoTime(
        memo: await f.local('note'),
        selectedTime: DateTime.utc(2025, 5, 5),
      );
      f.failPatchStatus = 400;
      await f.sync();
      final failed = (await f.db.listOutboxByMemoUid('note')).single;
      f.remote['note']!['content'] = 'other device body';
      f.writes.clear();

      await f.queue.retryItem(f.queueItem(failed));
      await f.sync();

      final mask = _maskOf(f.memoPatches.single);
      expect(mask, contains('create_time'));
      expect(mask.intersection({'content', 'visibility', 'pinned'}), isEmpty);
      expect(f.remote['note']!['content'], 'other device body');
    });

    for (final v in _unguarded) {
      // 0.25 has no route to change a memo's time; 0.30 has.
      final takesTime = v.api == MemoApiVersion.v030;
      test('${v.server}: retrying a failed edit next to a failed time '
          'adjustment sends the time ${takesTime ? 'in a task of its own' : 'only where the server has a route for it'}, so that '
          'refusing it cannot hold the edit back', () async {
        final f = await _Fixture.start(v.api, v.server);
        await f.service.adjustMemoTime(
          memo: await f.local('note'),
          selectedTime: DateTime.utc(2025, 5, 5),
        );
        f.failPatchStatus = 400;
        await f.sync();
        final failed = (await f.db.listOutboxByMemoUid('note')).single;
        f.failPatchStatus = null;
        await f.service.updateMemoContent(await f.local('note'), 'edited body');
        // Both are failed for good, however the server refused the first.
        for (final row in await f.db.listOutboxByMemoUid('note')) {
          await f.db.markOutboxQuarantined(
            row['id'] as int,
            error: 'rejected',
            failureCode: 'http_client_fatal',
            failureKind: 'fatal_immediate',
          );
        }
        f.writes.clear();

        await f.queue.retryItem(f.queueItem(failed));
        await f.sync();

        expect(
          [
            for (final patch in f.memoPatches)
              _maskOf(patch)..remove('update_time'),
          ],
          [
            {'content'},
            if (takesTime) {'create_time'},
          ],
        );
        expect(f.remote['note']!['content'], 'edited body');
        if (takesTime) {
          expect(f.remote['note']!['createTime'], contains('2025-05-05'));
        }
        expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
        expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
      });
    }

    test('retrying a failed task does not resend fields that were already '
        'acknowledged', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      f.addRemote('other', 'other body');
      await f.editBody('note', 'new body', relations: _relationToOther);
      f.failRelationsStatus = 400;
      await f.sync();
      expect(f.memoPatches, hasLength(1));
      final failed = (await f.db.listOutboxByMemoUid('note')).single;
      expect(failed['state'], AppDatabase.outboxStateQuarantined);
      // Another device edits the body after this device's body was accepted.
      f.remote['note']!['content'] = 'other device body';
      f.failRelationsStatus = null;

      await f.queue.retryItem(f.queueItem(failed));
      await f.sync();

      expect(f.memoPatches, hasLength(1), reason: 'body must not be resent');
      expect(f.relationWrites, 2);
      expect(f.remote['note']!['content'], 'other device body');
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
    });

    test('retrying a failed body edit sends only the fields the failed task '
        'still owed', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      final failed = await f.failBodyEdit('edited body');
      f.remote['note']!['pinned'] = true; // another device
      f.remote['note']!['visibility'] = 'PROTECTED'; // another device

      await f.queue.retryItem(f.queueItem(failed));
      await f.sync();

      expect(_maskOf(f.memoPatches.last)..remove('update_time'), {'content'});
      expect(f.remote['note']!['content'], 'edited body');
      expect(f.remote['note']!['pinned'], true);
      expect(f.remote['note']!['visibility'], 'PROTECTED');
    });
  });

  group('marking a memo synced', () {
    test('a body ACK does not mark the memo synced while its pin task is '
        'still queued, so a pull keeps the local pin', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      f.addRemote('other', 'other body');
      await f.seedLocal('other', 'other body');
      await f.editBody('note', 'new body');
      await f.service.updateMemoContent(await f.local('other'), 'other 2');
      await f.service.updateMemo(await f.local('note'), pinned: true);
      f.failPatchFor = 'other';
      f.failPatchStatus = 503;

      await f.sync();

      expect(f.remote['note']!['content'], 'new body');
      expect(f.remote['note']!['pinned'], false);
      var local = (await f.db.getMemoByUid('note'))!;
      expect(local['pinned'], 1, reason: 'pull must not undo the queued pin');
      expect(local['sync_state'], isNot(0));

      f.failPatchFor = null;
      f.failPatchStatus = null;
      await f.makeRetryRunnable();
      await f.sync();

      expect(f.remote['note']!['pinned'], true);
      local = (await f.db.getMemoByUid('note'))!;
      expect(local['pinned'], 1);
      expect(local['sync_state'], 0);
    });
  });

  group('restoring discards queued work', () {
    test('a version restore resends a pin whose task it discarded', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      // A pin task is queued while the memo row itself reads as synced.
      await (await f.db.db).update(
        'memos',
        {'pinned': 1},
        where: 'uid = ?',
        whereArgs: ['note'],
      );
      await f.db.enqueueOutbox(
        type: 'update_memo',
        payload: UpdateMemoOutboxPayload.build(
          uid: 'note',
          pinned: true,
          pinnedChanged: true,
        ),
      );

      await f.timeline.restoreMemoVersion(
        MemoVersion(
          id: 1,
          memoUid: 'note',
          snapshotTime: DateTime.utc(2026, 1),
          summary: 'old',
          payload: {
            'schema': 1,
            'memo': {
              'uid': 'note',
              'content': 'old pinned body',
              'visibility': 'PRIVATE',
              'pinned': true,
              'state': 'NORMAL',
              'attachments': const [],
            },
          },
        ),
      );
      final payload = _payloadOf(
        (await f.db.listOutboxByMemoUid('note')).single,
      );
      expect(payload['pinned'], true);
      expect(payload['pinned_changed'], true);
      // Nothing beyond what a restore sent before intents were recorded.
      expect(payload.keys.toSet().intersection(_notInAVersionRestore), isEmpty);
      await f.sync();

      expect(f.remote['note']!['pinned'], true);
      expect(f.remote['note']!['content'], 'old pinned body');
      expect((await f.db.getMemoByUid('note'))!['pinned'], 1);
    });

    test('0.31.0: restores queue the payload of the build before intents, '
        'so that the pin is still compared with the server', () async {
      final f = await _Fixture.start(MemoApiVersion.v031, '0.31.0');
      await f.db.enqueueOutbox(
        type: 'update_memo',
        payload: {'uid': 'note', 'pinned': true},
      );
      const restored = <String, Object?>{
        'uid': 'note',
        'content': 'old body',
        'visibility': 'PRIVATE',
        'pinned': true,
        'state': 'NORMAL',
        'create_time': 1773424800,
        'attachments': <Object?>[],
      };

      await f.timeline.restoreMemoVersion(
        MemoVersion(
          id: 1,
          memoUid: 'note',
          snapshotTime: DateTime.utc(2026, 1),
          summary: 'old',
          payload: const {'schema': 1, 'memo': restored},
        ),
      );
      expect(_payloadOf((await f.db.listOutboxByMemoUid('note')).single), {
        'uid': 'note',
        'content': 'old body',
        'visibility': 'PRIVATE',
        'pinned': true,
        'location': null,
        'sync_attachments': true,
        'update_time': isA<int>(),
      });

      await f.timeline.restoreRecycleBinItem(
        await _inBin(
          f.db,
          RecycleBinItem(
            id: 1,
            type: RecycleBinItemType.memo,
            memoUid: 'note',
            summary: 'old',
            deletedTime: DateTime.utc(2026, 1),
            expireTime: DateTime.utc(2099),
            payload: const {'schema': 1, 'memo': restored},
          ),
        ),
      );
      expect(_payloadOf((await f.db.listOutboxByMemoUid('note')).single), {
        'uid': 'note',
        'content': 'old body',
        'visibility': 'PRIVATE',
        'pinned': true,
        'state': 'NORMAL',
        'location': null,
        'sync_attachments': true,
        'update_time': isA<int>(),
      });
    });

    test('a recycle-bin restore resends a pin whose task it '
        'discarded', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await (await f.db.db).update(
        'memos',
        {'pinned': 1},
        where: 'uid = ?',
        whereArgs: ['note'],
      );
      await f.db.enqueueOutbox(
        type: 'update_memo',
        payload: UpdateMemoOutboxPayload.build(
          uid: 'note',
          pinned: true,
          pinnedChanged: true,
        ),
      );

      await f.timeline.restoreRecycleBinItem(
        await _inBin(
          f.db,
          RecycleBinItem(
            id: 1,
            type: RecycleBinItemType.memo,
            memoUid: 'note',
            summary: 'old',
            deletedTime: DateTime.utc(2026, 1),
            expireTime: DateTime.utc(2099),
            payload: {
              'schema': 1,
              'memo': {
                'uid': 'note',
                'content': 'recycled body',
                'visibility': 'PRIVATE',
                'pinned': true,
                'state': 'NORMAL',
                'create_time': 1773424800,
                'attachments': const [],
              },
            },
          ),
        ),
      );
      final payload = _payloadOf(
        (await f.db.listOutboxByMemoUid('note')).single,
      );
      expect(payload['pinned_changed'], true);
      expect(payload['content_changed'], true);
      await f.sync();

      expect(f.remote['note']!['pinned'], true);
      expect(f.remote['note']!['content'], 'recycled body');
    });
  });

  group('payloads queued by the previous app version', () {
    const legacyEditorPayload = <String, Object?>{
      'uid': 'note',
      'content': 'flagged body',
      'content_changed': false,
      'visibility': 'PROTECTED',
      'visibility_changed': true,
      'pinned': true,
      'pinned_changed': false,
      'update_time': 1790000000,
    };

    for (final v in _unguarded) {
      test(
        '${v.server}: a flagged editor payload is still sent whole',
        () async {
          final f = await _Fixture.start(v.api, v.server);
          await f.makeLocalOnlyChange(content: 'flagged body');
          await f.db.enqueueOutbox(
            type: 'update_memo',
            payload: legacyEditorPayload,
          );

          await f.sync();

          expect(_maskOf(f.memoPatches.single)..remove('update_time'), {
            'content',
            'visibility',
            'pinned',
          });
          expect(f.remote['note']!['content'], 'flagged body');
          expect(f.remote['note']!['visibility'], 'PROTECTED');
          expect(f.remote['note']!['pinned'], true);
          expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
        },
      );

      test('${v.server}: a retry after partial progress of such a payload '
          'does not resend its fields', () async {
        final f = await _Fixture.start(v.api, v.server);
        f.addRemote('other', 'other body');
        await f.makeLocalOnlyChange(content: 'flagged body');
        await f.db.enqueueOutbox(
          type: 'update_memo',
          payload: {...legacyEditorPayload, 'relations': _relationToOther},
        );
        f.failRelationsStatus = 503;
        await f.sync();
        expect(f.memoPatches, hasLength(1));
        f.failRelationsStatus = null;
        await f.makeRetryRunnable();

        await f.sync();

        expect(f.memoPatches, hasLength(1), reason: 'fields were acknowledged');
        expect(f.relationWrites, 2);
        expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      });
    }

    test('0.30.0: retrying such a payload after its relation step failed '
        'sends the relations it carried and nothing else', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      f.addRemote('other', 'other body');
      await f.makeLocalOnlyChange(content: 'flagged body');
      await f.db.enqueueOutbox(
        type: 'update_memo',
        payload: {...legacyEditorPayload, 'relations': _relationToOther},
      );
      f.failRelationsStatus = 400;
      await f.sync();
      expect(f.memoPatches, hasLength(1));
      final failed = (await f.db.listOutboxByMemoUid('note')).single;
      f.failRelationsStatus = null;
      f.remote['note']!['content'] = 'other device body';
      f.writes.clear();
      final relationWritesBefore = f.relationWrites;

      await f.queue.retryItem(f.queueItem(failed));
      final rebuilt = _payloadOf(
        (await f.db.listOutboxByMemoUid('note')).single,
      );
      expect(rebuilt['relations'], _relationToOther);
      await f.sync();

      expect(f.memoPatches, isEmpty);
      expect(f.relationWrites, relationWritesBefore + 1);
      expect(f.remote['note']!['content'], 'other device body');
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
    });

    test('0.31.0: the flags of such a payload keep deciding what is '
        'sent', () async {
      final f = await _Fixture.start(MemoApiVersion.v031, '0.31.0');
      await f.makeLocalOnlyChange(content: 'flagged body');
      await f.db.enqueueOutbox(
        type: 'update_memo',
        payload: const {
          'uid': 'note',
          'content': 'flagged body',
          'content_changed': true,
          'visibility': 'PRIVATE',
          'visibility_changed': false,
          'pinned': true,
          'pinned_changed': false,
          'update_time': 1790000000,
        },
      );

      await f.sync();

      expect(_maskOf(f.memoPatches.single)..remove('update_time'), {'content'});
      expect(f.remote['note']!['pinned'], false);
    });
  });

  group('partial progress is recorded per step', () {
    test('relations accepted, attachment binding failed: the retry sends '
        'neither the body nor the relations again', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      f.addRemote('other', 'other body');
      await f.editBody(
        'note',
        'new body',
        relations: _relationToOther,
        syncAttachments: true,
      );
      f.failAttachmentsStatus = 503;
      await f.sync();
      expect(f.memoPatches, hasLength(1));
      expect(f.relationWrites, 1);
      expect(f.attachmentWrites, 1);
      final waiting = _payloadOf(
        (await f.db.listOutboxByMemoUid('note')).single,
      );
      expect(waiting['content_changed'], false);
      expect(waiting, isNot(contains('relations')));
      expect(waiting['sync_attachments'], true);
      f.failAttachmentsStatus = null;
      await f.makeRetryRunnable();

      await f.sync();

      expect(f.memoPatches, hasLength(1), reason: 'body must not be resent');
      expect(f.relationWrites, 1, reason: 'relations must not be resent');
      expect(f.attachmentWrites, 2);
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
    });
  });

  group('payloads written by the enqueue sites', () {
    test('replacing an attachment does not mark the body, audience or pin as '
        'changed', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      final file = await f.tempFile(support, 'replacement.png');
      final oldFile = await f.tempFile(support, 'old.png');
      final old = Attachment(
        name: 'attachments/old',
        filename: 'old.png',
        type: 'image/png',
        size: 3,
        externalLink: Uri.file(oldFile.path).toString(),
      );
      await f.seedLocal('note', 'seed body', attachments: [old.toJson()]);
      final memo = await f.local('note');

      await f.service.replaceMemoAttachment(
        memo: memo,
        oldAttachment: memo.attachments.single,
        updatedAttachments: memo.attachments,
        index: 0,
        newUid: 'new',
        filePath: file.path,
        filename: 'replacement.png',
        mimeType: 'image/png',
        size: 3,
        now: DateTime.utc(2026, 11),
      );

      final rows = await f.db.listOutboxByMemoUid('note');
      expect(rows.map((row) => row['type']), [
        'update_memo',
        'upload_attachment',
        'delete_attachment',
      ]);
      final payload = _payloadOf(rows.first);
      expect(payload['content'], 'seed body');
      expect(payload['content_changed'], false);
      expect(payload['visibility_changed'], false);
      expect(payload, isNot(contains('pinned')));
      expect(payload['sync_attachments'], true);
      expect(payload['has_pending_attachments'], true);
    });

    test('replacing an attachment of an unsynced memo without a task sends '
        'the body and audience it carries, as before intents', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      final file = await f.tempFile(support, 'replacement.png');
      final oldFile = await f.tempFile(support, 'old.png');
      final old = Attachment(
        name: 'attachments/old',
        filename: 'old.png',
        type: 'image/png',
        size: 3,
        externalLink: Uri.file(oldFile.path).toString(),
      );
      await f.seedLocal('note', 'seed body', attachments: [old.toJson()]);
      await f.makeLocalOnlyChange(content: 'local only body');
      final memo = await f.local('note');

      await f.service.replaceMemoAttachment(
        memo: memo,
        oldAttachment: memo.attachments.single,
        updatedAttachments: memo.attachments,
        index: 0,
        newUid: 'new',
        filePath: file.path,
        filename: 'replacement.png',
        mimeType: 'image/png',
        size: 3,
        now: DateTime.utc(2026, 11),
      );

      final payload = _payloadOf(
        (await f.db.listOutboxByMemoUid('note')).first,
      );
      expect(payload['content'], 'local only body');
      expect(payload['content_changed'], true);
      expect(payload['visibility_changed'], true);
      expect(payload, isNot(contains('pinned')));
      expect(payload, isNot(contains('state')));
    });

    test('restoring an attachment does not mark the body, audience or pin as '
        'changed', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      final file = await f.tempFile(support, 'restored.png');

      await f.timeline.restoreRecycleBinItem(
        await _inBin(
          f.db,
          RecycleBinItem(
            id: 1,
            type: RecycleBinItemType.attachment,
            memoUid: 'note',
            summary: 'restored.png',
            deletedTime: DateTime.utc(2026, 1),
            expireTime: DateTime.utc(2099),
            payload: {
              'memo_uid': 'note',
              'index': 0,
              'attachment': {
                'name': 'attachments/restored',
                'filename': 'restored.png',
                'type': 'image/png',
                'size': 3,
                'externalLink': Uri.file(file.path).toString(),
              },
            },
          ),
        ),
      );

      final rows = await f.db.listOutboxByMemoUid('note');
      final payload = _payloadOf(
        rows.firstWhere((row) => row['type'] == 'update_memo'),
      );
      expect(payload['content'], 'seed body');
      expect(payload['content_changed'], false);
      expect(payload['visibility_changed'], false);
      expect(payload, isNot(contains('pinned')));
      expect(payload['sync_attachments'], true);
      expect(payload['has_pending_attachments'], true);
    });

    test('a third-party share that rewrites the body marks only the body as '
        'changed', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      final memo = await f.local('note');

      await f.service.appendThirdPartyShareAttachment(
        memo: memo,
        updatedContent: 'seed body\n<img src="file:///inline.png">',
        updatedAttachments: [
          {'name': 'attachments/new', 'filename': 'a.png', 'type': 'image/png'},
        ],
        stagedUploadPayload: const {
          'uid': 'new',
          'memo_uid': 'note',
          'file_path': 'unused',
          'filename': 'a.png',
          'mime_type': 'image/png',
          'file_size': 1,
        },
      );

      final payload = _payloadOf(
        (await f.db.listOutboxByMemoUid('note')).first,
      );
      expect(payload['content_changed'], true);
      expect(payload['visibility_changed'], false);
      expect(payload, isNot(contains('pinned')));
      expect(payload['has_pending_attachments'], true);
    });

    test('a payload with flags names its format; a metadata-only payload '
        'has neither', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.editBody('note', 'new body');
      await f.service.updateMemo(await f.local('note'), pinned: true);

      final rows = await f.db.listOutboxByMemoUid('note');
      expect(rows, hasLength(2));
      expect(_payloadOf(rows[0]), containsPair('intent_format', 1));
      expect(_payloadOf(rows[0]), containsPair('content_changed', true));
      expect(_payloadOf(rows[1]).keys, {'uid', 'pinned', 'update_time'});
    });

    test('an editor save marks the body as changed when an upload rewrote it '
        'locally and no queued task sends it', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      // What an inline-image upload leaves behind before its last step.
      await f.seedLocal('note', 'body with uploaded link');
      await f.db.updateMemoSyncState('note', syncState: 1);
      await f.db.enqueueOutbox(
        type: 'upload_attachment',
        payload: {'uid': 'att', 'memo_uid': 'note', 'file_path': 'x.png'},
      );

      await f.editBody('note', 'body with uploaded link', visibility: 'PUBLIC');

      final update = (await f.db.listOutboxByMemoUid(
        'note',
        types: const {'update_memo'},
      )).single;
      expect(_payloadOf(update), containsPair('content_changed', true));
      expect(_payloadOf(update), containsPair('visibility_changed', true));
      expect(_payloadOf(update), containsPair('pinned_changed', false));
    });
  });

  group('request shapes of the older route families', () {
    Future<_Fixture> edited(
      ({MemoApiVersion api, String server}) v,
      String scenario,
    ) async {
      final f = await _Fixture.start(v.api, v.server, location: _here);
      switch (scenario) {
        case 'content':
          await f.editBody('note', 'new body');
        case 'visibility':
          await f.editBody('note', 'seed body', visibility: 'PUBLIC');
        case 'pinned':
          await f.service.updateMemo(await f.local('note'), pinned: true);
        case 'location-clear':
          await f.editBody(
            'note',
            'seed body',
            locationChanged: true,
            location: null,
          );
      }
      await f.sync();
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
      return f;
    }

    test('0.21.0', () async {
      const v = (api: MemoApiVersion.v021, server: '0.21.0');
      var f = await edited(v, 'content');
      expect(f.memoWrites.map((w) => '${w.method} ${w.path} ${w.body}'), [
        'PATCH /api/v1/memo/note {id: note, content: new body}',
      ]);
      f = await edited(v, 'visibility');
      expect(f.memoWrites.map((w) => '${w.method} ${w.path} ${w.body}'), [
        'PATCH /api/v1/memo/note {id: note, visibility: PUBLIC}',
      ]);
      f = await edited(v, 'pinned');
      expect(f.memoWrites.map((w) => '${w.method} ${w.path} ${w.body}'), [
        'POST /api/v1/memo/note/organizer {pinned: true}',
      ]);
      // The legacy API has no location; clearing it writes nothing.
      f = await edited(v, 'location-clear');
      expect(f.memoWrites, isEmpty);
    });

    test('0.22.0', () async {
      const v = (api: MemoApiVersion.v022, server: '0.22.0');
      var f = await edited(v, 'content');
      var rest = f.memoWrites.where((w) => w.method == 'PATCH').single;
      expect(rest.path, '/api/v1/memos/note');
      expect(rest.query['updateMask'], 'content,display_ts');
      expect((rest.body as Map).keys.toSet(), {
        'name',
        'content',
        'displayTime',
      });
      f = await edited(v, 'visibility');
      rest = f.memoWrites.where((w) => w.method == 'PATCH').single;
      expect(rest.query['updateMask'], 'visibility,display_ts');
      expect((rest.body as Map).keys.toSet(), {
        'name',
        'visibility',
        'displayTime',
      });
      f = await edited(v, 'pinned');
      expect(f.memoWrites.map((w) => '${w.method} ${w.path} ${w.body}'), [
        'POST /api/v1/memo/note/organizer {pinned: true}',
      ]);
      f = await edited(v, 'location-clear');
      expect(f.memoWrites, isEmpty);
    });

    test('0.23.0', () async {
      const v = (api: MemoApiVersion.v023, server: '0.23.0');
      var f = await edited(v, 'content');
      expect(f.memoWrites.single.query['updateMask'], 'content');
      expect(f.memoWrites.single.body, {
        'name': 'memos/note',
        'content': 'new body',
      });
      f = await edited(v, 'visibility');
      expect(f.memoWrites.single.query['updateMask'], 'visibility');
      expect(f.memoWrites.single.body, {
        'name': 'memos/note',
        'visibility': 'PUBLIC',
      });
      f = await edited(v, 'pinned');
      expect(f.memoWrites.map((w) => '${w.method} ${w.path} ${w.body}'), [
        'POST /api/v1/memo/note/organizer {pinned: true}',
      ]);
      f = await edited(v, 'location-clear');
      expect(f.memoWrites.single.query['updateMask'], 'location');
      expect(f.memoWrites.single.body, {
        'name': 'memos/note',
        'location': null,
      });
    });

    test('0.24.0', () async {
      const v = (api: MemoApiVersion.v024, server: '0.24.0');
      var f = await edited(v, 'content');
      expect(f.memoWrites.single.query['updateMask'], 'content,update_time');
      expect((f.memoWrites.single.body as Map).keys.toSet(), {
        'name',
        'content',
        'updateTime',
      });
      f = await edited(v, 'visibility');
      expect(f.memoWrites.single.query['updateMask'], 'visibility,update_time');
      expect((f.memoWrites.single.body as Map).keys.toSet(), {
        'name',
        'visibility',
        'updateTime',
      });
      f = await edited(v, 'pinned');
      expect(f.memoWrites.single.query['updateMask'], 'pinned,update_time');
      expect((f.memoWrites.single.body as Map).keys.toSet(), {
        'name',
        'pinned',
        'updateTime',
      });
      f = await edited(v, 'location-clear');
      expect(f.memoWrites.single.query['updateMask'], 'update_time,location');
      final clear = f.memoWrites.single.body as Map;
      expect(clear.keys.toSet(), {'name', 'updateTime', 'location'});
      expect(clear['location'], isNull);
    });
  });
}

typedef _Write = ({
  String method,
  String path,
  Map<String, String> query,
  Object? body,
});

class _Fixture {
  _Fixture(this.server, this.db, this.version, this.serverVersion, this.dbName);

  final HttpServer server;
  AppDatabase db;
  final MemoApiVersion version;
  final String serverVersion;
  final String dbName;
  final remote = <String, Map<String, Object?>>{};
  final writes = <_Write>[];
  int? failPatchStatus;
  String? failPatchFor;

  /// The status of every answer to a pin written apart from the memo.
  int? failOrganizerStatus;

  /// The server writes a pin sent apart from the memo and answers 200 with
  /// something that is not a memo.
  bool organizerAnswersUnreadably = false;
  Completer<void>? _heldMemoPatch;
  var memoPatchArrived = Completer<void>();
  Completer<void>? _heldRelationWrite;
  var relationWriteArrived = Completer<void>();
  int? failRelationsStatus;
  int? failAttachmentsStatus;

  /// The status of every answer to the upload of a file, or of the file
  /// named [failUploadOf] alone.
  int? failUploadStatus;
  String? failUploadOf;
  int relationWrites = 0;
  int attachmentWrites = 0;
  late ProviderContainer container;
  late RemoteSyncController controller;

  /// Set before [restart] to have images go to an image host.
  ImageBedSettingsRepository? imageHost;
  AttachmentPreprocessor? preprocessor;

  MemoMutationService get service =>
      container.read(memoMutationServiceProvider);

  SyncQueueController get queue => container.read(syncQueueControllerProvider);

  MemoTimelineService get timeline =>
      container.read(memoTimelineServiceProvider);

  /// Writes to the memo itself, its pin or its fields.
  List<_Write> get memoWrites => writes
      .where(
        (write) =>
            !write.path.contains('/auth/') &&
            !write.path.endsWith('/relations') &&
            !write.path.endsWith('/attachments') &&
            !write.path.endsWith('/resources'),
      )
      .toList(growable: false);

  /// Files sent to the server.
  List<_Write> get uploadsSent => writes
      .where(
        (write) =>
            write.method == 'POST' &&
            (write.path.endsWith('/resources') ||
                write.path.endsWith('/attachments')),
      )
      .toList(growable: false);

  List<_Write> get memoPatches => memoWrites
      .where((write) => write.method == 'PATCH')
      .toList(growable: false);

  static Future<_Fixture> start(
    MemoApiVersion version,
    String serverVersion, {
    String content = 'seed body',
    MemoLocation? location,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final name = uniqueDbName('unacknowledged_intents');
    final db = AppDatabase(dbName: name);
    final f = _Fixture(server, db, version, serverVersion, name);
    f.addRemote('note', content);
    if (location != null) f.remote['note']!['location'] = location.toJson();
    await f.seedLocal('note', content, location: location);
    server.listen(f.handle);
    f._wire();
    addTearDown(() async {
      f.controller.dispose();
      f.container.dispose();
      await server.close(force: true);
      await f.db.close();
      await deleteTestDatabase(name);
    });
    return f;
  }

  /// The app is closed and opened again: only the database survives.
  Future<void> restart() async {
    controller.dispose();
    container.dispose();
    await db.close();
    db = AppDatabase(dbName: dbName);
    _wire();
  }

  void _wire() {
    final f = this;
    final account = Account(
      key: 'fixture',
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      personalAccessToken: '',
      user: const User.empty(),
      instanceProfile: InstanceProfile(
        version: serverVersion,
        mode: '',
        instanceUrl: '',
        owner: '',
      ),
    );
    f.container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        // The app decides by the signed-in account which family it talks to.
        appSessionProvider.overrideWith((_) => _Session(account)),
        memoTimelineServiceProvider.overrideWithValue(
          MemoTimelineService(
            db: db,
            account: account,
            triggerSync: () async {},
          ),
        ),
      ],
    );
    f.controller = RemoteSyncController(
      db: db,
      api: MemoApiFacade.authenticated(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        personalAccessToken: 'fixture-only',
        version: version,
        serverVersion: serverVersion,
      ),
      currentUserName: 'users/1',
      syncStatusTracker: SyncStatusTracker(),
      syncQueueProgressTracker: SyncQueueProgressTracker(),
      imageBedRepository:
          imageHost ??
          ImageBedSettingsRepository(
            const FlutterSecureStorage(),
            accountKey: 'fixture',
          ),
      attachmentPreprocessor: preprocessor ?? _NoAttachmentWork(),
    );
  }

  Future<void> seedLocal(
    String uid,
    String content, {
    MemoLocation? location,
    List<Map<String, dynamic>> attachments = const [],
  }) => db.upsertMemo(
    uid: uid,
    content: content,
    visibility: 'PRIVATE',
    pinned: false,
    state: 'NORMAL',
    createTimeSec: 1773424800,
    updateTimeSec: 1773424800,
    tags: const [],
    attachments: attachments,
    location: location,
    relationCount: 0,
    syncState: 0,
  );

  void addRemote(String uid, String content) {
    remote[uid] = {
      'name': 'memos/$uid',
      'uid': uid,
      'id': uid,
      'content': content,
      'creator': 'users/1',
      'visibility': 'PRIVATE',
      'pinned': false,
      'state': 'NORMAL',
      'rowStatus': 'NORMAL',
      'createTime': '2026-03-13T18:00:00Z',
      'updateTime': '2026-03-13T18:00:00Z',
      'displayTime': '2026-03-13T18:00:00Z',
    };
  }

  Future<LocalMemo> local(String uid) async =>
      LocalMemo.fromDb((await db.getMemoByUid(uid))!);

  /// Runs a sync, then checks what holds after every sync on the families
  /// that track fields: see [_expectQueueAndMemoAgree].
  Future<void> sync() async {
    final tracksFields = !keepsGuardedMemoQueueRules(serverVersion);
    final owedBefore =
        tracksFields &&
        await db.hasPendingOutboxTaskForMemo('note', includeReviewOnly: false);
    await HttpOverrides.runWithHttpOverrides(controller.syncNow, _RealHttp());
    if (tracksFields) await _expectQueueAndMemoAgree(owedBefore: owedBefore);
  }

  /// The tasks of a memo leave marking it synced to each other. However they
  /// were ordered:
  ///
  /// * when a sync empties the queue of everything the memo owed, the memo
  ///   is synced and shows no error of a task that is gone;
  /// * no queued edit leaves "synced" to an upload when none is queued.
  Future<void> _expectQueueAndMemoAgree({required bool owedBefore}) async {
    final rows = await db.listOutboxByMemoUid('note');
    final memo = await db.getMemoByUid('note');
    final owes = await db.hasPendingOutboxTaskForMemo(
      'note',
      includeReviewOnly: false,
    );
    if (memo != null && owedBefore && !owes) {
      expect(
        (memo['sync_state'], memo['last_error']),
        (0, null),
        reason: 'every task of the memo is gone; left for review: $rows',
      );
    }
    if (rows.any((row) => row['type'] == 'upload_attachment')) return;
    for (final row in rows) {
      if (row['type'] != 'update_memo') continue;
      expect(
        _payloadOf(row),
        isNot(contains(UpdateMemoOutboxPayload.hasPendingAttachmentsKey)),
        reason: 'no upload is queued for task ${row['id']}',
      );
    }
  }

  Future<File> tempFile(TestSupport support, String name) =>
      file(support, name);

  static Future<File> file(TestSupport support, String name) async {
    final dir = await support.createTempDir('unacknowledged_intents');
    final file = File('${dir.path}${Platform.pathSeparator}$name');
    await file.writeAsBytes(const [1, 2, 3]);
    return file;
  }

  /// A local change that no queued task carries, as left behind by a removed
  /// task or an interrupted save.
  Future<void> makeLocalOnlyChange({required String content}) async {
    await (await db.db).update(
      'memos',
      {'content': content, 'sync_state': 1},
      where: 'uid = ?',
      whereArgs: ['note'],
    );
  }

  /// The next memo PATCH reaches the server and gets no answer until the
  /// returned completer completes.
  Completer<void> holdNextMemoPatch() {
    memoPatchArrived = Completer<void>();
    return _heldMemoPatch = Completer<void>();
  }

  /// As [holdNextMemoPatch], for the next write of a memo's relations.
  Completer<void> holdNextRelationWrite() {
    relationWriteArrived = Completer<void>();
    return _heldRelationWrite = Completer<void>();
  }

  /// What the user taps on a failed task in the sync queue.
  Future<void> tap(String action, Map<String, dynamic> row) =>
      action == 'retrying'
      ? queue.retryItem(queueItem(row))
      : queue.deleteItem(queueItem(row));

  /// The user edits the body and the server rejects it for good.
  Future<Map<String, dynamic>> failBodyEdit(String content) async {
    await service.updateMemoContent(await local('note'), content);
    failPatchStatus = 400;
    await sync();
    final failed = (await db.listOutboxByMemoUid('note')).single;
    expect(failed['state'], AppDatabase.outboxStateQuarantined);
    expect(remote['note']!['content'], isNot(content));
    return failed;
  }

  SyncQueueItem queueItem(Map<String, dynamic> row) => SyncQueueItem(
    id: row['id'] as int,
    type: row['type'] as String,
    state: SyncQueueOutboxState.quarantined,
    attempts: row['attempts'] as int,
    createdAt: DateTime.utc(2026),
    preview: null,
    filename: null,
    lastError: row['last_error'] as String?,
    memoUid: 'note',
    attachmentUid: null,
    retryAt: null,
    failureCode: row['failure_code'] as String?,
  );

  Future<void> editBody(
    String uid,
    String content, {
    String? visibility,
    bool? pinned,
    bool locationChanged = false,
    MemoLocation? location,
    List<Map<String, dynamic>>? relations,
    bool syncAttachments = false,
  }) async {
    final draft = await local(uid);
    await service.saveEditedMemo(
      existing: draft,
      uid: uid,
      content: content,
      visibility: visibility ?? draft.visibility,
      pinned: pinned ?? draft.pinned,
      state: draft.state,
      createTime: draft.createTime,
      now: DateTime.utc(2026, 11),
      tags: const [],
      attachments: draft.attachments
          .map((attachment) => attachment.toJson())
          .toList(growable: false),
      location: locationChanged ? location : draft.location,
      locationChanged: locationChanged,
      relationCount: draft.relationCount,
      hasPrimaryChanges: content != draft.content,
      attachmentsToDelete: const [],
      includeRelations: relations != null,
      relations: relations ?? const [],
      shouldSyncAttachments: syncAttachments,
      hasPendingAttachments: false,
      pendingAttachments: const [],
    );
  }

  Future<void> makeRetryRunnable() async {
    await (await db.db).update('outbox', {'retry_at': null});
  }

  Future<void> handle(HttpRequest request) async {
    final segments = request.uri.pathSegments;
    final query = request.uri.queryParameters;
    final path = request.uri.path;
    Object? body = <String, Object?>{};
    var status = 200;
    Object? requestBody;
    if (request.method != 'GET') {
      final bytes = await request.fold<List<int>>(
        <int>[],
        (all, chunk) => all..addAll(chunk),
      );
      try {
        requestBody = jsonDecode(utf8.decode(bytes));
      } catch (_) {
        requestBody = '<${bytes.length} bytes>';
      }
      writes.add((
        method: request.method,
        path: path,
        query: query,
        body: requestBody,
      ));
    }
    // Accept the /api/v1, /api/v2 and /api route families.
    final rest = segments.isNotEmpty && segments.first == 'api'
        ? segments
              .skip(
                segments.length > 1 && RegExp(r'^v\d+$').hasMatch(segments[1])
                    ? 2
                    : 1,
              )
              .toList()
        : segments;
    if (rest.length >= 2 && rest.last == 'profile') {
      body = {'version': serverVersion, 'owner': 'users/1'};
    } else if (rest.isNotEmpty && rest.first == 'status') {
      body = {
        'profile': {'version': serverVersion},
      };
    } else if (rest.isNotEmpty && rest.first == 'auth') {
      body = {
        'user': {'name': 'users/1', 'username': 'fixture'},
      };
    } else if (rest.length == 1 &&
        request.method == 'POST' &&
        (rest.first == 'resources' || rest.first == 'attachments')) {
      final filename = requestBody is Map ? requestBody['filename'] : null;
      if (failUploadStatus != null &&
          (failUploadOf == null || failUploadOf == filename)) {
        status = failUploadStatus!;
        body = {'code': 3, 'message': 'upload rejected by fixture'};
      } else {
        body = {
          'name': '${rest.first}/stored-$filename',
          'uid': 'stored-$filename',
          'filename': filename,
          'type': 'application/octet-stream',
          'size': 3,
          'createTime': '2026-03-13T18:00:00Z',
        };
      }
    } else if (rest.length == 1 && rest.first == 'memos') {
      final archived =
          query['state'] == 'ARCHIVED' ||
          (query['filter']?.contains('ARCHIVED') ?? false);
      body = {
        'memos': [
          for (final memo in remote.values)
            if ((memo['state'] == 'ARCHIVED') == archived) memo,
        ],
      };
    } else if (rest.length == 1 && rest.first == 'memo') {
      // Legacy list.
      body = (int.tryParse(query['offset'] ?? '0') ?? 0) > 0
          ? []
          : [for (final memo in remote.values) memo];
    } else if (rest.length == 3 &&
        (rest.first == 'memos' || rest.first == 'memo') &&
        rest.last == 'organizer') {
      final memo = remote[rest[1]];
      if (failOrganizerStatus != null) {
        status = failOrganizerStatus!;
        body = {'code': 3, 'message': 'pin rejected by fixture'};
      } else if (organizerAnswersUnreadably) {
        if (requestBody is Map && memo != null) {
          memo['pinned'] = requestBody['pinned'];
        }
        body = 'ok';
      } else {
        if (requestBody is Map && memo != null) {
          memo['pinned'] = requestBody['pinned'];
        }
        body = memo ?? {};
      }
    } else if (rest.length == 3 && rest.first == 'memos') {
      if (request.method != 'GET') {
        if (rest.last == 'relations') {
          relationWrites++;
          final held = _heldRelationWrite;
          if (held != null) {
            _heldRelationWrite = null;
            relationWriteArrived.complete();
            await held.future;
          }
          if (failRelationsStatus != null) status = failRelationsStatus!;
        } else if (rest.last == 'attachments' || rest.last == 'resources') {
          attachmentWrites++;
          if (failAttachmentsStatus != null) status = failAttachmentsStatus!;
        }
      }
      body = {'relations': [], 'attachments': [], 'resources': []};
    } else if (rest.length == 2 &&
        (rest.first == 'memos' || rest.first == 'memo')) {
      final memo = remote[rest[1]];
      if (memo == null) {
        status = 404;
        body = {'code': 5, 'message': 'memo not found', 'details': []};
      } else if (request.method == 'PATCH') {
        final patch = (requestBody as Map).cast<String, dynamic>();
        final held = _heldMemoPatch;
        if (held != null) {
          _heldMemoPatch = null;
          memoPatchArrived.complete();
          await held.future;
        }
        final shouldFail =
            failPatchStatus != null &&
            (failPatchFor == null || failPatchFor == rest[1]);
        if (shouldFail) {
          status = failPatchStatus!;
          if (failPatchFor == null) failPatchStatus = null;
          body = {'code': 3, 'message': 'rejected by fixture'};
        } else {
          for (final entry in patch.entries) {
            if (entry.key == 'name' || entry.key == 'id') continue;
            if (entry.key == 'location' && entry.value == null) {
              memo.remove('location');
            } else if (entry.key == 'rowStatus') {
              memo['state'] = entry.value == 'ARCHIVED' ? 'ARCHIVED' : 'NORMAL';
              memo['rowStatus'] = memo['state'];
            } else {
              memo[entry.key] = entry.value;
            }
          }
          body = memo;
        }
      } else {
        body = memo;
      }
    } else {
      status = 404;
      body = {'code': 5, 'message': 'not found: $path'};
    }
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await request.response.close();
  }
}

class _RealHttp extends HttpOverrides {}

class _Session extends AppSessionController {
  _Session(this.account)
    : super(
        AsyncValue.data(
          AppSessionState(accounts: [account], currentKey: account.key),
        ),
      );

  final Account account;

  @override
  String resolveEffectiveServerVersionForAccount({required Account account}) =>
      account.instanceProfile.version;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoAttachmentWork implements AttachmentPreprocessor {
  @override
  Future<AttachmentPreprocessResult> preprocess(
    AttachmentPreprocessRequest request,
  ) async => fail('No attachment work is expected');
}
