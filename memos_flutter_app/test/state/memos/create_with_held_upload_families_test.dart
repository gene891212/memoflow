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

/// A new memo with a file, on a server the app does not send attachment
/// writes to yet (the calendar releases): the memo's text is created there,
/// and the upload stays in the queue, held as "not sent to this server
/// yet". The held upload does not hold the memo back with it.
///
/// The editor refuses such a memo before it is stored; an import does not,
/// and neither does a memo queued before the server was upgraded.

const _withoutAttachmentWrites = <MemosFamily>[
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

  /// The text is on the server, created once and without a file list; the
  /// upload was not sent and is the one task left, held; the device still
  /// has the memo with its file.
  Future<void> expectTextSentAndUploadHeld(
    FamilySyncFixture f,
    String uid,
    String text,
  ) async {
    expect(f.server.memos[uid]?['content'], text);
    expect(f.server.attachments, isEmpty);
    final tasks = await f.db.listOutboxByMemoUid(uid);
    expect([for (final task in tasks) task['type']], ['upload_attachment']);
    expect(tasks.single['state'], AppDatabase.outboxStateQuarantined);
    expect(
      tasks.single['failure_code'],
      AppDatabase.outboxFailureWriteNotEnabled,
    );
    final local = (await f.local(uid))!;
    expect(local.content, text);
    expect([for (final a in local.attachments) a.filename], ['a.txt']);
    // The memo is not shown as synced while its file is owed.
    expect(local.syncState, isNot(SyncState.synced));
  }

  List<String> sent(FamilySyncFixture f) => [
    for (final write in f.server.writes)
      '${write.method} ${write.path.substring(f.family.prefix.length)}',
  ];

  for (final family in _withoutAttachmentWrites) {
    for (final platform in _platforms) {
      final where = '[$family, ${platform.name}]';

      test('an imported memo with a file: the text is created and the upload '
          'is held $where', () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await FamilySyncFixture.start(family, attachmentWork: true);
        final file = await aFile('held_upload');
        await f.sync();
        await importWithFile(f, 'memo701', 'imported with a file', file);
        f.server.requests.clear();

        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        expect(sent(f), ['POST /memos']);
        final body = (f.server.writes.single.body as Map)
            .cast<String, Object?>();
        expect(body['content'], 'imported with a file');
        expect(body.keys, isNot(contains('attachments')));
        await expectTextSentAndUploadHeld(f, 'memo701', 'imported with a file');

        // Nothing more is sent, by a later sync or after a restart, and a
        // pull of the memo does not take the file off the device's copy.
        for (var i = 0; i < 2; i++) {
          if (i == 1) await f.restart();
          f.server.requests.clear();
          expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
          expect(sent(f), isEmpty);
          await expectTextSentAndUploadHeld(
            f,
            'memo701',
            'imported with a file',
          );
        }
        expect(file.existsSync(), isTrue);
      });

      test('a memo with a file and one without, imported together: both '
          'texts are created $where', () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await FamilySyncFixture.start(family, attachmentWork: true);
        final file = await aFile('held_upload_pair');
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

        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        expect(sent(f), ['POST /memos', 'POST /memos']);
        await expectTextSentAndUploadHeld(f, 'memo702', 'first, with a file');
        expect(f.server.memos['memo703']?['content'], 'second, text only');
        expect(await f.db.listOutboxByMemoUid('memo703'), isEmpty);
        expect((await f.local('memo703'))!.syncState, SyncState.synced);
      });

      for (final createFirst in [true, false]) {
        test('a memo with a file queued before the server was upgraded '
            '(${createFirst ? 'create, then upload' : 'upload, then create'}): '
            'the text is created and the upload is held $where', () async {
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

          expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
          expect(sent(f), ['POST /memos']);
          await expectTextSentAndUploadHeld(f, 'memo704', 'queued with a file');
        });
      }

      test('the held upload, retried from the queue: nothing is sent twice '
          'and nothing is lost $where', () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await FamilySyncFixture.start(family, attachmentWork: true);
        final file = await aFile('held_upload_retry');
        await f.sync();
        await importWithFile(f, 'memo705', 'retry me', file);
        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        await expectTextSentAndUploadHeld(f, 'memo705', 'retry me');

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
        f.server.requests.clear();
        await f.container.read(syncQueueControllerProvider).retryItem(item);
        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());

        // The queue is rebuilt from the memo as the device has it: its
        // text is sent again as an edit, the same text. No file is sent
        // and no second memo is made.
        expect(sent(f), ['PATCH /memos/memo705']);
        final write = f.server.writes.single;
        expect(write.query['updateMask'], 'content');
        expect((write.body as Map)['content'], 'retry me');
        expect(f.server.memos.keys.where((uid) => uid != 'memo705'), isEmpty);
        await expectTextSentAndUploadHeld(f, 'memo705', 'retry me');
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
