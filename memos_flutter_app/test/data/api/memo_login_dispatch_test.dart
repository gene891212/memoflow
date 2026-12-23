import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_login_dispatch.dart';

/// The transport rule of one login attempt: inside its scope every request to
/// the login's origin, each redirect hop included, first passes the gate, and
/// no hop leaves the origin. Outside a scope the client is untouched.

typedef _Seen = ({String route, String? host, String? auth, String body});

/// Resolves every host name to this machine, so that one fake server can be
/// reached under a name and under the parent domain of that name.
class _LoopbackNames extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, _, _) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, uri.port);
}

class _Origin {
  _Origin(this._http);

  final HttpServer _http;
  final seen = <_Seen>[];

  /// Answers a route with a redirect; anything else is answered with JSON.
  final redirects = <String, ({int status, String? location})>{};

  Uri get url => Uri.parse('http://127.0.0.1:${_http.port}/');
  List<String> get routes => [for (final request in seen) request.route];

  static Future<_Origin> start() async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    final origin = _Origin(http);
    http.listen((request) async {
      final route = '${request.method} ${request.uri.path}';
      origin.seen.add((
        route: route,
        host: request.headers.host,
        auth: request.headers.value(HttpHeaders.authorizationHeader),
        body: await utf8.decoder.bind(request).join(),
      ));
      final redirect = origin.redirects[route];
      if (redirect != null) {
        request.response.statusCode = redirect.status;
        if (redirect.location != null) {
          request.response.headers.set(
            HttpHeaders.locationHeader,
            redirect.location!,
          );
        }
      } else {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'route': route}));
      }
      await request.response.close();
    });
    return origin;
  }
}

