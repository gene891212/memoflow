import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/attachment.dart';
import 'package:memos_flutter_app/data/models/memo_location.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// A memo the user deleted waits in the recycle bin for thirty days. One
/// that cannot be brought back on the account's server right now, because
/// it has files or a location the app does not send there yet, is not
/// removed when its thirty days are over: the user could not have restored
/// it in that time. Its thirty days do not run while that is so.
///
/// Everything else in the bin expires as before, on every release.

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
    'an entry that cannot be restored here is kept past its date',
    const [
      (_v2610, android, _Part.file),
      (_v2610, windows, _Part.file),
      (_v26113, android, _Part.file),
      (_v2610, android, _Part.location),
      (_v2610, windows, _Part.location),
      (_v26113, windows, _Part.location),
      (_v031, android, _Part.location),
    ],
    (f, part) async {
      final item = await deletedLongAgo(f, 'memo801', part);
      final plain = await deletedLongAgo(f, 'memo802', _Part.text);
      expect(item.isExpired, isTrue);
      expect(plain.isExpired, isTrue);
      expect(
        f.timeline.restoreNotSent(item),
        part == _Part.file
            ? MemoWriteNotAvailable.attachments
            : MemoWriteNotAvailable.location,
      );
      expect(f.timeline.restoreNotSent(plain), isNull);

      await f.timeline.purgeExpiredRecycleBin();

      // The text-only entry beside it expires as it always did.
      expect(await entry(f, 'memo802'), isNull);
      final kept = (await entry(f, 'memo801'))!;
      expect(kept.id, item.id);
      expect(kept.payload, item.payload);
      // Its thirty days are ahead of it again: when the app can restore
      // it, the user has that long to do so.
      expect(kept.isExpired, isFalse);
      expect(
        kept.expireTime.isAfter(
          DateTime.now().add(const Duration(days: 29, hours: 23)),
        ),
        isTrue,
      );
      // A purge on the same day writes nothing.
      await f.timeline.purgeExpiredRecycleBin();
      expect((await entry(f, 'memo801'))!.expireTime, kept.expireTime);

      // Restoring is still refused, and the entry is still there after
      // the refusal, another purge and a restart.
      await expectLater(
        f.timeline.restoreRecycleBinItem(kept),
        throwsA(isA<MemoWriteNotAvailableError>()),
      );
      await f.timeline.purgeExpiredRecycleBin();
      await f.restart();
      await f.timeline.purgeExpiredRecycleBin();
      expect((await entry(f, 'memo801'))?.payload, item.payload);
      expect(await f.local('memo801'), isNull);

      // Deleting another memo, which also clears what expired, leaves it.
      await f.db.upsertMemo(
        uid: 'memo803',
        content: 'another',
        visibility: 'PRIVATE',
        pinned: false,
        state: 'NORMAL',
        createTimeSec: 1700000000,
        updateTimeSec: 1700000000,
        tags: const [],
        attachments: const [],
        location: null,
        syncState: 0,
      );
      await f.timeline.moveMemoToRecycleBin((await f.local('memo803'))!);
      expect(await entry(f, 'memo801'), isNotNull);

      // The user can still remove it for good.
      expect(
        await f.timeline.deleteRecycleBinItem((await entry(f, 'memo801'))!),
        isTrue,
      );
      expect(await entry(f, 'memo801'), isNull);
    },
  );

  cases(
    'an entry that can be restored here expires as before',
    const [
      (_v030, android, _Part.file),
      (_v030, windows, _Part.location),
      (_v030, android, _Part.text),
      (_v031, android, _Part.file),
      (_v031, windows, _Part.file),
      (_v031, windows, _Part.location),
      (_v031, android, _Part.text),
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

  cases(
    'the thirty days of an entry that cannot be restored here do not run',
    const [(_v2610, android, _Part.file), (_v031, android, _Part.location)],
    (f, part) async {
      final item = await deletedLongAgo(f, 'memo801', part);
      final soon = DateTime.now().toUtc().add(const Duration(days: 2));
      await (await f.db.db).update(
        'recycle_bin_items',
        {'expire_time': soon.millisecondsSinceEpoch},
        where: 'id = ?',
        whereArgs: [item.id],
      );

      await f.timeline.purgeExpiredRecycleBin();

      // Two days were left when the purge ran; thirty are left after it.
      final kept = (await entry(f, 'memo801'))!;
      expect(
        kept.expireTime.isAfter(
          DateTime.now().add(const Duration(days: 29, hours: 23)),
        ),
        isTrue,
      );
    },
  );
}

Future<RecycleBinItem?> entry(FamilySyncFixture f, String uid) async {
  for (final row in await f.recycledMemos()) {
    if (row['memo_uid'] == uid) return RecycleBinItem.fromDb(row);
  }
  return null;
}
