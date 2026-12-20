import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/attachment.dart';
import 'package:memos_flutter_app/data/models/memo_location.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// A memo the user deleted waits in the recycle bin for thirty days. An
/// earlier build kept an entry with files past its date on the calendar
/// releases, because it could not restore it there. Every entry can be
/// restored on every release now: an entry kept that way keeps the date
/// it was given, and expires then like any other.

const _v030 = MemosFamily(MemoApiVersion.v030, '0.30.0');
const _v031 = MemosFamily(MemoApiVersion.v031, '0.31.0');
const _v2610 = MemosFamily(MemoApiVersion.v2610, '26.10.0');
const _v26113 = MemosFamily(MemoApiVersion.v26113, '26.11.3');

const _place = MemoLocation(placeholder: 'home', latitude: 1, longitude: 2);

enum _Part { text, location, file }

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  /// A memo deleted by the user forty days ago: its entry's date is ten
  /// days past.
  Future<RecycleBinItem> deletedLongAgo(
    FamilySyncFixture f,
    String uid,
    _Part part,
  ) async {
    final attachments = <Map<String, dynamic>>[];
    if (part == _Part.file) {
      final dir = await support.createTempDir('recycle_$uid');
      final file = File('${dir.path}/a.txt')..writeAsStringSync('hello');
      attachments.add(
        Attachment(
          name: 'attachments/att$uid',
          filename: 'a.txt',
          type: 'text/plain',
          size: 5,
          externalLink: Uri.file(file.path).toString(),
        ).toJson(),
      );
    }
    await f.db.upsertMemo(
      uid: uid,
      content: 'deleted long ago $uid',
      visibility: 'PRIVATE',
      pinned: false,
      state: 'NORMAL',
      createTimeSec: 1700000000,
      updateTimeSec: 1700000000,
      tags: const [],
      attachments: attachments,
      location: part == _Part.location ? _place : null,
      syncState: 0,
    );
    await f.timeline.moveMemoToRecycleBin((await f.local(uid))!);
    await f.db.deleteMemoAfterRecycleBinMove(
      memoUid: uid,
      draftAttachmentNames: const [],
    );
    final now = DateTime.now().toUtc();
    await (await f.db.db).update(
      'recycle_bin_items',
      {
        'deleted_time': now
            .subtract(const Duration(days: 40))
            .millisecondsSinceEpoch,
        'expire_time': now
            .subtract(const Duration(days: 10))
            .millisecondsSinceEpoch,
      },
      where: 'memo_uid = ?',
      whereArgs: [uid],
    );
    return entry(f, uid).then((item) => item!);
  }

  void cases(
    String name,
    List<(MemosFamily, TargetPlatform, _Part)> rows,
    Future<void> Function(FamilySyncFixture f, _Part part) body,
  ) {
    for (final (family, platform, part) in rows) {
      test('$name [$family, ${platform.name}, ${part.name}]', () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await FamilySyncFixture.start(family);
        await f.sync();
        f.server.requests.clear();
        await body(f, part);
        // The bin is the device's own: nothing of this reaches the server.
        expect(f.server.writes, isEmpty);
      });
    }
  }

  const android = TargetPlatform.android;
  const windows = TargetPlatform.windows;

  cases(
    'an entry an earlier build kept past its date can be restored now',
    const [
      (_v2610, android, _Part.file),
      (_v2610, windows, _Part.file),
      (_v26113, android, _Part.file),
      (_v26113, windows, _Part.file),
    ],
    (f, part) async {
      final item = await deletedLongAgo(f, 'memo801', part);
      // What an earlier build left: the entry's date a whole retention
      // ahead, because it could not restore it.
      final ahead = DateTime.now().toUtc().add(const Duration(days: 30));
      await (await f.db.db).update(
        'recycle_bin_items',
        {'expire_time': ahead.millisecondsSinceEpoch},
        where: 'id = ?',
        whereArgs: [item.id],
      );
      final kept = (await entry(f, 'memo801'))!;
      expect(kept.isExpired, isFalse);
      expect(f.timeline.restoreNotSent(kept), isNull);

      // It is not removed before that date.
      await f.timeline.purgeExpiredRecycleBin();
      expect((await entry(f, 'memo801'))?.expireTime, kept.expireTime);

      // And it comes back with its file, queued to be sent.
      final outcome = await f.timeline.restoreRecycleBinItem(kept);
      expect(outcome.missingAttachments, isEmpty);
      expect(await entry(f, 'memo801'), isNull);
      expect((await f.local('memo801'))?.attachments, hasLength(1));
      expect([
        for (final row in await f.db.listOutboxByMemoUid('memo801'))
          row['type'],
      ], containsAll(['create_memo', 'upload_attachment']));
    },
  );

  cases(
    'an entry that can be restored here expires as before',
    const [
      (_v030, android, _Part.file),
      (_v030, windows, _Part.location),
      (_v2610, android, _Part.file),
      (_v2610, windows, _Part.file),
      (_v26113, android, _Part.file),
      (_v030, android, _Part.text),
      (_v031, android, _Part.file),
      (_v031, windows, _Part.file),
      (_v031, windows, _Part.location),
      (_v031, android, _Part.text),
      (_v031, android, _Part.location),
      (_v2610, android, _Part.location),
      (_v2610, windows, _Part.location),
      (_v26113, windows, _Part.location),
      (_v2610, android, _Part.text),
      (_v26113, windows, _Part.text),
    ],
    (f, part) async {
      final item = await deletedLongAgo(f, 'memo801', part);
      expect(item.isExpired, isTrue);
      expect(f.timeline.restoreNotSent(item), isNull);

      await f.timeline.purgeExpiredRecycleBin();

      expect(await entry(f, 'memo801'), isNull);
    },
  );
}

Future<RecycleBinItem?> entry(FamilySyncFixture f, String uid) async {
  for (final row in await f.recycledMemos()) {
    if (row['memo_uid'] == uid) return RecycleBinItem.fromDb(row);
  }
  return null;
}
