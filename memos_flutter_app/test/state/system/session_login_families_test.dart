import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:memos_flutter_app/core/storage_read.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/repositories/accounts_repository.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/system/local_library_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

/// Phase 5a: login methods and platforms for the 0.31 / 26.x families,
/// observed at the HTTP boundary of a local fake server.

const _typedPat = 'memos_pat_fixture-typed';
const _issuedPat = 'fixture-issued-pat';
const _signInBearer = 'fixture-short-lived';
const _issuedPatId = '13b4ef8d-204d-4aa9-a01a-2081d1d3a654';
const _user = {'name': 'users/demo', 'username': 'demo'};
const _credentials = (username: 'demo', password: 'synthetic-password');

class _MemoryAccountsRepository extends AccountsRepository {
  _MemoryAccountsRepository() : super(const FlutterSecureStorage());

  AccountsState persisted = const AccountsState(accounts: [], currentKey: null);
  int writeAttempts = 0;

  @override
  Future<StorageReadResult<AccountsState>> readWithStatus() async =>
      StorageReadResult.success(persisted);

  @override
  Future<AccountsState> read() async => persisted;

  @override
  Future<AccountsState?> update(
    AccountsState? Function(AccountsState?) transform,
  ) async {
    final next = transform(persisted);
    if (next != null && !identical(next, persisted)) await write(next);
    return next;
  }

  @override
  Future<void> write(AccountsState state) async {
    writeAttempts += 1;
    persisted = state;
  }
}

/// A fake Memos server of one release. Calendar releases (26.x) serve
/// `/api/...` and answer `/api/v1/...` with 410; 0.x releases serve
/// `/api/v1/...` only (upstream-facts.md §5, §11, §12).
class _FamilyServer {
  _FamilyServer(this._server, this.version);

  final HttpServer _server;
  final String version;
  final requests = <(String, String?)>[];
  bool invalidMemoPage = false;

  /// The server does not disclose its version to anonymous callers.
  bool hideVersion = false;

  /// What a calendar release reports as `accessTokenExpireTime` at sign-in;
  /// null leaves the field out.
  String? signInBearerExpiry = '2099-01-01T00:00:00Z';

  /// The server refuses the sign-in bearer when the app asks for a PAT.
  bool refusesSignInBearer = false;

  bool get calendar => !version.startsWith('0.');
  String get prefix => calendar ? '/api' : '/api/v1';
  Uri get url => Uri.parse('http://127.0.0.1:${_server.port}');
  String get patCollection => '$prefix/users/demo/personalAccessTokens';

  List<String> get routes => [for (final (route, _) in requests) route];

  /// Anonymous discovery as each family answers it.
  List<String> get discoveryRoutes => [
    'GET /api/instance/profile',
    if (!calendar) 'GET /api/v1/instance/profile',
  ];

  Iterable<String> get tokenWrites => routes.where(
    (route) =>
        route.contains('/personalAccessTokens') &&
        (route.startsWith('POST ') || route.startsWith('DELETE ')),
  );

