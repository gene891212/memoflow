import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/state/memos/memo_engagement_provider.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

import '../../data/api/support/fake_memos_rest_server.dart';

/// The like button of a memo, through the client the app builds, on every
/// server family that has `memos/{id}/reactions`: 0.30 and 0.31 as before,
/// and the calendar releases, where a real 26.11.3 took the like (phase
/// 7c-a) and the app used to refuse it before sending.
void main() {
  const request = MemoEngagementRequest(
    memoUid: 'one',
    memoVisibility: 'PRIVATE',
  );

  for (final reported in kFixtureServerVersions) {
    test('$reported likes a memo and takes the like back', () async {
      final reactions = <Map<String, Object?>>[];
      var nextId = 1;
      final server = await FakeMemosRestServer.start(reported, (request) {
        final route = request.route ?? '';
        if (route == 'memos/one/reactions' && request.method == 'GET') {
          return {'reactions': reactions, 'nextPageToken': ''};
        }
        if (route == 'memos/one/reactions' && request.method == 'POST') {
          final body = request.jsonBody;
          final reaction = <String, Object?>{
            'name': 'memos/one/reactions/${nextId++}',
            'creator': 'users/demo',
            if (!_isCalendar(reported)) 'contentId': 'memos/one',
            'reactionType': (body['reaction'] as Map)['reactionType'],
          };
          reactions.add(reaction);
          return reaction;
        }
        if (route == 'memos/one/comments' ||
            (route == 'memos' && request.method == 'GET')) {
          return {'memos': const [], 'comments': const [], 'totalSize': 0};
        }
        if (request.method == 'DELETE' &&
            route.startsWith('memos/one/reactions/')) {
          reactions.removeWhere((reaction) => reaction['name'] == route);
          return const <String, Object?>{};
        }
        return null;
      });
      addTearDown(server.close);
      final container = ProviderContainer(
        overrides: [
          appSessionProvider.overrideWith((ref) => _Session(reported)),
          memosApiProvider.overrideWithValue(server.api()),
        ],
      );
      addTearDown(container.dispose);
      final provider = memoEngagementControllerProvider(request);
      final controller = container.read(provider.notifier);

      await controller.loadReactions();
      await controller.toggleLike();

      expect(container.read(provider).snapshot.hasUserLike('users/demo'), true);
      expect(reactions, hasLength(1));
      expect(reactions.single['reactionType'], kMemoLikeReactionType);

      await controller.toggleLike();

      expect(
        container.read(provider).snapshot.hasUserLike('users/demo'),
        false,
      );
      expect(reactions, isEmpty);
      expect(server.goneRequests, isEmpty);
      expect(server.lines.where((line) => !line.startsWith('GET')), [
        'POST ${server.prefix}/memos/one/reactions',
        'DELETE ${server.prefix}/memos/one/reactions/1',
      ]);
    });
  }
}

bool _isCalendar(String reported) => reported.startsWith('26.');

class _Session extends AppSessionController {
  _Session(String version)
    : super(
        AsyncValue.data(
          AppSessionState(
            accounts: [
              Account(
                key: 'demo',
                baseUrl: Uri.parse('https://example.invalid/'),
                personalAccessToken: 'fixture-pat',
                user: const User(
                  name: 'users/demo',
                  username: 'demo',
                  displayName: '',
                  avatarUrl: '',
                  description: '',
                ),
                instanceProfile: InstanceProfile(
                  version: version,
                  mode: '',
                  instanceUrl: '',
                  owner: '',
                ),
              ),
            ],
            currentKey: 'demo',
          ),
        ),
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
