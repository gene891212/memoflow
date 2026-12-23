import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/memos_api.dart';

/// Redirects of an authenticated client after sign-in. A calendar release
/// (26.x) follows a redirect inside the server's own origin, as 0.30 and 0.31
/// do, and never one to another origin: the redirect answer is returned and
/// the token goes nowhere else. 0.30 and 0.31 keep what the platform client
/// does.

typedef _Family = ({MemoApiVersion api, String server, String prefix});

const _token = 'fixture-only';

const _families = <_Family>[
  (api: MemoApiVersion.v030, server: '0.30.0', prefix: '/api/v1'),
  (api: MemoApiVersion.v031, server: '0.31.0', prefix: '/api/v1'),
  (api: MemoApiVersion.v2610, server: '26.10.0', prefix: '/api'),
  (api: MemoApiVersion.v26113, server: '26.11.1', prefix: '/api'),
  (api: MemoApiVersion.v26113, server: '26.11.3', prefix: '/api'),
];

typedef _Seen = ({String route, String? host, String? auth});

/// Resolves every host name to this machine, so one fake server can be
/// reached under a name and under the parent domain of that name.
class _LoopbackNames extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, _, _) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, uri.port);
}

class _Server {
  _Server(this._http, this.family);

  final HttpServer _http;
  final _Family family;
  final seen = <_Seen>[];

  /// Answers `GET {prefix}/auth/me` with a redirect to this location.
  String? redirectMeTo;

  int get port => _http.port;
  Uri get url => Uri.parse('http://127.0.0.1:$port');

  static Future<_Server> start(_Family family) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    final server = _Server(http, family);
    http.listen(server._handle);
    return server;
  }

  Future<void> _handle(HttpRequest request) async {
    final route = '${request.method} ${request.uri.path}';
    seen.add((
      route: request.uri.hasQuery ? '$route?${request.uri.query}' : route,
      host: request.headers.host,
      auth: request.headers.value(HttpHeaders.authorizationHeader),
    ));
    await request.drain<void>();
    final response = request.response;
    if (route == 'GET ${family.prefix}/auth/me' &&
        !request.uri.hasQuery &&
        redirectMeTo != null) {
      response.statusCode = HttpStatus.found;
      response.headers.set(HttpHeaders.locationHeader, redirectMeTo!);
    } else {
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode({
          'user': {'name': 'users/demo', 'username': 'demo'},
        }),
      );
    }
    await response.close();
  }
}

MemosApi _api(_Family family, Uri baseUrl) => MemoApiFacade.authenticated(
  baseUrl: baseUrl,
  personalAccessToken: _token,
  version: family.api,
  serverVersion: family.server,
);

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final family in _families) {
    final calendar = family.api.isCalendarTextPilot;
    for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
      final label = '${family.server} on ${platform.name}';

      test('$label: a redirect inside the origin is followed with the '
          'token', () async {
        debugDefaultTargetPlatformOverride = platform;
        final server = await _Server.start(family);
        server.redirectMeTo = '${family.prefix}/auth/me?moved=1';

        final user = await HttpOverrides.runWithHttpOverrides(
          () => _api(family, server.url).getCurrentUser(),
          _LoopbackNames(),
        );

        expect(user.name, 'users/demo');
        expect(
          [for (final r in server.seen) (r.route, r.auth)],
          [
            ('GET ${family.prefix}/auth/me', 'Bearer $_token'),
            ('GET ${family.prefix}/auth/me?moved=1', 'Bearer $_token'),
          ],
        );
      });

      test(
        '$label: a redirect to another port '
        '${calendar ? 'is not followed' : 'is followed without the token'}',
        () async {
          debugDefaultTargetPlatformOverride = platform;
          final server = await _Server.start(family);
          final other = await _Server.start(family);
          server.redirectMeTo = '${other.url}${family.prefix}/auth/me?moved=1';

          final read = HttpOverrides.runWithHttpOverrides(
            () => _api(family, server.url).getCurrentUser(),
            _LoopbackNames(),
          );

          if (calendar) {
            await expectLater(
              read,
              throwsA(
                isA<DioException>().having(
                  (e) => e.response?.statusCode,
                  'status',
                  HttpStatus.found,
                ),
              ),
            );
            expect(other.seen, isEmpty);
          } else {
            await read;
            expect(
              [for (final r in other.seen) (r.route, r.auth)],
              [('GET ${family.prefix}/auth/me?moved=1', null)],
            );
          }
          expect(server.seen.where((r) => r.auth != null), hasLength(1));
        },
      );

      if (calendar) {
        test('$label: a redirect to the parent domain is not followed and '
            'the token is not sent there', () async {
          debugDefaultTargetPlatformOverride = platform;
          final server = await _Server.start(family);
          server.redirectMeTo =
              'http://host.test:${server.port}${family.prefix}/auth/me?moved=1';

          await expectLater(
            HttpOverrides.runWithHttpOverrides(
              () => _api(
                family,
                Uri.parse('http://memos.host.test:${server.port}'),
              ).getCurrentUser(),
              _LoopbackNames(),
            ),
            throwsA(
              isA<DioException>().having(
                (e) => e.response?.statusCode,
                'status',
                HttpStatus.found,
              ),
            ),
          );
          expect([for (final r in server.seen) r.host], ['memos.host.test']);
        });
      }
    }
  }
}
