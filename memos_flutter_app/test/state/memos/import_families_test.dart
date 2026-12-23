import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/app_preferences.dart';
import 'package:memos_flutter_app/state/memos/flomo_import_controller.dart';
import 'package:memos_flutter_app/state/memos/swashbuckler_diary_import_controller.dart';
import 'package:path/path.dart' as p;

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// The flomo and Swashbuckler imports of text notes run on 0.31 and on the
/// calendar (26.x) releases as they do on 0.30: the import asks the server
/// where that release answers, and each imported note is created there with
/// the time it had in the archive.
///
/// 0.30 is the control: it worked before, and every expectation here holds
/// for it unchanged.

const _control = MemosFamily(MemoApiVersion.v030, '0.30.0');
const _families = <MemosFamily>[
  _control,
  MemosFamily(MemoApiVersion.v031, '0.31.0'),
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

  Future<File> swashbucklerArchive(String name, String text) async {
    final dir = await support.createTempDir(name);
    final archive = Archive();
    final bytes = utf8.encode(text);
    archive.addFile(ArchiveFile('20250304112233.txt', bytes.length, bytes));
    final file = File(p.join(dir.path, '$name.zip'));
    await file.writeAsBytes(ZipEncoder().encode(archive), flush: true);
    return file;
  }

  Future<File> flomoExport(String name, String text) async {
    final dir = await support.createTempDir(name);
    final file = File(p.join(dir.path, '$name.html'));
    await file.writeAsString(
      '<html><body><div class="memo">'
      '<div class="time">2025-03-04 11:22:33</div>'
      '<div class="content"><p>$text</p></div>'
      '<div class="files"></div>'
      '</div></body></html>',
      flush: true,
    );
    return file;
  }

  /// The import's own check of the server, and the one create the sync
  /// sends for the imported note.
  Future<void> expectImported(
    FamilySyncFixture f, {
    required int imported,
    required int failed,
    required String text,
  }) async {
    final family = f.family;
    expect(imported, 1);
    expect(failed, 0);
    final asked = [
      for (final request in f.server.requests)
        if (request.path.endsWith('/profile')) request.path,
    ];
    expect(asked, ['${family.prefix}/instance/profile']);
    if (family.calendar) {
      // Every /api/v1 route is gone on these releases.
      expect(
        f.server.requests.where((r) => r.path.startsWith('/api/v1/')),
        isEmpty,
      );
    }
    final local = (await f.db.listMemos(limit: 10)).single;
    final uid = local['uid'] as String;
    expect(local['content'], contains(text));
    expect(local['sync_state'], 1);
    expect(f.server.memos, isNot(contains(uid)));

    f.server.requests.clear();
    expect(await f.sync(), isA<MemoSyncSuccess>());
    final create = f.server.writes.single;
    expect(create.method, 'POST');
    expect(create.path, '${family.prefix}/memos');
    expect(create.query['memoId'], uid);
    final body = (create.body as Map).cast<String, Object?>();
    expect(body['content'], local['content']);
    expect(body['visibility'], local['visibility']);
    expect(body.keys, isNot(contains('location')));
    expect(body.keys, isNot(contains('attachments')));
    expect(body.keys, isNot(contains('relations')));
    // The note keeps the time it had in the archive.
    expect(
      DateTime.parse(body['createTime'] as String).millisecondsSinceEpoch ~/
          1000,
      local['create_time'],
    );
    expect(
      local['create_time'],
      DateTime(2025, 3, 4, 11, 22, 33).millisecondsSinceEpoch ~/ 1000,
    );
    expect(f.server.memos[uid]?['content'], local['content']);
    expect(await f.db.listOutboxByMemoUid(uid), isEmpty);
    expect((await f.db.getMemoByUid(uid))!['sync_state'], 0);
    // Nothing more is owed: another sync writes nothing.
    f.server.requests.clear();
    expect(await f.sync(), isA<MemoSyncSuccess>());
    expect(f.server.writes, isEmpty);
    expect(f.server.memos[uid]?['content'], local['content']);
  }

  for (final family in _families) {
    for (final platform in _platforms) {
      final where = '[$family, ${platform.name}]';

      test(
        'Swashbuckler import of a text diary reaches the server $where',
        () async {
          debugDefaultTargetPlatformOverride = platform;
          final f = await FamilySyncFixture.start(family);
          expect(await f.sync(), isA<MemoSyncSuccess>());
          f.server.requests.clear();
          final archive = await swashbucklerArchive(
            'swash_${family.server.replaceAll('.', '_')}_${platform.name}',
            '#retro\n\nPlain export',
          );
          final result = await HttpOverrides.runWithHttpOverrides(
            () => const SwashbucklerDiaryImportController().importArchive(
              db: f.db,
              language: AppLanguage.en,
              account: f.account,
              importScopeKey: 'swash-${family.server}-${platform.name}',
              filePath: archive.path,
              onProgress: (_) {},
              isCancelled: () => false,
            ),
            RealHttp(),
          );
          await expectImported(
            f,
            imported: result.memoCount,
            failed: result.failedCount,
            text: 'Plain export',
          );
        },
      );

      test('flomo import of a text note reaches the server $where', () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await FamilySyncFixture.start(family);
        expect(await f.sync(), isA<MemoSyncSuccess>());
        f.server.requests.clear();
        final export = await flomoExport(
          'flomo_${family.server.replaceAll('.', '_')}_${platform.name}',
          'A note kept in flomo',
        );
        final result = await HttpOverrides.runWithHttpOverrides(
          () => const FlomoImportController().importFlomo(
            db: f.db,
            language: AppLanguage.en,
            account: f.account,
            importScopeKey: 'flomo-${family.server}-${platform.name}',
            filePath: export.path,
            onProgress: (_) {},
            isCancelled: () => false,
          ),
          RealHttp(),
        );
        await expectImported(
          f,
          imported: result.memoCount,
          failed: result.failedCount,
          text: 'A note kept in flomo',
        );
      });
    }
  }
}
