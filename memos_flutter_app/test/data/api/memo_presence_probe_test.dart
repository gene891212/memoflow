import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/memos_api.dart';

/// `probeMemoPresence` reads one memo by its own name. Only the answer the
/// release gives for a memo that does not exist counts as "not found":
///
/// * 0.21 (`server/route/api/v1/memo.go`): `404 {"message":"Memo not found:
///   7"}`, with the memo's id, from the REST handler;
/// * 0.22 to 26.11.3 (`memo_service.go`, `status.Errorf(codes.NotFound,
///   "memo not found")` through grpc-gateway): `404
///   {"code":5,"message":"memo not found","details":[]}`.
///
/// Every other answer leaves the question open.
typedef _Family = ({
  MemoApiVersion api,
  String server,
  String memoPath,
  Map<String, Object?> memo,
  Map<String, Object?> notFound,
});

const _uid = '7';

Map<String, Object?> _modernMemo(String creator) => {
  'name': 'memos/$_uid',
  'uid': _uid,
  'creator': creator,
  'content': 'body',
  'visibility': 'PRIVATE',
  'state': 'NORMAL',
  'rowStatus': 'ACTIVE',
  'createTime': '2026-03-13T18:00:00Z',
  'updateTime': '2026-03-13T18:00:00Z',
};

const _gatewayNotFound = <String, Object?>{
  'code': 5,
  'message': 'memo not found',
  'details': <Object?>[],
};

final _families = <_Family>[
  (
    api: MemoApiVersion.v021,
    server: '0.21.0',
    memoPath: '/api/v1/memo/$_uid',
    memo: const {
      'id': 7,
      'creatorId': 1,
      'rowStatus': 'NORMAL',
      'content': 'body',
      'visibility': 'PRIVATE',
      'createdTs': 1773424800,
      'updatedTs': 1773424800,
    },
    notFound: const {'message': 'Memo not found: $_uid'},
  ),
  for (final (api, server, creator) in const [
    (MemoApiVersion.v023, '0.23.0', 'users/1'),
    (MemoApiVersion.v025, '0.25.0', 'users/1'),
    (MemoApiVersion.v029, '0.29.0', 'users/alice'),
    (MemoApiVersion.v030, '0.30.0', 'users/alice'),
    (MemoApiVersion.v031, '0.31.0', 'users/alice'),
  ])
    (
      api: api,
      server: server,
      memoPath: '/api/v1/memos/$_uid',
      memo: _modernMemo(creator),
      notFound: _gatewayNotFound,
    ),
  for (final (api, server) in const [
    (MemoApiVersion.v2610, '26.10.0'),
    (MemoApiVersion.v26113, '26.11.3'),
  ])
    (
      api: api,
      server: server,
      memoPath: '/api/memos/$_uid',
      memo: _modernMemo('users/alice'),
      notFound: _gatewayNotFound,
    ),
];

typedef _Answer = ({
  int status,
  Object? body,
  ContentType? contentType,
  String? redirectTo,
});

_Answer _json(int status, Object? body) => (
  status: status,
  body: body,
  contentType: ContentType.json,
  redirectTo: null,
);

class _Server {
  _Server(this._server, this.family);

  final HttpServer _server;
  final _Family family;
  final memoReads = <String>[];
  final writes = <String>[];

  /// What the server says when the memo is read.
  late _Answer answer = _json(200, family.memo);

  Uri get baseUrl => Uri.parse('http://127.0.0.1:${_server.port}');

  static Future<_Server> start(_Family family) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final f = _Server(server, family);
    server.listen(f._handle);
    addTearDown(() => server.close(force: true));
    return f;
  }

  MemosApi api() => MemoApiFacade.authenticated(
    baseUrl: baseUrl,
    personalAccessToken: 'fixture-only',
    version: family.api,
    serverVersion: family.server,
  );

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    if (request.method != 'GET') writes.add('${request.method} $path');
    var reply = _json(404, const {
      'code': 5,
      'message': 'Not Found',
      'details': <Object?>[],
    });
    if (path == family.memoPath && request.method == 'GET') {
      memoReads.add(request.uri.toString());
      reply = answer;
    } else if (path == '/elsewhere') {
      reply = _json(404, family.notFound);
    } else if (path.endsWith('/profile') || path.endsWith('/status')) {
      reply = _json(200, {
        'version': family.server,
        'profile': {'version': family.server},
      });
    }
    final response = request.response..statusCode = reply.status;
    if (reply.redirectTo != null) {
      response.headers.set(HttpHeaders.locationHeader, reply.redirectTo!);
    }
    if (reply.contentType != null) {
      response.headers.contentType = reply.contentType;
    }
    final body = reply.body;
    response.write(body is String ? body : jsonEncode(body));
    await response.close();
  }
}

