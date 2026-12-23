import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/models/attachment.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/state/memos/memo_composer_state.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_controller.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_models.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// On 0.31 and the calendar (26.x) releases a memo's text and its file list
/// are written in one request, and the server refuses the whole write when
/// the list names a file it does not have (404 `attachment not found`). A
/// file whose upload is held for the user, or not sent yet, is not on the
/// server: an edit made meanwhile still sends its text and the files that
/// did upload, the held file waits for the user, and the memo is synced once
/// nothing is held.
///
/// 0.31 refuses a file over its upload size limit with a bare 429 that is
/// not a rate limit: the upload is held for the user and the queue goes on.

const _uid = 'memo101';
const _witness = 'memo900';
const _families = <MemosFamily>[
  MemosFamily(MemoApiVersion.v031, '0.31.0'),
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  kMemosFamily26111,
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];
const _platforms = [TargetPlatform.android, TargetPlatform.windows];

void _everywhere(
  String description,
  Future<void> Function(MemosFamily family) body, {
  bool Function(MemosFamily family)? where,
}) {
  for (final family in _families) {
    if (where != null && !where(family)) continue;
    for (final platform in _platforms) {
      test('$description [$family, ${platform.name}]', () async {
        debugDefaultTargetPlatformOverride = platform;
        await HttpOverrides.runWithHttpOverrides(
          () => body(family),
          RealHttp(),
        );
      });
    }
  }
}

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  // Images read the image host setting: none is set.
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  var files = 0;
  Future<MemoComposerPendingAttachment> aFile({
    String name = 'a.txt',
    int size = 5,
  }) async {
    final dir = await support.createTempDir('held_uploads_${files++}');
    final file = File('${dir.path}/$name')
      ..writeAsBytesSync(List<int>.generate(size, (i) => 97 + i % 26));
    return MemoComposerPendingAttachment(
      uid: 'held${files}x',
      filePath: file.path,
      filename: name,
      mimeType: 'text/plain',
      size: size,
    );
  }

  Future<FamilySyncFixture> synced(
    MemosFamily family, {
    List<String> bound = const [],
  }) async {
    final f = await FamilySyncFixture.start(family, attachmentWork: true);
    f.server.addMemo(_uid, content: 'first body');
    for (final name in bound) {
      f.server.addAttachment(name, memo: _uid);
    }
    f.server.addMemo(_witness, content: 'witness');
    expect(await f.sync(), isA<MemoSyncSuccess>());
    f.server.requests.clear();
    return f;
  }

  /// What an earlier build left: it sent the edit that added [file] and
  /// held the file's upload as a write it did not send to this server.
  Future<Map<String, dynamic>> heldByEarlierBuild(
    FamilySyncFixture f,
    MemoComposerPendingAttachment file,
  ) async {
    await f.saveEdit(_uid, content: 'first body', pending: [file]);
    final upload = (await f.uploadOf(file))!;
    for (final row in await f.db.listOutboxByMemoUid(_uid)) {
      if (row['id'] != upload['id']) await f.db.deleteOutbox(row['id'] as int);
    }
    await f.db.markOutboxQuarantined(
      upload['id'] as int,
      error: 'held by an earlier build',
      failureCode: AppDatabase.outboxFailureWriteNotEnabled,
      failureKind: 'remote_conflict',
    );
    return upload;
  }

  /// The upload of [file] is held with [failureCode], and nothing was sent
  /// for it since [f]'s requests were last cleared.
  Future<void> expectStillHeld(
    FamilySyncFixture f,
    MemoComposerPendingAttachment file,
    String failureCode,
  ) async {
    final upload = (await f.uploadOf(file))!;
    expect(upload['state'], AppDatabase.outboxStateQuarantined);
    expect(upload['failure_code'], failureCode);
    expect(f.server.attachments.containsKey(f.nameOf(file.uid)), isFalse);
    expect((await f.local(_uid))!.syncState, isNot(SyncState.synced));
  }

  _everywhere(
    'an edit made while an earlier build holds an upload sends its text '
    'and its own file; the held file waits for the user',
    (family) async {
      final f = await synced(family);
      final x = await aFile(name: 'x.txt');
      await heldByEarlierBuild(f, x);
      await f.sync();

      final y = await aFile(name: 'y.txt');
      await f.saveEdit(_uid, content: 'second body', pending: [y]);
      await f.sync();
      expect(f.server.memos[_uid]?['content'], 'second body');
      expect(f.server.boundTo(_uid), [f.nameOf(y.uid)]);
      expect(await f.db.listOutboxPendingByType('create_memo'), isEmpty);
      await expectStillHeld(f, x, AppDatabase.outboxFailureWriteNotEnabled);

      // Neither another sync nor a restart sends the held file.
      f.server.requests.clear();
      await f.sync();
      await f.restart();
      await f.sync();
      expect(f.server.writes, isEmpty);
      await expectStillHeld(f, x, AppDatabase.outboxFailureWriteNotEnabled);

      // The user retries it: both files end bound and the memo is synced.
      await f.retry((await f.uploadOf(x))!);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.expectSyncedWithFiles(_uid, [x.uid, y.uid]);
      expect(f.server.memos[_uid]?['content'], 'second body');
    },
  );

  _everywhere(
    'an edit removing a bound file while an earlier build holds an upload '
    'removes only that file',
    (family) async {
      final old1 = '${family.attachmentCollection}/old1';
      final old2 = '${family.attachmentCollection}/old2';
      final f = await synced(family, bound: [old1, old2]);
      final x = await aFile(name: 'x.txt');
      await heldByEarlierBuild(f, x);
      await f.sync();

      final draft = (await f.local(_uid))!;
      await f.saveEdit(
        _uid,
        content: 'second body',
        keep: [
          for (final a in draft.attachments)
            if (a.name != old1) a,
        ],
        remove: [
          for (final a in draft.attachments)
            if (a.name == old1) a,
        ],
      );
      await f.sync();
      expect(f.server.memos[_uid]?['content'], 'second body');
      expect(f.server.boundTo(_uid), [old2]);
      await expectStillHeld(f, x, AppDatabase.outboxFailureWriteNotEnabled);

      await f.retry((await f.uploadOf(x))!);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.expectSyncedWithFiles(_uid, ['old2', x.uid]);
    },
  );

  _everywhere(
    'an edit made while a file is held over the upload limit sends its '
    'text and its smaller file; the held file waits for the user',
    (family) async {
      final f = await synced(family);
      final heldCode = family.servesUsageLimits
          ? AppDatabase.outboxFailureQuotaExceeded
          : AppDatabase.outboxFailureAttachmentTooLarge;
      f.server.uploadBytesLimit = 7;
      final x = await aFile(name: 'x.txt', size: 8);
      await f.saveEdit(_uid, content: 'edited body', pending: [x]);
      await f.sync();
      expect(f.server.memos[_uid]?['content'], 'edited body');
      await expectStillHeld(f, x, heldCode);

      final y = await aFile(name: 'y.txt', size: 3);
      await f.saveEdit(_uid, content: 'edited again', pending: [y]);
      await f.sync();
      expect(f.server.memos[_uid]?['content'], 'edited again');
      expect(f.server.boundTo(_uid), [f.nameOf(y.uid)]);
      expect(await f.db.listOutboxPendingByType('create_memo'), isEmpty);

      f.server.requests.clear();
      await f.sync();
      expect(
        f.server.writes.where((w) => w.path.contains('attachment')),
        isEmpty,
      );
      await expectStillHeld(f, x, heldCode);

      // Space is freed; the user retries the held file.
      f.server.uploadBytesLimit = null;
      await f.retry((await f.uploadOf(x))!);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.expectSyncedWithFiles(_uid, [x.uid, y.uid]);
      expect(f.server.memos[_uid]?['content'], 'edited again');
    },
  );

  _everywhere(
    'a file over the 0.31 upload size limit is held, and later tasks go on',
    (family) async {
      final f = await synced(family);
      f.server.uploadBytesLimit = 3;
      final x = await aFile(name: 'x.txt');
      await f.saveEdit(_uid, content: 'first body', pending: [x]);
      final witness = (await f.local(_witness))!;
      await f.saveEdit(
        _witness,
        content: 'witness edited',
        keep: witness.attachments,
      );
      await f.sync();
      final upload = (await f.uploadOf(x))!;
      expect(upload['state'], AppDatabase.outboxStateQuarantined);
      expect(
        upload['failure_code'],
        AppDatabase.outboxFailureAttachmentTooLarge,
      );
      // The task behind it is sent in the same sync, not after a wait.
      expect(f.server.memos[_witness]?['content'], 'witness edited');
      expect(await f.db.listOutboxByMemoUid(_witness), isEmpty);

      // Another sync asks the server nothing more for it.
      f.server.requests.clear();
      await f.sync();
      expect(
        f.server.writes.where((w) => w.path.contains('attachment')),
        isEmpty,
      );
      f.server.uploadBytesLimit = null;
      await f.retry((await f.uploadOf(x))!);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.expectSyncedWithFiles(_uid, [x.uid]);
    },
    where: (family) => !family.servesUsageLimits,
  );

  _everywhere(
    'a new memo whose file is over the upload limit is created with its '
    'text; the file waits for the user',
    (family) async {
      final f = await synced(family);
      f.server.uploadBytesLimit = 3;
      final x = await aFile(name: 'x.txt');
      await f.saveEdit(
        'memo201',
        content: 'new memo',
        pending: [x],
        existing: null,
      );
      await f.sync();
      expect(f.server.memos['memo201']?['content'], 'new memo');
      expect(f.server.boundTo('memo201'), isEmpty);
      final upload = (await f.uploadOf(x, memo: 'memo201'))!;
      expect(upload['state'], AppDatabase.outboxStateQuarantined);
      expect((await f.local('memo201'))!.syncState, isNot(SyncState.synced));

      f.server.uploadBytesLimit = null;
      await f.retry(upload);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.expectSyncedWithFiles('memo201', [x.uid]);
    },
  );

  for (final heldCode in [
    AppDatabase.outboxFailureWriteNotEnabled,
    'http_client_fatal',
  ]) {
    _everywhere(
      'retrying a held upload ($heldCode) sends the file and its list, '
      'not the text another device wrote meanwhile',
      (family) async {
        final f = await synced(family);
        final x = await aFile(name: 'x.txt');
        final upload = await heldByEarlierBuild(f, x);
        if (heldCode != AppDatabase.outboxFailureWriteNotEnabled) {
          await f.db.markOutboxQuarantined(
            upload['id'] as int,
            error: 'held',
            failureCode: heldCode,
            failureKind: 'remote_conflict',
          );
        }
        await f.sync();
        // Another device edits the memo while the file is held.
        f.server.memos[_uid]!
          ..['content'] = 'other device text'
          ..['visibility'] = 'PUBLIC'
          ..['updateTime'] = '2026-12-20T00:00:00Z';
        await f.sync();
        final staged = f.stagedPathOf(upload);
        // A held upload keeps its copy: the user may still send it.
        expect(File(staged).existsSync(), isTrue);
        f.server.requests.clear();

        await f.retry((await f.uploadOf(x))!);
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.server.memos[_uid]?['content'], 'other device text');
        expect(f.server.memos[_uid]?['visibility'], 'PUBLIC');
        expect([
          for (final w in f.server.writes)
            if (w.path.endsWith('memos/$_uid')) w.query['updateMask'],
        ], isEmpty);
        await f.expectSyncedWithFiles(_uid, [x.uid]);
        // The file is bound on the server: its copy is gone.
        expect(File(staged).existsSync(), isFalse);
      },
    );
  }

  _everywhere(
    'retrying a held upload with the held edit that added it still sends '
    'that edit',
    (family) async {
      final f = await synced(family);
      final x = await aFile(name: 'x.txt');
      await f.saveEdit(_uid, content: 'second body', pending: [x]);
      for (final row in await f.db.listOutboxByMemoUid(_uid)) {
        await f.db.markOutboxQuarantined(
          row['id'] as int,
          error: 'held',
          failureCode: 'http_client_fatal',
          failureKind: 'remote_conflict',
        );
      }
      await f.sync();
      expect(f.server.memos[_uid]?['content'], 'first body');

      // The user retries the file. Where the queue retries one task at a
      // time (0.31 on desktop) the user retries the edit too.
      await f.retry((await f.uploadOf(x))!);
      for (final row in await f.db.listOutboxByMemoUid(_uid)) {
        if (row['state'] == AppDatabase.outboxStateQuarantined) {
          await f.retry(row);
        }
      }
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.server.memos[_uid]?['content'], 'second body');
      await f.expectSyncedWithFiles(_uid, [x.uid]);
    },
  );

  _everywhere(
    'an upload whose list goes with the edit after it drops its local copy '
    'once the file is bound',
    (family) async {
      final f = await synced(family);
      final y = await aFile(name: 'y.txt');
      await f.saveEdit(_uid, content: 'second body', pending: [y]);
      final staged = f.stagedPathOf((await f.uploadOf(y))!);
      expect(File(staged).existsSync(), isTrue);

      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.expectSyncedWithFiles(_uid, [y.uid]);
      expect(f.server.memos[_uid]?['content'], 'second body');
      expect(File(staged).existsSync(), isFalse);
    },
  );

  _everywhere('a rate limit is still waited out, not held', (family) async {
    final f = await synced(family);
    f.server.createsBeforeRateLimit = 0;
    await f.saveEdit('memo201', content: 'new memo', existing: null);
    await f.sync();
    final create = (await f.db.listOutboxByMemoUid('memo201')).single;
    expect(create['state'], AppDatabase.outboxStateRetry);
    expect(create['retry_at'], isNotNull);
  });

  _everywhere(
    'a list the server refuses for a file it lacks does not stand for a '
    'memo the server lost',
    (family) async {
      final old1 = '${family.attachmentCollection}/old1';
      final f = await synced(family, bound: [old1]);
      // Another device removed the file meanwhile.
      f.server.attachments.remove(old1);
      final x = await aFile(name: 'x.txt');
      final draft = (await f.local(_uid))!;
      await f.saveEdit(
        _uid,
        content: 'third body',
        keep: draft.attachments,
        pending: [x],
      );
      await f.sync();
      final rows = await f.db.listOutboxByMemoUid(_uid);
      expect(
        rows.map((row) => row['failure_code']),
        isNot(contains('remote_missing_memo')),
      );
      expect(rows.map((row) => row['type']), isNot(contains('create_memo')));
      expect(f.server.memos.containsKey(_uid), isTrue);
    },
  );
}

