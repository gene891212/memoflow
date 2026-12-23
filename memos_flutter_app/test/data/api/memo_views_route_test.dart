import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/models/shortcut.dart';

import 'support/fake_memos_rest_server.dart';

const _user = 'users/demo';
const _filter = 'created_ts >= timestamp("2026-10-01T00:00:00Z")';

const _viewFamilies = <String>[
  '0.31.0',
  '26.10.0',
  '26.11.1',
  '26.11.2',
  '26.11.3',
];

FakeReply _invalid(String message) =>
    FakeReply({'code': 3, 'message': message}, status: HttpStatus.badRequest);

const _notFound = FakeReply({
  'code': 5,
  'message': 'memo view not found',
}, status: HttpStatus.notFound);

/// The saved Views of one user as upstream `user_service_memo_views.go`
/// serves them: 0.31 under `/api/v1`, 26.x under `/api`, and
/// `views:reorder` from 26.11.2.
class _ViewServer {
  _ViewServer(this.reported);

  final String reported;
  late final FakeMemosRestServer server;
  final views = <Map<String, Object?>>[
    {'name': '$_user/views/a', 'title': 'A', 'filter': 'pinned'},
    {
      'name': '$_user/views/b',
      'title': 'B',
      'filter': _filter,
      'icon': {'emoji': '\u{1F4C5}'},
    },
    {'name': '$_user/views/c', 'title': 'C', 'filter': '"work" in tags'},
  ];
  var _created = 0;

  bool get hasReorder => reported == '26.11.2' || reported == '26.11.3';

  static Future<_ViewServer> start(String reported) async {
    final fake = _ViewServer(reported);
    fake.server = await FakeMemosRestServer.start(reported, fake._handle);
    return fake;
  }

  Object? _handle(RecordedRequest request) {
    final route = request.route!;
    const collection = '$_user/views';
    if (route == collection && request.method == 'GET') {
      return {'memoViews': views};
    }
    if (route == collection && request.method == 'POST') {
      final body = request.jsonBody;
      if ((body['title'] as String? ?? '').isEmpty) {
        return _invalid('title is required');
      }
      if ((body['filter'] as String? ?? '').isEmpty) {
        return _invalid('invalid filter: filter cannot be empty');
      }
      final view = <String, Object?>{
        'name': '$collection/new${++_created}',
        'title': body['title'],
        'filter': body['filter'],
      };
      views.add(view);
      return view;
    }
    if (route == '$collection:reorder' && request.method == 'POST') {
      if (!hasReorder) return null;
      final names = (request.jsonBody['names'] as List).cast<String>();
      final known = views.map((view) => view['name']).toSet();
      if (names.length != known.length ||
          names.toSet().length != names.length ||
          !names.every(known.contains)) {
        return const FakeReply({
          'code': 9,
          'message':
              "names must list each of the user's memo views exactly once",
        }, status: HttpStatus.badRequest);
      }
      final reordered = [
        for (final name in names)
          views.firstWhere((view) => view['name'] == name),
      ];
      views
        ..clear()
        ..addAll(reordered);
      return {'memoViews': views};
    }
    if (!route.startsWith('$collection/')) return null;
    final index = views.indexWhere((view) => view['name'] == route);
    if (index < 0) return _notFound;
    if (request.method == 'DELETE') {
      views.removeAt(index);
      return <String, Object?>{};
    }
    if (request.method != 'PATCH') return null;
    final mask = (request.query['updateMask'] ?? '').split(',')
      ..removeWhere((path) => path.isEmpty);
    if (mask.isEmpty) return _invalid('update mask is required');
    for (final path in mask) {
      if (path != 'title' && path != 'filter' && path != 'icon') {
        return _invalid('unsupported update mask path: $path');
      }
      final value = request.jsonBody[path];
      if (path != 'icon' && (value is! String || value.isEmpty)) {
        return _invalid('$path is required');
      }
      views[index][path] = value;
    }
    return views[index];
  }
}

