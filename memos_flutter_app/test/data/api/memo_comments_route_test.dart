import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/memo_comment_error.dart';
import 'package:memos_flutter_app/data/api/memos_api.dart';

import 'support/fake_memos_rest_server.dart';

/// How each release serves the comments of `memos/top` (upstream-facts §8):
/// 0.30 / 0.31 `…/comments` answering `memos`; 26.10 – 26.11.1 `…/comments`
/// answering `comments`; 26.11.2+ no such route, comments are memos with a
/// `parent`, listed with a `parent` filter and created with `memo.parent`.
class _CommentServer {
  _CommentServer(this.reported);

  final String reported;
  late final FakeMemosRestServer server;
  final created = <Map<String, dynamic>>[];

  /// Not a release: a server that knows the `parent` filter and still
  /// stores a new comment as a top-level memo.
  bool dropsParentOnCreate = false;
  int deleteStatus = HttpStatus.ok;
  int? parentFilterStatus;

  bool get hasCommentRoutes => reported != '26.11.2' && reported != '26.11.3';
  bool get isCalendar => reported.startsWith('26.');

  static Future<_CommentServer> start(String reported) async {
    final fake = _CommentServer(reported);
    fake.server = await FakeMemosRestServer.start(reported, fake._handle);
    return fake;
  }

  List<Map<String, Object?>> get _comments => [
    fixtureMemo('c2', content: 'second', parent: 'memos/top'),
    fixtureMemo('c1', content: 'first', parent: 'memos/top'),
  ];

  Object? _handle(RecordedRequest request) {
    final route = request.route!;
    if (route == 'memos/top/comments') {
      if (!hasCommentRoutes) return null;
      if (request.method == 'GET') {
        return {
          isCalendar ? 'comments' : 'memos': _comments,
          'nextPageToken': request.query['pageToken'] == null ? 'next' : '',
        };
      }
      created.add(request.jsonBody);
      return fixtureMemo(
        'new',
        content: request.jsonBody['content'] as String,
        visibility: request.jsonBody['visibility'] as String,
        parent: 'memos/top',
      );
    }
    if (route == 'memos' && request.method == 'GET') {
      final filter = request.query['filter'] ?? '';
      if (filter.contains('parent') && parentFilterStatus != null) {
        return FakeReply({
          'code': 13,
          'message': 'boom',
        }, status: parentFilterStatus!);
      }
      if (filter.contains('parent') && hasCommentRoutes) {
        return const FakeReply({
          'code': 3,
          'message': 'undeclared reference to parent',
        }, status: HttpStatus.badRequest);
      }
      return {
        'memos': filter == 'parent == "memos/top"'
            ? _comments
            : [
                fixtureMemo('top', extra: {'commentCount': 2}),
              ],
        'nextPageToken': request.query['pageToken'] == null ? 'next' : '',
      };
    }
    if (route == 'memos' && request.method == 'POST') {
      created.add(request.jsonBody);
      return fixtureMemo(
        'new',
        content: request.jsonBody['content'] as String,
        // CreateMemo without a visibility stores a private memo.
        visibility: request.jsonBody['visibility'] as String? ?? 'PRIVATE',
        // Before 26.11.2 `parent` is output only: CreateMemo ignores it.
        parent: hasCommentRoutes || dropsParentOnCreate
            ? null
            : request.jsonBody['parent'] as String?,
      );
    }
    if (route == 'memos/new' && request.method == 'DELETE') {
      return FakeReply(const <String, Object?>{}, status: deleteStatus);
    }
    if (route == 'memos/top') {
      return fixtureMemo(
        'top',
        extra: {if (!hasCommentRoutes) 'commentCount': 2},
      );
    }
    return null;
  }
}

