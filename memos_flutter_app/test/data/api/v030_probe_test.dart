import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_discovery.dart';
import 'package:memos_flutter_app/data/api/memo_api_probe.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';

void main() {
  test(
    'unavailable version metadata still allows a manual legacy selection',
    () async {
      final fixture = await _ProbeFixture.start(reportedVersion: '');
      addTearDown(fixture.close);
      final profile = await discoverMemoApiProfile(fixture.url);
      expect(fixture.requests, [
        'GET /api/instance/profile',
        'GET /api/v1/instance/profile',
        'GET /api/v1/status',
      ]);
      expect(
        resolveDiscoveredMemoApiVersion(
          profile,
          selectedVersion: MemoApiVersion.v028,
        ),
        MemoApiVersion.v028,
      );
      expect(
        () => resolveDiscoveredMemoApiVersion(
          profile,
          selectedVersion: MemoApiVersion.v030,
        ),
        throwsFormatException,
      );
    },
  );

  test(
    'confirmed legacy family mismatch stops before authenticated calls',
    () async {
      final fixture = await _ProbeFixture.start(reportedVersion: '0.29.0');
      addTearDown(fixture.close);
      final report = await const MemoApiProbeService().probeSingle(
        baseUrl: fixture.url,
        personalAccessToken: 'fixture-pat',
        version: MemoApiVersion.v028,
        probeMemoNotice: 'Fixture note',
      );
      expect(fixture.requests, [
        'GET /api/instance/profile',
        'GET /api/v1/instance/profile',
      ]);
      expect(report.failures.single.reason, contains('Server reports 0.29'));
    },
  );

  test(
    '0.30.0 probe deletes after readback even if cleanup is deferred',
    () async {
      final fixture = await _ProbeFixture.start();
      addTearDown(fixture.close);
      final report = await const MemoApiProbeService().probeSingle(
        baseUrl: fixture.url,
        personalAccessToken: 'fixture-pat',
        version: MemoApiVersion.v030,
        probeMemoNotice: 'Fixture note',
        deferCleanup: true,
      );
      expect(report.failures.map((e) => e.toDiagnosticLine()), isEmpty);
      expect(report.passed, isTrue);
      expect(report.deferredCleanup.hasPending, isFalse);
      expect(fixture.requests, [
        'GET /api/instance/profile',
        'GET /api/v1/instance/profile',
        'GET /api/v1/auth/me',
        'GET /api/v1/memos',
        'GET /api/v1/memos',
        'POST /api/v1/memos',
        'PATCH /api/v1/memos/fixture-memo',
        'GET /api/v1/memos/fixture-memo',
        'DELETE /api/v1/memos/fixture-memo',
      ]);
      expect(fixture.listStates, ['NORMAL', 'ARCHIVED']);
      expect(fixture.memoContent, isNull);
    },
  );

  for (final failReadback in [false, true]) {
    test(
      '0.30.0 reports DELETE failure (readback failed: $failReadback)',
      () async {
        final fixture = await _ProbeFixture.start(
          failReadback: failReadback,
          failDelete: true,
        );
        addTearDown(fixture.close);
        final report = await const MemoApiProbeService().probeSingle(
          baseUrl: fixture.url,
          personalAccessToken: 'fixture-pat',
          version: MemoApiVersion.v030,
          probeMemoNotice: '',
          deferCleanup: true,
        );
        expect(report.passed, isFalse);
        expect(report.deferredCleanup.hasPending, isFalse);
        expect(report.failures.last.step, 'delete_memo');
        expect(report.failures.last.statusCode, 503);
        expect(report.failures, hasLength(failReadback ? 2 : 1));
        expect(
          fixture.requests.where((r) => r.startsWith('DELETE')),
          hasLength(1),
        );
      },
    );
  }

  test(
    'probe batch keeps one unsupported discovery decision before auth',
    () async {
      final fixture = await _ProbeFixture.start(reportedVersion: '0.32.0');
      addTearDown(fixture.close);
      final summary = await const MemoApiProbeService().probeAll(
        baseUrl: fixture.url,
        personalAccessToken: 'fixture-pat',
        probeMemoNotice: '',
        versions: [
          MemoApiVersion.v029,
          MemoApiVersion.v030,
          MemoApiVersion.v031,
        ],
      );
      expect(summary.reports, hasLength(3));
      expect(summary.hasSuccess, isFalse);
      expect(
        summary.reports.map((report) => report.failures.single.reason),
        everyElement(contains('Unsupported server version "0.32.0"')),
      );
      expect(fixture.requests, [
        'GET /api/instance/profile',
        'GET /api/v1/instance/profile',
      ]);
    },
  );
}

