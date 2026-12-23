import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:memos_flutter_app/core/desktop_runtime_role.dart';
import 'package:memos_flutter_app/core/url.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/core/storage_read.dart';
import 'package:memos_flutter_app/data/repositories/accounts_repository.dart';
import 'package:memos_flutter_app/data/repositories/ephemeral_secure_storage.dart';
import 'package:memos_flutter_app/data/repositories/windows_locked_secure_storage.dart';
import 'package:memos_flutter_app/state/memos/login_provider.dart';
import 'package:memos_flutter_app/state/memos/memo_engagement_provider.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

class _FakeAccountsRepository extends AccountsRepository {
  _FakeAccountsRepository({
    required AccountsState initialState,
    this.failingWrites = 0,
  }) : _persisted = initialState,
       super(const FlutterSecureStorage());

  AccountsState _persisted;
  int failingWrites;
  bool failBeforeUpdate = false;
  int writeAttempts = 0;
  Future<StorageReadResult<AccountsState>> Function()? nextRoutingRead;

  AccountsState get persisted => _persisted;

  @override
  Future<StorageReadResult<AccountsState>> readWithStatus() async {
    final next = nextRoutingRead;
    nextRoutingRead = null;
    if (next != null) return next();
    return StorageReadResult.success(_persisted);
  }

  @override
  Future<AccountsState> read() async => _persisted;

  @override
  Future<AccountsState?> update(
    AccountsState? Function(AccountsState?) transform,
  ) async {
    if (failBeforeUpdate) {
      failBeforeUpdate = false;
      throw StateError('simulated update read failure');
    }
    final next = transform(_persisted);
    if (next != null && !identical(next, _persisted)) await write(next);
    return next;
  }

  @override
  Future<void> write(AccountsState state) async {
    writeAttempts += 1;
    if (failingWrites > 0) {
      failingWrites -= 1;
      throw StateError('simulated write failure');
    }
    _persisted = state;
  }
}

// Negative checks observe the transport boundary without transmitting a DELETE.
class _NoDeleteHttpOverrides extends HttpOverrides {
  _NoDeleteHttpOverrides(this.onDelete);

  final void Function() onDelete;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _NoDeleteHttpClient(super.createHttpClient(context), onDelete);
}

class _NoDeleteHttpClient implements HttpClient {
  _NoDeleteHttpClient(this.client, this.onDelete);

  final HttpClient client;
  final void Function() onDelete;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    if (method == 'DELETE') {
      onDelete();
      throw StateError('Fixture prohibits DELETE on this transport');
    }
    if (url.host != '127.0.0.1') throw StateError('Loopback only');
    return client.openUrl(method, url);
  }

  @override
  set idleTimeout(Duration timeout) => client.idleTimeout = timeout;

  @override
  Duration? get connectionTimeout => client.connectionTimeout;

  @override
  set connectionTimeout(Duration? timeout) =>
      client.connectionTimeout = timeout;

  @override
  void close({bool force = false}) => client.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _settleProviderLoads() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

