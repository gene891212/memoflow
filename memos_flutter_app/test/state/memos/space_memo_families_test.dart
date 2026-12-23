import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// A memo shared with a Space (visibility SPACE, placed in `spaces/team`) on
/// the releases that have Spaces. On the calendar (26.x) releases the user
/// edits its text, pin, archive state and time like any other memo; no
/// write names its audience or its Space unless the user changed the
/// audience. 0.31 keeps such a memo read-only, as before. No release lets
/// the app make a memo SPACE, and none deletes or restores one.

const _uid = 'memo101';
const _other = 'memo202';

const _v030 = MemosFamily(MemoApiVersion.v030, '0.30.0');
const _v031 = MemosFamily(MemoApiVersion.v031, '0.31.0');
const _calendar = <MemosFamily>[
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  kMemosFamily26111,
  MemosFamily(MemoApiVersion.v26113, '26.11.2'),
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];
const _withSpaces = <MemosFamily>[_v031, ..._calendar];
const _platforms = [TargetPlatform.android, TargetPlatform.windows];

void _everywhere(
  String description,
  Future<void> Function(MemosFamily family) body, {
  required List<MemosFamily> families,
}) {
  for (final family in families) {
    for (final platform in _platforms) {
      test('$description [$family, ${platform.name}]', () async {
        debugDefaultTargetPlatformOverride = platform;
        await body(family);
      });
    }
  }
}

/// A synced SPACE memo [_uid] and a plain private memo [_other].
Future<FamilySyncFixture> _synced(MemosFamily family) async {
  final f = await FamilySyncFixture.start(family);
  f.server.addMemo(_uid, content: 'team body', visibility: 'SPACE');
  f.server.memos[_uid]!['space'] = 'spaces/team';
  f.server.addMemo(_other, content: 'own body');
  expect(await f.sync(), isA<MemoSyncSuccess>());
  expect((await f.local(_uid))?.visibility, 'SPACE');
  f.server.requests.clear();
  return f;
}

Set<String> _mask(RecordedRequest request) =>
    (request.query['updateMask'] ?? request.query['update_mask'] ?? '')
        .split(',')
        .map((field) => field.trim())
        .where((field) => field.isNotEmpty)
        .toSet();

extension on FamilySyncFixture {
  Map<String, Object?> get remote => server.memos[_uid]!;

  Future<void> edit(String uid, {String? content, String? visibility}) async {
    final draft = (await local(uid))!;
    await service.saveEditedMemo(
      existing: draft,
      uid: uid,
      content: content ?? draft.content,
      visibility: visibility ?? draft.visibility,
      pinned: draft.pinned,
      state: draft.state,
      createTime: draft.createTime,
      now: DateTime.utc(2026, 12, 1, 9),
      tags: const [],
      attachments: [for (final a in draft.attachments) a.toJson()],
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
  }

  Future<void> create(
    String uid,
    String content, {
    required String visibility,
  }) => service.saveEditedMemo(
    existing: null,
    uid: uid,
    content: content,
    visibility: visibility,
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
  );

  Future<List<Map<String, dynamic>>> tasksOf(String uid) =>
      db.listOutboxByMemoUid(uid);

  Future<int?> syncStateOf(String uid) async =>
      (await db.getMemoByUid(uid))?['sync_state'] as int?;

  /// Nothing is queued, the memo is synced, and another sync sends nothing.
  Future<void> expectSettled(String uid) async {
    expect(await tasksOf(uid), isEmpty);
    expect(await syncStateOf(uid), 0);
    server.requests.clear();
    expect(await sync(), isA<MemoSyncSuccess>());
    expect(server.writes, isEmpty);
    expect(await syncStateOf(uid), 0);
  }
}

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('the app edits SPACE memos on the calendar releases only', () {
    for (final family in _calendar) {
      expect(appEditsSpaceMemos(family.server), isTrue, reason: '$family');
    }
    for (final version in [
      '0.21.0',
      '0.30.0',
      _v031.server,
      'not a version',
      null,
    ]) {
      expect(appEditsSpaceMemos(version), isFalse, reason: '$version');
    }
  });

