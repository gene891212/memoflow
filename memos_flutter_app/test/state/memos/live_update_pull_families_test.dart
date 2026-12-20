import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// What the app does when the server's event stream says memos changed
/// (0.31 and 26.x): it reads what changed and sends nothing. The user's
/// queued work goes out with the next ordinary sync, as before.

const _families = <MemosFamily>[
  // The control: 0.30 gets no such event, but the read is the same.
  MemosFamily(MemoApiVersion.v030, '0.30.0'),
  MemosFamily(MemoApiVersion.v031, '0.31.0'),
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  MemosFamily(MemoApiVersion.v26113, '26.11.1'),
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];

Future<void> _save(
  FamilySyncFixture f,
  String uid,
  String content, {
  bool existing = false,
}) async => f.service.saveEditedMemo(
  existing: existing ? await f.local(uid) : null,
  uid: uid,
  content: content,
  visibility: 'PRIVATE',
  pinned: false,
  state: 'NORMAL',
  createTime: DateTime.utc(2026, 12, 1, 8),
  now: DateTime.utc(2026, 12, 1, 9),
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

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final family in _families) {
    for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
      test('${family.server} on ${platform.name}: a read for an event '
          'brings in what another device wrote and sends none of the '
          'queued work', () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await FamilySyncFixture.start(family);
        f.server.addMemo('memo101', content: 'first body');
        await f.sync();
        await _save(f, 'memo101', 'edited here', existing: true);
        await _save(f, 'new1', 'written offline');
        final queued = await f.db.countOutboxPending();
        expect(queued, greaterThan(0));
        f.server.addMemo('memo202', content: 'from the phone');
        f.server.requests.clear();

        final result = await HttpOverrides.runWithHttpOverrides(
          f.controller.pullNow,
          RealHttp(),
        );

        expect(result, isA<MemoSyncSuccess>());
        expect([
          for (final r in f.server.requests)
            if (r.method != 'GET') '${r.method} ${r.path}',
        ], isEmpty);
        expect((await f.local('memo202'))?.content, 'from the phone');
        // The queued work is untouched and still waits.
        expect((await f.local('memo101'))?.content, 'edited here');
        expect((await f.local('new1'))?.content, 'written offline');
        expect(await f.db.countOutboxPending(), queued);

        // The next ordinary sync sends it.
        f.server.requests.clear();
        await f.sync();
        expect(await f.db.countOutboxPending(), 0);
        expect(f.server.requests.where((r) => r.method != 'GET'), isNotEmpty);
      });
    }
  }
}
