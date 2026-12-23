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
import 'package:memos_flutter_app/data/models/memo_version.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';
import 'package:memos_flutter_app/state/memos/memo_composer_state.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_controller.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_models.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// A memo's files are added, uploaded and removed on 0.31 and on the
/// calendar (26.x) releases as on 0.30, through the sync queue, on Android
/// and on desktop. 0.30 is the control.
///
/// From 0.31 the server refuses a memo whose text shows a managed image
/// that is not bound to it, and the delete of a file its text shows: the
/// queue sends a memo's files, its text and its file list in an order the
/// server takes.

const _uid = 'memo101';
const _control = MemosFamily(MemoApiVersion.v030, '0.30.0');
const _families = <MemosFamily>[
  _control,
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
        // Files are read back from the server (a version keeps them, a
        // restore reads them): here only the local fake server is asked.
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
    String type = 'text/plain',
    String name = 'a.txt',
    int size = 5,
  }) async {
    final dir = await support.createTempDir('attachment_writes_${files++}');
    final file = File('${dir.path}/$name')
      ..writeAsBytesSync(List<int>.generate(size, (i) => 97 + i % 26));
    return MemoComposerPendingAttachment(
      uid: 'file${files}x',
      filePath: file.path,
      filename: name,
      mimeType: type,
      size: size,
    );
  }

  Future<FamilySyncFixture> synced(
    MemosFamily family, {
    String content = 'first body',
    List<String> bound = const [],
  }) async {
    final f = await FamilySyncFixture.start(family, attachmentWork: true);
    f.server.addMemo(_uid, content: content);
    for (final name in bound) {
      f.server.addAttachment(name, memo: _uid);
    }
    f.server.addMemo('memo900', content: 'witness');
    expect(await f.sync(), isA<MemoSyncSuccess>());
    f.server.requests.clear();
    return f;
  }

  _everywhere('a new memo with a file is created with it', (family) async {
    final f = await FamilySyncFixture.start(family, attachmentWork: true);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    final file = await aFile();
    await f.saveEdit(
      'memo201',
      content: 'with a file',
      pending: [file],
      existing: null,
    );
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.expectSyncedWithFiles('memo201', [file.uid]);
    expect(f.server.memos['memo201']?['content'], 'with a file');
    expect(
      f.server.attachmentBytes[f.nameOf(file.uid)],
      File(file.filePath).readAsBytesSync(),
    );
  });

  _everywhere('a file added to a memo is uploaded and bound', (family) async {
    final f = await synced(family);
    final file = await aFile();
    await f.saveEdit(_uid, content: 'first body', pending: [file]);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.expectSyncedWithFiles(_uid, [file.uid]);
    expect(f.server.memos[_uid]?['content'], 'first body');
  });

  _everywhere('a file removed from a memo leaves it', (family) async {
    final f = await synced(
      family,
      bound: ['${family.attachmentCollection}/old1'],
    );
    final draft = (await f.local(_uid))!;
    expect(draft.attachments, hasLength(1));
    await f.saveEdit(
      _uid,
      content: 'first body',
      keep: const [],
      remove: draft.attachments,
    );
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.expectSyncedWithFiles(_uid, const []);
  });

  _everywhere('text that shows an image the edit adds is sent with it', (
    family,
  ) async {
    final f = await synced(family);
    final image = await aFile(type: 'image/png', name: 'a.png');
    final shows = '![](/file/attachments/${image.uid}/a.png)';
    await f.saveEdit(_uid, content: shows, pending: [image]);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.expectSyncedWithFiles(_uid, [image.uid]);
    expect(f.server.memos[_uid]?['content'], shows);
  });

  _everywhere('an image the text stops showing is removed with it', (
    family,
  ) async {
    final f = await synced(
      family,
      content: '![](/file/attachments/old1/a.png)',
      bound: ['${family.attachmentCollection}/old1'],
    );
    final draft = (await f.local(_uid))!;
    await f.saveEdit(
      _uid,
      content: 'no image any more',
      keep: const [],
      remove: draft.attachments,
    );
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.expectSyncedWithFiles(_uid, const []);
    expect(f.server.memos[_uid]?['content'], 'no image any more');
  });

  _everywhere('one image swapped for another in the text', (family) async {
    final f = await synced(
      family,
      content: '![](/file/attachments/old1/a.png)',
      bound: ['${family.attachmentCollection}/old1'],
    );
    final draft = (await f.local(_uid))!;
    final image = await aFile(type: 'image/png', name: 'b.png');
    final shows = '![](/file/attachments/${image.uid}/b.png)';
    await f.saveEdit(
      _uid,
      content: shows,
      keep: const [],
      remove: draft.attachments,
      pending: [image],
    );
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.expectSyncedWithFiles(_uid, [image.uid]);
    expect(f.server.memos[_uid]?['content'], shows);
  });

  _everywhere('restoring a version keeps its files', (family) async {
    final f = await FamilySyncFixture.start(family, attachmentWork: true);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    final file = await aFile();
    await f.saveEdit(
      'memo202',
      content: 'with a file',
      pending: [file],
      existing: null,
    );
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.timeline.captureMemoVersion((await f.local('memo202'))!);
    await f.saveEdit('memo202', content: 'a later text');
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.expectSyncedWithFiles('memo202', [file.uid]);

    await f.timeline.restoreMemoVersion(
      await f.versionWith('memo202', 'with a file'),
    );
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(f.server.memos['memo202']?['content'], 'with a file');
    // One file, the same bytes. Up to 0.30 the restore uploads a copy of
    // it and deletes the file it replaces; from 0.31 the file the memo
    // still has is kept as it is.
    final bound = f.server.boundTo('memo202');
    expect(bound, hasLength(1));
    expect(
      f.server.attachmentBytes[bound.single],
      File(file.filePath).readAsBytesSync(),
    );
    if (family.checksManagedImages) {
      expect(bound.single, f.nameOf(file.uid));
    }
    expect(await f.db.listOutboxByMemoUid('memo202'), isEmpty);
    final memo = (await f.local('memo202'))!;
    expect(memo.syncState, SyncState.synced);
    expect([for (final a in memo.attachments) a.name], bound);
  });

  _everywhere('restoring a version whose text shows its image', (family) async {
    final f = await FamilySyncFixture.start(family, attachmentWork: true);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    final image = await aFile(type: 'image/png', name: 'a.png');
    final shows = '![](/file/attachments/${image.uid}/a.png)';
    await f.saveEdit(
      'memo203',
      content: shows,
      pending: [image],
      existing: null,
    );
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.expectSyncedWithFiles('memo203', [image.uid]);
    await f.timeline.captureMemoVersion((await f.local('memo203'))!);
    await f.saveEdit('memo203', content: '$shows\nand a later line');
    expect(await f.sync(), isA<MemoSyncSuccess>());

    await f.timeline.restoreMemoVersion(await f.versionWith('memo203', shows));
    final result = await f.sync();
    expect(f.server.memos['memo203']?['content'], shows);
    if (family.checksManagedImages) {
      // The image stays bound to the memo whose text shows it.
      expect(result, isA<MemoSyncSuccess>());
      await f.expectSyncedWithFiles('memo203', [image.uid]);
    }
  });

  _everywhere('restoring a version whose image was removed since', (
    family,
  ) async {
    final f = await FamilySyncFixture.start(family, attachmentWork: true);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    final image = await aFile(type: 'image/png', name: 'a.png');
    final shows = '![](/file/attachments/${image.uid}/a.png)';
    await f.saveEdit(
      'memo204',
      content: shows,
      pending: [image],
      existing: null,
    );
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.timeline.captureMemoVersion((await f.local('memo204'))!);
    final draft = (await f.local('memo204'))!;
    await f.saveEdit(
      'memo204',
      content: 'no image now',
      keep: const [],
      remove: draft.attachments,
    );
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(f.server.boundTo('memo204'), isEmpty);

    await f.timeline.restoreMemoVersion(await f.versionWith('memo204', shows));
    expect(await f.sync(), isA<MemoSyncSuccess>());

    // The image comes back under the name its text shows.
    expect(f.server.memos['memo204']?['content'], shows);
    if (family.checksManagedImages) {
      await f.expectSyncedWithFiles('memo204', [image.uid]);
    } else {
      expect(f.server.boundTo('memo204'), hasLength(1));
    }
  });

  _everywhere('restoring a deleted memo whose text shows its image', (
    family,
  ) async {
    final f = await FamilySyncFixture.start(family, attachmentWork: true);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    final image = await aFile(type: 'image/png', name: 'a.png');
    final shows = '![](/file/attachments/${image.uid}/a.png)';
    await f.saveEdit(
      'memo205',
      content: shows,
      pending: [image],
      existing: null,
    );
    expect(await f.sync(), isA<MemoSyncSuccess>());
    await f.timeline.moveMemoToRecycleBin((await f.local('memo205'))!);
    await f.db.deleteMemoAfterRecycleBinMove(
      memoUid: 'memo205',
      draftAttachmentNames: const [],
    );
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(f.server.memos['memo205'], isNull);

    final entry = (await f.recycledMemos()).singleWhere(
      (row) => row['memo_uid'] == 'memo205',
    );
    final outcome = await f.timeline.restoreRecycleBinItem(
      RecycleBinItem.fromDb(entry),
    );
    expect(outcome.missingAttachments, isEmpty);
    expect(await f.sync(), isA<MemoSyncSuccess>());

    expect(f.server.memos['memo205']?['content'], shows);
    if (family.checksManagedImages) {
      await f.expectSyncedWithFiles('memo205', [image.uid]);
    } else {
      expect(f.server.boundTo('memo205'), hasLength(1));
    }
  });

  _everywhere(
    'a file too large for one request goes up in parts',
    (family) async {
      final f = await synced(family);
      f.server.inlineRequestLimit = 4096;
      f.server.maxChunkSize = 2048;
      final file = await aFile(size: 5000);
      await f.saveEdit(_uid, content: 'first body', pending: [file]);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.expectSyncedWithFiles(_uid, [file.uid]);
      expect(
        f.server.attachmentBytes[f.nameOf(file.uid)],
        File(file.filePath).readAsBytesSync(),
      );
      final uploads = [
        for (final w in f.server.writes)
          if (w.path.endsWith('attachments:upload')) w,
      ];
      // A spec, then three parts of at most 2048 bytes.
      expect(uploads, hasLength(4));
    },
    where: (family) => family.hasChunkedUpload,
  );

  _everywhere(
    'a file over the usage limit is held for the user, not retried',
    (family) async {
      final f = await synced(family);
      f.server.uploadBytesLimit = 3;
      final file = await aFile();
      await f.saveEdit(_uid, content: 'edited body', pending: [file]);
      final result = await f.sync();
      expect(result, isNot(isA<MemoSyncSuccess>()));
      final held = [
        for (final row in await f.db.listOutboxByMemoUid(_uid))
          if (row['type'] == 'upload_attachment') row,
      ].single;
      expect(held['state'], AppDatabase.outboxStateQuarantined);
      expect(held['failure_code'], 'attachment_quota_exceeded');
      // Another sync asks the server nothing more for it.
      f.server.requests.clear();
      await f.sync();
      expect(
        f.server.writes.where((w) => w.path.contains('attachment')),
        isEmpty,
      );
      expect((await f.local(_uid))!.syncState, isNot(SyncState.synced));
      // Once the limit allows it, the user retries and the file is sent.
      f.server.uploadBytesLimit = null;
      await f.retry(held);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.expectSyncedWithFiles(_uid, [file.uid]);
      expect(f.server.memos[_uid]?['content'], 'edited body');
    },
    where: (family) => family.servesUsageLimits,
  );

  _everywhere(
    'an upload an earlier build held waits for the user, then is sent',
    (family) async {
      final f = await synced(family);
      final file = await aFile();
      await f.saveEdit(_uid, content: 'first body', pending: [file]);
      // What an earlier build left: it sent the edit and held the upload.
      final upload = [
        for (final row in await f.db.listOutboxByMemoUid(_uid))
          if (row['type'] == 'upload_attachment') row,
      ].single;
      for (final row in await f.db.listOutboxByMemoUid(_uid)) {
        if (row['id'] != upload['id']) {
          await f.db.deleteOutbox(row['id'] as int);
        }
      }
      await f.db.markOutboxQuarantined(
        upload['id'] as int,
        error: 'held by an earlier build',
        failureCode: AppDatabase.outboxFailureWriteNotEnabled,
        failureKind: 'remote_conflict',
      );
      for (var i = 0; i < 2; i++) {
        if (i == 1) await f.restart();
        f.server.requests.clear();
        await f.sync();
        expect(
          f.server.writes.where((w) => w.path.contains('attachment')),
          isEmpty,
        );
      }
      final held = (await f.db.listOutboxByMemoUid(
        _uid,
      )).firstWhere((row) => row['id'] == upload['id']);
      expect(held['failure_code'], AppDatabase.outboxFailureWriteNotEnabled);
      await f.retry(held);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      await f.expectSyncedWithFiles(_uid, [file.uid]);
    },
    where: (family) => family.calendar,
  );
}

extension on FamilySyncFixture {
  String nameOf(String uid) => '${family.attachmentCollection}/$uid';

  /// The version of [uid] whose text was [content].
  Future<MemoVersion> versionWith(String uid, String content) async {
    final rows = await db.listMemoVersionsByUid(uid, limit: 50);
    return MemoVersion.fromDb(
      rows.firstWhere(
        (row) =>
            (jsonDecode(row['payload_json'] as String)
                as Map)['memo']['content'] ==
            content,
      ),
    );
  }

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