const _viewWrites = MemosPilotWrites(views: true);

void main() {
  for (final reported in _viewFamilies) {
    group('$reported Views', () {
      late _ViewServer fake;
      late FakeMemosRestServer server;
      late String collection;
      setUp(() async {
        fake = await _ViewServer.start(reported);
        server = fake.server;
        collection = '${server.prefix}/$_user/views';
        addTearDown(server.close);
      });

      test('lists every saved View in the server order', () async {
        final views = await server
            .api(writes: _viewWrites)
            .listShortcuts(userName: _user);

        expect(views.map((view) => view.name), [
          '$_user/views/a',
          '$_user/views/b',
          '$_user/views/c',
        ]);
        expect(views.every((view) => view.isMemoView), isTrue);
        expect(views[1].filter, _filter);
        expect(server.lines, ['GET $collection']);
        expect(server.requests.single.query, isEmpty);
      });

      test('creates a View', () async {
        final created = await server
            .api(writes: _viewWrites)
            .createShortcut(
              userName: _user,
              title: ' October ',
              filter: _filter,
            );

        expect(created.name, '$_user/views/new1');
        expect(created.title, 'October');
        expect(created.filter, _filter);
        final request = server.requests.single;
        expect(request.line, 'POST $collection');
        expect(request.query, isEmpty);
        expect(request.jsonBody, {'title': 'October', 'filter': _filter});
        expect(server.goneRequests, isEmpty);
      });

      test('renames a View without resending its filter or icon', () async {
        final api = server.api(writes: _viewWrites);
        final view = (await api.listShortcuts(userName: _user))[1];

        final renamed = await api.updateShortcut(
          userName: _user,
          shortcut: view,
          title: 'Autumn',
          filter: view.filter,
        );

        expect(renamed.title, 'Autumn');
        expect(renamed.filter, _filter);
        final request = server.requests.last;
        expect(request.line, 'PATCH $collection/b');
        expect(request.query, {'updateMask': 'title'});
        expect(request.jsonBody, {'name': '$_user/views/b', 'title': 'Autumn'});
        expect(fake.views[1]['icon'], {'emoji': '\u{1F4C5}'});
        expect(server.goneRequests, isEmpty);
      });

      test('changes the filter of a View', () async {
        final api = server.api(writes: _viewWrites);
        final view = (await api.listShortcuts(userName: _user)).first;

        final updated = await api.updateShortcut(
          userName: _user,
          shortcut: view,
          title: view.title,
          filter: 'pinned == true',
        );

        expect(updated.filter, 'pinned == true');
        final request = server.requests.last;
        expect(request.line, 'PATCH $collection/a');
        expect(request.query, {'updateMask': 'title,filter'});
        expect(request.jsonBody, {
          'name': '$_user/views/a',
          'title': 'A',
          'filter': 'pinned == true',
        });
      });

      test('deletes a View', () async {
        final api = server.api(writes: _viewWrites);
        final view = (await api.listShortcuts(userName: _user)).first;

        await api.deleteShortcut(userName: _user, shortcut: view);

        expect(server.requests.last.line, 'DELETE $collection/a');
        expect(server.requests.last.rawBody, isEmpty);
        expect((await api.listShortcuts(userName: _user)).map((v) => v.title), [
          'B',
          'C',
        ]);
        expect(server.goneRequests, isEmpty);
      });

      test('refuses a View name that is not under the user', () async {
        final api = server.api(writes: _viewWrites);
        const foreign = Shortcut(
          name: 'users/other/views/a',
          id: '',
          title: 'A',
          filter: 'pinned',
        );

        await expectLater(
          api.deleteShortcut(userName: _user, shortcut: foreign),
          throwsArgumentError,
        );
        await expectLater(
          api.updateShortcut(
            userName: _user,
            shortcut: foreign,
            title: 'B',
            filter: 'pinned',
          ),
          throwsArgumentError,
        );

        expect(server.requests, isEmpty);
      });

      if (reported == '26.11.2' || reported == '26.11.3') {
        test('reorders the Views with views:reorder', () async {
          final api = server.api(writes: _viewWrites);
          expect(api.supportsMemoViewReorder, isTrue);

          final reordered = await api.reorderMemoViews(
            userName: _user,
            names: const ['$_user/views/c', '$_user/views/a', '$_user/views/b'],
          );

          expect(reordered.map((view) => view.title), ['C', 'A', 'B']);
          final request = server.requests.single;
          expect(request.line, 'POST /api/$_user/views:reorder');
          expect(request.query, isEmpty);
          expect(request.jsonBody, {
            'names': ['$_user/views/c', '$_user/views/a', '$_user/views/b'],
          });
          expect(
            (await api.listShortcuts(userName: _user)).map((v) => v.title),
            ['C', 'A', 'B'],
          );
        });

        test('a reorder that misses a View another device added is '
            'refused by the server and changes nothing', () async {
          final api = server.api(writes: _viewWrites);

          await expectLater(
            api.reorderMemoViews(
              userName: _user,
              names: const ['$_user/views/b', '$_user/views/a'],
            ),
            throwsA(
              isA<Exception>().having(
                (error) => '$error',
                'status',
                contains('400'),
              ),
            ),
          );

          expect(
            (await api.listShortcuts(userName: _user)).map((v) => v.title),
            ['A', 'B', 'C'],
          );
        });

        test('refuses repeated or foreign names before any request', () async {
          final api = server.api(writes: _viewWrites);

          for (final names in const [
            ['$_user/views/a', '$_user/views/a'],
            ['users/other/views/a'],
            ['$_user/views/'],
            ['$_user/views/a/b'],
          ]) {
            await expectLater(
              api.reorderMemoViews(userName: _user, names: names),
              throwsArgumentError,
              reason: '$names',
            );
          }

          expect(server.requests, isEmpty);
        });
      } else {
        test('has no reorder call', () async {
          final api = server.api(writes: _viewWrites);
          expect(api.supportsMemoViewReorder, isFalse);

          await expectLater(
            api.reorderMemoViews(
              userName: _user,
              names: const [
                '$_user/views/c',
                '$_user/views/a',
                '$_user/views/b',
              ],
            ),
            throwsUnsupportedError,
          );

          expect(server.requests, isEmpty);
        });
      }
    });
  }

  test('0.30.0 keeps shortcuts and has no View reorder', () async {
    final server = await FakeMemosRestServer.start('0.30.0', (request) {
      if (request.route == '$_user/shortcuts' && request.method == 'GET') {
        return {
          'shortcuts': [
            {
              'name': '$_user/shortcuts/one',
              'id': 'one',
              'title': 'One',
              'filter': 'pinned',
            },
          ],
        };
      }
      if (request.route == '$_user/shortcuts/one') {
        return request.method == 'DELETE'
            ? <String, Object?>{}
            : {
                'name': '$_user/shortcuts/one',
                'id': 'one',
                'title': request.jsonBody['title'],
                'filter': 'pinned',
              };
      }
      return null;
    });
    addTearDown(server.close);
    final api = server.api(writes: _viewWrites);

    final shortcut = (await api.listShortcuts(userName: _user)).single;
    await api.updateShortcut(
      userName: _user,
      shortcut: shortcut,
      title: 'Renamed',
      filter: shortcut.filter,
    );
    await api.deleteShortcut(userName: _user, shortcut: shortcut);
    await expectLater(
      api.reorderMemoViews(userName: _user, names: const []),
      throwsUnsupportedError,
    );

    expect(shortcut.isMemoView, isFalse);
    expect(api.supportsMemoViewReorder, isFalse);
    expect(server.lines, [
      'GET /api/v1/$_user/shortcuts',
      'PATCH /api/v1/$_user/shortcuts/one',
      'DELETE /api/v1/$_user/shortcuts/one',
    ]);
    expect(server.requests[1].query, {
      'updateMask': 'title',
      'update_mask': 'title',
    });
  });
}