class _RealHttp extends HttpOverrides {}

Future<MemoRemotePresence> _probe(_Server server) =>
    HttpOverrides.runWithHttpOverrides(
      () => server.api().probeMemoPresence(memoUid: _uid),
      _RealHttp(),
    );

void main() {
  for (final family in _families) {
    group('${family.server} probeMemoPresence', () {
      test('reads the memo by its own name and finds it', () async {
        final server = await _Server.start(family);

        expect(await _probe(server), MemoRemotePresence.present);
        expect(server.memoReads, hasLength(1));
        expect(server.writes, isEmpty);
      });

      test(
        "the release's own answer for a missing memo is not found",
        () async {
          final server = await _Server.start(family)
            ..answer = _json(404, family.notFound);

          expect(await _probe(server), MemoRemotePresence.notFound);
          expect(server.memoReads, hasLength(1));
          expect(server.writes, isEmpty);
        },
      );

      final open = <String, _Answer>{
        'not signed in (401)': _json(401, const {
          'code': 16,
          'message': 'user not authenticated',
          'details': <Object?>[],
        }),
        'permission denied (403)': _json(403, const {
          'code': 7,
          'message': 'permission denied',
          'details': <Object?>[],
        }),
        'a server error (500)': _json(500, const {
          'code': 13,
          'message': 'failed to list reactions',
          'details': <Object?>[],
        }),
        'bad gateway from a proxy (502)': (
          status: 502,
          body: '<html>bad gateway</html>',
          contentType: ContentType.html,
          redirectTo: null,
        ),
        'a removed API (410)': _json(410, const {
          'code': 12,
          'message': 'API v1 has been removed',
        }),
        'a route the server does not know (404 Not Found)': _json(404, const {
          'code': 5,
          'message': 'Not Found',
          'details': <Object?>[],
        }),
        'a memo whose creator is gone (404 memo creator not found)': _json(
          404,
          const {
            'code': 5,
            'message': 'memo creator not found',
            'details': <Object?>[],
          },
        ),
        'a 404 page from a proxy': (
          status: 404,
          body: '<html>not found</html>',
          contentType: ContentType.html,
          redirectTo: null,
        ),
        'the not-found words without a JSON content type': (
          status: 404,
          body: jsonEncode(family.notFound),
          contentType: ContentType.text,
          redirectTo: null,
        ),
        'the not-found words with another status': _json(400, family.notFound),
        'a redirect to a not-found answer': (
          status: 302,
          body: '',
          contentType: null,
          redirectTo: '/elsewhere',
        ),
        'a web page instead of the memo (200)': (
          status: 200,
          body: '<html>app shell</html>',
          contentType: ContentType.html,
          redirectTo: null,
        ),
        'an empty object (200)': _json(200, const <String, Object?>{}),
        'another memo (200)': _json(200, {
          ...family.memo,
          'name': 'memos/8',
          'uid': '8',
          'id': 8,
        }),
        'a list instead of an error (404)': _json(404, const <Object?>[]),
      };
      for (final entry in open.entries) {
        test('${entry.key} leaves the question open', () async {
          final server = await _Server.start(family)
            ..answer = entry.value;

          expect(await _probe(server), MemoRemotePresence.unknown);
          expect(server.writes, isEmpty);
        });
      }

      test('a connection that drops leaves the question open', () async {
        final server = await _Server.start(family);
        final api = server.api();
        await server._server.close(force: true);

        expect(
          await HttpOverrides.runWithHttpOverrides(
            () => api.probeMemoPresence(memoUid: _uid),
            _RealHttp(),
          ),
          MemoRemotePresence.unknown,
        );
      });

      test('a name that is not one memo is never read', () async {
        final server = await _Server.start(family);

        for (final uid in const ['', '  ', 'a/b', '../7', '7?x=1', '7#x']) {
          expect(
            await HttpOverrides.runWithHttpOverrides(
              () => server.api().probeMemoPresence(memoUid: uid),
              _RealHttp(),
            ),
            MemoRemotePresence.unknown,
            reason: uid,
          );
        }
        expect(server.memoReads, isEmpty);
      });
    });
  }
}
