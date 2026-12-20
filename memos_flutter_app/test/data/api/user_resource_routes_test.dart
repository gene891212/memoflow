import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/models/notification_item.dart';
import 'package:memos_flutter_app/data/models/reaction.dart';
import 'package:memos_flutter_app/data/models/user_setting.dart';

import 'support/fake_memos_rest_server.dart';

// Notifications, webhooks, the access-token list, user stats and reactions:
// the routes and request shapes of upstream-facts.md §5 and of
// proto/api{,/v1}/{user,memo}_service.proto at v0.30.0, v0.31.0, 26.10.0 and
// 26.11.0 – 26.11.3 (the same in every 26.x tag).

const _webhook = UserWebhook(
  name: 'users/demo/webhooks/w1',
  url: 'https://example.com/hook',
  displayName: 'Hook',
  createTime: null,
  updateTime: null,
  legacyId: null,
);

const _reaction = Reaction(
  name: 'memos/one/reactions/r1',
  creator: 'users/demo',
  contentId: 'memos/one',
  reactionType: '👍',
);

/// 26.10 renamed the token times (upstream-facts.md §5).
Object? _tokenRoutes(RecordedRequest request, {required bool calendar}) {
  if (request.route == 'users/demo/personalAccessTokens') {
    return {
      'personalAccessTokens': [
        {
          'name': 'users/demo/personalAccessTokens/t1',
          'description': 'phone',
          if (calendar) ...{
            'createTime': '2026-11-02T00:00:00Z',
            'expireTime': '2026-12-02T00:00:00Z',
            'lastUseTime': '2026-11-03T00:00:00Z',
          } else ...{
            'createdAt': '2026-11-02T00:00:00Z',
            'expiresAt': '2026-12-02T00:00:00Z',
            'lastUsedAt': '2026-11-03T00:00:00Z',
          },
        },
      ],
    };
  }
  return fixtureAnyRoute(request);
}