extension on FamilySyncFixture {
  String nameOf(String uid) => '${family.attachmentCollection}/$uid';

  /// The queued upload of [file], or null.
  Future<Map<String, dynamic>?> uploadOf(
    MemoComposerPendingAttachment file, {
    String memo = _uid,
  }) async {
    for (final row in await db.listOutboxByMemoUid(memo)) {
      if (row['type'] != 'upload_attachment') continue;
      final payload = jsonDecode(row['payload'] as String) as Map;
      if (payload['uid'] == file.uid) return row;
    }
    return null;
  }

  /// The local copy the upload task [row] sends.
  String stagedPathOf(Map<String, dynamic> row) =>
      (jsonDecode(row['payload'] as String) as Map)['file_path'] as String;

  /// Saves [uid] as the editor does: [keep] of its files stay (all of them
  /// when null), [remove] go, and [pending] are new files.
  Future<void> saveEdit(
    String uid, {
    required String content,
    List<Attachment>? keep,
    List<Attachment> remove = const [],
    List<MemoComposerPendingAttachment> pending = const [],
    Object? existing = const Object(),
  }) async {
    final LocalMemo? draft = existing == null ? null : await local(uid);
    final kept = keep ?? draft?.attachments ?? const <Attachment>[];
    await service.saveEditedMemo(
      existing: draft,
      uid: uid,
      content: content,
      visibility: draft?.visibility ?? 'PRIVATE',
      pinned: draft?.pinned ?? false,
      state: draft?.state ?? 'NORMAL',
      createTime: draft?.createTime ?? DateTime.utc(2026, 12, 1, 8),
      now: DateTime.utc(2026, 12, 1, 9),
      tags: const [],
      attachments: [
        for (final a in kept) a.toJson(),
        for (final p in pending)
          Attachment(
            name: 'attachments/${p.uid}',
            filename: p.filename,
            type: p.mimeType,
            size: p.size,
            externalLink: Uri.file(p.filePath).toString(),
          ).toJson(),
      ],
      location: draft?.location,
      locationChanged: false,
      relationCount: draft?.relationCount ?? 0,
      hasPrimaryChanges: true,
      attachmentsToDelete: remove,
      includeRelations: false,
      relations: const [],
      shouldSyncAttachments: pending.isNotEmpty || remove.isNotEmpty,
      hasPendingAttachments: pending.isNotEmpty,
      pendingAttachments: pending,
    );
  }

