import 'package:flutter_test/flutter_test.dart';

import 'support/fake_memos_rest_server.dart';

/// A list of a memo's reactions names each query field once on the
/// calendar (26.x) releases: a real 26.11.3 server refuses `pageSize` and
/// `page_size` together with 400 `duplicate field "page_size"` (phase 7a),
/// as it reads both into one field. 0.30 and 0.31 are asked as before.
void main() {
  /// Answers as 26.11.3 does: a query that names a field twice, in either
  /// spelling, is refused.
  Object? reactionsRoute(RecordedRequest request) {
    if (request.route != 'memos/one/reactions') return null;
    for (final (camel, snake) in const [
      ('pageSize', 'page_size'),
      ('pageToken', 'page_token'),
    ]) {
      if (request.query.containsKey(camel) &&
          request.query.containsKey(snake)) {
        return FakeReply({
          'code': 3,
          'message': 'duplicate field "$snake"',
          'details': const <Object?>[],
        }, status: 400);
      }
    }
    return {
      'reactions': [
        {
          'name': 'memos/one/reactions/1',
          'creator': 'users/demo',
          'contentId': 'memos/one',
          'reactionType': '👍',
        },
      ],
      'nextPageToken': '',
    };
  }

  for (final reported in kCalendarFixtureServerVersions) {
    test('$reported names each reaction query field once', () async {
      final server = await FakeMemosRestServer.start(reported, reactionsRoute);
      addTearDown(server.close);
      final api = server.api();

      final first = await api.listMemoReactions(memoUid: 'one');
      await api.listMemoReactions(memoUid: 'one', pageToken: 'next');

      expect(first.reactions, hasLength(1));
      expect(
        [for (final request in server.requests) request.query],
        [
          {'pageSize': '50'},
          {'pageSize': '50', 'pageToken': 'next'},
        ],
      );
    });
  }

  for (final reported in ['0.30.0', '0.31.0']) {
    test('$reported is asked for reactions in both spellings', () async {
      final server = await FakeMemosRestServer.start(
        reported,
        (request) => request.route == 'memos/one/reactions'
            ? {'reactions': const <Object?>[], 'nextPageToken': ''}
            : null,
      );
      addTearDown(server.close);

      await server.api().listMemoReactions(memoUid: 'one', pageToken: 'next');

      expect(server.requests.single.query, {
        'pageSize': '50',
        'page_size': '50',
        'pageToken': 'next',
        'page_token': 'next',
      });
    });
  }
}
