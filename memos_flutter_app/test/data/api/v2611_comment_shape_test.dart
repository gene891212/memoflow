import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/memos_api.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';

/// 26.11.0/.1 exclude comments from ListMemos and have no `parent` CEL field
/// (upstream-facts §4, §8, §13). 26.11.2/.3 include comments unless the filter
/// says `parent == null`.
class _CalendarListServer {
  _CalendarListServer._(this._server, {required this.includesComments});

  final HttpServer _server;
  final bool includesComments;
  final queries = <Map<String, String>>[];

  Uri get baseUrl => Uri.parse('http://127.0.0.1:${_server.port}/');

  static Future<_CalendarListServer> start({
    required bool includesComments,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = _CalendarListServer._(
      server,
      includesComments: includesComments,
    );
    server.listen(fake._handle);
    return fake;
  }

  Future<void> close() => _server.close(force: true);

  /// How this fake serialises a top-level memo's parent: omitted (the real
  /// 26.11 gateway), or explicitly `null` / `""` (a hypothetical proxy).
  Object? topLevelParent = _omitted;
  static const _omitted = Object();

  Map<String, Object?> _memo(String uid, {String? parent}) => {
    'name': 'memos/$uid',
    'creator': 'users/demo',
    'state': 'NORMAL',
    'content': 'body $uid',
    'visibility': 'PRIVATE',
    'createTime': '2026-11-01T00:00:00Z',
    'updateTime': '2026-11-01T00:00:00Z',
    'pinned': false,
    if (parent != null)
      'parent': parent
    else if (!identical(topLevelParent, _omitted))
      'parent': topLevelParent,
  };

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    response.headers.contentType = ContentType.json;
    if (request.method == 'GET' && request.uri.path == '/api/memos') {
      final query = request.uri.queryParameters;
      queries.add(query);
      final filter = query['filter'] ?? '';
      if (!includesComments && filter.contains('parent')) {
        response.statusCode = HttpStatus.badRequest;
        response.write(
          jsonEncode({'code': 3, 'message': 'undeclared reference to parent'}),
        );
      } else {
        final pageSize = int.parse(query['pageSize'] ?? '50');
        final memos = [
          _memo('top'),
          if (includesComments && !filter.contains('parent == null'))
            _memo('reply', parent: 'memos/top'),
        ].take(pageSize).toList();
        response.write(jsonEncode({'memos': memos}));
      }
    } else {
      response.statusCode = HttpStatus.gone;
      response.write('{"code":12,"message":"API v1 has been removed"}');
    }
    await response.close();
  }
}

