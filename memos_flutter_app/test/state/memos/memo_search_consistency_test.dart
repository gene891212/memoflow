import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/models/memo_sort_order.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/state/memos/link_memo_providers.dart';
import 'package:memos_flutter_app/state/memos/memo_detail_providers.dart';
import 'package:memos_flutter_app/state/memos/memos_list_providers.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/system/database_provider.dart';
import 'package:memos_flutter_app/state/settings/user_settings_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

import '../../test_support.dart';

void main() {
  late TestSupport support;

  setUpAll(() async {
    support = await initializeTestSupport();
  });

  tearDownAll(() async {
    await support.dispose();
  });

  test(
    'remote date search sends inclusive UTC second bounds on 0.30.0',
    () async {
      final dbName = uniqueDbName('remote_v030_date');
      final db = AppDatabase(dbName: dbName);
      final server = await _FakeSearchServer.start(
        memos: [
          for (final (uid, created) in [
            ('match', '2024-01-01T23:59:59Z'),
            ('next-day', '2024-01-02T00:00:00Z'),
          ])
            {
              'name': 'memos/$uid',
              'creator': 'users/demo',
              'content': uid,
              'visibility': 'PRIVATE',
              'state': 'NORMAL',
              'createTime': created,
              'updateTime': created,
            },
        ],
      );
      addTearDown(() async {
        await server.close();
        await db.close();
        await deleteTestDatabase(dbName);
      });
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          appSessionProvider.overrideWith(
            (ref) => _TestSessionController(
              server.baseUrl,
              version: '0.30.0',
              userName: 'users/demo',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final query = (
        searchQuery: '',
        state: 'NORMAL',
        tag: null,
        startTimeSec: 1704067200,
        endTimeSecExclusive: 1704153600,
        advancedFilters: AdvancedSearchFilters.empty,
        pageSize: 20,
        sortOrder: MemoSortOrder.createDesc,
      );
      final results = await HttpOverrides.runWithHttpOverrides(
        () => container.read(remoteSearchMemosProvider(query).future),
        _PassthroughHttpOverrides(),
      );
      expect(results.map((memo) => memo.uid), ['match']);
      expect(server.filters, [
        'created_ts >= timestamp(1704067200) && created_ts <= timestamp(1704153599)',
      ]);
    },
  );

  test('0.31 keeps existing local shortcuts alongside server Views', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final server = await _FakeSearchServer.start(memos: const [], views: true);
    addTearDown(server.close);
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(const FlutterSecureStorage()),
        appSessionProvider.overrideWith(
          (ref) => _TestSessionController(
            server.baseUrl,
            version: '0.31.0',
            userName: 'users/demo',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final local = container.read(localShortcutsRepositoryProvider);
    final saved = await local.create(
      title: 'Local work',
      filter: 'tag in ["work"]',
    );
    final shortcuts = await HttpOverrides.runWithHttpOverrides(
      () => container.read(
        shortcutsProvider(container.read(shortcutSourceProvider)).future,
      ),
      _PassthroughHttpOverrides(),
    );
    expect(shortcuts.map((s) => s.title), ['Server work', 'Local work']);
    expect((await local.read()).single.toJson(), saved.toJson());
    expect(server.requests, ['GET /api/v1/users/demo/views']);
  });

  test('0.31 Views list follows its source across endpoint changes', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final first = await _FakeSearchServer.start(memos: const [], views: true);
    final second = await _FakeSearchServer.start(memos: const [], views: true);
    final ready = Completer<void>();
    second.viewsReady = ready.future;
    second.viewTitle = 'Server sample';
    addTearDown(first.close);
    addTearDown(second.close);
    final session = _TestSessionController(
      first.baseUrl,
      version: '0.31.0',
      userName: 'users/demo',
    );
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(const FlutterSecureStorage()),
        appSessionProvider.overrideWith((ref) => session),
      ],
    );
    addTearDown(container.dispose);
    await HttpOverrides.runWithHttpOverrides(() async {
      container.listen(visibleShortcutsProvider, (_, _) {});
      final firstSource = container.read(shortcutSourceProvider)!;
      await container.read(shortcutsProvider(firstSource).future);
      final original = container.read(visibleShortcutsProvider).single;
      expect(original.title, 'Server work');
      session.setEndpoint(second.baseUrl);
      final loading = container.read(visibleShortcutsProvider);
      ready.complete();
      expect(loading, isEmpty);
      final secondSource = container.read(shortcutSourceProvider)!;
      await container.read(shortcutsProvider(secondSource).future);
      final current = container.read(visibleShortcutsProvider).single;
      expect(current.title, 'Server sample');
      expect(current.selectionKey, original.selectionKey);
      final actions = container.read(shortcutActionsProvider);
      await expectLater(
        actions.save(
          source: firstSource,
          shortcut: original,
          title: 'Neutral label',
          filter: original.filter,
        ),
        throwsStateError,
      );
      await expectLater(
        actions.delete(original, source: firstSource),
        throwsStateError,
      );
      expect(second.requests, ['GET /api/v1/users/demo/views']);
      final edited = await actions.save(
        source: secondSource,
        shortcut: current,
        title: 'Neutral label',
        filter: current.filter,
      );
      expect(edited.title, 'Neutral label');
      expect(second.requests.where((request) => request.startsWith('PATCH ')), [
        'PATCH /api/v1/users/demo/views/work',
      ]);
    }, _PassthroughHttpOverrides());
  });

  test('0.31 returning to the same endpoint starts a fresh shortcut scope', () {
    final endpoint = Uri.parse('https://example.invalid/a/');
    final session = _TestSessionController(
      endpoint,
      version: '0.31.0',
      userName: 'users/demo',
    );
    final container = ProviderContainer(
      overrides: [appSessionProvider.overrideWith((ref) => session)],
    );
    addTearDown(container.dispose);
    final previous = container.read(shortcutSourceProvider);
    session.setEndpoint(Uri.parse('https://example.invalid/b/'));
    session.setEndpoint(endpoint);
    expect(container.read(shortcutSourceProvider), isNot(previous));
  });

  test(
    '0.31 remote failures never write local shortcuts or hide them',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final server = await _FakeSearchServer.start(memos: const []);
      addTearDown(server.close);
      final container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(const FlutterSecureStorage()),
          appSessionProvider.overrideWith(
            (ref) => _TestSessionController(
              server.baseUrl,
              version: '0.31.0',
              userName: 'users/demo',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final local = container.read(localShortcutsRepositoryProvider);
      final saved = await local.create(
        title: 'Local work',
        filter: 'tag in ["work"]',
      );
      final actions = container.read(shortcutActionsProvider);
      await HttpOverrides.runWithHttpOverrides(() async {
        container.listen(visibleShortcutsProvider, (_, _) {});
        await expectLater(
          container.read(
            shortcutsProvider(container.read(shortcutSourceProvider)).future,
          ),
          throwsException,
        );
        expect(
          container
              .read(shortcutsProvider(container.read(shortcutSourceProvider)))
              .hasError,
          isTrue,
        );
        expect(
          container.read(visibleShortcutsProvider).single.toJson(),
          saved.toJson(),
        );
        await expectLater(
          actions.save(
            source: container.read(shortcutSourceProvider),
            title: 'Remote only',
            filter: saved.filter,
          ),
          throwsException,
        );
        expect((await local.read()).single.toJson(), saved.toJson());
        final renamed = await actions.save(
          source: container.read(shortcutSourceProvider),
          shortcut: saved,
          title: 'Renamed locally',
          filter: saved.filter,
        );
        expect((await local.read()).single.title, 'Renamed locally');
        await actions.delete(
          renamed,
          source: container.read(shortcutSourceProvider),
        );
        expect(await local.read(), isEmpty);
      }, _PassthroughHttpOverrides());
      expect(server.requests, [
        'GET /api/v1/users/demo/views',
        'POST /api/v1/users/demo/views',
      ]);
    },
  );

  test('0.31 delegates unhandled CEL with tagged constraints', () async {
    final dbName = uniqueDbName('remote_view');
    final db = AppDatabase(dbName: dbName);
    final server = await _FakeSearchServer.start(memos: const []);
    addTearDown(() async {
      await server.close();
      await db.close();
      await deleteTestDatabase(dbName);
    });
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        appSessionProvider.overrideWith(
          (ref) => _TestSessionController(
            server.baseUrl,
            version: '0.31.0',
            userName: 'users/42',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final result = await HttpOverrides.runWithHttpOverrides(
      () => container.read(
        shortcutMemosProvider((
          searchQuery: '',
          state: 'NORMAL',
          tag: 'work',
          startTimeSec: null,
          endTimeSecExclusive: null,
          advancedFilters: AdvancedSearchFilters.empty,
          pageSize: 20,
          shortcutFilter: 'has_link == true',
        )).future,
      ),
      _PassthroughHttpOverrides(),
    );
    expect(result, isEmpty);
    expect(server.filters, [
      'creator == "users/42" && "work" in tags && (has_link == true)',
    ]);
  });

  test(
    '0.31 Views delegate author CEL intact and keep server errors',
    () async {
      final dbName = uniqueDbName('view_author');
      final db = AppDatabase(dbName: dbName);
      final server = await _FakeSearchServer.start(memos: []);
      addTearDown(() async {
        await server.close();
        await db.close();
        await deleteTestDatabase(dbName);
      });
      await _insertMemo(
        db,
        uid: 'local-example',
        content: 'sample',
        createTimeSec: 1704067200,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          appSessionProvider.overrideWith(
            (ref) => _TestSessionController(
              server.baseUrl,
              version: '0.31.0',
              userName: 'users/42',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final source = container.read(shortcutSourceProvider)!;
      Future<List<LocalMemo>> runFilter(String filter) {
        final provider = scopedShortcutMemosProvider((
          source: source,
          isMemoView: true,
          query: (
            searchQuery: '',
            state: 'NORMAL',
            tag: null,
            startTimeSec: null,
            endTimeSecExclusive: null,
            advancedFilters: AdvancedSearchFilters.empty,
            pageSize: 20,
            shortcutFilter: filter,
          ),
        ));
        container.listen(provider, (_, _) {});
        return container.read(provider.future);
      }

      const authored = 'creator == "users/84"';
      const alternatives = 'content.contains("Sample") || pinned == true';
      const date = '  created_ts >= timestamp(1704067200)  ';
      const tags = '"Work" in tags';
      await HttpOverrides.runWithHttpOverrides(() async {
        await expectLater(runFilter(' \t '), throwsFormatException);
        expect(server.requests, isEmpty);
        for (final filter in [alternatives, date, tags]) {
          expect(await runFilter(filter), isEmpty);
        }
        server.memos.add({
          'name': 'memos/local-example',
          'creator': 'users/84',
          'content': 'Server copy',
          'visibility': 'PUBLIC',
          'state': 'NORMAL',
          'createTime': '2024-01-01T00:00:00Z',
          'updateTime': '2024-01-01T00:00:00Z',
        });
        // Even a matching local UID must use the server's content.
        expect((await runFilter(authored)).single.content, 'Server copy');
        server.memoStatus = HttpStatus.badRequest;
        await expectLater(runFilter('pinned == false'), throwsException);
      }, _PassthroughHttpOverrides());
      expect(server.filters, [
        alternatives,
        date,
        tags,
        authored,
        'pinned == false',
      ]);
    },
  );

  for (final (version, userName) in [
    ('0.31.0', 'users/42'),
    ('26.10.0', 'users/demo'),
    ('26.11.1', 'users/demo'),
    ('26.11.3', 'users/demo'),
  ]) {
    test('$version View memo list follows nextPageToken', () async {
      FlutterSecureStorage.setMockInitialValues({});
      addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
      const filter = 'created_ts >= timestamp("2024-01-01T00:00:00Z")';
      Map<String, Object?> memo(String uid) => {
        'name': 'memos/$uid',
        'creator': userName,
        'content': 'server $uid',
        'visibility': 'PRIVATE',
        'state': 'NORMAL',
        'createTime': '2024-01-01T00:00:00Z',
        'updateTime': '2024-01-01T00:00:00Z',
      };
      final dbName = uniqueDbName('view_paging');
      final db = AppDatabase(dbName: dbName);
      final server = await _FakeSearchServer.start(
        memos: [],
        calendarDateFilter: version.startsWith('26.') ? filter : null,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          appSessionProvider.overrideWith(
            (ref) => _TestSessionController(
              server.baseUrl,
              version: version,
              userName: userName,
            ),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await server.close();
        await db.close();
        await deleteTestDatabase(dbName);
      });
      final source = container.read(shortcutSourceProvider)!;
      Future<List<String>> load(int pageSize) async {
        server.pageTokens.clear();
        final provider = scopedShortcutMemosProvider((
          source: source,
          isMemoView: true,
          query: (
            searchQuery: '',
            state: 'NORMAL',
            tag: null,
            startTimeSec: null,
            endTimeSecExclusive: null,
            advancedFilters: AdvancedSearchFilters.empty,
            pageSize: pageSize,
            shortcutFilter: filter,
          ),
        ));
        container.listen(provider, (_, _) {});
        final memos = await container.read(provider.future);
        return [for (final memo in memos) memo.uid]..sort();
      }

      await HttpOverrides.runWithHttpOverrides(() async {
        server.pages = [
          [memo('m1'), memo('m2')],
          [memo('m3'), memo('m4')],
          [memo('m5')],
        ];
        // Enough for the window: stops without asking for the last page.
        expect(await load(4), ['m1', 'm2', 'm3', 'm4']);
        expect(server.pageTokens, [null, 'page-1']);
        // A window larger than the View reads every page.
        expect(await load(20), ['m1', 'm2', 'm3', 'm4', 'm5']);
        expect(server.pageTokens, [null, 'page-1', 'page-2']);

        // Another device added a memo between two page requests, so the
        // next page starts with a memo the first one already returned.
        server.pages = [
          [memo('m1'), memo('m2')],
          [memo('m2'), memo('m3')],
        ];
        expect(await load(30), ['m1', 'm2', 'm3']);

        // A View that never fills the window is not read without end.
        server.pages = [
          for (var i = 0; i < 25; i++) [memo('p$i')],
        ];
        expect(await load(50), hasLength(20));
        expect(server.pageTokens, hasLength(20));

        // A server that keeps answering the same token must not loop.
        server.pages = [
          [memo('m1')],
        ];
        server.repeatsPageToken = true;
        expect(await load(40), ['m1']);
        expect(server.pageTokens, [null, 'page-0']);
      }, _PassthroughHttpOverrides());
      // From 26.11.2 a View lists top-level memos only, as the web client
      // of 26.11.2 shows it by default.
      expect(server.filters.toSet(), {
        version == '26.11.3' ? '($filter) && parent == null' : filter,
      });
    });
  }

  // Phase 7c-a: a 26.11.3 server refused a too-long edit while a View was
  // applied, and the card showed the server's text until a cold start,
  // when the home list showed the local text again.
  for (final (version, userName) in [
    ('0.31.0', 'users/42'),
    ('26.10.0', 'users/demo'),
    ('26.11.1', 'users/demo'),
    ('26.11.2', 'users/demo'),
    ('26.11.3', 'users/demo'),
  ]) {
    test('$version View shows an edit not on the server yet at once, from '
        'the same server list', () async {
      FlutterSecureStorage.setMockInitialValues({});
      addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
      const filter = 'visibility == "PRIVATE"';
      Map<String, Object?> memo(String uid, String content) => {
        'name': 'memos/$uid',
        'creator': userName,
        'content': content,
        'visibility': 'PRIVATE',
        'state': 'NORMAL',
        'createTime': '2024-01-01T00:00:00Z',
        'updateTime': '2024-01-01T00:00:00Z',
      };
      Future<void> writeLocal(
        AppDatabase db,
        String uid,
        String content, {
        required int syncState,
        String state = 'NORMAL',
      }) => db.upsertMemo(
        uid: uid,
        content: content,
        visibility: 'PRIVATE',
        pinned: false,
        state: state,
        createTimeSec: 1704067200,
        updateTimeSec: 1704067200,
        tags: const [],
        attachments: const <Map<String, dynamic>>[],
        location: null,
        syncState: syncState,
        lastError: syncState == 2 ? 'content too long' : null,
      );
      final dbName = uniqueDbName('view_unsent_edit');
      final db = AppDatabase(dbName: dbName);
      final server = await _FakeSearchServer.start(
        memos: [],
        calendarDateFilter: version.startsWith('26.') ? filter : null,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          appSessionProvider.overrideWith(
            (ref) => _TestSessionController(
              server.baseUrl,
              version: version,
              userName: userName,
            ),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await server.close();
        await db.close();
        await deleteTestDatabase(dbName);
      });
      final provider = scopedShortcutMemosProvider((
        source: container.read(shortcutSourceProvider)!,
        isMemoView: true,
        query: (
          searchQuery: '',
          state: 'NORMAL',
          tag: null,
          startTimeSec: null,
          endTimeSecExclusive: null,
          advancedFilters: AdvancedSearchFilters.empty,
          pageSize: 20,
          shortcutFilter: filter,
        ),
      ));
      Map<String, String> shown() => {
        for (final memo in container.read(provider).valueOrNull ?? const [])
          memo.uid: memo.content,
      };
      Future<void> until(bool Function() done) async {
        for (var i = 0; i < 200 && !done(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }

      const long = 'edited, longer than the server takes';
      await HttpOverrides.runWithHttpOverrides(() async {
        server.pages = [
          [memo('edited', 'short'), memo('other', 'server other')],
        ];
        await writeLocal(db, 'edited', 'short', syncState: 0);
        var updates = 0;
        container.listen(provider, (_, _) => updates++);
        await container.read(provider.future);
        expect(shown(), {'edited': 'short', 'other': 'server other'});
        expect(server.pageTokens, [null]);

        // A write the View does not show builds nothing again.
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final settled = updates;
        await writeLocal(db, 'elsewhere', 'not in the View', syncState: 1);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(updates, settled);

        // Saved on the device, not sent yet: the card shows it at once.
        await writeLocal(db, 'edited', long, syncState: 1);
        await until(() => shown()['edited'] == long);
        expect(shown(), {'edited': long, 'other': 'server other'});

        // A burst of writes ends on the last one.
        for (var i = 0; i < 30; i++) {
          await writeLocal(db, 'edited', '$long $i', syncState: 1);
        }
        await until(() => shown()['edited'] == '$long 29');
        expect(shown()['edited'], '$long 29');

        // The server refused it: the local text stays, as after a restart.
        await writeLocal(db, 'edited', long, syncState: 2);
        await until(() => shown()['edited'] == long);
        expect(shown(), {'edited': long, 'other': 'server other'});

        // A memo the device moved out of the View still shows as the
        // server lists it: the server alone decides what the View holds.
        await writeLocal(
          db,
          'other',
          'archived here',
          syncState: 1,
          state: 'ARCHIVED',
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(shown(), {'edited': long, 'other': 'server other'});
        expect(server.pageTokens, [null], reason: 'no request to the server');

        // Asking the server again keeps the edit that is not there yet: the
        // server's list comes first, the device text right after it.
        container.invalidate(provider);
        await container.read(provider.future);
        expect(server.pageTokens, [null, null]);
        await until(() => shown()['edited'] == long);
        expect(shown(), {'edited': long, 'other': 'server other'});

        // Sent at last: the device row is the server's memo now.
        await writeLocal(db, 'edited', long, syncState: 0);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(shown(), {'edited': long, 'other': 'server other'});
      }, _PassthroughHttpOverrides());
      expect(server.filters, everyElement(contains(filter)));
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    test('26.11.3 server Views are changed on the server on '
        '${platform.name}', () async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      FlutterSecureStorage.setMockInitialValues({});
      addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
      final server = await _FakeSearchServer.start(
        views: true,
        calendarDateFilter: 'pinned',
        memos: const [],
      );
      addTearDown(server.close);
      final container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(const FlutterSecureStorage()),
          appSessionProvider.overrideWith(
            (ref) => _TestSessionController(
              server.baseUrl,
              version: '26.11.3',
              userName: 'users/demo',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final actions = container.read(shortcutActionsProvider);
      await HttpOverrides.runWithHttpOverrides(() async {
        final source = container.read(shortcutSourceProvider)!;
        final view = (await container.read(
          shortcutsProvider(source).future,
        )).single;
        expect(view.isMemoView, isTrue);

        final renamed = await actions.save(
          source: source,
          shortcut: view,
          title: 'Renamed',
          filter: view.filter,
        );
        expect(renamed.title, 'Renamed');
        await actions.delete(view, source: source);
        // A new one goes to the server too (phase 4b), as on 0.31.
        final created = await actions.save(
          source: source,
          title: 'Mine',
          filter: 'pinned',
        );
        expect(created.isLocal, isFalse);
        expect(created.name, 'users/demo/views/created');
      }, _PassthroughHttpOverrides());
      expect(server.requests.where((request) => !request.startsWith('GET ')), [
        'PATCH /api/users/demo/views/work',
        'DELETE /api/users/demo/views/work',
        'POST /api/users/demo/views',
      ]);
      expect(server.requests, contains('GET /api/users/demo/views'));
    });
  }

  test(
    '26.11.3 saved date View keeps the server set of top-level memos',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
      const date =
          '  created_ts >= timestamp("2024-01-01T00:00:00Z") '
          '&& created_ts < timestamp("2024-01-02T00:00:00Z")  ';
      final dbName = uniqueDbName('calendar_saved_date_view');
      final db = AppDatabase(dbName: dbName);
      final server = await _FakeSearchServer.start(
        views: true,
        calendarDateFilter: date,
        memos: [
          for (final (uid, created) in [
            ('top', '2024-01-01T00:00:00Z'),
            ('reply', '2024-01-01T23:59:59Z'),
            ('next-day', '2024-01-02T00:00:00Z'),
          ])
            {
              'name': 'memos/$uid',
              if (uid == 'reply') 'parent': 'memos/top',
              'creator': 'users/demo',
              'content': 'server $uid',
              'visibility': 'PRIVATE',
              'state': 'NORMAL',
              'createTime': created,
              'updateTime': created,
            },
        ],
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          appSessionProvider.overrideWith(
            (ref) => _TestSessionController(
              server.baseUrl,
              version: '26.11.3',
              userName: 'users/demo',
            ),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await server.close();
        await db.close();
        await deleteTestDatabase(dbName);
      });
      await _insertMemo(
        db,
        uid: 'top',
        content: 'local version',
        createTimeSec: 1704067200,
      );
      await _insertMemo(
        db,
        uid: 'local-only',
        content: 'local draft',
        createTimeSec: 1704067200,
      );
      await HttpOverrides.runWithHttpOverrides(() async {
        final source = container.read(shortcutSourceProvider)!;
        final views = shortcutsProvider(source);
        container.listen(views, (_, _) {});
        final view = (await container.read(views.future)).single;
        expect(view.selectionKey, 'users/demo/views/work');
        expect(view.isMemoView, isTrue);
        final selection = scopedShortcutMemosProvider((
          source: source,
          isMemoView: view.isMemoView,
          query: (
            searchQuery: '',
            state: 'NORMAL',
            tag: null,
            startTimeSec: null,
            endTimeSecExclusive: null,
            advancedFilters: AdvancedSearchFilters.empty,
            pageSize: 20,
            shortcutFilter: view.filter,
          ),
        ));
        container.listen(selection, (_, _) {});
        final result = await container.read(selection.future);
        expect(
          {for (final memo in result) memo.uid: memo.content},
          {'top': 'server top'},
        );
        expect(await db.getMemoByUid('reply'), isNull);
        server.memoStatus = HttpStatus.badRequest;
        container.invalidate(selection);
        await expectLater(container.read(selection.future), throwsException);
      }, _PassthroughHttpOverrides());
      // Comments are memos with a parent from 26.11.2: a View leaves them
      // out, as the web client of 26.11.2 does by default.
      const topLevel = '($date) && parent == null';
      expect(server.filters, [topLevel, topLevel]);
      expect(server.requests, [
        'GET /api/users/demo/views',
        'GET /api/memos',
        'GET /api/memos',
      ]);
    },
  );

  for (final fromDetail in [true, false]) {
    for (final (label, version, parentField, outcome) in [
      ('reply', '26.11.3', {'parent': 'memos/top'}, 'skip'),
      ('malformed parent', '26.11.3', {'parent': 123}, 'skip'),
      ('empty parent', '26.11.3', {'parent': ''}, 'skip'),
      ('null parent', '26.11.3', {'parent': null}, 'skip'),
      ('top-level', '26.11.3', <String, Object?>{}, 'cache'),
      (
        'unsent draft arrives during fetch',
        '26.11.3',
        <String, Object?>{},
        'draft',
      ),
      ('legacy UID cache', '0.30.0', {'parent': 'memos/top'}, 'cache'),
      // 26.11.0/.1 GetMemo also returns comments with `parent` set.
      ('26.11.1 reply', '26.11.1', {'parent': 'memos/top'}, 'skip'),
      ('26.11.1 top-level', '26.11.1', <String, Object?>{}, 'cache'),
    ]) {
      test('${fromDetail ? 'detail' : 'timeline'} UID open: $label', () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final dbName = uniqueDbName('uid_open');
        final db = AppDatabase(dbName: dbName);
        const uid = 'requested-uid';
        final server = await _FakeSearchServer.start(
          calendarDateFilter: version.startsWith('26.11.')
              ? 'not a list request'
              : null,
          memos: [
            {
              'name': 'memos/$uid',
              'creator': 'users/demo',
              'content': 'remote result',
              'visibility': 'PRIVATE',
              'state': 'NORMAL',
              'createTime': '2024-01-01T00:00:00Z',
              'updateTime': '2024-01-01T00:00:00Z',
              ...parentField,
            },
          ],
        );
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            appSessionProvider.overrideWith(
              (ref) => _TestSessionController(
                server.baseUrl,
                version: version,
                userName: 'users/demo',
              ),
            ),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await server.close();
          await db.close();
          await deleteTestDatabase(dbName);
        });
        const draft = {'uid': uid, 'content': 'unsent draft'};
        if (outcome == 'draft') {
          server.beforeGetMemo = () async {
            await _insertMemo(
              db,
              uid: uid,
              content: 'unsent draft',
              createTimeSec: 1704067200,
              syncState: 1,
            );
            await db.enqueueOutbox(type: 'update_memo', payload: draft);
          };
        }
        expect(await db.getMemoByUid(uid), isNull);
        final opened = await HttpOverrides.runWithHttpOverrides(() async {
          if (fromDetail) {
            return container
                .read(memoDetailControllerProvider)
                .resolveMemoForOpen(uid: uid);
          }
          final result = await container
              .read(memosListControllerProvider)
              .resolveMemoForOpen(uid: uid);
          expect(result.error != null, isFalse);
          return result.memo;
        }, _PassthroughHttpOverrides());
        expect(server.requests, ['GET ${server.prefix}/memos/$uid']);
        expect(server.servedUid, true);
        final row = await db.getMemoByUid(uid);
        final rows = await db.listMemos(limit: 10);
        if (outcome == 'skip') {
          expect(
            row,
            isNull,
            reason:
                'UID reply or malformed parent must not enter ordinary SQLite',
          );
          expect(rows, isEmpty);
          expect(opened, isNull);
        } else {
          final content = outcome == 'draft' ? 'unsent draft' : 'remote result';
          expect(row?['content'], content);
          expect(rows.single['uid'], uid);
          expect(opened?.content, content);
        }
        final queued = await db.listOutboxPending(limit: 10);
        if (outcome == 'draft') {
          expect(row?['sync_state'], 1);
          expect(jsonDecode(queued.single['payload'] as String), draft);
        } else {
          expect(queued, isEmpty);
        }
      });
    }
  }

  for (final filter in [
    '"work" in tags && created_ts >= now - duration("24h")',
    'tags.exists(t, t == "work") && created_ts >= now - duration("24h")',
  ]) {
    test('0.31 cannot update a View offline: $filter', () async {
      final dbName = uniqueDbName('view_shortcut');
      final db = AppDatabase(dbName: dbName);
      addTearDown(() async {
        await db.close();
        await deleteTestDatabase(dbName);
      });
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await _insertMemo(
        db,
        uid: 'match',
        content: '#work',
        tags: ['work'],
        createTimeSec: now - 3600,
      );
      await _insertMemo(
        db,
        uid: 'old',
        content: '#work',
        tags: ['work'],
        createTimeSec: now - 172800,
      );
      await _insertMemo(
        db,
        uid: 'other',
        content: '#other',
        tags: ['other'],
        createTimeSec: now - 3600,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          appSessionProvider.overrideWith(
            (ref) => _TestSessionController(
              Uri.parse('http://127.0.0.1:1'),
              version: '0.31.0',
              userName: 'users/demo',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final provider = scopedShortcutMemosProvider((
        source: container.read(shortcutSourceProvider)!,
        isMemoView: true,
        query: (
          searchQuery: '',
          state: 'NORMAL',
          tag: null,
          startTimeSec: null,
          endTimeSecExclusive: null,
          advancedFilters: AdvancedSearchFilters.empty,
          pageSize: 20,
          shortcutFilter: filter,
        ),
      ));
      container.listen(provider, (_, _) {});
      await HttpOverrides.runWithHttpOverrides(() async {
        await expectLater(container.read(provider.future), throwsException);
      }, _PassthroughHttpOverrides());
    });
  }

  test('time shortcuts apply timestamp ranges locally without network', () async {
    final dbName = uniqueDbName('timestamp_shortcut');
    final db = AppDatabase(dbName: dbName);
    addTearDown(() async {
      await db.close();
      await deleteTestDatabase(dbName);
    });
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await _insertMemo(
      db,
      uid: 'recent',
      content: 'recent',
      createTimeSec: nowSec - 3600,
    );
    await _insertMemo(
      db,
      uid: 'old',
      content: 'old',
      createTimeSec: nowSec - 172800,
    );
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        appSessionProvider.overrideWith(
          (ref) => _TestSessionController(Uri.parse('http://127.0.0.1:1')),
        ),
      ],
    );
    addTearDown(container.dispose);
    final results = await container.read(
      shortcutMemosProvider((
        searchQuery: '',
        state: 'NORMAL',
        tag: null,
        startTimeSec: null,
        endTimeSecExclusive: null,
        advancedFilters: AdvancedSearchFilters.empty,
        pageSize: 20,
        shortcutFilter:
            'updated_ts >= now - duration("24h") && created_ts < timestamp($nowSec)',
      )).future,
    );
    expect(results.map((memo) => memo.uid), ['recent']);
  });

  test(
    'remoteSearchMemosProvider merges local substring matches and filters remote nonmatches',
    () async {
      final dbName = uniqueDbName('remote_search_merge');
      final db = AppDatabase(dbName: dbName);
      final nowSec =
          DateTime.utc(2026, 4, 18, 6, 0).millisecondsSinceEpoch ~/ 1000;
      const phrase = '\u5728\u79e9\u5e8f\u4e2d\u5b89\u987f';

      await _insertMemo(
        db,
        uid: 'memo-local',
        content: phrase,
        createTimeSec: nowSec,
      );

      final server = await _FakeSearchServer.start(
        memos: const <Map<String, Object?>>[
          <String, Object?>{
            'name': 'memos/memo-remote',
            'creator': 'users/1',
            'content': 'remote unrelated',
            'visibility': 'PRIVATE',
            'pinned': false,
            'state': 'NORMAL',
            'createTime': '2026-04-18T06:00:00Z',
            'updateTime': '2026-04-18T06:00:00Z',
            'tags': <String>[],
            'attachments': <Object>[],
          },
        ],
      );
      addTearDown(() async {
        await server.close();
        await db.close();
        await deleteTestDatabase(dbName);
      });

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          appSessionProvider.overrideWith(
            (ref) => _TestSessionController(server.baseUrl),
          ),
        ],
      );
      addTearDown(container.dispose);

      final query = (
        searchQuery: '\u79e9\u5e8f',
        state: 'NORMAL',
        tag: null,
        startTimeSec: null,
        endTimeSecExclusive: null,
        advancedFilters: AdvancedSearchFilters.empty,
        pageSize: 20,
        sortOrder: MemoSortOrder.createDesc,
      );

      final results = await HttpOverrides.runWithHttpOverrides(
        () => container.read(remoteSearchMemosProvider(query).future),
        _PassthroughHttpOverrides(),
      );
      final uids = results.map((memo) => memo.uid).toList(growable: false);

      expect(uids, contains('memo-local'));
      expect(uids, isNot(contains('memo-remote')));
    },
  );

  test(
    'remoteSearchMemosProvider excludes remote-only memos outside current user scope',
    () async {
      final dbName = uniqueDbName('remote_search_user_scope');
      final db = AppDatabase(dbName: dbName);
      final server = await _FakeSearchServer.start(
        memos: const <Map<String, Object?>>[
          <String, Object?>{
            'name': 'memos/memo-mine',
            'creator': 'users/1',
            'content': 'scope needle owned',
            'visibility': 'PRIVATE',
            'pinned': false,
            'state': 'NORMAL',
            'createTime': '2026-04-18T06:00:00Z',
            'updateTime': '2026-04-18T06:00:00Z',
            'tags': <String>[],
            'attachments': <Object>[],
          },
          <String, Object?>{
            'name': 'memos/memo-other',
            'creator': 'users/2',
            'content': 'scope needle other',
            'visibility': 'PUBLIC',
            'pinned': false,
            'state': 'NORMAL',
            'createTime': '2026-04-18T06:01:00Z',
            'updateTime': '2026-04-18T06:01:00Z',
            'tags': <String>[],
            'attachments': <Object>[],
          },
          <String, Object?>{
            'name': 'memos/memo-missing-creator',
            'creator': '',
            'content': 'scope needle untrusted',
            'visibility': 'PUBLIC',
            'pinned': false,
            'state': 'NORMAL',
            'createTime': '2026-04-18T06:02:00Z',
            'updateTime': '2026-04-18T06:02:00Z',
            'tags': <String>[],
            'attachments': <Object>[],
          },
        ],
      );
      addTearDown(() async {
        await server.close();
        await db.close();
        await deleteTestDatabase(dbName);
      });

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          appSessionProvider.overrideWith(
            (ref) => _TestSessionController(server.baseUrl),
          ),
        ],
      );
      addTearDown(container.dispose);

      final query = (
        searchQuery: 'scope needle',
        state: 'NORMAL',
        tag: null,
        startTimeSec: null,
        endTimeSecExclusive: null,
        advancedFilters: AdvancedSearchFilters.empty,
        pageSize: 20,
        sortOrder: MemoSortOrder.createDesc,
      );

      final results = await HttpOverrides.runWithHttpOverrides(
        () => container.read(remoteSearchMemosProvider(query).future),
        _PassthroughHttpOverrides(),
      );
      final uids = results.map((memo) => memo.uid).toList(growable: false);

      expect(uids, contains('memo-mine'));
      expect(uids, isNot(contains('memo-other')));
      expect(uids, isNot(contains('memo-missing-creator')));
    },
  );

  test(
    'remoteSearchMemosProvider keeps local library matches when remote creator is not trusted',
    () async {
      final dbName = uniqueDbName('remote_search_local_scope');
      final db = AppDatabase(dbName: dbName);
      final nowSec =
          DateTime.utc(2026, 4, 18, 6, 0).millisecondsSinceEpoch ~/ 1000;

      await _insertMemo(
        db,
        uid: 'memo-local',
        content: 'local scope needle',
        createTimeSec: nowSec,
      );

      final server = await _FakeSearchServer.start(
        memos: const <Map<String, Object?>>[
          <String, Object?>{
            'name': 'memos/memo-local',
            'creator': 'users/2',
            'content': 'local scope needle',
            'visibility': 'PUBLIC',
            'pinned': false,
            'state': 'NORMAL',
            'createTime': '2026-04-18T06:00:00Z',
            'updateTime': '2026-04-18T06:00:00Z',
            'tags': <String>[],
            'attachments': <Object>[],
          },
        ],
      );
      addTearDown(() async {
        await server.close();
        await db.close();
        await deleteTestDatabase(dbName);
      });

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          appSessionProvider.overrideWith(
            (ref) => _TestSessionController(server.baseUrl),
          ),
        ],
      );
      addTearDown(container.dispose);

      final query = (
        searchQuery: 'scope needle',
        state: 'NORMAL',
        tag: null,
        startTimeSec: null,
        endTimeSecExclusive: null,
        advancedFilters: AdvancedSearchFilters.empty,
        pageSize: 20,
        sortOrder: MemoSortOrder.createDesc,
      );

      final results = await HttpOverrides.runWithHttpOverrides(
        () => container.read(remoteSearchMemosProvider(query).future),
        _PassthroughHttpOverrides(),
      );
      final uids = results.map((memo) => memo.uid).toList(growable: false);

      expect(uids, contains('memo-local'));
    },
  );

  test(
    'LinkMemoController uses the same substring semantics for remote search',
    () async {
      final dbName = uniqueDbName('link_memo_search_merge');
      final db = AppDatabase(dbName: dbName);
      final nowSec =
          DateTime.utc(2026, 4, 18, 7, 0).millisecondsSinceEpoch ~/ 1000;
      const phrase = '\u5728\u79e9\u5e8f\u4e2d\u5b89\u987f';

      await _insertMemo(
        db,
        uid: 'memo-local',
        content: phrase,
        createTimeSec: nowSec,
      );

      final server = await _FakeSearchServer.start(
        memos: const <Map<String, Object?>>[
          <String, Object?>{
            'name': 'memos/memo-remote',
            'creator': 'users/1',
            'content': 'remote unrelated',
            'visibility': 'PRIVATE',
            'pinned': false,
            'state': 'NORMAL',
            'createTime': '2026-04-18T07:00:00Z',
            'updateTime': '2026-04-18T07:00:00Z',
            'tags': <String>[],
            'attachments': <Object>[],
          },
        ],
      );
      addTearDown(() async {
        await server.close();
        await db.close();
        await deleteTestDatabase(dbName);
      });

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          appSessionProvider.overrideWith(
            (ref) => _TestSessionController(server.baseUrl),
          ),
        ],
      );
      addTearDown(container.dispose);

      final controller = container.read(linkMemoControllerProvider);
      final results = await HttpOverrides.runWithHttpOverrides(
        () => controller.loadMemos(query: '  \u79e9\u5e8f  '),
        _PassthroughHttpOverrides(),
      );
      final uids = results.map((memo) => memo.uid).toList(growable: false);

      expect(uids, contains('memo-local'));
      expect(uids, isNot(contains('memo-remote')));
    },
  );

  test(
    'memosStreamProvider still returns matches while the substring index backlog is only partially drained',
    () async {
      final dbName = uniqueDbName('memo_search_provider_dirty_backlog');
      final db = AppDatabase(dbName: dbName);
      final nowSec =
          DateTime.utc(2026, 4, 18, 8, 0).millisecondsSinceEpoch ~/ 1000;

      for (var index = 0; index < 70; index += 1) {
        final id = index.toString().padLeft(3, '0');
        await _insertMemo(
          db,
          uid: 'memo-$id',
          content: index == 69 ? 'provider needle body' : 'provider body $id',
          createTimeSec: nowSec + index,
        );
      }

      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(() async {
        container.dispose();
        await db.close();
        await deleteTestDatabase(dbName);
      });

      final query = (
        searchQuery: 'needle',
        state: 'NORMAL',
        tag: null,
        startTimeSec: null,
        endTimeSecExclusive: null,
        advancedFilters: AdvancedSearchFilters.empty,
        pageSize: 20,
        sortOrder: MemoSortOrder.createDesc,
      );

      final results = await container.read(memosStreamProvider(query).future);
      final uids = results.map((memo) => memo.uid).toList(growable: false);
      final dirtyCountRows = await (await db.db).rawQuery(
        'SELECT COUNT(*) AS c FROM memo_search_dirty;',
      );
      final dirtyValue = dirtyCountRows.first['c'];
      final dirtyCount = switch (dirtyValue) {
        int value => value,
        num value => value.toInt(),
        _ => int.tryParse(dirtyValue.toString()) ?? 0,
      };

      expect(uids, contains('memo-069'));
      expect(dirtyCount, greaterThan(0));
    },
  );
}

class _PassthroughHttpOverrides extends HttpOverrides {}

Future<void> _insertMemo(
  AppDatabase db, {
  required String uid,
  required String content,
  required int createTimeSec,
  List<String> tags = const [],
  int syncState = 0,
}) {
  return db.upsertMemo(
    uid: uid,
    content: content,
    visibility: 'PRIVATE',
    pinned: false,
    state: 'NORMAL',
    createTimeSec: createTimeSec,
    updateTimeSec: createTimeSec,
    tags: tags,
    attachments: const <Map<String, dynamic>>[],
    location: null,
    relationCount: 0,
    syncState: syncState,
    lastError: null,
  );
}

class _TestSessionController extends AppSessionController {
  _TestSessionController(
    Uri baseUrl, {
    String version = '0.27.0',
    String userName = 'users/1',
  }) : _account = Account(
         key: userName,
         baseUrl: baseUrl,
         personalAccessToken: 'test-pat',
         user: User(
           name: userName,
           username: 'demo',
           displayName: 'Demo User',
           avatarUrl: '',
           description: '',
         ),
         instanceProfile: InstanceProfile(
           version: version,
           mode: '',
           instanceUrl: '',
           owner: '',
         ),
       ),
       super(const AsyncValue.loading()) {
    state = AsyncValue.data(
      AppSessionState(accounts: [_account], currentKey: _account.key),
    );
  }

  final Account _account;

  void setEndpoint(Uri baseUrl) {
    final account = Account(
      key: _account.key,
      baseUrl: baseUrl,
      personalAccessToken: _account.personalAccessToken,
      user: _account.user,
      instanceProfile: _account.instanceProfile,
    );
    state = AsyncValue.data(
      AppSessionState(accounts: [account], currentKey: account.key),
    );
  }

  @override
  Future<void> addAccountWithPat({
    required Uri baseUrl,
    required String personalAccessToken,
    bool? useLegacyApiOverride,
    String? serverVersionOverride,
  }) async {}

  @override
  Future<void> addAccountWithPassword({
    required Uri baseUrl,
    required String username,
    required String password,
    required bool useLegacyApi,
    String? serverVersionOverride,
  }) async {}

  @override
  Future<InstanceProfile> detectCurrentAccountInstanceProfile() async {
    return _account.instanceProfile;
  }

  @override
  Future<void> refreshCurrentUser({bool ignoreErrors = true}) async {}

  @override
  Future<void> reloadFromStorage() async {}

  @override
  Future<void> removeAccount(String accountKey) async {}

  @override
  bool resolveUseLegacyApiForAccount({
    required Account account,
    required bool globalDefault,
  }) {
    return false;
  }

  @override
  InstanceProfile resolveEffectiveInstanceProfileForAccount({
    required Account account,
  }) {
    return account.instanceProfile;
  }

  @override
  String resolveEffectiveServerVersionForAccount({required Account account}) {
    return account.instanceProfile.version;
  }

  @override
  Future<void> setCurrentAccountServerVersionOverride(String? version) async {}

  @override
  Future<void> setCurrentAccountUseLegacyApiOverride(bool value) async {}

  @override
  Future<void> setCurrentKey(String? key) async {}

  @override
  Future<void> switchAccount(String accountKey) async {}

  @override
  Future<void> switchWorkspace(String workspaceKey) async {}
}

class _FakeSearchServer {
  _FakeSearchServer._(
    this._server,
    this.memos,
    this.views,
    this.calendarDateFilter,
  );

  final bool views;
  final String? calendarDateFilter;
  String get prefix => calendarDateFilter == null ? '/api/v1' : '/api';
  Future<void>? viewsReady;
  String viewTitle = 'Server work';
  final requests = <String>[];

  final HttpServer _server;
  final List<Map<String, Object?>> memos;
  final filters = <String?>[];
  Future<void> Function()? beforeGetMemo;
  bool servedUid = false;
  int memoStatus = HttpStatus.ok;

  /// When set, ListMemos serves these pages in order, linked by
  /// `nextPageToken` (`page-1`, `page-2`, ...), whatever page size is asked.
  List<List<Map<String, Object?>>>? pages;

  /// Makes every page answer with its own token, as a broken server would.
  bool repeatsPageToken = false;
  final pageTokens = <String?>[];

  Uri get baseUrl => Uri.parse('http://127.0.0.1:${_server.port}');

  static Future<_FakeSearchServer> start({
    required List<Map<String, Object?>> memos,
    bool views = false,
    String? calendarDateFilter,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final harness = _FakeSearchServer._(
      server,
      memos,
      views,
      calendarDateFilter,
    );
    server.listen(harness._handleRequest);
    return harness;
  }

  Future<void> close() async {
    await _server.close(force: true);
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();

    requests.add('${request.method} ${request.uri.path}');
    if (views &&
        request.method == 'DELETE' &&
        request.uri.path == '$prefix/users/demo/views/work') {
      await _writeJson(request.response, <String, Object?>{});
      return;
    }
    if (views &&
        request.method == 'POST' &&
        request.uri.path == '$prefix/users/demo/views') {
      final json = jsonDecode(body) as Map<String, dynamic>;
      await _writeJson(request.response, {
        'name': 'users/demo/views/created',
        'title': json['title'],
        'filter': json['filter'],
      });
      return;
    }
    if (views &&
        request.method == 'PATCH' &&
        request.uri.path == '$prefix/users/demo/views/work') {
      final json = jsonDecode(body) as Map<String, dynamic>;
      viewTitle = json['title'] as String;
      await _writeJson(request.response, {
        'name': 'users/demo/views/work',
        'title': viewTitle,
        'filter': '"work" in tags',
      });
      return;
    }
    if (views &&
        request.method == 'GET' &&
        request.uri.path == '$prefix/users/demo/views') {
      await viewsReady;
      await _writeJson(request.response, {
        'memoViews': [
          {
            'name': 'users/demo/views/work',
            'title': viewTitle,
            'filter': calendarDateFilter ?? '"work" in tags',
          },
        ],
      });
      return;
    }
    if (request.method == 'GET' &&
        request.uri.path == '$prefix/memos/requested-uid') {
      expect(
        request.headers.value(HttpHeaders.authorizationHeader)?.isNotEmpty,
        isTrue,
      );
      await beforeGetMemo?.call();
      servedUid = true;
      await _writeJson(request.response, memos.single);
      return;
    }
    if (request.method == 'GET' && request.uri.path == '$prefix/memos') {
      final filter = request.uri.queryParameters['filter'];
      filters.add(filter);
      final pages = this.pages;
      if (pages != null) {
        final token = request.uri.queryParameters['pageToken'];
        pageTokens.add(token);
        final index = token == null ? 0 : int.parse(token.split('-').last);
        final next = repeatsPageToken ? index : index + 1;
        await _writeJson(request.response, <String, Object?>{
          'memos': pages[index],
          'nextPageToken': next < pages.length ? 'page-$next' : '',
        });
        return;
      }
      await _writeJson(request.response, <String, Object?>{
        'memos': calendarDateFilter == null
            ? memos
            : filter == calendarDateFilter
            ? memos
                  .where(
                    (memo) => (memo['createTime']! as String).startsWith(
                      '2024-01-01',
                    ),
                  )
                  .toList()
            // 26.11.2 and later: the same View, top-level memos only.
            : filter == '($calendarDateFilter) && parent == null'
            ? memos
                  .where(
                    (memo) =>
                        (memo['createTime']! as String).startsWith(
                          '2024-01-01',
                        ) &&
                        memo['parent'] == null,
                  )
                  .toList()
            : [],
        'nextPageToken': '',
      }, statusCode: memoStatus);
      return;
    }

    await _writeJson(request.response, <String, Object?>{
      'error': 'Unhandled route',
      'method': request.method,
      'path': request.uri.path,
    }, statusCode: HttpStatus.notFound);
  }
}

Future<void> _writeJson(
  HttpResponse response,
  Object payload, {
  int statusCode = HttpStatus.ok,
}) async {
  response.statusCode = statusCode;
  response.headers.contentType = ContentType.json;
  response.write(jsonEncode(payload));
  await response.close();
}
