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
import 'package:memos_flutter_app/data/api/memos_pilot_writes.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/db/database_registry.dart';
import 'package:memos_flutter_app/data/db/db_write_protocol.dart';
import 'package:memos_flutter_app/data/db/desktop_db_write_gateway.dart';
import 'package:memos_flutter_app/data/db/serialized_workspace_write_runner.dart';
import 'package:memos_flutter_app/data/db/workspace_write_host.dart';
import 'package:memos_flutter_app/data/logs/sync_queue_progress_tracker.dart';
import 'package:memos_flutter_app/data/logs/sync_status_tracker.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/app_preferences.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/models/memo_location.dart';
import 'package:memos_flutter_app/data/models/memo_version.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/data/repositories/accounts_repository.dart';
import 'package:memos_flutter_app/data/repositories/image_bed_settings_repository.dart';
import 'package:memos_flutter_app/state/memos/flomo_import_controller.dart';
import 'package:memos_flutter_app/state/memos/memo_mutation_service.dart';
import 'package:memos_flutter_app/state/memos/swashbuckler_diary_import_controller.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_models.dart';
import 'package:memos_flutter_app/state/memos/memo_queue_rules.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';
import 'package:memos_flutter_app/state/memos/memo_delete_service.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/memos/note_input_providers.dart';
import 'package:memos_flutter_app/state/system/database_provider.dart';
import 'package:memos_flutter_app/state/system/logging_provider.dart';
import 'package:memos_flutter_app/state/system/reminder_scheduler.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_controller.dart';
import 'package:memos_flutter_app/state/memos/memo_timeline_mutation_service.dart';
import 'package:memos_flutter_app/state/memos/memo_timeline_provider.dart';

import '../../test_support.dart';

const first = MemoLocation(placeholder: 'existing', latitude: 1, longitude: 2);
const second = MemoLocation(placeholder: 'edited', latitude: 3, longitude: 4);
const heldCode = 'v031_android_location_write_paused';

const _calendarPilotPlatforms = [
  TargetPlatform.android,
  TargetPlatform.windows,
  TargetPlatform.macOS,
  TargetPlatform.linux,
  TargetPlatform.iOS,
];

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  // The calendar (26.x) releases write memos like 0.30 on every platform
  // that can sign in, locations included; so does 0.31 on Android.
  for (final platform in _calendarPilotPlatforms) {
    group('calendar releases on ${platform.name}:', () {
      _calendarPilotTests(platform);
    });
  }
  _v031PilotTests();
}

