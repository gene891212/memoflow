import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/shortcut.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/state/settings/user_settings_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

import '../../data/api/support/fake_memos_rest_server.dart';

/// The saved Views (0.31 and 26.x) or shortcuts (0.30) of `users/demo`, as
/// the release keeps them: List, Create, Update, Delete, and from 26.11.2
/// `views:reorder`, which refuses a list that is not every View once
/// (`user_service_memo_views.go@26.11.3`, FailedPrecondition).
class _ViewStore {
  _ViewStore(this.reported);

  final String reported;
  final views = <Map<String, Object?>>[];
  var _next = 0;

  bool get usesViews => reported != '0.30.0';
  String get collection => usesViews ? 'views' : 'shortcuts';
  bool get reorders => reported == '26.11.2' || reported == '26.11.3';

  void add(String id, String title, String filter) => views.add({
    'name': 'users/demo/$collection/$id',
    if (!usesViews) 'id': id,
    'title': title,
    'filter': filter,
  });

  Object? handle(RecordedRequest request) {
    final route = request.route!;
    final list = 'users/demo/$collection';
    if (route == list && request.method == 'GET') {
      return {(usesViews ? 'memoViews' : 'shortcuts'): views};
    }
    if (route == list && request.method == 'POST') {
      final body = request.jsonBody;
      final id = 'v${++_next}';
      add(id, body['title'] as String, body['filter'] as String);
      return views.last;
    }
    if (route == 'users/demo/views:reorder' &&
        reorders &&
        request.method == 'POST') {
      final names = (request.jsonBody['names'] as List).cast<String>();
      final known = {for (final view in views) view['name']};
      if (names.length != known.length || !known.containsAll(names)) {
        return const FakeReply({
          'code': 9,
          'message':
              "names must list each of the user's memo views exactly once",
        }, status: HttpStatus.badRequest);
      }
      views.sort(
        (a, b) =>
            names.indexOf(a['name']! as String) -
            names.indexOf(b['name']! as String),
      );
      return {'memoViews': views};
    }
    if (route.startsWith('$list/')) {
      final index = views.indexWhere((view) => view['name'] == route);
      if (index < 0) return null;
      if (request.method == 'DELETE') {
        views.removeAt(index);
        return <String, Object?>{};
      }
      if (request.method == 'PATCH') {
        final body = request.jsonBody;
        final mask = request.query['updateMask']!.split(',');
        views[index] = {
          ...views[index],
          for (final field in mask) field: body[field],
        };
        return views[index];
      }
    }
    return null;
  }
}

class _Session extends AppSessionController {
  _Session(this.account)
    : super(
        AsyncValue.data(
          AppSessionState(accounts: [account], currentKey: account.key),
        ),
      );

  final Account account;