void main() {
  for (final reported in kFixtureServerVersions) {
    group(reported, () {
      late FakeMemosRestServer server;

      setUp(() async {
        server = await FakeMemosRestServer.start(
          reported,
          (request) =>
              _tokenRoutes(request, calendar: reported.startsWith('26.')),
        );
        addTearDown(server.close);
      });

      String p(String route) => '${server.prefix}/$route';

      test('reads notifications, webhooks, tokens, stats and reactions '
          'under the release prefix', () async {
        final api = server.api();

        final (notifications, next) = await api.listNotifications(
          pageSize: 100,
          userName: 'users/demo',
        );
        final webhooks = await api.listUserWebhooks(userName: 'users/demo');
        final tokens = await api.listPersonalAccessTokens(
          userName: 'users/demo',
        );
        final stats = await api.getUserStatsSummary(userName: 'users/demo');
        final reactions = await api.listMemoReactions(memoUid: 'one');

        expect(server.goneRequests, isEmpty);
        expect(server.lines, [
          'GET ${p('users/demo/notifications')}',
          'GET ${p('users/demo/webhooks')}',
          'GET ${p('users/demo/personalAccessTokens')}',
          'GET ${p('users/demo:getStats')}',
          'GET ${p('memos/one/reactions')}',
        ]);
        expect(notifications.single.name, 'users/demo/notifications/7');
        expect(notifications.single.isUnread, isTrue);
        expect(next, isEmpty);
        expect(webhooks.single.name, 'users/demo/webhooks/w1');
        expect(tokens.single.name, 'users/demo/personalAccessTokens/t1');
        expect(tokens.single.createdAt, DateTime.utc(2026, 11, 2));
        expect(tokens.single.expiresAt, DateTime.utc(2026, 12, 2));
        expect(tokens.single.lastUsedAt, DateTime.utc(2026, 11, 3));
        expect(stats.totalMemoCount, 1);
        expect(reactions.reactions, isEmpty);
      });

      test('lists notifications with the query the release reads', () async {
        await server.api().listNotifications(
          pageSize: 100,
          pageToken: 'next',
          userName: 'users/demo',
        );

        expect(
          server.requests.single.query,
          server.isCalendar
              ? {'pageSize': '100', 'pageToken': 'next'}
              : {
                  'pageSize': '100',
                  'page_size': '100',
                  'pageToken': 'next',
                  'page_token': 'next',
                },
        );
      });

      test('opening a notification reads its memo names from the list, and '
          'asks for nothing else', () async {
        final api = server.api();
        final (notifications, _) = await api.listNotifications(
          userName: 'users/demo',
        );

        final refs = await api.getMemoCommentActivityRefs(
          activityId: notifications.single.activityId!,
        );

        expect(refs.commentMemoUid, 'reply');
        expect(refs.relatedMemoUid, 'one');
        expect(server.lines, ['GET ${p('users/demo/notifications')}']);
      });

      test('marks a notification read and deletes it', () async {
        final api = server.api(writes: const MemosPilotWrites.all());

        await api.updateNotificationStatus(
          name: 'users/demo/notifications/7',
          status: 'ARCHIVED',
          source: NotificationSource.modern,
        );
        await api.deleteNotification(
          name: 'users/demo/notifications/7',
          source: NotificationSource.modern,
        );

        expect(server.lines, [
          'PATCH ${p('users/demo/notifications/7')}',
          'DELETE ${p('users/demo/notifications/7')}',
        ]);
        final patch = server.requests.first;
        // 26.x requires the mask: without it the gateway takes every body
        // field, `name` included, which UpdateUserNotification refuses.
        expect(
          patch.query,
          server.isCalendar
              ? {'updateMask': 'status'}
              : {'updateMask': 'status', 'update_mask': 'status'},
        );
        expect(patch.jsonBody, {
          'name': 'users/demo/notifications/7',
          'status': 'ARCHIVED',
        });
      });

      test('creates, changes and deletes a webhook', () async {
        final api = server.api(writes: const MemosPilotWrites.all());

        await api.createUserWebhook(
          userName: 'users/demo',
          displayName: 'Hook',
          url: 'https://example.com/hook',
        );
        await api.updateUserWebhook(
          webhook: _webhook,
          displayName: 'Renamed',
          url: 'https://example.com/other',
        );
        await api.deleteUserWebhook(webhook: _webhook);

        expect(server.lines, [
          'POST ${p('users/demo/webhooks')}',
          'PATCH ${p('users/demo/webhooks/w1')}',
          'DELETE ${p('users/demo/webhooks/w1')}',
        ]);
        expect(server.requests[0].jsonBody, {
          'displayName': 'Hook',
          'url': 'https://example.com/hook',
        });
        expect(
          server.requests[1].query,
          server.isCalendar
              ? {'updateMask': 'display_name,url'}
              : {
                  'updateMask': 'display_name,url',
                  'update_mask': 'display_name,url',
                },
        );
        expect(server.requests[1].jsonBody, {
          'name': 'users/demo/webhooks/w1',
          'displayName': 'Renamed',
          'url': 'https://example.com/other',
        });
      });

      test('adds and removes a reaction', () async {
        final api = server.api(writes: const MemosPilotWrites.all());

        final added = await api.upsertMemoReaction(
          memoUid: 'one',
          reactionType: '👍',
        );
        await api.deleteMemoReaction(reaction: _reaction);

        expect(server.lines, [
          'POST ${p('memos/one/reactions')}',
          'DELETE ${p('memos/one/reactions/r1')}',
        ]);
        expect(added.name, 'memos/one/reactions/r1');
        expect(
          server.requests.first.jsonBody,
          server.isCalendar
              // UpsertMemoReactionRequest{parent, reaction}; Reaction has no
              // content id since v0.31.
              ? {
                  'parent': 'memos/one',
                  'reaction': {'reactionType': '👍'},
                }
              : {
                  'name': 'memos/one',
                  'reaction': {'contentId': 'memos/one', 'reactionType': '👍'},
                },
        );
      });
    });
  }

  for (final reported in kCalendarFixtureServerVersions) {
    test('$reported has no activity route: a notification without memo names '
        'is not looked up under the removed /api/v1', () async {
      final server = await FakeMemosRestServer.start(reported, fixtureAnyRoute);
      addTearDown(server.close);

      await expectLater(
        server.api().getMemoCommentActivityRefs(activityId: 9),
        throwsUnsupportedError,
      );
      expect(server.requests, isEmpty);
    });

    test('$reported sends no inbox notification change to the removed '
        '/api/v1', () async {
      final server = await FakeMemosRestServer.start(reported, fixtureAnyRoute);
      addTearDown(server.close);
      final api = server.api(writes: const MemosPilotWrites.all());

      await expectLater(
        api.updateNotificationStatus(
          name: 'inboxes/7',
          status: 'ARCHIVED',
          source: NotificationSource.legacy,
        ),
        throwsArgumentError,
      );
      await expectLater(
        api.deleteNotification(
          name: 'inboxes/7',
          source: NotificationSource.legacy,
        ),
        throwsArgumentError,
      );
      expect(server.requests, isEmpty);
    });

    test('$reported does not remove a reaction by a bare id under the '
        'removed /api/v1', () async {
      final server = await FakeMemosRestServer.start(reported, fixtureAnyRoute);
      addTearDown(server.close);

      await expectLater(
        server
            .api(writes: const MemosPilotWrites.all())
            .deleteMemoReaction(
              reaction: const Reaction(
                name: '',
                creator: 'users/demo',
                contentId: '',
                reactionType: '👍',
                legacyId: 4,
              ),
            ),
        throwsArgumentError,
      );
      expect(server.requests, isEmpty);
    });
  }
}