void _calendarPilotTests(TargetPlatform platform) {
  for (final tag in ['26.10.0', '26.11.1', '26.11.2', '26.11.3']) {
    final listsComments = const {'26.11.2', '26.11.3'}.contains(tag);
    test(
      '$tag paginated pull keeps ordinary SQLite timeline top-level',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await _Fixture.start(
          version: parseMemoApiVersion(tag)!,
          reportedVersion: tag,
        );
        f.paginate = true;
        if (listsComments) {
          f.addRemote('same-author-comment', 'this is a reply');
          f.remote['same-author-comment']!['parent'] = 'memos/note';
        }
        f.addRemote('other-author', 'shared by another user');
        f.remote['other-author']!['creator'] = 'users/other';
        expect(await f.sync(), isA<MemoSyncSuccess>());
        final rows = await f.db.listMemos(state: 'NORMAL', limit: null);
        expect(
          rows.map((row) => row['uid']),
          unorderedEquals(['note', 'control']),
        );
        final pages = f.listQueries.where(
          (query) => query['state'] == 'NORMAL',
        );
        expect(pages.map((q) => q['pageToken']), [null, 'second', 'last']);
        for (final q in pages) {
          expect(q['pageSize'], '300');
          expect(q['filter'], listsComments ? 'parent == null' : null);
          expect(q.keys, isNot(contains('page_token')));
          expect(q.keys, isNot(contains('parent')));
        }
      },
    );
  }

  test(
    '26.11.3 sends a queued edit after restart, and an edit with a location; a cached note the server deleted goes to the recycle bin',
    () async {
      debugDefaultTargetPlatformOverride = platform;
      final f = await _Fixture.start(
        version: parseMemoApiVersion('26.11.3')!,
        useWorkspaceProviders: true,
      );
      f.addRemote('absent', 'cached');
      expect(await f.sync(), isA<MemoSyncSuccess>());
      // An edit of a synced memo is accepted and queued.
      await f.edit('note', 'local edit');
      expect((await f.db.getMemoByUid('note'))!['content'], 'local edit');
      expect(await f.db.listOutboxByMemoUid('note'), hasLength(1));
      await f.restart();
      f.remote.remove('absent');
      f.remote['control']!['content'] = 'fresh after restart';
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['note']!['content'], 'local edit');
      expect(f.writes.single.mask.split(','), contains('content'));
      expect(f.writes.single.mask.split(','), isNot(contains('visibility')));
      expect(f.writes.single.mask.split(','), isNot(contains('location')));
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
      // The server no longer has the note: one exact read, then the recycle
      // bin. Nothing is written to the server for it.
      expect(await f.db.getMemoByUid('absent'), isNull);
      expect(await f.serverRemovedInRecycleBin(), {'absent': 'cached'});
      expect(await f.db.listOutboxByMemoUid('absent'), isEmpty);
      expect(
        (await f.db.getMemoByUid('control'))!['content'],
        'fresh after restart',
      );
      expect(f.absenceReads, ['absent']);
      expect(f.routes.where((r) => r.startsWith('DELETE ')), isEmpty);

      // An edit that carries a location is sent with it, also after a
      // restart.
      f.writes.clear();
      await f.edit(
        'note',
        'edit with a place',
        locationChanged: true,
        location: second,
      );
      await f.restart();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.writes.single.mask.split(','), contains('location'));
      expect(f.writes.single.body['location'], second.toJson());
      expect(f.remote['note']!['content'], 'edit with a place');
      expect(f.remote['note']!['location'], second.toJson());
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
    },
  );

  for (final tag in ['26.10.0', '26.11.1', '26.11.3', '26.12.0']) {
    test('$tag runs imports, queue retry/delete and timeline writes', () async {
      debugDefaultTargetPlatformOverride = platform;
      final f = await _Fixture.start(
        version: parseMemoApiVersion(tag)!,
        reportedVersion: tag,
        useWorkspaceProviders: true,
      );
      // Saved Views (phase 4b) and a memo's files are sent there now.
      expect(f.container.read(serverViewsReadOnlyProvider), isFalse);
      expect(
        releasedAppSendsMemoWrite(tag, MemosPilotWrite.attachments),
        isTrue,
      );
      // Their text memos are queued by the rules of 0.30.
      expect(keepsGuardedMemoQueueRules(tag), isFalse);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      final account = f.container
          .read(appSessionProvider)
          .requireValue
          .currentAccount!;

      // Imports are no longer refused before the archive is opened: what
      // fails here is the archive, which does not exist.
      final notRefused = throwsA(
        isNot(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('Only new private text notes'),
          ),
        ),
      );
      await expectLater(
        const FlomoImportController().importFlomo(
          db: f.db,
          language: AppLanguage.en,
          account: account,
          filePath: 'fixture-does-not-exist.zip',
          onProgress: (_) {},
          isCancelled: () => false,
        ),
        notRefused,
      );
      await expectLater(
        const SwashbucklerDiaryImportController().importArchive(
          db: f.db,
          language: AppLanguage.en,
          account: account,
          filePath: 'fixture-does-not-exist.zip',
          onProgress: (_) {},
          isCancelled: () => false,
        ),
        notRefused,
      );

      // The queue screen's retry: a refused edit is sent again.
      SyncQueueItem itemOf(Map<String, dynamic> row) => SyncQueueItem(
        id: row['id'] as int,
        type: row['type'] as String,
        state: row['state'] as int,
        attempts: row['attempts'] as int,
        createdAt: DateTime.utc(2026),
        preview: null,
        filename: null,
        lastError: null,
        memoUid: 'note',
        attachmentUid: null,
        retryAt: null,
        failureCode: row['failure_code'] as String?,
      );
      final queue = f.container.read(syncQueueControllerProvider);
      await f.edit('note', 'refused once');
      f.failPatchStatus = 400;
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      var held = (await f.db.listOutboxByMemoUid('note')).single;
      expect(held['state'], AppDatabase.outboxStateQuarantined);
      f.failPatchStatus = null;
      await queue.retryItem(itemOf(held));
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['note']!['content'], 'refused once');
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);

      // The queue screen's delete: the refused edit is given up.
      await f.edit('note', 'refused and removed');
      f.failPatchStatus = 400;
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      held = (await f.db.listOutboxByMemoUid('note')).single;
      f.failPatchStatus = null;
      await queue.deleteItem(itemOf(held));
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['note']!['content'], 'refused once');
      expect((await f.db.getMemoByUid('note'))!['content'], 'refused once');

      // Timeline restore and the recycle bin.
      final timeline = f.container.read(memoTimelineServiceProvider);
      await timeline.captureMemoVersion(
        LocalMemo.fromDb((await f.db.getMemoByUid('note'))!),
      );
      await f.edit('note', 'a later body');
      expect(await f.sync(), isA<MemoSyncSuccess>());
      final versions = await f.db.listMemoVersionsByUid('note', limit: 50);
      expect(versions, isNotEmpty);
      final oldest = MemoVersion.fromDb(versions.last);
      await timeline.restoreMemoVersion(oldest);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      final restored = (await f.db.getMemoByUid('note'))!['content'];
      expect(restored, 'refused once');
      expect(f.remote['note']!['content'], restored);
      await timeline.clearRecycleBin();
      expect(await f.db.listRecycleBinItems(), isEmpty);
      expect(f.routes.where((route) => route.contains('/api/v1/')), isEmpty);
    });
  }

  for (final (version, useWriter) in [
    (MemoApiVersion.v2610, true),
    (MemoApiVersion.v2610, false),
    (parseMemoApiVersion('26.11.3')!, true),
  ]) {
    test(
      '${version.versionString} normal editor commits one private create and its edit (proxy: $useWriter)',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await _Fixture.start(
          version: version,
          useWorkspaceProviders: useWriter,
        );
        const uid = 'editor-private';
        const content = '#work\n\nSynthetic editor text';
        expect(await f.db.getMemoByUid(uid), isNull);
        expect(await f.db.listOutboxByMemoUid(uid), isEmpty);
        expect((await f.submitEditor(uid, content)).memoUid, uid);
        if (useWriter) {
          // The ordinary create of every family, through the writer.
          expect(f.writer!.commands, isNotEmpty);
          for (final envelope in f.writer!.commands) {
            expect(envelope.commandType, appDatabaseWriteCommandType);
            expect(envelope.operation, isNot('insertNewPrivateTextAndQueue'));
            expect(envelope.workspaceKey, f.workspaceKey);
            expect(envelope.dbName, f.db.dbName);
          }
        }
        final local = (await f.db.getMemoByUid(uid))!;
        expect(local['content'], content);
        expect(local['visibility'], 'PRIVATE');
        expect(local['sync_state'], 1);
        expect(local['tags'], 'work');
        final task = (await f.db.listOutboxByMemoUid(uid)).single;
        expect(task['type'], 'create_memo');
        expect(task['state'], AppDatabase.outboxStatePending);
        final payload = jsonDecode(task['payload'] as String) as Map;
        expect(payload['uid'], uid);
        expect(payload['content'], content);
        expect(payload['visibility'], 'PRIVATE');
        expect(payload, isNot(contains('calendar_private_create')));
        expect(f.writes, isEmpty);
        await f.restart();
        expect((await f.db.listOutboxByMemoUid(uid)).single, task);
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.remote[uid], containsPair('content', content));
        expect(f.remote[uid], containsPair('visibility', 'PRIVATE'));
        expect(await f.db.listOutboxByMemoUid(uid), isEmpty);
        expect((await f.db.getMemoByUid(uid))!['sync_state'], 0);
        // The memo is edited afterwards like any other.
        await f.edit(uid, 'edited afterwards');
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.routes.where((r) => r == 'POST /api/memos'), hasLength(1));
        expect(
          f.routes.where((r) => r == 'PATCH /api/memos/$uid'),
          hasLength(1),
        );
        expect(f.remote[uid], containsPair('content', 'edited afterwards'));
        expect((await f.db.getMemoByUid(uid))!['content'], 'edited afterwards');
        expect((await f.db.getMemoByUid(uid))!['sync_state'], 0);
      },
    );
  }

  // The desktop writer stores a new note and its create task in one
  // transaction, on every release; what it logs of a failed write names
  // the statement and never the values bound to it.
  for (final (version, label) in const [
    (MemoApiVersion.v2610, '26.10.0'),
    (MemoApiVersion.v030, '0.30.0'),
    (MemoApiVersion.v031, '0.31.0'),
  ]) {
    test(
      '$label normal editor: a note whose task cannot be queued is not stored, and the writer logs no note data',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await _Fixture.start(
          version: version,
          useWorkspaceProviders: true,
        );
        const uid = 'editor-rollback';
        const content = 'Synthetic editor text for rollback #work';
        const errorMarker = 'synthetic_enqueue_error_marker';
        // Fail only after the new memo is visible inside the transaction.
        await (await f.db.db).execute('''
      CREATE TRIGGER fail_editor_enqueue BEFORE INSERT ON outbox
      WHEN NEW.type = 'create_memo' AND EXISTS (
        SELECT 1 FROM memos WHERE uid = 'editor-rollback'
      )
      BEGIN SELECT RAISE(ABORT, '$errorMarker'); END
    ''');
        final diagnostics = <String>[];
        final originalDebugPrint = debugPrint;
        Object? failure;
        // Capture the real LogManager sink in memory; never echo it.
        debugPrint = (message, {wrapWidth}) {
          if (message != null) diagnostics.add(message);
        };
        try {
          await f.submitEditor(uid, content);
        } catch (error) {
          failure = error;
        } finally {
          debugPrint = originalDebugPrint;
        }
        await f.restart();
        expect(failure, isNotNull);
        // Rolled back whole: no note waits to be synced with nothing queued.
        expect(await f.db.getMemoByUid(uid), isNull);
        expect(await f.db.listOutboxByMemoUid(uid), isEmpty);
        expect(await f.db.countOutboxPending(), 0);
        expect(f.writes, isEmpty);

        final failed = diagnostics
            .where((line) => line.contains('Desktop DB write: failed'))
            .toList();
        expect(failed, hasLength(1));
        // The failure stays diagnosable: which write, which kind of error,
        // which statement.
        expect(failed.single, contains('"operation":"upsertMemo"'));
        expect(failed.single, contains('Exception'));
        expect(failed.single, contains('INSERT INTO outbox'));
        expect(
          diagnostics.any((line) => [content, uid, '#work'].any(line.contains)),
          isFalse,
          reason: 'Writer diagnostics must not contain note data.',
        );

        await (await f.db.db).execute('DROP TRIGGER fail_editor_enqueue');
        await f.submitEditor(uid, content);
        expect((await f.db.getMemoByUid(uid))!['content'], content);
        expect(await f.db.listOutboxByMemoUid(uid), hasLength(1));
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.remote[uid], containsPair('content', content));
        expect(
          f.routes.where((r) => r.startsWith('POST ') && r.endsWith('/memos')),
          hasLength(1),
        );
      },
    );
  }

  test(
    '26.10.0 normal editor: a create without a usable answer is settled by the next sync',
    () async => _expectUnconfirmedCreateOnRestart(platform, useWriter: true),
  );

  test(
    '0.31.0 normal editor still queues legacy create and edit with the writer',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final f = await _Fixture.start(useWorkspaceProviders: true);
      const uid = 'legacy-editor';
      const content = 'Synthetic legacy editor text';
      await f.submitEditor(uid, content);
      expect((await f.db.getMemoByUid(uid))!['content'], content);
      final task = (await f.db.listOutboxByMemoUid(uid)).single;
      expect(task['type'], 'create_memo');
      expect(
        jsonDecode(task['payload'] as String),
        isNot(contains('calendar_private_create')),
      );
      await f.edit(uid, 'normal legacy edit');
      expect((await f.db.getMemoByUid(uid))!['content'], 'normal legacy edit');
      expect(
        (await f.db.listOutboxByMemoUid(uid)).map((task) => task['type']),
        containsAll(['create_memo', 'update_memo']),
      );
    },
  );

  test('26.10.0 edits a pulled memo: the text reaches the server', () async {
    debugDefaultTargetPlatformOverride = platform;
    final f = await _Fixture.start(version: MemoApiVersion.v2610);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.edit('note', 'edited on the device');
    expect(
      (await f.db.getMemoByUid('note'))!['content'],
      'edited on the device',
    );
    expect(await f.db.listOutboxByMemoUid('note'), hasLength(1));
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(f.remote['note']!['content'], 'edited on the device');
    final mask = f.writes.single.mask.split(',');
    expect(mask, contains('content'));
    expect(mask, isNot(contains('visibility')));
    expect(mask, isNot(contains('pinned')));
    expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
    expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
  });

  test(
    '26.10.0 holds an edit an earlier build held until the user retries or deletes it',
    () async {
      debugDefaultTargetPlatformOverride = platform;
      final f = await _Fixture.start(version: MemoApiVersion.v2610);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.seedOldEdit('pending text');
      final old = (await f.db.listOutboxByMemoUid('note')).single;
      // An earlier build held every such edit on this server.
      final id = old['id'] as int;
      await f.db.markOutboxQuarantined(
        id,
        error: 'held by an earlier build',
        failureCode: AppDatabase.outboxFailureCalendarTextOnly,
        failureKind: 'remote_conflict',
      );
      f.remote['control']!['content'] = 'new control';
      await f.restart();
      // Held until the user decides: nothing is sent on its own.
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.writes, isEmpty);
      expect(
        (await f.db.listOutboxByMemoUid('note')).single['payload'],
        old['payload'],
      );
      expect((await f.db.getMemoByUid('note'))!['content'], 'pending text');
      expect((await f.db.getMemoByUid('control'))!['content'], 'new control');
      expect(
        await f.container
            .read(syncQueueControllerProvider)
            .readPausedLocationDraft('note', id),
        'pending text',
      );
      // The user retries it: it is sent.
      final mutations = f.container.read(memoMutationServiceProvider);
      await mutations.retryOutboxItem(outboxId: id);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['note']!['content'], 'pending text');
      expect(f.writes.single.mask.split(','), contains('content'));
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);

      // Or deletes it: nothing is sent, and the memo follows the server.
      await f.seedOldEdit('given up');
      final second = (await f.db.listOutboxByMemoUid('note')).single;
      await f.db.markOutboxQuarantined(
        second['id'] as int,
        error: 'held by an earlier build',
        failureCode: AppDatabase.outboxFailureCalendarTextOnly,
        failureKind: 'remote_conflict',
      );
      f.writes.clear();
      await mutations.deleteSyncQueueItem(
        outboxId: second['id'] as int,
        memoUid: 'note',
      );
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.writes, isEmpty);
      expect(f.remote['note']!['content'], 'pending text');
      expect((await f.db.getMemoByUid('note'))!['content'], 'pending text');
    },
  );

  test('26.10.0 sends a queued old edit after restart and pull', () async {
    debugDefaultTargetPlatformOverride = platform;
    final f = await _Fixture.start(version: MemoApiVersion.v2610);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.seedOldEdit('pending text');
    f.remote['control']!['content'] = 'new control';
    await f.restart();
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(f.remote['note']!['content'], 'pending text');
    expect(f.writes.single.mask.split(','), contains('content'));
    expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
    expect((await f.db.getMemoByUid('note'))!['content'], 'pending text');
    expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
    expect((await f.db.getMemoByUid('control'))!['content'], 'new control');
  });

  test(
    '26.10.0 creates public and protected memos, and deletes a memo',
    () async {
      debugDefaultTargetPlatformOverride = platform;
      final f = await _Fixture.start(version: MemoApiVersion.v2610);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      final mutations = f.container.read(memoMutationServiceProvider);
      for (final visibility in ['PUBLIC', 'PROTECTED']) {
        final uid = 'new-${visibility.toLowerCase()}';
        await mutations.createQuickInputMemo(
          uid: uid,
          visibility: visibility,
          content: 'for $visibility',
          nowSec: 1794000000,
          tags: [],
        );
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.remote[uid]?['visibility'], visibility);
        expect(f.remote[uid]?['content'], 'for $visibility');
        expect(await f.db.listOutboxByMemoUid(uid), isEmpty);
        expect((await f.db.getMemoByUid(uid))!['sync_state'], 0);
      }
      final memo = LocalMemo.fromDb((await f.db.getMemoByUid('note'))!);
      await f.container.read(memoDeleteServiceProvider).deleteMemo(memo);
      expect(await f.db.getMemoByUid('note'), isNull);
      expect((await f.db.listRecycleBinItems()).map((row) => row['memo_uid']), [
        'note',
      ]);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['note'], isNull);
      expect(
        f.routes.where((r) => r == 'DELETE /api/memos/note'),
        hasLength(1),
      );
    },
  );

  test(
    '26.10.0 pulls and creates private text, then edits and deletes it; its location on the server is left alone',
    () async {
      debugDefaultTargetPlatformOverride = platform;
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
      f.writes.clear();
      await f.edit('new-text', 'changed private text');
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['new-text']?['content'], 'changed private text');
      expect(f.remote['new-text']?['location'], first.toJson());
      expect(f.writes.single.mask.split(','), isNot(contains('location')));
      expect(f.writes.single.body, isNot(contains('location')));
      final memo = LocalMemo.fromDb((await f.db.getMemoByUid('new-text'))!);
      await f.container.read(memoDeleteServiceProvider).deleteMemo(memo);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['new-text'], isNull);
      expect(await f.db.getMemoByUid('new-text'), isNull);
      expect(f.routes, containsAllInOrder(['POST /api/memos']));
      expect(f.routes.where((route) => route.contains('/api/v1/')), isEmpty);
      expect(
        f.routes.where((r) => r == 'PATCH /api/memos/new-text'),
        hasLength(1),
      );
      expect(
        f.routes.where((r) => r == 'DELETE /api/memos/new-text'),
        hasLength(1),
      );
    },
  );

  for (final missingField in ['visibility', 'name']) {
    test(
      '26.10.0 keeps the draft when create ACK omits $missingField',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await _Fixture.start(version: MemoApiVersion.v2610);
        final original = await f.createPrivateText();
        f.createAck = (ack) async {
          ack.remove(missingField);
          if (missingField == 'name') ack['name'] = 'pending-create';
        };
        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        await f.expectPrivateTextPending(original);
        expect(f.routes.where((r) => r == 'POST /api/memos'), hasLength(1));
        // Another sync does not send it again.
        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        expect(f.routes.where((r) => r == 'POST /api/memos'), hasLength(1));
        // The user retries it: the server has the memo already, which
        // settles the task. One memo, with the draft's text.
        f.createAck = null;
        await f.container
            .read(memoMutationServiceProvider)
            .retryOutboxItem(outboxId: original['id'] as int);
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.routes.where((r) => r == 'POST /api/memos'), hasLength(2));
        expect(await f.db.listOutboxByMemoUid('pending-create'), isEmpty);
        expect(
          f.remote.values.where((memo) => memo['content'] == 'local draft'),
          hasLength(1),
        );
        expect(f.patchMasks, ['create_time']);
        final local = (await f.db.getMemoByUid('pending-create'))!;
        expect(local['content'], 'local draft');
        expect(local['sync_state'], 0);
      },
    );
  }

  test(
    '26.10.0 cold recovery: a create already dispatched is settled by the next sync',
    () async => _expectUnconfirmedCreateOnRestart(platform, useWriter: false),
  );

  test(
    '26.10.0 a create the server already has is taken as done; its text is not sent again',
    () async {
      debugDefaultTargetPlatformOverride = platform;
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
      f.addRemote('already-created', 'pending');
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.routes.where((r) => r == 'POST /api/memos'), hasLength(1));
      // The one follow-up write names the memo's time and nothing else.
      expect(f.patchMasks, ['create_time']);
      expect(
        f.writes.where((write) => write.mask.isNotEmpty).single.body.keys,
        isNot(contains('content')),
      );
      expect(f.routes.where((r) => r.startsWith('DELETE ')), isEmpty);
      expect(await f.db.listOutboxByMemoUid('already-created'), isEmpty);
      expect(
        (await f.db.getMemoByUid('already-created'))!['content'],
        'pending',
      );
      expect((await f.db.getMemoByUid('already-created'))!['sync_state'], 0);
      expect(f.remote['already-created']!['content'], 'pending');
    },
  );

  test(
    '26.10.0 sends a queued location edit while pulling other notes; a cached note the server deleted goes to the recycle bin',
    () async {
      debugDefaultTargetPlatformOverride = platform;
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
      expect(old['failure_code'], isNull);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.writes.single.body['location'], second.toJson());
      expect(f.absenceReads, ['absent']);
      expect(f.remote['note']!['location'], second.toJson());
      expect(f.remote['note']!['content'], 'saved location draft');
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      final note = (await f.db.getMemoByUid('note'))!;
      expect(note['content'], 'saved location draft');
      expect(note['sync_state'], 0);
      expect(await f.db.getMemoByUid('absent'), isNull);
      expect(await f.serverRemovedInRecycleBin(), {'absent': 'cached'});
      expect((await f.db.getMemoByUid('control'))!['content'], 'pulled');
    },
  );

  test(
    '26.10.0 sends the text of an edit and its attachment list in one write',
    () async {
      debugDefaultTargetPlatformOverride = platform;
      final f = await _Fixture.start(version: MemoApiVersion.v2610);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.seedOldEdit('text depending on attachment');
      await f.editPayload((payload) => payload['sync_attachments'] = true);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      // The server checks the text against the list it is given with it.
      expect(f.remote['note']!['content'], 'text depending on attachment');
      final write = f.writes.single;
      expect(write.mask.split(','), containsAll(['content', 'attachments']));
      expect(write.body['attachments'], isEmpty);
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
    },
  );
}