void main() {
  for (final reported in kFixtureServerVersions) {
    group('$reported comments', () {
      late _CommentServer fake;
      late FakeMemosRestServer server;
      setUp(() async {
        fake = await _CommentServer.start(reported);
        server = fake.server;
        addTearDown(server.close);
      });

      test(
        'lists the comments of a memo on the route this release has',
        () async {
          final api = server.api();

          final page = await api.listMemoComments(memoUid: 'top', pageSize: 30);

          expect(page.memos.map((memo) => memo.uid), ['c2', 'c1']);
          expect(
            page.memos.every((memo) => memo.parent == 'memos/top'),
            isTrue,
          );
          expect(page.nextPageToken, 'next');
          expect(page.totalSize, 2);
          final request = server.requests.single;
          if (fake.hasCommentRoutes) {
            expect(request.line, 'GET ${server.prefix}/memos/top/comments');
            expect(
              request.query,
              fake.isCalendar
                  ? {'pageSize': '30'}
                  : {'pageSize': '30', 'page_size': '30'},
            );
          } else {
            expect(request.line, 'GET /api/memos');
            expect(request.query, {
              'pageSize': '30',
              'filter': 'parent == "memos/top"',
            });
          }
          expect(server.goneRequests, isEmpty);
        },
      );

      test('passes the page token and order through', () async {
        final api = server.api();

        final page = await api.listMemoComments(
          memoUid: 'top',
          pageSize: 5,
          pageToken: 'next',
          orderBy: 'create_time asc',
        );

        expect(page.nextPageToken, '');
        final query = server.requests.single.query;
        expect(query['pageToken'], 'next');
        expect(query['orderBy'], 'create_time asc');
        expect(query.containsKey('page_token'), !fake.isCalendar);
        expect(query.containsKey('order_by'), !fake.isCalendar);
      });

      test('creates a comment with the request this release accepts', () async {
        final api = server.api(writes: const MemosPilotWrites(comments: true));

        final comment = await api.createMemoComment(
          memoUid: 'top',
          content: 'hello',
          visibility: 'PROTECTED',
        );

        expect(comment.uid, 'new');
        expect(comment.parent, 'memos/top');
        expect(comment.isReply, isTrue);
        final request = server.requests.last;
        if (fake.hasCommentRoutes) {
          expect(server.lines, ['POST ${server.prefix}/memos/top/comments']);
          expect(request.jsonBody, {
            'content': 'hello',
            'visibility': 'PROTECTED',
          });
        } else {
          // First asks whether this server knows comments as memos at all.
          expect(server.lines, ['GET /api/memos', 'POST /api/memos']);
          expect(server.requests.first.query, {
            'pageSize': '1',
            'filter': 'parent == "memos/top"',
          });
          expect(request.query, isEmpty);
          expect(request.jsonBody, {
            'content': 'hello',
            'visibility': 'PROTECTED',
            'parent': 'memos/top',
          });
        }
        expect(server.goneRequests, isEmpty);
      });

      test('exposes comment_count only where the server sends it', () async {
        final api = server.api();

        final memo = await api.getMemo(memoUid: 'top');
        final (listed, _) = await api.listMemos(pageSize: 10, state: 'NORMAL');

        expect(memo.commentCount, fake.hasCommentRoutes ? isNull : 2);
        expect(memo.parent, isNull);
        expect(listed.single.uid, 'top');
        if (!fake.hasCommentRoutes) expect(listed.single.commentCount, 2);
      });
    });
  }

  for (final reported in kCalendarFixtureServerVersions) {
    test('$reported refuses a comment while its switch is off', () async {
      final fake = await _CommentServer.start(reported);
      addTearDown(fake.server.close);

      await expectLater(
        fake.server
            .api(writes: const MemosPilotWrites())
            .createMemoComment(memoUid: 'top', content: 'hello'),
        throwsUnsupportedError,
      );

      expect(fake.server.requests, isEmpty);
    });
  }

  group('a route resolved for another 26.11 release', () {
    MemosApi apiFor(
      FakeMemosRestServer server,
      String assumed, {
      MemosPilotWrites writes = MemosPilotWrites.released,
    }) => MemoApiFacade.authenticated(
      pilotWrites: writes,
      baseUrl: server.baseUrl,
      personalAccessToken: 'fixture-pat',
      version: MemoApiVersion.v26113,
      serverVersion: assumed,
    );

    test('still lists comments after the server moved from 26.11.1 to '
        '26.11.3', () async {
      final fake = await _CommentServer.start('26.11.3');
      addTearDown(fake.server.close);

      final page = await apiFor(
        fake.server,
        '26.11.1',
      ).listMemoComments(memoUid: 'top', pageSize: 30);

      expect(page.memos.map((memo) => memo.uid), ['c2', 'c1']);
      expect(fake.server.lines, [
        'GET /api/memos/top/comments',
        'GET /api/memos',
      ]);
      expect(fake.server.requests.last.query, {
        'pageSize': '30',
        'filter': 'parent == "memos/top"',
      });
    });

    test('a memo that is gone on 26.11.1 is still reported as not '
        'found', () async {
      final fake = await _CommentServer.start('26.11.1');
      addTearDown(fake.server.close);

      await expectLater(
        fake.server.api().listMemoComments(memoUid: 'gone'),
        throwsA(
          isA<DioException>().having(
            (error) => error.response?.statusCode,
            'status',
            HttpStatus.notFound,
          ),
        ),
      );
      expect(fake.server.lines.first, 'GET /api/memos/gone/comments');
    });

    group('creating a comment as a memo with a parent', () {
      Matcher notRecorded({required Object? strayMemo}) => throwsA(
        isA<MemoCommentNotRecordedException>()
            .having((error) => error.parent, 'parent', 'memos/top')
            .having((error) => error.strayMemo, 'strayMemo', strayMemo),
      );

      MemosApi commentingApi(_CommentServer fake) => apiFor(
        fake.server,
        '26.11.3',
        writes: const MemosPilotWrites(comments: true),
      );

      test('creates nothing on a server older than the route says', () async {
        // The route says 26.11.3, the server is still 26.11.1: it would
        // ignore `parent` and store a top-level memo.
        final fake = await _CommentServer.start('26.11.1');
        addTearDown(fake.server.close);

        await expectLater(
          commentingApi(
            fake,
          ).createMemoComment(memoUid: 'top', content: 'hello'),
          notRecorded(strayMemo: null),
        );

        expect(fake.server.lines, ['GET /api/memos']);
        expect(fake.created, isEmpty);
      });

      test('creates nothing when it cannot ask the server first', () async {
        final fake = await _CommentServer.start('26.11.3');
        addTearDown(fake.server.close);
        fake.parentFilterStatus = HttpStatus.internalServerError;

        await expectLater(
          commentingApi(
            fake,
          ).createMemoComment(memoUid: 'top', content: 'hello'),
          throwsA(isA<DioException>()),
        );

        expect(fake.server.lines, ['GET /api/memos']);
        expect(fake.created, isEmpty);
      });

      test('deletes the memo again when the server stored it without its '
          'parent', () async {
        final fake = await _CommentServer.start('26.11.3');
        addTearDown(fake.server.close);
        fake.dropsParentOnCreate = true;

        await expectLater(
          commentingApi(fake).createMemoComment(
            memoUid: 'top',
            content: 'hello',
            visibility: 'PUBLIC',
          ),
          notRecorded(strayMemo: null),
        );

        expect(fake.server.lines, [
          'GET /api/memos',
          'POST /api/memos',
          'DELETE /api/memos/new',
        ]);
      });

      test('names the memo it could not delete again', () async {
        final fake = await _CommentServer.start('26.11.3');
        addTearDown(fake.server.close);
        fake
          ..dropsParentOnCreate = true
          ..deleteStatus = HttpStatus.internalServerError;

        await expectLater(
          commentingApi(
            fake,
          ).createMemoComment(memoUid: 'top', content: 'hello'),
          notRecorded(strayMemo: 'memos/new'),
        );

        expect(fake.server.lines.last, 'DELETE /api/memos/new');
      });

      test('never makes a comment public on its own', () async {
        final fake = await _CommentServer.start('26.11.3');
        addTearDown(fake.server.close);

        final comment = await commentingApi(
          fake,
        ).createMemoComment(memoUid: 'top', content: 'hello');

        expect(fake.created.single, {
          'content': 'hello',
          'parent': 'memos/top',
        });
        expect(comment.visibility, 'PRIVATE');
      });
    });
  });

  test('26.11.3 quotes the parent name as one CEL string', () async {
    final fake = await _CommentServer.start('26.11.3');
    addTearDown(fake.server.close);

    await fake.server.api().listMemoComments(memoUid: r'a"b\c');

    expect(
      fake.server.requests.single.query['filter'],
      r'parent == "memos/a\"b\\c"',
    );
  });

  test('0.30.0 and 0.31.0 still default a comment to PUBLIC', () async {
    for (final reported in ['0.30.0', '0.31.0']) {
      final fake = await _CommentServer.start(reported);
      addTearDown(fake.server.close);

      await fake.server.api().createMemoComment(
        memoUid: 'top',
        content: 'hello',
      );

      expect(fake.created.single, {'content': 'hello', 'visibility': 'PUBLIC'});
    }
  });

  group('older releases keep their comment requests', () {
    test(
      '0.29 uses /api/v1/…/comments with both parameter spellings',
      () async {
        final server = await FakeMemosRestServer.start('0.29.0', (request) {
          if (request.route != 'memos/top/comments') return null;
          return request.method == 'GET'
              ? {
                  'memos': [fixtureMemo('c1', parent: 'memos/top')],
                  'totalSize': 7,
                }
              : fixtureMemo('new', parent: 'memos/top');
        });
        addTearDown(server.close);
        final api = MemoApiFacade.authenticated(
          baseUrl: server.baseUrl,
          personalAccessToken: 'fixture-pat',
          version: MemoApiVersion.v029,
        );

        final page = await api.listMemoComments(
          memoUid: 'top',
          pageSize: 30,
          pageToken: 't',
          orderBy: 'display_time desc',
        );
        await api.createMemoComment(memoUid: 'top', content: 'hello');

        expect(page.memos.single.uid, 'c1');
        expect(page.totalSize, 7);
        expect(server.lines, [
          'GET /api/v1/memos/top/comments',
          'POST /api/v1/memos/top/comments',
        ]);
        expect(server.requests.first.query, {
          'pageSize': '30',
          'page_size': '30',
          'pageToken': 't',
          'page_token': 't',
          'orderBy': 'display_time desc',
          'order_by': 'display_time desc',
        });
        expect(server.requests.last.jsonBody, {
          'content': 'hello',
          'visibility': 'PUBLIC',
        });
      },
    );

    test('0.21 uses the v2 comment routes', () async {
      final paths = <String>[];
      final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => http.close(force: true));
      http.listen((request) async {
        paths.add('${request.method} ${request.uri.path}');
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          request.method == 'GET'
              ? '{"memos":[]}'
              : '{"memo":{"name":"memos/9"}}',
        );
        await request.response.close();
      });
      final api = MemoApiFacade.authenticated(
        baseUrl: Uri.parse('http://127.0.0.1:${http.port}/'),
        personalAccessToken: 'fixture-pat',
        version: MemoApiVersion.v021,
      );

      await api.listMemoComments(memoUid: '7');
      final created = await api.createMemoComment(memoUid: '7', content: 'hi');

      expect(created.uid, '9');
      expect(paths, [
        'GET /api/v2/memos/7/comments',
        'POST /api/v2/memos/7/comments',
      ]);
    });
  });
}
