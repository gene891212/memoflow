import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrintSynchronously;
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
import 'package:memos_flutter_app/data/models/image_bed_settings.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/repositories/image_bed_settings_repository.dart';
import 'package:memos_flutter_app/state/memos/memo_mutation_service.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/system/database_provider.dart';

import '../../test_support.dart';

const target = 'qa-target';
const control = 'qa-control';
const saved = 'previous private revision';
const draft = 'new private local draft';
const controlBefore = 'control revision one';
const controlAfter = 'control revision two';
const filter = 'pinned == false';
const timestamp = '2026-01-01T00:00:00Z';

void evidence(String phase, Map<String, Object?> values) {
  debugPrintSynchronously(
    'QA_EVIDENCE ${jsonEncode({'phase': phase, ...values})}',
  );
}

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());

  test('saved View pin + next pull preserves pending private draft', exercise);
  test(
    'pull preserves queued content despite stale synced state',
    () => exercise(staleState: true),
  );
  test(
    'pull keeps a quarantined body and its queue record',
    () => exercise(quarantined: true),
  );
  test(
    'pull restores false-clean state without rebinding a quarantined body',
    () => exercise(staleState: true, quarantined: true),
  );
  test(
    'newer pull keeps a deferred v0.31 body bound to its original memo',
    () => exercise(newerRemote: true),
  );
  test(
    'a queued pin keeps its memo unsynced; the pull of other memos goes on',
    () => exercise(metadataOnly: true),
  );
  test(
    'successful body retry after pin converges on next pull',
    () => exercise(converge: true),
  );
}

