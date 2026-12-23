import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// A memo's links to other memos (its relations) are created, changed and
/// removed on 0.31 and on the calendar (26.x) releases as on 0.30, through
/// the sync queue, on Android and on desktop. 0.30 is the control.

const _uid = 'memo101';
const _other = 'memo900';
const _third = 'memo901';
const _families = <MemosFamily>[
  MemosFamily(MemoApiVersion.v030, '0.30.0'),
  MemosFamily(MemoApiVersion.v031, '0.31.0'),
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  kMemosFamily26111,
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];
const _platforms = [TargetPlatform.android, TargetPlatform.windows];

Map<String, dynamic> _linkTo(String uid) => {
  'relatedMemo': {'name': 'memos/$uid'},
  'type': 'REFERENCE',
};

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

  Future<FamilySyncFixture> synced(
    MemosFamily family, {
    List<String> linkedTo = const [],
  }) async {
    final f = await FamilySyncFixture.start(family);
    f.server.addMemo(_uid, content: 'first body')['relations'] = [
      for (final uid in linkedTo)
        {
          'memo': {'name': 'memos/$_uid'},
          ..._linkTo(uid),
        },
    ];
    f.server.addMemo(_other, content: 'another memo');
    f.server.addMemo(_third, content: 'a third memo');
    expect(await f.sync(), isA<MemoSyncSuccess>());
    f.server.requests.clear();
    return f;
  }

  List<String> linksOnServer(FamilySyncFixture f, String uid) => [
    for (final relation
        in (f.server.memos[uid]?['relations'] as List? ?? const []).cast<Map>())
      ((relation['relatedMemo'] as Map)['name'] as String),
  ];

  Future<void> saveLinks(
    FamilySyncFixture f,
    List<String> linkedTo, {
    String content = 'first body',
  }) async {
    final draft = (await f.local(_uid))!;
    await f.service.saveEditedMemo(
      existing: draft,
      uid: _uid,
      content: content,
      visibility: draft.visibility,
      pinned: draft.pinned,
      state: draft.state,
      createTime: draft.createTime,
      now: DateTime.utc(2026, 12, 1, 9),
      tags: const [],
      attachments: [for (final a in draft.attachments) a.toJson()],
      location: draft.location,
      locationChanged: false,
      relationCount: linkedTo.length,
      hasPrimaryChanges: content != draft.content,
      attachmentsToDelete: const [],
      includeRelations: true,
      relations: [for (final uid in linkedTo) _linkTo(uid)],
      shouldSyncAttachments: false,
      hasPendingAttachments: false,
      pendingAttachments: const [],
    );
  }

  Future<void> expectSettled(FamilySyncFixture f, String uid) async {
    expect(await f.db.listOutboxByMemoUid(uid), isEmpty);
    expect((await f.local(uid))?.syncState, SyncState.synced);
  }

  _everywhere('a new memo with a link is created with it', (family) async {
    final f = await synced(family);

    await f.service.createNoteInputMemo(
      uid: 'memo102',
      content: 'links to another',
      visibility: 'PRIVATE',
      now: DateTime.utc(2026, 12, 1, 9),
      tags: const [],
      attachments: const [],
      location: null,
      hasAttachments: false,
      relations: [_linkTo(_other)],
      attachmentPayloads: const [],
    );
    expect(await f.sync(), isA<MemoSyncSuccess>());

    expect(f.server.memos['memo102']?['content'], 'links to another');
    expect(linksOnServer(f, 'memo102'), ['memos/$_other']);
    await expectSettled(f, 'memo102');
  });

  _everywhere('a link added in an edit is sent', (family) async {
    final f = await synced(family);

    await saveLinks(f, [_other], content: 'now with a link');
    expect(await f.sync(), isA<MemoSyncSuccess>());

    expect(f.server.memos[_uid]?['content'], 'now with a link');
    expect(linksOnServer(f, _uid), ['memos/$_other']);
    await expectSettled(f, _uid);
  });

  _everywhere('a link changed for another is sent', (family) async {
    final f = await synced(family, linkedTo: [_other]);

    await saveLinks(f, [_third]);
    expect(await f.sync(), isA<MemoSyncSuccess>());

    expect(linksOnServer(f, _uid), ['memos/$_third']);
    await expectSettled(f, _uid);
  });

  _everywhere('removing every link is sent', (family) async {
    final f = await synced(family, linkedTo: [_other]);

    await saveLinks(f, const []);
    expect(await f.sync(), isA<MemoSyncSuccess>());

    expect(linksOnServer(f, _uid), isEmpty);
    await expectSettled(f, _uid);
  });
}
