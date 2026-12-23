import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/memos_api.dart';
import 'package:memos_flutter_app/data/models/notification_item.dart';
import 'package:memos_flutter_app/data/models/reaction.dart';
import 'package:memos_flutter_app/data/models/shortcut.dart';
import 'package:memos_flutter_app/data/models/user_setting.dart';

import 'support/fake_memos_rest_server.dart';

typedef _Write = ({
  String label,
  MemosPilotWrite owner,
  Future<void> Function(MemosApi api) send,
});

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

const _view = Shortcut(
  name: 'users/demo/views/one',
  id: '',
  title: 'One',
  filter: 'pinned',
);

/// Every write this change added or repaired for the 26.x servers, with the
/// switch that owns it.
final _writes = <_Write>[
  (
    label: 'create a comment',
    owner: MemosPilotWrite.comments,
    send: (api) => api.createMemoComment(
      memoUid: 'one',
      content: 'reply',
      visibility: 'PRIVATE',
    ),
  ),
  (
    label: 'change a comment',
    owner: MemosPilotWrite.comments,
    send: (api) => api.updateMemoComment(commentUid: 'one', content: 'edit'),
  ),
  (
    label: 'delete a comment',
    owner: MemosPilotWrite.comments,
    send: (api) => api.deleteMemoComment(commentUid: 'one'),
  ),
  (
    label: 'set relations',
    owner: MemosPilotWrite.relations,
    send: (api) => api.setMemoRelations(memoUid: 'one', relations: const []),
  ),
  (
    label: 'create an attachment',
    owner: MemosPilotWrite.attachments,
    send: (api) => api.createAttachment(
      attachmentId: 'file',
      filename: 'a.txt',
      mimeType: 'text/plain',
      bytes: const [1, 2, 3],
    ),
  ),
  (
    label: 'delete an attachment',
    owner: MemosPilotWrite.attachments,
    send: (api) => api.deleteAttachment(attachmentName: 'attachments/file'),
  ),
  (
    label: 'bind attachments to a memo',
    owner: MemosPilotWrite.attachments,
    send: (api) => api.setMemoAttachments(
      memoUid: 'one',
      attachmentNames: const ['attachments/file'],
    ),
  ),
  (
    label: 'upload in chunks',
    owner: MemosPilotWrite.chunkedUpload,
    send: (api) => api.uploadAttachmentChunked(
      attachmentId: 'file',
      filename: 'a.txt',
      mimeType: 'text/plain',
      totalSize: 3,
      readChunk: (offset, length) async => const [1, 2, 3],
    ),
  ),
  (
    label: 'create a View',
    owner: MemosPilotWrite.views,
    send: (api) => api.createShortcut(
      userName: 'users/demo',
      title: 'New',
      filter: 'pinned',
    ),
  ),
  (
    label: 'change a View',
    owner: MemosPilotWrite.views,
    send: (api) => api.updateShortcut(
      userName: 'users/demo',
      shortcut: _view,
      title: 'Renamed',
      filter: 'pinned',
    ),
  ),
  (
    label: 'delete a View',
    owner: MemosPilotWrite.views,
    send: (api) => api.deleteShortcut(userName: 'users/demo', shortcut: _view),
  ),
  (
    label: 'reorder Views',
    owner: MemosPilotWrite.views,
    send: (api) =>
        api.reorderMemoViews(userName: 'users/demo', names: [_view.name]),
  ),
  (
    label: 'change the general setting',
    owner: MemosPilotWrite.userSettings,
    send: (api) => api.updateUserGeneralSetting(
      userName: 'users/demo',
      setting: const UserGeneralSetting(locale: 'en'),
      updateMask: const ['locale'],
    ),
  ),
  (
    label: 'mark a notification read',
    owner: MemosPilotWrite.notifications,
    send: (api) => api.updateNotificationStatus(
      name: 'users/demo/notifications/7',
      status: 'ARCHIVED',
      source: NotificationSource.modern,
    ),
  ),
  (
    label: 'delete a notification',
    owner: MemosPilotWrite.notifications,
    send: (api) => api.deleteNotification(
      name: 'users/demo/notifications/7',
      source: NotificationSource.modern,
    ),
  ),
  (
    label: 'create a webhook',
    owner: MemosPilotWrite.webhooks,
    send: (api) => api.createUserWebhook(
      userName: 'users/demo',
      displayName: 'Hook',
      url: 'https://example.com/hook',
    ),
  ),
  (
    label: 'change a webhook',
    owner: MemosPilotWrite.webhooks,
    send: (api) => api.updateUserWebhook(
      webhook: _webhook,
      displayName: 'Renamed',
      url: 'https://example.com/hook',
    ),
  ),
  (
    label: 'delete a webhook',
    owner: MemosPilotWrite.webhooks,
    send: (api) => api.deleteUserWebhook(webhook: _webhook),
  ),
  (
    label: 'add a reaction',
    owner: MemosPilotWrite.reactions,
    send: (api) => api.upsertMemoReaction(memoUid: 'one', reactionType: '👍'),
  ),
  (
    label: 'remove a reaction',
    owner: MemosPilotWrite.reactions,
    send: (api) => api.deleteMemoReaction(reaction: _reaction),
  ),
];

