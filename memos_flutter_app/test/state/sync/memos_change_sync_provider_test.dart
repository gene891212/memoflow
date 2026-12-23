import 'dart:async';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_coordinator.dart';
import 'package:memos_flutter_app/application/sync/sync_request.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/core/desktop_runtime_role.dart';
import 'package:memos_flutter_app/data/api/memos_change_signal_api.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/state/sync/memos_change_sync_provider.dart';
import 'package:memos_flutter_app/state/sync/sync_coordinator_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

import '../../data/api/support/fake_memos_rest_server.dart';

class _Session extends AppSessionController {
  _Session(Account account)
    : super(
        AsyncValue.data(
          AppSessionState(accounts: [account], currentKey: account.key),
        ),
      );

  void signOut() => state = const AsyncValue.data(
    AppSessionState(accounts: [], currentKey: null),
  );

  void switchTo(Account account) => state = AsyncValue.data(
    AppSessionState(accounts: [account], currentKey: account.key),
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  String resolveEffectiveServerVersionForAccount({required Account account}) =>
      account.instanceProfile.version;
}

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
  var cancelled = 0;

  @override
  bool get isSupported => true;

  @override
  Stream<MemosServerChange> watchChanges({void Function()? onConnected}) {
    final controller = StreamController<MemosServerChange>(
      onListen: () => onConnected?.call(),
      onCancel: () => cancelled++,
    );
    connections.add(controller);
    return controller.stream;
  }

  void send(MemosServerChange change) => connections.last.add(change);
}

