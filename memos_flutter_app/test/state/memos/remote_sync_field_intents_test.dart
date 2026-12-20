import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/attachments/attachment_preprocessor.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/logs/sync_queue_progress_tracker.dart';
import 'package:memos_flutter_app/data/logs/sync_status_tracker.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/models/memo_location.dart';
import 'package:memos_flutter_app/data/repositories/image_bed_settings_repository.dart';
import 'package:memos_flutter_app/state/memos/memo_mutation_service.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/system/database_provider.dart';

import '../../test_support.dart';

/// Phase 2a: every queued `update_memo` sends exactly its intended fields.
/// These tests observe the HTTP requests the sync worker actually sends.

const _here = MemoLocation(placeholder: 'here', latitude: 1, longitude: 2);

/// Families whose queued memo writes are sent today.
const _writable = <({MemoApiVersion api, String server})>[
  (api: MemoApiVersion.v025, server: '0.25.0'),
  (api: MemoApiVersion.v030, server: '0.30.0'),
  (api: MemoApiVersion.v031, server: '0.31.0'),
];

/// The calendar releases: a pilot that held every queued edit of a synced
/// memo once, and sends them like 0.30 now.
const _calendar = <({MemoApiVersion api, String server})>[
  (api: MemoApiVersion.v2610, server: '26.10.0'),
  (api: MemoApiVersion.v26113, server: '26.11.1'),
  (api: MemoApiVersion.v26113, server: '26.11.2'),
  (api: MemoApiVersion.v26113, server: '26.11.3'),
];

/// Families without the v0.31 guarded-write pilot.
const _unguarded = <({MemoApiVersion api, String server})>[
  (api: MemoApiVersion.v025, server: '0.25.0'),
  (api: MemoApiVersion.v030, server: '0.30.0'),
];

Set<String> _maskOf(_Patch patch) => patch.mask.split(',').toSet();

