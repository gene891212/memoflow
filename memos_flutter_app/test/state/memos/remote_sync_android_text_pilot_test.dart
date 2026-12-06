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
import 'package:memos_flutter_app/state/memos/memo_delete_service.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/system/database_provider.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_controller.dart';
import 'package:memos_flutter_app/state/memos/memo_timeline_provider.dart';

import '../../test_support.dart';

const first = MemoLocation(placeholder: 'existing', latitude: 1, longitude: 2);
const second = MemoLocation(placeholder: 'edited', latitude: 3, longitude: 4);
const heldCode = 'v031_android_location_write_paused';

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test(
    'Android 26.10.0 rejects editing a pulled memo before local write',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final f = await _Fixture.start(version: MemoApiVersion.v2610);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await expectLater(f.edit('note', 'not a new memo'), throwsStateError);
      expect((await f.db.getMemoByUid('note'))!['content'], 'seed body');
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
    },
  );

  test(
    'Android 26.10.0 retains a queued old edit across restart and pull',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final f = await _Fixture.start(version: MemoApiVersion.v2610);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.seedOldEdit('pending text');
      final old = (await f.db.listOutboxByMemoUid('note')).single;
      f.remote['control']!['content'] = 'new control';
      await f.restart();
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.writes, isEmpty);
      expect(
        (await f.db.listOutboxByMemoUid('note')).single['payload'],
        old['payload'],
      );
      expect((await f.db.getMemoByUid('note'))!['content'], 'pending text');
      expect((await f.db.getMemoByUid('control'))!['content'], 'new control');
      final id = old['id'] as int;
      expect(
        await f.container
            .read(syncQueueControllerProvider)
            .readPausedLocationDraft('note', id),
        'pending text',
      );
      final mutations = f.container.read(memoMutationServiceProvider);
      await expectLater(
        mutations.retryOutboxItem(outboxId: id),
        throwsStateError,
      );
      await expectLater(
        mutations.deleteSyncQueueItem(outboxId: id, memoUid: 'note'),
        throwsStateError,
      );
      expect(
        (await f.db.listOutboxByMemoUid('note')).single['payload'],
        old['payload'],
      );
    },
  );

  test(
    '26.10.0 rejects public or duplicate local creation before queue changes',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final f = await _Fixture.start(version: MemoApiVersion.v2610);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      final mutations = f.container.read(memoMutationServiceProvider);
      Future<void> create(String uid, String visibility) =>
          mutations.createQuickInputMemo(
            uid: uid,
            visibility: visibility,
            content: 'no mutation',
            nowSec: 1794000000,
            tags: [],
          );
      await expectLater(create('new-public', 'PUBLIC'), throwsStateError);
      await expectLater(create('note', 'PRIVATE'), throwsStateError);
      expect(await f.db.getMemoByUid('new-public'), isNull);
      expect((await f.db.getMemoByUid('note'))!['content'], 'seed body');
      expect(await f.db.countOutboxPending(), 0);
      final memo = LocalMemo.fromDb((await f.db.getMemoByUid('note'))!);
      await expectLater(
        f.container
            .read(memoTimelineServiceProvider)
            .moveMemoToRecycleBin(memo),
        throwsStateError,
      );
    },
  );

  test(
    '26.10.0 pulls and creates private text without subsequent edits or deletes',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final f = await _Fixture.start(version: MemoApiVersion.v2610);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect((await f.db.getMemoByUid('note'))!['visibility'], 'PRIVATE');
      await f.container
          .read(memoMutationServiceProvider)
          .createInlineComposeMemo(
            uid: 'new-text',
            content: 'private text',
            visibility: 'PRIVATE',
            nowSec: 1794000000,
            tags: [],
            attachments: [],
            location: null,
            relations: [],
            pendingAttachments: [],
          );
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['new-text']?['content'], 'private text');
      expect(f.remote['new-text']?['visibility'], 'PRIVATE');
      f.remote['new-text']!['location'] = first.toJson();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await expectLater(
        f.edit('new-text', 'changed private text'),
        throwsStateError,
      );
      expect(f.remote['new-text']?['content'], 'private text');
      expect(f.remote['new-text']?['location'], first.toJson());
      final memo = LocalMemo.fromDb((await f.db.getMemoByUid('new-text'))!);
      await expectLater(
        f.container.read(memoDeleteServiceProvider).deleteMemo(memo),
        throwsStateError,
      );
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['new-text'], isNotNull);
      expect(await f.db.getMemoByUid('new-text'), isNotNull);
      expect(f.routes, containsAllInOrder(['POST /api/memos']));
      expect(f.routes.where((route) => route.contains('/api/v1/')), isEmpty);
      expect(
        f.routes.where(
          (r) => r.startsWith('PATCH ') || r.startsWith('DELETE '),
        ),
        isEmpty,
      );
    },
  );

  for (final missingField in ['visibility', 'name']) {
    test(
      '26.10.0 keeps the draft when create ACK omits $missingField',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final f = await _Fixture.start(version: MemoApiVersion.v2610);
        final original = await f.createPrivateText();
        f.createAck = (ack) async {
          ack.remove(missingField);
          if (missingField == 'name') ack['name'] = 'pending-create';
        };
        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        await f.expectPrivateTextPending(original);
      },
    );
  }

  test(
    '26.10.0 cold recovery does not send a create already dispatched',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final f = await _Fixture.start(version: MemoApiVersion.v2610);
      final original = await f.createPrivateText();
      late Map<String, dynamic> atDispatch;
      f.createAck = (ack) async {
        atDispatch = (await f.db.listOutboxByMemoUid('pending-create')).single;
        ack.clear(); // No usable ACK reached the client.
      };
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      // Restore only the outbox state captured during POST, before the response
      // handler ran. Reopen the SQLite workspace as on cold recovery.
      await (await f.db.db).update(
        'outbox',
        atDispatch,
        where: 'id = ?',
        whereArgs: [original['id']],
      );
      await f.db.updateMemoSyncState('pending-create', syncState: 1);
      await f.restart();
      f.createAck = null;
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.routes.where((r) => r == 'POST /api/memos'), hasLength(1));
      expect(atDispatch['attempts'], greaterThan(0));
      await f.expectPrivateTextPending(original);
    },
  );

  test(
    '26.10.0 duplicate create remains recoverable without follow-up write',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final f = await _Fixture.start(version: MemoApiVersion.v2610);
      await f.container
          .read(memoMutationServiceProvider)
          .createQuickInputMemo(
            uid: 'already-created',
            content: 'pending',
            visibility: 'PRIVATE',
            nowSec: 1794000000,
            tags: [],
          );
      final old = (await f.db.listOutboxByMemoUid('already-created')).single;
      f.addRemote('already-created', 'server body');
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.routes, contains('POST /api/memos'));
      expect(
        f.routes.where(
          (r) => r.startsWith('PATCH ') || r.startsWith('DELETE '),
        ),
        isEmpty,
      );
      expect(
        (await f.db.listOutboxByMemoUid('already-created')).single['payload'],
        old['payload'],
      );
      expect(
        (await f.db.getMemoByUid('already-created'))!['content'],
        'pending',
      );
    },
  );

  test(
    '26.10.0 keeps queued location draft and absent cache while pulling other notes',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final f = await _Fixture.start(version: MemoApiVersion.v2610);
      f.addRemote('absent', 'cached');
      f.remote['note']!['location'] = first.toJson();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.seedOldEdit(
        'saved location draft',
        locationChanged: true,
        location: second,
      );
      final old = (await f.db.listOutboxByMemoUid('note')).single;
      await f.restart();
      f.remote.remove('absent');
      f.remote['control']!['content'] = 'pulled';
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.writes, isEmpty);
      expect(f.absenceReads, isEmpty);
      expect(f.remote['note']!['location'], first.toJson());
      final kept = (await f.db.listOutboxByMemoUid('note')).single;
      expect(kept['failure_code'], 'calendar_text_only_write_paused');
      expect(kept['payload'], old['payload']);
      expect(
        (await f.db.getMemoByUid('note'))!['content'],
        'saved location draft',
      );
      expect((await f.db.getMemoByUid('absent'))!['content'], 'cached');
      expect((await f.db.getMemoByUid('control'))!['content'], 'pulled');
    },
  );

  test(
    '26.10.0 leaves an attachment-dependent edit pending without sending text',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final f = await _Fixture.start(version: MemoApiVersion.v2610);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.seedOldEdit('text depending on attachment');
      await f.editPayload((payload) => payload['sync_attachments'] = true);
      final old = (await f.db.listOutboxByMemoUid('note')).single;
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.writes, isEmpty);
      expect(f.remote['note']!['content'], 'seed body');
      expect(
        (await f.db.listOutboxByMemoUid('note')).single['failure_code'],
        'calendar_text_only_write_paused',
      );
      expect(
        (await f.db.listOutboxByMemoUid('note')).single['payload'],
        old['payload'],
      );
      expect(
        (await f.db.getMemoByUid('note'))!['content'],
        'text depending on attachment',
      );
    },
  );

  for (final mode in [
    'set',
    'clear',
    'old ambiguous',
    'malformed',
    'location only',
    'recovered',
  ]) {
    test('cold retry retains $mode and still pulls and pins', () async {
      final f = await _Fixture.start();
      f.remote['note']!['location'] = first.toJson();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      final metadataOnly = mode == 'location only' || mode == 'recovered';
      final localDraft = metadataOnly ? 'seed body' : 'saved local draft';
      await f.edit(
        'note',
        localDraft,
        locationChanged: true,
        location: mode == 'clear' ? null : second,
      );
      if (mode == 'old ambiguous' || mode == 'malformed' || metadataOnly) {
        await f.editPayload((payload) {
          if (mode == 'old ambiguous') {
            payload.remove('location_before_edit');
            payload.remove('content_changed');
            payload.remove('visibility_changed');
          }
          if (mode == 'malformed') payload['location'] = {};
          if (metadataOnly) payload.remove('content');
          if (mode == 'recovered') {
            payload.removeWhere(
              (k, _) => !{
                'uid',
                'visibility',
                'location',
                'location_before_edit',
              }.contains(k),
            );
            payload['superseded_location_source'] = 1;
          }
        });
      }
      final oldId = await f.hold('note');
      final old = (await f.db.listOutboxByMemoUid('note')).single;
      await f.restart();
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await f.db.retryOutboxItem(oldId);
      final memo = LocalMemo.fromDb((await f.db.getMemoByUid('note'))!);
      await f.container
          .read(memoMutationServiceProvider)
          .updateMemo(memo, pinned: true);
      f.remote['control']!['content'] = 'pull applied';
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.writes.map((p) => p.mask), ['pinned,update_time']);
      expect(f.writes.single.body, isNot(contains('location')));
      expect(f.remote['note']!['location'], first.toJson());
      final retained = (await f.db.listOutboxByMemoUid('note')).single;
      expect(retained['id'], oldId);
      expect(retained['payload'], old['payload']);
      expect(retained['failure_code'], heldCode);
      expect((await f.db.getMemoByUid('note'))!['content'], localDraft);
      expect((await f.db.getMemoByUid('control'))!['content'], 'pull applied');
      expect(await f.db.retryOutboxErrors(memoUid: 'note'), 0);
      await f.db.retryOutboxItem(oldId);
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.writes, hasLength(1));
    });
  }

  for (final state in [
    AppDatabase.outboxStateRunning,
    AppDatabase.outboxStateRetry,
  ]) {
    test(
      'cold recovery does not let paused work block a later pin: $state',
      () async {
        final f = await _Fixture.start();
        expect(await f.sync(), isA<MemoSyncSuccess>());
        await f.edit(
          'note',
          'old draft',
          locationChanged: true,
          location: second,
        );
        final old = (await f.db.listOutboxByMemoUid('note')).single;
        expect(await f.db.claimOutboxTaskById(old['id'] as int), isNotNull);
        if (state == AppDatabase.outboxStateRetry) {
          await f.db.markOutboxRetryScheduled(
            old['id'] as int,
            error: 'offline',
            retryAtMs: DateTime.now()
                .add(const Duration(hours: 1))
                .millisecondsSinceEpoch,
          );
        }
        await f.restart();
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        await f.pin();
        f.remote['control']!['content'] = 'pull applied';
        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        expect(f.writes.single.mask, 'pinned,update_time');
        expect(
          (await f.db.listOutboxByMemoUid('note')).single['payload'],
          old['payload'],
        );
        expect((await f.db.getMemoByUid('note'))!['content'], 'old draft');
        expect(
          (await f.db.getMemoByUid('control'))!['content'],
          'pull applied',
        );
      },
    );
  }

  test('new text ACK cannot replace the frozen location job', () async {
    final f = await _Fixture.start();
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.edit(
      'note',
      'retrievable original draft',
      locationChanged: true,
      location: second,
    );
    final old = (await f.db.listOutboxByMemoUid('note')).single;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
    await f.edit('note', 'next independent text');
    f.remote['control']!['content'] = 'pull applied';
    expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
    expect(f.writes.single.body['content'], 'next independent text');
    expect(f.writes.single.body, isNot(contains('location')));
    final kept = (await f.db.listOutboxByMemoUid('note')).single;
    expect(kept['id'], old['id']);
    expect(kept['failure_code'], heldCode);
    expect(kept['payload'], old['payload']);
    expect(
      jsonDecode(kept['payload'] as String)['content'],
      'retrievable original draft',
    );
    expect(
      (await f.db.getMemoByUid('note'))!['content'],
      'next independent text',
    );
    expect((await f.db.getMemoByUid('control'))!['content'], 'pull applied');
  });

  for (final shape in ['ordinary editor', 'legacy snapshot']) {
    test('Android text edit omits $shape location without clearing', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final f = await _Fixture.start();
      f.remote['note']!['location'] = first.toJson();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.edit('note', 'private change');
      if (shape == 'legacy snapshot') {
        await f.editPayload(
          (payload) => payload
            ..remove('content_changed')
            ..remove('visibility_changed')
            ..['location'] = first.toJson(),
        );
      }
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.writes.single.mask.split(','), isNot(contains('location')));
      expect(f.writes.single.body, isNot(contains('location')));
      expect(f.remote['note']!['location'], first.toJson());
      expect(f.remote['note']!['content'], 'private change');
      expect(
        (await f.db.getMemoByUid('note'))!['location_lat'],
        first.latitude,
      );
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
    });
  }

  for (final shape in [
    'queue location',
    'local location',
    'queue null',
    'later clear',
    'plain',
  ]) {
    test('Android create reads both sources: $shape', () async {
      final f = await _Fixture.start();
      await f.container
          .read(memoMutationServiceProvider)
          .createInlineComposeMemo(
            uid: 'new-note',
            content: 'private draft',
            visibility: 'PRIVATE',
            nowSec: 1793500000,
            tags: const [],
            attachments: const [],
            location: shape == 'local location' ? first : null,
            relations: const [],
            pendingAttachments: const [],
          );
      if (shape != 'plain' && shape != 'later clear') {
        await f.editPayload((p) {
          if (shape == 'local location') {
            p.remove('location');
          } else {
            p['location'] = shape == 'queue location' ? first.toJson() : null;
          }
        }, uid: 'new-note');
      }
      if (shape == 'later clear') {
        await f.edit('new-note', 'new local draft', locationChanged: true);
      }
      final prior = (await f.db.listOutboxByMemoUid('new-note')).first;
      await f.restart();
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      if (shape == 'plain') {
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.writes.single.body, isNot(contains('location')));
        expect(f.remote['new-note']!['visibility'], 'PRIVATE');
        expect(f.remote['new-note']!['content'], 'private draft');
        expect(await f.db.listOutboxByMemoUid('new-note'), isEmpty);
        await f.edit('new-note', 'private revision');
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.remote['new-note']!['content'], 'private revision');
        expect(f.writes.last.body, isNot(contains('location')));
        await f.db.deleteMemoAfterRecycleBinMove(
          memoUid: 'new-note',
          draftAttachmentNames: const [],
        );
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.remote['new-note'], isNull);
        expect(await f.db.getMemoByUid('new-note'), isNull);
        expect(await f.db.listOutboxByMemoUid('new-note'), isEmpty);
      } else {
        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        expect(f.writes, isEmpty);
        final row = (await f.db.listOutboxByMemoUid('new-note')).first;
        expect(row['id'], prior['id']);
        expect(row['payload'], prior['payload']);
        expect(row['failure_code'], heldCode);
        expect(
          (await f.db.getMemoByUid('new-note'))!['content'],
          shape == 'later clear' ? 'new local draft' : 'private draft',
        );
      }
    });
  }

  for (final version in [MemoApiVersion.v030, MemoApiVersion.v031]) {
    test('location writes unchanged outside pilot: $version', () async {
      debugDefaultTargetPlatformOverride = version == MemoApiVersion.v030
          ? TargetPlatform.android
          : TargetPlatform.windows;
      final f = await _Fixture.start(version: version);
      f.remote['note']!['location'] = first.toJson();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.edit(
        'note',
        'seed body',
        locationChanged: true,
        location: second,
      );
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.writes.single.body['location'], second.toJson());
    });
  }

  test(
    'empty archived page does not prune public archived cache in pilot',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final f = await _Fixture.start();
      await f.db.upsertMemo(
        uid: 'archived',
        content: 'cached archive',
        visibility: 'PUBLIC',
        pinned: false,
        state: 'ARCHIVED',
        createTimeSec: 1793500000,
        updateTimeSec: 1793500000,
        tags: const [],
        attachments: const [],
        location: null,
        syncState: 0,
      );
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(
        (await f.db.getMemoByUid('archived'))?['content'],
        'cached archive',
      );
    },
  );

  for (final (platform, version, retain) in [
    (TargetPlatform.android, MemoApiVersion.v031, true),
    (TargetPlatform.windows, MemoApiVersion.v031, false),
    (TargetPlatform.android, MemoApiVersion.v030, false),
  ]) {
    for (final state in ['NORMAL', 'ARCHIVED']) {
      test('missing cache policy: $platform $version $state', () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await _Fixture.start(version: version);
        for (final uid in ['clean', 'history', 'present']) {
          f.addRemote(uid, '$uid body');
          f.remote[uid]!['state'] = state;
          f.remote[uid]!['visibility'] = 'PUBLIC';
        }
        expect(await f.sync(), isA<MemoSyncSuccess>());
        final clean = await f.db.getMemoByUid('clean');
        final history = await f.db.getMemoByUid('history');
        expect(clean?['state'], state);
        expect(history?['state'], state);
        final id = await f.db.enqueueOutbox(
          type: 'update_memo',
          payload: {'uid': 'history', 'content': 'recoverable old body'},
        );
        await f.db.markOutboxQuarantined(
          id,
          error: 'fixture history',
          failureCode: 'superseded_memo_body',
          failureKind: 'superseded_review_only',
        );
        final queue = await f.db.listOutboxByMemoUid('history');
        expect(await f.db.listPendingOutboxMemoUids(), contains('history'));
        expect(
          await f.db.listPendingOutboxMemoUids(includeReviewOnly: false),
          isNot(contains('history')),
        );
        f.remote.remove('clean');
        f.remote.remove('history');
        f.remote['present']!['content'] = 'fresh body';
        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        expect((await f.db.getMemoByUid('present'))?['content'], 'fresh body');
        expect(await f.db.listOutboxByMemoUid('history'), queue);
        expect(
          {
            'clean': await f.db.getMemoByUid('clean'),
            'history': await f.db.getMemoByUid('history'),
          },
          {
            'clean': retain ? clean : null,
            'history': retain || version == MemoApiVersion.v030
                ? history
                : null,
          },
        );
        if (retain) expect(f.absenceReads, isEmpty);
      });
    }
  }

  test(
    'explicit delete still removes a pilot memo locally and remotely',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final f = await _Fixture.start();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      final memo = LocalMemo.fromDb((await f.db.getMemoByUid('note'))!);
      await f.container.read(memoDeleteServiceProvider).deleteMemo(memo);
      expect(await f.db.getMemoByUid('note'), isNull);
      expect((await f.db.listRecycleBinItems()).single['memo_uid'], 'note');
      expect(f.remote['note'], isNotNull);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['note'], isNull);
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
    },
  );
}