Account _account(Uri baseUrl, String version, {String key = 'users/demo'}) =>
    Account(
      key: key,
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

const _withStream = ['0.31.0', '26.10.0', '26.11.1', '26.11.3'];

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  group('the change stream of the account', () {
    for (final reported in ['0.30.0', ..._withStream]) {
      for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
        test(
          '$reported on ${platform.name}: '
          '${reported == '0.30.0' ? 'none' : 'opened at the release path'}',
          () async {
            debugDefaultTargetPlatformOverride = platform;
            final server = await FakeMemosRestServer.start(
              reported,
              (request) => request.route == 'sse'
                  ? const FakeReply(<String, Object?>{}, status: 401)
                  : null,
            );
            addTearDown(server.close);
            final container = ProviderContainer(
              overrides: [
                appSessionProvider.overrideWith(
                  (ref) => _Session(_account(server.baseUrl, reported)),
                ),
              ],
            );
            addTearDown(container.dispose);

            final source = container.read(memosChangeEventSourceProvider);

            if (reported == '0.30.0') {
              // 0.30 keeps its own typed stream for comments and reactions.
              expect(source, isNull);
              return;
            }
            expect(source, isNotNull);
            expect(await source!.watchChanges().toList(), isEmpty);
            expect(server.lines, ['GET ${server.prefix}/sse']);
            expect(server.goneRequests, isEmpty);
          },
        );
      }
    }

    test('is not opened by a secondary desktop window', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      for (final role in [
        DesktopRuntimeRole.desktopSettings,
        DesktopRuntimeRole.desktopQuickInput,
        DesktopRuntimeRole.desktopShareTask,
      ]) {
        final container = ProviderContainer(
          overrides: [
            desktopRuntimeRoleProvider.overrideWithValue(role),
            appSessionProvider.overrideWith(
              (ref) => _Session(
                _account(Uri.parse('http://127.0.0.1:9/'), '26.11.3'),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        expect(container.read(memosChangeEventSourceProvider), isNull);
      }
    });

    test('stays open when the session only refreshes the user', () {
      final account = _account(Uri.parse('http://127.0.0.1:9/'), '26.11.3');
      final session = _Session(account);
      final container = ProviderContainer(
        overrides: [appSessionProvider.overrideWith((ref) => session)],
      );
      addTearDown(container.dispose);
      final before = container.read(memosChangeEventSourceProvider);
      // A new Account object, as a user refresh writes it: same server,
      // token and version, another display name.
      session.switchTo(
        Account(
          key: account.key,
          baseUrl: account.baseUrl,
          personalAccessToken: account.personalAccessToken,
          user: const User(
            name: 'users/demo',
            username: 'demo',
            displayName: 'Renamed',
            avatarUrl: '',
            description: '',
          ),
          instanceProfile: account.instanceProfile,
        ),
      );
      expect(container.read(memosChangeEventSourceProvider), same(before));
    });

    test('goes away when the user signs out', () {
      final session = _Session(
        _account(Uri.parse('http://127.0.0.1:9/'), '26.11.3'),
      );
      final container = ProviderContainer(
        overrides: [appSessionProvider.overrideWith((ref) => session)],
      );
      addTearDown(container.dispose);
      expect(container.read(memosChangeEventSourceProvider), isNotNull);
      session.signOut();
      expect(container.read(memosChangeEventSourceProvider), isNull);
    });
  });

  group('reads asked for by events', () {
    ({ProviderContainer container, _RecordingSync sync}) start(
      FakeAsync async,
      MemosChangeEventSource? Function(Ref ref) source,
    ) {
      final sync = _RecordingSync();
      final session = _Session(
        _account(Uri.parse('http://127.0.0.1:9/'), '26.11.3'),
      );
      final container = ProviderContainer(
        overrides: [
          appSessionProvider.overrideWith((ref) => session),
          memosChangeEventSourceProvider.overrideWith(source),
          syncCoordinatorProvider.overrideWith((ref) => sync),
        ],
      );
      container.listen(memosChangeSyncProvider, (_, _) {});
      async.flushMicrotasks();
      return (container: container, sync: sync);
    }

    test('a burst of events gives one read, which sends nothing', () {
      fakeAsync((async) {
        final source = _HandFedSource();
        final f = start(async, (ref) => source);

        // On connecting it asks once for what it may have missed.
        async.elapse(const Duration(seconds: 2));
        expect(f.sync.requests, hasLength(1));

        async.elapse(const Duration(seconds: 30));
        for (var i = 0; i < 8; i++) {
          source.send(MemosServerChange.memos);
          async.elapse(const Duration(milliseconds: 200));
        }
        source.send(MemosServerChange.spaces);
        async.elapse(const Duration(seconds: 2));
        expect(f.sync.requests, hasLength(2));

        for (final request in f.sync.requests) {
          expect(request.kind, SyncRequestKind.memos);
          expect(request.reason, SyncRequestReason.auto);
          expect(request.pullOnly, isTrue);
        }
        f.container.dispose();
      });
    });

    test('events soon after a read wait for the gap, then give one read', () {
      fakeAsync((async) {
        final source = _HandFedSource();
        final f = start(async, (ref) => source);
        async.elapse(const Duration(seconds: 2));
        expect(f.sync.requests, hasLength(1));

        source.send(MemosServerChange.memos);
        async.elapse(const Duration(seconds: 2));
        source.send(MemosServerChange.memos);
        async.elapse(const Duration(seconds: 5));
        expect(f.sync.requests, hasLength(1));
        async.elapse(const Duration(seconds: 10));
        expect(f.sync.requests, hasLength(2));
        async.elapse(const Duration(minutes: 2));
        expect(f.sync.requests, hasLength(2));
        f.container.dispose();
      });
    });

    test('signing out closes the stream and later events ask for '
        'nothing', () {
      fakeAsync((async) {
        final source = _HandFedSource();
        final f = start(
          async,
          (ref) =>
              ref.watch(appSessionProvider).valueOrNull?.currentAccount == null
              ? null
              : source,
        );
        async.elapse(const Duration(seconds: 2));
        expect(f.sync.requests, hasLength(1));
        async.elapse(const Duration(seconds: 20));

        source.send(MemosServerChange.memos);
        (f.container.read(appSessionProvider.notifier) as _Session).signOut();
        async.flushMicrotasks();
        f.container.read(memosChangeSyncProvider);
        async.elapse(const Duration(minutes: 5));

        expect(source.cancelled, 1);
        expect(f.sync.requests, hasLength(1));
        f.container.dispose();
      });
    });

    test('switching accounts closes the old stream and opens the new '
        'account\'s', () {
      fakeAsync((async) {
        final first = _HandFedSource();
        final second = _HandFedSource();
        final f = start(async, (ref) {
          final key = ref
              .watch(appSessionProvider)
              .valueOrNull
              ?.currentAccount
              ?.key;
          return key == 'users/demo' ? first : second;
        });
        async.elapse(const Duration(seconds: 2));
        (f.container.read(appSessionProvider.notifier) as _Session).switchTo(
          _account(Uri.parse('http://127.0.0.1:8/'), '26.11.3', key: 'other'),
        );
        async.flushMicrotasks();
        f.container.read(memosChangeSyncProvider);
        async.elapse(const Duration(seconds: 2));

        expect(first.cancelled, 1);
        expect(second.connections, hasLength(1));
        first.connections.single.add(MemosServerChange.memos);
        async.elapse(const Duration(seconds: 30));
        // One catch-up per account; the closed stream asks for nothing.
        expect(f.sync.requests, hasLength(2));
        f.container.dispose();
      });
    });
  });

  for (final status in [HttpStatus.unauthorized, HttpStatus.forbidden]) {
    for (final reported in _withStream) {
      test('$reported: a $status on the stream is not asked again, asks for '
          'no read and keeps the user signed in', () async {
        final server = await FakeMemosRestServer.start(
          reported,
          (request) => request.route == 'sse'
              ? FakeReply(const <String, Object?>{}, status: status)
              : null,
        );
        addTearDown(server.close);
        final sync = _RecordingSync();
        final session = _Session(_account(server.baseUrl, reported));
        final container = ProviderContainer(
          overrides: [
            appSessionProvider.overrideWith((ref) => session),
            syncCoordinatorProvider.overrideWith((ref) => sync),
          ],
        );
        addTearDown(container.dispose);
        container.listen(memosChangeSyncProvider, (_, _) {});

        // Longer than the first reconnect delay (1 s).
        await Future<void>.delayed(const Duration(milliseconds: 2500));

        expect(server.lines, ['GET ${server.prefix}/sse']);
        expect(sync.requests, isEmpty);
        expect(
          container.read(appSessionProvider).valueOrNull?.currentAccount?.key,
          'users/demo',
        );
      });
    }
  }
}