Set<String> _primary(Set<String> mask) => {...mask}..remove('update_time');

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  // Desktop: the Android-only location pause of the v0.31 pilot is off.
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final v in _unguarded) {
    test('${v.server}: text edit does not resend an audience changed '
        'on another device', () async {
      final f = await _Fixture.start(v.api, v.server);
      f.remote['note']!['visibility'] = 'PUBLIC'; // another device
      await f.editBody('note', 'new body');
      await f.sync();
      expect(f.patches, hasLength(1));
      final patch = f.patches.single;
      expect(_primary(_maskOf(patch)), {'content'});
      expect(patch.body.keys.toSet(), {'name', 'content', 'updateTime'});
      expect(f.remote['note']!['visibility'], 'PUBLIC');
      expect(f.remote['note']!['pinned'], false);
      expect(f.remote['note']!['content'], 'new body');
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
    });
  }

  for (final v in _writable) {
    test('${v.server}: editor text edit sends content only', () async {
      final f = await _Fixture.start(v.api, v.server);
      await f.editBody('note', 'new body');
      await f.sync();
      final patch = f.patches.single;
      expect(_primary(_maskOf(patch)), {'content'});
      expect(patch.body, isNot(contains('visibility')));
      expect(patch.body, isNot(contains('pinned')));
      expect(patch.body, isNot(contains('location')));
    });

    test('${v.server}: inline text edit sends content only', () async {
      final f = await _Fixture.start(v.api, v.server);
      await f.service.updateMemoContent(await f.local('note'), 'inline body');
      await f.sync();
      final patch = f.patches.single;
      expect(_primary(_maskOf(patch)), {'content'});
      expect(patch.body, isNot(contains('visibility')));
      expect(patch.body, isNot(contains('pinned')));
    });

    test('${v.server}: task toggle sends content only', () async {
      final f = await _Fixture.start(v.api, v.server, content: '- [ ] a');
      await f.service.updateMemoContentForTaskToggle(
        memo: await f.local('note'),
        content: '- [x] a',
        updateTime: DateTime.utc(2026, 11),
        tags: const [],
      );
      await f.sync();
      final patch = f.patches.single;
      expect(_primary(_maskOf(patch)), {'content'});
      expect(patch.body, isNot(contains('visibility')));
      expect(patch.body, isNot(contains('pinned')));
    });

    test('${v.server}: pin toggle sends pinned only', () async {
      final f = await _Fixture.start(v.api, v.server);
      await f.service.updateMemo(await f.local('note'), pinned: true);
      await f.sync();
      final patch = f.patches.single;
      expect(_primary(_maskOf(patch)), {'pinned'});
      expect(patch.body, isNot(contains('content')));
      expect(patch.body, isNot(contains('visibility')));
      expect(f.remote['note']!['pinned'], true);
    });

    test('${v.server}: two offline edits of different fields '
        'send disjoint masks', () async {
      final f = await _Fixture.start(v.api, v.server);
      await f.editBody('note', 'new body');
      await f.service.updateMemo(await f.local('note'), pinned: true);
      await f.sync();
      expect(f.patches, hasLength(2));
      expect(_primary(_maskOf(f.patches[0])), {'content'});
      expect(_primary(_maskOf(f.patches[1])), {'pinned'});
      expect(f.patches[0].body, isNot(contains('pinned')));
      expect(f.patches[1].body, isNot(contains('content')));
      expect(f.remote['note']!['content'], 'new body');
      expect(f.remote['note']!['pinned'], true);
      expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
    });

    test(
      '${v.server}: location clear is sent, untouched location is not',
      () async {
        final f = await _Fixture.start(v.api, v.server, location: _here);
        await f.editBody('note', 'new body');
        await f.sync();
        expect(_maskOf(f.patches.single), isNot(contains('location')));
        expect(f.patches.single.body, isNot(contains('location')));
        expect(f.remote['note']!['location'], _here.toJson());

        await f.editBody(
          'note',
          'new body',
          locationChanged: true,
          location: null,
        );
        await f.sync();
        expect(f.patches, hasLength(2));
        final clear = f.patches.last;
        expect(_primary(_maskOf(clear)), {'location'});
        expect(clear.body, containsPair('location', null));
        expect(clear.body, isNot(contains('content')));
        expect(f.remote['note'], isNot(contains('location')));
      },
    );

    test('${v.server}: fields edited while the request is in flight '
        'stay pending and are sent afterwards', () async {
      final f = await _Fixture.start(v.api, v.server);
      await f.editBody('note', 'first body');
      Object? syncStateAfterFirstAck;
      f.onPatch = (patch) async {
        if (patch.body['content'] == 'first body') {
          final memo = await f.local('note');
          await f.service.updateMemoContent(memo, 'second body');
          await f.service.updateMemo(await f.local('note'), pinned: true);
        } else if (patch.body['content'] == 'second body') {
          syncStateAfterFirstAck = (await f.db.getMemoByUid(
            'note',
          ))!['sync_state'];
        }
      };
      await f.sync();
      expect(f.patches.map((p) => _primary(_maskOf(p))), [
        {'content'},
        {'content'},
        {'pinned'},
      ]);
      // The first ACK did not mark the re-edited body as synced.
      expect(syncStateAfterFirstAck, isNot(0));
      expect(f.remote['note']!['content'], 'second body');
      expect(f.remote['note']!['pinned'], true);
      final local = (await f.db.getMemoByUid('note'))!;
      expect(local['content'], 'second body');
      expect(local['pinned'], 1);
      expect(local['sync_state'], 0);
    });

    test('${v.server}: retry after a lost response resends the same '
        'narrow mask', () async {
      final f = await _Fixture.start(v.api, v.server);
      await f.editBody('note', 'new body');
      f.loseNextPatchResponse = true;
      await f.sync();
      expect(f.patches, hasLength(1));
      expect(f.remote['note']!['content'], 'new body'); // server applied it
      if (v.api != MemoApiVersion.v031) {
        f.remote['note']!['visibility'] = 'PROTECTED'; // another device
      }
      await f.makeRetryRunnable();
      await f.sync();
      expect(f.patches, hasLength(2));
      expect(_primary(_maskOf(f.patches[1])), {'content'});
      expect(f.patches[1].body, isNot(contains('visibility')));
      expect(
        f.remote['note']!['visibility'],
        v.api == MemoApiVersion.v031 ? 'PRIVATE' : 'PROTECTED',
      );
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
    });

    test('${v.server}: retry after partial progress does not resend '
        'acknowledged fields', () async {
      final f = await _Fixture.start(v.api, v.server);
      f.addRemote('other', 'other body');
      await f.editBody(
        'note',
        'new body',
        relations: const [
          {
            'relatedMemo': {'name': 'memos/other'},
            'type': 'REFERENCE',
          },
        ],
      );
      f.failRelationsOnce = true;
      await f.sync();
      expect(f.patches, hasLength(1));
      expect(f.relationWrites, 1);
      await f.makeRetryRunnable();
      await f.sync();
      expect(f.patches, hasLength(1), reason: 'body must not be resent');
      expect(f.relationWrites, 2);
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
    });
  }

  for (final v in _calendar) {
    test('${v.server}: queued edit of a synced memo is sent, and names only '
        'the field it changes', () async {
      final f = await _Fixture.start(v.api, v.server);
      await f.service.updateMemo(await f.local('note'), pinned: true);
      final queued = await f.db.listOutboxByMemoUid('note');
      expect(queued, hasLength(1));
      final payload = jsonDecode(queued.single['payload'] as String) as Map;
      expect(payload['pinned'], true);
      expect(payload, isNot(contains('content')));

      await f.sync();

      final patch = f.patches.single;
      expect(_primary(_maskOf(patch)), {'pinned'});
      expect(patch.body, isNot(contains('content')));
      expect(patch.body, isNot(contains('visibility')));
      expect(f.remote['note']!['pinned'], true);
      expect(f.remote['note']!['content'], 'seed body');
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
    });

    test('${v.server}: text edit does not resend an audience changed on '
        'another device', () async {
      final f = await _Fixture.start(v.api, v.server);
      f.remote['note']!['visibility'] = 'PUBLIC'; // another device
      await f.editBody('note', 'new body');
      await f.sync();
      final patch = f.patches.single;
      expect(_primary(_maskOf(patch)), {'content'});
      expect(f.remote['note']!['visibility'], 'PUBLIC');
      expect(f.remote['note']!['content'], 'new body');
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
    });
  }

  group('payloads queued before intents were recorded', () {
    for (final v in _unguarded) {
      test(
        '${v.server}: full snapshot keeps sending what it carries',
        () async {
          final f = await _Fixture.start(v.api, v.server);
          await f.queueRaw({
            'uid': 'note',
            'content': 'legacy body',
            'visibility': 'PROTECTED',
            'pinned': true,
          });
          await f.sync();
          final patch = f.patches.single;
          expect(_maskOf(patch), {'content', 'visibility', 'pinned'});
          expect(f.remote['note']!['content'], 'legacy body');
          expect(f.remote['note']!['visibility'], 'PROTECTED');
          expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
        },
      );

      // The build before intents wrote these flags and sent every value
      // anyway. A later task of that build may rely on it, so it stays so.
      test('${v.server}: flagged editor payload of the previous build is sent '
          'whole', () async {
        final f = await _Fixture.start(v.api, v.server);
        f.remote['note']!['visibility'] = 'PUBLIC';
        await f.queueRaw({
          'uid': 'note',
          'content': 'flagged body',
          'content_changed': true,
          'visibility': 'PRIVATE',
          'visibility_changed': false,
          'pinned': false,
          'pinned_changed': false,
          'update_time': 1790000000,
        });
        await f.sync();
        expect(_primary(_maskOf(f.patches.single)), {
          'content',
          'visibility',
          'pinned',
        });
        expect(f.remote['note']!['visibility'], 'PRIVATE');
      });

      test(
        '${v.server}: flagged payload of this build sends only flagged fields',
        () async {
          final f = await _Fixture.start(v.api, v.server);
          f.remote['note']!['visibility'] = 'PUBLIC';
          await f.queueRaw({
            'uid': 'note',
            'intent_format': 1,
            'content': 'flagged body',
            'content_changed': true,
            'visibility': 'PRIVATE',
            'visibility_changed': false,
            'pinned': false,
            'pinned_changed': false,
            'update_time': 1790000000,
          });
          await f.sync();
          expect(_primary(_maskOf(f.patches.single)), {'content'});
          expect(f.remote['note']!['visibility'], 'PUBLIC');
        },
      );

      test('${v.server}: metadata-only payloads keep their fields', () async {
        final f = await _Fixture.start(v.api, v.server);
        await f.queueRaw({'uid': 'note', 'pinned': true, 'update_time': 1});
        await f.queueRaw({'uid': 'note', 'state': 'ARCHIVED'});
        await f.sync();
        expect(f.patches, hasLength(2));
        expect(_primary(_maskOf(f.patches[0])), {'pinned'});
        expect(
          _maskOf(f.patches[1]).intersection({'state', 'row_status'}),
          hasLength(1),
        );
        expect(f.patches[1].body, isNot(contains('pinned')));
        expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      });

      test('${v.server}: snapshot without any field to write is not dropped '
          'and sends nothing', () async {
        final f = await _Fixture.start(v.api, v.server);
        await f.queueRaw({
          'uid': 'note',
          'intent_format': 1,
          'content': 'seed body',
          'content_changed': false,
          'visibility': 'PRIVATE',
          'visibility_changed': false,
          'update_time': 1790000000,
        });
        await f.sync();
        expect(f.patches, isEmpty);
        expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
        expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
      });
    }
  });

  group('enqueue sites record intents against the pre-edit state', () {
    test('an editor save that changes nothing queues nothing', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.editBody('note', 'seed body');
      expect(await f.db.listOutboxByMemoUid('note'), isEmpty);
      expect((await f.db.getMemoByUid('note'))!['sync_state'], 0);
    });

    test('an audience change is recorded as the only intent', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.editBody('note', 'seed body', visibility: 'PUBLIC');
      await f.sync();
      expect(_primary(_maskOf(f.patches.single)), {'visibility'});
      expect(f.patches.single.body, isNot(contains('content')));
    });

    test(
      'replacing nothing but attachments does not resend the body',
      () async {
        final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
        final rows = await f.queueInlineShareAppend();
        final payload = jsonDecode(rows.single['payload'] as String) as Map;
        expect(payload['content_changed'], false);
        expect(payload['visibility_changed'], false);
        expect(payload, isNot(contains('pinned')));
      },
    );
  });
}

