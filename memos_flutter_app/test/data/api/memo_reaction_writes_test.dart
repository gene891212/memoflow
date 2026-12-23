import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/models/reaction.dart';

import 'support/fake_memos_rest_server.dart';

/// Adding and removing a like on the calendar releases (26.10.0 to 26.11.3),
/// with what upstream serves at those tags (`proto/api/memo_service.proto`
/// and `server/api/reaction_service.go`, the same at 26.10.0, 26.11.1,
/// 26.11.2 and 26.11.3):
///
/// * `POST /api/{parent=memos/*}/reactions`, body `*`:
///   `UpsertMemoReactionRequest{parent, reaction}`, of which only
///   `reaction.reaction_type` is read; any text is taken as the type;
/// * `DELETE /api/{name=memos/*/reactions/*}`;
/// * a `Reaction` is `{name, creator, reactionType, createTime}`, with no
///   content id.
///
/// A real 26.11.3 server took exactly these requests (phase 7c-a).
void main() {
  const like = '\u2764\uFE0F';

  /// Keeps the reactions of memo `one` as a 26.x server does.
  Object? Function(RecordedRequest) reactionsServer() {
    final reactions = <Map<String, Object?>>[];
    var nextId = 7;
    return (request) {
      if (request.route == 'memos/one/reactions') {
        if (request.method == 'GET') {
          return {'reactions': reactions, 'nextPageToken': ''};
        }
        if (request.method == 'POST') {
          final body = request.jsonBody;
          final reaction = <String, Object?>{
            'name': 'memos/one/reactions/${nextId++}',
            'creator': 'users/demo',
            'reactionType': (body['reaction'] as Map)['reactionType'],
            'createTime': '2026-11-01T00:00:00Z',
          };
          reactions.add(reaction);
          return reaction;
        }
      }
      final route = request.route ?? '';
      if (request.method == 'DELETE' &&
          route.startsWith('memos/one/reactions/')) {
        final before = reactions.length;
        reactions.removeWhere((reaction) => reaction['name'] == route);
        return reactions.length < before
            ? const <String, Object?>{}
            : const FakeReply({
                'code': 7,
                'message': 'permission denied',
              }, status: 403);
      }
      return null;
    };
  }

  for (final reported in kCalendarFixtureServerVersions) {
    group(reported, () {
      test('the released app adds a like in the shape the server '
          'reads', () async {
        final server = await FakeMemosRestServer.start(
          reported,
          reactionsServer(),
        );
        addTearDown(server.close);

        final created = await server.api().upsertMemoReaction(
          memoUid: 'one',
          reactionType: like,
        );

        expect(server.lines, ['POST /api/memos/one/reactions']);
        expect(server.requests.single.jsonBody, {
          'parent': 'memos/one',
          'reaction': {'reactionType': like},
        });
        expect(created.name, 'memos/one/reactions/7');
        expect(created.reactionType, like);
        expect(created.creator, 'users/demo');
      });

      test('the released app removes the like it added, and one it '
          'listed', () async {
        final server = await FakeMemosRestServer.start(
          reported,
          reactionsServer(),
        );
        addTearDown(server.close);
        final api = server.api();

        final added = await api.upsertMemoReaction(
          memoUid: 'one',
          reactionType: like,
        );
        await api.deleteMemoReaction(reaction: added);
        await api.upsertMemoReaction(memoUid: 'one', reactionType: like);
        final listed = (await api.listMemoReactions(memoUid: 'one')).reactions;
        expect(listed.single.contentId, isEmpty);
        await api.deleteMemoReaction(reaction: listed.single);

        expect(server.lines, [
          'POST /api/memos/one/reactions',
          'DELETE /api/memos/one/reactions/7',
          'POST /api/memos/one/reactions',
          'GET /api/memos/one/reactions',
          'DELETE /api/memos/one/reactions/8',
        ]);
        for (final request in server.requests) {
          if (request.method == 'DELETE') expect(request.rawBody, isEmpty);
        }
        expect(server.goneRequests, isEmpty);
        expect(
          (await api.listMemoReactions(memoUid: 'one')).reactions,
          isEmpty,
        );
      });

      test('a reaction the server named only by its id cannot be '
          'removed under /api/v1', () async {
        final server = await FakeMemosRestServer.start(
          reported,
          reactionsServer(),
        );
        addTearDown(server.close);

        await expectLater(
          server.api().deleteMemoReaction(
            reaction: const Reaction(
              name: '',
              creator: 'users/demo',
              contentId: '',
              reactionType: like,
              legacyId: 7,
            ),
          ),
          throwsArgumentError,
        );
        expect(server.requests, isEmpty);
      });
    });
  }
}
