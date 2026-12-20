import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/models/memo_version.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_controller.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_provider.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// Everything a signed-in user does with a text memo on 0.30 works the same
/// on 0.31 and on the calendar (26.x) releases, on Android and on desktop:
/// create with any audience, edit the text, change the audience, pin,
/// archive, delete, restore, adjust the time, and work the sync queue. Each
/// write names only the fields the user changed.
///
/// 0.30 is the control: it worked before, and every expectation here holds
/// for it unchanged.

const _uid = 'memo101';

/// A second memo only its author reads; see restore_through_queue_test.
const _witness = 'memo900';

const _control = MemosFamily(MemoApiVersion.v030, '0.30.0');
const _released = <MemosFamily>[
  MemosFamily(MemoApiVersion.v031, '0.31.0'),
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  kMemosFamily26111,
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];
const _families = <MemosFamily>[_control, ..._released];

/// The releases that take the id of a new memo from the app and whose
/// CreateMemo reads no pin: every one from 0.24.
const _takesIdAndIgnoresPin = <MemosFamily>[
  MemosFamily(MemoApiVersion.v025, '0.25.0'),
  MemosFamily(MemoApiVersion.v029, '0.29.0'),
  ..._families,
];

/// CreateMemo takes the create time of its body from 0.29.
const _takesCreateTime = <MemosFamily>[
  MemosFamily(MemoApiVersion.v029, '0.29.0'),
  ..._families,
];
const _platforms = [TargetPlatform.android, TargetPlatform.windows];

