import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/db/db_write_protocol.dart';
import 'package:memos_flutter_app/data/db/desktop_db_write_gateway.dart';

import '../../test_support.dart';

Map<String, dynamic> _payloadOf(Map<String, dynamic> row) =>
    (jsonDecode(row['payload'] as String) as Map).cast<String, dynamic>();

DbWriteEnvelope _envelope(String operation, Map<String, dynamic> payload) =>
    DbWriteEnvelope(
      requestId: 'request-$operation',
      workspaceKey: 'workspace-app',
      dbName: '',
      commandType: appDatabaseWriteCommandType,
      operation: operation,
      payload: payload,
      originRole: 'desktop_settings',
      originWindowId: 11,
    );

/// Sends every write of a window database to the database that owns the file,
/// as the desktop write proxy does.
class _ForwardingGateway implements DesktopDbWriteGateway {
  _ForwardingGateway(this.owner);

  final AppDatabase owner;
  final List<String> operations = <String>[];

  @override
  bool get isRemote => true;

  @override
  Future<T> execute<T>({
    required String workspaceKey,
    required String dbName,
    required String commandType,
    required String operation,
    required Map<String, dynamic> payload,
    required Future<Object?> Function() localExecute,
    required T Function(Object? raw) decode,
  }) async {
    operations.add(operation);
    // The payload crosses a process boundary as JSON.
    final wire = (jsonDecode(jsonEncode(payload)) as Map)
        .cast<String, dynamic>();
    return decode(
      await owner.executeWriteEnvelopeLocally(_envelope(operation, wire)),
    );
  }
}

