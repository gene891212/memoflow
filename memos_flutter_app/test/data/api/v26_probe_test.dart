import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_probe.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/memo_location.dart';

/// Phase 5a: the login probe of the calendar (26.x) families is a real probe:
/// current user, one page of each state, then one private text memo that is
/// created, read back and deleted. It never edits (the pilot does not).

void main() {
  const pat = 'memos_pat_fixture';

  Future<MemoApiVersionProbeReport> probe(
    _CalendarFixture fixture, {
    MemoApiVersion? version,
    String token = pat,
    bool loginReadsValidated = false,
    String notice = 'Fixture note',
  }) => const MemoApiProbeService().probeSingle(
    baseUrl: fixture.url,
    personalAccessToken: token,
    version: version ?? parseMemoApiVersion(fixture.reportedVersion)!,
    probeMemoNotice: notice,
    // The login flow defers cleanup; a calendar probe must not rely on it.
    deferCleanup: true,
    v030LoginReadsValidated: loginReadsValidated,
  );

  for (final version in ['26.10.0', '26.11.1', '26.11.3', '26.12.0']) {
    test(
      '$version probe reads, creates one private memo and removes it',
      () async {
        final fixture = await _CalendarFixture.start(version);
        final report = await probe(fixture);
        expect(report.failures.map((e) => e.toDiagnosticLine()), isEmpty);
        expect(report.passed, isTrue);
        expect(report.deferredCleanup.hasPending, isFalse);
        final uid = fixture.createdUids.single;
        expect(fixture.requests, [
          'GET /api/instance/profile',
          'GET /api/auth/me',
          'GET /api/memos',
          'GET /api/memos',
          'POST /api/memos',
          'GET /api/memos/$uid',
          'DELETE /api/memos/$uid',
        ]);
        expect(fixture.authorizations.first, isNull);
        expect(fixture.authorizations.skip(1), everyElement('Bearer $pat'));
        expect(fixture.listStates, ['NORMAL', 'ARCHIVED']);
        expect(fixture.listPageSizes, ['1', '1']);
        final created = fixture.createBodies.single;
        expect(created['visibility'], 'PRIVATE');
        expect(created['pinned'], isNot(true));
        expect(created.keys, isNot(contains('location')));
        expect(created.keys, isNot(contains('attachments')));
        expect(created.keys, isNot(contains('relations')));
        expect(created['content'], contains('[MemoFlow Probe '));
        expect(created['content'], contains('Fixture note'));
        expect(fixture.memos, isEmpty, reason: 'the probe memo is removed');
      },
    );
  }

  test(
    '26.11.3 probe after a verified login skips the repeated reads',
    () async {
      final fixture = await _CalendarFixture.start('26.11.3');
      final report = await probe(fixture, loginReadsValidated: true);
      expect(report.passed, isTrue, reason: '${report.failures.length}');
      final uid = fixture.createdUids.single;
      expect(fixture.requests, [
        'GET /api/instance/profile',
        'GET /api/memos',
        'POST /api/memos',
        'GET /api/memos/$uid',
        'DELETE /api/memos/$uid',
      ]);
      expect(fixture.listStates, ['ARCHIVED']);
      expect(fixture.memos, isEmpty);
    },
  );

  test('26.11.3 probe with a wrong token stops before any write', () async {
    final fixture = await _CalendarFixture.start('26.11.3');
    final report = await probe(fixture, token: 'memos_pat_wrong');
    expect(report.passed, isFalse);
    expect(report.failures.single.step, 'current_user');
    expect(report.failures.single.statusCode, HttpStatus.unauthorized);
    expect(report.failures.single.endpoint, contains('api/auth/me'));
    expect(fixture.requests, ['GET /api/instance/profile', 'GET /api/auth/me']);
    expect(fixture.createBodies, isEmpty);
  });

  test('a probe for another family stops at discovery, before auth', () async {
    final fixture = await _CalendarFixture.start('26.11.3');
    for (final selected in [MemoApiVersion.v2610, MemoApiVersion.v031]) {
      fixture.requests.clear();
      final report = await probe(fixture, version: selected);
      expect(report.passed, isFalse);
      expect(report.failures.single.step, 'discover_version');
      expect(report.failures.single.reason, contains('Server reports 26.11.3'));
      expect(fixture.requests, ['GET /api/instance/profile']);
    }
  });

  test(
    '26.10.0 probe reports a failed create and leaves nothing behind',
    () async {
      final fixture = await _CalendarFixture.start('26.10.0')
        ..failCreate = true;
      final report = await probe(fixture);
      expect(report.passed, isFalse);
      expect(report.failures.single.step, 'create_memo');
      expect(report.failures.single.statusCode, HttpStatus.forbidden);
      expect(fixture.requests.where((r) => r.startsWith('DELETE ')), isEmpty);
      expect(fixture.memos, isEmpty);
    },
  );

  test(
    '26.10.0 probe still deletes its memo when the readback fails',
    () async {
      final fixture = await _CalendarFixture.start('26.10.0')
        ..failReadback = true;
      final report = await probe(fixture);
      expect(report.passed, isFalse);
      expect(report.failures.single.step, 'read_memo');
      expect(
        fixture.requests.where((r) => r.startsWith('DELETE ')),
        hasLength(1),
      );
      expect(fixture.memos, isEmpty);
      expect(report.deferredCleanup.hasPending, isFalse);
    },
  );

  for (final answer in ['PUBLIC', 'other name', 'lost']) {
    test('26.11.3 probe removes a memo whose create answer is unusable '
        '($answer)', () async {
      final fixture = await _CalendarFixture.start('26.11.3')
        ..createAnswer = answer;
      final report = await probe(fixture);
      expect(report.passed, isFalse);
      expect(report.failures.single.step, 'create_memo');
      // The server stored the memo although the answer could not be used.
      final uid = fixture.createdUids.single;
      expect(uid, startsWith(kMemoApiProbeMemoIdPrefix));
      expect(fixture.requests.where((r) => r.startsWith('DELETE ')), [
        'DELETE /api/memos/$uid',
      ]);
      expect(fixture.memos, isEmpty, reason: 'nothing is left behind');
      expect(fixture.requests.where((r) => r.startsWith('PATCH ')), isEmpty);
      expect(report.deferredCleanup.hasPending, isFalse);
    });
  }

  for (final status in [HttpStatus.conflict, HttpStatus.tooManyRequests]) {
    test(
      '26.11.3 probe removes a memo stored behind a $status answer',
      () async {
        final fixture = await _CalendarFixture.start('26.11.3')
          ..createAnswer = 'stored $status';
        final report = await probe(fixture);
        expect(report.passed, isFalse);
        expect(report.failures.single.step, 'create_memo');
        expect(report.failures.single.statusCode, status);
        final uid = fixture.createdUids.single;
        expect(fixture.requests.where((r) => r.startsWith('DELETE ')), [
          'DELETE /api/memos/$uid',
        ]);
        expect(fixture.memos, isEmpty, reason: 'nothing is left behind');
      },
    );
  }

  test('26.12.0 probe names a memo the server stored under its own id '
      'and deletes nothing outside the probe prefix', () async {
    final fixture = await _CalendarFixture.start('26.12.0')
      ..createAnswer = 'server id';
    final report = await probe(fixture, version: MemoApiVersion.v26113);
    expect(report.passed, isFalse);
    expect(report.failures.map((f) => f.step), ['create_memo', 'delete_memo']);
    final leftover = report.failures.last;
    expect(leftover.reason, contains('memos/ServerMade0'));
    expect(leftover.statusCode, isNull);
    expect(
      report.failures.map((f) => f.toDiagnosticLine()).join('\n'),
      contains('memos/ServerMade0'),
    );
    // The requested id was tried (the server has no such memo); the stray
    // memo is outside the probe prefix and is left alone.
    final requested = fixture.requestedIds.single;
    expect(requested, startsWith(kMemoApiProbeMemoIdPrefix));
    expect(fixture.requests.where((r) => r.startsWith('DELETE ')), [
      'DELETE /api/memos/$requested',
    ]);
    expect(fixture.memos.keys, ['ServerMade0']);
    expect(fixture.memos['ServerMade0']!['visibility'], 'PRIVATE');
    expect(report.deferredCleanup.hasPending, isFalse);
  });

  test(
    '26.11.3 probe says so when an uncertain create cannot be cleaned up',
    () async {
      final fixture = await _CalendarFixture.start('26.11.3')
        ..createAnswer = 'PUBLIC'
        ..failDelete = true;
      final report = await probe(fixture);
      expect(report.passed, isFalse);
      expect(report.failures.map((f) => f.step), [
        'create_memo',
        'delete_memo',
      ]);
      expect(
        fixture.requests.where((r) => r.startsWith('DELETE ')),
        hasLength(1),
      );
    },
  );

  test('26.10.0 probe reports a cleanup failure instead of passing', () async {
    final fixture = await _CalendarFixture.start('26.10.0')
      ..failDelete = true;
    final report = await probe(fixture);
    expect(report.passed, isFalse);
    expect(report.failures.single.step, 'delete_memo');
    expect(report.failures.single.statusCode, HttpStatus.serviceUnavailable);
    expect(
      fixture.requests.where((r) => r.startsWith('DELETE ')),
      hasLength(1),
    );
    expect(report.deferredCleanup.hasPending, isFalse);
  });

  test('the probe-only delete stays shut outside the probe memo, while a '
      'memo of the library is edited and deleted as on 0.30', () async {
    final fixture = await _CalendarFixture.start('26.11.3');
    final api = MemoApiFacade.authenticated(
      baseUrl: fixture.url,
      personalAccessToken: pat,
      version: MemoApiVersion.v26113,
      serverVersion: '26.11.3',
    );
    // A memo of the user's library: the probe-only delete refuses it, by
    // either spelling of its name, before any request.
    const libraryUid = 'a1b2c3d4e5f6';
    fixture.memos[libraryUid] = {
      'name': 'memos/$libraryUid',
      'creator': 'users/demo',
      'state': 'NORMAL',
      'visibility': 'PRIVATE',
      'content': 'of the library',
      'createTime': '2026-11-01T00:00:00Z',
      'updateTime': '2026-11-01T00:00:00Z',
    };
    await expectLater(
      api.deleteProbeMemo(memoUid: libraryUid),
      throwsUnsupportedError,
    );
    await expectLater(
      api.deleteProbeMemo(memoUid: 'memos/$libraryUid'),
      throwsUnsupportedError,
    );
    expect(fixture.requests, isEmpty, reason: 'refused before any request');
    expect(fixture.memos[libraryUid]?['content'], 'of the library');

    // The ordinary writes of a text memo are sent, naming what they change.
    final edited = await api.updateMemo(memoUid: libraryUid, content: 'edited');
    expect(edited.content, 'edited');
    expect(fixture.requests, ['PATCH /api/memos/$libraryUid']);
    expect(fixture.patchMasks.single, 'content');
    expect(fixture.patchBodies.single.keys.toSet(), {'name', 'content'});
    await api.updateMemo(memoUid: libraryUid, visibility: 'PUBLIC');
    expect(fixture.patchMasks.last, 'visibility');
    expect(fixture.memos[libraryUid]?['visibility'], 'PUBLIC');
    expect(fixture.memos[libraryUid]?['content'], 'edited');
    await api.deleteMemo(memoUid: libraryUid);
    expect(fixture.requests.last, 'DELETE /api/memos/$libraryUid');
    expect(fixture.memos, isEmpty);
    // What the phase leaves switched off is still refused before a request.
    fixture.requests.clear();
    await expectLater(
      api.updateMemo(
        memoUid: libraryUid,
        location: const MemoLocation(
          placeholder: 'here',
          latitude: 1,
          longitude: 2,
        ),
      ),
      throwsUnsupportedError,
    );
    expect(fixture.requests, isEmpty);

    // Other families have no probe-only delete; they keep deleteMemo.
    final legacy = MemoApiFacade.authenticated(
      baseUrl: fixture.url,
      personalAccessToken: pat,
      version: MemoApiVersion.v031,
      serverVersion: '0.31.0',
    );
    await expectLater(
      legacy.deleteProbeMemo(memoUid: '${kMemoApiProbeMemoIdPrefix}1'),
      throwsUnsupportedError,
    );
    expect(fixture.requests, isEmpty);
  });
}