void main() {
  setUp(() {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
  });

  Dio client(_Origin origin, {String? host}) => guardMemoLoginDio(
    Dio(
      BaseOptions(
        baseUrl: origin.url.replace(host: host).toString(),
        headers: {'Authorization': 'Bearer fixture-token'},
      ),
    ),
  );

  test('outside a login the client follows redirects exactly as the platform '
      'does', () async {
    HttpOverrides.global = _LoopbackNames();
    final origin = await _Origin.start();
    final other = await _Origin.start();
    origin.redirects['GET /port'] = (status: 302, location: '${other.url}b');
    origin.redirects['GET /parent'] = (
      status: 302,
      location: '${origin.url.replace(host: 'host.test')}b',
    );
    final dio = client(origin, host: 'memos.host.test');

    // Another port: followed, and the platform drops the credential.
    final response = await dio.get<Object?>('port');
    expect(response.data, {'route': 'GET /b'});
    expect(response.redirects, hasLength(1));
    expect(other.seen.single.auth, isNull);

    // The parent domain of the server: followed with the credential.
    await dio.get<Object?>('parent');
    expect(origin.seen.last.host, 'host.test');
    expect(origin.seen.last.auth, 'Bearer fixture-token');

    // Inside a login neither request is sent.
    final sent = origin.seen.length;
    for (final path in ['port', 'parent']) {
      await expectLater(
        withMemoLoginDispatchGate(
          origin.url.replace(host: 'memos.host.test'),
          () async {},
          () => dio.get<Object?>(path),
        ),
        throwsA(
          isA<DioException>().having(
            (e) => e.error,
            'error',
            isA<MemoLoginRedirectRefusedException>(),
          ),
        ),
      );
    }
    expect(other.seen, hasLength(1));
    expect(origin.seen.skip(sent).map((r) => r.host).toSet(), {
      'memos.host.test',
    });
  });

  test('inside a login every hop passes the gate and none leaves the '
      'origin', () async {
    final origin = await _Origin.start();
    final other = await _Origin.start();
    origin.redirects['GET /a'] = (status: 302, location: '/b?x=1');
    origin.redirects['GET /b'] = (status: 307, location: 'c');
    origin.redirects['GET /leaves'] = (status: 301, location: '${other.url}b');
    var gated = 0;
    final dio = client(origin);

    final response = await withMemoLoginDispatchGate(
      origin.url,
      () async => gated++,
      () => dio.get<Object?>('a'),
    );
    expect(response.data, {'route': 'GET /c'});
    expect(origin.routes, ['GET /a', 'GET /b', 'GET /c']);
    expect(origin.seen.map((r) => r.auth).toSet(), {'Bearer fixture-token'});
    expect(gated, 3);
    expect(response.redirects.map((r) => r.location.path), ['/b', '/c']);

    await expectLater(
      withMemoLoginDispatchGate(
        origin.url,
        () async {},
        () => dio.get<Object?>('leaves'),
      ),
      throwsA(
        isA<DioException>().having(
          (e) => e.error,
          'error',
          isA<MemoLoginRedirectRefusedException>(),
        ),
      ),
    );
    expect(other.seen, isEmpty);
  });

  test('a gate that refuses keeps the request, or the next hop, from being '
      'sent', () async {
    final origin = await _Origin.start();
    origin.redirects['GET /a'] = (status: 302, location: '/b');
    final dio = client(origin);
    var open = 1;
    Future<void> gate() async {
      if (open-- <= 0) throw const FormatException('fixture: stop');
    }

    Object? caught;
    try {
      await withMemoLoginDispatchGate(
        origin.url,
        gate,
        () => dio.get<Object?>('a'),
      );
    } catch (error) {
      caught = error;
    }
    expect(origin.routes, ['GET /a']);
    expect(isWithheldMemoLoginRequest(caught!), isTrue);
    expect(
      ((caught as DioException).error as MemoLoginRequestWithheldException)
          .cause,
      isA<FormatException>(),
    );
    // A request that was sent and failed is not "withheld".
    expect(
      isWithheldMemoLoginRequest(
        DioException(requestOptions: RequestOptions(path: 'a')),
      ),
      isFalse,
    );
  });

  test(
    'a redirected POST is followed only for 303, as GET without its body',
    () async {
      final origin = await _Origin.start();
      origin.redirects['POST /signin'] = (status: 303, location: '/done');
      origin.redirects['POST /keep'] = (status: 307, location: '/done');
      final dio = client(origin);
      final response = await withMemoLoginDispatchGate(
        origin.url,
        () async {},
        () => dio.post<Object?>('signin', data: {'password': 'synthetic'}),
      );
      expect(response.data, {'route': 'GET /done'});
      expect(origin.seen.last.body, isEmpty);

      await expectLater(
        withMemoLoginDispatchGate(
          origin.url,
          () async {},
          () => dio.post<Object?>('keep', data: {'password': 'synthetic'}),
        ),
        throwsA(
          isA<DioException>().having(
            (e) => e.response?.statusCode,
            'status',
            307,
          ),
        ),
      );
      expect(origin.routes, ['POST /signin', 'GET /done', 'POST /keep']);
    },
  );

  test('a redirect without a target, or without an end, is refused', () async {
    final origin = await _Origin.start();
    origin.redirects['GET /nowhere'] = (status: 302, location: null);
    origin.redirects['GET /loop'] = (status: 302, location: '/loop2');
    origin.redirects['GET /loop2'] = (status: 302, location: '/loop');
    final dio = client(origin);
    for (final path in ['nowhere', 'loop']) {
      await expectLater(
        withMemoLoginDispatchGate(
          origin.url,
          () async {},
          () => dio.get<Object?>(path),
        ),
        throwsA(
          isA<DioException>().having(
            (e) => e.error,
            'error',
            isA<MemoLoginRedirectRefusedException>(),
          ),
        ),
      );
    }
    expect(origin.routes.length, lessThanOrEqualTo(4));
  });

  test('a request that refuses redirects gets the redirect answer, and one '
      'to another origin is not gated', () async {
    final origin = await _Origin.start();
    final other = await _Origin.start();
    origin.redirects['GET /a'] = (status: 302, location: '${other.url}b');
    var gated = 0;
    await withMemoLoginDispatchGate(origin.url, () async => gated++, () async {
      final direct = await client(origin).get<Object?>(
        'a',
        options: Options(
          followRedirects: false,
          validateStatus: (status) => status == 302,
        ),
      );
      expect(direct.statusCode, 302);
      await client(other).get<Object?>('elsewhere');
    });
    expect(gated, 1);
    expect(other.routes, ['GET /elsewhere']);
  });

  test(
    'cleanup leaves the scope, and a finished step no longer gates',
    () async {
      final origin = await _Origin.start();
      final dio = client(origin);
      Future<void> shut() async => throw const FormatException('fixture: stop');
      // Started by the step and still carrying its zone, but sent only
      // after the step is over: an ordinary request again.
      late Future<Response<Object?>> deferred;
      final stepOver = Completer<void>();
      await withMemoLoginDispatchGate(origin.url, shut, () async {
        await expectLater(dio.get<Object?>('refused'), throwsA(anything));
        await withoutMemoLoginDispatchGate(() => dio.delete<Object?>('own'));
        deferred = stepOver.future.then((_) => dio.get<Object?>('after'));
      });
      stepOver.complete();
      expect((await deferred).data, {'route': 'GET /after'});
      expect(origin.routes, ['DELETE /own', 'GET /after']);
    },
  );

  test('a refused redirect names the origin it led to, and nothing more of '
      'the address', () async {
    HttpOverrides.global = _LoopbackNames();
    final origin = await _Origin.start();
    final port = origin.url.port;
    origin.redirects['GET /a'] = (
      status: 302,
      location:
          'http://someone:fixture-secret@elsewhere.test:$port/private/path'
          '?token=fixture-secret#fixture-secret',
    );
    origin.redirects['GET /nowhere'] = (status: 302, location: null);
    final dio = client(origin);
    Future<MemoLoginRedirectRefusedException> refused(String path) async {
      try {
        await withMemoLoginDispatchGate(
          origin.url,
          () async {},
          () => dio.get<Object?>(path),
        );
      } on DioException catch (error) {
        return error.error as MemoLoginRedirectRefusedException;
      }
      throw StateError('not refused');
    }

    final elsewhere = await refused('a');
    expect(elsewhere.targetOrigin, 'http://elsewhere.test:$port');
    expect(elsewhere.toString(), contains('http://elsewhere.test:$port'));
    expect(elsewhere.toString(), isNot(contains('secret')));
    expect(elsewhere.toString(), isNot(contains('private')));
    expect((await refused('nowhere')).targetOrigin, isNull);
    expect(origin.seen.map((r) => r.host).toSet(), {'127.0.0.1'});
  });

  group('a client kept in its origin (26.x)', () {
    Dio kept(_Origin origin, {String? host}) =>
        keepMemoRedirectsInOrigin(client(origin, host: host));

    test('outside a login it follows a redirect inside the origin with the '
        'credential, as the platform does', () async {
      final origin = await _Origin.start();
      origin.redirects['GET /a'] = (status: 302, location: '/b?x=1');
      origin.redirects['GET /b'] = (status: 307, location: 'c');
      origin.redirects['POST /signin'] = (status: 303, location: '/done');
      final dio = kept(origin);

      final response = await dio.get<Object?>('a');
      expect(response.data, {'route': 'GET /c'});
      expect(response.redirects.map((r) => r.location.path), ['/b', '/c']);
      final posted = await dio.post<Object?>(
        'signin',
        data: {'password': 'synthetic'},
      );
      expect(posted.data, {'route': 'GET /done'});
      expect(origin.seen.last.body, isEmpty);
      expect(origin.routes, [
        'GET /a',
        'GET /b',
        'GET /c',
        'POST /signin',
        'GET /done',
      ]);
      expect(origin.seen.map((r) => r.auth).toSet(), {'Bearer fixture-token'});
    });

    test('outside a login a redirect to another port or to the parent domain '
        'is answered as is, and nothing is sent there', () async {
      HttpOverrides.global = _LoopbackNames();
      final origin = await _Origin.start();
      final other = await _Origin.start();
      origin.redirects['GET /port'] = (status: 302, location: '${other.url}b');
      origin.redirects['GET /parent'] = (
        status: 302,
        location: '${origin.url.replace(host: 'host.test')}b',
      );
      origin.redirects['GET /hop'] = (status: 302, location: '/parent');
      final dio = kept(origin, host: 'memos.host.test');

      for (final path in ['port', 'parent', 'hop']) {
        await expectLater(
          dio.get<Object?>(path),
          throwsA(
            isA<DioException>().having(
              (e) => e.response?.statusCode,
              'status',
              302,
            ),
          ),
          reason: path,
        );
      }
      expect(other.seen, isEmpty);
      expect(origin.seen.map((r) => r.host).toSet(), {'memos.host.test'});
      expect(origin.routes, [
        'GET /port',
        'GET /parent',
        'GET /hop',
        'GET /parent',
      ]);
    });

    test('outside a login a redirect it does not follow is answered as '
        'is', () async {
      final origin = await _Origin.start();
      origin.redirects['GET /nowhere'] = (status: 302, location: null);
      origin.redirects['GET /loop'] = (status: 302, location: '/loop2');
      origin.redirects['GET /loop2'] = (status: 302, location: '/loop');
      origin.redirects['PATCH /memo'] = (status: 307, location: '/elsewhere');
      final dio = kept(origin);

      for (final request in [
        () => dio.get<Object?>('nowhere'),
        () => dio.get<Object?>('loop'),
        () => dio.patch<Object?>('memo', data: {'content': 'x'}),
      ]) {
        await expectLater(
          request(),
          throwsA(
            isA<DioException>().having(
              (e) => e.response?.statusCode,
              'status',
              anyOf(302, 307),
            ),
          ),
        );
      }
      expect(origin.routes, isNot(contains('PATCH /elsewhere')));
      expect(origin.routes, isNot(contains('GET /elsewhere')));
      expect(
        origin.routes.where((r) => r.startsWith('GET /loop')).length,
        lessThanOrEqualTo(3),
      );
    });

    test('a client that is not guarded follows no redirect at all', () async {
      final origin = await _Origin.start();
      origin.redirects['GET /a'] = (status: 302, location: '/b');
      final dio = keepMemoRedirectsInOrigin(
        Dio(BaseOptions(baseUrl: origin.url.toString())),
      );
      await expectLater(
        dio.get<Object?>('a'),
        throwsA(
          isA<DioException>().having(
            (e) => e.response?.statusCode,
            'status',
            302,
          ),
        ),
      );
      expect(origin.routes, ['GET /a']);
    });

    test('a request that refuses redirects still gets the redirect '
        'answer', () async {
      final origin = await _Origin.start();
      origin.redirects['GET /a'] = (status: 302, location: '/b');
      final direct = await kept(origin).get<Object?>(
        'a',
        options: Options(
          followRedirects: false,
          validateStatus: (status) => status == 302,
        ),
      );
      expect(direct.statusCode, 302);
      expect(origin.routes, ['GET /a']);
    });

    test('inside a login every hop still passes the gate and none leaves the '
        'origin', () async {
      final origin = await _Origin.start();
      final other = await _Origin.start();
      origin.redirects['GET /a'] = (status: 302, location: '/b');
      origin.redirects['GET /leaves'] = (
        status: 301,
        location: '${other.url}b',
      );
      var gated = 0;
      final dio = kept(origin);

      final response = await withMemoLoginDispatchGate(
        origin.url,
        () async => gated++,
        () => dio.get<Object?>('a'),
      );
      expect(response.data, {'route': 'GET /b'});
      expect(gated, 2);
      await expectLater(
        withMemoLoginDispatchGate(
          origin.url,
          () async {},
          () => dio.get<Object?>('leaves'),
        ),
        throwsA(
          isA<DioException>().having(
            (e) => e.error,
            'error',
            isA<MemoLoginRedirectRefusedException>(),
          ),
        ),
      );
      expect(other.seen, isEmpty);
    });
  });
}