void main() {
  late TestSupport support;
  late String dbName;
  late AppDatabase db;

  setUpAll(() async {
    support = await initializeTestSupport();
  });

  tearDownAll(() async {
    await support.dispose();
  });

  setUp(() async {
    dbName = uniqueDbName('app_database_outbox_intents');
    db = AppDatabase(dbName: dbName, workspaceKey: 'workspace-app');
    await db.upsertMemo(
      uid: 'note',
      content: 'local body',
      visibility: 'PROTECTED',
      pinned: true,
      state: 'ARCHIVED',
      createTimeSec: 1773424800,
      updateTimeSec: 1773424900,
      tags: const [],
      attachments: const [],
      location: null,
      relationCount: 0,
      syncState: 2,
      lastError: 'boom',
    );
  });

  tearDown(() async {
    await db.close();
    await deleteTestDatabase(dbName);
  });

  Future<int> queue(Map<String, dynamic> payload) =>
      db.enqueueOutbox(type: 'update_memo', payload: payload);

  Future<void> fail(int id, {String code = 'http_client_fatal'}) =>
      db.markOutboxQuarantined(
        id,
        error: 'failed',
        failureCode: code,
        failureKind: 'fatal_immediate',
      );

  Future<Map<String, dynamic>> payloadOf(int id) async => _payloadOf(
    (await db.listOutboxByMemoUid('note')).singleWhere((r) => r['id'] == id),
  );

  Future<Object?> syncState() async =>
      (await db.getMemoByUid('note'))!['sync_state'];

  group('recording what a running task has left to send', () {
    const rest = <String, dynamic>{'uid': 'note', 'sync_attachments': true};

    test('rewrites the running task and reports one row', () async {
      final id = await queue({'uid': 'note', 'content': 'local body'});
      expect((await db.claimNextOutboxRunnable())!['id'], id);

      expect(await db.rewriteRunningOutboxPayload(id, rest), 1);
      expect(await payloadOf(id), rest);
    });

    test('reports zero rows and changes nothing when the task is not '
        'running or is gone', () async {
      const original = <String, dynamic>{'uid': 'note', 'content': 'body'};
      final pending = await queue(original);
      expect(await db.rewriteRunningOutboxPayload(pending, rest), 0);
      expect(await payloadOf(pending), original);

      await fail(pending);
      expect(await db.rewriteRunningOutboxPayload(pending, rest), 0);
      expect(await payloadOf(pending), original);

      await db.deleteOutbox(pending);
      expect(await db.rewriteRunningOutboxPayload(pending, rest), 0);
    });

    test('the desktop write envelope returns the row count', () async {
      final id = await queue({'uid': 'note', 'content': 'local body'});
      Future<Object?> rewrite() => db.executeWriteEnvelopeLocally(
        _envelope('rewriteRunningOutboxPayload', <String, dynamic>{
          'id': id,
          // As decoded from the wire: not a Map<String, dynamic>.
          'payload': <Object?, Object?>{
            'uid': 'note',
            'sync_attachments': true,
          },
        }),
      );

      expect(await rewrite(), 0);
      await db.claimNextOutboxRunnable();
      expect(await rewrite(), 1);
      expect(await payloadOf(id), rest);
    });

    test('a window database gets the owner\'s row count', () async {
      final gateway = _ForwardingGateway(db);
      final window = AppDatabase(
        dbName: dbName,
        workspaceKey: 'workspace-app',
        writeGateway: gateway,
      );
      final id = await queue({'uid': 'note', 'content': 'local body'});

      expect(await window.rewriteRunningOutboxPayload(id, rest), 0);
      await db.claimNextOutboxRunnable();
      expect(await window.rewriteRunningOutboxPayload(id, rest), 1);
      expect(gateway.operations, [
        'rewriteRunningOutboxPayload',
        'rewriteRunningOutboxPayload',
      ]);
      expect(await payloadOf(id), rest);
    });
  });

  group('deleting tasks', () {
    // An editor save that changed only the body.
    const body = <String, dynamic>{
      'uid': 'note',
      'intent_format': 1,
      'content': 'edited body',
      'content_changed': true,
      'visibility': 'PRIVATE',
      'visibility_changed': false,
      'pinned': false,
      'pinned_changed': false,
    };
    // A later editor save that changed only the audience.
    const audience = <String, dynamic>{
      'uid': 'note',
      'intent_format': 1,
      'content': 'edited body',
      'content_changed': false,
      'visibility': 'PUBLIC',
      'visibility_changed': true,
      'pinned': false,
      'pinned_changed': false,
    };

    Future<void> delete(List<int> ids) =>
        db.deleteOutboxItemsKeepingLaterSnapshots(memoUid: 'note', ids: ids);

    group('an upload given up after a file of the memo was uploaded', () {
      // An editor save with new files: the edit leaves the list to them.
      const waiting = <String, dynamic>{
        ...body,
        'sync_attachments': true,
        'has_pending_attachments': true,
      };
      Map<String, dynamic> upload(String uid, {bool owed = false}) => {
        'uid': uid,
        'memo_uid': 'note',
        'file_path': '$uid.bin',
        'filename': '$uid.bin',
        if (owed) 'memo_attachment_list_owed': true,
      };

      Future<List<Map<String, dynamic>>> edits() =>
          db.listOutboxByMemoUid('note', types: const {'update_memo'});

      test('the edit that waited keeps the attachment list', () async {
        final edit = await db.enqueueOutbox(
          type: 'update_memo',
          payload: waiting,
        );
        final last = await db.enqueueOutbox(
          type: 'upload_attachment',
          payload: upload('b', owed: true),
        );

        await delete([last]);

        final row = (await edits()).single;
        expect(row['id'], edit);
        expect(_payloadOf(row)['sync_attachments'], true);
        expect(_payloadOf(row), isNot(contains('has_pending_attachments')));
      });

      test('with no file uploaded, the edit gives the list up', () async {
        await db.enqueueOutbox(type: 'update_memo', payload: waiting);
        final last = await db.enqueueOutbox(
          type: 'upload_attachment',
          payload: upload('b'),
        );

        await delete([last]);

        final payload = _payloadOf((await edits()).single);
        expect(payload, isNot(contains('sync_attachments')));
        expect(payload, isNot(contains('has_pending_attachments')));
      });

      test('with no edit queued, a task is queued for the list', () async {
        final last = await db.enqueueOutbox(
          type: 'upload_attachment',
          payload: upload('b', owed: true),
        );

        await delete([last]);

        expect(_payloadOf((await edits()).single), {
          'uid': 'note',
          'intent_format': 1,
          'sync_attachments': true,
        });
      });

      test('another upload still queued takes the list over', () async {
        await db.enqueueOutbox(type: 'update_memo', payload: waiting);
        final given = await db.enqueueOutbox(
          type: 'upload_attachment',
          payload: upload('b', owed: true),
        );
        await db.enqueueOutbox(type: 'upload_attachment', payload: upload('c'));

        await delete([given]);

        final left = (await db.listOutboxByMemoUid(
          'note',
          types: const {'upload_attachment'},
        )).single;
        expect(_payloadOf(left)['memo_attachment_list_owed'], true);
        expect(_payloadOf((await edits()).single), waiting);
      });

      test('a record kept for review does not take the list: a task is '
          'queued for it', () async {
        final record = await db.enqueueOutbox(
          type: 'update_memo',
          payload: waiting,
        );
        await db.markOutboxQuarantined(
          record,
          error: 'superseded',
          failureCode: AppDatabase.outboxFailureSupersededMemoBody,
          failureKind: 'superseded_review_only',
        );
        final last = await db.enqueueOutbox(
          type: 'upload_attachment',
          payload: upload('b', owed: true),
        );

        await delete([last]);

        final rows = await edits();
        expect(rows, hasLength(2));
        expect(rows.first['id'], record);
        expect(_payloadOf(rows.first), isNot(contains('sync_attachments')));
        expect(_payloadOf(rows.last), {
          'uid': 'note',
          'intent_format': 1,
          'sync_attachments': true,
        });
      });

      test('a memo that is yet to be created attaches its files when it '
          'is: nothing is queued for the list', () async {
        await db.enqueueOutbox(
          type: 'create_memo',
          payload: {'uid': 'note', 'content': 'body'},
        );
        final last = await db.enqueueOutbox(
          type: 'upload_attachment',
          payload: upload('b', owed: true),
        );

        await delete([last]);

        expect(await edits(), isEmpty);
      });
    });

    test('a body stays to be sent when a later task carries it', () async {
      final failed = await queue(body);
      await fail(failed);
      final later = await queue(audience);
      final latest = await queue(audience);

      await delete([failed]);

      // Only the flag of the first later carrier changes.
      expect(await payloadOf(later), {...audience, 'content_changed': true});
      expect(await payloadOf(latest), audience);
      expect(await db.listOutboxByMemoUid('note'), hasLength(2));
      expect(await syncState(), 2);
    });

    test('audience and pin are handed over the same way', () async {
      final failed = await queue({
        ...audience,
        'pinned': true,
        'pinned_changed': true,
      });
      final later = await queue({
        ...body,
        'visibility': 'PUBLIC',
        'pinned': true,
      });

      await delete([failed]);

      expect(await payloadOf(later), {
        ...body,
        'visibility': 'PUBLIC',
        'visibility_changed': true,
        'pinned': true,
        'pinned_changed': true,
      });
    });

    test('nothing changes when a later task sends the field anyway', () async {
      final failed = await queue(body);
      final carrier = await queue(audience);
      final resend = await queue({...body, 'content': 'newer body'});

      await delete([failed]);

      expect(await payloadOf(carrier), audience);
      expect(await payloadOf(resend), {...body, 'content': 'newer body'});
    });

    test('a field is given up when no later task carries it: an earlier '
        'task, a metadata-only task and other kinds of task do not', () async {
      final earlier = await queue(audience);
      final failed = await queue({
        ...body,
        'state': 'ARCHIVED',
        'create_time': 5,
        'location': null,
        'relations': <Object?>[
          {'relatedMemoUid': 'x'},
        ],
        'sync_attachments': true,
      });
      final pin = await queue({'uid': 'note', 'pinned': true});
      await db.enqueueOutbox(
        type: 'upload_attachment',
        payload: {'uid': 'att', 'memo_uid': 'note'},
      );

      await delete([failed]);

      expect(await payloadOf(earlier), audience);
      expect(await payloadOf(pin), {'uid': 'note', 'pinned': true});
      final rows = await db.listOutboxByMemoUid('note');
      expect(rows.map((r) => r['type']), [
        'update_memo',
        'update_memo',
        'upload_attachment',
      ]);
    });

    /// Marks [id] as claimed by the sync worker: what it sends is no longer
    /// read from its row.
    Future<void> claim(int id) async => (await db.db).update(
      'outbox',
      {'state': AppDatabase.outboxStateRunning},
      where: 'id = ?',
      whereArgs: [id],
    );

    /// Queues [failed] and after it [running], which is being sent.
    Future<({int failed, int running})> failedBeforeRunning(
      Map<String, dynamic> failed,
      Map<String, dynamic> running,
    ) async {
      final failedId = await queue(failed);
      final runningId = await queue(running);
      await claim(runningId);
      return (failed: failedId, running: runningId);
    }

    test('a running task is left as the sync worker read it; the next '
        'carrier takes the field', () async {
      final t = await failedBeforeRunning(body, audience);
      final next = await queue(audience);

      await delete([t.failed]);

      expect(await payloadOf(t.running), audience);
      expect(await payloadOf(next), {...audience, 'content_changed': true});
      expect(await db.listOutboxByMemoUid('note'), hasLength(2));
    });

    test('the only carrier is running: a task queued behind it sends the '
        'field with the value the running task carries', () async {
      final t = await failedBeforeRunning(body, {
        ...audience,
        'update_time': 9,
      });

      await delete([t.failed]);

      expect(await payloadOf(t.running), {...audience, 'update_time': 9});
      final rows = await db.listOutboxByMemoUid('note');
      expect(rows.map((r) => r['id']), [t.running, greaterThan(t.running)]);
      expect(rows.last['type'], 'update_memo');
      expect(rows.last['state'], AppDatabase.outboxStatePending);
      // Without the edit time of the running task: tasks queued in between
      // may have set a later one.
      expect(_payloadOf(rows.last), {
        ...audience,
        'content_changed': true,
        'visibility_changed': false,
      });
    });

    test('a task that delivered the field itself is no carrier of it, '
        'running or not', () async {
      // The body was acknowledged; the relation step is still to be done.
      final delivered = <String, dynamic>{
        ...body,
        'content': 'second body',
        'content_changed': false,
        'acknowledged_fields': ['content'],
        'relations': <Object?>[
          {'relatedMemoUid': 'x'},
        ],
      };
      final t = await failedBeforeRunning(body, delivered);
      final waiting = await queue(delivered);

      await delete([t.failed]);

      expect(await payloadOf(t.running), delivered);
      expect(await payloadOf(waiting), delivered);
      expect(await db.listOutboxByMemoUid('note'), hasLength(2));
    });

    test('fields owed to the same running task share one task', () async {
      final t = await failedBeforeRunning(
        {...body, 'pinned': true, 'pinned_changed': true},
        {...audience, 'pinned': true},
      );

      await delete([t.failed]);

      final rows = await db.listOutboxByMemoUid('note');
      expect(rows, hasLength(2));
      expect(_payloadOf(rows.last), {
        ...audience,
        'content_changed': true,
        'visibility_changed': false,
        'pinned': true,
        'pinned_changed': true,
      });
    });

    test('a later delete hands its field to the task already queued behind '
        'the running one', () async {
      final first = await queue(body);
      final second = await queue({'uid': 'note', 'pinned': true});
      final running = await queue({...audience, 'pinned': true});
      await claim(running);

      await delete([first]);
      await delete([second]);

      final rows = await db.listOutboxByMemoUid('note');
      expect(rows.map((r) => r['id']), [running, greaterThan(running)]);
      expect(_payloadOf(rows.last), {
        ...audience,
        'content_changed': true,
        'visibility_changed': false,
        'pinned': true,
        'pinned_changed': true,
      });
    });

    test('nothing is queued behind a running task that carries no snapshot '
        'of the field, or that sends the field itself', () async {
      final pin = await failedBeforeRunning(body, {
        'uid': 'note',
        'pinned': true,
      });
      await delete([pin.failed]);
      expect(await db.listOutboxByMemoUid('note'), hasLength(1));
      await db.deleteOutbox(pin.running);

      final newer = {...body, 'content': 'newer body'};
      final resend = await failedBeforeRunning(body, newer);
      await delete([resend.failed]);
      expect(await db.listOutboxByMemoUid('note'), hasLength(1));
      expect(await payloadOf(resend.running), newer);
    });

    test('a task of the previous build is left as it is: it sends every '
        'value it carries', () async {
      const previousBuild = <String, dynamic>{
        'uid': 'note',
        'content': 'edited body',
        'content_changed': false,
        'visibility': 'PUBLIC',
        'visibility_changed': true,
      };
      final failed = await queue(body);
      final legacy = await queue(previousBuild);
      final after = await queue(audience);

      await delete([failed]);

      expect(await payloadOf(legacy), previousBuild);
      expect(await payloadOf(after), audience);
    });

    test('a deleted task of the previous build hands over every value it '
        'carried', () async {
      final legacy = await queue({
        'uid': 'note',
        'content': 'edited body',
        'content_changed': false,
        'visibility': 'PUBLIC',
        'visibility_changed': false,
        'pinned': false,
        'pinned_changed': false,
      });
      final later = await queue({...body, 'content_changed': false});

      await delete([legacy]);

      expect(await payloadOf(later), {
        ...body,
        'visibility_changed': true,
        'pinned_changed': true,
      });
    });

    test('a review record hands nothing over', () async {
      final review = await queue(body);
      await fail(review, code: AppDatabase.outboxFailureSupersededMemoBody);
      final later = await queue(audience);

      await delete([review]);

      expect(await payloadOf(later), audience);
    });

    test('the memo row is not touched, also when nothing remains', () async {
      final failed = await queue(body);
      await fail(failed);

      await delete([failed]);

      expect(await db.listOutboxByMemoUid('note'), isEmpty);
      expect(await syncState(), 2);
      expect((await db.getMemoByUid('note'))!['last_error'], 'boom');
    });

    test('the desktop write envelope runs the same delete', () async {
      final failed = await queue(body);
      final later = await queue(audience);

      await db.executeWriteEnvelopeLocally(
        _envelope('deleteOutboxItemsKeepingLaterSnapshots', <String, dynamic>{
          'memoUid': 'note',
          'ids': <Object?>[failed],
        }),
      );
      expect((await payloadOf(later))['content_changed'], true);

      final gateway = _ForwardingGateway(db);
      final window = AppDatabase(
        dbName: dbName,
        workspaceKey: 'workspace-app',
        writeGateway: gateway,
      );
      await window.deleteOutboxItemsKeepingLaterSnapshots(
        memoUid: 'note',
        ids: [later],
      );
      expect(gateway.operations, ['deleteOutboxItemsKeepingLaterSnapshots']);
      expect(await db.listOutboxByMemoUid('note'), isEmpty);
    });
  });

  group('an unsynced memo without a queued task', () {
    test('is recognised, and a metadata write still queues only its own '
        'field', () async {
      expect(await db.memoHasUnsentChangesWithoutTask('note'), isTrue);

      await db.updateMemoMetadata(uid: 'note', updateTimeSec: 7, pinned: false);

      expect(_payloadOf((await db.listOutboxByMemoUid('note')).single), {
        'uid': 'note',
        'pinned': false,
        'update_time': 7,
      });
      expect(await db.memoHasUnsentChangesWithoutTask('note'), isFalse);
    });

    test('a synced memo is not one', () async {
      await db.updateMemoSyncState('note', syncState: 0);
      expect(await db.memoHasUnsentChangesWithoutTask('note'), isFalse);
    });
  });

  group('marking a memo synced when an update completes', () {
    test(
      'waits for the other queued updates of the memo when asked to',
      () async {
        final first = await queue({'uid': 'note', 'state': 'ARCHIVED'});
        final second = await queue({'uid': 'note', 'pinned': true});

        await db.completeOutboxTask(
          first,
          memoUpdateUid: 'note',
          keepUnsyncedWhileUpdatesQueued: true,
        );
        expect(await syncState(), 2);

        await db.completeOutboxTask(
          second,
          memoUpdateUid: 'note',
          keepUnsyncedWhileUpdatesQueued: true,
        );
        expect(await syncState(), 0);
      },
    );

    test('the request survives the desktop write envelope', () async {
      final first = await queue({'uid': 'note', 'state': 'ARCHIVED'});
      await queue({'uid': 'note', 'pinned': true});
      final window = AppDatabase(
        dbName: dbName,
        workspaceKey: 'workspace-app',
        writeGateway: _ForwardingGateway(db),
      );

      await window.completeOutboxTask(
        first,
        memoUpdateUid: 'note',
        keepUnsyncedWhileUpdatesQueued: true,
      );
      expect(await syncState(), 2);
    });

    test('otherwise a queued metadata write does not hold back a pull, as '
        'on the guarded families', () async {
      final first = await queue({'uid': 'note', 'state': 'ARCHIVED'});
      final second = await queue({'uid': 'note', 'state': 'NORMAL'});
      await queue({'uid': 'note', 'pinned': true});

      await db.completeOutboxTask(
        first,
        memoUpdateUid: 'note',
        protectPendingLocations: true,
      );
      expect(await syncState(), 0);

      await db.updateMemoSyncState('note', syncState: 1);
      await db.completeOutboxTask(second, memoUpdateUid: 'note');
      expect(await syncState(), 0);
    });
  });

  group('a newer task was acknowledged', () {
    const reviewOnly = 'superseded_memo_body';
    // An editor save that changed body and audience.
    const edit = <String, dynamic>{
      'uid': 'note',
      'intent_format': 1,
      'content': 'older body',
      'content_changed': true,
      'visibility': 'PUBLIC',
      'visibility_changed': true,
      'pinned': false,
      'pinned_changed': false,
      'update_time': 5,
    };
    const newerBody = <String, dynamic>{'content': 'newer body'};

    Future<Map<String, dynamic>> rowOf(int id) async =>
        (await db.listOutboxByMemoUid(
          'note',
        )).singleWhere((r) => r['id'] == id);

    /// The task queued last was acknowledged for [delivered].
    Future<int> acknowledge(Map<String, dynamic> delivered) async {
      final id = await queue({'uid': 'note', ...delivered});
      await db.supersedeOlderOutboxFieldIntents(
        id,
        'note',
        delivered: delivered,
      );
      return id;
    }

    test('an older task with nothing else to send becomes a review-only '
        'record with its payload', () async {
      const body = {'uid': 'note', 'content': 'older body', 'update_time': 5};
      final failed = await queue(body);
      await fail(failed);
      final pending = await queue(body);

      await acknowledge({...newerBody, 'update_time': 9});

      for (final id in [failed, pending]) {
        final row = await rowOf(id);
        expect(_payloadOf(row), body);
        expect(row['state'], AppDatabase.outboxStateQuarantined);
        expect(row['failure_code'], reviewOnly);
        expect(row['failure_kind'], 'superseded_review_only');
      }
      expect((await rowOf(failed))['attempts'], 1);
      expect((await rowOf(pending))['attempts'], 0);
      // It does not count as work waiting for the memo.
      expect(
        await db.hasPendingOutboxTaskForMemo(
          'note',
          types: const {'update_memo'},
          includeReviewOnly: false,
        ),
        isTrue, // the acknowledged task itself, until it completes
      );
      expect(await db.listPendingMemoContentSyncStates(), {'note': 1});
    });

    test('an older task keeps the fields the newer one did not deliver; '
        'what it gave up is kept in a record of its own', () async {
      final failed = await queue(edit);
      await fail(failed);
      final before = await rowOf(failed);

      final acknowledged = await acknowledge({...newerBody, 'update_time': 9});

      final rows = await db.listOutboxByMemoUid('note');
      expect(rows.map((r) => r['id']), [
        failed,
        acknowledged,
        greaterThan(acknowledged),
      ]);
      // The body stays as a snapshot that is not sent, as after the task's
      // own acknowledgement: it keeps guarding the local draft.
      expect(_payloadOf(rows.first), {
        'uid': 'note',
        'intent_format': 1,
        'content': 'older body',
        'content_changed': false,
        'visibility': 'PUBLIC',
        'visibility_changed': true,
        'pinned': false,
        'pinned_changed': false,
        'acknowledged_fields': ['content'],
      });
      expect(await db.listPendingMemoContentSyncStates(), {'note': 2});
      for (final column in [
        'state',
        'attempts',
        'failure_code',
        'last_error',
      ]) {
        expect(rows.first[column], before[column], reason: column);
      }
      expect(_payloadOf(rows.last), {
        'uid': 'note',
        'content': 'older body',
        'content_changed': true,
        'update_time': 5,
      });
      expect(rows.last['state'], AppDatabase.outboxStateQuarantined);
      expect(rows.last['failure_code'], reviewOnly);
      expect(rows.last['failure_kind'], 'superseded_review_only');
      expect(rows.last['created_time'], before['created_time']);
    });

    test('no record is added for a value the server holds anyway, nor for '
        'an older edit time', () async {
      final sameBody = await queue({...edit, 'content': 'newer body'});
      final pin = await queue({
        'uid': 'note',
        'pinned': true,
        'update_time': 6,
      });

      final acknowledged = await acknowledge({...newerBody, 'update_time': 9});

      expect((await db.listOutboxByMemoUid('note')).map((r) => r['id']), [
        sameBody,
        pin,
        acknowledged,
      ]);
      expect(await payloadOf(sameBody), containsPair('content_changed', false));
      expect(await payloadOf(pin), {'uid': 'note', 'pinned': true});
      expect((await rowOf(pin))['state'], AppDatabase.outboxStatePending);
    });

    test('only what the older task was to send is given up', () async {
      // Body and pin are snapshots here; only the audience is to be sent.
      final audience = <String, dynamic>{
        ...edit,
        'content_changed': false,
        'acknowledged_fields': ['content'],
      };
      final older = await queue(audience);

      await acknowledge({...newerBody, 'pinned': true});

      expect(await payloadOf(older), audience);
    });

    test('every field is compared on its own', () async {
      final older = await queue({
        'uid': 'note',
        'state': 'ARCHIVED',
        'create_time': 5,
        'display_time': 5,
        'location': {'placeholder': 'here', 'latitude': 1, 'longitude': 2},
        'location_before_edit': null,
        'relations': <Object?>[
          {'relatedMemoUid': 'x'},
        ],
        'sync_attachments': true,
        'has_pending_attachments': true,
      });

      await acknowledge({'state': 'NORMAL', 'location': null});
      expect(await payloadOf(older), {
        'uid': 'note',
        'create_time': 5,
        'display_time': 5,
        'relations': <Object?>[
          {'relatedMemoUid': 'x'},
        ],
        'sync_attachments': true,
        'has_pending_attachments': true,
      });

      await acknowledge({'createTime': 7, 'relations': <Object?>[]});
      expect(await payloadOf(older), {
        'uid': 'note',
        'sync_attachments': true,
        'has_pending_attachments': true,
      });
      expect((await rowOf(older))['state'], AppDatabase.outboxStatePending);

      await acknowledge({'sync_attachments': true});
      final row = await rowOf(older);
      expect(row['failure_code'], reviewOnly);
      expect(_payloadOf(row), {
        'uid': 'note',
        'sync_attachments': true,
        'has_pending_attachments': true,
      });
      final records = (await db.listOutboxByMemoUid('note'))
          .where((r) => r['failure_code'] == reviewOnly && r['id'] != older)
          .map(_payloadOf);
      expect(records, [
        {
          'uid': 'note',
          'state': 'ARCHIVED',
          'location': {'placeholder': 'here', 'latitude': 1, 'longitude': 2},
          'location_before_edit': null,
        },
        {
          'uid': 'note',
          'create_time': 5,
          'display_time': 5,
          'relations': <Object?>[
            {'relatedMemoUid': 'x'},
          ],
        },
      ]);
    });

    test('a task of an earlier build keeps sending every other value it '
        'carries', () async {
      final whole = await queue({
        'uid': 'note',
        'content': 'older body',
        'visibility': 'PUBLIC',
        'pinned': true,
      });
      final flagged = await queue({
        'uid': 'note',
        'content': 'older body',
        'content_changed': false,
        'visibility': 'PUBLIC',
        'visibility_changed': false,
      });

      await acknowledge(newerBody);

      // Such a task sent every value it carried whatever its flags said.
      // The flags it gets say the same of the values it still sends.
      expect(await payloadOf(whole), {
        'uid': 'note',
        'intent_format': 1,
        'content': 'older body',
        'content_changed': false,
        'visibility': 'PUBLIC',
        'visibility_changed': true,
        'pinned': true,
        'pinned_changed': true,
        'acknowledged_fields': ['content'],
      });
      expect(await payloadOf(flagged), {
        'uid': 'note',
        'intent_format': 1,
        'content': 'older body',
        'content_changed': false,
        'visibility': 'PUBLIC',
        'visibility_changed': true,
        'acknowledged_fields': ['content'],
      });
    });

    test('a task in a format this build does not know is held whole', () async {
      const unknown = {
        'uid': 'note',
        'intent_format': 2,
        'content': 'older body',
        'content_changed': false,
      };
      final older = await queue(unknown);
      final unrelated = await queue({'uid': 'note', 'intent_format': 2});

      await acknowledge(newerBody);

      final row = await rowOf(older);
      expect(_payloadOf(row), unknown);
      expect(row['state'], AppDatabase.outboxStateQuarantined);
      expect(row['failure_code'], 'superseded_memo_metadata_review');
      expect((await rowOf(unrelated))['state'], AppDatabase.outboxStatePending);
      // Held work keeps the memo from reading as synced.
      expect(
        await db.hasPendingOutboxTaskForMemo('note', includeReviewOnly: false),
        isTrue,
      );
    });

    test('later tasks, other memos, records and other kinds of task are '
        'left alone', () async {
      final record = await queue(edit);
      await fail(record, code: reviewOnly);
      final recovered = await queue({
        'uid': 'note',
        'superseded_location_source': 1,
        'visibility': 'PRIVATE',
        'location': null,
      });
      final otherMemo = await queue({...edit, 'uid': 'other'});
      await db.enqueueOutbox(
        type: 'create_memo',
        payload: {'uid': 'note', 'content': 'older body'},
      );
      final acknowledged = await queue({'uid': 'note', ...newerBody});
      final later = await queue(edit);
      final before = await db.listOutboxByMemoUid('note');

      await db.supersedeOlderOutboxFieldIntents(
        acknowledged,
        'note',
        delivered: {...newerBody, 'location': null, 'visibility': 'PRIVATE'},
      );

      expect(await db.listOutboxByMemoUid('note'), before);
      expect(await payloadOf(later), edit);
      expect(await payloadOf(recovered), {
        'uid': 'note',
        'superseded_location_source': 1,
        'visibility': 'PRIVATE',
        'location': null,
      });
      expect(
        _payloadOf(
          (await db.listOutboxByMemoUid(
            'other',
          )).singleWhere((r) => r['id'] == otherMemo),
        ),
        {...edit, 'uid': 'other'},
      );
    });

    test('acknowledging again changes nothing more, and the acknowledged '
        'task need not exist any longer', () async {
      final failed = await queue(edit);
      await fail(failed);
      final acknowledged = await acknowledge(newerBody);
      final once = await db.listOutboxByMemoUid('note');
      await db.deleteOutbox(acknowledged);

      await db.supersedeOlderOutboxFieldIntents(
        acknowledged,
        'note',
        delivered: newerBody,
      );

      expect(
        await db.listOutboxByMemoUid('note'),
        once.where((r) => r['id'] != acknowledged),
      );
    });

    test('a window database has the owner do it', () async {
      final gateway = _ForwardingGateway(db);
      final window = AppDatabase(
        dbName: dbName,
        workspaceKey: 'workspace-app',
        writeGateway: gateway,
      );
      final failed = await queue({
        ...edit,
        'location': {'placeholder': 'here', 'latitude': 1, 'longitude': 2},
        'relations': <Object?>[
          {'relatedMemoUid': 'x'},
        ],
      });
      await fail(failed);
      final acknowledged = await queue({'uid': 'note', ...newerBody});

      await window.supersedeOlderOutboxFieldIntents(
        acknowledged,
        'note',
        delivered: {
          ...newerBody,
          'location': null,
          'relations': <Object?>[
            {'relatedMemoUid': 'y'},
          ],
        },
      );

      expect(gateway.operations, ['supersedeOlderOutboxFieldIntents']);
      expect(await payloadOf(failed), {
        'uid': 'note',
        'intent_format': 1,
        'content': 'older body',
        'content_changed': false,
        'visibility': 'PUBLIC',
        'visibility_changed': true,
        'pinned': false,
        'pinned_changed': false,
        'update_time': 5,
        'acknowledged_fields': ['content'],
      });
      expect(await db.listOutboxByMemoUid('note'), hasLength(3));
    });
  });

  group('an upload left the queue', () {
    // A save that changed the body and added a file.
    const waiting = <String, dynamic>{
      'uid': 'note',
      'intent_format': 1,
      'content': 'new body',
      'content_changed': true,
      'sync_attachments': true,
      'has_pending_attachments': true,
    };
    final released = Map<String, dynamic>.of(waiting)
      ..remove('sync_attachments')
      ..remove('has_pending_attachments');

    Future<int> queueUpload([String memoUid = 'note']) => db.enqueueOutbox(
      type: 'upload_attachment',
      payload: {'uid': 'file', 'memo_uid': memoUid, 'file_path': 'a.bin'},
    );

    test('the last one went through: edits queued before it stop waiting '
        'for uploads, edits queued after it do not', () async {
      final older = await queue(waiting);
      final failed = await queue({...waiting, 'content': 'failed body'});
      await fail(failed);
      // The whole memo, as a retry queues it where no task says what is owed.
      final wholeMemo = await queue({
        'uid': 'note',
        'content': 'x',
        'sync_attachments': true,
        'has_pending_attachments': true,
      });
      await queue({...waiting, 'uid': 'other'});
      final first = await queueUpload();
      final last = await queueUpload();
      // A save whose uploads are yet to be queued.
      final newer = await queue(waiting);

      await db.completeOutboxTask(first, uploadOfMemo: 'note');
      expect(await payloadOf(older), waiting, reason: 'one is still queued');

      await db.completeOutboxTask(last, uploadOfMemo: 'note');

      expect(await payloadOf(older), released);
      expect(await payloadOf(failed), {...released, 'content': 'failed body'});
      expect(await payloadOf(wholeMemo), {'uid': 'note', 'content': 'x'});
      expect(await payloadOf(newer), waiting);
      expect(_payloadOf((await db.listOutboxByMemoUid('other')).single), {
        ...waiting,
        'uid': 'other',
      });
      expect((await db.listOutboxByMemoUid('note')).map((r) => r['id']), [
        older,
        failed,
        wholeMemo,
        newer,
      ]);
      // The edits are still owed: the memo is not synced by the upload.
      expect(await syncState(), 2);
    });

    test('an edit that has nothing left to send then is removed, unless it '
        'is being sent or is a record kept for review', () async {
      // The body was delivered; the file was all that was left.
      const done = <String, dynamic>{
        'uid': 'note',
        'intent_format': 1,
        'content': 'new body',
        'content_changed': false,
        'sync_attachments': true,
        'has_pending_attachments': true,
        'acknowledged_fields': ['content'],
      };
      final rest = Map<String, dynamic>.of(done)
        ..remove('sync_attachments')
        ..remove('has_pending_attachments');
      final running = await queue(done);
      expect((await db.claimNextOutboxRunnable())!['id'], running);
      final failed = await queue(done);
      await fail(failed);
      final pending = await queue(done);
      final record = await queue(done);
      await fail(record, code: 'superseded_memo_body');
      final owesThePin = await queue({...done, 'pinned': true});
      final upload = await queueUpload();

      await db.completeOutboxTask(
        upload,
        uploadOfMemo: 'note',
        uploadMarksMemoSynced: true,
      );

      expect((await db.listOutboxByMemoUid('note')).map((r) => r['id']), [
        running,
        record,
        owesThePin,
      ]);
      expect(await payloadOf(running), rest);
      expect(await payloadOf(record), rest);
      expect(await payloadOf(owesThePin), {...rest, 'pinned': true});
      expect(failed, isNot(pending));
      expect(await syncState(), 2, reason: 'edits of the memo are queued');
    });

    test('an upload that was to mark the memo synced does so when the edits '
        'it released had nothing left to send', () async {
      final failed = await queue({
        'uid': 'note',
        'intent_format': 1,
        'pinned': true,
        'pinned_changed': false,
        'sync_attachments': true,
        'has_pending_attachments': true,
        'acknowledged_fields': ['pinned'],
      });
      await fail(failed);
      final record = await queue({'uid': 'note', 'pinned': true});
      await db.markOutboxQuarantined(
        record,
        error: 'given up',
        failureCode: 'superseded_memo_body',
        failureKind: 'superseded_review_only',
      );
      final first = await queueUpload();
      final last = await queueUpload();

      // Not the last upload of the memo: it has no say.
      await db.completeOutboxTask(first, uploadOfMemo: 'note');
      expect(await syncState(), 2);

      await db.completeOutboxTask(
        last,
        uploadOfMemo: 'note',
        uploadMarksMemoSynced: true,
      );

      expect((await db.listOutboxByMemoUid('note')).map((r) => r['id']), [
        record,
      ]);
      expect(await syncState(), 0);
      expect((await db.getMemoByUid('note'))!['last_error'], isNull);
    });

    test('an edit of a build this one cannot read is left as it is', () async {
      const unreadable = <String, dynamic>{
        'uid': 'note',
        'intent_format': 2,
        'has_pending_attachments': true,
        'sync_attachments': true,
      };
      final id = await queue(unreadable);
      final upload = await queueUpload();

      await db.completeOutboxTask(upload, uploadOfMemo: 'note');

      expect(await payloadOf(id), unreadable);
    });

    test('an upload of another memo is not one of this memo', () async {
      final id = await queue(waiting);
      await queueUpload();
      final other = await queueUpload('other');

      await db.completeOutboxTask(other, uploadOfMemo: 'other');

      expect(await payloadOf(id), waiting);
    });

    test('the user removed it: the edit queued before it stops waiting, and '
        'only once no other upload is queued', () async {
      final id = await queue(waiting);
      final first = await queueUpload();
      final last = await queueUpload();

      await db.deleteOutboxItemsKeepingLaterSnapshots(
        memoUid: 'note',
        ids: [first],
      );
      expect(await payloadOf(id), waiting);

      await db.deleteOutboxItemsKeepingLaterSnapshots(
        memoUid: 'note',
        ids: [last],
      );
      expect(await payloadOf(id), released);
    });

    test('while the edit was being sent: what the sync worker records of it '
        'afterwards does not wait for uploads again', () async {
      final id = await queue(waiting);
      final upload = await queueUpload();
      expect((await db.claimNextOutboxRunnable())!['id'], id);
      await db.deleteOutboxItemsKeepingLaterSnapshots(
        memoUid: 'note',
        ids: [upload],
      );
      expect(await payloadOf(id), released);

      // The worker read the task before the upload was removed.
      final rest = {...waiting, 'content_changed': false, 'pinned': true};
      expect(await db.rewriteRunningOutboxPayload(id, rest), 1);

      expect(await payloadOf(id), {
        ...released,
        'content_changed': false,
        'pinned': true,
      });
    });

    test('a running edit that still waits for an upload keeps waiting when '
        'the sync worker records what is left of it', () async {
      final id = await queue(waiting);
      await queueUpload();
      expect((await db.claimNextOutboxRunnable())!['id'], id);
      final rest = {...waiting, 'content_changed': false};

      expect(await db.rewriteRunningOutboxPayload(id, rest), 1);

      expect(await payloadOf(id), rest);
    });

    test('a completed edit that left the memo to its uploads marks it '
        'synced when they were removed while it was sent', () async {
      final id = await queue(waiting);
      final upload = await queueUpload();
      expect((await db.claimNextOutboxRunnable())!['id'], id);
      await db.deleteOutboxItemsKeepingLaterSnapshots(
        memoUid: 'note',
        ids: [upload],
      );

      await db.completeOutboxTask(
        id,
        memoUpdateUidUnlessWaitingForUploads: 'note',
        keepUnsyncedWhileUpdatesQueued: true,
      );

      expect(await db.listOutboxByMemoUid('note'), isEmpty);
      expect(await syncState(), 0);
    });

    test('a completed edit whose upload is queued, or yet to be queued, '
        'leaves the memo to it', () async {
      final withUpload = await queue(waiting);
      final upload = await queueUpload();
      await db.completeOutboxTask(
        withUpload,
        memoUpdateUidUnlessWaitingForUploads: 'note',
      );
      expect(await syncState(), 2);
      await db.deleteOutbox(upload);

      // The save has queued the edit and not its uploads yet.
      final uploadsToCome = await queue(waiting);
      await db.completeOutboxTask(
        uploadsToCome,
        memoUpdateUidUnlessWaitingForUploads: 'note',
      );

      expect(await db.listOutboxByMemoUid('note'), isEmpty);
      expect(await syncState(), 2);
    });

    test('a window database has the owner do it', () async {
      final gateway = _ForwardingGateway(db);
      final window = AppDatabase(
        dbName: dbName,
        workspaceKey: 'workspace-app',
        writeGateway: gateway,
      );
      final failed = await queue(waiting);
      await fail(failed);
      final upload = await queueUpload();

      await window.completeOutboxTask(upload, uploadOfMemo: 'note');
      expect(await payloadOf(failed), released);

      await window.completeOutboxTask(
        failed,
        memoUpdateUidUnlessWaitingForUploads: 'note',
      );

      expect(gateway.operations, ['completeOutboxTask', 'completeOutboxTask']);
      expect(await db.listOutboxByMemoUid('note'), isEmpty);
      expect(await syncState(), 0);

      await db.updateMemoSyncState('note', syncState: 2, lastError: 'boom');
      await window.completeOutboxTask(
        await queueUpload(),
        uploadOfMemo: 'note',
        uploadMarksMemoSynced: true,
      );
      expect(await syncState(), 0);
    });
  });
}