class _GatedAccountStorage extends FlutterSecureStorage {
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> write({
    required String key,
    required String? value,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    entered.complete();
    await release.future;
    await super.write(key: key, value: value);
  }
}

Account _buildAccount({
  required String key,
  InstanceProfile instanceProfile = const InstanceProfile.empty(),
}) {
  return Account(
    key: key,
    baseUrl: Uri.parse('http://127.0.0.1:5230'),
    personalAccessToken: 'token',
    user: const User(
      name: 'users/1',
      username: 'tester',
      displayName: 'Tester',
      avatarUrl: '',
      description: '',
    ),
    instanceProfile: instanceProfile,
    useLegacyApiOverride: false,
    serverVersionOverride: '0.24.0',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  const scenarios = [
    'restores and handles PAT revocation',
    'accepts a bearer the device clock calls expired',
    'accepts a bearer without an expiry',
    'rejects a different PAT owner',
    'rejects an invalid memo page',
    'accepts an entered PAT and never revokes it',
    'accepts non-Android login',
    'stops after sign-in when workspace changes',
    'cancels after PAT issue and only cleans up its own PAT',
    'blocks PAT cleanup after a fresh rejection of this deployment',
    'cleans up its PAT despite a rejection of another deployment',
    'cleans up its PAT when account persistence fails',
    'cancels after current user before memo verification',
    'accepts a matching manual version selection',
    'does not commit a cancelled attempt after the presentation wait',
    'finishes the already-started account commit exactly once',
  ];
  for (final (version, scenario) in [
    for (final scenario in scenarios) ('26.10.0', scenario),
    for (final scenario in scenarios) ('26.11.1', scenario),
    for (final scenario in scenarios) ('26.11.2', scenario),
    for (final scenario in scenarios) ('26.11.3', scenario),
  ]) {
    test('$version $scenario', () async {
      debugDefaultTargetPlatformOverride =
          scenario == 'accepts non-Android login'
          ? TargetPlatform.windows
          : TargetPlatform.android;
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final url = Uri.parse('http://127.0.0.1:${server.port}/subpath/');
      const user = {'name': 'users/demo', 'username': 'demo'};
      const patId = '13b4ef8d-204d-4aa9-a01a-2081d1d3a654';
      const patPath = '/subpath/api/users/demo/personalAccessTokens';
      final routes = <String>[];
      var revoked = false;
      var active = true;
      Future<void> Function()? changeWorkspace;
      Future<void> Function()? recordRejection;
      var rejectingSameDeployment = false;
      var issuedPat = false;
      server.listen((request) async {
        final route = '${request.method} ${request.uri.path}';
        routes.add(route);
        final response = request.response;
        final auth = request.headers.value('authorization');
        final body = await utf8.decoder.bind(request).join();
        response.headers.contentType = ContentType.json;
        Object data = {};
        switch (route) {
          case 'GET /subpath/api/instance/profile':
            expect(auth, isNull);
            expect(request.headers.value('cookie'), isNull);
            data = {
              'version': rejectingSameDeployment ? '25.0.0' : version,
              if (version == '26.11.3') 'aiFeatures': <String>[],
            };
          case 'GET /other/api/instance/profile':
            expect(auth == null, isTrue);
            data = {'version': '25.0.0', 'aiFeatures': <String>[]};
          case 'POST /subpath/api/auth/signin':
            expect(auth, isNull);
            expect(request.uri.query, isEmpty);
            expect(jsonDecode(body), {
              'passwordCredentials': {
                'username': 'demo',
                'password': 'synthetic-password',
              },
            });
            data = {
              'user': user,
              'accessToken': 'fixture-short-lived',
              if (scenario != 'accepts a bearer without an expiry')
                'accessTokenExpireTime':
                    scenario ==
                        'accepts a bearer the device clock calls expired'
                    ? '2000-01-01T00:00:00Z'
                    : '2099-01-01T00:00:00Z',
            };
            if (scenario == 'stops after sign-in when workspace changes') {
              await changeWorkspace!();
            }
          case 'POST $patPath':
            expect(auth, 'Bearer fixture-short-lived');
            if (scenario ==
                'cancels after PAT issue and only cleans up its own PAT') {
              active = false;
            }
            expect(jsonDecode(body)['parent'], 'users/demo');
            issuedPat = true;
            await recordRejection?.call();
            data = {
              'token': 'fixture-persistent',
              'personalAccessToken': {
                'name': 'users/demo/personalAccessTokens/$patId',
              },
            };
          case 'GET /subpath/api/auth/me':
            expect(auth, 'Bearer fixture-persistent');
            if (scenario ==
                'cancels after current user before memo verification') {
              active = false;
            }
            if (revoked) {
              response.statusCode = HttpStatus.unauthorized;
            } else {
              data = {
                'user': scenario == 'rejects a different PAT owner'
                    ? {'name': 'users/other', 'username': 'other'}
                    : user,
              };
            }
          case 'GET /subpath/api/memos':
            expect(auth, 'Bearer fixture-persistent');
            expect(request.uri.queryParameters['pageSize'], '1');
            // 26.11.2+ lists comments unless filtered; earlier releases have
            // no `parent` filter field (upstream-facts §4, §8).
            expect(
              request.uri.queryParameters['filter'],
              const {'26.11.2', '26.11.3'}.contains(version)
                  ? 'parent == null'
                  : isNull,
            );
            data = {
              'memos': scenario == 'rejects an invalid memo page' ? [{}] : [],
            };
          case 'DELETE $patPath/$patId':
            expect(auth, 'Bearer fixture-short-lived');
          default:
            response.statusCode = HttpStatus.gone;
        }
        response.write(jsonEncode(data));
        await response.close();
      });
      final repository = _FakeAccountsRepository(
        initialState: const AccountsState(accounts: [], currentKey: null),
      );
      final commitCase =
          scenario ==
          'finishes the already-started account commit exactly once';
      final cancelAtPresentation =
          scenario ==
          'does not commit a cancelled attempt after the presentation wait';
      final usesRealStorage = commitCase || cancelAtPresentation;
      if (usesRealStorage) FlutterSecureStorage.setMockInitialValues({});
      final gatedStorage = _GatedAccountStorage();
      final realRepository = AccountsRepository(gatedStorage);
      final presentationRequested = Completer<void>();
      final presentationFinished = Completer<void>();
      var commitStarts = 0;
      Future<ProviderContainer> open() async {
        final container = ProviderContainer(
          overrides: [
            accountsRepositoryProvider.overrideWith(
              (ref) => usesRealStorage ? realRepository : repository,
            ),
          ],
        );
        addTearDown(container.dispose);
        container.read(appSessionProvider);
        await _settleProviderLoads();
        return container;
      }

      final session = await open();
      final controller = session.read(appSessionProvider.notifier);
      final sameDeployment =
          scenario ==
          'blocks PAT cleanup after a fresh rejection of this deployment';
      final otherDeployment =
          scenario ==
          'cleans up its PAT despite a rejection of another deployment';
      final persistenceFails =
          scenario == 'cleans up its PAT when account persistence fails';
      if (sameDeployment || otherDeployment) {
        final observer = (await open()).read(appSessionProvider.notifier);
        recordRejection = () async {
          rejectingSameDeployment = sameDeployment;
          expect(
            await observer.connectAccount(
              baseUrl: sameDeployment ? url : url.resolve('/other/'),
              serverVersionOverride: null,
              beforePublish: (_, _) async => true,
              passwordCredentials: (
                username: 'demo',
                password: 'synthetic-password',
              ),
            ),
            isFalse,
          );
          expect(
            repository
                .persisted
                .apiRoutingRejections
                .values
                .single
                .compatibleVersion,
            isEmpty,
          );
          if (otherDeployment) active = false;
        };
      }
      changeWorkspace = () => controller.switchWorkspace('local-fixture');
      final enteredPat =
          scenario == 'accepts an entered PAT and never revokes it';
      final attempt = controller.connectAccount(
        baseUrl: url,
        serverVersionOverride:
            scenario == 'accepts a matching manual version selection'
            ? version
            : null,
        beforePublish: (_, _) async {
          if (persistenceFails) repository.failingWrites = 1;
          if (usesRealStorage) {
            presentationRequested.complete();
            await presentationFinished.future;
          }
          return true;
        },
        isLoginActive: () => active,
        onCommitStarted: () => commitStarts += 1,
        personalAccessToken: enteredPat ? 'fixture-persistent' : null,
        passwordCredentials: enteredPat
            ? null
            : (username: 'demo', password: 'synthetic-password'),
      );
      if (usesRealStorage) {
        await presentationRequested.future.timeout(const Duration(seconds: 5));
        expect(gatedStorage.entered.isCompleted, isFalse);
        expect(commitStarts, 0);
        expect((await realRepository.read()).accounts, isEmpty);
        if (cancelAtPresentation) active = false;
        presentationFinished.complete();
      }
      if (cancelAtPresentation) {
        gatedStorage.release.complete();
        expect(await attempt, isFalse);
        expect(commitStarts, 0);
        expect(gatedStorage.entered.isCompleted, isFalse);
        expect((await realRepository.read()).accounts, isEmpty);
        final reopened = await open();
        expect(
          reopened.read(appSessionProvider).valueOrNull?.accounts,
          isEmpty,
        );
        return;
      }
      if (commitCase) {
        try {
          await gatedStorage.entered.future.timeout(const Duration(seconds: 5));
          expect(commitStarts, 1);
          expect((await realRepository.read()).accounts, isEmpty);
          expect(
            await controller.connectAccount(
              baseUrl: url,
              serverVersionOverride: null,
              passwordCredentials: (
                username: 'another-user',
                password: 'another-fixture',
              ),
              beforePublish: (_, _) async => true,
            ),
            isFalse,
          );
          // The UI callback can cease to be active (e.g. widget teardown) after
          // the irreversible boundary, but must not turn this into cancellation.
          active = false;
        } finally {
          gatedStorage.release.complete();
        }
        expect(await attempt, isTrue);
        expect(commitStarts, 1);
        expect(
          session
              .read(appSessionProvider)
              .valueOrNull
              ?.currentAccount
              ?.user
              .name,
          'users/demo',
        );
        final reopened = await open();
        expect(
          reopened
              .read(appSessionProvider)
              .valueOrNull
              ?.currentAccount
              ?.user
              .name,
          'users/demo',
        );
        expect(
          routes.where((r) => r == 'POST /subpath/api/auth/signin'),
          hasLength(1),
        );
        expect(routes.where((r) => r.startsWith('DELETE')), isEmpty);
        return;
      }
      final added = await attempt;
      if (sameDeployment || otherDeployment || persistenceFails) {
        expect(issuedPat, isTrue);
        expect(added, isFalse);
        expect(repository.persisted.accounts, isEmpty);
        expect(
          routes.where((r) => r == 'GET /subpath/api/auth/me'),
          persistenceFails ? hasLength(1) : isEmpty,
        );
        final reported = session.read(appSessionProvider).error;
        if (sameDeployment) {
          // The issued PAT could not be safely revoked, so say it may remain.
          expect(reported, isA<IssuedPatCleanupWithheldException>());
          expect(reported.toString(), isNot(contains(patId)));
        } else {
          expect(reported, isNot(isA<IssuedPatCleanupWithheldException>()));
        }
        expect(
          routes.where((r) => r.startsWith('DELETE')),
          sameDeployment ? isEmpty : ['DELETE $patPath/$patId'],
          reason:
              'only a fresh rejection of this deployment suppresses the issued PAT cleanup',
        );
        return;
      }
      if (scenario == 'restores and handles PAT revocation') {
        expect(
          added,
          isTrue,
          reason: '${session.read(appSessionProvider).error}',
        );
        expect(
          repository.persisted.currentAccount?.personalAccessToken,
          'fixture-persistent',
        );
        // The exact release is kept; the override stores the route family.
        expect(
          repository.persisted.currentAccount?.instanceProfile.version,
          version,
        );
        expect(
          repository.persisted.currentAccount?.serverVersionOverride,
          version.startsWith('26.11.') ? '26.11.3' : '26.10.0',
        );
        final reopened = await open();
        final restored = reopened.read(appSessionProvider.notifier);
        // Saved Views are written on 26.x too (phase 4b).
        expect(reopened.read(serverViewsReadOnlyProvider), isFalse);
        expect(reopened.read(memosApiProvider).effectiveServerVersion, version);
        await restored.refreshCurrentUser(ignoreErrors: false);
        revoked = true;
        await expectLater(
          restored.refreshCurrentUser(ignoreErrors: false),
          throwsA(
            isA<DioException>().having(
              (e) => e.response?.statusCode,
              'status',
              401,
            ),
          ),
        );
        expect(routes, [
          'GET /subpath/api/instance/profile',
          'POST /subpath/api/auth/signin',
          'POST $patPath',
          'GET /subpath/api/auth/me',
          'GET /subpath/api/memos',
          'GET /subpath/api/auth/me',
          // The refresh re-reads anonymous metadata for the same family.
          'GET /subpath/api/instance/profile',
          'GET /subpath/api/auth/me',
        ]);
      } else if (scenario.startsWith('accepts ')) {
        // The first three were refused while 26.x sign-in was limited to
        // Android Auto password login; every platform and credential may sign
        // in now. The bearer's expiry is left to the server, which refuses an
        // expired one; the device clock may run ahead of it.
        expect(
          added,
          isTrue,
          reason: '${session.read(appSessionProvider).error}',
        );
        final account = repository.persisted.currentAccount;
        expect(account?.personalAccessToken, 'fixture-persistent');
        expect(account?.instanceProfile.version, version);
        expect(
          account?.serverVersionOverride,
          version.startsWith('26.11.') ? '26.11.3' : '26.10.0',
        );
        expect(routes, [
          'GET /subpath/api/instance/profile',
          if (!enteredPat) ...[
            'POST /subpath/api/auth/signin',
            'POST $patPath',
          ],
          'GET /subpath/api/auth/me',
          'GET /subpath/api/memos',
        ], reason: 'a PAT is never revoked after a successful sign-in');
        // Saved Views are written on 26.x too (phase 4b), on the platform
        // that signed in.
        final reopened = await open();
        expect(reopened.read(serverViewsReadOnlyProvider), isFalse);
        expect(reopened.read(memosApiProvider).effectiveServerVersion, version);
      } else {
        expect(added, isFalse);
        expect(repository.persisted.accounts, isEmpty);
        if (scenario != 'stops after sign-in when workspace changes') {
          expect(repository.writeAttempts, 0);
        }
        expect(routes, [
          'GET /subpath/api/instance/profile',
          'POST /subpath/api/auth/signin',
          if (scenario == 'rejects a different PAT owner' ||
              scenario == 'rejects an invalid memo page' ||
              scenario.startsWith('cancels after')) ...[
            'POST $patPath',
            if (scenario !=
                'cancels after PAT issue and only cleans up its own PAT')
              'GET /subpath/api/auth/me',
            if (scenario == 'rejects an invalid memo page')
              'GET /subpath/api/memos',
            'DELETE $patPath/$patId',
          ],
        ]);
      }
    });
  }

  for (final scenario in [
    'replacement',
    'read failure',
    'dispatch-time rejection',
    'same version',
    'other subpath',
    'saved older route becomes effective again',
    'same version leaves a confirmed-profile saved route unroutable',
  ]) {
    test('issued PAT cleanup with shared routing: $scenario', () async {
      // Both saved-route cases start from an existing 0.31.0 account on the
      // same canonical endpoint, so this attempt's discovery stores a
      // rejection compatible only with 26.11.3. In the same-version case the
      // other attempt's commit rewrites the saved profile to 26.11.3 while its
      // 0.31.0 override stays, so that account cannot resolve any route; the
      // rejection-only exclusion is covered by the saved-route cleanup tests.
      final revertedRoute =
          scenario == 'saved older route becomes effective again';
      final excludedSavedRoute =
          scenario ==
          'same version leaves a confirmed-profile saved route unroutable';
      final replacement = scenario == 'replacement' || revertedRoute;
      final readFailure = scenario == 'read failure';
      final lateRejection = scenario == 'dispatch-time rejection';
      final sameVersion = scenario == 'same version' || excludedSavedRoute;
      final otherSubpath = scenario == 'other subpath';
      final savedRoute = revertedRoute || excludedSavedRoute;
      final blocks = replacement || readFailure || lateRejection;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final previousOverrides = HttpOverrides.current;
      var deleteAttempts = 0;
      HttpOverrides.global = blocks
          ? _NoDeleteHttpOverrides(() => deleteAttempts++)
          : null;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final url = Uri.parse('http://127.0.0.1:${server.port}/subpath');
      const version = '26.11.3';
      var reportedVersion = version;
      const user = {'name': 'users/demo', 'username': 'demo'};
      const credentials = (username: 'demo', password: 'synthetic-password');
      const patPath = '/subpath/api/users/demo/personalAccessTokens';
      const patId = '13b4ef8d-204d-4aa9-a01a-2081d1d3a654';
      const observerPatId = '13b4ef8d-204d-4aa9-a01a-2081d1d3a655';
      final deletes = <String>[];
      var issuanceCount = 0;
      var memoReads = 0;
      server.listen((request) async {
        final route = '${request.method} ${request.uri.path}';
        await request.drain<void>();
        if (request.method == 'DELETE') deletes.add(request.uri.path);
        final response = request.response;
        response.headers.contentType = ContentType.json;
        Object body = {};
        switch (route) {
          case 'GET /subpath/api/instance/profile':
            body = {'version': reportedVersion, 'aiFeatures': <String>[]};
          case 'GET /other/api/instance/profile':
            body = {'version': '0.31.0'};
          case 'POST /subpath/api/auth/signin':
            body = {
              'user': user,
              'accessToken': 'fixture-short-lived',
              'accessTokenExpireTime': '2099-01-01T00:00:00Z',
            };
          case 'POST $patPath':
            final id = ++issuanceCount == 1 ? patId : observerPatId;
            body = {
              'token': 'fixture-persistent-$issuanceCount',
              'personalAccessToken': {
                'name': 'users/demo/personalAccessTokens/$id',
              },
            };
          case 'GET /subpath/api/auth/me':
          case 'GET /subpath/api/v1/auth/me':
          case 'GET /other/api/v1/auth/me':
            body = {'user': user};
          case 'GET /subpath/api/memos':
          case 'GET /subpath/api/v1/memos':
          case 'GET /other/api/v1/memos':
            memoReads++;
            body = {'memos': []};
          case 'DELETE $patPath/$patId':
            expect(
              request.headers.value('authorization'),
              'Bearer fixture-short-lived',
            );
          default:
            response.statusCode = HttpStatus.gone;
        }
        response.write(jsonEncode(body));
        await response.close();
      });
      const savedProfile = InstanceProfile(
        version: '0.31.0',
        mode: '',
        instanceUrl: '',
        owner: '',
      );
      final savedAccount = Account(
        key:
            '${canonicalBaseUrlString(sanitizeUserBaseUrl(url))}|'
            '${revertedRoute ? 'users/demo' : 'users/legacy'}',
        baseUrl: url,
        personalAccessToken: 'fixture-saved',
        user: User(
          name: revertedRoute ? 'users/demo' : 'users/legacy',
          username: revertedRoute ? 'demo' : 'legacy',
          displayName: '',
          avatarUrl: '',
          description: '',
        ),
        instanceProfile: savedProfile,
        useLegacyApiOverride: false,
        serverVersionOverride: '0.31.0',
      );
      final repository = _FakeAccountsRepository(
        initialState: AccountsState(
          accounts: [if (savedRoute) savedAccount],
          currentKey: savedRoute ? savedAccount.key : null,
          apiRoutingRejections: {
            if ((replacement || sameVersion) && !savedRoute)
              url.toString(): (revision: 'prior-review', compatibleVersion: ''),
          },
        ),
      );
      Future<ProviderContainer> open() async {
        final container = ProviderContainer(
          overrides: [
            accountsRepositoryProvider.overrideWith((ref) => repository),
          ],
        );
        addTearDown(container.dispose);
        container.read(appSessionProvider);
        await _settleProviderLoads();
        return container;
      }

      final session = await open();
      final first = session.read(appSessionProvider.notifier);
      final second = (await open()).read(appSessionProvider.notifier);
      var active = true;
      var observedSharedRead = false;
      Future<void> reject() async {
        reportedVersion = '25.0.0';
        expect(
          await second.connectAccount(
            baseUrl: url,
            serverVersionOverride: null,
            beforePublish: (_, _) async => true,
            passwordCredentials: credentials,
          ),
          isFalse,
        );
        expect(
          repository
              .persisted
              .apiRoutingRejections[url.toString()]
              ?.compatibleVersion,
          isEmpty,
        );
      }

      expect(
        await first.connectAccount(
          baseUrl: url,
          serverVersionOverride: null,
          passwordCredentials: credentials,
          isLoginActive: () => active,
          beforePublish: (_, _) async {
            expect(issuanceCount, 1);
            expect(memoReads, 1);
            if (lateRejection) {
              expect(repository.persisted.apiRoutingRejections, isEmpty);
              repository.nextRoutingRead = () async {
                observedSharedRead = true;
                await reject();
                return StorageReadResult.success(repository.persisted);
              };
              return false;
            }
            if (readFailure) {
              await reject();
              active = false;
              repository.nextRoutingRead = () async {
                observedSharedRead = true;
                return StorageReadResult.failure(
                  cause: StateError('fixture shared read unavailable'),
                  stackTrace: StackTrace.current,
                );
              };
              return true;
            }
            if (!otherSubpath) {
              expect(repository.persisted.apiRoutingRejections, hasLength(1));
            }
            if (savedRoute) {
              expect(
                repository
                    .persisted
                    .apiRoutingRejections[url.toString()]
                    ?.compatibleVersion,
                version,
              );
            }
            if (replacement) reportedVersion = '0.31.0';
            expect(
              await second.connectAccount(
                baseUrl: otherSubpath ? url.resolve('/other') : url,
                serverVersionOverride: null,
                beforePublish: (_, _) async => true,
                passwordCredentials: sameVersion ? credentials : null,
                personalAccessToken: sameVersion ? null : 'fixture-observer',
              ),
              isTrue,
            );
            if (excludedSavedRoute) {
              // The saved account keeps its 0.31.0 override against a
              // confirmed 26.11.3 profile, so it has no route in effect.
              final kept = repository.persisted.apiRoutingRejections.values;
              expect(kept.single.compatibleVersion, version);
              expect(
                repository.persisted.accounts
                    .firstWhere((a) => a.key == savedAccount.key)
                    .serverVersionOverride,
                '0.31.0',
              );
            } else {
              expect(repository.persisted.apiRoutingRejections, isEmpty);
            }
            if (revertedRoute) {
              // The re-saved route is the original account combination.
              final resaved = repository.persisted.currentAccount!;
              expect(resaved.key, savedAccount.key);
              expect(resaved.serverVersionOverride, '0.31.0');
            }
            expect(
              repository.persisted.currentAccount?.instanceProfile.version,
              sameVersion ? version : '0.31.0',
            );
            expect(
              repository.persisted.currentAccount?.baseUrl.path,
              otherSubpath ? '/other' : '/subpath',
            );
            expect(memoReads, 2);
            return true;
          },
        ),
        isFalse,
      );
      expect(observedSharedRead, readFailure || lateRejection);
      if (readFailure || lateRejection) {
        expect(repository.persisted.accounts, isEmpty);
        expect(
          repository
              .persisted
              .apiRoutingRejections[url.toString()]
              ?.compatibleVersion,
          isEmpty,
        );
      } else {
        expect(
          repository.persisted.accounts,
          hasLength(excludedSavedRoute ? 2 : 1),
        );
        if (!blocks) {
          expect(
            session.read(appSessionProvider).error.toString(),
            contains('Server routing changed during validation'),
          );
        }
      }
      final reported = session.read(appSessionProvider).error;
      if (blocks && !readFailure) {
        // An active attempt whose issued PAT could not be revoked must say so,
        // without exposing the token or its id.
        expect(reported, isA<IssuedPatCleanupWithheldException>());
        expect(reported.toString(), isNot(contains(patId)));
        expect(reported.toString(), isNot(contains('fixture-persistent')));
      } else {
        // Cancelled attempts show nothing; revoked ones keep the plain error.
        expect(reported, isNot(isA<IssuedPatCleanupWithheldException>()));
        if (readFailure) expect(reported, isNull);
      }
      expect(deletes, blocks ? isEmpty : ['$patPath/$patId']);
      expect(
        deleteAttempts,
        0,
        reason: 'unconfirmed route must not reach the cleanup transport',
      );
    });
  }

  for (final (version, scenario) in [
    for (final version in ['26.10.0', '26.11.3']) ...[
      (version, 'plain cancel'),
      (version, 'account save failure'),
    ],
  ]) {
    test('$version issued PAT cleanup with a saved route excluded only by this '
        'attempt\'s rejection: $scenario', () async {
      final saveFails = scenario == 'account save failure';
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final url = Uri.parse('http://127.0.0.1:${server.port}/subpath');
      const user = {'name': 'users/demo', 'username': 'demo'};
      const patPath = '/subpath/api/users/demo/personalAccessTokens';
      const patId = '13b4ef8d-204d-4aa9-a01a-2081d1d3a654';
      final deletes = <String>[];
      server.listen((request) async {
        final route = '${request.method} ${request.uri.path}';
        final auth = request.headers.value('authorization');
        await request.drain<void>();
        if (request.method == 'DELETE') deletes.add(request.uri.path);
        final response = request.response;
        response.headers.contentType = ContentType.json;
        Object body = {};
        switch (route) {
          case 'GET /subpath/api/instance/profile':
            body = {
              'version': version,
              if (version == '26.11.3') 'aiFeatures': <String>[],
            };
          case 'POST /subpath/api/auth/signin':
            body = {
              'user': user,
              'accessToken': 'fixture-short-lived',
              'accessTokenExpireTime': '2099-01-01T00:00:00Z',
            };
          case 'POST $patPath':
            body = {
              'token': 'fixture-persistent',
              'personalAccessToken': {
                'name': 'users/demo/personalAccessTokens/$patId',
              },
            };
          case 'GET /subpath/api/auth/me':
            body = {'user': user};
          case 'GET /subpath/api/memos':
            body = {'memos': []};
          case 'DELETE $patPath/$patId':
            expect(auth, 'Bearer fixture-short-lived');
          default:
            response.statusCode = HttpStatus.gone;
        }
        response.write(jsonEncode(body));
        await response.close();
      });
      // Fully resolvable at 0.31.0: only the rejection can exclude it.
      final savedAccount = Account(
        key: '${canonicalBaseUrlString(sanitizeUserBaseUrl(url))}|users/legacy',
        baseUrl: url,
        personalAccessToken: 'fixture-saved',
        user: const User(
          name: 'users/legacy',
          username: 'legacy',
          displayName: '',
          avatarUrl: '',
          description: '',
        ),
        instanceProfile: const InstanceProfile(
          version: '0.31.0',
          mode: '',
          instanceUrl: '',
          owner: '',
        ),
        useLegacyApiOverride: false,
        serverVersionOverride: '0.31.0',
      );
      final repository = _FakeAccountsRepository(
        initialState: AccountsState(
          accounts: [savedAccount],
          currentKey: savedAccount.key,
        ),
      );
      final container = ProviderContainer(
        overrides: [
          accountsRepositoryProvider.overrideWith((ref) => repository),
        ],
      );
      addTearDown(container.dispose);
      container.read(appSessionProvider);
      await _settleProviderLoads();
      final controller = container.read(appSessionProvider.notifier);
      var active = true;
      expect(
        await controller.connectAccount(
          baseUrl: url,
          serverVersionOverride: null,
          passwordCredentials: (
            username: 'demo',
            password: 'synthetic-password',
          ),
          isLoginActive: () => active,
          beforePublish: (_, _) async {
            expect(
              repository
                  .persisted
                  .apiRoutingRejections[url.toString()]
                  ?.compatibleVersion,
              version,
            );
            if (saveFails) {
              repository.failingWrites = 1;
            } else {
              active = false;
            }
            return true;
          },
        ),
        isFalse,
      );
      expect(repository.persisted.accounts.map((a) => a.key), [
        savedAccount.key,
      ]);
      expect(
        repository
            .persisted
            .apiRoutingRejections[url.toString()]
            ?.compatibleVersion,
        version,
      );
      expect(deletes, ['$patPath/$patId']);
      expect(
        container.read(appSessionProvider).error,
        isNot(isA<IssuedPatCleanupWithheldException>()),
      );
    });
  }

  test(
    'a stored manual override cannot route a confirmed unsupported account',
    () async {
      final account = _buildAccount(
        key: 'fixture',
        instanceProfile: const InstanceProfile(
          version: '0.31.0',
          mode: '',
          instanceUrl: '',
          owner: '',
        ),
      );
      final repository = _FakeAccountsRepository(
        initialState: AccountsState(
          accounts: [account],
          currentKey: account.key,
        ),
      );
      final container = ProviderContainer(
        overrides: [
          accountsRepositoryProvider.overrideWith((ref) => repository),
        ],
      );
      addTearDown(container.dispose);
      container.read(appSessionProvider);
      await _settleProviderLoads();
      final controller = container.read(appSessionProvider.notifier);
      expect(
        () => controller.resolveEffectiveServerVersionForAccount(
          account: account,
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('0.31.0'),
          ),
        ),
      );
    },
  );

  for (final (profileStatus, selectedVersion, disconnectPath) in [
    (HttpStatus.notFound, '0.23.0', null),
    (HttpStatus.gone, '0.23.0', null),
    (HttpStatus.notFound, '0.30.0', null),
    (HttpStatus.notFound, '0.31.0', null),
    (HttpStatus.notFound, null, null),
    (HttpStatus.notFound, '0.23.0', '/api/v1/instance/profile'),
    (HttpStatus.notFound, '0.23.0', '/api/v1/status'),
  ]) {
    test(
      'legacy metadata 410: ${selectedVersion ?? 'auto'}, '
      'profile $profileStatus, disconnect ${disconnectPath ?? 'none'}',
      () async {
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = previousOverrides);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final requests = <(String, String?)>[];
        const user = {'name': 'users/1', 'username': 'demo'};
        server.listen((request) async {
          final route = '${request.method} ${request.uri.path}';
          final auth = request.headers.value(HttpHeaders.authorizationHeader);
          requests.add((route, auth));
          final response = request.response;
          if (request.uri.path == disconnectPath) {
            final socket = await response.detachSocket(writeHeaders: false);
            socket.destroy();
            return;
          }
          switch ((route, auth)) {
            case ('GET /api/v1/instance/profile', null):
              response.statusCode = profileStatus;
            case ('GET /api/v1/status', null):
              response.statusCode = HttpStatus.gone;
              if (profileStatus == HttpStatus.notFound) {
                response.headers.contentType = ContentType.text;
                response.write('Gone');
              }
            case ('POST /api/v1/auth/signin', null):
              final body = jsonDecode(await utf8.decoder.bind(request).join());
              if (body['username'] == 'demo' &&
                  body['password'] == 'fixture-password') {
                response.headers.contentType = ContentType.json;
                response.write(
                  jsonEncode({'user': user, 'accessToken': 'fixture-access'}),
                );
              } else {
                response.statusCode = HttpStatus.unauthorized;
              }
            case ('POST /api/v1/auth/status', 'Bearer fixture-access'):
              response.headers.contentType = ContentType.json;
              response.write(jsonEncode({'user': user}));
            default:
              response.statusCode = HttpStatus.notFound;
          }
          await response.close();
        });
        final repository = _FakeAccountsRepository(
          initialState: const AccountsState(accounts: [], currentKey: null),
        );
        final container = ProviderContainer(
          overrides: [
            accountsRepositoryProvider.overrideWith((ref) => repository),
          ],
        );
        addTearDown(container.dispose);
        container.read(appSessionProvider);
        await _settleProviderLoads();
        await container
            .read(appSessionProvider.notifier)
            .addAccountWithPassword(
              baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
              username: 'demo',
              password: 'fixture-password',
              useLegacyApi: false,
              serverVersionOverride: selectedVersion,
            );
        final session = container.read(appSessionProvider);
        if (disconnectPath != null || selectedVersion != '0.23.0') {
          final metadataRequests = [
            ('GET /api/instance/profile', null),
            ('GET /api/v1/instance/profile', null),
            if (disconnectPath != '/api/v1/instance/profile')
              ('GET /api/v1/status', null),
          ];
          expect(requests, metadataRequests);
          expect(
            session.error,
            disconnectPath != null
                ? isA<DioException>().having(
                    (e) => e.response,
                    'response',
                    isNull,
                  )
                : isA<FormatException>().having(
                    (e) => e.message,
                    'message',
                    contains('Unable to detect backend version'),
                  ),
          );
          expect(repository.writeAttempts, 0);
          return;
        }
        expect(session.error, isNull, reason: '$requests');
        expect(requests, [
          ('GET /api/instance/profile', null),
          ('GET /api/v1/instance/profile', null),
          ('GET /api/v1/status', null),
          ('POST /api/v1/auth/signin', null),
          ('POST /api/v1/auth/status', 'Bearer fixture-access'),
        ]);
        expect(repository.writeAttempts, 1);
        final saved = repository.persisted.accounts.single;
        expect(saved.serverVersionOverride, '0.23.0');
        expect(session.requireValue.currentAccount?.key, saved.key);
      },
    );
  }

