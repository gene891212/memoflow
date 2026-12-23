import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_coordinator.dart';
import 'package:memos_flutter_app/application/sync/sync_request.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/memo_location.dart';
import 'package:memos_flutter_app/data/models/memo_version.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/features/memos/memo_markdown.dart';
import 'package:memos_flutter_app/features/memos/memo_version_preview_screen.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';
import 'package:memos_flutter_app/state/memos/memo_timeline_provider.dart';
import 'package:memos_flutter_app/state/sync/sync_coordinator_provider.dart';
import 'package:memos_flutter_app/state/system/database_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

import '../../test_support.dart';

const _uid = 'memo';
const _historyPayload = {
  'memo': {'content': 'previous revision', 'visibility': 'PRIVATE'},
};

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  // Every server is sent the location of the restored version, 0.31 and
  // the calendar releases on Android included.
  for (final (platform, version) in [
    (TargetPlatform.android, '0.31.0'),
    (TargetPlatform.android, '26.11.3'),
    (TargetPlatform.windows, '26.11.3'),
    (TargetPlatform.windows, '0.31.0'),
    (TargetPlatform.android, '0.30.0'),
    (TargetPlatform.android, null),
  ]) {
    test('version restore write scope: $platform $version', () async {
      debugDefaultTargetPlatformOverride = platform;
      final db = AppDatabase(dbName: uniqueDbName('memo_history_scope'));
      final sync = _RecordingSync();
      final container = _makeContainer(version, db, sync: sync);
      addTearDown(() async {
        container.dispose();
        await db.close();
      });
      await db.upsertMemo(
        uid: _uid,
        content: 'current draft',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1793500000,
        updateTimeSec: 1793500000,
        tags: const [],
        attachments: const [],
        location: const MemoLocation(
          placeholder: 'fixture',
          latitude: 1,
          longitude: 2,
        ),
        syncState: 1,
      );
      final outboxId = await db.enqueueOutbox(
        type: 'update_memo',
        payload: {'uid': _uid, 'content': 'recoverable pending body'},
      );
      await db.markOutboxQuarantined(
        outboxId,
        error: 'fixture hold',
        failureCode: 'v031_android_location_write_paused',
        failureKind: 'remote_conflict',
      );
      await db.insertMemoVersion(
        memoUid: _uid,
        snapshotTime: 1793500000000,
        summary: 'previous revision',
        payloadJson: jsonEncode(_historyPayload),
      );
      final versions = await db.listMemoVersionsByUid(_uid, limit: 50);
      final versionFromHistory = (await container.read(
        memoVersionsProvider(_uid).future,
      )).single;
      expect(versionFromHistory.payload, _historyPayload);
      final queue = await db.listOutboxByMemoUid(_uid);
      final service = container.read(memoTimelineServiceProvider);
      await service.restoreMemoVersion(versionFromHistory);
      final restored = (await db.getMemoByUid(_uid))!;
      expect(restored['content'], 'previous revision');
      // The version had no location: the restore takes it away too.
      expect(restored['location_lat'], isNull);
      expect(restored['sync_state'], isNot(0));
      // A restore overwrites: it takes the place of the memo's queued work,
      // the task an earlier build held included, and the draft it replaces
      // is a version.
      expect(queue.single['id'], outboxId);
      final added = (await db.listOutboxByMemoUid(_uid)).single;
      expect(added['id'], isNot(outboxId));
      final payload = jsonDecode(added['payload'] as String) as Map;
      expect(payload['content'], 'previous revision');
      expect(payload, containsPair('location', null));
      expect(
        await db.listMemoVersionsByUid(_uid, limit: 50),
        hasLength(versions.length + 1),
      );
      expect(sync.calls, 1);
    });
  }

  for (final itemType in ['memo', 'attachment']) {
    test(
      'once a pilot: a $itemType recycle entry is restored through the queue',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final db = AppDatabase(dbName: uniqueDbName('restore_recycle_scope'));
        final sync = _RecordingSync();
        final container = _makeContainer('0.31.0', db, sync: sync);
        addTearDown(() async {
          container.dispose();
          await db.close();
        });
        await db.upsertMemo(
          uid: _uid,
          content: 'current draft',
          visibility: 'PRIVATE',
          pinned: false,
          state: 'NORMAL',
          createTimeSec: 1793500000,
          updateTimeSec: 1793500000,
          tags: const [],
          attachments: const [],
          location: const MemoLocation(
            placeholder: 'fixture',
            latitude: 1,
            longitude: 2,
          ),
          syncState: 1,
        );
        await db.enqueueOutbox(
          type: 'update_memo',
          payload: {'uid': _uid, 'content': 'pending body'},
        );
        final snapshot = File.fromUri(support.root.uri.resolve('fixture.txt'));
        await snapshot.writeAsString('synthetic attachment');
        final now = DateTime.now().millisecondsSinceEpoch;
        await db.insertRecycleBinItem(
          itemType: itemType,
          memoUid: _uid,
          summary: 'previous snapshot',
          payloadJson: jsonEncode(
            itemType == 'memo'
                ? _historyPayload
                : {
                    'attachment': {
                      'name': 'attachments/fixture',
                      'filename': 'fixture.txt',
                      'type': 'text/plain',
                      'externalLink': snapshot.uri.toString(),
                    },
                  },
          ),
          deletedTime: now,
          expireTime: now + const Duration(days: 1).inMilliseconds,
        );
        final memo = await db.getMemoByUid(_uid);
        final queue = await db.listOutboxByMemoUid(_uid);
        final archived = await db.listRecycleBinItems();
        final service = container.read(memoTimelineServiceProvider);
        await service.restoreRecycleBinItem(
          RecycleBinItem.fromDb(archived.single),
        );
        final restored = (await db.getMemoByUid(_uid))!;
        final after = await db.listOutboxByMemoUid(_uid);
        final added = after.where((row) => row['id'] != queue.single['id']);
        if (itemType == 'memo') {
          // The entry overwrites the memo, its location included (it had
          // none): as on every server, it takes the place of the memo's
          // queued work.
          expect(after, hasLength(1));
          expect(restored['content'], 'previous revision');
          expect(restored['location_lat'], isNull);
          final payload = jsonDecode(added.single['payload'] as String) as Map;
          expect(added.single['type'], 'update_memo');
          expect(payload['content'], 'previous revision');
          expect(payload, containsPair('location', null));
        } else {
          // An attachment entry leaves the memo's location as it is.
          for (final column in [
            'location_placeholder',
            'location_lat',
            'location_lng',
          ]) {
            expect(restored[column], memo![column]);
          }
          // The task queued before the restore is still there, as it was.
          expect(
            after.where((row) => row['id'] == queue.single['id']).single,
            queue.single,
          );
          expect(restored['content'], 'current draft');
          expect(restored['attachments_json'], contains('fixture.txt'));
          expect(
            added.map((row) => row['type']),
            contains('upload_attachment'),
          );
        }
        expect(restored['sync_state'], isNot(0));
        expect(await db.listRecycleBinItems(), isEmpty);
        expect(sync.calls, 1);
      },
    );
  }

  for (final version in ['26.11.3', '0.31.0', '0.30.0']) {
    testWidgets(
      'version preview on Android $version',
      (tester) async {
        final db = AppDatabase(dbName: uniqueDbName('memo_history_preview'));
        final container = _makeContainer(version, db);
        addTearDown(container.dispose);
        final t = AppLocale.en.build();
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: TranslationProvider(
              child: MaterialApp(
                home: MemoVersionPreviewScreen(
                  version: MemoVersion(
                    id: 1,
                    memoUid: _uid,
                    snapshotTime: DateTime.utc(2026),
                    summary: 'previous revision',
                    payload: _historyPayload,
                  ),
                ),
              ),
            ),
          ),
        );
        expect(
          tester.widget<MemoMarkdown>(find.byType(MemoMarkdown)).data,
          'previous revision',
        );
        final restore = find.widgetWithText(
          TextButton,
          t.strings.legacy.msg_restore,
        );
        // Restore is offered on every server; no trial notice is left.
        expect(tester.widget<TextButton>(restore).onPressed, isNotNull);
        expect(find.textContaining('read-only'), findsNothing);
        expect(find.textContaining('trial'), findsNothing);
      },
      variant: const TargetPlatformVariant({TargetPlatform.android}),
    );
  }
}