  Future<void> retry(Map<String, dynamic> row) => container
      .read(syncQueueControllerProvider)
      .retryItem(
        SyncQueueItem(
          id: row['id'] as int,
          type: row['type'] as String,
          state: row['state'] as int,
          attempts: row['attempts'] as int? ?? 0,
          createdAt: DateTime.utc(2026, 12),
          preview: null,
          filename: null,
          lastError: row['last_error'] as String?,
          memoUid: _uidOf(row),
          attachmentUid: null,
          retryAt: null,
          failureCode: row['failure_code'] as String?,
        ),
      );

  /// The memo is synced, nothing is queued for it, and the server binds
  /// to it exactly the files [uids].
  Future<void> expectSyncedWithFiles(String uid, List<String> uids) async {
    expect(await db.listOutboxByMemoUid(uid), isEmpty);
    final memo = (await local(uid))!;
    expect(memo.syncState, SyncState.synced);
    expect(
      server.boundTo(uid),
      unorderedEquals([for (final u in uids) nameOf(u)]),
    );
    expect([
      for (final a in memo.attachments) a.name,
    ], unorderedEquals([for (final u in uids) nameOf(u)]));
  }
}

String? _uidOf(Map<String, dynamic> row) {
  final payload = jsonDecode(row['payload'] as String) as Map;
  return (payload['memo_uid'] ?? payload['uid']) as String?;
}