  group('calendar releases', () {
    _everywhere('a text edit names neither the audience nor the Space', (
      family,
    ) async {
      final f = await _synced(family);
      await f.edit(_uid, content: 'edited by a member');
      expect((await f.local(_uid))?.visibility, 'SPACE');

      expect(await f.sync(), isA<MemoSyncSuccess>());

      final patches = f.server.writes.where((r) => r.method == 'PATCH');
      expect(patches, hasLength(1));
      expect(_mask(patches.single), {'content', 'update_time'});
      expect(
        (patches.single.body as Map).keys,
        isNot(anyOf(contains('visibility'), contains('space'))),
      );
      expect(f.remote['content'], 'edited by a member');
      expect(f.remote['visibility'], 'SPACE');
      expect(f.remote['space'], 'spaces/team');
      final local = (await f.local(_uid))!;
      expect(local.visibility, 'SPACE');
      expect(local.content, 'edited by a member');
      await f.expectSettled(_uid);
    }, families: _calendar);

    _everywhere(
      'pin, archive and time changes name only their own field',
      (family) async {
        final f = await _synced(family);
        await f.service.updateMemo((await f.local(_uid))!, pinned: true);
        expect(await f.sync(), isA<MemoSyncSuccess>());
        await f.service.updateMemo((await f.local(_uid))!, state: 'ARCHIVED');
        expect(await f.sync(), isA<MemoSyncSuccess>());
        await f.service.adjustMemoTime(
          memo: (await f.local(_uid))!,
          selectedTime: DateTime.utc(2026, 11, 1, 12),
        );
        expect(await f.sync(), isA<MemoSyncSuccess>());

        final patches = f.server.writes.where((r) => r.method == 'PATCH');
        expect(patches, isNotEmpty);
        for (final patch in patches) {
          expect(_mask(patch), isNot(contains('visibility')));
          expect(_mask(patch), isNot(contains('space')));
        }
        expect(f.remote['pinned'], isTrue);
        expect(f.remote['state'], 'ARCHIVED');
        expect(f.remote['visibility'], 'SPACE');
        expect(f.remote['space'], 'spaces/team');
        expect((await f.local(_uid))?.visibility, 'SPACE');
        await f.expectSettled(_uid);
      },
      families: _calendar,
    );

    _everywhere(
      'an audience the user picks is sent, and the memo stays in its Space',
      (family) async {
        final f = await _synced(family);
        await f.edit(_uid, visibility: 'PRIVATE');

        expect(await f.sync(), isA<MemoSyncSuccess>());

        final patch = f.server.writes.singleWhere((r) => r.method == 'PATCH');
        expect(_mask(patch), contains('visibility'));
        expect(_mask(patch), isNot(contains('space')));
        expect(f.remote['visibility'], 'PRIVATE');
        expect(f.remote['space'], 'spaces/team');
        expect((await f.local(_uid))?.visibility, 'PRIVATE');
        await f.expectSettled(_uid);
      },
      families: _calendar,
    );

    for (final refusal in const ['not_member', 'not_writable']) {
      _everywhere(
        'a refused edit is held once and later work goes on ($refusal)',
        (family) async {
          final f = await _synced(family);
          f.server.spaceWrites = refusal;
          await f.edit(_uid, content: 'edited after leaving');
          await f.edit(_other, content: 'own edit');

          await f.sync();

          final held = (await f.tasksOf(_uid)).single;
          expect(held['state'], AppDatabase.outboxStateQuarantined);
          expect(
            held['failure_code'],
            AppDatabase.outboxFailureSpaceWriteDenied,
          );
          expect(f.server.memos[_other]!['content'], 'own edit');
          expect(await f.tasksOf(_other), isEmpty);
          expect((await f.local(_uid))?.content, 'edited after leaving');
          expect((await f.local(_uid))?.visibility, 'SPACE');
          expect(f.remote['content'], 'team body');

          // Not sent again unasked, and a later edit of another memo
          // still goes out.
          await f.edit(_other, content: 'second own edit');
          f.server.requests.clear();
          await f.sync();
          expect(
            f.server.writes.where((r) => r.path.endsWith('/memos/$_uid')),
            isEmpty,
          );
          expect(f.server.memos[_other]!['content'], 'second own edit');
          expect((await f.tasksOf(_uid)).single['id'], held['id']);
        },
        families: _calendar,
      );
    }
  });

  group('0.31 keeps a SPACE memo read-only', () {
    _everywhere('no edit, pin or time change is saved', (family) async {
      final f = await _synced(family);
      final memo = (await f.local(_uid))!;
      await expectLater(
        f.edit(_uid, content: 'not saved'),
        throwsA(isA<SpaceMemoChangeNotSupportedError>()),
      );
      await expectLater(
        f.service.updateMemo(memo, pinned: true),
        throwsA(isA<SpaceMemoChangeNotSupportedError>()),
      );
      await expectLater(
        f.service.adjustMemoTime(
          memo: memo,
          selectedTime: DateTime.utc(2026, 11, 1),
        ),
        throwsA(isA<SpaceMemoChangeNotSupportedError>()),
      );
      expect((await f.local(_uid))?.content, 'team body');
      await f.expectSettled(_uid);
    }, families: const [_v031]);
  });

  group('every release', () {
    _everywhere(
      'a new memo cannot be made SPACE, nor an edit turn a memo SPACE',
      (family) async {
        final f = await FamilySyncFixture.start(family);
        f.server.addMemo(_other, content: 'own body');
        expect(await f.sync(), isA<MemoSyncSuccess>());
        final makesSpace = throwsA(
          isA<SpaceMemoChangeNotSupportedError>().having(
            (e) => e.change,
            'change',
            SpaceMemoChange.makeSpace,
          ),
        );
        await expectLater(
          f.create('memo303', 'new', visibility: 'SPACE'),
          makesSpace,
        );
        await expectLater(f.edit(_other, visibility: 'SPACE'), makesSpace);
        expect(await f.local('memo303'), isNull);
        expect((await f.local(_other))?.visibility, 'PRIVATE');
        await f.expectSettled(_other);
      },
      families: [_v030, ..._withSpaces],
    );

    _everywhere(
      'a SPACE memo is not deleted: nothing is queued or moved',
      (family) async {
        final f = await _synced(family);
        await expectLater(
          f.timeline.moveMemoToRecycleBin((await f.local(_uid))!),
          throwsA(
            isA<SpaceMemoChangeNotSupportedError>().having(
              (e) => e.change,
              'change',
              SpaceMemoChange.delete,
            ),
          ),
        );
        expect(await f.local(_uid), isNotNull);
        expect(await f.recycled(_uid), isNull);
        await f.expectSettled(_uid);
      },
      families: _withSpaces,
    );
  });
}
