import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_comment_error.dart';
import 'package:memos_flutter_app/data/api/memos_api.dart';

import 'support/fake_memos_rest_server.dart';

/// Changing and deleting a comment (upstream-facts §1, §2, §8): a comment is
/// a memo of its own on every release, so its text is changed with
/// `UpdateMemo` (`update_mask=content`) and it is removed with `DeleteMemo`.
/// Only its author or an instance admin may do either (`CanManageMemo`,
/// `core/access/memo.go@26.11.2`); anyone else is refused with 403.
///
/// The app offers both on 0.31 and the calendar releases. 0.30 and older
/// keep what they had: comments are read and added, never changed.
class _CommentWriteServer {
  _CommentWriteServer(this.reported);

  final String reported;
  late final FakeMemosRestServer server;

  /// The status the server answers a change or delete of `memos/c1` with.
  int writeStatus = HttpStatus.ok;

  /// The status the server answers a new comment with.
  int createStatus = HttpStatus.ok;

  bool get hasCommentRoutes => reported != '26.11.2' && reported != '26.11.3';

  static Future<_CommentWriteServer> start(String reported) async {
    final fake = _CommentWriteServer(reported);
    fake.server = await FakeMemosRestServer.start(reported, fake._handle);
    return fake;
  }

  Object? _refusal(int status) => FakeReply({
    'code': status == HttpStatus.forbidden ? 7 : 13,
    'message': status == HttpStatus.forbidden ? 'permission denied' : 'boom',
  }, status: status);

  Object? _handle(RecordedRequest request) {
    final route = request.route!;
    if (route == 'memos/c1' && request.method == 'PATCH') {
      if (writeStatus != HttpStatus.ok) return _refusal(writeStatus);
      return fixtureMemo(
        'c1',
        content: request.jsonBody['content'] as String,
        parent: 'memos/top',
      );
    }
    if (route == 'memos/c1' && request.method == 'DELETE') {
      if (writeStatus != HttpStatus.ok) return _refusal(writeStatus);
      return const <String, Object?>{};
    }
    if (route == 'memos/top/comments' && request.method == 'POST') {
      if (!hasCommentRoutes) return null;
      if (createStatus != HttpStatus.ok) return _refusal(createStatus);
      return fixtureMemo('new', parent: 'memos/top');
    }
    if (route == 'memos' && request.method == 'GET') {
      return {'memos': const <Object?>[]};
    }
    if (route == 'memos' && request.method == 'POST') {
      if (createStatus != HttpStatus.ok) return _refusal(createStatus);
      return fixtureMemo('new', parent: request.jsonBody['parent'] as String?);
    }
    return null;
  }
}

void main() {
  for (final reported in kFixtureServerVersions) {
    final offered = reported != '0.30.0';
    group('$reported comment writes', () {
      late _CommentWriteServer fake;
      late FakeMemosRestServer server;
      late MemosApi api;
      setUp(() async {
        fake = await _CommentWriteServer.start(reported);
        server = fake.server;
        addTearDown(server.close);
        // What the released app is built with.
        api = server.api();
      });

      test('the released app adds comments', () async {
        expect(api.allowsWrite(MemosPilotWrite.comments), isTrue);
        final comment = await api.createMemoComment(
          memoUid: 'top',
          content: 'hello',
          visibility: 'PRIVATE',
        );
        expect(comment.parent, 'memos/top');
      });

      test(
        offered
            ? 'offers changing and deleting a comment'
            : 'offers no change or delete of a comment, as before',
        () {
          expect(api.editsMemoComments, offered);
        },
      );

      if (offered) {
        test('changes the text of a comment and nothing else', () async {
          final comment = await api.updateMemoComment(
            commentUid: 'c1',
            content: 'edited',
          );

          expect(comment.uid, 'c1');
          expect(comment.content, 'edited');
          final request = server.requests.single;
          expect(request.line, 'PATCH ${server.prefix}/memos/c1');
          expect(request.query, {'updateMask': 'content'});
          expect(request.jsonBody, {'name': 'memos/c1', 'content': 'edited'});
          expect(server.goneRequests, isEmpty);
        });

        test('deletes a comment with DeleteMemo', () async {
          await api.deleteMemoComment(commentUid: 'c1');

          final request = server.requests.single;
          expect(request.line, 'DELETE ${server.prefix}/memos/c1');
          expect(request.query, isEmpty);
          expect(server.goneRequests, isEmpty);
        });

        test('a comment the server does not let this user change is '
            'reported as such', () async {
          fake.writeStatus = HttpStatus.forbidden;

          await expectLater(
            api.updateMemoComment(commentUid: 'c1', content: 'edited'),
            throwsA(isA<MemoCommentWriteDeniedException>()),
          );
          await expectLater(
            api.deleteMemoComment(commentUid: 'c1'),
            throwsA(isA<MemoCommentWriteDeniedException>()),
          );
        });

        test('any other refusal is left as it is', () async {
          fake.writeStatus = HttpStatus.internalServerError;

          await expectLater(
            api.deleteMemoComment(commentUid: 'c1'),
            throwsA(isNot(isA<MemoCommentWriteDeniedException>())),
          );
        });
      } else {
        test('sends no change or delete of a comment', () async {
          await expectLater(
            api.updateMemoComment(commentUid: 'c1', content: 'edited'),
            throwsUnsupportedError,
          );
          await expectLater(
            api.deleteMemoComment(commentUid: 'c1'),
            throwsUnsupportedError,
          );
          expect(server.requests, isEmpty);
        });
      }

      test('a comment the server does not let this user add is reported '
          'as such', () async {
        fake.createStatus = HttpStatus.forbidden;

        await expectLater(
          api.createMemoComment(
            memoUid: 'top',
            content: 'hello',
            visibility: 'PRIVATE',
          ),
          throwsA(isA<MemoCommentWriteDeniedException>()),
        );
      });
    });
  }

  for (final reported in kCalendarFixtureServerVersions) {
    test('$reported sends no comment write while the switch is off', () async {
      final fake = await _CommentWriteServer.start(reported);
      addTearDown(fake.server.close);
      final api = fake.server.api(writes: const MemosPilotWrites());

      await expectLater(
        api.updateMemoComment(commentUid: 'c1', content: 'edited'),
        throwsA(isA<MemosWriteNotEnabledError>()),
      );
      await expectLater(
        api.deleteMemoComment(commentUid: 'c1'),
        throwsA(isA<MemosWriteNotEnabledError>()),
      );
      expect(fake.server.requests, isEmpty);
    });
  }
}
