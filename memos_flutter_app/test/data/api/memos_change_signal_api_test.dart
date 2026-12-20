import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/memos_change_signal_api.dart';
import 'package:memos_flutter_app/data/api/server_route_adapter.dart';

/// The event stream of one release: 0.30 / 0.31 at `/api/v1/sse`, 26.x at
/// `/api/sse` with 410 Gone under `/api/v1`.
class _SseServer {
  _SseServer._(this._server, this.reported, this.status, this.lines);

  final HttpServer _server;
  final String reported;
  final int status;
  final List<String> lines;
  final requests = <({String line, String? accept, String? authorization})>[];

  static Future<_SseServer> start(
    String reported, {
    int status = HttpStatus.ok,
    List<String> lines = const [],
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = _SseServer._(server, reported, status, lines);
    server.listen(fake._handle);
    return fake;
  }

  bool get isCalendar => reported.startsWith('26.');
  String get ssePath => isCalendar ? '/api/sse' : '/api/v1/sse';
  Uri get baseUrl => Uri.parse('http://127.0.0.1:${_server.port}/');

  MemosRouteAdapter get adapter => MemoApiFacade.authenticated(
    baseUrl: baseUrl,
    personalAccessToken: 'fixture-pat',
    version: parseMemoApiVersion(reported)!,
    serverVersion: reported,
  ).routeAdapter;

  MemosChangeSignalApi source({
    String token = 'fixture-pat',
    bool Function()? isRouteCurrent,
  }) => MemosChangeSignalApi(
    baseUrl: baseUrl,
    personalAccessToken: token,
    routeAdapter: adapter,
    isRouteCurrent: isRouteCurrent,
  );

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    requests.add((
      line: '${request.method} ${request.uri.path}',
      accept: request.headers.value('Accept'),
      authorization: request.headers.value('Authorization'),
    ));
    final response = request.response;
    if (isCalendar && request.uri.path.startsWith('/api/v1/')) {
      response.statusCode = HttpStatus.gone;
      response.write(jsonEncode({'code': 12, 'message': 'API v1 removed'}));
    } else if (request.uri.path != ssePath) {
      response.statusCode = HttpStatus.notFound;
    } else if (status != HttpStatus.ok) {
      response.statusCode = status;
      if (status == HttpStatus.found) {
        response.headers.set('Location', 'http://127.0.0.1:1/elsewhere');
      }
    } else {
      response.headers.contentType = ContentType('text', 'event-stream');
      for (final line in lines) {
        response.write('$line\n');
      }
    }
    await response.close();
  }
}

const _changeFamilies = <String>[
  '0.31.0',
  '26.10.0',
  '26.11.1',
  '26.11.2',
  '26.11.3',
];

void main() {
  for (final reported in _changeFamilies) {
    group('$reported change stream', () {
      test('opens the event stream of this release and reads the '
          'subjectless events', () async {
        final server = await _SseServer.start(
          reported,
          lines: const [
            ': connected',
            'data: {"type":"memo.changed"}',
            '',
            ': heartbeat',
            'event: message',
            'data: not-json',
            'data: [1]',
            'data: {"type":"memo.updated","name":"memos/one"}',
            'data: {"type":"unknown"}',
            'data: {"type":"space.changed"}',
            'data:{"type":"memo.changed","name":"ignored"}',
          ],
        );
        addTearDown(server.close);
        var connected = 0;
        final source = server.source();

        final changes = await source
            .watchChanges(onConnected: () => connected++)
            .toList();

        expect(source.isSupported, isTrue);
        expect(connected, 1);
        expect(changes, [
          MemosServerChange.memos,
          MemosServerChange.spaces,
          MemosServerChange.memos,
        ]);
        final request = server.requests.single;
        expect(request.line, 'GET ${server.ssePath}');
        expect(request.accept, 'text/event-stream');
        expect(request.authorization, 'Bearer fixture-pat');
      });

      for (final status in [
        HttpStatus.found,
        HttpStatus.unauthorized,
        // A proxy in front of the server may refuse the token this way.
        HttpStatus.forbidden,
        HttpStatus.notFound,
        HttpStatus.methodNotAllowed,
        HttpStatus.gone,
        HttpStatus.notImplemented,
      ]) {
        test('a $status answer ends the stream quietly', () async {
          final server = await _SseServer.start(reported, status: status);
          addTearDown(server.close);
          var connected = 0;

          final changes = await server
              .source()
              .watchChanges(onConnected: () => connected++)
              .toList();

          expect(changes, isEmpty);
          expect(connected, 0);
          // A redirect is not followed: the token goes to no other address.
          expect(server.requests, hasLength(1));
        });
      }

      test('a server error is reported so that the caller can retry', () async {
        final server = await _SseServer.start(
          reported,
          status: HttpStatus.badGateway,
        );
        addTearDown(server.close);

        await expectLater(
          server.source().watchChanges().toList(),
          throwsA(isA<DioException>()),
        );
      });

      test('asks nothing without a token or once the account moved '
          'on', () async {
        final server = await _SseServer.start(reported);
        addTearDown(server.close);

        expect(await server.source(token: '  ').watchChanges().toList(), []);
        expect(
          await server
              .source(isRouteCurrent: () => false)
              .watchChanges()
              .toList(),
          isEmpty,
        );
        expect(server.requests, isEmpty);
      });
    });
  }

  for (final reported in ['0.26.0', '0.30.0']) {
    test('$reported has no subjectless change stream', () async {
      final server = await _SseServer.start(
        reported,
        lines: const ['data: {"type":"memo.changed"}'],
      );
      addTearDown(server.close);
      final source = server.source();

      expect(source.isSupported, isFalse);
      expect(await source.watchChanges().toList(), isEmpty);
      expect(server.requests, isEmpty);
    });
  }
}
