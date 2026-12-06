import 'dart:convert';
import 'dart:io';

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
      expect(f.reads, ['note']);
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
  bool ignoreBodyPatch = false;
  bool changeAudienceAfterBody = false;
  int interruptedRequests = 0;
  void Function()? onNormalList;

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
    if (path == '/api/v1/auth/me') {
      body = {
        'user': {'name': 'users/1', 'username': 'fixture'},
      };
    } else if (path == '/api/v1/memos') {
      final archived =
          query['state'] == 'ARCHIVED' ||
          (query['filter']?.contains('ARCHIVED') ?? false);
      if (!archived) onNormalList?.call();
      if (archived) {
        body = {'memos': []};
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
      } else {
        if (request.method == 'PATCH') {
          final patch =
              jsonDecode(await utf8.decoder.bind(request).join())
                  as Map<String, dynamic>;
          final mask = query['updateMask']!;
          patches.add((mask: mask, body: patch));
          if (!(ignoreLocationPatch && mask == 'location') &&
              !(ignoreBodyPatch && patch.containsKey('content'))) {
            memo.addAll(patch);
            if (patch.containsKey('location') && patch['location'] == null) {
              memo.remove('location');
            }
          }
          if (changeAudienceAfterBody && patch.containsKey('content')) {
            memo['visibility'] = 'PUBLIC';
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