typedef _Patch = ({String path, String mask, Map<String, dynamic> body});

class _Fixture {
  _Fixture(this.server, this.db, this.serverVersion);

  final HttpServer server;
  final AppDatabase db;
  final String serverVersion;
  final remote = <String, Map<String, Object?>>{};
  final patches = <_Patch>[];
  int relationWrites = 0;
  bool failRelationsOnce = false;
  bool loseNextPatchResponse = false;
  Future<void> Function(_Patch patch)? onPatch;
  late final ProviderContainer container;
  late final RemoteSyncController controller;

  MemoMutationService get service =>
      container.read(memoMutationServiceProvider);

  static Future<_Fixture> start(
    MemoApiVersion version,
    String serverVersion, {
    String content = 'seed body',
    MemoLocation? location,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final name = uniqueDbName('field_intents');
    final db = AppDatabase(dbName: name);
    final f = _Fixture(server, db, serverVersion);
    f.addRemote('note', content);
    if (location != null) f.remote['note']!['location'] = location.toJson();
    await db.upsertMemo(
      uid: 'note',
      content: content,
      visibility: 'PRIVATE',
      pinned: false,
      state: 'NORMAL',
      createTimeSec: 1773424800,
      updateTimeSec: 1773424800,
      tags: const [],
      attachments: const [],
      location: location,
      relationCount: 0,
      syncState: 0,
    );
    server.listen(f.handle);
    f.container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    f.controller = RemoteSyncController(
      db: db,
      api: MemoApiFacade.authenticated(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        personalAccessToken: 'fixture-only',
        version: version,
        serverVersion: serverVersion,
      ),
      currentUserName: 'users/1',
      syncStatusTracker: SyncStatusTracker(),
      syncQueueProgressTracker: SyncQueueProgressTracker(),
      imageBedRepository: ImageBedSettingsRepository(
        const FlutterSecureStorage(),
        accountKey: 'fixture',
      ),
      attachmentPreprocessor: _NoAttachmentWork(),
    );
    addTearDown(() async {
      f.controller.dispose();
      f.container.dispose();
      await server.close(force: true);
      await db.close();
      await deleteTestDatabase(name);
    });
    return f;
  }

  void addRemote(String uid, String content) {
    remote[uid] = {
      'name': 'memos/$uid',
      'uid': uid,
      'content': content,
      'creator': 'users/1',
      'visibility': 'PRIVATE',
      'pinned': false,
      'state': 'NORMAL',
      'createTime': '2026-03-13T18:00:00Z',
      'updateTime': '2026-03-13T18:00:00Z',
      'displayTime': '2026-03-13T18:00:00Z',
    };
  }

  Future<LocalMemo> local(String uid) async =>
      LocalMemo.fromDb((await db.getMemoByUid(uid))!);

  Future<void> sync() =>
      HttpOverrides.runWithHttpOverrides(controller.syncNow, _RealHttp());

  Future<void> editBody(
    String uid,
    String content, {
    String? visibility,
    bool locationChanged = false,
    MemoLocation? location,
    List<Map<String, dynamic>>? relations,
  }) async {
    final draft = await local(uid);
    await service.saveEditedMemo(
      existing: draft,
      uid: uid,
      content: content,
      visibility: visibility ?? draft.visibility,
      pinned: draft.pinned,
      state: draft.state,
      createTime: draft.createTime,
      now: DateTime.utc(2026, 11),
      tags: const [],
      attachments: draft.attachments
          .map((attachment) => attachment.toJson())
          .toList(growable: false),
      location: locationChanged ? location : draft.location,
      locationChanged: locationChanged,
      relationCount: draft.relationCount,
      hasPrimaryChanges: content != draft.content,
      attachmentsToDelete: const [],
      includeRelations: relations != null,
      relations: relations ?? const [],
      shouldSyncAttachments: false,
      hasPendingAttachments: false,
      pendingAttachments: const [],
    );
  }

  Future<List<Map<String, dynamic>>> queueInlineShareAppend() async {
    final memo = await local('note');
    await service.appendThirdPartyShareAttachment(
      memo: memo,
      updatedContent: memo.content,
      updatedAttachments: [
        {'name': 'attachments/new', 'filename': 'a.png', 'type': 'image/png'},
      ],
      stagedUploadPayload: const {
        'uid': 'new',
        'memo_uid': 'note',
        'file_path': 'unused',
        'filename': 'a.png',
        'mime_type': 'image/png',
        'file_size': 1,
      },
    );
    return (await db.listOutboxByMemoUid(
      'note',
    )).where((row) => row['type'] == 'update_memo').toList();
  }

  Future<void> queueRaw(Map<String, Object?> payload) async {
    await db.enqueueOutbox(type: 'update_memo', payload: payload);
    await db.updateMemoSyncState('note', syncState: 1);
  }

  Future<void> makeRetryRunnable() async {
    final sqlite = await db.db;
    await sqlite.update('outbox', {'retry_at': null});
  }

  Future<void> handle(HttpRequest request) async {
    final segments = request.uri.pathSegments;
    final query = request.uri.queryParameters;
    final path = request.uri.path;
    Object? body = <String, Object?>{};
    var status = 200;
    // Accept both the /api/v1 and the /api route families.
    final rest = segments.isNotEmpty && segments.first == 'api'
        ? segments
              .skip(segments.length > 1 && segments[1] == 'v1' ? 2 : 1)
              .toList()
        : segments;
    if (rest.length >= 2 && rest.last == 'profile') {
      body = {'version': serverVersion, 'owner': 'users/1'};
    } else if (rest.isNotEmpty && rest.first == 'auth') {
      body = {
        'user': {'name': 'users/1', 'username': 'fixture'},
      };
    } else if (rest.length == 1 && rest.first == 'memos') {
      final archived =
          query['state'] == 'ARCHIVED' ||
          (query['filter']?.contains('ARCHIVED') ?? false);
      body = {
        'memos': [
          for (final memo in remote.values)
            if ((memo['state'] == 'ARCHIVED') == archived) memo,
        ],
      };
    } else if (rest.length == 3 &&
        rest.first == 'memos' &&
        rest.last == 'relations') {
      if (request.method == 'PATCH') {
        relationWrites++;
        if (failRelationsOnce) {
          failRelationsOnce = false;
          status = 503;
        }
      }
      body = {'relations': []};
    } else if (rest.length == 2 && rest.first == 'memos') {
      final memo = remote[rest[1]];
      if (memo == null) {
        status = 404;
        body = {'code': 5, 'message': 'memo not found', 'details': []};
      } else if (request.method == 'PATCH') {
        final patch =
            jsonDecode(await utf8.decoder.bind(request).join())
                as Map<String, dynamic>;
        final record = (
          path: path,
          mask: query['updateMask'] ?? '',
          body: patch,
        );
        patches.add(record);
        for (final entry in patch.entries) {
          if (entry.key == 'name') continue;
          if (entry.key == 'location' && entry.value == null) {
            memo.remove('location');
          } else if (entry.key == 'rowStatus') {
            memo['state'] = entry.value == 'ARCHIVED' ? 'ARCHIVED' : 'NORMAL';
          } else {
            memo[entry.key] = entry.value;
          }
        }
        await onPatch?.call(record);
        if (loseNextPatchResponse) {
          loseNextPatchResponse = false;
          status = 504;
          body = {'code': 4, 'message': 'upstream timeout'};
        } else {
          body = memo;
        }
      } else {
        body = memo;
      }
    } else {
      status = 404;
      body = {'code': 5, 'message': 'not found: $path'};
    }
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await request.response.close();
  }
}

class _RealHttp extends HttpOverrides {}

class _NoAttachmentWork implements AttachmentPreprocessor {
  @override
  Future<AttachmentPreprocessResult> preprocess(
    AttachmentPreprocessRequest request,
  ) async => fail('No attachment work is expected');
}