  for (final (profileHasVersion, responseStatus) in [
    (true, HttpStatus.ok),
    (false, HttpStatus.ok),
    (true, HttpStatus.gone),
    (false, HttpStatus.gone),
  ]) {
    test(
      'manual password selection cannot bypass 0.31.0 '
      '(${profileHasVersion ? 'profile' : 'legacy status'} $responseStatus)',
      () async {
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = previousOverrides);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final requests = <String>[];
        server.listen((request) async {
          requests.add('${request.method} ${request.uri.path}');
          final response = request.response;
          response.headers.contentType = ContentType.json;
          if (request.uri.path == '/api/v1/instance/profile') {
            if (profileHasVersion) response.statusCode = responseStatus;
            response.write(
              profileHasVersion ? '{"version":"0.31.0"}' : '{"mode":"prod"}',
            );
          } else if (request.uri.path == '/api/v1/status') {
            response.statusCode = responseStatus;
            response.write('{"profile":{"version":"0.31.0"}}');
          } else {
            response.statusCode = 404;
          }
          await response.close();
        });
        final repository = _FakeAccountsRepository(
          initialState: const AccountsState(accounts: [], currentKey: null),
        );
        final container = ProviderContainer(
          overrides: [
            accountsRepositoryProvider.overrideWith((ref) => repository),
          ],
        );
        addTearDown(container.dispose);
        container.read(appSessionProvider);
        await _settleProviderLoads();
        await container
            .read(appSessionProvider.notifier)
            .addAccountWithPassword(
              baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
              username: 'demo',
              password: 'fixture-password',
              useLegacyApi: false,
              serverVersionOverride: responseStatus == HttpStatus.gone
                  ? '0.23.0'
                  : profileHasVersion
                  ? '0.30.0'
                  : '0.29.0',
            );
        expect(requests, [
          'GET /api/instance/profile',
          'GET /api/v1/instance/profile',
          if (!profileHasVersion) 'GET /api/v1/status',
        ]);
        expect(
          container.read(appSessionProvider).error,
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('0.31.0'),
          ),
        );
        expect(repository.writeAttempts, 1);
        expect(repository.persisted.accounts, isEmpty);
      },
    );
  }

  test(
    'a confirmed conflict stays blocked after a cold session restore',
    () async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      FlutterSecureStorage.setMockInitialValues({});
      const storage = FlutterSecureStorage();
      final repository = AccountsRepository(storage);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final baseUrl = Uri.parse('http://127.0.0.1:${server.port}/memos');
      final siblingUrl = baseUrl.replace(path: '/other');
      final secondConflict = baseUrl.replace(path: '/second-conflict');
      Account account(Uri url) => Account(
        key: '$url|users/fixture',
        baseUrl: url,
        personalAccessToken: 'local-fixture',
        user: _buildAccount(key: 'fixture').user,
        instanceProfile: const InstanceProfile.empty(),
        serverVersionOverride: '0.29.0',
      );
      final saved = account(baseUrl);
      final sibling = account(siblingUrl);
      await repository.write(
        AccountsState(accounts: [saved, sibling], currentKey: saved.key),
      );
      var reportedVersion = '0.32.0';
      server.listen((request) async {
        final response = request.response;
        response.headers.contentType = ContentType.json;
        final path = request.uri.path;
        if (path.endsWith('/instance/profile') && reportedVersion.isNotEmpty) {
          response.write(jsonEncode({'version': reportedVersion}));
        } else if (path.endsWith('/auth/me') &&
            const {'0.31.0', '0.30.0'}.contains(reportedVersion)) {
          response.write(
            jsonEncode({
              'user': {'name': 'users/fixture'},
            }),
          );
        } else if (path.endsWith('/memos') &&
            const {'0.31.0', '0.30.0'}.contains(reportedVersion)) {
          response.write(jsonEncode({'memos': []}));
        } else {
          response.statusCode = HttpStatus.notFound;
        }
        await response.close();
      });
      ProviderContainer open() => ProviderContainer(
        overrides: [
          accountsRepositoryProvider.overrideWithValue(
            AccountsRepository(storage),
          ),
        ],
      );
      Future<bool> connect(
        ProviderContainer container,
        String selection, {
        bool validate = true,
        Uri? endpoint,
      }) => container
          .read(appSessionProvider.notifier)
          .connectAccount(
            baseUrl: endpoint ?? baseUrl,
            serverVersionOverride: selection,
            personalAccessToken: 'new-local-fixture',
            beforePublish: (_, _) async => validate,
          );
      final initial = open();
      initial.read(appSessionProvider);
      await _settleProviderLoads();
      final staleWindow = open();
      addTearDown(staleWindow.dispose);
      final staleController = staleWindow.read(appSessionProvider.notifier);
      await _settleProviderLoads();
      expect(await connect(initial, '0.29.0'), isFalse);
      expect(initial.read(currentAccountApiRoutingBlockedProvider), isTrue);
      expect(
        await connect(initial, '0.29.0', endpoint: secondConflict),
        isFalse,
      );
      initial.dispose();
      await staleController.switchWorkspace(saved.key);
      expect((await repository.read()).blockedApiEndpoints, {
        baseUrl.toString(),
        secondConflict.toString(),
      });

      reportedVersion = '';
      final restored = open();
      addTearDown(restored.dispose);
      final publishedBlocked = <bool>[];
      restored.listen(appSessionProvider, (_, next) {
        if (next.valueOrNull?.currentAccount?.key == saved.key) {
          publishedBlocked.add(
            restored.read(currentAccountApiRoutingBlockedProvider),
          );
        }
      });
      final controller = restored.read(appSessionProvider.notifier);
      await controller.switchWorkspace(saved.key);
      expect(publishedBlocked, isNotEmpty);
      expect(publishedBlocked, everyElement(isTrue));
      expect(
        restored.read(appSessionProvider).requireValue.currentKey,
        saved.key,
      );
      expect(restored.read(currentAccountApiRoutingBlockedProvider), isTrue);
      expect(() => restored.read(memosApiProvider), throwsFormatException);
      expect(await connect(restored, '0.29.0'), isFalse);
      await controller.switchAccount(sibling.key);
      expect(restored.read(currentAccountApiRoutingBlockedProvider), isFalse);
      expect(restored.read(memosApiProvider), isNotNull);
      await controller.switchAccount(saved.key);

      reportedVersion = '0.31.0';
      expect(await connect(restored, '0.31.0', validate: false), isFalse);
      expect(restored.read(currentAccountApiRoutingBlockedProvider), isTrue);
      final validationEntered = Completer<void>();
      final finishValidation = Completer<bool>();
      final olderRecovery = controller.connectAccount(
        baseUrl: baseUrl,
        serverVersionOverride: '0.31.0',
        personalAccessToken: 'validated-fixture',
        beforePublish: (_, _) {
          validationEntered.complete();
          return finishValidation.future;
        },
      );
      await validationEntered.future;
      reportedVersion = '0.32.0';
      final concurrent = open();
      addTearDown(concurrent.dispose);
      expect(await connect(concurrent, '0.29.0'), isFalse);
      finishValidation.complete(true);
      expect(await olderRecovery, isFalse);
      expect(
        (await repository.read()).blockedApiEndpoints,
        contains(baseUrl.toString()),
      );
      reportedVersion = '0.31.0';
      expect(await connect(restored, '0.31.0'), isTrue);
      expect(restored.read(currentAccountApiRoutingBlockedProvider), isFalse);
      final verified = open();
      addTearDown(verified.dispose);
      verified.read(appSessionProvider);
      await _settleProviderLoads();
      expect(verified.read(currentAccountApiRoutingBlockedProvider), isFalse);
      expect(verified.read(memosApiProvider).effectiveServerVersion, '0.31.0');
      expect(await connect(verified, '0.29.0'), isFalse);
      expect(verified.read(currentAccountApiRoutingBlockedProvider), isFalse);
      expect(verified.read(memosApiProvider).effectiveServerVersion, '0.31.0');
      await staleController.setCurrentAccountUseLegacyApiOverride(true);
      final stored = await repository.read();
      expect(stored.currentAccount?.serverVersionOverride, '0.31.0');
      expect(stored.blockedApiEndpoints, {secondConflict.toString()});
      expect(stored.accounts.map((account) => account.key).toSet(), {
        saved.key,
        sibling.key,
      });

      final oldValidatorEntered = Completer<void>();
      final completeOldValidator = Completer<bool>();
      final oldValidator = verified
          .read(appSessionProvider.notifier)
          .connectAccount(
            baseUrl: baseUrl,
            serverVersionOverride: '0.31.0',
            personalAccessToken: 'stale-fixture',
            beforePublish: (_, _) {
              oldValidatorEntered.complete();
              return completeOldValidator.future;
            },
          );
      await oldValidatorEntered.future;
      reportedVersion = '0.30.0';
      expect(await connect(concurrent, '0.30.0'), isTrue);
      completeOldValidator.complete(true);
      expect(await oldValidator, isFalse);
      expect(
        (await repository.read()).currentAccount?.serverVersionOverride,
        '0.30.0',
      );
      expect((await repository.read()).blockedApiEndpoints, {
        secondConflict.toString(),
      });
    },
  );

  for (final (mixed, failBeforeUpdate) in [
    (false, false),
    (true, false),
    (false, true),
  ]) {
    test(
      'wrong selection preserves compatible routes and rejection fails closed (mixed: $mixed, update read failure: $failBeforeUpdate)',
      () async {
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = previousOverrides);
        FlutterSecureStorage.setMockInitialValues({});
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final endpoint = Uri.parse('http://127.0.0.1:${server.port}');
        final account = Account(
          key: 'established',
          baseUrl: endpoint,
          personalAccessToken: 'fixture',
          user: _buildAccount(key: 'fixture').user,
          instanceProfile: const InstanceProfile(
            version: '0.31.0',
            mode: '',
            instanceUrl: '',
            owner: '',
          ),
          serverVersionOverride: '0.31.0',
        );
        final incompatible = Account(
          key: 'incompatible',
          baseUrl: endpoint,
          personalAccessToken: 'fixture',
          user: account.user,
          instanceProfile: const InstanceProfile.empty(),
          serverVersionOverride: '0.29.0',
        );
        final repository = _FakeAccountsRepository(
          initialState: AccountsState(
            accounts: [account, if (mixed) incompatible],
            currentKey: account.key,
          ),
        );
        var reportedVersion = '0.31.0';
        server.listen((request) async {
          expect(
            request.headers.value(HttpHeaders.authorizationHeader),
            isNull,
          );
          request.response.headers.contentType = ContentType.json;
          if (reportedVersion.isEmpty) {
            request.response.statusCode = HttpStatus.notFound;
          } else {
            request.response.write(jsonEncode({'version': reportedVersion}));
          }
          await request.response.close();
        });
        final container = ProviderContainer(
          overrides: [accountsRepositoryProvider.overrideWithValue(repository)],
        );
        addTearDown(container.dispose);
        final controller = container.read(appSessionProvider.notifier);
        Future<bool> tryWrongSelection() => controller.connectAccount(
          baseUrl: endpoint,
          serverVersionOverride: '0.29.0',
          personalAccessToken: 'fixture',
          beforePublish: (_, _) async =>
              fail('wrong selection reached validation'),
        );
        expect(await tryWrongSelection(), isFalse);
        expect(
          container.read(currentAccountApiRoutingBlockedProvider),
          isFalse,
        );
        expect(
          container.read(memosApiProvider).effectiveServerVersion,
          '0.31.0',
        );
        expect(await tryWrongSelection(), isFalse);
        expect(
          container.read(currentAccountApiRoutingBlockedProvider),
          isFalse,
        );
        if (mixed) {
          await controller.switchAccount(incompatible.key);
          expect(
            container.read(currentAccountApiRoutingBlockedProvider),
            isTrue,
          );
          await controller.switchAccount(account.key);
          expect(
            container.read(currentAccountApiRoutingBlockedProvider),
            isFalse,
          );
        }
        final committed = (await repository.read()).apiRoutingRejections;
        expect(committed.keys, mixed ? [endpoint.toString()] : isEmpty);

        repository.failBeforeUpdate = failBeforeUpdate;
        repository.failingWrites = failBeforeUpdate ? 0 : 1;
        reportedVersion = '0.32.0';
        expect(await tryWrongSelection(), isFalse);
        expect(container.read(currentAccountApiRoutingBlockedProvider), isTrue);
        expect((await repository.read()).apiRoutingRejections, committed);
        await controller.reloadFromStorage();
        expect(container.read(currentAccountApiRoutingBlockedProvider), isTrue);
        await controller.switchWorkspace(account.key);
        expect(container.read(currentAccountApiRoutingBlockedProvider), isTrue);
        reportedVersion = '';
        expect(await tryWrongSelection(), isFalse);
        expect((await repository.read()).blockedApiEndpoints, {
          endpoint.toString(),
        });
      },
    );
  }

  for (final reportedVersion in [
    '0.32.0',
    '0.30.1',
    '0.31.0-rc.1',
    '0.31.1',
    '0.31.0',
    '0.30.0',
  ]) {
    test('empty discovery cannot bypass confirmed $reportedVersion', () async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final baseUrl = Uri.parse('http://127.0.0.1:${server.port}/memos');
      final requests = <String>[];
      var version = reportedVersion;
      var missingStatus = HttpStatus.notFound;
      server.listen((request) async {
        final path = request.uri.path;
        final response = request.response;
        response.headers.contentType = ContentType.json;
        if (path.endsWith('/instance/profile') || path.endsWith('/status')) {
          response.statusCode = version.isEmpty ? missingStatus : HttpStatus.ok;
          if (version.isNotEmpty) {
            response.write(jsonEncode({'version': version}));
          }
        } else {
          requests.add(path);
          response.statusCode = 401;
        }
        await response.close();
      });
      final repository = _FakeAccountsRepository(
        initialState: const AccountsState(accounts: [], currentKey: null),
      );
      final container = ProviderContainer(
        overrides: [
          accountsRepositoryProvider.overrideWith((ref) => repository),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(appSessionProvider.notifier);
      await _settleProviderLoads();
      Future<void> attempt(Uri url, String selectedVersion) =>
          controller.addAccountWithPassword(
            baseUrl: url,
            username: 'fixture',
            password: 'fixture-password',
            useLegacyApi: false,
            serverVersionOverride: selectedVersion,
          );

      await attempt(baseUrl, '0.29.0');
      expect(requests, isEmpty);
      version = '';
      await attempt(Uri.parse('$baseUrl/'), '0.29.0');
      missingStatus = HttpStatus.gone;
      await attempt(baseUrl, '0.28.0');
      expect(requests, isEmpty);
      expect(container.read(appSessionProvider).error, isA<FormatException>());
      expect(repository.writeAttempts, 1);
      expect(repository.persisted.accounts, isEmpty);

      // An unrelated install under the same host retains the legacy fallback.
      await attempt(baseUrl.replace(path: '/other'), '0.29.0');
      expect(requests, ['/other/api/v1/auth/signin']);

      // Fresh compatible metadata allows a retry on the affected endpoint.
      version = '0.29.0';
      await attempt(baseUrl, '0.29.0');
      expect(requests.last, '/memos/api/v1/auth/signin');
    });
  }

  for (final (savedVersion, selectedVersion, usePassword) in [
    ('0.32.0', '0.23.0', false),
    ('0.32.0', '0.23.0', true),
    ('0.31.0', '0.23.0', false),
    ('0.31.0', '0.23.0', true),
    ('0.30.0', '0.29.0', false),
    ('0.30.0', '0.29.0', true),
  ]) {
    test(
      'persisted $savedVersion endpoint blocks manual $selectedVersion ${usePassword ? 'password' : 'PAT'} after bare 410',
      () async {
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = previousOverrides);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final baseUrl = Uri.parse('http://127.0.0.1:${server.port}/memos');
        final requests = <(String, String?)>[];
        var hasFreshVersion = false;
        final legacyIdentity = selectedVersion == '0.23.0'
            ? 'POST /memos/api/v1/auth/status'
            : 'GET /memos/api/v1/auth/me';
        server.listen((request) async {
          final route = '${request.method} ${request.uri.path}';
          final auth = request.headers.value(HttpHeaders.authorizationHeader);
          requests.add((route, auth));
          final response = request.response;
          if (hasFreshVersion &&
              route == 'GET /memos/api/v1/instance/profile') {
            response.headers.contentType = ContentType.json;
            response.write(jsonEncode({'version': selectedVersion}));
          } else if (hasFreshVersion && route == legacyIdentity) {
            response.headers.contentType = ContentType.json;
            response.write('{"user":{"name":"users/1","username":"tester"}}');
          } else {
            response.statusCode = HttpStatus.gone;
          }
          await response.close();
        });
        final savedHasVerifiedRoutes =
            savedVersion == '0.30.0' || savedVersion == '0.31.0';
        final existing = Account(
          key: '$baseUrl|users/1',
          baseUrl: baseUrl,
          personalAccessToken: 'fixture-old',
          user: _buildAccount(key: 'fixture').user,
          instanceProfile: InstanceProfile(
            version: savedVersion,
            mode: '',
            instanceUrl: '',
            owner: '',
          ),
          serverVersionOverride: savedHasVerifiedRoutes
              ? savedVersion
              : selectedVersion,
        );
        final repository = _FakeAccountsRepository(
          initialState: AccountsState(accounts: [existing], currentKey: null),
        );
        final container = ProviderContainer(
          overrides: [accountsRepositoryProvider.overrideWithValue(repository)],
        );
        addTearDown(container.dispose);
        final controller = container.read(appSessionProvider.notifier);
        if (savedHasVerifiedRoutes) {
          expect(container.read(appSessionProvider).isLoading, isTrue);
        } else {
          await _settleProviderLoads();
          expect(
            container.read(appSessionProvider).requireValue.accounts.single,
            same(existing),
          );
        }
        final retryUrl = Uri.parse('$baseUrl/');
        if (usePassword) {
          await controller.addAccountWithPassword(
            baseUrl: retryUrl,
            username: 'tester',
            password: 'fixture-password',
            useLegacyApi: false,
            serverVersionOverride: selectedVersion,
          );
        } else {
          await controller.addAccountWithPat(
            baseUrl: retryUrl,
            personalAccessToken: 'fixture-pat',
            serverVersionOverride: selectedVersion,
          );
        }
        expect(requests, [
          ('GET /memos/api/instance/profile', null),
          ('GET /memos/api/v1/instance/profile', null),
          ('GET /memos/api/v1/status', null),
        ]);
        expect(
          container.read(appSessionProvider).error,
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains(savedVersion),
          ),
        );
        expect(
          container.read(appSessionProvider).valueOrNull?.currentAccount,
          isNull,
        );
        expect(repository.writeAttempts, 0);
        expect(repository.persisted.accounts.single, same(existing));
        expect(repository.persisted.currentKey, isNull);

        if (savedHasVerifiedRoutes) {
          requests.clear();
          await controller.addAccountWithPat(
            baseUrl: baseUrl.replace(path: '/other'),
            personalAccessToken: 'fixture-pat',
            serverVersionOverride: '0.23.0',
          );
          expect(requests, [
            ('GET /other/api/instance/profile', null),
            ('GET /other/api/v1/instance/profile', null),
            ('GET /other/api/v1/status', null),
            ('POST /other/api/v1/auth/status', 'Bearer fixture-pat'),
          ]);
          expect(repository.writeAttempts, 0);
        }
        requests.clear();
        hasFreshVersion = true;
        await controller.addAccountWithPat(
          baseUrl: retryUrl,
          personalAccessToken: 'fixture-pat',
          serverVersionOverride: selectedVersion,
        );
        expect(requests, [
          ('GET /memos/api/instance/profile', null),
          ('GET /memos/api/v1/instance/profile', null),
          (legacyIdentity, 'Bearer fixture-pat'),
        ]);
        expect(
          repository.persisted.accounts.single.instanceProfile.version,
          selectedVersion,
        );
        expect(repository.writeAttempts, 2);
        expect(repository.persisted.blockedApiEndpoints, isEmpty);
      },
    );
  }

  test(
    'failed manual login invalidates stale routing on the saved account',
    () async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final baseUrl = Uri.parse('http://127.0.0.1:${server.port}');
      final requests = <String>[];
      final refreshStarted = Completer<void>();
      final finishRefresh = Completer<void>();
      server.listen((request) async {
        requests.add('${request.method} ${request.uri.path}');
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path == '/api/v1/auth/me') {
          refreshStarted.complete();
          await finishRefresh.future;
          request.response.write(
            '{"user":{"name":"users/demo","username":"demo"}}',
          );
        } else {
          request.response.write('{"version":"0.31.0"}');
        }
        await request.response.close();
      });
      final existing = Account(
        key: '$baseUrl|users/demo',
        baseUrl: baseUrl,
        personalAccessToken: 'old-fixture-pat',
        user: _buildAccount(key: 'fixture').user,
        instanceProfile: const InstanceProfile(
          version: '0.30.0',
          mode: '',
          instanceUrl: '',
          owner: '',
        ),
        serverVersionOverride: '0.30.0',
      );
      final repository = _FakeAccountsRepository(
        initialState: AccountsState(
          accounts: [existing],
          currentKey: existing.key,
        ),
      );
      final container = ProviderContainer(
        overrides: [
          accountsRepositoryProvider.overrideWith((ref) => repository),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(appSessionProvider.notifier);
      await _settleProviderLoads();
      final refreshing = controller.refreshCurrentUser();
      await refreshStarted.future;
      await controller.addAccountWithPassword(
        baseUrl: baseUrl,
        username: 'demo',
        password: 'fixture-password',
        useLegacyApi: false,
        serverVersionOverride: '0.30.0',
      );
      finishRefresh.complete();
      await refreshing;
      expect(requests, ['GET /api/v1/auth/me', 'GET /api/instance/profile']);
      final saved = repository.persisted.accounts.single;
      expect(saved.personalAccessToken, existing.personalAccessToken);
      expect(saved.instanceProfile.version, '0.30.0');
      expect(repository.writeAttempts, 1);
      expect(repository.persisted.currentKey, existing.key);
      expect(
        () =>
            controller.resolveEffectiveServerVersionForAccount(account: saved),
        throwsFormatException,
      );
      final active = container
          .read(appSessionProvider)
          .valueOrNull!
          .currentAccount!;
      expect(
        () =>
            controller.resolveEffectiveServerVersionForAccount(account: active),
        throwsFormatException,
      );
    },
  );

  test('old routing stays blocked until a successful recovery probe', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final baseUrl = Uri.parse('http://127.0.0.1:${server.port}/memos');
    var version = '0.31.0';
    final authRequests = <String>[];
    server.listen((request) async {
      final response = request.response;
      response.headers.contentType = ContentType.json;
      if (request.uri.path.endsWith('/instance/profile')) {
        response.write(jsonEncode({'version': version}));
      } else {
        authRequests.add(request.uri.path);
        response.write(
          request.uri.path.endsWith('/memos')
              ? '{"memos":[]}'
              : '{"user":{"name":"users/demo","username":"demo"}}',
        );
      }
      await response.close();
    });
    Account saved(Uri url) => Account(
      key: '$url|users/demo',
      baseUrl: url,
      personalAccessToken: 'old-fixture-pat',
      user: _buildAccount(key: 'fixture').user,
      instanceProfile: const InstanceProfile(
        version: '0.30.0',
        mode: '',
        instanceUrl: '',
        owner: '',
      ),
      serverVersionOverride: '0.30.0',
    );
    final existing = saved(baseUrl);
    final unrelated = saved(baseUrl.replace(path: '/other'));
    final repository = _FakeAccountsRepository(
      initialState: AccountsState(
        accounts: [existing, unrelated],
        currentKey: existing.key,
      ),
    );
    final container = ProviderContainer(
      overrides: [
        accountsRepositoryProvider.overrideWithValue(repository),
        secureStorageProvider.overrideWithValue(const FlutterSecureStorage()),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(appSessionProvider.notifier);
    await _settleProviderLoads();
    final priorApi = container.read(memosApiProvider);
    final priorLiveRefresh = container.read(
      memosLiveRefreshEventSourceProvider,
    )!;
    final routeCancelled = throwsA(
      isA<DioException>().having(
        (error) => error.type,
        'type',
        DioExceptionType.cancel,
      ),
    );
    Future<bool> connect(Future<bool> Function() probe) =>
        controller.connectAccount(
          baseUrl: baseUrl,
          serverVersionOverride: '0.30.0',
          personalAccessToken: 'new-fixture-pat',
          beforePublish: (_, _) => probe(),
        );

    expect(await connect(() async => true), isFalse);
    // A blocked account must not affect the sibling install on this host.
    await controller.switchAccount(unrelated.key);
    await container.read(memosApiProvider).getCurrentUser();
    expect(authRequests, ['/other/api/v1/auth/me']);
    await controller.switchAccount(existing.key);
    final enteredProbe = Completer<void>();
    final finishProbe = Completer<bool>();
    version = '0.30.0';
    final recovering = connect(() {
      enteredProbe.complete();
      return finishProbe.future;
    });
    await enteredProbe.future;
    final duringProbe = container.read(appSessionProvider);
    try {
      expect(duringProbe.isLoading, isTrue);
      expect(duringProbe.valueOrNull!.currentAccount, same(existing));
      expect(() => container.read(memosApiProvider), throwsFormatException);
      await expectLater(priorApi.getCurrentUser(), routeCancelled);
      expect(container.read(memosLiveRefreshEventSourceProvider), isNull);
      expect(await priorLiveRefresh.watchEvents().toList(), isEmpty);
      expect(authRequests, [
        '/other/api/v1/auth/me',
        '/memos/api/v1/auth/me',
        '/memos/api/v1/memos',
      ]);
    } finally {
      finishProbe.complete(false);
    }
    expect(await recovering, isFalse);
    expect(() => container.read(memosApiProvider), throwsFormatException);
    expect(await connect(() async => true), isTrue);
    final current = container
        .read(appSessionProvider)
        .requireValue
        .currentAccount!;
    expect(current.personalAccessToken, 'new-fixture-pat');
    await container.read(memosApiProvider).getCurrentUser();
    expect(authRequests.last, '/memos/api/v1/auth/me');
    final requestsBeforeStaleCall = authRequests.length;
    await expectLater(priorApi.getCurrentUser(), routeCancelled);
    expect(authRequests, hasLength(requestsBeforeStaleCall));
  });

  for (final (version, failRead, memoPage) in [
    ('0.30.0', 'identity', null),
    ('0.30.0', 'empty identity', null),
    ('0.30.0', 'list', null),
    ('0.30.0', 'list payload', '[]'),
    ('0.30.0', 'list payload', '{"nextPageToken":""}'),
    ('0.30.0', 'list payload', '{"memos":null}'),
    ('0.30.0', 'list payload', '{"memos":{}}'),
    ('0.30.0', 'list payload', '{"memos":[{"name":"memos/one"},17]}'),
    ('0.31.0', 'empty identity', null),
    ('0.31.0', 'list payload', '{"memos":[{"name":"memos/one"},17]}'),
    ('0.31.0', null, '{"memos":[],"nextPageToken":""}'),
    // The official REST gateway emits an empty array for an empty page.
    ('0.30.0', null, '{"memos":[],"nextPageToken":""}'),
    (
      '0.30.0',
      null,
      '{"memos":[{"name":"memos/one"}],"nextPageToken":"not-followed"}',
    ),
    ('0.29.0', null, null),
    ('0.25.0', null, null),
  ]) {
    final label = [
      failRead ?? 'success',
      if (memoPage != null) memoPage,
    ].join(' ');
    test('$version read-only login: $label', () async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final baseUrl = Uri.parse('http://127.0.0.1:${server.port}');
      final requests = <(String, String?)>[];
      final listQueries = <Map<String, String>>[];
      const user = {'name': 'users/demo', 'username': 'demo'};
      final isV030 = version == '0.30.0' || version == '0.31.0';
      final identityRoute = version == '0.25.0'
          ? 'GET /api/v1/auth/sessions/current'
          : 'GET /api/v1/auth/me';
      final reachesList =
          isV030 && failRead != 'identity' && failRead != 'empty identity';
      server.listen((request) async {
        final route = '${request.method} ${request.uri.path}';
        final auth = request.headers.value(HttpHeaders.authorizationHeader);
        requests.add((route, auth));
        final response = request.response;
        response.headers.contentType = ContentType.json;
        if (route == 'GET /api/v1/instance/profile' && auth == null) {
          response.write(jsonEncode({'version': version}));
        } else if (route == identityRoute && auth == 'Bearer fixture-pat') {
          if (failRead == 'identity') {
            response.statusCode = HttpStatus.unauthorized;
          } else {
            response.write(
              failRead == 'empty identity'
                  ? '{"user":{}}'
                  : jsonEncode({'user': user}),
            );
          }
        } else if (route == 'GET /api/v1/memos' &&
            auth == 'Bearer fixture-pat') {
          listQueries.add(request.uri.queryParameters);
          if (failRead == 'list') {
            response.statusCode = HttpStatus.forbidden;
          } else {
            response.write(memoPage!);
          }
        } else {
          response.statusCode = HttpStatus.notFound;
        }
        await response.close();
      });
      final repository = _FakeAccountsRepository(
        initialState: const AccountsState(accounts: [], currentKey: null),
      );
      final container = ProviderContainer(
        overrides: [accountsRepositoryProvider.overrideWithValue(repository)],
      );
      addTearDown(container.dispose);
      final controller = container.read(appSessionProvider.notifier);
      await _settleProviderLoads();
      var callbackCalls = 0;
      final published = <Account>[];
      container.listen(appSessionProvider, (_, next) {
        final account = next.valueOrNull?.currentAccount;
        if (account != null) published.add(account);
      });
      final connected = await controller.connectAccount(
        baseUrl: baseUrl,
        serverVersionOverride: null,
        personalAccessToken: 'fixture-pat',
        beforePublish: (_, _) async {
          // Release-equivalent: accept without running the debug CRUD probe.
          callbackCalls++;
          expect(repository.writeAttempts, 0);
          expect(
            container.read(appSessionProvider).valueOrNull?.currentAccount,
            isNull,
          );
          if (isV030) expect(listQueries, hasLength(1));
          return true;
        },
      );
      final session = container.read(appSessionProvider);
      expect(connected, failRead == null);
      expect(requests, [
        ('GET /api/instance/profile', null),
        ('GET /api/v1/instance/profile', null),
        (identityRoute, 'Bearer fixture-pat'),
        if (reachesList) ('GET /api/v1/memos', 'Bearer fixture-pat'),
      ]);
      if (reachesList) {
        expect(listQueries.single['pageSize'], '1');
        expect(listQueries.single['state'], 'NORMAL');
      }
      if (failRead == null) {
        expect(callbackCalls, 1);
        expect(repository.writeAttempts, 1);
        expect(
          session.requireValue.currentAccount,
          same(repository.persisted.currentAccount),
        );
      } else {
        expect(callbackCalls, 0);
        expect(repository.writeAttempts, 0);
        expect(repository.persisted.accounts, isEmpty);
        expect(published, isEmpty);
        expect(session.valueOrNull?.currentAccount, isNull);
        expect(
          session.error,
          failRead == 'list payload' || failRead == 'empty identity'
              ? isA<FormatException>()
              : isA<DioException>(),
        );
      }
    });
  }

  Future<void> verifyPasswordSignInAndRestore(String version) async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final baseUrl = Uri.parse('http://127.0.0.1:${server.port}');
    final requests = <(String, String?)>[];
    const user = {'name': 'users/demo', 'username': 'demo'};
    String? probeContent;
    var issued = 0;
    const firstPatId = '00000000-0000-4000-8000-000000000001';
    const secondPatId = '00000000-0000-4000-8000-000000000002';
    const otherOwnerPatId = '00000000-0000-4000-8000-000000000003';
    Map<String, Object> issuePat() {
      ++issued;
      final name = switch (issued) {
        1 => 'users/demo/personalAccessTokens/$firstPatId',
        2 => 'users/demo/personalAccessTokens/$secondPatId',
        _ => 'users/another/personalAccessTokens/$otherOwnerPatId',
      };
      return {
        'token': 'fixture-pat',
        'personalAccessToken': {'name': name},
      };
    }

    var failProbeCleanup = false;
    Map<String, Object?> probeMemo() => {
      'name': 'memos/fixture-probe',
      'creator': 'users/demo',
      'visibility': 'PRIVATE',
      'state': 'NORMAL',
      'content': probeContent,
    };
    server.listen((request) async {
      final route = '${request.method} ${request.uri.path}';
      final auth = request.headers.value(HttpHeaders.authorizationHeader);
      requests.add((route, auth));
      final body = await utf8.decoder.bind(request).join();
      if ((route == 'POST /api/v1/memos' ||
              route == 'PATCH /api/v1/memos/fixture-probe') &&
          auth == 'Bearer fixture-pat') {
        probeContent = jsonDecode(body)['content'] as String;
      }
      if (route == 'DELETE /api/v1/memos/fixture-probe' &&
          auth == 'Bearer fixture-pat') {
        if (failProbeCleanup) {
          request.response.statusCode = 503;
          await request.response.close();
          return;
        }
        probeContent = null;
      }
      final Object? response = switch ((route, auth)) {
        ('GET /api/v1/instance/profile', null) => {'version': version},
        ('POST /api/v1/auth/signin', null) =>
          jsonDecode(body)['passwordCredentials']?['username'] == 'demo'
              ? {'user': user, 'accessToken': 'fixture-access'}
              : null,
        (
          'POST /api/v1/users/demo/personalAccessTokens',
          'Bearer fixture-access',
        ) =>
          issuePat(),
        (
          'DELETE /api/v1/users/demo/personalAccessTokens/$secondPatId',
          'Bearer fixture-access',
        ) =>
          {},
        ('GET /api/v1/auth/me', 'Bearer fixture-pat') => {'user': user},
        ('GET /api/v1/memos', 'Bearer fixture-pat') => {'memos': []},
        (
          'POST /api/v1/memos' ||
              'PATCH /api/v1/memos/fixture-probe' ||
              'GET /api/v1/memos/fixture-probe',
          'Bearer fixture-pat',
        ) =>
          probeMemo(),
        ('DELETE /api/v1/memos/fixture-probe', 'Bearer fixture-pat') => {},
        _ => null,
      };
      request.response.headers.contentType = ContentType.json;
      request.response.statusCode = route == 'GET /api/instance/profile'
          ? HttpStatus.notFound
          : (response == null ? 400 : 200);
      request.response.write(
        jsonEncode(response ?? {'message': 'Unexpected request'}),
      );
      await request.response.close();
    });
    final repository = _FakeAccountsRepository(
      initialState: const AccountsState(accounts: [], currentKey: null),
    );
    ProviderContainer openSession() {
      final container = ProviderContainer(
        overrides: [
          accountsRepositoryProvider.overrideWith((ref) => repository),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    final session = openSession();
    session.read(appSessionProvider);
    await _settleProviderLoads();
    await session
        .read(appSessionProvider.notifier)
        .addAccountWithPassword(
          baseUrl: baseUrl,
          username: 'demo',
          password: 'fixture-password',
          useLegacyApi: false,
        );
    expect(session.read(appSessionProvider).error, isNull);
    final account = session
        .read(appSessionProvider)
        .requireValue
        .currentAccount!;
    expect(account.serverVersionOverride, version);
    expect(account.instanceProfile.version, version);
    expect(account.personalAccessToken, 'fixture-pat');

    final reopened = openSession();
    reopened.read(appSessionProvider);
    await _settleProviderLoads();
    final restored = reopened
        .read(appSessionProvider)
        .requireValue
        .currentAccount!;
    expect(restored.key, account.key);
    expect(
      reopened
          .read(appSessionProvider.notifier)
          .resolveEffectiveServerVersionForAccount(account: restored),
      version,
    );
    await reopened
        .read(appSessionProvider.notifier)
        .refreshCurrentUser(ignoreErrors: false);
    expect(requests, [
      ('GET /api/instance/profile', null),
      ('GET /api/v1/instance/profile', null),
      ('POST /api/v1/auth/signin', null),
      ('POST /api/v1/users/demo/personalAccessTokens', 'Bearer fixture-access'),
      ('GET /api/v1/auth/me', 'Bearer fixture-pat'),
      ('GET /api/v1/memos', 'Bearer fixture-pat'),
      ('GET /api/v1/auth/me', 'Bearer fixture-pat'),
    ]);

    // Reconnect to the same account; fail the account write after the probe.
    requests.clear();
    repository.failingWrites = 1;
    final previousWrites = repository.writeAttempts;
    final previousAccount = reopened
        .read(appSessionProvider)
        .valueOrNull!
        .currentAccount;
    final login = reopened.read(loginControllerProvider);
    final added = await reopened
        .read(appSessionProvider.notifier)
        .connectAccount(
          baseUrl: baseUrl,
          serverVersionOverride: null,
          passwordCredentials: (username: 'demo', password: 'fixture-password'),
          beforePublish: (candidate, profile) async {
            expect(repository.writeAttempts, previousWrites);
            expect(
              reopened.read(appSessionProvider).valueOrNull!.currentAccount,
              same(previousAccount),
            );
            final report = await login.probeSingleVersion(
              baseUrl: candidate.baseUrl,
              personalAccessToken: candidate.personalAccessToken,
              version: login.parseVersion(candidate.serverVersionOverride!)!,
              probeMemoNotice: 'Fixture',
              discoveredProfile: profile,
              v030LoginReadsValidated: true,
            );
            expect(report.passed, isTrue, reason: report.diagnostics);
            expect(report.cleanup.hasPending, isFalse);
            expect(probeContent, isNull);
            return report.passed;
          },
        );
    expect(added, isFalse);
    expect(repository.writeAttempts, previousWrites + 1);
    expect(reopened.read(appSessionProvider).error, isA<StateError>());
    expect(
      reopened.read(appSessionProvider).valueOrNull!.currentAccount!.key,
      restored.key,
    );
    expect(
      requests.where((entry) => entry.$1 == 'GET /api/v1/instance/profile'),
      hasLength(1),
    );
    expect(
      requests.where((entry) => entry.$1 == 'GET /api/v1/auth/me'),
      hasLength(1),
    );
    expect(
      requests.where((entry) => entry.$1 == 'GET /api/v1/memos'),
      hasLength(2),
    );
    final patRevocations = requests.where(
      (entry) =>
          entry.$1.startsWith('DELETE ') &&
          entry.$1.contains('/personalAccessTokens/'),
    );
    expect(
      patRevocations,
      version == '0.31.0'
          ? [
              (
                'DELETE /api/v1/users/demo/personalAccessTokens/$secondPatId',
                'Bearer fixture-access',
              ),
            ]
          : isEmpty,
    );
    if (version == '0.31.0') {
      requests.clear();
      expect(
        await reopened
            .read(appSessionProvider.notifier)
            .connectAccount(
              baseUrl: baseUrl,
              serverVersionOverride: null,
              passwordCredentials: (
                username: 'demo',
                password: 'fixture-password',
              ),
              beforePublish: (_, _) async => false,
            ),
        isFalse,
      );
      expect(patRevocations, isEmpty);
    } else {
      expect(requests.last.$1, 'DELETE /api/v1/memos/fixture-probe');
    }

    // A cleanup error on a newer server must not publish a candidate or
    // release a previously persisted routing block.
    final stale = Account(
      key: restored.key,
      baseUrl: restored.baseUrl,
      personalAccessToken: 'old-fixture-pat',
      user: restored.user,
      instanceProfile: const InstanceProfile(
        version: '0.29.0',
        mode: '',
        instanceUrl: '',
        owner: '',
      ),
      serverVersionOverride: '0.29.0',
    );
    repository._persisted = AccountsState(
      accounts: [stale],
      currentKey: stale.key,
      blockedApiEndpoints: {baseUrl.toString()},
    );
    final recovering = openSession();
    final recovery = recovering.read(appSessionProvider.notifier);
    await _settleProviderLoads();
    failProbeCleanup = true;
    repository.failingWrites = 1;
    final writesBeforeCleanupFailure = repository.writeAttempts;
    LoginProbeReport? rejectedReport;
    expect(
      await recovery.connectAccount(
        baseUrl: baseUrl,
        serverVersionOverride: version,
        personalAccessToken: 'fixture-pat',
        beforePublish: (candidate, profile) async {
          final report = await login.probeSingleVersion(
            baseUrl: candidate.baseUrl,
            personalAccessToken: candidate.personalAccessToken,
            version: login.parseVersion(candidate.serverVersionOverride!)!,
            probeMemoNotice: 'Fixture',
            discoveredProfile: profile,
            v030LoginReadsValidated: true,
          );
          rejectedReport = report;
          return report.passed;
        },
      ),
      isFalse,
    );
    expect(rejectedReport!.diagnostics, contains('delete_memo'));
    expect(rejectedReport!.diagnostics, contains('503'));
    expect(requests.last.$1, 'DELETE /api/v1/memos/fixture-probe');
    expect(repository.writeAttempts, writesBeforeCleanupFailure);
    expect(repository.failingWrites, 1);
    expect(repository.persisted.accounts.single, same(stale));
    expect(
      recovering.read(appSessionProvider).requireValue.currentAccount,
      same(stale),
    );
  }

  for (final version in ['0.30.0', '0.31.0']) {
    test(
      'detects $version before password sign-in and restores its PAT',
      () => verifyPasswordSignInAndRestore(version),
    );
  }

  test(
    'switchWorkspace retries persisting current workspace after a failed write',
    () async {
      final repository = _FakeAccountsRepository(
        initialState: const AccountsState(accounts: [], currentKey: null),
        failingWrites: 1,
      );
      final container = ProviderContainer(
        overrides: [
          accountsRepositoryProvider.overrideWith((ref) => repository),
        ],
      );
      addTearDown(container.dispose);

      container.read(appSessionProvider);
      await _settleProviderLoads();

      final controller = container.read(appSessionProvider.notifier);

      await controller.switchWorkspace('local-workspace');
      expect(
        container.read(appSessionProvider).valueOrNull?.currentKey,
        'local-workspace',
      );
      expect(repository.writeAttempts, 1);
      expect(repository.persisted.currentKey, isNull);

      await controller.switchWorkspace('local-workspace');
      expect(repository.writeAttempts, 2);
      expect(repository.persisted.currentKey, 'local-workspace');
    },
  );

  test(
    'setCurrentKey restores persisted accounts before writing a new key',
    () async {
      final repository = _FakeAccountsRepository(
        initialState: const AccountsState(accounts: [], currentKey: null),
      );
      final container = ProviderContainer(
        overrides: [
          accountsRepositoryProvider.overrideWith((ref) => repository),
        ],
      );
      addTearDown(container.dispose);

      container.read(appSessionProvider);
      await _settleProviderLoads();

      final account = _buildAccount(key: 'http://127.0.0.1:5230|users/1');
      repository._persisted = AccountsState(
        accounts: [account],
        currentKey: account.key,
      );

      final controller = container.read(appSessionProvider.notifier);
      await controller.setCurrentKey(account.key);

      final state = container.read(appSessionProvider).valueOrNull;
      expect(state?.accounts, hasLength(1));
      expect(state?.currentAccount?.key, account.key);
      expect(repository.persisted.accounts, hasLength(1));
      expect(repository.persisted.currentKey, account.key);
    },
  );

  test(
    'switchWorkspace preserves persisted accounts when memory is stale',
    () async {
      final repository = _FakeAccountsRepository(
        initialState: const AccountsState(accounts: [], currentKey: null),
      );
      final container = ProviderContainer(
        overrides: [
          accountsRepositoryProvider.overrideWith((ref) => repository),
        ],
      );
      addTearDown(container.dispose);

      container.read(appSessionProvider);
      await _settleProviderLoads();

      final account = _buildAccount(key: 'http://127.0.0.1:5230|users/1');
      repository._persisted = AccountsState(
        accounts: [account],
        currentKey: account.key,
      );

      final controller = container.read(appSessionProvider.notifier);
      await controller.switchWorkspace('local-workspace');

      final state = container.read(appSessionProvider).valueOrNull;
      expect(state?.accounts, hasLength(1));
      expect(state?.currentKey, 'local-workspace');
      expect(repository.persisted.accounts, hasLength(1));
      expect(repository.persisted.currentKey, 'local-workspace');
    },
  );

  test('secureStorageProvider defaults to main-app Windows role', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final storage = container.read(secureStorageProvider);

    expect(storage, isA<WindowsLockedQueuedFlutterSecureStorage>());
    expect(
      (storage as WindowsLockedQueuedFlutterSecureStorage).runtimeRole,
      DesktopRuntimeRole.mainApp,
    );
  });

  test('secureStorageProvider uses debug file storage on macOS', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final storage = container.read(secureStorageProvider);

    expect(storage, isA<EphemeralSecureStorage>());
  });

  for (final role in DesktopRuntimeRole.values) {
    test(
      'secureStorageProvider keeps Windows lock wrapper for ${role.name}',
      () {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        final container = ProviderContainer(
          overrides: [desktopRuntimeRoleProvider.overrideWith((ref) => role)],
        );
        addTearDown(container.dispose);

        final storage = container.read(secureStorageProvider);

        expect(storage, isA<WindowsLockedQueuedFlutterSecureStorage>());
        expect(
          (storage as WindowsLockedQueuedFlutterSecureStorage).runtimeRole,
          role,
        );
      },
    );
  }

  group('exact version within a route family', () {
    const patId = '13b4ef8d-204d-4aa9-a01a-2081d1d3a654';
    const user = {'name': 'users/demo', 'username': 'demo'};

    /// A 26.11 server: 26.11.0/.1 reject a `parent` filter (no such CEL
    /// field); 26.11.2+ accept it.
    Future<({Uri url, List<String> routes, List<String?> filters})> server(
      String Function() reported,
    ) async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => http.close(force: true));
      final routes = <String>[];
      final filters = <String?>[];
      http.listen((request) async {
        final route = '${request.method} ${request.uri.path}';
        routes.add(route);
        final auth = request.headers.value('authorization');
        final response = request.response;
        response.headers.contentType = ContentType.json;
        Object data = {};
        final version = reported();
        final listsComments = !const {'26.11.0', '26.11.1'}.contains(version);
        switch (route) {
          case 'GET /api/instance/profile':
            expect(auth, isNull);
            data = {'version': version};
          case 'POST /api/auth/signin':
            data = {
              'user': user,
              'accessToken': 'fixture-short-lived',
              'accessTokenExpireTime': '2099-01-01T00:00:00Z',
            };
          case 'POST /api/users/demo/personalAccessTokens':
            data = {
              'token': 'fixture-persistent',
              'personalAccessToken': {
                'name': 'users/demo/personalAccessTokens/$patId',
              },
            };
          case 'GET /api/auth/me':
            expect(auth, 'Bearer fixture-persistent');
            data = {'user': user};
          case 'GET /api/memos':
            final filter = request.uri.queryParameters['filter'];
            filters.add(filter);
            if (!listsComments && (filter ?? '').contains('parent')) {
              response.statusCode = HttpStatus.badRequest;
              data = {'code': 3, 'message': 'undeclared reference to parent'};
            } else {
              data = {'memos': []};
            }
          default:
            response.statusCode = HttpStatus.gone;
        }
        response.write(jsonEncode(data));
        await response.close();
      });
      return (
        url: Uri.parse('http://127.0.0.1:${http.port}'),
        routes: routes,
        filters: filters,
      );
    }

    Account stored(Uri url, String version, {String name = 'users/demo'}) =>
        Account(
          key: '${canonicalBaseUrlString(url)}|$name',
          baseUrl: url,
          personalAccessToken: 'fixture-persistent',
          user: User(
            name: name,
            username: name.substring('users/'.length),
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
          useLegacyApiOverride: false,
          serverVersionOverride: normalizeMemoApiVersion(version),
        );

    for (final (savedVersion, serverVersion, filter) in [
      ('26.11.2', '26.11.1', null),
      ('26.11.1', '26.11.2', 'parent == null'),
    ]) {
      test(
        'refresh moves a saved $savedVersion route to the reported $serverVersion',
        () async {
          debugDefaultTargetPlatformOverride = TargetPlatform.android;
          final fake = await server(() => serverVersion);
          final account = stored(fake.url, savedVersion);
          final repository = _FakeAccountsRepository(
            initialState: AccountsState(
              accounts: [account],
              currentKey: account.key,
            ),
          );
          final container = ProviderContainer(
            overrides: [
              accountsRepositoryProvider.overrideWith((ref) => repository),
            ],
          );
          addTearDown(container.dispose);
          container.read(appSessionProvider);
          await _settleProviderLoads();

          final before = container.read(memosApiProvider);
          expect(before.effectiveServerVersion, savedVersion);
          if (savedVersion == '26.11.2') {
            // A rolled-back server rejects the stale route's filter.
            await expectLater(
              before.listMemos(pageSize: 50, state: 'NORMAL'),
              throwsA(isA<DioException>()),
            );
          }

          await container
              .read(appSessionProvider.notifier)
              .refreshCurrentUser(ignoreErrors: false);

          final saved = repository.persisted.currentAccount!;
          expect(saved.instanceProfile.version, serverVersion);
          expect(saved.serverVersionOverride, '26.11.3');
          expect(repository.persisted.apiRoutingRejections, isEmpty);
          expect(
            container.read(currentAccountApiRoutingBlockedProvider),
            isFalse,
          );
          final after = container.read(memosApiProvider);
          expect(after.effectiveServerVersion, serverVersion);
          fake.filters.clear();
          await after.listMemos(pageSize: 50, state: 'NORMAL');
          await after.verifyLoginMemoPage();
          expect(fake.filters, [filter, filter]);
          expect(
            fake.routes.where((r) => r == 'GET /api/instance/profile'),
            hasLength(1),
          );
        },
      );
    }

    test('refresh keeps the saved route when the family changed', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      for (final serverVersion in ['26.10.0', '25.0.0', '']) {
        final fake = await server(() => serverVersion);
        final account = stored(fake.url, '26.11.3');
        final repository = _FakeAccountsRepository(
          initialState: AccountsState(
            accounts: [account],
            currentKey: account.key,
          ),
        );
        final container = ProviderContainer(
          overrides: [
            accountsRepositoryProvider.overrideWith((ref) => repository),
          ],
        );
        addTearDown(container.dispose);
        container.read(appSessionProvider);
        await _settleProviderLoads();
        await container
            .read(appSessionProvider.notifier)
            .refreshCurrentUser(ignoreErrors: false);
        final saved = repository.persisted.currentAccount!;
        expect(saved.instanceProfile.version, '26.11.3', reason: serverVersion);
        expect(saved.serverVersionOverride, '26.11.3');
        expect(repository.persisted.apiRoutingRejections, isEmpty);
        expect(
          container.read(memosApiProvider).effectiveServerVersion,
          '26.11.3',
        );
      }
    });

    test('a login refreshes a sibling account of the same family', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final fake = await server(() => '26.11.1');
      final sibling = stored(fake.url, '26.11.2', name: 'users/other');
      final repository = _FakeAccountsRepository(
        initialState: AccountsState(
          accounts: [sibling],
          currentKey: sibling.key,
        ),
      );
      final container = ProviderContainer(
        overrides: [
          accountsRepositoryProvider.overrideWith((ref) => repository),
        ],
      );
      addTearDown(container.dispose);
      container.read(appSessionProvider);
      await _settleProviderLoads();
      final added = await container
          .read(appSessionProvider.notifier)
          .connectAccount(
            baseUrl: fake.url,
            serverVersionOverride: null,
            beforePublish: (_, _) async => true,
            passwordCredentials: (
              username: 'demo',
              password: 'synthetic-password',
            ),
          );
      expect(
        added,
        isTrue,
        reason: '${container.read(appSessionProvider).error}',
      );
      final accounts = repository.persisted.accounts;
      expect(accounts, hasLength(2));
      for (final account in accounts) {
        expect(account.instanceProfile.version, '26.11.1', reason: account.key);
        expect(account.serverVersionOverride, '26.11.3', reason: account.key);
      }
      expect(repository.persisted.apiRoutingRejections, isEmpty);
      expect(fake.filters, [null]);
      expect(fake.routes.where((r) => r.startsWith('DELETE')), isEmpty);
    });
  });
}
