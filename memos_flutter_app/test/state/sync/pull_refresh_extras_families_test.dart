import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_coordinator.dart';
import 'package:memos_flutter_app/application/sync/sync_request.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memos_change_signal_api.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/shortcut.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/state/memos/memo_engagement_provider.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/settings/user_settings_provider.dart';
import 'package:memos_flutter_app/state/sync/memos_change_sync_provider.dart';
import 'package:memos_flutter_app/state/sync/pull_refresh_extras_provider.dart';
import 'package:memos_flutter_app/state/sync/sync_coordinator_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

import '../../data/api/support/fake_memos_rest_server.dart';

/// Two devices on one account (phase 7d, D2 and D3). Device A changes the
/// comments and likes of memo `top` and adds a View, straight on the
/// server; device B is the app, which already shows them. B's
/// pull-to-refresh reads them again. On 0.31 and 26.x the read a
/// `memo.changed` event asks for reads the Views again, and the comments and
/// likes only of a memo whose comment panel is open. Nothing else does.
class _Server {
  _Server(this.reported);

  final String reported;
  final comments = <Map<String, Object?>>[];
  final reactions = <Map<String, Object?>>[];
  final views = <Map<String, Object?>>[];

  bool get calendar => reported.startsWith('26.');
  bool get usesViews => reported != '0.30.0';
  String get collection => usesViews ? 'views' : 'shortcuts';

  /// 26.11.2 and later list comments as memos whose `parent` is the memo.
  bool get listsComments => reported == '26.11.2' || reported == '26.11.3';

  void addComment(String id, String content, {String creator = 'users/bob'}) =>
      comments.add({
        ...fixtureMemo(id, content: content, parent: 'memos/top'),
        'creator': creator,
      });

  void addLike(String creator) => reactions.add({
    'name': 'memos/top/reactions/${reactions.length + 1}',
    'creator': creator,
    'contentId': 'memos/top',
    'reactionType': kMemoLikeReactionType,
  });

  void addView(String id, String title) => views.add({
    'name': 'users/demo/$collection/$id',
    if (!usesViews) 'id': id,
    'title': title,
    'filter': 'pinned',
  });

  Object? handle(RecordedRequest request) {
    final route = request.route!;
    if (request.method != 'GET') return null;
    if (route == 'memos/top/reactions') {
      return {'reactions': reactions, 'nextPageToken': ''};
    }
    if (route == 'memos/top/comments' && !listsComments) {
      return {
        (calendar ? 'comments' : 'memos'): comments,
        'nextPageToken': '',
        'totalSize': comments.length,
      };
    }
    if (route == 'memos' &&
        listsComments &&
        request.query['filter'] == 'parent == "memos/top"') {
      return {'memos': comments, 'nextPageToken': ''};
    }
    if (route == 'users/demo/$collection') {
      return {(usesViews ? 'memoViews' : 'shortcuts'): views};
    }
    return null;
  }

  /// What a request of B reads, without the server's prefix.
  List<String> reads(FakeMemosRestServer server) => [
    for (final request in server.requests)
      if (request.route != null)
        [
          request.method,
          request.route!,
          if (request.query['filter'] != null) request.query['filter']!,
        ].join(' '),
  ]..sort();

  /// The reads of the comments of `top` on this release.
  String get commentRead => listsComments
      ? 'GET memos parent == "memos/top"'
      : 'GET memos/top/comments';
}

class _Session extends AppSessionController {
  _Session(Account account)
    : super(
        AsyncValue.data(
          AppSessionState(accounts: [account], currentKey: account.key),
        ),
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  String resolveEffectiveServerVersionForAccount({required Account account}) =>
      account.instanceProfile.version;
}

Account _account(Uri baseUrl, String version) => Account(
  key: 'users/demo',
  baseUrl: baseUrl,
  personalAccessToken: 'fixture-pat',
  user: const User(
    name: 'users/demo',
    username: 'demo',
    displayName: 'Demo',
    avatarUrl: '',
    description: '',
  ),
  instanceProfile: InstanceProfile(
    version: version,
    mode: '',
    instanceUrl: '',
    owner: '',
  ),
);

/// Records what is asked of the sync, and answers at once.
class _RecordingSync extends DesktopSyncFacade {
  _RecordingSync() : super(SyncCoordinatorState.initial);