class _CalendarFixture {
  _CalendarFixture(this._server, this.reportedVersion);

  final HttpServer _server;
  final String reportedVersion;
  final requests = <String>[];
  final authorizations = <String?>[];
  final listStates = <String?>[];
  final listPageSizes = <String?>[];
  final createBodies = <Map<String, Object?>>[];
  final patchMasks = <String?>[];
  final patchBodies = <Map<String, Object?>>[];
  final createdUids = <String>[];
  final memos = <String, Map<String, Object?>>{};
  bool failCreate = false;

  /// The memo is stored but the answer is 'PUBLIC' (another audience),
  /// 'other name' (another resource), 'lost' (the connection drops) or
  /// `stored 409` and the like (an error status). 'server id': the server ignores
  /// the requested id, stores the memo under its own and says so.
  String? createAnswer;
  final requestedIds = <String>[];
  bool failReadback = false;
  bool failDelete = false;

  Uri get url => Uri.parse('http://127.0.0.1:${_server.port}');

  static Future<_CalendarFixture> start(String reportedVersion) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final fixture = _CalendarFixture(server, reportedVersion);
    server.listen(fixture._handle);
    return fixture;
  }

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final auth = request.headers.value(HttpHeaders.authorizationHeader);
    requests.add('${request.method} $path');
    authorizations.add(auth);
    final body = await utf8.decoder.bind(request).join();
    final response = request.response;
    response.headers.contentType = ContentType.json;
    Object? payload;
    var status = HttpStatus.ok;
    if (path.startsWith('/api/v1/')) {
      // 26.x answers every removed v1 route with 410 (upstream-facts §5).
      status = HttpStatus.gone;
    } else if (request.method == 'GET' && path == '/api/instance/profile') {
      payload = {'version': reportedVersion, 'aiFeatures': <String>[]};
    } else if (auth != 'Bearer memos_pat_fixture') {
      status = HttpStatus.unauthorized;
    } else if (request.method == 'GET' && path == '/api/auth/me') {
      payload = {
        'user': {'name': 'users/demo', 'username': 'demo'},
      };
    } else if (request.method == 'GET' && path == '/api/memos') {
      listStates.add(request.uri.queryParameters['state']);
      listPageSizes.add(request.uri.queryParameters['pageSize']);
      payload = {'memos': <Object>[]};
    } else if (request.method == 'POST' && path == '/api/memos') {
      if (failCreate) {
        status = HttpStatus.forbidden;
      } else {
        final fields = (jsonDecode(body) as Map).cast<String, Object?>();
        final requestedId = request.uri.queryParameters['memoId']!;
        requestedIds.add(requestedId);
        final uid = createAnswer == 'server id' ? 'ServerMade0' : requestedId;
        createBodies.add(fields);
        createdUids.add(uid);
        payload = memos[uid] = {
          'name': 'memos/$uid',
          'creator': 'users/demo',
          'state': 'NORMAL',
          'visibility': fields['visibility'],
          'content': fields['content'],
          'createTime': '2026-11-01T00:00:00Z',
          'updateTime': '2026-11-01T00:00:00Z',
        };
        if (createAnswer == 'PUBLIC') {
          payload = {...memos[uid]!, 'visibility': 'PUBLIC'};
        } else if (createAnswer == 'other name') {
          payload = {...memos[uid]!, 'name': 'memos/another'};
        } else if (createAnswer?.startsWith('stored ') ?? false) {
          status = int.parse(createAnswer!.substring('stored '.length));
          payload = {'message': 'fixture: stored, then $status'};
        } else if (createAnswer == 'lost') {
          // Stored, but the client never sees an answer.
          (await response.detachSocket(writeHeaders: false)).destroy();
          return;
        }
      }
    } else if (path.startsWith('/api/memos/')) {
      final uid = path.substring('/api/memos/'.length);
      if (request.method == 'GET') {
        if (failReadback || memos[uid] == null) {
          status = HttpStatus.notFound;
        } else {
          payload = memos[uid];
        }
      } else if (request.method == 'DELETE') {
        if (failDelete) {
          status = HttpStatus.serviceUnavailable;
        } else if (memos.remove(uid) == null) {
          status = HttpStatus.notFound;
        } else {
          // 26.10+ deletes the comment subtree with the memo (§2).
          payload = <String, Object?>{};
        }
      } else if (request.method == 'PATCH' &&
          memos[uid] != null &&
          !uid.startsWith(kMemoApiProbeMemoIdPrefix)) {
        final fields = (jsonDecode(body) as Map).cast<String, Object?>();
        patchMasks.add(request.uri.queryParameters['updateMask']);
        patchBodies.add(fields);
        payload = memos[uid] = {
          ...memos[uid]!,
          for (final entry in fields.entries)
            if (entry.key != 'name') entry.key: entry.value,
        };
      } else {
        // The probe never edits its memo: such a PATCH is a defect.
        status = HttpStatus.methodNotAllowed;
      }
    } else {
      status = HttpStatus.notFound;
    }
    response.statusCode = status;
    response.write(jsonEncode(payload ?? {'message': 'fixture: $status'}));
    await response.close();
  }
}
