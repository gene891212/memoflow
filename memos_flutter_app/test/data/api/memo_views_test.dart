import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/memos_pilot_writes.dart';

void main() {
  test(
    '26.10.0 lists an existing date View and applies its exact CEL on the server',
    () async {
      const filter = '  created_ts >= timestamp("2026-10-01T00:00:00Z")  ';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final paths = <String>[];
      server.listen((request) async {
        paths.add(request.uri.path);
        final response = request.response;
        final query = request.uri.queryParameters;
        response.headers.contentType = ContentType.json;
        Object result = {};
        switch (request.uri.path) {
          case '/api/users/demo/views':
            result = {
              'memoViews': [
                {
                  'name': 'users/demo/views/october',
                  'title': 'October',
                  'filter': filter,
                },
              ],
            };
          case '/api/memos':
            expect(query.containsKey('page_size'), isFalse);
            expect(query.containsKey('parent'), isFalse);
            result = {
              'memos': [
                if (query['filter'] == null || query['filter'] == filter)
                  {
                    'name': 'memos/october',
                    'content': 'October',
                    'state': 'NORMAL',
                  },
                if (query['filter'] == null)
                  {
                    'name': 'memos/september',
                    'content': 'September',
                    'state': 'NORMAL',
                  },
              ],
            };
          default:
            response.statusCode = 410;
        }
        response.write(jsonEncode(result));
        await response.close();
      });
      final api = MemoApiFacade.authenticated(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        personalAccessToken: 'fixture',
        version: MemoApiVersion.v2610,
        // The released app writes Views (phase 4b; see
        // memo_view_writes_families_test.dart). With the switch off the
        // API still refuses them before any request.
        pilotWrites: const MemosPilotWrites(),
      );
      final view = (await api.listShortcuts(userName: 'users/demo')).single;
      await expectLater(
        api.createShortcut(
          userName: 'users/demo',
          title: 'New',
          filter: filter,
        ),
        throwsUnsupportedError,
      );
      await expectLater(
        api.updateShortcut(
          userName: 'users/demo',
          shortcut: view,
          title: 'Renamed',
          filter: filter,
        ),
        throwsUnsupportedError,
      );
      await expectLater(
        api.deleteShortcut(userName: 'users/demo', shortcut: view),
        throwsUnsupportedError,
      );
      expect(view.filter, filter);
      expect(
        (await api.listMemos(
          pageSize: 10,
          filter: view.filter,
          filterIsServerCel: true,
        )).$1.map((memo) => memo.uid),
        ['october'],
      );
      expect(
        (await api.listMemos(
          pageSize: 10,
          filter: 'created_ts > timestamp("2026-11-01T00:00:00Z")',
          filterIsServerCel: true,
        )).$1,
        isEmpty,
      );
      expect((await api.listMemos(pageSize: 10)).$1.map((memo) => memo.uid), [
        'october',
        'september',
      ]);
      expect(paths, [
        '/api/users/demo/views',
        '/api/memos',
        '/api/memos',
        '/api/memos',
      ]);
    },
  );

  for (final (label, fields) in <(String, Map<String, Object?>)>[
    ('missing', {}),
    ('null', {'filter': null}),
    ('non-string', {'filter': 42}),
    ('empty', {'filter': ''}),
    ('whitespace', {'filter': ' \t\n '}),
  ]) {
    test('0.31 list rejects a $label View filter explicitly', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <String>[];
      server.listen((request) async {
        requests.add(request.uri.path);
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'memoViews': [
              {'name': 'users/demo/views/sample', 'title': 'Sample', ...fields},
            ],
          }),
        );
        await request.response.close();
      });
      final api = MemoApiFacade.authenticated(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        personalAccessToken: 'fixture',
        version: MemoApiVersion.v031,
      );
      await expectLater(
        api.listShortcuts(userName: 'users/demo'),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('filter'),
          ),
        ),
      );
      expect(requests, ['/api/v1/users/demo/views']);
    });
  }

  test('0.31 Views use name and preserve exact CEL and icon on rename', () async {
    const user = 'users/demo';
    const path = '/api/v1/$user/views';
    const name = '$user/views/recent';
    const raw =
        '  created_ts >= timestamp("2024-01-01T00:00:00Z") && pinned == true  ';
    final requests = <(String, String, Map<String, String>, Object?)>[];
    var view = <String, Object?>{};
    var reads = 0;
    var includeCreatedFilter = true;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final input = await utf8.decoder.bind(request).join();
      final body = input.isEmpty
          ? null
          : jsonDecode(input) as Map<String, dynamic>;
      requests.add((
        request.method,
        request.uri.path,
        request.uri.queryParameters,
        body,
      ));
      Object result = {};
      if (request.uri.path != path && request.uri.path != '$path/recent') {
        request.response.statusCode = 404;
      } else if (request.method == 'GET') {
        if (reads++ != 0) {
          result = {
            'memoViews': view.isEmpty ? [] : [view],
          };
        }
      } else if (request.method == 'POST') {
        view = {
          'name': name,
          'title': body!['title'],
          'filter': raw,
          'icon': 'fixture-icon',
        };
        result = includeCreatedFilter
            ? view
            : (Map<String, Object?>.of(view)..remove('filter'));
      } else if (request.method == 'PATCH') {
        view.addAll(body!);
        result = view;
      } else if (request.method == 'DELETE') {
        view.clear();
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(result));
      await request.response.close();
    });
    final api = MemoApiFacade.authenticated(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      personalAccessToken: 'fixture',
      version: MemoApiVersion.v031,
    );
    expect(await api.listShortcuts(userName: user), isEmpty);
    expect(await api.listShortcuts(userName: user), isEmpty);
    final created = await api.createShortcut(
      userName: user,
      title: 'Recent',
      filter: 'tag in ["work", "notes"] && created_ts >= now() - 86400',
    );
    expect(created.name, name);
    expect(created.shortcutId, 'recent');
    expect(requests.last.$4, {
      'title': 'Recent',
      'filter':
          '("work" in tags || "notes" in tags) && created_ts >= now - duration("86400s")',
    });
    final original = (await api.listShortcuts(userName: user)).single;
    expect(original.filter, raw);
    final renamed = await api.updateShortcut(
      userName: user,
      shortcut: original,
      title: 'Renamed',
      filter: original.filter,
    );
    expect(requests.last.$3, {'updateMask': 'title'});
    expect(requests.last.$4, {'name': name, 'title': 'Renamed'});
    expect(renamed.filter, raw);
    expect(view['icon'], 'fixture-icon');
    await api.updateShortcut(
      userName: user,
      shortcut: renamed,
      title: renamed.title,
      filter: 'created_ts >= 1704067200',
    );
    expect(requests.last.$3, {'updateMask': 'title,filter'});
    expect(requests.last.$4, {
      'name': name,
      'title': 'Renamed',
      'filter': 'created_ts >= timestamp(1704067200)',
    });
    expect(view['icon'], 'fixture-icon');
    await api.deleteShortcut(userName: user, shortcut: renamed);
    expect(await api.listShortcuts(userName: user), isEmpty);
    includeCreatedFilter = false;
    final sparse = await api.createShortcut(
      userName: user,
      title: 'Recent',
      filter: 'tag in ["Work"]',
    );
    expect(sparse.filter, '"Work" in tags');
    expect(requests.map((r) => '${r.$1} ${r.$2}'), [
      'GET $path',
      'GET $path',
      'POST $path',
      'GET $path',
      'PATCH $path/recent',
      'PATCH $path/recent',
      'DELETE $path/recent',
      'GET $path',
      'POST $path',
    ]);
  });
}