  final requests = <SyncRequest>[];

  @override
  Future<SyncRunResult> requestSync(SyncRequest request) async {
    requests.add(request);
    return const SyncRunStarted();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A change stream the test feeds by hand.
class _HandFedSource implements MemosChangeEventSource {
  final connections = <StreamController<MemosServerChange>>[];

  @override
  bool get isSupported => true;

  @override
  Stream<MemosServerChange> watchChanges({void Function()? onConnected}) {
    final controller = StreamController<MemosServerChange>(
      onListen: () => onConnected?.call(),
    );
    connections.add(controller);
    return controller.stream;
  }

  void send(MemosServerChange change) => connections.last.add(change);
}

const _top = MemoEngagementRequest(memoUid: 'top', memoVisibility: 'PRIVATE');

typedef _Device = ({
  _Server store,
  FakeMemosRestServer server,
  ProviderContainer c,
  _RecordingSync sync,
  _HandFedSource source,
});

Future<_Device> _start(String reported) async {
  FlutterSecureStorage.setMockInitialValues({});
  addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
  final store = _Server(reported)
    ..addComment('c1', 'first')
    ..addLike('users/demo')
    ..addView('v1', 'Pinned');
  final server = await FakeMemosRestServer.start(reported, store.handle);
  addTearDown(server.close);
  final sync = _RecordingSync();
  final source = _HandFedSource();
  final container = ProviderContainer(
    overrides: [
      secureStorageProvider.overrideWithValue(const FlutterSecureStorage()),
      appSessionProvider.overrideWith(
        (ref) => _Session(_account(server.baseUrl, reported)),
      ),
      memosApiProvider.overrideWithValue(server.api()),
      // 0.30's own engagement stream is not what these tests are about.
      memosLiveRefreshEventSourceProvider.overrideWithValue(null),
      memosChangeEventSourceProvider.overrideWith(
        (ref) => reported == '0.30.0' ? null : source,
      ),
      memosChangeSyncMinGapProvider.overrideWithValue(Duration.zero),
      syncCoordinatorProvider.overrideWith((ref) => sync),
    ],
  );
  addTearDown(container.dispose);
  return (
    store: store,
    server: server,
    c: container,
    sync: sync,
    source: source,
  );
}

MemoEngagementState _engagement(ProviderContainer c) =>
    c.read(memoEngagementControllerProvider(_top));

MemoEngagementController _controller(ProviderContainer c) =>
    c.read(memoEngagementControllerProvider(_top).notifier);

/// The memo is on screen: a card or the detail screen shows its comments.
void _show(ProviderContainer c) =>
    c.listen(memoEngagementLiveRefreshRegistrationProvider(_top), (_, _) {});

/// The comment panel of the memo is open (the detail screen, its sheet).
void _openPanel(ProviderContainer c) =>
    c.listen(memoEngagementOpenPanelProvider(_top), (_, _) {});

/// The list of Views the drawer and the settings show, while they show it.
Future<List<Shortcut>> _views(ProviderContainer c) {
  final provider = shortcutsProvider(c.read(shortcutSourceProvider));
  c.listen(provider, (_, _) {});
  return c.read(provider.future);
}

/// Device A, meanwhile: a new comment of bob, the first comment changed (as
/// on the real servers, the parent memo's update time does not move), a like
/// of bob, and a new View.
void _deviceAChanges(_Server store) {
  store.comments.single['content'] = 'first, edited on A';
  store
    ..addComment('c2', 'second')
    ..addLike('users/bob')
    ..addView('v2', 'From A');
}

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final reported in kFixtureServerVersions) {
    for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
      group('$reported on ${platform.name}', () {
        setUp(() => debugDefaultTargetPlatformOverride = platform);

        test('pull-to-refresh reads again the comments and likes of the memo '
            'on screen and the Views', () async {
          final d = await _start(reported);
          _show(d.c);
          await _controller(d.c).load();
          expect((await _views(d.c)).map((v) => v.title), ['Pinned']);
          _deviceAChanges(d.store);
          d.server.requests.clear();

          await d.c.read(pullRefreshExtrasProvider).refresh();
          final views = await _views(d.c);

          final snapshot = _engagement(d.c).snapshot;
          expect(snapshot.comments.map((m) => m.content).toSet(), {
            'first, edited on A',
            'second',
          });
          expect(snapshot.visibleCommentCount, 2);
          expect(snapshot.likeCount, 2);
          expect(views.map((v) => v.title), ['Pinned', 'From A']);
          // One read each, nothing written.
          expect(
            d.store.reads(d.server),
            (<String>[
              d.store.commentRead,
              'GET memos/top/reactions',
              'GET users/demo/${d.store.collection}',
            ]..sort()),
          );
          expect(d.server.goneRequests, isEmpty);
        });

        test('a memo not on screen reads again once, when it is shown '
            'again', () async {
          final d = await _start(reported);
          await _controller(d.c).load();
          _deviceAChanges(d.store);
          d.server.requests.clear();

          await d.c.read(pullRefreshExtrasProvider).refresh();
          expect(d.store.reads(d.server), isEmpty);

          // What a card does when it is built again.
          await _controller(d.c).load();
          expect(_engagement(d.c).snapshot.visibleCommentCount, 2);
          expect(
            d.store.reads(d.server),
            (<String>[d.store.commentRead, 'GET memos/top/reactions']..sort()),
          );

          d.server.requests.clear();
          await _controller(d.c).load();
          expect(d.store.reads(d.server), isEmpty);
        });

        test('without a pull nothing is read again', () async {
          final d = await _start(reported);
          _show(d.c);
          await _controller(d.c).load();
          await _views(d.c);
          _deviceAChanges(d.store);
          d.server.requests.clear();

          await _controller(d.c).load();
          await _views(d.c);

          expect(d.store.reads(d.server), isEmpty);
          expect(_engagement(d.c).snapshot.visibleCommentCount, 1);
        });

        if (reported != '0.30.0') {
          for (final panelOpen in [false, true]) {
            test(
              'the read a memo.changed event asks for reads the Views again, '
              '${panelOpen ? 'and the comments and likes of the open panel' : 'and not the comments and likes of a card'}',
              () async {
                final d = await _start(reported);
                _show(d.c);
                if (panelOpen) _openPanel(d.c);
                await _controller(d.c).load();
                await _views(d.c);
                final expected = <String>[
                  if (panelOpen) ...[
                    d.store.commentRead,
                    'GET memos/top/reactions',
                  ],
                  'GET users/demo/views',
                ]..sort();
                d.server.requests.clear();
                d.c.listen(memosChangeSyncProvider, (_, _) {});
                // The catch-up read on connecting.
                await _until(() => d.sync.requests.length == 1);
                await _until(() => d.server.requests.length >= expected.length);
                await Future<void>.delayed(const Duration(milliseconds: 100));
                expect(d.store.reads(d.server), expected);
                _deviceAChanges(d.store);
                d.server.requests.clear();

                d.source.send(MemosServerChange.memos);
                await _until(() => d.sync.requests.length == 2);
                await _until(() => d.server.requests.length >= expected.length);
                await Future<void>.delayed(const Duration(milliseconds: 100));

                expect(d.sync.requests.last.pullOnly, isTrue);
                expect(d.store.reads(d.server), expected);
                expect((await _views(d.c)).map((v) => v.title), [
                  'Pinned',
                  'From A',
                ]);
                final snapshot = _engagement(d.c).snapshot;
                expect(snapshot.visibleCommentCount, panelOpen ? 2 : 1);
                expect(snapshot.likeCount, panelOpen ? 2 : 1);

                // A card keeps what it read: an event marks nothing out of
                // date, so showing it again reads nothing either.
                if (!panelOpen) {
                  d.server.requests.clear();
                  await _controller(d.c).load();
                  expect(d.store.reads(d.server), isEmpty);
                }
              },
            );
          }
        }
      });
    }
  }
}
