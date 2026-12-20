import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_controller.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_provider.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// A memo whose text is longer than the server takes. 0.30 and 0.31 answer
/// 400 `content too long (max 8192 characters)`; the calendar (26.x)
/// releases answer 429 `quota exceeded` with metric MEMO_CONTENT_BYTES of
/// their usage limit (8192 bytes by default), as real servers did in phase
/// 7a. On every one of them the task is held as "content too long" with
/// the same message, is not sent again unasked, and goes up once the user
/// retries after the limit was raised.
///
/// 0.30 is the control: it worked before, and every expectation here holds
/// for it unchanged.

const _uid = 'memo101';
const _families = <MemosFamily>[
  MemosFamily(MemoApiVersion.v030, '0.30.0'),
  MemosFamily(MemoApiVersion.v031, '0.31.0'),
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  kMemosFamily26111,
  MemosFamily(MemoApiVersion.v26113, '26.11.2'),
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];
const _platforms = [TargetPlatform.android, TargetPlatform.windows];

void _everywhere(
  String description,
  Future<void> Function(MemosFamily family) body,
) {
  for (final family in _families) {
    for (final platform in _platforms) {
      test('$description [$family, ${platform.name}]', () async {
        debugDefaultTargetPlatformOverride = platform;
        await body(family);
      });
    }
  }
}

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  final longText = 'x' * 9000;

  Future<FamilySyncFixture> synced(MemosFamily family) async {
    final f = await FamilySyncFixture.start(family);
    f.server.addMemo(_uid, content: 'first body');
    f.server.addMemo('memo900', content: 'witness');
    expect(await f.sync(), isA<MemoSyncSuccess>());
    f.server.requests.clear();
    f.server.memoContentLimit = 8192;
    return f;
  }

  /// The task of [uid] is held as too long, with the app's own message and
  /// not the server's raw answer; another sync and a restart ask the
  /// server nothing more for it; once the limit is raised, the user retries
  /// and the text goes up.
  Future<void> expectHeldAsTooLong(
    FamilySyncFixture f,
    String uid,
    MemoSyncResult result,
  ) async {
    expect(result, isA<MemoSyncSuccessWithAttention>());
    expect(
      (result as MemoSyncSuccessWithAttention).attention?.failureCode,
      'content_too_long',
    );
    final task = (await f.db.listOutboxByMemoUid(uid)).single;
    expect(task['state'], AppDatabase.outboxStateQuarantined);
    expect(task['failure_code'], 'content_too_long');
    expect(task['failure_kind'], 'fatal_immediate');
    // The queue words the task by its code (sync_queue_screen_test). The
    // limit it names is the one 0.30 and 0.31 state in characters; a
    // calendar release counts bytes, and none is named.
    expect(
      tryParseRemoteMemoLengthLimit(task['last_error'] as String),
      f.family.servesUsageLimits ? isNull : 8192,
    );
    expect((await f.local(uid))?.content, longText);

    for (var i = 0; i < 2; i++) {
      if (i == 1) await f.restart();
      f.server.requests.clear();
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.server.writes, isEmpty);
    }

    f.server.memoContentLimit = null;
    final item = (await f.container.read(
      syncQueueAttentionItemsProvider.future,
    )).single;
    expect(item.failureCode, 'content_too_long');
    await f.container.read(syncQueueControllerProvider).retryItem(item);
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(f.server.memos[uid]?['content'], longText);
    expect(await f.db.listOutboxByMemoUid(uid), isEmpty);
  }

  _everywhere('an edit longer than the server takes is held as too long', (
    family,
  ) async {
    final f = await synced(family);
    final draft = (await f.local(_uid))!;
    await f.service.saveEditedMemo(
      existing: draft,
      uid: _uid,
      content: longText,
      visibility: draft.visibility,
      pinned: draft.pinned,
      state: draft.state,
      createTime: draft.createTime,
      now: DateTime.utc(2026, 12, 1, 9),
      tags: const [],
      attachments: const [],
      location: draft.location,
      locationChanged: false,
      relationCount: draft.relationCount,
      hasPrimaryChanges: true,
      attachmentsToDelete: const [],
      includeRelations: false,
      relations: const [],
      shouldSyncAttachments: false,
      hasPendingAttachments: false,
      pendingAttachments: const [],
    );

    final result = await f.sync();
    expect([for (final write in f.server.writes) write.method], ['PATCH']);
    expect(f.server.memos[_uid]?['content'], 'first body');
    await expectHeldAsTooLong(f, _uid, result);
  });

  _everywhere('a new memo longer than the server takes is held as too long', (
    family,
  ) async {
    final f = await synced(family);
    await f.service.createQuickInputMemo(
      uid: 'memo201',
      content: longText,
      visibility: 'PRIVATE',
      nowSec: 1700000000,
      tags: const [],
    );

    final result = await f.sync();
    expect([for (final write in f.server.writes) write.method], ['POST']);
    expect(f.server.memos['memo201'], isNull);
    await expectHeldAsTooLong(f, 'memo201', result);
  });
}