class _Fixture {
  _Fixture(this.server, this.name, this.version);

  final HttpServer server;
  final String name;
  final MemoApiVersion version;
  final remote = <String, Map<String, Object?>>{};
  final writes = <({String mask, Map<String, dynamic> body})>[];
  final absenceReads = <String>[];
  final routes = <String>[];
  bool get calendar => version == MemoApiVersion.v2610;
  String get userName => calendar ? 'users/demo' : 'users/1';
  String get prefix => calendar ? '/api' : '/api/v1';
  late AppDatabase db;
  late ProviderContainer container;
  late RemoteSyncController controller;

  static Future<_Fixture> start({
    MemoApiVersion version = MemoApiVersion.v031,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final f = _Fixture(server, uniqueDbName('v031_android_text'), version);
    f.addRemote('note', 'seed body');
    f.addRemote('control', 'before pull');
    server.listen(f.handle);
    f.open();
    addTearDown(() async {
      f.controller.dispose();
      f.container.dispose();
      await server.close(force: true);
      await f.db.close();
      await deleteTestDatabase(f.name);
    });
    return f;
  }

  void open() {
    db = AppDatabase(dbName: name);
    controller = RemoteSyncController(
      db: db,
      api: MemoApiFacade.authenticated(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        personalAccessToken: 'fixture-only',
        version: version,
      ),
      currentUserName: userName,
      syncStatusTracker: SyncStatusTracker(),
      syncQueueProgressTracker: SyncQueueProgressTracker(),
      imageBedRepository: ImageBedSettingsRepository(
        const FlutterSecureStorage(),
        accountKey: 'fixture',
      ),
      attachmentPreprocessor: _NoAttachmentWork(),
    );
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        calendarAndroidReadOnlyProvider.overrideWithValue(
          calendar && defaultTargetPlatform == TargetPlatform.android,
        ),
      ],
    );
  }

  Future<void> restart() async {
    controller.dispose();
    container.dispose();
    await db.close();
    open();
  }

  Future<void> editPayload(
    void Function(Map<String, dynamic>) edit, {
    String uid = 'note',
  }) async {
    final row = (await db.listOutboxByMemoUid(uid)).single;
    final payload =
        jsonDecode(row['payload'] as String) as Map<String, dynamic>;
    edit(payload);
    await (await db.db).update(
      'outbox',
      {'payload': jsonEncode(payload)},
      where: 'id = ?',
      whereArgs: [row['id']],
    );
  }

  void addRemote(String uid, String content) {
    remote[uid] = {
      'name': 'memos/$uid',
      'content': content,
      'creator': userName,
      'visibility': 'PRIVATE',
      'pinned': false,
      'state': 'NORMAL',
      'createTime': '2026-03-13T18:00:00Z',
      'updateTime': '2026-03-13T18:00:00Z',
    };
  }

  Future<MemoSyncResult> sync() =>
      HttpOverrides.runWithHttpOverrides(controller.syncNow, _RealHttp());

  Future<void> seedOldEdit(
    String content, {
    bool locationChanged = false,
    MemoLocation? location,
  }) async {
    final prior = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    try {
      await edit(
        'note',
        content,
        locationChanged: locationChanged,
        location: location,
        owner: prior,
      );
    } finally {
      prior.dispose();
    }
  }

  Future<void> edit(
    String uid,
    String content, {
    bool locationChanged = false,
    MemoLocation? location,
    ProviderContainer? owner,
  }) async {
    final draft = LocalMemo.fromDb((await db.getMemoByUid(uid))!);
    await (owner ?? container)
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

  Future<void> pin() async {
    final memo = LocalMemo.fromDb((await db.getMemoByUid('note'))!);
    await container
        .read(memoMutationServiceProvider)
        .updateMemo(memo, pinned: true);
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

  Future<void> Function(Map<String, dynamic>)? createAck;

  Future<Map<String, dynamic>> createPrivateText() async {
    await container
        .read(memoMutationServiceProvider)
        .createQuickInputMemo(
          uid: 'pending-create',
          visibility: 'PRIVATE',
          content: 'local draft',
          nowSec: 1794000000,
          tags: [],
        );
    return (await db.listOutboxByMemoUid('pending-create')).single;
  }

  Future<void> expectPrivateTextPending(Map<String, dynamic> original) async {
    final retained = (await db.listOutboxByMemoUid('pending-create')).single;
    expect(retained['payload'], original['payload']);
    final local = (await db.getMemoByUid('pending-create'))!;
    expect(local['content'], 'local draft');
    expect(local['sync_state'], isNot(0));
    expect(
      await container
          .read(syncQueueControllerProvider)
          .readPausedLocationDraft('pending-create', original['id'] as int),
      'local draft',
    );
  }

  Future<void> handle(HttpRequest request) async {
    final path = request.uri.path;
    final query = request.uri.queryParameters;
    routes.add('${request.method} $path');
    Object body = <String, Object?>{};
    var status = 200;
    if (path == '$prefix/memos') {
      if (request.method == 'POST') {
        final payload =
            jsonDecode(await utf8.decoder.bind(request).join())
                as Map<String, dynamic>;
        writes.add((mask: '', body: payload));
        final uid = query['memoId'] ?? 'new-note';
        if (calendar && remote.containsKey(uid)) {
          status = 409;
        } else {
          addRemote(uid, payload['content'] as String);
          remote[uid]!.addAll(payload);
          final ack = Map<String, dynamic>.of(remote[uid]!);
          await createAck?.call(ack);
          body = ack;
        }
      } else {
        final archived =
            query['state'] == 'ARCHIVED' ||
            (query['filter']?.contains('ARCHIVED') ?? false);
        body = {
          'memos': remote.values
              .where((memo) => (memo['state'] == 'ARCHIVED') == archived)
              .toList(),
        };
      }
    } else if (path == '$prefix/auth/me') {
      body = {
        'user': {'name': userName, if (calendar) 'username': 'demo'},
      };
    } else if (path.startsWith('$prefix/memos/')) {
      final uid = request.uri.pathSegments.last;
      final memo = remote[uid];
      if (memo == null) {
        if (request.method == 'GET') absenceReads.add(uid);
        status = 404;
        body = {'code': 5, 'message': 'memo not found', 'details': []};
      } else if (request.method == 'DELETE') {
        remote.remove(uid);
      } else {
        if (request.method == 'PATCH') {
          final patch =
              jsonDecode(await utf8.decoder.bind(request).join())
                  as Map<String, dynamic>;
          writes.add((mask: query['updateMask']!, body: patch));
          memo.addAll(patch);
          if (patch.containsKey('location') && patch['location'] == null) {
            memo.remove('location');
          }
        }
        body = memo;
      }
    } else {
      status = 404;
    }
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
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