void main() {
  for (final (reported, includesComments) in [
    ('26.11.0', false),
    ('26.11.1', false),
    ('26.11.2', true),
    ('26.11.3', true),
  ]) {
    group('$reported ListMemos shape', () {
      late _CalendarListServer server;
      setUp(() async {
        server = await _CalendarListServer.start(
          includesComments: includesComments,
        );
        addTearDown(server.close);
      });

      test('keeps the exact version and lists only top-level memos', () async {
        final api = MemoApiFacade.authenticated(
          baseUrl: server.baseUrl,
          personalAccessToken: 'fixture-pat',
          version: parseMemoApiVersion(reported)!,
          serverVersion: reported,
        );
        expect(api.effectiveServerVersion, reported);
        final (memos, _) = await api.listMemos(pageSize: 50, state: 'NORMAL');
        expect(memos.map((memo) => memo.uid), ['top']);
        expect(
          server.queries.single['filter'],
          includesComments ? 'parent == null' : isNull,
        );
      });

      test('verifies the login memo page', () async {
        final api = MemoApiFacade.authenticated(
          baseUrl: server.baseUrl,
          personalAccessToken: 'fixture-pat',
          version: parseMemoApiVersion(reported)!,
          serverVersion: reported,
        );
        await api.verifyLoginMemoPage();
        expect(server.queries.single['pageSize'], '1');
        expect(
          server.queries.single['filter'],
          includesComments ? 'parent == null' : isNull,
        );
      });
    });
  }

  test(
    'a stale 26.11.1 route on an upgraded server still drops replies',
    () async {
      final server = await _CalendarListServer.start(includesComments: true);
      addTearDown(server.close);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'fixture-pat',
        version: MemoApiVersion.v26113,
        serverVersion: '26.11.1',
      );
      final (memos, _) = await api.listMemos(pageSize: 50, state: 'NORMAL');
      expect(memos.map((memo) => memo.uid), ['top']);
      expect(server.queries.single['filter'], isNull);
    },
  );

  for (final emitted in [null, '']) {
    test('the stale-route guard keeps top-level memos serialised with parent '
        '${emitted == null ? 'null' : '""'}', () async {
      final server = await _CalendarListServer.start(includesComments: true);
      server.topLevelParent = emitted;
      addTearDown(server.close);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'fixture-pat',
        version: MemoApiVersion.v26113,
        serverVersion: '26.11.1',
      );
      final (memos, _) = await api.listMemos(pageSize: 50, state: 'NORMAL');
      expect(memos.map((memo) => memo.uid), ['top']);
    });
  }

  test('sessionAuthenticated keeps the reported exact version', () {
    final api = MemoApiFacade.sessionAuthenticated(
      baseUrl: Uri.parse('http://127.0.0.1:9/'),
      sessionCookie: 'memos.access-token=fixture',
      version: MemoApiVersion.v26113,
      serverVersion: '26.11.1',
    );
    expect(api.effectiveServerVersion, '26.11.1');
    expect(api.routeAdapter.listMemosIncludesComments, isFalse);
    final unauthenticated = MemoApiFacade.unauthenticated(
      baseUrl: Uri.parse('http://127.0.0.1:9/'),
      version: MemoApiVersion.v26113,
      serverVersion: '26.11.2',
    );
    expect(unauthenticated.effectiveServerVersion, '26.11.2');
    expect(unauthenticated.routeAdapter.listMemosIncludesComments, isTrue);
  });

  test('non-strict clients keep 26.x and newer on the generic adapter', () {
    for (final reported in ['26.11.2', '26.12.0', '27.1.0', '0.24.0']) {
      final api = MemosApi.authenticated(
        baseUrl: Uri.parse('http://127.0.0.1:9/'),
        personalAccessToken: 'fixture-pat',
        instanceProfile: InstanceProfile(
          version: reported,
          mode: '',
          instanceUrl: '',
          owner: '',
        ),
      );
      final adapter = api.routeAdapter;
      if (reported == '0.24.0') {
        expect(adapter.serverVersion?.toString(), '0.24.0');
        continue;
      }
      expect(adapter.apiPrefix, 'api/v1', reason: reported);
      expect(adapter.serverVersion, isNull, reason: reported);
      expect(adapter.apiFamily, isNull, reason: reported);
    }
    final strict = MemoApiFacade.authenticated(
      baseUrl: Uri.parse('http://127.0.0.1:9/'),
      personalAccessToken: 'fixture-pat',
      version: MemoApiVersion.v26113,
      serverVersion: '27.1.0',
    );
    expect(strict.routeAdapter.apiPrefix, 'api');
    expect(strict.routeAdapter.isUnverifiedNewerVersion, isTrue);
    expect(strict.isUnverifiedNewerServerVersion, isTrue);
  });

  test('saved server View filters keep replies on 26.11.1', () async {
    final server = await _CalendarListServer.start(includesComments: false);
    addTearDown(server.close);
    final api = MemoApiFacade.authenticated(
      baseUrl: server.baseUrl,
      personalAccessToken: 'fixture-pat',
      version: MemoApiVersion.v26113,
      serverVersion: '26.11.1',
    );
    await api.listMemos(
      pageSize: 50,
      state: 'NORMAL',
      filter: 'pinned',
      filterIsServerCel: true,
    );
    expect(server.queries.single['filter'], 'pinned');
  });

  // The web client of 26.11.2 adds `parent == null` to a saved View's filter
  // unless the viewer chose to see comments (`buildMemoFilter`,
  // `useCommentScopeFilter` in web/src/hooks/useMemoFilters.ts@26.11.2).
  for (final reported in ['26.11.2', '26.11.3']) {
    test('saved server View filters list no comments on $reported', () async {
      final server = await _CalendarListServer.start(includesComments: true);
      addTearDown(server.close);
      final api = MemoApiFacade.authenticated(
        baseUrl: server.baseUrl,
        personalAccessToken: 'fixture-pat',
        version: MemoApiVersion.v26113,
        serverVersion: reported,
      );
      final (memos, _) = await api.listMemos(
        pageSize: 50,
        state: 'NORMAL',
        filter: 'pinned || tag in ["a"]',
        filterIsServerCel: true,
      );
      expect(
        server.queries.single['filter'],
        '(pinned || tag in ["a"]) && parent == null',
      );
      expect(memos.map((memo) => memo.uid), ['top']);
    });
  }

  test('without the reported version the family identifier is used', () {
    final api = MemoApiFacade.authenticated(
      baseUrl: Uri.parse('http://127.0.0.1:9/'),
      personalAccessToken: 'fixture-pat',
      version: MemoApiVersion.v26113,
    );
    expect(api.effectiveServerVersion, '26.11.3');
    final mismatched = MemoApiFacade.authenticated(
      baseUrl: Uri.parse('http://127.0.0.1:9/'),
      personalAccessToken: 'fixture-pat',
      version: MemoApiVersion.v26113,
      serverVersion: '26.10.0',
    );
    expect(mismatched.effectiveServerVersion, '26.11.3');
  });
}
