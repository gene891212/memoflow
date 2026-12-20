import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/state/memos/flomo_import_mutation_service.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// A new memo and the task that creates it on the server are written to the
/// device together or not at all, on every release: a save that stops
/// half-way never leaves a memo that waits to be synced with nothing queued
/// to sync it.

const _uid = 'memo101';

const _families = <MemosFamily>[
  MemosFamily(MemoApiVersion.v025, '0.25.0'),
  MemosFamily(MemoApiVersion.v030, '0.30.0'),
  MemosFamily(MemoApiVersion.v031, '0.31.0'),
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];
const _platforms = [TargetPlatform.android, TargetPlatform.windows];

/// The ways the app creates a memo of its own.
final _creates = <String, Future<void> Function(FamilySyncFixture f)>{
  'the editor': (f) => f.service.saveEditedMemo(
    existing: null,
    uid: _uid,
    content: 'a new note',
    visibility: 'PRIVATE',
    pinned: false,
    state: 'NORMAL',
    createTime: DateTime.utc(2026, 12, 1, 8),
    now: DateTime.utc(2026, 12, 1, 8),
    tags: const [],
    attachments: const [],
    location: null,
    locationChanged: false,
    relationCount: 0,
    hasPrimaryChanges: true,
    attachmentsToDelete: const [],
    includeRelations: false,
    relations: const [],
    shouldSyncAttachments: false,
    hasPendingAttachments: false,
    pendingAttachments: const [],
  ),
  'quick input': (f) => f.service.createQuickInputMemo(
    uid: _uid,
    content: 'a new note',
    visibility: 'PRIVATE',
    nowSec: 1796112000,
    tags: const [],
  ),
  'the inline composer': (f) => f.service.createInlineComposeMemo(
    uid: _uid,
    content: 'a new note',
    visibility: 'PRIVATE',
    nowSec: 1796112000,
    tags: const [],
    attachments: const [],
    location: null,
    relations: const [],
    pendingAttachments: const [],
  ),
  'the note sheet': (f) => f.service.createNoteInputMemo(
    uid: _uid,
    content: 'a new note',
    visibility: 'PRIVATE',
    now: DateTime.utc(2026, 12, 1, 8),
    tags: const [],
    attachments: const [],
    location: null,
    hasAttachments: false,
    relations: const [],
    attachmentPayloads: const [],
  ),
  'an import': (f) => FlomoImportMutationService(db: f.db).persistImportedMemo(
    memoUid: _uid,
    content: 'a new note',
    visibility: 'PRIVATE',
    pinned: false,
    state: 'NORMAL',
    createTimeSec: 1796112000,
    displayTimeSec: 1796112000,
    updateTimeSec: 1796112000,
    tags: const [],
    attachments: const [],
    location: null,
    relationCount: 0,
    allowRemoteSync: true,
    uploadBeforeCreate: false,
    attachmentPayloads: const [],
  ),
};

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final family in _families) {
    for (final platform in _platforms) {
      for (final MapEntry(key: via, value: create) in _creates.entries) {
        test('a create by $via that cannot queue its task leaves nothing '
            'behind [$family, ${platform.name}]', () async {
          debugDefaultTargetPlatformOverride = platform;
          final f = await FamilySyncFixture.start(family);
          // The task cannot be stored once the memo's row is written: what
          // a stop between the two writes of a create would leave.
          await (await f.db.db).execute('''
            CREATE TRIGGER fail_create_enqueue BEFORE INSERT ON outbox
            WHEN NEW.type = 'create_memo' AND EXISTS (
              SELECT 1 FROM memos WHERE uid = '$_uid'
            )
            BEGIN SELECT RAISE(ABORT, 'synthetic stop'); END
          ''');

          await expectLater(create(f), throwsA(anything));
          await f.restart();

          // Never "waiting to be synced, with an empty queue".
          expect(await f.db.getMemoByUid(_uid), isNull);
          expect(await f.db.listOutboxByMemoUid(_uid), isEmpty);
          expect(await f.db.countOutboxPending(), 0);
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(f.server.writes, isEmpty);

          // The same save, once it can be stored, is one memo and one task.
          await (await f.db.db).execute('DROP TRIGGER fail_create_enqueue');
          await create(f);
          expect((await f.local(_uid))?.content, 'a new note');
          expect((await f.db.listOutboxByMemoUid(_uid)).map((t) => t['type']), [
            'create_memo',
          ]);
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(
            f.server.memos.values.where((m) => m['content'] == 'a new note'),
            hasLength(1),
          );
          expect(
            f.server.writes.where((r) => r.method == 'POST'),
            hasLength(1),
          );
        });
      }
    }
  }
}
