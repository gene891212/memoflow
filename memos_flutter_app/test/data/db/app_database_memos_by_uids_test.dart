import 'package:flutter_test/flutter_test.dart';

import 'package:memos_flutter_app/data/db/app_database.dart';

import '../../test_support.dart';

/// Rows of many memos read at once, as a server View shows them: one query
/// per chunk of uids, however many memos the View lists.
void main() {
  late TestSupport support;

  setUpAll(() async {
    support = await initializeTestSupport();
  });

  tearDownAll(() async {
    await support.dispose();
  });

  test('reads the rows of the uids it is given, in chunks, and only '
      'those', () async {
    final dbName = uniqueDbName('memos_by_uids');
    final db = AppDatabase(dbName: dbName);
    addTearDown(() async {
      await db.close();
      await deleteTestDatabase(dbName);
    });
    Future<void> insert(String uid, int syncState) => db.upsertMemo(
      uid: uid,
      content: 'body $uid',
      visibility: 'PRIVATE',
      pinned: false,
      state: 'NORMAL',
      createTimeSec: 1704067200,
      updateTimeSec: 1704067200,
      tags: const [],
      attachments: const [],
      location: null,
      syncState: syncState,
    );
    // More uids than SQLite takes as variables of one statement.
    for (var i = 0; i < 1200; i++) {
      await insert('m$i', i == 1100 ? 2 : 0);
    }
    await insert('not-asked', 1);

    expect(await db.listMemosByUids(const []), isEmpty);
    final asked = [for (var i = 0; i < 1200; i++) 'm$i', 'missing', 'm5'];
    final rows = await db.listMemosByUids(asked);

    expect(rows.keys.toSet(), {for (var i = 0; i < 1200; i++) 'm$i'});
    expect(rows['m1100']!['sync_state'], 2);
    expect(rows['m7']!['content'], 'body m7');
    expect(rows['m7'], await db.getMemoByUid('m7'));
  });
}