ProviderContainer _makeContainer(
  String? version,
  AppDatabase db, {
  _RecordingSync? sync,
}) => ProviderContainer(
  overrides: [
    databaseProvider.overrideWithValue(db),
    appSessionProvider.overrideWith((_) => _Session(version)),
    if (sync != null) syncCoordinatorProvider.overrideWith((_) => sync),
  ],
);

class _Session extends AppSessionController {
  _Session(String? version)
    : super(
        AsyncValue.data(
          AppSessionState(
            currentKey: version == null ? 'local-library' : 'remote',
            accounts: [
              Account(
                key: 'remote',
                baseUrl: Uri.parse('https://example.invalid'),
                personalAccessToken: '',
                user: const User.empty(),
                instanceProfile: InstanceProfile(
                  version: version ?? '0.31.0',
                  mode: '',
                  instanceUrl: '',
                  owner: '',
                ),
              ),
            ],
          ),
        ),
      );

  // The version the restore queues for, as the session resolves it.
  @override
  String resolveEffectiveServerVersionForAccount({required Account account}) =>
      account.instanceProfile.version;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingSync extends DesktopSyncFacade {
  _RecordingSync() : super(SyncCoordinatorState.initial);

  int calls = 0;

  @override
  Future<SyncRunResult> requestSync(SyncRequest request) async {
    calls++;
    return const SyncRunSkipped();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
