import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_memos_rest_server.dart';

/// A comment on a memo shared with a Space. The app gives a comment its
/// memo's audience; a SPACE comment needs a Space, or the calendar
/// releases refuse it with 400 `SPACE visibility requires a space`
/// (`prepareMemoCreate`, `memo_create_helpers.go` at 26.11.1 and 26.11.3,
/// used by `CreateMemoComment` and by `CreateMemo{parent}`). On those
/// releases the app reads the memo's Space and sends it with the comment.
/// 0.31 takes the same rule (`memo_create_helpers.go@v0.31.0:56`) and gets
/// the same request; 0.30 has no Spaces and sends what it sent before.
class _SpaceCommentServer {
  _SpaceCommentServer(this.reported);

  final String reported;
  late final FakeMemosRestServer server;

  bool get hasCommentRoutes => reported != '26.11.2' && reported != '26.11.3';

  static Future<_SpaceCommentServer> start(String reported) async {
    final fake = _SpaceCommentServer(reported);
    fake.server = await FakeMemosRestServer.start(reported, fake._handle);
    return fake;
  }

  Object? _created(Map<String, dynamic> body, {required String? parent}) {
    if (body['visibility'] == 'SPACE' &&
        (body['space'] as String? ?? '').isEmpty) {
      return const FakeReply({
        'code': 3,
        'message': 'SPACE visibility requires a space',
      }, status: HttpStatus.badRequest);
    }
    return fixtureMemo(
      'new',
      content: body['content'] as String,
      visibility: body['visibility'] as String? ?? 'PRIVATE',
      parent: parent,
      extra: {if (body['space'] != null) 'space': body['space']},
    );
  }

  Object? _handle(RecordedRequest request) {
    final route = request.route!;
    if (route == 'memos/team' && request.method == 'GET') {
      return fixtureMemo(
        'team',
        visibility: 'SPACE',
        extra: {'space': 'spaces/team'},
      );
    }
    if (route == 'memos/own' && request.method == 'GET') {
      return fixtureMemo('own', visibility: 'PRIVATE');
    }
    final commentRoute = RegExp(
      r'^memos/(team|own)/comments$',
    ).firstMatch(route);
    if (commentRoute != null && hasCommentRoutes && request.method == 'POST') {
      return _created(
        request.jsonBody,
        parent: 'memos/${commentRoute.group(1)}',
      );
    }
    if (route == 'memos' && request.method == 'GET' && !hasCommentRoutes) {
      return {'memos': const <Object?>[], 'nextPageToken': ''};
    }
    if (route == 'memos' && request.method == 'POST' && !hasCommentRoutes) {
      return _created(
        request.jsonBody,
        parent: request.jsonBody['parent'] as String?,
      );
    }
    return null;
  }
}

void main() {
  for (final reported in kCalendarFixtureServerVersions) {
    group(reported, () {
      late _SpaceCommentServer fake;
      setUp(() async {
        fake = await _SpaceCommentServer.start(reported);
        addTearDown(fake.server.close);
      });

      test('a comment on a SPACE memo goes to the memo\'s Space', () async {
        final server = fake.server;
        final comment = await server.api().createMemoComment(
          memoUid: 'team',
          content: 'hello team',
          visibility: 'SPACE',
        );

        expect(comment.visibility, 'SPACE');
        expect(comment.space, 'spaces/team');
        expect(server.lines.first, 'GET /api/memos/team');
        final post = server.requests.last;
        expect(post.method, 'POST');
        expect(post.jsonBody['visibility'], 'SPACE');
        expect(post.jsonBody['space'], 'spaces/team');
        expect(post.jsonBody['content'], 'hello team');
        expect(server.goneRequests, isEmpty);
      });

      test('any other comment is sent as before', () async {
        final server = fake.server;
        await server.api().createMemoComment(
          memoUid: 'own',
          content: 'note to self',
          visibility: 'PRIVATE',
        );

        expect(server.lines, isNot(contains('GET /api/memos/own')));
        expect(server.requests.last.jsonBody.containsKey('space'), isFalse);
      });
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    test(
      '0.31 sends a SPACE comment to the memo\'s Space (${platform.name})',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final fake = await _SpaceCommentServer.start('0.31.0');
        addTearDown(fake.server.close);
        final server = fake.server;

        final comment = await server.api().createMemoComment(
          memoUid: 'team',
          content: 'hello team',
          visibility: 'SPACE',
        );

        expect(comment.space, 'spaces/team');
        expect(server.lines, [
          'GET /api/v1/memos/team',
          'POST /api/v1/memos/team/comments',
        ]);
        expect(server.requests.last.jsonBody, {
          'content': 'hello team',
          'visibility': 'SPACE',
          'space': 'spaces/team',
        });

        // Any other comment is sent as before, with no read first.
        server.requests.clear();
        await server.api().createMemoComment(
          memoUid: 'own',
          content: 'note to self',
          visibility: 'PRIVATE',
        );
        expect(server.lines, ['POST /api/v1/memos/own/comments']);
        expect(server.requests.single.jsonBody, {
          'content': 'note to self',
          'visibility': 'PRIVATE',
        });
      },
    );

    // 0.30 has no Spaces: whatever audience the comment names, the request
    // is the one it always was.
    test('0.30 sends a comment as before (${platform.name})', () async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final fake = await _SpaceCommentServer.start('0.30.0');
      addTearDown(fake.server.close);
      final server = fake.server;

      await expectLater(
        server.api().createMemoComment(
          memoUid: 'team',
          content: 'hello team',
          visibility: 'SPACE',
        ),
        throwsA(anything),
      );
      expect(server.lines, ['POST /api/v1/memos/team/comments']);
      expect(server.requests.single.jsonBody, {
        'content': 'hello team',
        'visibility': 'SPACE',
      });
    });
  }
}