/// The v0.31 text pilot: Android only, as before.
void _v031PilotTests() {
  for (final mode in [
    'set',
    'clear',
    'old ambiguous',
    'malformed',
    'location only',
    'recovered',
  ]) {
    test('cold retry sends $mode, then pulls and pins', () async {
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
      expect(old['id'], oldId);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      // The retried task goes first, with its location; a location that is
      // not one (malformed) is not sent and the server's stays.
      expect(f.writes, hasLength(2));
      expect(f.writes.last.mask, 'pinned,update_time');
      final sent = f.writes.first;
      final expected = switch (mode) {
        'clear' => null,
        'malformed' => first,
        _ => second,
      };
      if (mode == 'malformed') {
        expect(sent.mask.split(','), isNot(contains('location')));
      } else {
        expect(sent.mask.split(','), contains('location'));
        expect(sent.body['location'], expected?.toJson());
      }
      expect(f.remote['note']!['location'], expected?.toJson());
      expect(f.remote['note']!['content'], localDraft);
      expect(f.remote['note']!['pinned'], isTrue);
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      final local = (await f.db.getMemoByUid('note'))!;
      expect(local['content'], localDraft);
      expect(local['location_lat'], expected?.latitude);
      expect(local['sync_state'], 0);
      expect((await f.db.getMemoByUid('control'))!['content'], 'pull applied');
    });
  }

  for (final state in [
    AppDatabase.outboxStateRunning,
    AppDatabase.outboxStateRetry,
  ]) {
    test(
      'cold recovery sends a location edit before a later pin, as on 0.30: $state',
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
        final waits = state == AppDatabase.outboxStateRetry;
        expect(
          await f.sync(),
          waits ? isA<MemoSyncFailure>() : isA<MemoSyncSuccess>(),
        );
        if (waits) {
          // A task that waits for its retry time holds the queue behind it,
          // as on every family (the sync says the queue is blocked); the pin
          // is not sent before it.
          expect(f.writes, isEmpty);
          expect(
            (await f.db.listOutboxByMemoUid('note')).first['payload'],
            old['payload'],
          );
          await (await f.db.db).update(
            'outbox',
            {'retry_at': 0},
            where: 'id = ?',
            whereArgs: [old['id']],
          );
          expect(await f.sync(), isA<MemoSyncSuccess>());
        }
        expect(f.writes.map((w) => w.mask), [
          'content,update_time,location',
          'pinned,update_time',
        ]);
        expect(f.writes.first.body['location'], second.toJson());
        expect(f.remote['note']!['location'], second.toJson());
        expect(f.remote['note']!['pinned'], isTrue);
        expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
        final note = (await f.db.getMemoByUid('note'))!;
        expect(note['content'], 'old draft');
        expect(note['sync_state'], 0);
        expect(
          (await f.db.getMemoByUid('control'))!['content'],
          'pull applied',
        );
      },
    );
  }

  test('a location edit and a later text edit are both sent', () async {
    final f = await _Fixture.start();
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.edit(
      'note',
      'retrievable original draft',
      locationChanged: true,
      location: second,
    );
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(f.writes.single.body['location'], second.toJson());
    await f.edit('note', 'next independent text');
    f.remote['control']!['content'] = 'pull applied';
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(f.writes.last.body['content'], 'next independent text');
    expect(f.writes.last.body, isNot(contains('location')));
    expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
    expect(f.remote['note']!['content'], 'next independent text');
    expect(f.remote['note']!['location'], second.toJson());
    final note = (await f.db.getMemoByUid('note'))!;
    expect(note['content'], 'next independent text');
    expect(note['sync_state'], 0);
    expect((await f.db.getMemoByUid('control'))!['content'], 'pull applied');
  });

  for (final shape in ['ordinary editor', 'legacy snapshot']) {
    test('Android text edit keeps the server location: $shape', () async {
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
      // The ordinary editor sends no location for a text edit. A snapshot
      // of a build before field intents names the memo's location, and is
      // sent whole, as on 0.30: the location it names is the one it had.
      final mask = f.writes.single.mask.split(',');
      if (shape == 'legacy snapshot') {
        expect(mask, contains('location'));
        expect(f.writes.single.body['location'], first.toJson());
      } else {
        expect(mask, isNot(contains('location')));
        expect(f.writes.single.body, isNot(contains('location')));
      }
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
        // The create is sent with the location the queue or the memo
        // names; a later clear follows it.
        expect(prior['failure_code'], isNull);
        expect(await f.sync(), isA<MemoSyncSuccess>());
        final create = f.writes.first.body;
        final wanted = switch (shape) {
          'queue location' || 'local location' => first,
          _ => null,
        };
        expect(create['location'], wanted?.toJson());
        if (shape == 'later clear') {
          expect(f.writes.last.mask.split(','), contains('location'));
          expect(f.writes.last.body['location'], isNull);
        } else {
          expect(f.writes, hasLength(1));
        }
        expect(f.remote['new-note']!['location'], wanted?.toJson());
        expect(await f.db.listOutboxByMemoUid('new-note'), isEmpty);
        final local = (await f.db.getMemoByUid('new-note'))!;
        expect(
          local['content'],
          shape == 'later clear' ? 'new local draft' : 'private draft',
        );
        expect(local['location_lat'], wanted?.latitude);
        expect(local['sync_state'], 0);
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
    'an archived note no list returns leaves the pilot cache only once an exact read says the server does not have it',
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
      // The list alone removes nothing: while the exact read is refused the
      // note stays.
      f.refuseMemoReads = true;
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(
        (await f.db.getMemoByUid('archived'))?['content'],
        'cached archive',
      );
      expect(await f.serverRemovedInRecycleBin(), isEmpty);

      f.refuseMemoReads = false;
      await f.restart();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(await f.db.getMemoByUid('archived'), isNull);
      expect(await f.serverRemovedInRecycleBin(), {
        'archived': 'cached archive',
      });
      expect(f.absenceReads, ['archived']);
      expect(f.writes, isEmpty);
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
        // A clean note the server deleted leaves on every family once its
        // exact read says so. One with records kept for review stays, except
        // on v0.31 off Android, which confirms it with the strict read.
        final keepsHistory = retain || version == MemoApiVersion.v030;
        expect(
          {
            'clean': await f.db.getMemoByUid('clean'),
            'history': await f.db.getMemoByUid('history'),
          },
          {'clean': null, 'history': keepsHistory ? history : null},
        );
        expect(await f.serverRemovedInRecycleBin(), {
          'clean': 'clean body',
          if (!keepsHistory) 'history': 'history body',
        });
        expect(f.absenceReads, ['clean', if (!keepsHistory) 'history']);
        expect(f.writes, isEmpty);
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

Future<void> _expectUnconfirmedCreateOnRestart(
  TargetPlatform platform, {
  required bool useWriter,
}) async {
  debugDefaultTargetPlatformOverride = platform;
  final f = await _Fixture.start(
    version: MemoApiVersion.v2610,
    useWorkspaceProviders: useWriter,
  );
  const uid = 'pending-create';
  if (useWriter) await f.submitEditor(uid, 'local draft');
  final original = useWriter
      ? (await f.db.listOutboxByMemoUid(uid)).single
      : await f.createPrivateText();
  late Map<String, dynamic> atDispatch;
  f.createAck = (ack) async {
    atDispatch = (await f.db.listOutboxByMemoUid(uid)).single;
    ack.clear(); // No usable ACK reached the client.
  };
  expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
  await f.expectPrivateTextPending(original);
  // Restore the durable state captured during POST before the rejected ACK.
  // Reopen the same SQLite workspace as on cold recovery.
  await (await f.db.db).update(
    'outbox',
    atDispatch,
    where: 'id = ?',
    whereArgs: [original['id']],
  );
  await f.db.updateMemoSyncState(uid, syncState: 1);
  await f.restart();
  f.createAck = null;
  // The task was running when the app stopped: it is sent again, the server
  // says it has the memo already, and that settles it. One memo, the draft.
  expect(await f.sync(), isA<MemoSyncSuccess>());
  expect(f.routes.where((r) => r == 'POST /api/memos'), hasLength(2));
  // The one follow-up write names the memo's time and nothing else.
  expect(f.patchMasks, ['create_time']);
  expect(f.routes.where((r) => r.startsWith('DELETE ')), isEmpty);
  expect(await f.db.listOutboxByMemoUid(uid), isEmpty);
  expect(
    f.remote.values.where((memo) => memo['content'] == 'local draft'),
    hasLength(1),
  );
  final local = (await f.db.getMemoByUid(uid))!;
  expect(local['content'], 'local draft');
  expect(local['sync_state'], 0);
}

class _RecordingWriteHost extends SerializingWorkspaceWriteHost {
  _RecordingWriteHost()
    : super(
        runner: SerializedWorkspaceWriteRunner(),
        broadcaster: const DesktopDbChangeBroadcaster(),
      );

  final commands = <DbWriteEnvelope>[];

  @override
  Future<T> execute<T>({
    required DbWriteEnvelope envelope,
    required Future<Object?> Function() localExecute,
    required T Function(Object? raw) decode,
  }) {
    commands.add(envelope);
    return super.execute(
      envelope: envelope,
      localExecute: localExecute,
      decode: decode,
    );
  }
}

class _Fixture {
  _Fixture(
    this.server,
    this.workspaceKey,
    this.version,
    this.useWorkspaceProviders, [
    String? reportedVersion,
  ]) : reportedVersion = reportedVersion ?? version.versionString;

  /// The exact version the fake server reports (defaults to the family's).
  final String reportedVersion;

  final HttpServer server;
  final String workspaceKey;
  final MemoApiVersion version;
  final bool useWorkspaceProviders;
  String get name => useWorkspaceProviders
      ? databaseNameForAccountKey(workspaceKey)
      : workspaceKey;
  Uri get baseUrl => Uri.parse('http://127.0.0.1:${server.port}');
  final remote = <String, Map<String, Object?>>{};
  final writes = <({String mask, Map<String, dynamic> body})>[];
  final absenceReads = <String>[];
  final routes = <String>[];
  bool get calendar =>
      version.versionString == '26.10.0' || version.versionString == '26.11.3';
  bool paginate = false;

  /// Answers every read of a single memo with a server error.
  bool refuseMemoReads = false;

  /// Answers every PATCH of a memo with this status, when set.
  int? failPatchStatus;

  /// The update masks of the PATCH requests received, in order.
  Iterable<String> get patchMasks =>
      writes.map((write) => write.mask).where((mask) => mask.isNotEmpty);

  /// Content by uid of the recycle-bin entries sync made for notes the
  /// server deleted.
  Future<Map<String, Object?>> serverRemovedInRecycleBin() async => {
    for (final row in await db.listRecycleBinItems())
      if (jsonDecode(row['payload_json'] as String) case {
        'origin': 'remote_delete',
        'memo': {'content': final Object? content},
      })
        row['memo_uid'] as String: content,
  };
  final listQueries = <Map<String, String>>[];
  String get userName => calendar ? 'users/demo' : 'users/1';
  String get prefix => calendar ? '/api' : '/api/v1';
  late AppDatabase db;
  late ProviderContainer container;
  late RemoteSyncController controller;
  _RecordingWriteHost? writer;

  static Future<_Fixture> start({
    MemoApiVersion version = MemoApiVersion.v031,
    bool useWorkspaceProviders = false,
    String? reportedVersion,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final f = _Fixture(
      server,
      uniqueDbName('v031_android_text'),
      version,
      useWorkspaceProviders,
      reportedVersion,
    );
    f.addRemote('note', 'seed body');
    f.addRemote('control', 'before pull');
    server.listen(f.handle);
    if (useWorkspaceProviders) {
      FlutterSecureStorage.setMockInitialValues({});
      addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
      await AccountsRepository(const FlutterSecureStorage()).write(
        AccountsState(
          accounts: [
            Account(
              key: f.workspaceKey,
              baseUrl: f.baseUrl,
              personalAccessToken: 'fixture-only',
              user: const User.empty(),
              instanceProfile: InstanceProfile(
                version: f.reportedVersion,
                mode: '',
                instanceUrl: '',
                owner: '',
              ),
            ),
          ],
          currentKey: f.workspaceKey,
        ),
      );
    }
    await f.open();
    addTearDown(() async {
      f.controller.dispose();
      f.container.dispose();
      await server.close(force: true);
      await f.closeDatabase();
      await deleteTestDatabase(f.name);
    });
    return f;
  }

  Future<void> open() async {
    if (useWorkspaceProviders) {
      // Observe envelopes without replacing the production writer or gateway.
      final host = writer = _RecordingWriteHost();
      container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(const FlutterSecureStorage()),
          workspaceWriteHostProvider.overrideWithValue(host),
          reminderSchedulerProvider.overrideWith(_NoReminderScheduler.new),
          // The provider's own notifier is disposed twice with its container.
          syncQueueProgressTrackerProvider.overrideWith(
            (_) => SyncQueueProgressTracker(),
          ),
          // As the app wires it, but without the app's own sync run: the
          // fixture's controller is the one that talks to the server.
          memoTimelineServiceProvider.overrideWith(
            (ref) => MemoTimelineService(
              db: ref.watch(databaseProvider),
              account: ref
                  .watch(appSessionProvider)
                  .valueOrNull
                  ?.currentAccount,
              triggerSync: () async {},
              mutations: ref.watch(memoTimelineMutationServiceProvider),
              keepsGuardedQueueRules: () => requiresItemScopedOutboxRetry(ref),
            ),
          ),
        ],
      );
      await container
          .read(appSessionProvider.notifier)
          .setCurrentKey(workspaceKey);
      expect(
        container.read(appSessionProvider).requireValue.currentKey,
        workspaceKey,
      );
      expect(
        container.read(desktopDbWriteGatewayProvider),
        isA<LocalDesktopDbWriteGateway>(),
      );
      db = container.read(databaseProvider);
      expect(db.dbName, name);
    } else {
      db = AppDatabase(dbName: name);
      container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          reminderSchedulerProvider.overrideWith(_NoReminderScheduler.new),
          if (calendar)
            appSessionProvider.overrideWith((_) => _FixtureSession(this)),
        ],
      );
    }
    controller = RemoteSyncController(
      db: db,
      api: MemoApiFacade.authenticated(
        baseUrl: baseUrl,
        personalAccessToken: 'fixture-only',
        version: version,
        serverVersion: reportedVersion,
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
  }

  Future<void> closeDatabase() =>
      useWorkspaceProviders ? DatabaseRegistry.closeAll() : db.close();

  Future<void> restart() async {
    controller.dispose();
    container.dispose();
    await closeDatabase();
    await open();
  }

  Future<NoteInputSubmitResult> submitEditor(String uid, String content) =>
      NoteInputSubmitCoordinator(
        controller: container.read(noteInputControllerProvider),
        uidFactory: () => uid,
        now: () => DateTime.utc(2026, 11, 7),
      ).submit(
        NoteInputSubmitDraft(
          content: content,
          visibility: 'PRIVATE',
          location: null,
          relations: const [],
          pendingAttachments: const [],
          deferredInlineImageRequests: const [],
        ),
      );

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
    // Kept for the user to review: it is not sent again on its own.
    expect(retained['state'], AppDatabase.outboxStateQuarantined);
    expect(retained['id'], original['id']);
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
        listQueries.add(query);
        final archived =
            query['state'] == 'ARCHIVED' ||
            (query['filter']?.contains('ARCHIVED') ?? false);
        final memos = remote.values
            .where((memo) => (memo['state'] == 'ARCHIVED') == archived)
            .where(
              (memo) =>
                  query['filter'] != 'parent == null' || memo['parent'] == null,
            )
            .toList();
        final token = query['pageToken'];
        body = {
          'memos': !paginate || archived
              ? memos
              : switch (token) {
                  null => memos.take(1).toList(),
                  'second' => memos.skip(1).toList(),
                  _ => [],
                },
          if (paginate && !archived)
            'nextPageToken': switch (token) {
              null => 'second',
              'second' => 'last',
              _ => '',
            },
        };
      }
    } else if (path == '$prefix/auth/me') {
      body = {
        'user': {'name': userName, if (calendar) 'username': 'demo'},
      };
    } else if (path.startsWith('$prefix/memos/')) {
      final uid = request.uri.pathSegments.last;
      final memo = remote[uid];
      if (refuseMemoReads && request.method == 'GET') {
        status = 503;
        body = {'code': 14, 'message': 'unavailable', 'details': []};
      } else if (memo == null) {
        if (request.method == 'GET') absenceReads.add(uid);
        status = 404;
        body = {'code': 5, 'message': 'memo not found', 'details': []};
      } else if (request.method == 'DELETE') {
        remote.remove(uid);
      } else {
        if (request.method == 'PATCH' && failPatchStatus != null) {
          await utf8.decoder.bind(request).join();
          status = failPatchStatus!;
          body = {'code': 3, 'message': 'refused by the fixture'};
        } else if (request.method == 'PATCH') {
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

/// The account of a fixture that has no stored accounts: the code that
/// queues a task routes by its server's version, as the app does.
class _FixtureSession extends AppSessionController {
  _FixtureSession(_Fixture f)
    : _version = f.reportedVersion,
      super(
        AsyncValue.data(
          AppSessionState(
            accounts: [
              Account(
                key: f.workspaceKey,
                baseUrl: f.baseUrl,
                personalAccessToken: 'fixture-only',
                user: const User.empty(),
                instanceProfile: InstanceProfile(
                  version: f.reportedVersion,
                  mode: '',
                  instanceUrl: '',
                  owner: '',
                ),
                serverVersionOverride: f.version.versionString,
              ),
            ],
            currentKey: f.workspaceKey,
          ),
        ),
      );

  final String _version;

  @override
  String resolveEffectiveServerVersionForAccount({required Account account}) =>
      _version;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Reminders talk to the notification plugin, which a test has no host for.
class _NoReminderScheduler extends ReminderScheduler {
  _NoReminderScheduler(super.ref);

  @override
  Future<void> rescheduleAll({bool force = false, String? caller}) async {}
}