  static Future<_FamilyServer> start(String version) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final fixture = _FamilyServer(server, version);
    server.listen(fixture._handle);
    return fixture;
  }

  Future<void> _handle(HttpRequest request) async {
    final route = '${request.method} ${request.uri.path}';
    final auth = request.headers.value(HttpHeaders.authorizationHeader);
    requests.add((route, auth));
    final body = await utf8.decoder.bind(request).join();
    final response = request.response;
    response.headers.contentType = ContentType.json;
    final authenticated =
        auth == 'Bearer $_typedPat' || auth == 'Bearer $_issuedPat';
    Object? data;
    var status = HttpStatus.ok;
    if (route == 'GET $prefix/instance/profile' && hideVersion) {
      status = HttpStatus.notFound;
    } else if (route == 'GET $prefix/instance/profile') {
      data = {'version': version, if (calendar) 'aiFeatures': <String>[]};
    } else if (route == 'POST $prefix/auth/signin' && auth == null) {
      final sent = jsonDecode(body)['passwordCredentials'];
      if (sent is Map &&
          sent['username'] == _credentials.username &&
          sent['password'] == _credentials.password) {
        data = {
          'user': _user,
          'accessToken': _signInBearer,
          if (calendar && signInBearerExpiry != null)
            'accessTokenExpireTime': signInBearerExpiry,
        };
      } else {
        status = HttpStatus.unauthorized;
      }
    } else if (route == 'POST $patCollection' && refusesSignInBearer) {
      status = HttpStatus.unauthorized;
    } else if (route == 'POST $patCollection' &&
        auth == 'Bearer $_signInBearer') {
      data = {
        'token': _issuedPat,
        'personalAccessToken': {
          'name': 'users/demo/personalAccessTokens/$_issuedPatId',
        },
      };
    } else if (route == 'DELETE $patCollection/$_issuedPatId') {
      data = <String, Object?>{};
    } else if (route == 'GET $prefix/auth/me') {
      if (authenticated) {
        data = {'user': _user};
      } else {
        status = HttpStatus.unauthorized;
      }
    } else if (route == 'GET $prefix/memos') {
      if (authenticated) {
        data = {
          // Not an array of memo objects: every verified family refuses it.
          'memos': invalidMemoPage
              ? [
                  {'name': 'memos/one'},
                  17,
                ]
              : <Object>[],
        };
      } else {
        status = HttpStatus.unauthorized;
      }
    } else {
      status = calendar && request.uri.path.startsWith('/api/v1/')
          ? HttpStatus.gone
          : HttpStatus.notFound;
    }
    response.statusCode = status;
    response.write(jsonEncode(data ?? {'message': 'fixture: $status'}));
    await response.close();
  }
}

class _Session {
  _Session(this.repository);

  final _MemoryAccountsRepository repository;

  Future<ProviderContainer> open() async {
    final container = ProviderContainer(
      overrides: [
        accountsRepositoryProvider.overrideWith((ref) => repository),
        currentLocalLibraryProvider.overrideWith((ref) => null),
      ],
    );
    addTearDown(container.dispose);
    container.read(appSessionProvider);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    return container;
  }
}

void _allowLoopbackHttp() {
  final previous = HttpOverrides.current;
  HttpOverrides.global = null;
  addTearDown(() => HttpOverrides.global = previous);
}

