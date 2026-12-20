import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/models/attachment.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/state/memos/create_memo_outbox_enqueue.dart';
import 'package:memos_flutter_app/state/memos/create_memo_outbox_payload.dart';
import 'package:memos_flutter_app/state/memos/flomo_import_mutation_service.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_controller.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_models.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// A new memo with a file on the calendar releases: imported, or queued
/// before the server was upgraded. The file is uploaded and the memo is
/// created with it, through the queue, as on 0.30. An upload an earlier
/// build held as "not sent to this server yet" waits for the user, and is
/// sent when they retry it.

const _calendarFamilies = <MemosFamily>[
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  kMemosFamily26111,
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];
const _platforms = [TargetPlatform.android, TargetPlatform.windows];

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  Future<File> aFile(String name) async {
    final dir = await support.createTempDir(name);
    return File('${dir.path}/a.txt')..writeAsStringSync('hello');
  }

  Map<String, dynamic> localAttachment(String uid, File file) => Attachment(
    name: 'attachments/att$uid',
    filename: 'a.txt',
    type: 'text/plain',
    size: 5,
    externalLink: Uri.file(file.path).toString(),
  ).toJson();

  Map<String, dynamic> upload(String uid, File file) => {
    'uid': 'att$uid',
    'memo_uid': uid,
    'file_path': file.path,
    'filename': 'a.txt',
    'mime_type': 'text/plain',
    'file_size': 5,
  };

  Future<void> importWithFile(
    FamilySyncFixture f,
    String uid,
    String text,
    File file,
  ) => FlomoImportMutationService(db: f.db).persistImportedMemo(
    memoUid: uid,
    content: text,
    visibility: 'PRIVATE',
    pinned: false,
    state: 'NORMAL',
    createTimeSec: 1700000000,
    displayTimeSec: 1700000000,
    updateTimeSec: 1700000100,
    tags: const [],
    attachments: [localAttachment(uid, file)],
    location: null,
    relationCount: 0,
    allowRemoteSync: true,
    uploadBeforeCreate: shouldEnqueueCreateMemoAfterAttachmentUploads(
      f.container.read,
    ),
    attachmentPayloads: [upload(uid, file)],
  );

  /// The memo is on the server once, with its one file bound to it; the
  /// queue has nothing left of it; the device shows it synced, with the
  /// file.
  Future<void> expectSentWithItsFile(
    FamilySyncFixture f,
    String uid,
    String text,
  ) async {
    expect(f.server.memos[uid]?['content'], text);
    expect(
      [
        for (final a in f.server.attachments.values)
          if (a['memo'] == uid) a['filename'],
      ],
      ['a.txt'],
    );
    expect(await f.db.listOutboxByMemoUid(uid), isEmpty);
    final local = (await f.local(uid))!;
    expect(local.content, text);
    expect([for (final a in local.attachments) a.filename], ['a.txt']);
    expect(local.syncState, SyncState.synced);
  }

  Iterable<String> memoCreates(FamilySyncFixture f) => [
    for (final write in f.server.writes)
      if (write.method == 'POST' && write.path == '${f.family.prefix}/memos')
        write.path,
  ];

  for (final family in _calendarFamilies) {
    for (final platform in _platforms) {
      final where = '[$family, ${platform.name}]';

      test('an imported memo with a file is created with it $where', () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await FamilySyncFixture.start(family, attachmentWork: true);
        final file = await aFile('import_upload');
        await f.sync();
        await importWithFile(f, 'memo701', 'imported with a file', file);
        f.server.requests.clear();

        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(memoCreates(f), hasLength(1));
        await expectSentWithItsFile(f, 'memo701', 'imported with a file');

        // A later sync and a restart send nothing more.
        await f.restart();
        f.server.requests.clear();
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.server.writes, isEmpty);
        await expectSentWithItsFile(f, 'memo701', 'imported with a file');
      });

      test('a memo with a file and one without, imported together: both '
          'are created $where', () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await FamilySyncFixture.start(family, attachmentWork: true);
        final file = await aFile('import_upload_pair');
        await f.sync();
        await importWithFile(f, 'memo702', 'first, with a file', file);
        await FlomoImportMutationService(db: f.db).persistImportedMemo(
          memoUid: 'memo703',
          content: 'second, text only',
          visibility: 'PRIVATE',
          pinned: false,
          state: 'NORMAL',
          createTimeSec: 1700000200,
          displayTimeSec: 1700000200,
          updateTimeSec: 1700000200,
          tags: const [],
          attachments: const [],
          location: null,
          relationCount: 0,
          allowRemoteSync: true,
          uploadBeforeCreate: true,
          attachmentPayloads: const [],
        );
        f.server.requests.clear();

        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(memoCreates(f), hasLength(2));
        await expectSentWithItsFile(f, 'memo702', 'first, with a file');
        expect(f.server.memos['memo703']?['content'], 'second, text only');
        expect(await f.db.listOutboxByMemoUid('memo703'), isEmpty);
        expect((await f.local('memo703'))!.syncState, SyncState.synced);
      });

      for (final createFirst in [true, false]) {
        test('a memo with a file queued before the server was upgraded '
            '(${createFirst ? 'create, then upload' : 'upload, then create'}) '
            'is created with it $where', () async {
          debugDefaultTargetPlatformOverride = platform;
          final f = await FamilySyncFixture.start(family, attachmentWork: true);
          final file = await aFile('queued_before_upgrade');
          await f.sync();
          final create = <String, Object?>{
            'type': 'create_memo',
            'payload': buildCreateMemoOutboxPayload(
              uid: 'memo704',
              content: 'queued with a file',
              visibility: 'PRIVATE',
              pinned: false,
              createTimeSec: 1700000000,
              hasAttachments: true,
            ),
          };
          final uploadTask = <String, Object?>{
            'type': 'upload_attachment',
            'payload': upload('memo704', file),
          };
          await f.db.upsertMemo(
            uid: 'memo704',
            content: 'queued with a file',
            visibility: 'PRIVATE',
            pinned: false,
            state: 'NORMAL',
            createTimeSec: 1700000000,
            updateTimeSec: 1700000000,
            tags: const [],
            attachments: [localAttachment('memo704', file)],
            location: null,
            syncState: 1,
            outboxItems: createFirst
                ? [create, uploadTask]
                : [uploadTask, create],
          );
          f.server.requests.clear();

          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(memoCreates(f), hasLength(1));
          await expectSentWithItsFile(f, 'memo704', 'queued with a file');
        });
      }

      test('an upload an earlier build held waits for the user; retried, it '
          'is sent once and nothing is lost $where', () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await FamilySyncFixture.start(family, attachmentWork: true);
        final file = await aFile('held_upload_retry');
        await f.sync();
        // What an earlier build left: the text created on the server, the
        // upload held as not sent to this server yet.
        f.server.addMemo('memo705', content: 'retry me');
        await f.db.upsertMemo(
          uid: 'memo705',
          content: 'retry me',
          visibility: 'PRIVATE',
          pinned: false,
          state: 'NORMAL',
          createTimeSec: 1700000000,
          updateTimeSec: 1700000000,
          tags: const [],
          attachments: [localAttachment('memo705', file)],
          location: null,
          syncState: 1,
          outboxItems: [
            {'type': 'upload_attachment', 'payload': upload('memo705', file)},
          ],
        );
        final heldId =
            (await f.db.listOutboxByMemoUid('memo705')).single['id'] as int;
        await f.db.markOutboxQuarantined(
          heldId,
          error: 'not sent to this server yet',
          failureCode: AppDatabase.outboxFailureWriteNotEnabled,
          failureKind: 'fatal_immediate',
        );

        // Held: a sync and a restart do not send it.
        for (var i = 0; i < 2; i++) {
          if (i == 1) await f.restart();
          f.server.requests.clear();
          expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
          expect(f.server.writes, isEmpty);
        }

        final held = (await f.db.listOutboxByMemoUid('memo705')).single;
        final item = SyncQueueItem(
          id: held['id'] as int,
          type: held['type'] as String,
          state: held['state'] as int,
          attempts: held['attempts'] as int? ?? 0,
          createdAt: DateTime.utc(2026, 12, 1),
          preview: null,
          filename: 'a.txt',
          lastError: held['last_error'] as String?,
          memoUid: 'memo705',
          attachmentUid: 'attmemo705',
          retryAt: null,
          failureCode: held['failure_code'] as String?,
        );
        expect(item.isHeldByEarlierVersion, isTrue);
        f.server.requests.clear();
        await f.container.read(syncQueueControllerProvider).retryItem(item);
        expect(await f.sync(), isA<MemoSyncSuccess>());

        expect(f.server.memos.keys.where((uid) => uid != 'memo705'), isEmpty);
        await expectSentWithItsFile(f, 'memo705', 'retry me');
      });
    }
  }

  // Another kind of failed upload holds the create as before: on a server
  // that takes the file with the create, the create waits for its upload.
  test(
    'an upload the server refuses still holds the create [0.31.0]',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final f = await FamilySyncFixture.start(
        const MemosFamily(MemoApiVersion.v031, '0.31.0'),
        attachmentWork: true,
      );
      final file = await aFile('refused_upload');
      await f.sync();
      await importWithFile(f, 'memo706', 'waits for its file', file);
      f.server.requests.clear();
      // The server refuses the file.
      f.server.intercept = (request) async {
        if (request.method != 'POST' ||
            !request.uri.path.endsWith('/attachments')) {
          return false;
        }
        request.response
          ..statusCode = 400
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'code': 3, 'message': 'invalid', 'details': []}));
        await request.response.close();
        return true;
      };

      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.server.memos, isNot(contains('memo706')));
      final tasks = await f.db.listOutboxByMemoUid('memo706');
      expect(
        [for (final task in tasks) '${task['type']} ${task['failure_code']}'],
        [
          'upload_attachment http_client_fatal',
          'create_memo blocked_by_quarantined_memo_root',
        ],
      );
      expect((await f.local('memo706'))!.content, 'waits for its file');
    },
  );
}