Future<void> exercise({
  bool staleState = false,
  bool quarantined = false,
  bool metadataOnly = false,
  bool converge = false,
  bool newerRemote = false,
}) async {
  final dbName = uniqueDbName('view_pin_pull_qa');
  final db = AppDatabase(dbName: dbName);
  final container = ProviderContainer(
    overrides: [databaseProvider.overrideWithValue(db)],
  );
  addTearDown(() async {
    container.dispose();
    await db.close();
    await deleteTestDatabase(dbName);
  });
  final sqlite = await db.db;
  Future<List<Map<String, Object?>>> queue() =>
      sqlite.query('outbox', orderBy: 'id');
  final targetRemote = remoteMemo(target, saved);
  final controlRemote = remoteMemo(control, controlBefore);
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  final patches = <({String? mask, Map<String, dynamic> body})>[];
  final events = <String>[];
  Map<String, dynamic>? targetAtPull;
  List<Map<String, Object?>>? queueAtPull;
  Map<String, Object?>? targetSent;
  var checkFinalPull = false;
  var targetPullResponses = 0;
  var pinResponses = 0;
  var bodyResponses = 0;
  var appliedBodyPullResponses = 0;
  var allowBody = false;
  server.listen((request) async {
    final path = request.uri.path;
    final query = request.uri.queryParameters;
    final method = request.method;
    final raw = await utf8.decoder.bind(request).join();
    final response = request.response;
    Object payload = <String, Object?>{};
    var status = HttpStatus.ok;
    var isPin = false;
    var isTargetPull = false;
    if (method == 'GET' && path == '/api/v1/users/fixture/views') {
      events.add('view');
      payload = {
        'memoViews': [
          {
            'name': 'users/fixture/views/unpinned',
            'title': 'Unpinned',
            'filter': filter,
          },
        ],
      };
    } else if (method == 'GET' && path == '/api/v1/memos/$target') {
      payload = targetRemote;
    } else if (method == 'PATCH' && path == '/api/v1/memos/$target') {
      final body = (jsonDecode(raw) as Map).cast<String, dynamic>();
      final mask = query['updateMask'];
      patches.add((mask: mask, body: body));
      final fields = mask?.split(',').toSet() ?? <String>{};
      isPin =
          body['pinned'] == true &&
          fields.contains('pinned') &&
          fields.difference({'pinned', 'update_time'}).isEmpty &&
          body.keys.toSet().difference({
            'name',
            'pinned',
            'updateTime',
          }).isEmpty;
      if (isPin) {
        targetRemote['pinned'] = true;
        targetRemote['updateTime'] =
            body['updateTime'] ?? '2026-01-01T00:00:01Z';
        payload = targetRemote;
      } else if (allowBody &&
          body['content'] == draft &&
          fields.difference({'content', 'update_time'}).isEmpty &&
          fields.contains('content') &&
          body.keys.toSet().difference({
            'name',
            'content',
            'updateTime',
          }).isEmpty) {
        targetRemote['content'] = body['content'];
        targetRemote['updateTime'] = body['updateTime'];
        payload = targetRemote;
        bodyResponses++;
      } else {
        status = HttpStatus.badRequest;
      }
    } else if (method == 'GET' && path == '/api/v1/memos') {
      final archived =
          query['state'] == 'ARCHIVED' ||
          (query['filter'] ?? '').contains('ARCHIVED');
      final isView = query['filter'] == filter;
      if (isView) events.add('view_results');
      final rows = archived
          ? <Map<String, Object?>>[]
          : isView
          ? [targetRemote].where((row) => row['pinned'] == false).toList()
          : [targetRemote, controlRemote];
      if (checkFinalPull && !isView && !archived) {
        if (staleState) {
          // Model an old persisted false-clean state before applying the page.
          await db.updateMemoSyncState(
            target,
            syncState: 0,
            lastError: quarantined ? 'fixture isolation' : null,
          );
        }
        if (metadataOnly) targetRemote['content'] = 'new server-only body';
        targetAtPull = await db.getMemoByUid(target);
        if (quarantined || newerRemote) {
          // A genuinely newer remote revision must not rebind a held task.
          final localTime = targetAtPull!['update_time'] as int;
          targetRemote['updateTime'] = DateTime.fromMillisecondsSinceEpoch(
            (localTime + 1) * 1000,
            isUtc: true,
          ).toIso8601String();
        }
        queueAtPull = await queue();
        targetSent = Map.of(targetRemote);
        isTargetPull = true;
      }
      if (allowBody &&
          !isView &&
          !archived &&
          bodyResponses == 1 &&
          targetRemote['content'] == draft &&
          (await queue()).isEmpty) {
        appliedBodyPullResponses++;
      }
      payload = {'memos': rows, 'nextPageToken': ''};
    } else {
      status = HttpStatus.notFound;
    }
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(payload));
    await response.close();
    if (isPin) {
      pinResponses++;
      events.add('pin_200');
    }
    if (isTargetPull) {
      targetPullResponses++;
      events.add('same_row_pull_200');
    }
  });
  final api = MemoApiFacade.authenticated(
    baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    personalAccessToken: 'synthetic-loopback-only',
    version: MemoApiVersion.v031,
  );
  final controller = RemoteSyncController(
    db: db,
    api: api,
    currentUserName: 'users/fixture',
    syncStatusTracker: SyncStatusTracker(),
    syncQueueProgressTracker: SyncQueueProgressTracker(),
    imageBedRepository: _FixtureImageBed(),
    attachmentPreprocessor: _UnusedAttachmentPreprocessor(),
  );
  addTearDown(controller.dispose);
  Future<T> http<T>(Future<T> Function() work) =>
      HttpOverrides.runWithHttpOverrides(work, _LoopbackHttp());

  expect(await http(controller.syncNow), isA<MemoSyncSuccess>());
  expect((await db.getMemoByUid(control))?['content'], controlBefore);
  expect((await db.getMemoByUid(target))?['content'], saved);
  final view = (await http(
    () => api.listShortcuts(userName: 'users/fixture'),
  )).single;
  expect(view.isMemoView, isTrue);
  final (results, _) = await http(
    () => api.listMemos(
      state: 'NORMAL',
      filter: view.filter,
      filterIsServerCel: true,
    ),
  );
  final snapshot = LocalMemo.fromRemote(results.single);
  expect(snapshot.uid, target);
  expect(snapshot.visibility, 'PRIVATE');
  expect(snapshot.content, saved);
  expect(snapshot.pinned, isFalse);
  final service = container.read(memoMutationServiceProvider);
  // Pin first in the FIFO; edit before the pending pin is sent.
  await service.updateMemo(snapshot, pinned: true);
  final pin = (await queue()).single;
  final pinPayload = jsonDecode(pin['payload'] as String);
  expect(pinPayload, {
    'uid': target,
    'pinned': true,
    'update_time': isA<int>(),
  });
  final afterPin = (await db.getMemoByUid(target))!;
  expect(afterPin['content'], saved);
  expect(afterPin['pinned'], 1);
  if (metadataOnly) {
    await db.enqueueOutbox(
      type: 'update_memo',
      payload: {
        'uid': target,
        'pinned': true,
        'update_time': afterPin['update_time'],
      },
    );
    await db.enqueueOutbox(
      type: 'upload_attachment',
      payload: {'memo_uid': control, 'attachment_uid': 'synthetic-attachment'},
    );
  } else {
    await service.updateMemoContent(LocalMemo.fromDb(afterPin), draft);
  }
  final queued = await queue();
  expect(queued, hasLength(metadataOnly ? 3 : 2));
  final body = queued[1];
  expect(body['type'], 'update_memo');
  final bodyId = body['id'] as int;
  final bodyPayload = jsonDecode(body['payload'] as String) as Map;
  expect(bodyPayload['content'], metadataOnly ? null : draft);
  expect(bodyPayload['uid'], target);
  expect(bodyPayload['visibility'], metadataOnly ? null : 'PRIVATE');
  expect(bodyId, greaterThan(pin['id'] as int));
  final retryAt = DateTime.now()
      .toUtc()
      .add(const Duration(hours: 1))
      .millisecondsSinceEpoch;
  await db.markOutboxRetryScheduled(
    bodyId,
    error: 'fixture deferred retry',
    retryAtMs: retryAt,
  );
  if (quarantined) {
    await db.markOutboxQuarantined(
      bodyId,
      error: 'fixture isolation',
      failureCode: 'fixture',
      failureKind: 'fatal_immediate',
    );
    await db.updateMemoSyncState(
      target,
      syncState: 2,
      lastError: 'fixture isolation',
    );
  }
  final scheduled = (await queue())[1];
  if (!quarantined) {
    expect(scheduled['state'], AppDatabase.outboxStateRetry);
  }
  expect(scheduled['payload'], body['payload']);
  final before = (await db.getMemoByUid(target))!;
  expect(before['sync_state'], isNot(0));
  expect(before['content'], metadataOnly ? saved : draft);
  expect(before['visibility'], 'PRIVATE');
  evidence('before_sync', {
    'view_selected': true,
    'pin_first': true,
    'private': true,
    'body_is_local_draft': true,
    'sync_state': before['sync_state'],
    'body_retry_scheduled': true,
  });

  controlRemote['content'] = controlAfter;
  controlRemote['updateTime'] = '2026-01-01T00:00:02Z';
  checkFinalPull = true;
  final syncResult = await http(controller.syncNow);
  final after = (await db.getMemoByUid(target))!;
  final persistedControl = (await db.getMemoByUid(control))!;
  final afterQueue = await queue();
  if (metadataOnly) {
    expect(syncResult, isA<MemoSyncFailure>());
    expect(pinResponses, 1);
    expect(patches, hasLength(1));
    expect(targetPullResponses, 1);
    // A second pin of the memo is still queued: the memo stays unsynced, as
    // on every other family, and the pull leaves it as the device has it
    // until that task is settled. The other memo of the page still pulls.
    expect(targetAtPull?['sync_state'], isNot(0));
    expect(after['content'], saved);
    expect(after['sync_state'], isNot(0));
    expect(after['pinned'], 1);
    expect(persistedControl['content'], controlAfter);
    expect(persistedControl['sync_state'], 0);
    expect(
      afterQueue,
      queued
          .skip(1)
          .map((row) => row['id'] == bodyId ? scheduled : row)
          .toList(),
    );
    return;
  }
  final sameId = afterQueue.length == 1 && afterQueue.single['id'] == bodyId;
  final samePayload = sameId && afterQueue.single['payload'] == body['payload'];
  final sameSchedule =
      sameId &&
      afterQueue.single['retry_at'] == scheduled['retry_at'] &&
      afterQueue.single['state'] == scheduled['state'];
  final pinAcknowledged =
      pinResponses == 1 &&
      patches.length == 1 &&
      !patches.single.body.containsKey('content') &&
      targetRemote['pinned'] == true;
  final pinCompletedBeforePull =
      queueAtPull?.length == 1 &&
      queueAtPull?.single['id'] == bodyId &&
      queueAtPull?.single['payload'] == body['payload'];
  final gotSameRow =
      targetPullResponses == 1 &&
      targetSent?['name'] == 'memos/$target' &&
      targetSent?['content'] == saved &&
      targetSent?['visibility'] == 'PRIVATE' &&
      targetSent?['pinned'] == true;
  final controlAdvanced =
      persistedControl['content'] == controlAfter &&
      persistedControl['sync_state'] == 0 &&
      persistedControl['visibility'] == 'PRIVATE';
  final draftPreserved = after['content'] == draft;
  final statePending = after['sync_state'] != 0;
  final report = <String, Object?>{
    'result_type': syncResult.runtimeType.toString(),
    'events': events,
    'patch_count': patches.length,
    'patch_mask': patches.singleOrNull?.mask,
    'metadata_acknowledged': pinAcknowledged,
    'pin_outbox_completed_before_pull': pinCompletedBeforePull,
    'target_pull_200_count': targetPullResponses,
    'pull_returned_same_private_pinned_row_with_previous_body': gotSameRow,
    'pre_response_body_is_local_draft': targetAtPull?['content'] == draft,
    'pre_response_sync_state': targetAtPull?['sync_state'],
    'post_pull_target_has_remote_timestamp':
        after['update_time'] ==
        (DateTime.parse(
              targetRemote['updateTime'] as String,
            ).millisecondsSinceEpoch ~/
            1000),
    'remote_timestamp_not_a_newer_conflict':
        (DateTime.parse(
              targetRemote['updateTime'] as String,
            ).millisecondsSinceEpoch ~/
            1000) <=
        (before['update_time'] as int),
    'control_sqlite_updated_from_same_page': controlAdvanced,
    'local_body': draftPreserved
        ? 'draft'
        : after['content'] == saved
        ? 'previous_server_revision'
        : 'other',
    'local_sync_state': after['sync_state'],
    'local_pinned': after['pinned'] == 1,
    'local_private': after['visibility'] == 'PRIVATE',
    'original_body_id_unchanged': sameId,
    'original_body_payload_unchanged': samePayload,
    'body_retry_schedule_unchanged': sameSchedule,
    'body_retry_still_future': retryAt > DateTime.now().millisecondsSinceEpoch,
  };
  evidence('after_pull', report);
  if (quarantined) {
    expect(syncResult, isA<MemoSyncSuccessWithAttention>());
  } else {
    expect(
      syncResult,
      isA<MemoSyncFailure>(),
      reason: 'FIFO still has a future retry',
    );
  }
  expect(events, ['view', 'view_results', 'pin_200', 'same_row_pull_200']);
  expect(pinAcknowledged, isTrue);
  expect(pinCompletedBeforePull, isTrue);
  expect(gotSameRow, isTrue);
  expect(targetAtPull?['content'], draft);
  expect(
    report['remote_timestamp_not_a_newer_conflict'],
    !(quarantined || newerRemote),
  );
  expect(controlAdvanced, isTrue);
  expect(report['body_retry_still_future'], isTrue);
  evidence('gates', {'status': 'passed'});
  expect({
    'local draft preserved': draftPreserved,
    'local state not synced': statePending,
    'local pinned': after['pinned'] == 1,
    'local private': after['visibility'] == 'PRIVATE',
    'outbox ID unchanged': sameId,
    'outbox payload unchanged': samePayload,
    'outbox retry unchanged': sameSchedule,
  }, everyElementIsTrue);
  if (!staleState) {
    expect(
      targetAtPull?['sync_state'],
      quarantined ? 2 : 1,
      reason: 'the pin ACK cannot acknowledge the body',
    );
  } else {
    expect(targetAtPull?['sync_state'], 0);
  }
  if (quarantined) {
    expect(after['last_error'], 'fixture isolation');
    expect(afterQueue.single, scheduled);
  }
  if (converge) {
    checkFinalPull = false;
    allowBody = true;
    controlRemote['content'] = 'control revision after body ACK';
    controlRemote['updateTime'] = '2026-01-01T00:00:03Z';
    await db.retryOutboxItem(bodyId);
    final retried = (await queue()).single;
    expect(retried['id'], bodyId);
    expect(retried['payload'], body['payload']);
    expect(await http(controller.syncNow), isA<MemoSyncSuccess>());
    expect(patches, hasLength(2));
    expect(patches.last.body['content'], draft);
    expect(targetRemote['content'], draft);
    expect(await queue(), isEmpty);
    final converged = (await db.getMemoByUid(target))!;
    expect(converged['content'], draft);
    expect(converged['pinned'], 1);
    expect(converged['sync_state'], 0);
    expect(bodyResponses, 1);
    expect(appliedBodyPullResponses, 1);
    expect(
      (await db.getMemoByUid(control))?['content'],
      'control revision after body ACK',
    );
  }
}

final everyElementIsTrue = predicate<Map<String, bool>>(
  (checks) => checks.values.every((value) => value),
  'all post-pull invariants are true',
);

Map<String, Object?> remoteMemo(String uid, String content) => {
  'name': 'memos/$uid',
  'creator': 'users/fixture',
  'content': content,
  'visibility': 'PRIVATE',
  'pinned': false,
  'state': 'NORMAL',
  'createTime': timestamp,
  'updateTime': timestamp,
  'tags': [],
  'resources': [],
};

class _LoopbackHttp extends HttpOverrides {}

class _FixtureImageBed extends ImageBedSettingsRepository {
  _FixtureImageBed()
    : super(const FlutterSecureStorage(), accountKey: 'fixture');
  @override
  Future<ImageBedSettings> read() async => ImageBedSettings.defaults;
}

class _UnusedAttachmentPreprocessor implements AttachmentPreprocessor {
  @override
  Future<AttachmentPreprocessResult> preprocess(
    AttachmentPreprocessRequest request,
  ) =>
      throw StateError('The text-only fixture must not preprocess attachments');
}