/// The value saved as `serverVersionOverride`: the route family.
String _familyOf(String version) => parseMemoApiVersion(version)!.versionString;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() => debugDefaultTargetPlatformOverride = null);

  const newFamilies = ['0.31.0', '26.10.0', '26.11.1', '26.11.3', '26.12.0'];
  const everyPlatform = [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.windows,
    TargetPlatform.macOS,
    TargetPlatform.linux,
  ];

  for (final version in newFamilies) {
    final calendar = !version.startsWith('0.');
    for (final platform in everyPlatform) {
      test('$version on ${platform.name}: PAT login is verified, kept as typed '
          'and is restored after a restart', () async {
        debugDefaultTargetPlatformOverride = platform;
        _allowLoopbackHttp();
        final server = await _FamilyServer.start(version);
        final session = _Session(_MemoryAccountsRepository());
        final container = await session.open();
        final resolved = <MemoApiVersion>[];
        final added = await container
            .read(appSessionProvider.notifier)
            .connectAccount(
              baseUrl: server.url,
              serverVersionOverride: null,
              personalAccessToken: _typedPat,
              onVersionResolved: resolved.add,
              beforePublish: (candidate, profile) async {
                // Verified before anything is published or stored.
                expect(session.repository.writeAttempts, 0);
                expect(profile.version, version);
                return true;
              },
            );
        expect(
          added,
          isTrue,
          reason: '${container.read(appSessionProvider).error}',
        );
        expect(resolved, [parseMemoApiVersion(version)]);
        expect(server.requests, [
          for (final route in server.discoveryRoutes) (route, null),
          ('GET ${server.prefix}/auth/me', 'Bearer $_typedPat'),
          ('GET ${server.prefix}/memos', 'Bearer $_typedPat'),
        ]);
        final account = session.repository.persisted.currentAccount!;
        expect(account.personalAccessToken, _typedPat);
        expect(account.user.name, 'users/demo');
        expect(account.instanceProfile.version, version);
        expect(account.serverVersionOverride, _familyOf(version));

        // A restart on the same platform keeps the route and the guards.
        final reopened = await session.open();
        expect(reopened.read(memosApiProvider).effectiveServerVersion, version);
        await reopened
            .read(appSessionProvider.notifier)
            .refreshCurrentUser(ignoreErrors: false);
        // Saved Views (phase 4b) and text memos are written on a calendar
        // server like on every other family.
        expect(reopened.read(serverViewsReadOnlyProvider), isFalse);
        expect(
          parseMemoApiVersion(
            account.instanceProfile.version,
          )?.isCalendarTextPilot,
          calendar,
        );
        // The queue records field intents like 0.30, except on 0.31 off
        // Android, where the guarded rules confirm a queued location.
        expect(
          keepsGuardedMemoQueueRules(account.instanceProfile.version),
          !calendar && platform != TargetPlatform.android,
        );
        expect(server.tokenWrites, isEmpty);
      });
    }

    for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
      test('$version on ${platform.name}: password login issues its own PAT '
          'and is verified', () async {
        debugDefaultTargetPlatformOverride = platform;
        _allowLoopbackHttp();
        final server = await _FamilyServer.start(version);
        final session = _Session(_MemoryAccountsRepository());
        final container = await session.open();
        final added = await container
            .read(appSessionProvider.notifier)
            .connectAccount(
              baseUrl: server.url,
              serverVersionOverride: null,
              passwordCredentials: _credentials,
              beforePublish: (_, _) async => true,
            );
        expect(
          added,
          isTrue,
          reason: '${container.read(appSessionProvider).error}',
        );
        expect(server.requests, [
          for (final route in server.discoveryRoutes) (route, null),
          ('POST ${server.prefix}/auth/signin', null),
          ('POST ${server.patCollection}', 'Bearer $_signInBearer'),
          ('GET ${server.prefix}/auth/me', 'Bearer $_issuedPat'),
          ('GET ${server.prefix}/memos', 'Bearer $_issuedPat'),
        ]);
        final account = session.repository.persisted.currentAccount!;
        expect(account.personalAccessToken, _issuedPat);
        expect(account.instanceProfile.version, version);
        expect(
          (await session.open()).read(serverViewsReadOnlyProvider),
          isFalse,
        );
      });
    }

    test('$version: a wrong PAT is refused and nothing is stored', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      _allowLoopbackHttp();
      final server = await _FamilyServer.start(version);
      final session = _Session(_MemoryAccountsRepository());
      final container = await session.open();
      var published = 0;
      final added = await container
          .read(appSessionProvider.notifier)
          .connectAccount(
            baseUrl: server.url,
            serverVersionOverride: null,
            personalAccessToken: 'memos_pat_wrong',
            beforePublish: (_, _) async {
              published++;
              return true;
            },
          );
      expect(added, isFalse);
      expect(published, 0);
      expect(
        container.read(appSessionProvider).error,
        isA<DioException>().having(
          (e) => e.response?.statusCode,
          'status',
          HttpStatus.unauthorized,
        ),
      );
      expect(server.requests, [
        for (final route in server.discoveryRoutes) (route, null),
        ('GET ${server.prefix}/auth/me', 'Bearer memos_pat_wrong'),
      ]);
      expect(session.repository.persisted.accounts, isEmpty);
      expect(session.repository.writeAttempts, 0);
    });

    for (final failure in ['invalid memo page', 'declined before publish']) {
      test('$version: a typed PAT is never revoked ($failure)', () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        _allowLoopbackHttp();
        final server = await _FamilyServer.start(version);
        server.invalidMemoPage = failure == 'invalid memo page';
        final session = _Session(_MemoryAccountsRepository());
        final container = await session.open();
        final added = await container
            .read(appSessionProvider.notifier)
            .connectAccount(
              baseUrl: server.url,
              serverVersionOverride: null,
              personalAccessToken: _typedPat,
              beforePublish: (_, _) async => false,
            );
        expect(added, isFalse);
        expect(session.repository.persisted.accounts, isEmpty);
        expect(server.routes, [
          ...server.discoveryRoutes,
          'GET ${server.prefix}/auth/me',
          'GET ${server.prefix}/memos',
        ]);
        expect(
          server.routes.where((route) => route.startsWith('DELETE ')),
          isEmpty,
        );
        expect(server.tokenWrites, isEmpty);
        expect(
          container.read(appSessionProvider).error,
          failure == 'invalid memo page' ? isA<FormatException>() : isNull,
        );
      });
    }

    for (final method in ['PAT', 'password']) {
      test('$version: a matching manual selection signs in with $method on a '
          'non-Android platform', () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        _allowLoopbackHttp();
        final server = await _FamilyServer.start(version);
        final session = _Session(_MemoryAccountsRepository());
        final container = await session.open();
        final added = await container
            .read(appSessionProvider.notifier)
            .connectAccount(
              baseUrl: server.url,
              serverVersionOverride: _familyOf(version),
              personalAccessToken: method == 'PAT' ? _typedPat : null,
              passwordCredentials: method == 'PAT' ? null : _credentials,
              beforePublish: (_, _) async => true,
            );
        expect(
          added,
          isTrue,
          reason: '${container.read(appSessionProvider).error}',
        );
        final account = session.repository.persisted.currentAccount!;
        expect(account.serverVersionOverride, _familyOf(version));
        // The exact reported release is kept for capability flags.
        expect(account.instanceProfile.version, version);
        expect(
          account.personalAccessToken,
          method == 'PAT' ? _typedPat : _issuedPat,
        );
        expect(
          (await session.open()).read(serverViewsReadOnlyProvider),
          isFalse,
        );
      });
    }

    for (final selected in [
      '0.29.0',
      '0.30.0',
      if (_familyOf(version) != '0.31.0') '0.31.0',
      if (_familyOf(version) != '26.10.0') '26.10.0',
      if (_familyOf(version) != '26.11.3') '26.11.3',
    ]) {
      for (final method in ['PAT', 'password']) {
        test('$version: a manual $selected selection is refused before any '
            'credential is sent ($method)', () async {
          debugDefaultTargetPlatformOverride = TargetPlatform.windows;
          _allowLoopbackHttp();
          final server = await _FamilyServer.start(version);
          final session = _Session(_MemoryAccountsRepository());
          final container = await session.open();
          var published = 0;
          final added = await container
              .read(appSessionProvider.notifier)
              .connectAccount(
                baseUrl: server.url,
                serverVersionOverride: selected,
                personalAccessToken: method == 'PAT' ? _typedPat : null,
                passwordCredentials: method == 'PAT' ? null : _credentials,
                beforePublish: (_, _) async {
                  published++;
                  return true;
                },
              );
          expect(added, isFalse);
          expect(published, 0);
          expect(session.repository.persisted.accounts, isEmpty);
          // Only anonymous discovery reached the server.
          expect(server.requests, [
            for (final route in server.discoveryRoutes) (route, null),
          ]);
          // Typed for a localized message; the established text is kept.
          final error = container.read(appSessionProvider).error;
          expect(
            error,
            isA<MemoServerVersionMismatchException>()
                .having((e) => e.reportedVersion, 'reported', version)
                .having(
                  (e) => e.detected,
                  'detected',
                  parseMemoApiVersion(version),
                )
                .having(
                  (e) => e.selected,
                  'selected',
                  parseMemoApiVersion(selected),
                ),
          );
          expect(
            (error as FormatException).message,
            'Server reports ${_familyOf(version)}, not $selected.',
          );
        });
      }
    }
  }

  // The server, not the device clock, decides whether the sign-in bearer is
  // still valid: a device clock that runs ahead must not refuse a login.
  for (final version in ['0.30.0', '0.31.0', '26.10.0', '26.11.1', '26.11.3']) {
    final calendar = !version.startsWith('0.');
    for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
      for (final (label, expiry) in [
        (
          'a sign-in bearer the device clock calls expired',
          '2000-01-01T00:00:00Z',
        ),
        ('a sign-in bearer without an expiry', null),
      ]) {
        test('$version on ${platform.name}: password login with $label signs '
            'in', () async {
          debugDefaultTargetPlatformOverride = platform;
          _allowLoopbackHttp();
          final server = await _FamilyServer.start(version)
            ..signInBearerExpiry = expiry;
          final session = _Session(_MemoryAccountsRepository());
          final container = await session.open();
          final added = await container
              .read(appSessionProvider.notifier)
              .connectAccount(
                baseUrl: server.url,
                serverVersionOverride: null,
                passwordCredentials: _credentials,
                beforePublish: (_, _) async => true,
              );
          expect(
            added,
            isTrue,
            reason: '${container.read(appSessionProvider).error}',
          );
          expect(server.requests, [
            for (final route in server.discoveryRoutes) (route, null),
            ('POST ${server.prefix}/auth/signin', null),
            ('POST ${server.patCollection}', 'Bearer $_signInBearer'),
            ('GET ${server.prefix}/auth/me', 'Bearer $_issuedPat'),
            ('GET ${server.prefix}/memos', 'Bearer $_issuedPat'),
          ]);
          expect(
            session.repository.persisted.currentAccount?.personalAccessToken,
            _issuedPat,
          );
        });
      }

      test('$version on ${platform.name}: a sign-in bearer the server refuses '
          'issues and stores nothing', () async {
        debugDefaultTargetPlatformOverride = platform;
        _allowLoopbackHttp();
        final server = await _FamilyServer.start(version)
          ..signInBearerExpiry = calendar ? '2000-01-01T00:00:00Z' : null
          ..refusesSignInBearer = true;
        final session = _Session(_MemoryAccountsRepository());
        final container = await session.open();
        final added = await container
            .read(appSessionProvider.notifier)
            .connectAccount(
              baseUrl: server.url,
              serverVersionOverride: null,
              passwordCredentials: _credentials,
              beforePublish: (_, _) async => true,
            );
        expect(added, isFalse);
        expect(server.requests, [
          for (final route in server.discoveryRoutes) (route, null),
          ('POST ${server.prefix}/auth/signin', null),
          ('POST ${server.patCollection}', 'Bearer $_signInBearer'),
        ]);
        expect(session.repository.persisted.accounts, isEmpty);
        expect(session.repository.writeAttempts, 0);
        expect(
          '${container.read(appSessionProvider).error}',
          isNot(contains(_signInBearer)),
        );
      });
    }
  }

  // Families this change must not alter: the same requests as before it.
  for (final (version, identity, verifiesMemoPage) in [
    ('0.29.0', 'GET /api/v1/auth/me', false),
    ('0.30.0', 'GET /api/v1/auth/me', true),
  ]) {
    for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
      for (final selected in [null, version]) {
        test('$version on ${platform.name} is unchanged: PAT login '
            '(${selected == null ? 'Auto' : 'manual'})', () async {
          debugDefaultTargetPlatformOverride = platform;
          _allowLoopbackHttp();
          final server = await _FamilyServer.start(version);
          final session = _Session(_MemoryAccountsRepository());
          final container = await session.open();
          final added = await container
              .read(appSessionProvider.notifier)
              .connectAccount(
                baseUrl: server.url,
                serverVersionOverride: selected,
                personalAccessToken: _typedPat,
                beforePublish: (_, _) async => true,
              );
          expect(
            added,
            isTrue,
            reason: '${container.read(appSessionProvider).error}',
          );
          expect(server.requests, [
            ('GET /api/instance/profile', null),
            ('GET /api/v1/instance/profile', null),
            (identity, 'Bearer $_typedPat'),
            if (verifiesMemoPage) ('GET /api/v1/memos', 'Bearer $_typedPat'),
          ]);
          final account = session.repository.persisted.currentAccount!;
          expect(account.serverVersionOverride, version);
          expect(account.personalAccessToken, _typedPat);
          final reopened = await session.open();
          expect(reopened.read(serverViewsReadOnlyProvider), isFalse);
          expect(keepsGuardedMemoQueueRules(version), isFalse);
        });
      }
    }

    test('$version is unchanged: a mismatching manual selection is refused '
        'before authentication', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      _allowLoopbackHttp();
      final server = await _FamilyServer.start(version);
      final session = _Session(_MemoryAccountsRepository());
      final container = await session.open();
      final added = await container
          .read(appSessionProvider.notifier)
          .connectAccount(
            baseUrl: server.url,
            serverVersionOverride: '0.28.0',
            personalAccessToken: _typedPat,
            beforePublish: (_, _) async => true,
          );
      expect(added, isFalse);
      expect(server.requests, [
        ('GET /api/instance/profile', null),
        ('GET /api/v1/instance/profile', null),
      ]);
      expect(
        (container.read(appSessionProvider).error as FormatException).message,
        'Server reports $version, not 0.28.0.',
      );
    });
  }

  test(
    'a manual 26.x selection cannot stand in for missing metadata',
    () async {
      // The server hides its version: no calendar family may be assumed.
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      _allowLoopbackHttp();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <(String, String?)>[];
      server.listen((request) async {
        requests.add((
          '${request.method} ${request.uri.path}',
          request.headers.value(HttpHeaders.authorizationHeader),
        ));
        await request.drain<void>();
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });
      for (final selected in ['26.10.0', '26.11.3', '0.31.0']) {
        requests.clear();
        final session = _Session(_MemoryAccountsRepository());
        final container = await session.open();
        final added = await container
            .read(appSessionProvider.notifier)
            .connectAccount(
              baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
              serverVersionOverride: selected,
              personalAccessToken: _typedPat,
              beforePublish: (_, _) async => true,
            );
        expect(added, isFalse, reason: selected);
        expect(
          container.read(appSessionProvider).error,
          isA<FormatException>(),
        );
        expect(session.repository.persisted.accounts, isEmpty);
        expect(requests.map((r) => r.$2), everyElement(isNull));
      }
    },
  );

  // The notice for a release newer than every verified one is asked as soon
  // as anonymous discovery names the version: before any credential leaves.
  for (final usePat in [true, false]) {
    final credential = usePat ? 'PAT' : 'password';
    for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
      test('26.12.0 on ${platform.name}: declining the unverified-version '
          'notice sends no credential ($credential)', () async {
        debugDefaultTargetPlatformOverride = platform;
        _allowLoopbackHttp();
        final server = await _FamilyServer.start('26.12.0');
        final session = _Session(_MemoryAccountsRepository());
        final container = await session.open();
        final asked = <String>[];
        final added = await container
            .read(appSessionProvider.notifier)
            .connectAccount(
              baseUrl: server.url,
              serverVersionOverride: null,
              personalAccessToken: usePat ? _typedPat : null,
              passwordCredentials: usePat ? null : _credentials,
              confirmUnverifiedVersion: (reported) async {
                asked.add(reported);
                return false;
              },
              beforePublish: (_, _) async =>
                  fail('a declined attempt reached validation'),
            );
        expect(added, isFalse);
        expect(asked, ['26.12.0']);
        // Only the anonymous profile fetch: nothing to clean up.
        expect(server.requests, [('GET /api/instance/profile', null)]);
        expect(session.repository.writeAttempts, 0);
        expect(session.repository.persisted.accounts, isEmpty);
        expect(session.repository.persisted.apiRoutingRejections, isEmpty);
        final state = container.read(appSessionProvider);
        expect(state.hasError, isFalse);
        expect(state.isLoading, isFalse);
        expect(state.valueOrNull?.accounts, isEmpty);
      });

      test('26.12.0 on ${platform.name}: the notice is answered before the '
          'first credentialed request ($credential)', () async {
        debugDefaultTargetPlatformOverride = platform;
        _allowLoopbackHttp();
        final server = await _FamilyServer.start('26.12.0');
        final session = _Session(_MemoryAccountsRepository());
        final container = await session.open();
        var asked = 0;
        final added = await container
            .read(appSessionProvider.notifier)
            .connectAccount(
              baseUrl: server.url,
              serverVersionOverride: usePat ? '26.11.3' : null,
              personalAccessToken: usePat ? _typedPat : null,
              passwordCredentials: usePat ? null : _credentials,
              confirmUnverifiedVersion: (reported) async {
                asked += 1;
                expect(reported, '26.12.0');
                expect(server.requests, [('GET /api/instance/profile', null)]);
                // The person may take any time to answer.
                await Future<void>.delayed(const Duration(milliseconds: 20));
                expect(server.requests, hasLength(1));
                return true;
              },
              beforePublish: (_, _) async => true,
            );
        expect(
          added,
          isTrue,
          reason: '${container.read(appSessionProvider).error}',
        );
        expect(asked, 1);
        expect(server.routes, [
          'GET /api/instance/profile',
          if (!usePat) ...[
            'POST /api/auth/signin',
            'POST ${server.patCollection}',
          ],
          'GET /api/auth/me',
          'GET /api/memos',
        ]);
        expect(
          server.tokenWrites.where((r) => r.startsWith('DELETE ')),
          isEmpty,
        );
      });
    }
  }

  for (final version in ['26.11.3', '26.10.0', '0.31.0', '0.30.0', '0.29.0']) {
    test('$version: a verified release asks nothing', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      _allowLoopbackHttp();
      final server = await _FamilyServer.start(version);
      final session = _Session(_MemoryAccountsRepository());
      final container = await session.open();
      final added = await container
          .read(appSessionProvider.notifier)
          .connectAccount(
            baseUrl: server.url,
            serverVersionOverride: null,
            personalAccessToken: _typedPat,
            confirmUnverifiedVersion: (reported) async =>
                fail('asked about verified $reported'),
            beforePublish: (_, _) async => true,
          );
      expect(
        added,
        isTrue,
        reason: '${container.read(appSessionProvider).error}',
      );
    });
  }

  // Automatic detection for a PAT: the family comes from anonymous discovery;
  // the fallback only stands in when the server discloses no version.
  for (final version in ['26.11.3', '26.10.0', '0.31.0', '0.30.0', '0.29.0']) {
    test('$version: a PAT with automatic detection ignores the fallback '
        'and records no routing rejection', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      _allowLoopbackHttp();
      final server = await _FamilyServer.start(version);
      final session = _Session(_MemoryAccountsRepository());
      final container = await session.open();
      final resolved = <MemoApiVersion>[];
      final added = await container
          .read(appSessionProvider.notifier)
          .connectAccount(
            baseUrl: server.url,
            serverVersionOverride: null,
            undetectedVersionFallback: '0.29.0',
            personalAccessToken: _typedPat,
            onVersionResolved: resolved.add,
            beforePublish: (_, _) async {
              expect(session.repository.writeAttempts, 0);
              return true;
            },
          );
      expect(
        added,
        isTrue,
        reason: '${container.read(appSessionProvider).error}',
      );
      expect(resolved, [parseMemoApiVersion(version)]);
      final account = session.repository.persisted.currentAccount!;
      expect(account.serverVersionOverride, _familyOf(version));
      expect(account.instanceProfile.version, version);
      expect(session.repository.persisted.apiRoutingRejections, isEmpty);
      expect(session.repository.writeAttempts, 1, reason: 'the account only');
    });
  }

  test('a contradicted manual choice leaves a routing rejection that the '
      'next automatic attempt clears on its own', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    _allowLoopbackHttp();
    final server = await _FamilyServer.start('26.11.3');
    final session = _Session(_MemoryAccountsRepository());
    final container = await session.open();
    final controller = container.read(appSessionProvider.notifier);
    // The existing rule: a selection that fresh discovery contradicts is
    // recorded for the endpoint before anything else happens.
    expect(
      await controller.connectAccount(
        baseUrl: server.url,
        serverVersionOverride: '0.29.0',
        personalAccessToken: _typedPat,
        beforePublish: (_, _) async => fail('reached validation'),
      ),
      isFalse,
    );
    expect(
      container.read(appSessionProvider).error,
      isA<MemoServerVersionMismatchException>(),
    );
    expect(session.repository.persisted.apiRoutingRejections, hasLength(1));
    expect(server.requests.map((r) => r.$2), everyElement(isNull));

    expect(
      await controller.connectAccount(
        baseUrl: server.url,
        serverVersionOverride: null,
        undetectedVersionFallback: '0.29.0',
        personalAccessToken: _typedPat,
        beforePublish: (_, _) async => true,
      ),
      isTrue,
      reason: '${container.read(appSessionProvider).error}',
    );
    expect(session.repository.persisted.apiRoutingRejections, isEmpty);
    expect(
      session.repository.persisted.currentAccount?.serverVersionOverride,
      '26.11.3',
    );
    expect(container.read(currentAccountApiRoutingBlockedProvider), isFalse);
  });

  test('a server that discloses no version keeps the 0.29.0 PAT path under '
      'automatic detection', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    _allowLoopbackHttp();
    Future<(List<(String, String?)>, Account, bool)> signIn({
      required String? selected,
      required String? fallback,
    }) async {
      final server = await _FamilyServer.start('0.29.0')
        ..hideVersion = true;
      final session = _Session(_MemoryAccountsRepository());
      final container = await session.open();
      final added = await container
          .read(appSessionProvider.notifier)
          .connectAccount(
            baseUrl: server.url,
            serverVersionOverride: selected,
            undetectedVersionFallback: fallback,
            personalAccessToken: _typedPat,
            confirmUnverifiedVersion: (_) async => fail('nothing to ask'),
            beforePublish: (_, _) async => true,
          );
      expect(
        added,
        isTrue,
        reason: '${container.read(appSessionProvider).error}',
      );
      return (
        server.requests,
        session.repository.persisted.currentAccount!,
        session.repository.persisted.apiRoutingRejections.isEmpty,
      );
    }

    // What the PAT form did before: 0.29.0 preselected.
    final before = await signIn(selected: '0.29.0', fallback: null);
    final automatic = await signIn(selected: null, fallback: '0.29.0');
    expect(automatic.$1, before.$1, reason: 'the same requests in order');
    expect(automatic.$2.serverVersionOverride, '0.29.0');
    expect(automatic.$2.serverVersionOverride, before.$2.serverVersionOverride);
    expect(
      automatic.$2.instanceProfile.version,
      before.$2.instanceProfile.version,
    );
    expect(automatic.$3, isTrue);
    expect(before.$3, isTrue);
  });

  test('without a fallback an undisclosed version is still refused before '
      'any credential (password, automatic)', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    _allowLoopbackHttp();
    final server = await _FamilyServer.start('0.29.0')
      ..hideVersion = true;
    final session = _Session(_MemoryAccountsRepository());
    final container = await session.open();
    final added = await container
        .read(appSessionProvider.notifier)
        .connectAccount(
          baseUrl: server.url,
          serverVersionOverride: null,
          passwordCredentials: _credentials,
          beforePublish: (_, _) async => true,
        );
    expect(added, isFalse);
    expect(container.read(appSessionProvider).error, isA<FormatException>());
    expect(server.requests.map((r) => r.$2), everyElement(isNull));
    expect(server.routes.where((r) => r.startsWith('POST ')), isEmpty);
  });

  test('the fallback never stands in for a verified family', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    _allowLoopbackHttp();
    for (final fallback in ['26.11.3', '26.10.0', '0.31.0', '0.30.0']) {
      final server = await _FamilyServer.start(fallback)
        ..hideVersion = true;
      final session = _Session(_MemoryAccountsRepository());
      final container = await session.open();
      final added = await container
          .read(appSessionProvider.notifier)
          .connectAccount(
            baseUrl: server.url,
            serverVersionOverride: null,
            undetectedVersionFallback: fallback,
            personalAccessToken: _typedPat,
            beforePublish: (_, _) async => true,
          );
      expect(added, isFalse, reason: fallback);
      expect(server.requests.map((r) => r.$2), everyElement(isNull));
      expect(session.repository.persisted.accounts, isEmpty);
    }
  });
}
