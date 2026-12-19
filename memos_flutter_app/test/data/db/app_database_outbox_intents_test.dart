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
}
