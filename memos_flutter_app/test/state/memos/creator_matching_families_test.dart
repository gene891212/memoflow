import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/models/memo_sort_order.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// Every place that decides "this memo is the account's" must be right on
/// each release: a user and a memo's creator are `users/{id}` up to 0.26 and
/// `users/{username}` from 0.27, and a server returns the public and
/// protected memos of other users to any list that does not ask for one
/// creator.

const _mine = {'mine-private', 'mine-public'};

Future<FamilySyncFixture> _start(
  MemosFamily family, {
  String? ownerUsername,
}) async {
  final f = await FamilySyncFixture.start(family, ownerUsername: ownerUsername);
  f.server
    ..addMemo('mine-private', content: 'apple of mine')
    ..addMemo('mine-public', content: 'apple I share', visibility: 'PUBLIC')
    ..addMemo(
      'theirs-public',
      content: 'apple of bob',
      owner: kOtherId,
      visibility: 'PUBLIC',
    )
    ..addMemo(
      'theirs-protected',
      content: 'apple bob shows to members',
      owner: kOtherId,
      visibility: 'PROTECTED',
    )
    ..addMemo('theirs-private', content: 'apple bob keeps', owner: kOtherId);
  return f;
}

Future<T> _http<T>(Future<T> Function() body) =>
    HttpOverrides.runWithHttpOverrides(body, RealHttp());

MemosQuery _search(String text) => (
  searchQuery: text,
  state: 'NORMAL',
  tag: null,
  startTimeSec: null,
  endTimeSecExclusive: null,
  advancedFilters: AdvancedSearchFilters.empty,
  sortOrder: MemoSortOrder.createDesc,
  pageSize: 50,
);

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final family in kMemosFamilies) {
    group('$family', () {
      test("sync takes in the account's memos and no one else's", () async {
        final f = await _start(family);

        expect(await f.sync(), isA<MemoSyncSuccess>());

        final local = {
          for (final row in await f.db.listMemoUidSyncStates())
            row['uid'] as String,
        };
        expect(local, _mine);
      });

      test("search finds the account's memos and no one else's", () async {
        final f = await _start(family);
        final coordinator = f.container.read(memoSearchCoordinatorProvider);

        final found = await _http(
          () => coordinator.loadRemoteSearchSeed(query: _search('apple')),
        );

        expect({for (final memo in found) memo.uid}, _mine);
      });

      test("a shortcut lists the account's memos and no one else's", () async {
        final f = await _start(family);
        final coordinator = f.container.read(memoSearchCoordinatorProvider);

        final listed = await _http(
          () => coordinator.loadShortcutRemoteSeed(
            query: (
              searchQuery: '',
              state: 'NORMAL',
              tag: null,
              shortcutFilter: 'content.contains("apple")',
              startTimeSec: null,
              endTimeSecExclusive: null,
              advancedFilters: AdvancedSearchFilters.empty,
              pageSize: 50,
            ),
          ),
        );

        expect({for (final memo in listed) memo.uid}, _mine);
      });

      test("the link picker offers the account's memos and no one "
          "else's", () async {
        final f = await _start(family);
        final coordinator = f.container.read(memoSearchCoordinatorProvider);

        final offered = await _http(
          () => coordinator.loadLinkMemos(query: 'apple'),
        );

        expect({for (final memo in offered) memo.uid}, _mine);
      });

      if (family.namesUsersByUsername) {
        // An account made before 0.27 may have a username of digits only.
        // It is a name, not the user's id (here 1).
        test('a username of digits is matched as a name, not as an id: '
            'sync, search, shortcut and link picker', () async {
          final f = await _start(family, ownerUsername: '42');
          expect(f.accountUserName, 'users/42');
          final coordinator = f.container.read(memoSearchCoordinatorProvider);

          final found = await _http(
            () => coordinator.loadRemoteSearchSeed(query: _search('apple')),
          );
          expect({for (final memo in found) memo.uid}, _mine);

          final listed = await _http(
            () => coordinator.loadShortcutRemoteSeed(
              query: (
                searchQuery: '',
                state: 'NORMAL',
                tag: null,
                shortcutFilter: 'content.contains("apple")',
                startTimeSec: null,
                endTimeSecExclusive: null,
                advancedFilters: AdvancedSearchFilters.empty,
                pageSize: 50,
              ),
            ),
          );
          expect({for (final memo in listed) memo.uid}, _mine);

          final offered = await _http(
            () => coordinator.loadLinkMemos(query: 'apple'),
          );
          expect({for (final memo in offered) memo.uid}, _mine);

          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect({
            for (final row in await f.db.listMemoUidSyncStates())
              row['uid'] as String,
          }, _mine);
        });

        // The account record still holds the id-based name from before the
        // server was upgraded to 0.27 or later.
        test('an account name left from before the upgrade takes in nothing '
            'and removes nothing', () async {
          final f = await _start(family);
          expect(await f.sync(), isA<MemoSyncSuccess>());
          f.accountUserName = 'users/$kOwnerId';
          await f.restart();
          f.server.requests.clear();

          await f.sync();
          await f.sync();

          expect({
            for (final row in await f.db.listMemoUidSyncStates())
              row['uid'] as String,
          }, _mine);
          expect(await f.recycledMemos(), isEmpty);
          expect(f.takeMemoReads(), isEmpty);
        });
      }
    });
  }
}