  void signOut() => state = const AsyncValue.data(
    AppSessionState(accounts: [], currentKey: null),
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  String resolveEffectiveServerVersionForAccount({required Account account}) =>
      account.instanceProfile.version;
}

Account _account(Uri baseUrl, String version) => Account(
  key: 'users/demo',
  baseUrl: baseUrl,
  personalAccessToken: 'fixture-pat',
  user: const User(
    name: 'users/demo',
    username: 'demo',
    displayName: 'Demo',
    avatarUrl: '',
    description: '',
  ),
  instanceProfile: InstanceProfile(
    version: version,
    mode: '',
    instanceUrl: '',
    owner: '',
  ),
);

Future<({FakeMemosRestServer server, _ViewStore store, ProviderContainer c})>
_start(String reported) async {
  FlutterSecureStorage.setMockInitialValues({});
  addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
  final store = _ViewStore(reported);
  final server = await FakeMemosRestServer.start(reported, store.handle);
  addTearDown(server.close);
  final container = ProviderContainer(
    overrides: [
      // The plain store on every platform: the test is about the requests.
      secureStorageProvider.overrideWithValue(const FlutterSecureStorage()),
      appSessionProvider.overrideWith(
        (ref) => _Session(_account(server.baseUrl, reported)),
      ),
    ],
  );
  addTearDown(container.dispose);
  return (server: server, store: store, c: container);
}

Future<List<Shortcut>> _views(ProviderContainer c) async {
  final provider = shortcutsProvider(c.read(shortcutSourceProvider));
  c.listen(provider, (_, _) {});
  return c.read(provider.future);
}

List<String> _writes(FakeMemosRestServer server) => [
  for (final request in server.requests)
    if (request.method != 'GET')
      [
        request.line,
        if (request.query.isNotEmpty)
          (request.query.entries.map((e) => '${e.key}=${e.value}').toList()
                ..sort())
              .join('&'),
        if (request.rawBody.isNotEmpty) request.rawBody,
      ].join(' '),
];

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  // 0.30 is the control: shortcuts, written as before.
  for (final reported in [
    '0.30.0',
    '0.31.0',
    '26.10.0',
    '26.11.1',
    '26.11.3',
  ]) {
    for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
      test('$reported on ${platform.name}: a View is created, renamed, '
          'changed and deleted on the server', () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await _start(reported);
        final store = f.store;
        final p = f.server.prefix;
        final views = '$p/users/demo/${store.collection}';
        final actions = f.c.read(shortcutActionsProvider);
        final source = f.c.read(shortcutSourceProvider);
        // The editor's own dialect: 0.31 and later get CEL membership.
        const filter = 'tag in ["work"]';
        final serverFilter = store.usesViews ? '"work" in tags' : filter;

        expect(await _views(f.c), isEmpty);
        final created = await actions.save(
          source: source,
          title: 'Work',
          filter: filter,
        );
        expect(created.isLocal, isFalse);
        expect(created.name, 'users/demo/${store.collection}/v1');
        expect((await _views(f.c)).single.title, 'Work');

        final renamed = await actions.save(
          source: source,
          shortcut: created,
          title: 'Job',
          filter: created.filter,
        );
        expect(renamed.title, 'Job');
        await actions.save(
          source: source,
          shortcut: renamed,
          title: 'Job',
          filter: 'tag in ["job"]',
        );
        await actions.delete(renamed, source: source);
        expect(store.views, isEmpty);
        expect(await _views(f.c), isEmpty);

        final id = store.usesViews ? '' : '"id":"v1",';
        expect(_writes(f.server), [
          'POST $views {"title":"Work","filter":${_json(serverFilter)}}',
          // A rename sends only the title; 0.30 also names the shortcut id
          // and the snake_case mask, as it always did.
          if (store.usesViews)
            'PATCH $views/v1 updateMask=title '
                '{"name":"users/demo/views/v1","title":"Job"}'
          else
            'PATCH $views/v1 updateMask=title&update_mask=title '
                '{"name":"users/demo/shortcuts/v1",$id"title":"Job"}',
          if (store.usesViews)
            'PATCH $views/v1 updateMask=title,filter '
                '{"name":"users/demo/views/v1","title":"Job",'
                '"filter":"\\"job\\" in tags"}'
          else
            'PATCH $views/v1 updateMask=title,filter&update_mask=title,filter '
                '{"name":"users/demo/shortcuts/v1",$id"title":"Job",'
                '"filter":"tag in [\\"job\\"]"}',
          'DELETE $views/v1',
        ]);
        expect(f.server.goneRequests, isEmpty);
      });
    }
  }

  for (final reported in ['26.11.2', '26.11.3']) {
    for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
      test('$reported on ${platform.name}: server Views are put in a new '
          'order, Views kept on the device are left out', () async {
        debugDefaultTargetPlatformOverride = platform;
        final f = await _start(reported);
        f.store
          ..add('a', 'A', 'pinned')
          ..add('b', 'B', 'pinned')
          ..add('c', 'C', 'pinned');
        final actions = f.c.read(shortcutActionsProvider);
        final source = f.c.read(shortcutSourceProvider);
        final listed = await _views(f.c);
        expect(actions.canReorder(source), isTrue);

        final ordered = await actions.reorder(
          source: source,
          views: [
            listed[2],
            const Shortcut(
              name: 'local/x',
              id: 'x',
              title: 'Mine',
              filter: 'pinned',
            ),
            listed[0],
            listed[1],
          ],
        );

        expect([for (final view in ordered) view.title], ['C', 'A', 'B']);
        expect(_writes(f.server), [
          'POST /api/users/demo/views:reorder '
              '{"names":["users/demo/views/c","users/demo/views/a",'
              '"users/demo/views/b"]}',
        ]);
        expect(
          [for (final view in await _views(f.c)) view.title],
          ['C', 'A', 'B'],
        );
      });
    }
  }

  test('26.11.3: a View added on another device makes the server refuse '
      'the order; nothing else is sent and the list is read again', () async {
    final f = await _start('26.11.3');
    f.store
      ..add('a', 'A', 'pinned')
      ..add('b', 'B', 'pinned');
    final actions = f.c.read(shortcutActionsProvider);
    final source = f.c.read(shortcutSourceProvider);
    final listed = await _views(f.c);
    f.store.add('c', 'From the phone', 'pinned');

    await expectLater(
      actions.reorder(source: source, views: listed.reversed.toList()),
      throwsA(isA<Exception>()),
    );

    expect(_writes(f.server), hasLength(1));
    f.server.requests.clear();
    expect(await _views(f.c), hasLength(3));
    expect(f.server.lines, ['GET /api/users/demo/views']);
  });

  for (final reported in ['0.30.0', '0.31.0', '26.10.0', '26.11.1']) {
    test('$reported: Views are not reordered, nothing is sent', () async {
      final f = await _start(reported);
      f.store
        ..add('a', 'A', 'pinned')
        ..add('b', 'B', 'pinned');
      final actions = f.c.read(shortcutActionsProvider);
      final source = f.c.read(shortcutSourceProvider);
      final listed = await _views(f.c);
      f.server.requests.clear();

      expect(actions.canReorder(source), isFalse);
      await expectLater(
        actions.reorder(source: source, views: listed.reversed.toList()),
        throwsUnsupportedError,
      );
      expect(f.server.requests, isEmpty);
    });
  }

  test('26.11.3: an order made for an account that was left is not '
      'sent', () async {
    final f = await _start('26.11.3');
    f.store
      ..add('a', 'A', 'pinned')
      ..add('b', 'B', 'pinned');
    final actions = f.c.read(shortcutActionsProvider);
    final source = f.c.read(shortcutSourceProvider);
    final listed = await _views(f.c);
    f.server.requests.clear();
    (f.c.read(appSessionProvider.notifier) as _Session).signOut();

    await expectLater(
      actions.reorder(source: source, views: listed.reversed.toList()),
      throwsStateError,
    );
    expect(f.server.requests, isEmpty);
  });
}

String _json(String value) =>
    '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