/// One test per family and platform.
void _everywhere(
  String description,
  Future<void> Function(MemosFamily family) body, {
  List<MemosFamily> families = _families,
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

Future<FamilySyncFixture> _synced(
  MemosFamily family, {
  String content = 'first body',
  String visibility = 'PRIVATE',
  bool pinned = false,
  String state = 'NORMAL',
}) async {
  final f = await FamilySyncFixture.start(family);
  f.server.addMemo(
    _uid,
    content: content,
    visibility: visibility,
    pinned: pinned,
    state: state,
  );
  f.server.addMemo(_witness, content: 'witness');
  expect(await f.sync(), isA<MemoSyncSuccess>());
  expect((await f.local(_uid))?.content, content);
  f.server.requests.clear();
  return f;
}

Set<String> _mask(RecordedRequest request) =>
    (request.query['updateMask'] ?? request.query['update_mask'] ?? '')
        .split(',')
        .map((field) => field.trim())
        .where((field) => field.isNotEmpty)
        .toSet();

/// One line per write: method, path, update mask and the body's field names.
List<String> _trace(MemosFamilyServer server) => [
  for (final request in server.writes)
    [
      request.method,
      request.path,
      if (request.query['memoId'] != null) 'memoId=${request.query['memoId']}',
      if (_mask(request).isNotEmpty)
        'updateMask=${(_mask(request).toList()..sort()).join(',')}',
      if (request.body is Map)
        'body=${((request.body as Map).keys.cast<String>().toList()..sort()).join(',')}',
    ].join(' '),
];

/// The traces of this run, by action and target, for the report. Written
/// to the file `MEMOFLOW_TRACE_OUT` names, when it names one.
final _traces = <String, List<String>>{};

void _record(String action, MemosFamily family, MemosFamilyServer server) {
  _traces['$action | $family | ${debugDefaultTargetPlatformOverride?.name}'] =
      _trace(server);
}

extension on FamilySyncFixture {
  Future<void> edit(
    String uid, {
    String? content,
    String? visibility,
    bool? pinned,
  }) async {
    final draft = (await local(uid))!;
    await service.saveEditedMemo(
      existing: draft,
      uid: uid,
      content: content ?? draft.content,
      visibility: visibility ?? draft.visibility,
      pinned: pinned ?? draft.pinned,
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
    String visibility = 'PRIVATE',
    bool pinned = false,
  }) => service.saveEditedMemo(
    existing: null,
    uid: uid,
    content: content,
    visibility: visibility,
    pinned: pinned,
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

  /// What deleting a memo in the app does to the database.
  Future<void> deleteInApp(String uid) async {
    await timeline.moveMemoToRecycleBin((await local(uid))!);
    await db.deleteMemoAfterRecycleBinMove(
      memoUid: uid,
      draftAttachmentNames: const [],
    );
  }

  Future<RecycleBinItem> recycleItem(String uid) async => RecycleBinItem.fromDb(
    (await recycledMemos()).singleWhere((row) => row['memo_uid'] == uid),
  );

  Future<MemoVersion> oldestVersion(String uid) async =>
      MemoVersion.fromDb((await db.listMemoVersionsByUid(uid, limit: 50)).last);

  Future<List<Map<String, dynamic>>> tasksOf(String uid) =>
      db.listOutboxByMemoUid(uid);

  Future<int?> syncStateOf(String uid) async =>
      (await db.getMemoByUid(uid))?['sync_state'] as int?;

  Map<String, Object?> get remote => server.memos[_uid]!;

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
  tearDownAll(() async {
    final out = Platform.environment['MEMOFLOW_TRACE_OUT'];
    if (out != null && out.isNotEmpty) {
      File(
        out,
      ).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(_traces));
    }
    await support.dispose();
  });
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('which servers record field intents', () {
    for (final platform in _platforms) {
      debugDefaultTargetPlatformOverride = platform;
      for (final family in _families) {
        // 0.31 keeps the guarded rules where the client sends it location
        // changes: those rules confirm and recover a queued location.
        final guarded =
            family.api == MemoApiVersion.v031 &&
            platform != TargetPlatform.android;
        expect(
          keepsGuardedMemoQueueRules(family.server),
          guarded,
          reason: '$family on ${platform.name}',
        );
        expect(
          pausesMemoLocationWrites(family.server),
          switch (family.api) {
            MemoApiVersion.v030 => false,
            MemoApiVersion.v031 => platform == TargetPlatform.android,
            _ => true,
          },
          reason: '$family on ${platform.name}',
        );
      }
      // A version that names no supported family keeps the guarded rules.
      expect(keepsGuardedMemoQueueRules('not a version'), isTrue);
      expect(keepsGuardedMemoQueueRules(null), isTrue);
    }
  });

  group('create', () {
    for (final visibility in const ['PRIVATE', 'PROTECTED', 'PUBLIC']) {
      _everywhere('a new $visibility memo reaches the server', (family) async {
        final f = await FamilySyncFixture.start(family);
        await f.create(_uid, 'a new note', visibility: visibility);

        expect(await f.sync(), isA<MemoSyncSuccess>());

        expect(f.remote['content'], 'a new note');
        expect(f.remote['visibility'], visibility);
        final post = f.server.writes.first;
        expect(post.method, 'POST');
        expect(post.path, '${family.prefix}/memos');
        expect(post.query['memoId'], _uid);
        expect((post.body as Map)['visibility'], visibility);
        _record('create $visibility', family, f.server);
        await f.expectSettled(_uid);
      });
    }

    _everywhere(
      'a memo created with a pin is pinned on the server',
      (family) async {
        final f = await FamilySyncFixture.start(family);
        await f.create(_uid, 'pinned from the start', pinned: true);

        expect(await f.sync(), isA<MemoSyncSuccess>());

        // CreateMemo does not read the pin: an update of its own writes it.
        expect(f.remote['pinned'], isTrue);
        final patch = f.server.writes.singleWhere(
          (r) => r.method == 'PATCH' && _mask(r).contains('pinned'),
        );
        expect(_mask(patch), {'pinned'});
        _record('create pinned', family, f.server);
        await f.expectSettled(_uid);
        expect((await f.local(_uid))?.pinned, isTrue);
      },
      families: _takesIdAndIgnoresPin,
    );

    // 0.23 names a new memo itself and has no pin in a memo's body: the
    // app writes the pin through the organizer route, as it always did.
    for (final platform in _platforms) {
      test(
        '0.23.0 pins a memo created with a pin [${platform.name}]',
        () async {
          debugDefaultTargetPlatformOverride = platform;
          final f = await FamilySyncFixture.start(
            const MemosFamily(MemoApiVersion.v023, '0.23.0'),
          );
          await f.create(_uid, 'pinned from the start', pinned: true);

          expect(await f.sync(), isA<MemoSyncSuccess>());

          final created = f.server.memos.values.single;
          expect(created['content'], 'pinned from the start');
          expect(created['pinned'], isTrue);
          final writes = f.server.writes.toList();
          expect(writes.take(2).map((r) => r.method), ['POST', 'POST']);
          expect(writes[1].path, endsWith('/organizer'));
          expect(writes.where((r) => _mask(r).contains('pinned')), isEmpty);
        },
      );
    }

    _everywhere('a new memo has the time the device gave it', (family) async {
      final f = await FamilySyncFixture.start(family);
      await f.create(_uid, 'a new note');

      expect(await f.sync(), isA<MemoSyncSuccess>());

      expect(
        DateTime.parse(f.remote['createTime'] as String).toUtc(),
        DateTime.utc(2026, 12, 1, 8),
      );
      await f.expectSettled(_uid);
    }, families: _takesCreateTime);
  });

  group('edit', () {
    _everywhere('an edit of the text sends the text alone', (family) async {
      final f = await _synced(family, visibility: 'PUBLIC', pinned: true);
      await f.edit(_uid, content: 'second body');

      expect(await f.sync(), isA<MemoSyncSuccess>());

      final patch = f.server.writes.single;
      expect(patch.method, 'PATCH');
      expect(patch.path, '${family.prefix}/memos/$_uid');
      expect(_mask(patch), containsAll(['content']));
      expect(
        _mask(patch).intersection({
          'visibility',
          'pinned',
          'state',
          'location',
          'attachments',
          'relations',
          'create_time',
          'display_time',
          'space',
        }),
        isEmpty,
      );
      expect(f.remote['content'], 'second body');
      expect(f.remote['visibility'], 'PUBLIC');
      expect(f.remote['pinned'], isTrue);
      _record('edit content', family, f.server);
      await f.expectSettled(_uid);
    });

    _everywhere('a change of audience sends the audience alone', (
      family,
    ) async {
      final f = await _synced(family);
      await f.edit(_uid, visibility: 'PUBLIC');

      expect(await f.sync(), isA<MemoSyncSuccess>());

      final patch = f.server.writes.single;
      expect(_mask(patch), contains('visibility'));
      expect(_mask(patch), isNot(contains('content')));
      expect(_mask(patch), isNot(contains('pinned')));
      expect((patch.body as Map)['visibility'], 'PUBLIC');
      expect(f.remote['visibility'], 'PUBLIC');
      expect(f.remote['content'], 'first body');
      _record('change visibility', family, f.server);
      await f.expectSettled(_uid);

      await f.edit(_uid, visibility: 'PROTECTED');
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['visibility'], 'PROTECTED');
      await f.expectSettled(_uid);
    });

    _everywhere('pin and unpin send the pin alone', (family) async {
      final f = await _synced(family);
      await f.service.updateMemo((await f.local(_uid))!, pinned: true);

      expect(await f.sync(), isA<MemoSyncSuccess>());

      final patch = f.server.writes.single;
      expect(_mask(patch).difference({'update_time'}), {'pinned'});
      expect(f.remote['pinned'], isTrue);
      _record('pin', family, f.server);
      await f.expectSettled(_uid);

      await f.service.updateMemo((await f.local(_uid))!, pinned: false);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['pinned'], isFalse);
      _record('unpin', family, f.server);
      await f.expectSettled(_uid);
    });

    _everywhere('archive and unarchive send the state alone', (family) async {
      final f = await _synced(family);
      await f.service.updateMemo((await f.local(_uid))!, state: 'ARCHIVED');

      expect(await f.sync(), isA<MemoSyncSuccess>());

      final patch = f.server.writes.single;
      expect(_mask(patch).difference({'update_time'}), {'state'});
      expect((patch.body as Map)['state'], 'ARCHIVED');
      expect(f.remote['state'], 'ARCHIVED');
      expect((await f.local(_uid))?.state, 'ARCHIVED');
      _record('archive', family, f.server);
      await f.expectSettled(_uid);

      await f.service.updateMemo((await f.local(_uid))!, state: 'NORMAL');
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['state'], 'NORMAL');
      _record('unarchive', family, f.server);
      await f.expectSettled(_uid);
    });

    _everywhere('a new time is written as the create time', (family) async {
      final f = await _synced(family);
      final chosen = DateTime.utc(2025, 5, 4, 3, 2, 1);
      await f.service.adjustMemoTime(
        memo: (await f.local(_uid))!,
        selectedTime: chosen,
      );

      expect(await f.sync(), isA<MemoSyncSuccess>());

      final patch = f.server.writes.single;
      // No release takes `display_time`; 0.31 and later refuse the request.
      expect(_mask(patch), contains('create_time'));
      expect(_mask(patch), isNot(contains('display_time')));
      expect(_mask(patch), isNot(contains('content')));
      expect(DateTime.parse(f.remote['createTime'] as String).toUtc(), chosen);
      _record('adjust time', family, f.server);
      await f.expectSettled(_uid);
      expect((await f.local(_uid))?.createTime.toUtc(), chosen);
    });
  });

  group('delete and restore', () {
    _everywhere('a delete in the app deletes the memo on the server', (
      family,
    ) async {
      final f = await _synced(family);
      await f.deleteInApp(_uid);

      expect(await f.sync(), isA<MemoSyncSuccess>());

      final delete = f.server.writes.single;
      expect(delete.method, 'DELETE');
      expect(delete.path, '${family.prefix}/memos/$_uid');
      expect(f.server.memos.containsKey(_uid), isFalse);
      expect(await f.local(_uid), isNull);
      expect(await f.tasksOf(_uid), isEmpty);
      _record('delete', family, f.server);
    });

    _everywhere('a memo restored from the recycle bin is on the server again', (
      family,
    ) async {
      final f = await _synced(family, visibility: 'PROTECTED');
      await f.deleteInApp(_uid);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.server.memos.containsKey(_uid), isFalse);
      f.server.requests.clear();

      final outcome = await f.timeline.restoreRecycleBinItem(
        await f.recycleItem(_uid),
      );
      expect(outcome.restored, isTrue);
      expect(await f.sync(), isA<MemoSyncSuccess>());

      expect(f.remote['content'], 'first body');
      expect(f.remote['visibility'], 'PROTECTED');
      expect(await f.recycledMemos(), isEmpty);
      _record('restore from recycle bin', family, f.server);
      await f.expectSettled(_uid);
    });

    _everywhere('a memo the server deleted goes to the recycle bin, and the '
        'user restores it', (family) async {
      final f = await _synced(family);
      f.server.deleteOnServer(_uid);

      expect(await f.sync(), isA<MemoSyncSuccess>());

      expect(await f.local(_uid), isNull);
      final recycled = await f.recycled(_uid);
      expect(recycled?['origin'], 'remote_delete');
      expect(f.server.writes, isEmpty);

      final outcome = await f.timeline.restoreRecycleBinItem(
        await f.recycleItem(_uid),
      );
      expect(outcome.restored, isTrue);
      expect(await f.sync(), isA<MemoSyncSuccess>());

      expect(f.remote['content'], 'first body');
      expect(await f.recycledMemos(), isEmpty);
      _record('restore a remote delete', family, f.server);
      await f.expectSettled(_uid);
    });

    _everywhere('an earlier version is restored through the queue', (
      family,
    ) async {
      final f = await _synced(family);
      await f.edit(_uid, content: 'second body', visibility: 'PUBLIC');
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['content'], 'second body');
      f.server.requests.clear();

      await f.timeline.restoreMemoVersion(await f.oldestVersion(_uid));
      expect((await f.local(_uid))?.content, 'first body');
      expect(await f.sync(), isA<MemoSyncSuccess>());

      expect(f.remote['content'], 'first body');
      expect(f.remote['visibility'], 'PRIVATE');
      _record('restore a version', family, f.server);
      await f.expectSettled(_uid);
    });
  });

  group('what the phase leaves switched off', () {
    _everywhere('a text edit leaves the attachments, the location and the '
        'relations of the memo as the server has them', (family) async {
      final f = await FamilySyncFixture.start(family);
      final location = {
        'placeholder': 'Taipei',
        'latitude': 25.03,
        'longitude': 121.56,
      };
      final relations = [
        {
          'memo': {'name': 'memos/$_uid'},
          'relatedMemo': {'name': 'memos/$_witness'},
          'type': 'REFERENCE',
        },
      ];
      f.server.addMemo(_uid, content: 'first body')
        ..['location'] = location
        ..['relations'] = relations;
      f.server.addMemo(_witness, content: 'witness');
      f.server.addAttachment('attachments/att1', memo: _uid);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect((await f.local(_uid))?.attachments, hasLength(1));
      expect((await f.local(_uid))?.location?.placeholder, 'Taipei');
      f.server.requests.clear();

      await f.edit(_uid, content: 'second body');
      expect(await f.sync(), isA<MemoSyncSuccess>());

      final patch = f.server.writes.single;
      expect(patch.path, '${family.prefix}/memos/$_uid');
      expect(
        _mask(patch).intersection({'attachments', 'location', 'relations'}),
        isEmpty,
      );
      final sent = (patch.body as Map).keys.toSet();
      expect(
        sent.intersection({
          'attachments',
          'resources',
          'location',
          'relations',
        }),
        isEmpty,
      );
      expect(f.remote['content'], 'second body');
      expect(f.remote['location'], location);
      expect(f.remote['relations'], relations);
      expect(f.server.attachments['attachments/att1']?['memo'], _uid);
      _record(
        'edit a memo with attachment, location, relation',
        family,
        f.server,
      );

      // Read again from the server: nothing of them changed on the device.
      await f.expectSettled(_uid);
      final local = (await f.local(_uid))!;
      expect(local.content, 'second body');
      expect(local.attachments.single.name, 'attachments/att1');
      expect(local.location?.placeholder, 'Taipei');
    });

    _everywhere(
      'restoring a version of a memo with files leaves the files and the '
      'location as they are',
      (family) async {
        final f = await FamilySyncFixture.start(family);
        final location = {
          'placeholder': 'Taipei',
          'latitude': 25.03,
          'longitude': 121.56,
        };
        f.server.addMemo(_uid, content: 'first body')['location'] = location;
        f.server.addMemo(_witness, content: 'witness');
        f.server.addAttachment('attachments/att1', memo: _uid);
        expect(await f.sync(), isA<MemoSyncSuccess>());
        await f.edit(_uid, content: 'second body');
        expect(await f.sync(), isA<MemoSyncSuccess>());
        f.server.requests.clear();

        await f.timeline.restoreMemoVersion(await f.oldestVersion(_uid));
        expect(await f.sync(), isA<MemoSyncSuccess>());

        expect(f.remote['content'], 'first body');
        expect(f.remote['location'], location);
        expect(f.server.attachments['attachments/att1']?['memo'], _uid);
        for (final write in f.server.writes) {
          expect(write.path, '${family.prefix}/memos/$_uid');
          expect(
            _mask(write).intersection({'attachments', 'location'}),
            isEmpty,
          );
        }
        _record('restore a version of a memo with files', family, f.server);
        await f.expectSettled(_uid);
        expect((await f.local(_uid))?.attachments, hasLength(1));
        expect((await f.local(_uid))?.location?.placeholder, 'Taipei');
      },
      // Where attachment and location writes are switched off: the calendar
      // releases on every platform.
      families: _released.where((family) => family.calendar).toList(),
    );

    _everywhere(
      'a save that needs an attachment or a relation is refused before '
      'anything is stored',
      (family) async {
        final f = await _synced(family);
        final draft = (await f.local(_uid))!;

        Future<void> save({bool attachments = false, bool relations = false}) =>
            f.service.saveEditedMemo(
              existing: draft,
              uid: _uid,
              content: 'second body',
              visibility: draft.visibility,
              pinned: draft.pinned,
              state: draft.state,
              createTime: draft.createTime,
              now: DateTime.utc(2026, 12, 1, 9),
              tags: const [],
              attachments: const [],
              location: null,
              locationChanged: false,
              relationCount: 0,
              hasPrimaryChanges: true,
              attachmentsToDelete: const [],
              includeRelations: relations,
              relations: const [],
              shouldSyncAttachments: attachments,
              hasPendingAttachments: false,
              pendingAttachments: const [],
            );

        await expectLater(
          save(attachments: true),
          throwsA(
            isA<MemoWriteNotAvailableError>().having(
              (e) => e.write,
              'write',
              MemoWriteNotAvailable.attachments,
            ),
          ),
        );
        await expectLater(
          save(relations: true),
          throwsA(
            isA<MemoWriteNotAvailableError>().having(
              (e) => e.write,
              'write',
              MemoWriteNotAvailable.relations,
            ),
          ),
        );
        expect((await f.local(_uid))?.content, 'first body');
        expect(await f.tasksOf(_uid), isEmpty);
        expect(await f.syncStateOf(_uid), 0);
      },
      families: _released.where((family) => family.calendar).toList(),
    );

    _everywhere(
      'an entry with files stays in the recycle bin, untouched',
      (family) async {
        final f = await FamilySyncFixture.start(family);
        f.server.addMemo(_uid, content: 'first body');
        f.server.addMemo(_witness, content: 'witness');
        f.server.addAttachment('attachments/att1', memo: _uid);
        expect(await f.sync(), isA<MemoSyncSuccess>());
        f.server.deleteOnServer(_uid);
        expect(await f.sync(), isA<MemoSyncSuccess>());
        final item = await f.recycleItem(_uid);
        f.server.requests.clear();

        await expectLater(
          f.timeline.restoreRecycleBinItem(item),
          throwsA(
            isA<MemoWriteNotAvailableError>().having(
              (e) => e.write,
              'write',
              MemoWriteNotAvailable.attachments,
            ),
          ),
        );

        expect(await f.local(_uid), isNull);
        expect(await f.recycledMemos(), hasLength(1));
        expect(await f.tasksOf(_uid), isEmpty);
        expect(await f.sync(), isA<MemoSyncSuccess>());
        expect(f.server.writes, isEmpty);
      },
      families: _released.where((family) => family.calendar).toList(),
    );
  });

  group('the queue', () {
    _everywhere('a memo stays unsynced while an update of it is queued', (
      family,
    ) async {
      final f = await _synced(family);
      await f.edit(_uid, content: 'second body');
      await f.service.updateMemo((await f.local(_uid))!, pinned: true);
      expect(await f.tasksOf(_uid), hasLength(2));
      // The server takes the text and then stops answering.
      var patches = 0;
      f.server.intercept = (request) async {
        if (request.method != 'PATCH' || ++patches == 1) return false;
        request.response.statusCode = 503;
        await request.response.close();
        return true;
      };

      await f.sync();

      expect(f.remote['content'], 'second body');
      expect(f.remote['pinned'], isFalse);
      expect(await f.tasksOf(_uid), hasLength(1));
      expect(
        await f.syncStateOf(_uid),
        isNot(0),
        reason: 'the pin is still owed to the server',
      );
      expect((await f.local(_uid))?.pinned, isTrue);

      // The pull of that sync did not take the pin back, and the next sync
      // sends it.
      f.server.intercept = null;
      f.now = f.now.add(const Duration(hours: 1));
      await Future<void>.delayed(Duration.zero);
      await f.db.retryOutboxErrors(memoUid: _uid);
      await _retryNow(f.db, _uid);
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.remote['pinned'], isTrue);
      await f.expectSettled(_uid);
    });

    _everywhere('two edits made offline reach the server in order', (
      family,
    ) async {
      final f = await _synced(family);
      await f.edit(_uid, content: 'second body');
      await f.edit(_uid, content: 'third body', visibility: 'PUBLIC');

      expect(await f.sync(), isA<MemoSyncSuccess>());

      expect(f.remote['content'], 'third body');
      expect(f.remote['visibility'], 'PUBLIC');
      expect(
        [
          for (final write in f.server.writes)
            if ((write.body as Map).containsKey('content'))
              (write.body as Map)['content'],
        ].last,
        'third body',
      );
      _record('two offline edits', family, f.server);
      await f.expectSettled(_uid);
    });

    _everywhere('an edit of the text does not undo the audience another '
        'device set meanwhile', (family) async {
      final f = await _synced(family);
      await f.edit(_uid, content: 'edited on this device');
      // Another device publishes the memo and pins it.
      f.remote['visibility'] = 'PUBLIC';
      f.remote['pinned'] = true;

      if (keepsGuardedMemoQueueRules(family.server)) {
        // The guarded rules read the audience first, and hold text that
        // was written for another audience than the memo has now.
        expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
        expect(f.server.writes, isEmpty);
        expect(
          (await f.tasksOf(_uid)).single['failure_code'],
          'remote_memo_visibility_conflict',
        );
        expect(f.remote['content'], 'first body');
        expect((await f.local(_uid))?.content, 'edited on this device');
        return;
      }
      expect(await f.sync(), isA<MemoSyncSuccess>());

      expect(f.remote['content'], 'edited on this device');
      expect(f.remote['visibility'], 'PUBLIC');
      expect(f.remote['pinned'], isTrue);
      _record(
        'edit while another device changed other fields',
        family,
        f.server,
      );
      await f.expectSettled(_uid);
      final local = (await f.local(_uid))!;
      expect(local.visibility, 'PUBLIC');
      expect(local.pinned, isTrue);
      expect(local.content, 'edited on this device');
    });

    _everywhere('the later of two edits of the text wins, on the server and '
        'on the device', (family) async {
      final f = await _synced(family);
      await f.edit(_uid, content: 'edited on this device');
      f.remote['content'] = 'edited on the other device';

      expect(await f.sync(), isA<MemoSyncSuccess>());

      // No release checks what a write replaces: the write that arrives
      // last is the memo.
      expect(f.remote['content'], 'edited on this device');
      await f.expectSettled(_uid);
      expect((await f.local(_uid))?.content, 'edited on this device');
    });

    _everywhere('an edit of a memo the server deleted meanwhile is kept for '
        'the user', (family) async {
      final f = await _synced(family);
      await f.edit(_uid, content: 'edited on this device');
      f.server.deleteOnServer(_uid);

      await f.sync();

      final task = (await f.tasksOf(_uid)).single;
      expect(task['state'], AppDatabase.outboxStateQuarantined);
      expect(task['failure_code'], 'remote_missing_memo');
      expect((await f.local(_uid))?.content, 'edited on this device');
      expect(await f.syncStateOf(_uid), isNot(0));
      expect(f.server.memos.containsKey(_uid), isFalse);
      // The memo is not taken away while its edit waits for the user.
      f.server.requests.clear();
      expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
      expect(f.server.writes, isEmpty);
      expect((await f.local(_uid))?.content, 'edited on this device');
      expect(await f.recycledMemos(), isEmpty);
    });

    _everywhere('an edit queued before the app was closed is sent once', (
      family,
    ) async {
      final f = await _synced(family);
      await f.edit(_uid, content: 'second body');
      await f.restart();

      expect(await f.sync(), isA<MemoSyncSuccess>());

      expect(f.server.writes, hasLength(1));
      expect(f.remote['content'], 'second body');
      await f.expectSettled(_uid);
    });

    _everywhere('a create the app was closed in the middle of is not sent '
        'twice', (family) async {
      final f = await FamilySyncFixture.start(family);
      f.server.addMemo(_witness, content: 'witness');
      await f.create(_uid, 'a new note', visibility: 'PUBLIC');
      // The request left and its answer never came back: the task is still
      // marked as running, and the server has the memo.
      final task = (await f.tasksOf(_uid)).single;
      await f.db.claimOutboxTaskById(
        task['id'] as int,
        nowMs: DateTime.now().toUtc().millisecondsSinceEpoch,
      );
      f.server.addMemo(_uid, content: 'a new note', visibility: 'PUBLIC');
      await f.restart();

      expect(await f.sync(), isA<MemoSyncSuccess>());

      expect(
        f.server.memos.values.where((memo) => memo['content'] == 'a new note'),
        hasLength(1),
      );
      expect(f.server.writes.where((r) => r.method == 'POST'), hasLength(1));
      await f.expectSettled(_uid);
      expect((await f.local(_uid))?.content, 'a new note');
    });

    _everywhere('the user retries a refused task, or removes it', (
      family,
    ) async {
      final f = await _synced(family);
      await f.edit(_uid, content: 'second body');
      f.server.intercept = (request) async {
        if (request.method != 'PATCH') return false;
        request.response
          ..statusCode = 400
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'code': 3, 'message': 'refused for now'}));
        await request.response.close();
        return true;
      };
      await f.sync();
      expect(
        (await f.tasksOf(_uid)).single['state'],
        AppDatabase.outboxStateQuarantined,
      );
      f.server.intercept = null;
      f.server.requests.clear();

      final controller = f.container.read(syncQueueControllerProvider);
      final item = (await f.container.read(
        syncQueueAttentionItemsProvider.future,
      )).single;
      await controller.retryItem(item);
      expect(await f.sync(), isA<MemoSyncSuccess>());

      expect(f.remote['content'], 'second body');
      await f.expectSettled(_uid);

      // Removing a refused task instead leaves the server as it is.
      await f.edit(_uid, content: 'third body');
      f.server.intercept = (request) async {
        if (request.method != 'PATCH') return false;
        request.response.statusCode = 400;
        await request.response.close();
        return true;
      };
      await f.sync();
      f.server.intercept = null;
      final refused = (await f.container.read(
        syncQueueAttentionItemsProvider.future,
      )).single;
      await controller.deleteItem(refused);
      expect(await f.tasksOf(_uid), isEmpty);
      f.server.requests.clear();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(f.server.writes, isEmpty);
      expect(f.remote['content'], 'second body');
    });
  });

  // Before text writes were released there, a build queued an edit as a
  // snapshot of the memo: its text with the audience the device had then.
  // Such a task may still be queued after the update. Its audience is not
  // something the user chose to change, and is never written from it.
  group('an edit a build before the release queued', () {
    const formerly = <(MemosFamily, List<TargetPlatform>)>[
      (
        MemosFamily(MemoApiVersion.v031, '0.31.0'),
        [TargetPlatform.android, TargetPlatform.windows],
      ),
      (
        MemosFamily(MemoApiVersion.v2610, '26.10.0'),
        [TargetPlatform.android, TargetPlatform.windows],
      ),
      (
        MemosFamily(MemoApiVersion.v26113, '26.11.3'),
        [TargetPlatform.android, TargetPlatform.windows],
      ),
    ];
    for (final (family, platforms) in formerly) {
      for (final platform in platforms) {
        final where = '[$family, ${platform.name}]';

        Future<FamilySyncFixture> queued() async {
          debugDefaultTargetPlatformOverride = platform;
          final f = await _synced(family);
          final row = (await f.db.getMemoByUid(_uid))!;
          await f.db.upsertMemo(
            uid: _uid,
            content: 'body of the earlier build',
            visibility: 'PRIVATE',
            pinned: false,
            state: 'NORMAL',
            createTimeSec: row['create_time'] as int,
            updateTimeSec: row['update_time'] as int,
            tags: const [],
            attachments: const [],
            location: null,
            syncState: 1,
          );
          await f.db.enqueueOutbox(
            type: 'update_memo',
            payload: {
              'uid': _uid,
              'content': 'body of the earlier build',
              'visibility': 'PRIVATE',
            },
          );
          return f;
        }

        test('its text is sent, its audience is not $where', () async {
          final f = await queued();

          expect(await f.sync(), isA<MemoSyncSuccess>());

          final patch = f.server.writes.single;
          expect(patch.method, 'PATCH');
          expect(_mask(patch), contains('content'));
          expect(_mask(patch), isNot(contains('visibility')));
          expect((patch.body as Map).keys, isNot(contains('visibility')));
          expect(f.remote['content'], 'body of the earlier build');
          expect(f.remote['visibility'], 'PRIVATE');
          expect(await f.tasksOf(_uid), isEmpty);
          expect((await f.db.getMemoByUid(_uid))!['sync_state'], 0);
        });

        test(
          'it is held when another device changed the audience since $where',
          () async {
            final f = await queued();
            f.remote['visibility'] = 'PUBLIC';

            expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());

            // Nothing is written: the snapshot cannot say which audience
            // the text was meant for.
            expect(f.server.writes, isEmpty);
            expect(f.remote['visibility'], 'PUBLIC');
            expect(f.remote['content'], 'first body');
            final held = (await f.tasksOf(_uid)).single;
            expect(held['failure_code'], 'remote_memo_visibility_conflict');
            expect(jsonDecode(held['payload'] as String), {
              'uid': _uid,
              'content': 'body of the earlier build',
              'visibility': 'PRIVATE',
            });
            expect((await f.local(_uid))?.content, 'body of the earlier build');
            // A later edit in this build does not take the held task's
            // place, and names only what the user changed.
            await f.edit(_uid, content: 'edited after the update');
            f.server.requests.clear();
            await f.sync();
            for (final write in f.server.writes) {
              expect(_mask(write), isNot(contains('visibility')));
            }
            expect(f.remote['visibility'], 'PUBLIC');
            expect(
              (await f.tasksOf(_uid)).map((task) => task['id']),
              contains(held['id']),
            );
          },
        );
      }
    }
  });

  group('a memo in a Space the user may no longer write', () {
    for (final refusal in const ['not_member', 'not_writable']) {
      _everywhere(
        'the edit is kept for review and later syncs go on ($refusal)',
        (family) async {
          final f = await _synced(family);
          f.server.addMemo('other', content: 'another memo');
          expect(await f.sync(), isA<MemoSyncSuccess>());
          f.remote['space'] = 'spaces/team';
          f.server.spaceWrites = refusal;
          await f.edit(_uid, content: 'edited on this device');
          f.server.requests.clear();

          await f.sync();

          final task = (await f.tasksOf(_uid)).single;
          expect(task['state'], AppDatabase.outboxStateQuarantined);
          if (keepsGuardedMemoQueueRules(family.server)) {
            // The guarded rules read the memo first and send nothing to a
            // memo that is in a Space.
            expect(task['failure_code'], 'remote_memo_visibility_conflict');
            expect(f.server.writes, isEmpty);
          } else {
            expect(
              task['failure_code'],
              AppDatabase.outboxFailureSpaceWriteDenied,
            );
            expect(
              f.server.writes.where((r) => r.method == 'PATCH'),
              hasLength(1),
            );
          }
          expect((await f.local(_uid))?.content, 'edited on this device');
          expect(await f.syncStateOf(_uid), isNot(0));
          expect(f.remote['content'], 'first body');

          // The refused edit is not sent again, and a memo the server
          // deleted meanwhile still goes to the recycle bin.
          f.server.deleteOnServer('other');
          f.server.requests.clear();
          expect(await f.sync(), isA<MemoSyncSuccessWithAttention>());
          expect(f.server.writes, isEmpty);
          expect(await f.local('other'), isNull);
          expect((await f.recycled('other'))?['origin'], 'remote_delete');
          expect((await f.local(_uid))?.content, 'edited on this device');
          expect((await f.tasksOf(_uid)).single['id'], task['id']);
        },
        families: _released,
      );
    }
  });
}

/// Makes the tasks of [uid] that wait for a retry time runnable now.
Future<void> _retryNow(AppDatabase db, String uid) async {
  final sqlite = await db.db;
  await sqlite.update('outbox', {'retry_at': 0}, where: 'state = 2');
}