class _ProbeFixture {
  _ProbeFixture(
    this.server,
    this.reportedVersion,
    this.failReadback,
    this.failDelete,
  );

  final HttpServer server;
  final String reportedVersion;
  final bool failReadback;
  final bool failDelete;
  final requests = <String>[];
  final listStates = <String?>[];
  String? memoContent;

  Uri get url => Uri.parse('http://127.0.0.1:${server.port}');
  Future<void> close() async => server.close(force: true);

  static Future<_ProbeFixture> start({
    String reportedVersion = '0.30.0',
    bool failReadback = false,
    bool failDelete = false,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fixture = _ProbeFixture(
      server,
      reportedVersion,
      failReadback,
      failDelete,
    );
    server.listen(fixture._handle);
    return fixture;
  }

  Future<void> _handle(HttpRequest request) async {
    final auth = request.headers.value(HttpHeaders.authorizationHeader);
    final route = '${request.method} ${request.uri.path}';
    requests.add(route);
    final body = await utf8.decoder.bind(request).join();
    final response = request.response;
    if ((failReadback && route == 'GET /api/v1/memos/fixture-memo') ||
        (failDelete && route == 'DELETE /api/v1/memos/fixture-memo')) {
      response.statusCode = 503;
      await response.close();
      return;
    }
    final payload = switch ((route, auth)) {
      ('GET /api/v1/instance/profile', null) => {'version': reportedVersion},
      ('GET /api/v1/auth/me', 'Bearer fixture-pat') => {
        'user': {'name': 'users/demo', 'username': 'demo'},
      },
      ('GET /api/v1/memos', 'Bearer fixture-pat') => _list(request),
      ('POST /api/v1/memos', 'Bearer fixture-pat') => _write(request, body),
      ('PATCH /api/v1/memos/fixture-memo', 'Bearer fixture-pat') => _write(
        request,
        body,
      ),
      ('GET /api/v1/memos/fixture-memo', 'Bearer fixture-pat') => _memo(),
      ('DELETE /api/v1/memos/fixture-memo', 'Bearer fixture-pat') => _delete(),
      _ => null,
    };
    response.headers.contentType = ContentType.json;
    response.statusCode = payload == null ? 404 : 200;
    response.write(
      jsonEncode(payload ?? {'message': 'Unexpected route or payload'}),
    );
    await response.close();
  }

  Map<String, Object?> _list(HttpRequest request) {
    listStates.add(request.uri.queryParameters['state']);
    return {'memos': []};
  }

  Map<String, Object?>? _write(HttpRequest request, String body) {
    final fields = jsonDecode(body) as Map<String, Object?>;
    final content = fields['content'];
    if (content is! String ||
        (request.method == 'POST' && fields['visibility'] != 'PRIVATE') ||
        (request.method == 'PATCH' &&
            request.uri.queryParameters['updateMask'] != 'content')) {
      return null;
    }
    memoContent = content;
    return _memo();
  }

  Map<String, Object?> _memo() => {
    'name': 'memos/fixture-memo',
    'creator': 'users/demo',
    'state': 'NORMAL',
    'visibility': 'PRIVATE',
    'content': memoContent,
    'createTime': '2024-01-01T00:00:00Z',
    'updateTime': '2024-01-01T00:01:00Z',
  };

  Map<String, Object?> _delete() {
    memoContent = null;
    return {};
  }
}