MemosPilotWrites _only(MemosPilotWrite write) => MemosPilotWrites(
  comments: write == MemosPilotWrite.comments,
  relations: write == MemosPilotWrite.relations,
  attachments: write == MemosPilotWrite.attachments,
  chunkedUpload: write == MemosPilotWrite.chunkedUpload,
  views: write == MemosPilotWrite.views,
  userSettings: write == MemosPilotWrite.userSettings,
  notifications: write == MemosPilotWrite.notifications,
  webhooks: write == MemosPilotWrite.webhooks,
  reactions: write == MemosPilotWrite.reactions,
);

Iterable<RecordedRequest> _sentWrites(FakeMemosRestServer server) =>
    server.requests.where((request) => request.method != 'GET');

Matcher _refusedAs(MemosPilotWrite write) => throwsA(
  isA<MemosWriteNotEnabledError>()
      .having((error) => error.write, 'write', write)
      // Callers that already handle an unsupported server keep working.
      .having((error) => error, 'as UnsupportedError', isUnsupportedError),
);

bool _exists(_Write write, String reported) =>
    write.label != 'reorder Views' ||
    reported == '26.11.2' ||
    reported == '26.11.3';

void main() {
  // A memo's attachments and relations are sent through the queue on
  // every server (phase 4a), saved Views are written like on 0.31
  // (phase 4b), comments are added, changed and deleted (phase 4c), and
  // likes are added and taken back (phase 7c); every other switched write
  // stays off.
  const releasedOn = {
    MemosPilotWrite.comments,
    MemosPilotWrite.relations,
    MemosPilotWrite.attachments,
    MemosPilotWrite.chunkedUpload,
    MemosPilotWrite.views,
    MemosPilotWrite.reactions,
  };

  test('the released app has the writes of a memo, comments, Views and '
      'likes on, the others off', () {
    for (final write in MemosPilotWrite.values) {
      expect(
        MemosPilotWrites.released.allows(write),
        releasedOn.contains(write),
        reason: '$write',
      );
    }
  });

  for (final reported in kCalendarFixtureServerVersions) {
    group(reported, () {
      late FakeMemosRestServer server;

      setUp(() async {
        server = await FakeMemosRestServer.start(reported, fixtureAnyRoute);
        addTearDown(server.close);
      });

      for (final write in _writes.where((w) => _exists(w, reported))) {
        final released = releasedOn.contains(write.owner);
        test('a client built the way the app builds it '
            '${released ? 'does' : 'does not'} ${write.label}', () async {
          // No `pilotWrites`: exactly what the session provider calls.
          final api = MemoApiFacade.authenticated(
            baseUrl: server.baseUrl,
            personalAccessToken: 'fixture-pat',
            version: server.family,
            serverVersion: reported,
          );

          expect(api.allowsWrite(write.owner), released);
          if (released) {
            await write.send(api);
            expect(_sentWrites(server), isNotEmpty);
          } else {
            await expectLater(write.send(api), _refusedAs(write.owner));
            expect(server.requests, isEmpty);
          }
        });

        test('only its own switch lets it ${write.label}', () async {
          for (final other in MemosPilotWrite.values) {
            if (other == write.owner) continue;
            await expectLater(
              write.send(server.api(writes: _only(other))),
              _refusedAs(write.owner),
              reason: 'with only $other on',
            );
          }
          expect(server.requests, isEmpty);

          await write.send(server.api(writes: _only(write.owner)));

          expect(_sentWrites(server), isNotEmpty);
          expect(server.goneRequests, isEmpty);
        });
      }
    });
  }

  test('reordering Views is not offered before 26.11.2, switch or '
      'not', () async {
    for (final reported in ['0.31.0', '26.10.0', '26.11.1']) {
      final server = await FakeMemosRestServer.start(reported, fixtureAnyRoute);
      addTearDown(server.close);

      await expectLater(
        server
            .api(writes: const MemosPilotWrites.all())
            .reorderMemoViews(userName: 'users/demo', names: [_view.name]),
        throwsA(
          isUnsupportedError.having(
            (error) => error,
            'not a switch refusal',
            isNot(isA<MemosWriteNotEnabledError>()),
          ),
        ),
      );
      expect(server.requests, isEmpty);
    }
  });

  group('0.31.0', () {
    late FakeMemosRestServer server;

    setUp(() async {
      server = await FakeMemosRestServer.start('0.31.0', fixtureAnyRoute);
      addTearDown(server.close);
    });

    test('keeps sending the writes it sent before, without a switch', () async {
      final api = server.api();
      for (final write in _writes) {
        if (write.owner == MemosPilotWrite.chunkedUpload ||
            write.label == 'reorder Views') {
          continue;
        }
        expect(api.allowsWrite(write.owner), isTrue, reason: write.label);
        final before = _sentWrites(server).length;
        await write.send(api);
        expect(
          _sentWrites(server).length,
          greaterThan(before),
          reason: write.label,
        );
      }
    });

    test('uploads in chunks only where that is switched on', () async {
      final upload = _writes.singleWhere(
        (write) => write.owner == MemosPilotWrite.chunkedUpload,
      );

      await expectLater(
        upload.send(server.api(writes: const MemosPilotWrites())),
        _refusedAs(MemosPilotWrite.chunkedUpload),
      );
      expect(server.requests, isEmpty);

      // The released app has it on.
      await upload.send(server.api());
      expect(server.lines, ['POST /api/v1/attachments:upload']);
    });
  });

  test('0.30.0 has no switched write', () async {
    final server = await FakeMemosRestServer.start('0.30.0', fixtureAnyRoute);
    addTearDown(server.close);
    final api = server.api();

    for (final write in MemosPilotWrite.values) {
      if (write == MemosPilotWrite.chunkedUpload) continue;
      expect(api.allowsWrite(write), isTrue, reason: '$write');
    }
  });

  test('a version string alone turns on no more than the released app '
      'has', () async {
    final server = await FakeMemosRestServer.start('26.11.3', fixtureAnyRoute);
    addTearDown(server.close);
    final api = MemoApiFacade.authenticatedByVersionString(
      baseUrl: server.baseUrl,
      personalAccessToken: 'fixture-pat',
      version: MemoApiVersion.v26113.versionString,
    );

    for (final write in _writes) {
      if (releasedOn.contains(write.owner)) continue;
      await expectLater(write.send(api), throwsUnsupportedError);
    }
    expect(server.requests, isEmpty);
  });
}
