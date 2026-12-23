import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:memos_flutter_app/core/url.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/data/repositories/accounts_repository.dart';
import 'package:memos_flutter_app/state/memos/login_provider.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/system/local_library_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

/// Phase 5b: desktop multi-window login safety.
///
/// A window is a provider container of its own; every window reads and
/// writes the same persisted account storage, as the main, settings and
/// quick-input windows of the desktop app do. All assertions that matter are
/// made at the HTTP boundary of a local fake server: which requests were
/// sent, and with which credentials.

const _typedPat = 'memos_pat_fixture-typed';
const _issuedPat = 'fixture-issued-pat';
const _signInBearer = 'fixture-short-lived';
const _issuedPatId = '13b4ef8d-204d-4aa9-a01a-2081d1d3a654';
const _user = {'name': 'users/demo', 'username': 'demo'};
const _credentials = (username: 'demo', password: 'synthetic-password');

typedef _Redirect = ({int status, Uri location});

/// One window's handle on the shared storage. Faults are per window: another
/// window's storage keeps working.
class _WindowStorage extends FlutterSecureStorage {
  _WindowStorage(this._shared);

  final Map<String, String> _shared;
  int failingWrites = 0;

  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => _shared[key];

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
    if (failingWrites > 0) {
      failingWrites -= 1;
      throw StateError('fixture: storage write failed');
    }
    if (value == null) {
      _shared.remove(key);
    } else {
      _shared[key] = value;
    }
  }
}

class _Window {
  _Window(this.container, this.storage);

  final ProviderContainer container;
  final _WindowStorage storage;

  AppSessionController get session =>
      container.read(appSessionProvider.notifier);
  Object? get error => container.read(appSessionProvider).error;
  Account? get current =>
      container.read(appSessionProvider).valueOrNull?.currentAccount;
  bool get blocked => container.read(currentAccountApiRoutingBlockedProvider);
}

/// The persisted storage every window of one test shares.
class _Desktop {
  final _shared = <String, String>{};

  /// A handle that is not a window: used to read what is stored, and to
  /// commit what another window's finished login would have stored.
  late final AccountsRepository stored = AccountsRepository(
    _WindowStorage(_shared),
  );

  /// Everything the shared storage holds right now.
  Map<String, String> get raw => Map.of(_shared);

  Future<_Window> open() async {
    final storage = _WindowStorage(_shared);
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(storage),
        accountsRepositoryProvider.overrideWithValue(
          AccountsRepository(storage),
        ),
        currentLocalLibraryProvider.overrideWith((ref) => null),
      ],
    );
    addTearDown(container.dispose);
    container.read(appSessionProvider);
    await container.read(appSessionProvider.notifier).reloadFromStorage();
    return _Window(container, storage);
  }

  /// What the desktop window bridge does today: the window that committed a
  /// routing decision bumps [sessionApiRoutingCommitProvider]
  /// (desktop_settings_window_app.dart) and the receiving window answers
  /// `desktop.main.reloadWorkspace` with a reload from storage
  /// (desktop_window_manager.dart).
  void bridge(_Window from, _Window to) {
    from.container.listen<int>(
      sessionApiRoutingCommitProvider,
      (_, _) => unawaited(to.session.reloadFromStorage()),
    );
  }
}

/// Resolves every host name to this machine, so that one fake server can be
/// reached under a name and under the parent domain of that name.
class _LoopbackNames extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, _, _) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, uri.port);
}

/// A fake Memos server of one release under the `/memos` base path.
class _Server {
  _Server(this._http, this.version, this.host) : reported = version;

  final HttpServer _http;

  /// The name the app knows the server by.
  final String host;

  /// The host each request was addressed to.
  final hosts = <String>[];

  /// The release whose routes are served.
  final String version;

  /// What anonymous discovery reports; empty when the version is hidden.
  String reported;

  final requests = <(String, String?)>[];

  /// Memos and attachments the server holds, by resource name.
  final stored = <String, Map<String, Object?>>{};

  /// Every resource name the server ever stored.
  final created = <String>[];

  /// Runs after a request is recorded and before it is answered. A returned
  /// redirect is sent instead of the normal answer.
  Future<_Redirect?> Function(String route)? before;

  /// Answers every request with 503.
  bool unavailable = false;

  bool get calendar => !version.startsWith('0.');
  bool get statusIdentity => version == '0.23.0';
  String get prefix => calendar ? '/memos/api' : '/memos/api/v1';
  Uri get url => Uri.parse('http://$host:${_http.port}/memos');
  String get endpoint => url.toString();
  String get profile => 'GET $prefix/instance/profile';
  String get me =>
      statusIdentity ? 'POST $prefix/auth/status' : 'GET $prefix/auth/me';
  String get memos => 'GET $prefix/memos';
  String get signIn => 'POST $prefix/auth/signin';
  String get patCollection => '$prefix/users/demo/personalAccessTokens';
  String get issuePat => 'POST $patCollection';
  String get revokePat => 'DELETE $patCollection/$_issuedPatId';

  List<String> get routes => [for (final (route, _) in requests) route];

  /// Requests that carried a credential of any kind.
  List<(String, String?)> get credentialed => [
    for (final request in requests)
      if (request.$2 != null || request.$1.startsWith(signIn)) request,
  ];

  static Future<_Server> start(
    String version, {
    String host = '127.0.0.1',
  }) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    final server = _Server(http, version, host);
    http.listen(server._handle);
    return server;
  }

  /// The collection and, for one resource, its id.
  (String, String?)? _resource(HttpRequest request) {
    final path = request.uri.path;
    if (!path.startsWith('$prefix/')) return null;
    final parts = path.substring(prefix.length + 1).split('/');
    if (parts.length > 2 ||
        !const {'memos', 'attachments', 'resources'}.contains(parts.first)) {
      return null;
    }
    return (parts.first, parts.length == 2 ? parts.last : null);
  }

  Future<void> _handle(HttpRequest request) async {
    final redirected = request.uri.queryParameters.containsKey('redirected');
    final route = '${request.method} ${request.uri.path}';
    final auth =
        request.headers.value(HttpHeaders.authorizationHeader) ??
        request.headers.value(HttpHeaders.cookieHeader);
    requests.add((redirected ? '$route (redirected)' : route, auth));
    hosts.add(request.headers.host ?? '');
    final body = await utf8.decoder.bind(request).join();
    final response = request.response;
    final redirect = redirected ? null : await before?.call(route);
    if (redirect != null) {
      response.statusCode = redirect.status;
      response.headers.set(
        HttpHeaders.locationHeader,
        redirect.location.toString(),
      );
      await response.close();
      return;
    }
    if (unavailable) {
      response.statusCode = HttpStatus.serviceUnavailable;
      await response.close();
      return;
    }
    response.headers.contentType = ContentType.json;
    Object? data;
    var status = HttpStatus.ok;
    if (route == profile) {
      if (reported.isEmpty) {
        status = HttpStatus.notFound;
      } else {
        data = {'version': reported, if (calendar) 'aiFeatures': <String>[]};
      }
    } else if (route == signIn && auth == null) {
      data = {
        'user': _user,
        'accessToken': _signInBearer,
        if (calendar) 'accessTokenExpireTime': '2099-01-01T00:00:00Z',
      };
    } else if (route == issuePat && auth == 'Bearer $_signInBearer') {
      data = {
        'token': _issuedPat,
        'personalAccessToken': {
          'name': 'users/demo/personalAccessTokens/$_issuedPatId',
        },
      };
    } else if (route == revokePat) {
      data = <String, Object?>{};
    } else if ((route == me ||
            (redirected && route.endsWith('/auth/status'))) &&
        auth != null) {
      data = {'user': _user};
    } else if (route == memos && auth != null) {
      data = {'memos': <Object>[]};
    } else if (auth != null && _resource(request) != null) {
      // What the debug probe creates: one memo, on older releases also one
      // attachment.
      final (kind, id) = _resource(request)!;
      final fields = body.trim().startsWith('{')
          ? (jsonDecode(body) as Map).cast<String, Object?>()
          : const <String, Object?>{};
      if (request.method == 'POST' && id == null) {
        final query = request.uri.queryParameters;
        final name =
            '$kind/${query['memoId'] ?? query['attachmentId'] ?? 'fixture-${created.length}'}';
        created.add(name);
        data = stored[name] = {
          ...fields,
          'name': name,
          'creator': 'users/demo',
          'state': 'NORMAL',
        }..remove('content_bytes');
      } else if (stored['$kind/$id'] == null) {
        status = HttpStatus.notFound;
      } else if (request.method == 'DELETE') {
        stored.remove('$kind/$id');
        data = <String, Object?>{};
      } else {
        if (request.method == 'PATCH') stored['$kind/$id']!.addAll(fields);
        data = stored['$kind/$id'];
      }
    } else {
      status = calendar && request.uri.path.startsWith('/memos/api/v1/')
          ? HttpStatus.gone
          : HttpStatus.notFound;
    }
    response.statusCode = status;
    response.write(jsonEncode(data ?? {'message': 'fixture: $status'}));
    await response.close();
  }
}

/// Another origin on the same host: only the port differs.
class _OtherOrigin {
  _OtherOrigin(this._http);

  final HttpServer _http;
  final requests = <(String, String?)>[];

  Uri get url => Uri.parse('http://127.0.0.1:${_http.port}');

  static Future<_OtherOrigin> start() async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    final other = _OtherOrigin(http);
    http.listen((request) async {
      other.requests.add((
        '${request.method} ${request.uri.path}',
        request.headers.value(HttpHeaders.authorizationHeader) ??
            request.headers.value(HttpHeaders.cookieHeader),
      ));
      await request.drain<void>();
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({'user': _user, 'memos': <Object>[], 'token': 'stolen'}),
      );
      await request.response.close();
    });
    return other;
  }
}

Account _account(
  Uri url, {
  required String token,
  required String version,
  String user = 'demo',
}) => Account(
  key: '${canonicalBaseUrlString(sanitizeUserBaseUrl(url))}|users/$user',
  baseUrl: url,
  personalAccessToken: token,
  user: User(
    name: 'users/$user',
    username: user,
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
  serverVersionOverride: parseMemoApiVersion(version)!.versionString,
);

AccountsState _state(
  List<Account> accounts, {
  Map<String, ApiRoutingRejection> rejections = const {},
}) => AccountsState(
  accounts: accounts,
  currentKey: accounts.isEmpty ? null : accounts.first.key,
  apiRoutingRejections: rejections,
);

Future<bool> _eventually(
  FutureOr<bool> Function() condition, {
  Duration within = const Duration(seconds: 6),
}) async {
  final deadline = DateTime.now().add(within);
  while (true) {
    if (await condition()) return true;
    if (DateTime.now().isAfter(deadline)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
  });

  tearDown(() => debugDefaultTargetPlatformOverride = null);

  // Families whose login is verified (identity and memo page) before it is
  // stored. 0.30 and 0.31 serve `/api/v1`; the calendar releases `/api`.
  const verifiedFamilies = [
    '0.30.0',
    '0.31.0',
    '26.10.0',
    '26.11.1',
    '26.11.3',
  ];
  // Password sign-in that issues a persistent token of its own.
  const issuingFamilies = ['0.31.0', '26.10.0', '26.11.1', '26.11.3'];

  group('#2 a stale window adopts the latest shared state', () {
    for (final version in verifiedFamilies) {
      for (final recovered in [true, false]) {
        test(
          '$version: a profile check overtaken by another window '
          '${recovered ? 'drops its stale block' : 'takes the new account'}',
          () async {
            final server = await _Server.start(version);
            final desktop = _Desktop();
            final saved = _account(
              server.url,
              token: 'fixture-old',
              version: version,
            );
            await desktop.stored.update(
              (_) => _state(
                [saved],
                rejections: {
                  if (recovered)
                    server.endpoint: (revision: 'old', compatibleVersion: ''),
                },
              ),
            );
            final stale = await desktop.open();
            expect(stale.blocked, recovered);

            // While this window waits for discovery, another window finishes a
            // verified login for the same account and clears the rejection.
            final renewed = _account(
              server.url,
              token: 'fixture-new',
              version: version,
            );
            var overtaken = false;
            server.before = (route) async {
              if (!overtaken && route.endsWith('/instance/profile')) {
                overtaken = true;
                await desktop.stored.update((_) => _state([renewed]));
              }
              return null;
            };
            await expectLater(
              stale.session.detectCurrentAccountInstanceProfile(),
              throwsFormatException,
            );

            expect(stale.blocked, isFalse);
            expect(stale.current?.personalAccessToken, 'fixture-new');
            expect((await desktop.stored.read()).apiRoutingRejections, isEmpty);
            // The window routes with what is stored, not with what it remembers.
            await stale.container.read(memosApiProvider).getCurrentUser();
            expect(server.requests.last, (server.me, 'Bearer fixture-new'));
            expect(
              server.requests.where((r) => r.$2 == 'Bearer fixture-old'),
              isEmpty,
            );
          },
        );
      }

      test('$version: a login overtaken during discovery adopts the other '
          'window\'s account and sends no credential', () async {
        final server = await _Server.start(version);
        final desktop = _Desktop();
        await desktop.stored.update(
          (_) => _state([
            _account(server.url, token: 'fixture-old', version: version),
          ]),
        );
        final stale = await desktop.open();
        var overtaken = false;
        server.before = (route) async {
          if (!overtaken && route.endsWith('/instance/profile')) {
            overtaken = true;
            await desktop.stored.update(
              (_) => _state([
                _account(server.url, token: 'fixture-new', version: version),
              ]),
            );
          }
          return null;
        };

        expect(
          await stale.session.connectAccount(
            baseUrl: server.url,
            serverVersionOverride: null,
            personalAccessToken: _typedPat,
            beforePublish: (_, _) async => true,
          ),
          isFalse,
        );
        expect(
          stale.error.toString(),
          contains('Server routing changed during discovery'),
        );
        expect(server.credentialed, isEmpty);
        expect(stale.current?.personalAccessToken, 'fixture-new');
        expect(
          (await desktop.stored.read()).currentAccount?.personalAccessToken,
          'fixture-new',
        );
        await stale.container.read(memosApiProvider).getCurrentUser();
        expect(server.requests.last, (server.me, 'Bearer fixture-new'));
      });
    }

    for (final scenario in ['account removed', 'rejection cleared']) {
      test('a login is decided by the stored state, not by what the window '
          'remembers: $scenario', () async {
        // A 0.23 server that discloses no version: a manual selection is
        // admitted unless the endpoint is known to need a verified login.
        final server = await _Server.start('0.23.0')
          ..reported = '';
        final desktop = _Desktop();
        final removed = scenario == 'account removed';
        await desktop.stored.update(
          (_) => _state(
            [
              if (removed)
                _account(server.url, token: 'fixture-old', version: '0.31.0'),
            ],
            rejections: {
              if (!removed)
                server.endpoint: (revision: 'old', compatibleVersion: ''),
            },
          ),
        );
        final stale = await desktop.open();
        // Another window removes the account, or stores a verified 0.23 login
        // that clears the rejection. This window is not told.
        await desktop.stored.update(
          (_) => _state([
            if (!removed)
              _account(
                server.url,
                token: 'fixture-other',
                version: '0.23.0',
                user: 'other',
              ),
          ]),
        );
        // What a window that has just read storage does.
        final fresh = await desktop.open();
        Future<bool> login(_Window window) => window.session.connectAccount(
          baseUrl: server.url,
          serverVersionOverride: '0.23.0',
          personalAccessToken: _typedPat,
          beforePublish: (_, _) async => false,
        );
        await login(fresh);
        expect(fresh.error, isNull);
        final expected = [...server.requests];
        expect(expected.last, (server.me, 'Bearer $_typedPat'));
        server.requests.clear();

        await login(stale);
        expect(stale.error, isNull);
        expect(server.requests, expected);
      });
    }
  });

  group('#3a a rejection binds the other windows', () {
    for (final version in issuingFamilies) {
      test('$version: a rejection whose write failed is stored without '
          'further action and stops the other window\'s login', () async {
        final server = await _Server.start(version);
        final desktop = _Desktop();
        final deciding = await desktop.open();
        final signingIn = await desktop.open();
        var decided = false;
        server.before = (route) async {
          if (route == server.signIn && !decided) {
            decided = true;
            // The other window now finds the deployment replaced by a release
            // it cannot route, and its storage write fails once.
            server.reported = '25.0.0';
            deciding.storage.failingWrites = 1;
            expect(
              await deciding.session.connectAccount(
                baseUrl: server.url,
                serverVersionOverride: null,
                personalAccessToken: _typedPat,
                beforePublish: (_, _) async => true,
              ),
              isFalse,
            );
            expect(deciding.storage.failingWrites, 0);
            // Storage works again; nobody touches the deciding window.
            await _eventually(
              () async => (await desktop.stored.read()).apiRoutingRejections
                  .containsKey(server.endpoint),
            );
          }
          return null;
        };

        expect(
          await signingIn.session.connectAccount(
            baseUrl: server.url,
            serverVersionOverride: null,
            passwordCredentials: _credentials,
            beforePublish: (_, _) async => true,
          ),
          isFalse,
        );
        expect(
          (await desktop.stored.read()).apiRoutingRejections,
          contains(server.endpoint),
        );
        // The short-lived bearer is not used once the rejection is shared.
        expect(server.routes, isNot(contains(server.issuePat)));
        expect(
          server.requests.where((r) => r.$2 == 'Bearer $_signInBearer'),
          isEmpty,
        );
        expect((await desktop.stored.read()).accounts, isEmpty);
      });
    }

    for (final version in verifiedFamilies) {
      test('$version: a rejection whose write failed reaches a window that '
          'holds the saved account', () async {
        final server = await _Server.start(version);
        final desktop = _Desktop();
        final saved = _account(
          server.url,
          token: 'fixture-saved',
          version: version,
        );
        await desktop.stored.update((_) => _state([saved]));
        final deciding = await desktop.open();
        final other = await desktop.open();
        desktop.bridge(deciding, other);
        expect(other.blocked, isFalse);

        server.reported = '25.0.0';
        deciding.storage.failingWrites = 1;
        expect(
          await deciding.session.connectAccount(
            baseUrl: server.url,
            serverVersionOverride: null,
            personalAccessToken: _typedPat,
            beforePublish: (_, _) async => true,
          ),
          isFalse,
        );
        expect(deciding.blocked, isTrue);

        expect(
          await _eventually(() => other.blocked),
          isTrue,
          reason: 'the rejection never left the deciding window',
        );
        expect(
          (await desktop.stored.read()).apiRoutingRejections,
          contains(server.endpoint),
        );
        expect(
          () => other.container.read(memosApiProvider),
          throwsFormatException,
        );
        expect(server.credentialed, isEmpty);
      });

      test('$version: a rejection that was never stored does not override a '
          'newer decision of another window', () async {
        final server = await _Server.start(version);
        final desktop = _Desktop();
        await desktop.stored.update(
          (_) => _state([
            _account(server.url, token: 'fixture-saved', version: version),
          ]),
        );
        final deciding = await desktop.open();
        server.reported = '25.0.0';
        deciding.storage.failingWrites = 1 << 20;
        expect(
          await deciding.session.connectAccount(
            baseUrl: server.url,
            serverVersionOverride: null,
            personalAccessToken: _typedPat,
            beforePublish: (_, _) async => true,
          ),
          isFalse,
        );
        expect(deciding.blocked, isTrue);

        // The deployment is back; another window verifies and stores a login.
        server.reported = version;
        final other = await desktop.open();
        expect(
          await other.session.connectAccount(
            baseUrl: server.url,
            serverVersionOverride: null,
            personalAccessToken: 'fixture-renewed',
            beforePublish: (_, _) async => true,
          ),
          isTrue,
          reason: '${other.error}',
        );
        expect((await desktop.stored.read()).apiRoutingRejections, isEmpty);

        // Told by the bridge, the deciding window asks the server again,
        // follows the newer decision and never writes its superseded
        // rejection. None of this needs its own storage to accept writes.
        await deciding.session.reloadFromStorage();
        expect(await _eventually(() => !deciding.blocked), isTrue);
        expect(deciding.current?.personalAccessToken, 'fixture-renewed');
        deciding.storage.failingWrites = 0;
        await Future<void>.delayed(const Duration(milliseconds: 2500));
        expect((await desktop.stored.read()).apiRoutingRejections, isEmpty);
        expect(deciding.blocked, isFalse);
        expect(
          server.requests.where((r) => r.$2 == 'Bearer fixture-saved'),
          isEmpty,
        );
      });
    }

    // A rejection that is decided but not stored yet is evidence against
    // the server. An account write that has nothing to do with routing must
    // not lift it, whoever makes it.
    for (final version in ['0.30.0', '0.31.0', '26.11.3']) {
      for (final nowReports in [
        '25.0.0',
        version == '0.30.0' ? '0.31.0' : '0.30.0',
      ]) {
        for (final writer in ['the same window', 'another window']) {
          test('$version, now $nowReports: an unrelated account write by '
              '$writer does not lift a rejection that is not stored '
              'yet', () async {
            final server = await _Server.start(version);
            final desktop = _Desktop();
            await desktop.stored.update(
              (_) => _state([
                _account(server.url, token: 'fixture-saved', version: version),
              ]),
            );
            final deciding = await desktop.open();
            final other = await desktop.open();
            final sameWindow = writer == 'the same window';
            server.reported = nowReports;
            deciding.storage.failingWrites = sameWindow ? 1 : 1 << 20;
            await expectLater(
              deciding.session.detectCurrentAccountInstanceProfile(),
              throwsA(anything),
            );
            expect(deciding.blocked, isTrue);

            // A setting of the account is changed; routing is not.
            await (sameWindow ? deciding : other).session
                .setCurrentAccountUseLegacyApiOverride(true);
            if (!sameWindow) await deciding.session.reloadFromStorage();
            expect(deciding.current?.useLegacyApiOverride, isTrue);
            expect(deciding.blocked, isTrue);
            expect(
              () => deciding.container.read(memosApiProvider),
              throwsFormatException,
            );

            // Storage accepts writes again: the server is asked anew, the
            // rejection is decided against what is stored now, and stored.
            deciding.storage.failingWrites = 0;
            expect(
              await _eventually(
                () async => (await desktop.stored.read()).apiRoutingRejections
                    .containsKey(server.endpoint),
              ),
              isTrue,
              reason: 'the rejection was dropped instead of stored',
            );
            expect(deciding.blocked, isTrue);
            expect(
              () => deciding.container.read(memosApiProvider),
              throwsFormatException,
            );
            expect(
              server.credentialed,
              isEmpty,
              reason: 'no request may carry the saved token',
            );
          });
        }
      }

      test('$version: while storage keeps refusing writes the window stays '
          'blocked, stays usable and does not flood the server', () async {
        final server = await _Server.start(version);
        final desktop = _Desktop();
        await desktop.stored.update(
          (_) => _state([
            _account(server.url, token: 'fixture-saved', version: version),
          ]),
        );
        final deciding = await desktop.open();
        final other = await desktop.open();
        server.reported = '25.0.0';
        deciding.storage.failingWrites = 1 << 20;
        await expectLater(
          deciding.session.detectCurrentAccountInstanceProfile(),
          throwsA(anything),
        );
        await other.session.setCurrentAccountUseLegacyApiOverride(true);
        await deciding.session.reloadFromStorage();
        server.requests.clear();

        await Future<void>.delayed(const Duration(milliseconds: 3500));
        expect(deciding.blocked, isTrue);
        expect((await desktop.stored.read()).apiRoutingRejections, isEmpty);
        // Reads still work, and so does everything that needs no write.
        await deciding.session.reloadFromStorage();
        expect(deciding.current?.useLegacyApiOverride, isTrue);
        expect(server.credentialed, isEmpty);
        // Anonymous discovery only, at a growing interval.
        expect(server.requests.length, lessThanOrEqualTo(6));

        deciding.storage.failingWrites = 0;
        expect(
          await _eventually(
            () async => (await desktop.stored.read()).apiRoutingRejections
                .containsKey(server.endpoint),
            within: const Duration(seconds: 10),
          ),
          isTrue,
        );
        expect(deciding.blocked, isTrue);
        expect(server.credentialed, isEmpty);
      });

      // Two endpoints wait to be decided anew. The first one's server cannot
      // be asked; the second one is settled all the same.
      for (final stillConflicting in [true, false]) {
        test(
          '$version: an endpoint whose server cannot be asked does not '
          'hold up another one that '
          '${stillConflicting ? 'is still rejected' : 'gives way'}',
          () async {
            final first = await _Server.start(version);
            final second = await _Server.start(version);
            final desktop = _Desktop();
            final one = _account(
              first.url,
              token: 'fixture-one',
              version: version,
            );
            final two = _account(
              second.url,
              token: 'fixture-two',
              version: version,
            );
            await desktop.stored.update((_) => _state([one, two]));
            final deciding = await desktop.open();
            first.reported = '25.0.0';
            second.reported = '25.0.0';
            deciding.storage.failingWrites = 1;
            await expectLater(
              deciding.session.detectCurrentAccountInstanceProfile(),
              throwsA(anything),
            );
            await deciding.session.switchAccount(two.key);
            deciding.storage.failingWrites = 1 << 20;
            await expectLater(
              deciding.session.detectCurrentAccountInstanceProfile(),
              throwsA(anything),
            );
            expect(deciding.current?.key, two.key);
            expect(deciding.blocked, isTrue);
            expect((await desktop.stored.read()).apiRoutingRejections, isEmpty);

            // Another window changes a setting of both accounts, not routing.
            final other = await desktop.open();
            await other.session.setCurrentAccountUseLegacyApiOverride(true);
            await other.session.switchAccount(one.key);
            await other.session.setCurrentAccountUseLegacyApiOverride(true);
            await other.session.switchAccount(two.key);
            first.unavailable = true;
            if (!stillConflicting) second.reported = version;
            first.requests.clear();
            second.requests.clear();
            deciding.storage.failingWrites = 0;
            await deciding.session.reloadFromStorage();

            Future<Map<String, ApiRoutingRejection>> rejections() async =>
                (await desktop.stored.read()).apiRoutingRejections;
            expect(
              await _eventually(
                () async => stillConflicting
                    ? (await rejections()).containsKey(second.endpoint)
                    : !deciding.blocked,
                within: const Duration(seconds: 4),
              ),
              isTrue,
              reason: 'the second endpoint waited for the first',
            );
            expect(deciding.blocked, stillConflicting);
            expect(first.requests, isNotEmpty);
            expect(await rejections(), isNot(contains(first.endpoint)));

            // The first endpoint is still tried again, and settled in turn.
            first.unavailable = false;
            expect(
              await _eventually(
                () async => (await rejections()).containsKey(first.endpoint),
                within: const Duration(seconds: 12),
              ),
              isTrue,
            );
            expect(
              (await rejections()).containsKey(second.endpoint),
              stillConflicting,
            );
            expect(deciding.blocked, stillConflicting);
            expect(first.credentialed, isEmpty);
            expect(second.credentialed, isEmpty);
          },
        );
      }

      test('$version: deciding anew does not store a rejection while this '
          'window signs in', () async {
        final server = await _Server.start(version);
        final desktop = _Desktop();
        await desktop.stored.update(
          (_) => _state([
            _account(server.url, token: 'fixture-saved', version: version),
          ]),
        );
        final deciding = await desktop.open();
        final other = await desktop.open();
        server.reported = '25.0.0';
        deciding.storage.failingWrites = 1 << 20;
        await expectLater(
          deciding.session.detectCurrentAccountInstanceProfile(),
          throwsA(anything),
        );
        await other.session.setCurrentAccountUseLegacyApiOverride(true);

        // One more answer still names the unsupported release, and arrives
        // late; every other answer names the supported one again.
        server.reported = version;
        final asked = Completer<void>();
        final answer = Completer<void>();
        server.before = (route) async {
          if (route != server.profile || asked.isCompleted) return null;
          asked.complete();
          await answer.future;
          server.reported = '25.0.0';
          Timer.run(() => server.reported = version);
          return null;
        };
        deciding.storage.failingWrites = 0;
        await deciding.session.reloadFromStorage();
        await asked.future;
        expect(
          await deciding.session.connectAccount(
            baseUrl: server.url,
            serverVersionOverride: null,
            personalAccessToken: _typedPat,
            beforePublish: (_, _) async {
              answer.complete();
              await Future<void>.delayed(const Duration(milliseconds: 300));
              return true;
            },
          ),
          isTrue,
          reason: '${deciding.error}',
        );
        expect(deciding.blocked, isFalse);
        expect(deciding.current?.personalAccessToken, _typedPat);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect((await desktop.stored.read()).apiRoutingRejections, isEmpty);
        expect(
          server.requests.where((r) => r.$2 == 'Bearer fixture-saved'),
          isEmpty,
        );
      });
    }
  });

  group('every credentialed request is checked against the shared state', () {
    for (final version in verifiedFamilies) {
      test('$version: a check made before publishing stops at the first '
          'request after another window rejects the endpoint', () async {
        final server = await _Server.start(version);
        final desktop = _Desktop();
        final window = await desktop.open();
        var reject = false;
        server.before = (route) async {
          if (reject && route == server.me) {
            reject = false;
            await desktop.stored.update(
              (stored) => (stored ?? _state([])).withApiRoutingRejections({
                server.endpoint: (revision: 'other', compatibleVersion: ''),
              }),
            );
          }
          return null;
        };
        expect(
          await window.session.connectAccount(
            baseUrl: server.url,
            serverVersionOverride: null,
            personalAccessToken: _typedPat,
            // The login screen's diagnostic probe runs here with the
            // candidate's credentials, several requests in a row.
            beforePublish: (candidate, profile) async {
              final api = MemoApiFacade.authenticated(
                baseUrl: candidate.baseUrl,
                personalAccessToken: candidate.personalAccessToken,
                version: parseMemoApiVersion(version)!,
                serverVersion: profile.version,
              );
              server.requests.clear();
              reject = true;
              try {
                await api.getCurrentUser();
                await api.verifyLoginMemoPage();
                await api.verifyLoginMemoPage();
              } catch (_) {}
              return true;
            },
          ),
          isFalse,
        );
        // The request in flight when the rejection was stored is the last.
        expect(server.requests, [(server.me, 'Bearer $_typedPat')]);
        expect((await desktop.stored.read()).accounts, isEmpty);
      });
    }
  });

  group('#3b redirects', () {
    for (final version in ['0.23.0', ...verifiedFamilies]) {
      for (final step in ['identity', 'memo page']) {
        if (step == 'memo page' && version == '0.23.0') continue;
        test('$version: the token is never sent to another origin when the '
            '$step request is redirected', () async {
          final server = await _Server.start(version);
          final other = await _OtherOrigin.start();
          final desktop = _Desktop();
          final window = await desktop.open();
          final redirectedRoute = step == 'identity' ? server.me : server.memos;
          server.before = (route) async => route == redirectedRoute
              ? (
                  status: route.startsWith('POST ')
                      ? HttpStatus.seeOther
                      : HttpStatus.found,
                  location: other.url.resolve(route.split(' ').last),
                )
              : null;
          expect(
            await window.session.connectAccount(
              baseUrl: server.url,
              serverVersionOverride: version == '0.23.0' ? version : null,
              personalAccessToken: _typedPat,
              beforePublish: (_, _) async => true,
            ),
            isFalse,
          );
          expect(other.requests, isEmpty);
          expect((await desktop.stored.read()).accounts, isEmpty);
        });
      }
    }

    // The platform client drops the token for another scheme, port or
    // unrelated host, and keeps it for a parent domain of the server.
    for (final version in ['0.23.0', ...verifiedFamilies]) {
      test('$version: the token is never sent to the parent domain of the '
          'server', () async {
        HttpOverrides.global = _LoopbackNames();
        final server = await _Server.start(version, host: 'memos.host.test');
        final desktop = _Desktop();
        final window = await desktop.open();
        server.before = (route) async => route == server.me
            ? (
                status: route.startsWith('POST ')
                    ? HttpStatus.seeOther
                    : HttpStatus.found,
                location: server.url.replace(
                  host: 'host.test',
                  path: route.split(' ').last,
                  query: 'redirected=1',
                ),
              )
            : null;
        final added = await window.session.connectAccount(
          baseUrl: server.url,
          serverVersionOverride: version == '0.23.0' ? version : null,
          personalAccessToken: _typedPat,
          beforePublish: (_, _) async => true,
        );
        expect(server.requests, contains((server.me, 'Bearer $_typedPat')));
        expect(
          {
            for (final (index, request) in server.requests.indexed)
              if (request.$2 != null) server.hosts[index],
          },
          {'memos.host.test'},
          reason: 'hosts that received the token',
        );
        expect(server.hosts.toSet(), {'memos.host.test'});
        expect(added, isFalse);
        expect((await desktop.stored.read()).accounts, isEmpty);
      });
    }

    // The password travels in the request body and is never forwarded; the
    // answer to it must still come from the server that was asked.
    for (final version in issuingFamilies) {
      test('$version: a redirected password sign-in is not continued at '
          'another origin', () async {
        final server = await _Server.start(version);
        final other = await _OtherOrigin.start();
        final desktop = _Desktop();
        final window = await desktop.open();
        server.before = (route) async => route == server.signIn
            ? (
                status: HttpStatus.seeOther,
                location: other.url.resolve('/signed-in'),
              )
            : null;
        expect(
          await window.session.connectAccount(
            baseUrl: server.url,
            serverVersionOverride: null,
            passwordCredentials: _credentials,
            beforePublish: (_, _) async => true,
          ),
          isFalse,
        );
        expect(server.routes, contains(server.signIn));
        expect(other.requests, isEmpty);
        expect((await desktop.stored.read()).accounts, isEmpty);
      });
    }

    for (final version in issuingFamilies) {
      test('$version: the sign-in bearer is never sent to another origin when '
          'token issuance is redirected', () async {
        final server = await _Server.start(version);
        final other = await _OtherOrigin.start();
        final desktop = _Desktop();
        final window = await desktop.open();
        server.before = (route) async => route == server.issuePat
            ? (
                status: HttpStatus.seeOther,
                location: other.url.resolve(server.patCollection),
              )
            : null;
        expect(
          await window.session.connectAccount(
            baseUrl: server.url,
            serverVersionOverride: null,
            passwordCredentials: _credentials,
            beforePublish: (_, _) async => true,
          ),
          isFalse,
        );
        expect(other.requests, isEmpty);
        expect((await desktop.stored.read()).accounts, isEmpty);
      });
    }

    // Every release follows a redirect inside the origin, the calendar
    // releases included, on Android as on the desktop.
    for (final (version, platform) in [
      for (final version in ['0.23.0', ...verifiedFamilies])
        for (final platform in [TargetPlatform.windows, TargetPlatform.android])
          (version, platform),
    ]) {
      test('$version on ${platform.name}: a redirect inside the origin is '
          'followed with the token when nothing changed', () async {
        debugDefaultTargetPlatformOverride = platform;
        final server = await _Server.start(version);
        final desktop = _Desktop();
        final window = await desktop.open();
        final identityPath = server.me.split(' ').last;
        server.before = (route) async => route == server.me
            ? (
                status: route.startsWith('POST ')
                    ? HttpStatus.seeOther
                    : HttpStatus.found,
                location: Uri.parse('$identityPath?redirected=1'),
              )
            : null;
        expect(
          await window.session.connectAccount(
            baseUrl: server.url,
            serverVersionOverride: version == '0.23.0' ? version : null,
            personalAccessToken: _typedPat,
            beforePublish: (_, _) async => true,
          ),
          isTrue,
          reason: '${window.error}',
        );
        expect(server.requests.where((r) => r.$2 != null).take(2), [
          (server.me, 'Bearer $_typedPat'),
          ('GET $identityPath (redirected)', 'Bearer $_typedPat'),
        ]);
        expect(
          (await desktop.stored.read()).currentAccount?.personalAccessToken,
          _typedPat,
        );
      });

      test('$version on ${platform.name}: a redirect inside the origin is '
          'not followed once another window rejects the endpoint', () async {
        debugDefaultTargetPlatformOverride = platform;
        final server = await _Server.start(version);
        final desktop = _Desktop();
        final window = await desktop.open();
        final identityPath = server.me.split(' ').last;
        server.before = (route) async {
          if (route != server.me) return null;
          await desktop.stored.update(
            (stored) => (stored ?? _state([])).withApiRoutingRejections({
              server.endpoint: (revision: 'other', compatibleVersion: ''),
            }),
          );
          return (
            status: route.startsWith('POST ')
                ? HttpStatus.seeOther
                : HttpStatus.found,
            location: Uri.parse('$identityPath?redirected=1'),
          );
        };
        expect(
          await window.session.connectAccount(
            baseUrl: server.url,
            serverVersionOverride: version == '0.23.0' ? version : null,
            personalAccessToken: _typedPat,
            beforePublish: (_, _) async => true,
          ),
          isFalse,
        );
        expect(server.requests.where((r) => r.$2 != null), [
          (server.me, 'Bearer $_typedPat'),
        ]);
        expect((await desktop.stored.read()).accounts, isEmpty);
      });
    }
  });

  group('#3c the debug probe of an interrupted login', () {
    // What the login screen does in debug builds: the probe runs before the
    // account is published, with the candidate's credentials.
    Future<bool> loginWithProbe(
      _Window window,
      _Server server, {
      required void Function(LoginProbeReport report, Account candidate)
      onReport,
    }) {
      final login = window.container.read(loginControllerProvider);
      return window.session.connectAccount(
        baseUrl: server.url,
        serverVersionOverride: null,
        personalAccessToken: _typedPat,
        beforePublish: (candidate, profile) async {
          final report = await login.probeSingleVersion(
            baseUrl: candidate.baseUrl,
            personalAccessToken: candidate.personalAccessToken,
            version: login.parseVersion(candidate.serverVersionOverride!)!,
            probeMemoNotice: 'Fixture',
            discoveredProfile: profile,
            v030LoginReadsValidated: true,
          );
          onReport(report, candidate);
          return report.passed;
        },
      );
    }

    // Another window rejects the endpoint while the request that creates
    // [resource] is on its way.
    void rejectWhileCreating(
      _Desktop desktop,
      _Server server,
      String resource, {
      required void Function(Map<String, String> storage) onDecided,
    }) {
      var decided = false;
      server.before = (route) async {
        if (!decided &&
            route.startsWith('POST ${server.prefix}/') &&
            route.endsWith('/$resource')) {
          decided = true;
          await desktop.stored.update(
            (stored) => (stored ?? _state([])).withApiRoutingRejections({
              server.endpoint: (revision: 'other', compatibleVersion: ''),
            }),
          );
          onDecided(desktop.raw);
        }
        return null;
      };
    }

    for (final version in verifiedFamilies) {
      test('$version: its memo is removed from the server, nothing else is '
          'sent, and shared storage holds only the other window\'s '
          'decision', () async {
        final server = await _Server.start(version);
        final desktop = _Desktop();
        final window = await desktop.open();
        late Map<String, String> decided;
        rejectWhileCreating(
          desktop,
          server,
          'memos',
          onDecided: (storage) => decided = storage,
        );
        LoginProbeReport? report;
        expect(
          await loginWithProbe(
            window,
            server,
            onReport: (probe, _) => report = probe,
          ),
          isFalse,
        );

        final memo = server.created.single;
        expect(server.stored, isEmpty, reason: 'the probe memo is removed');
        expect(
          server.requests
              .skipWhile((r) => r.$1 != 'POST ${server.prefix}/memos')
              .skip(1),
          [('DELETE ${server.prefix}/$memo', 'Bearer $_typedPat')],
        );
        expect(report!.cleanup.hasPending, isFalse);
        // No account, no routing data of this attempt or of its probe.
        expect(desktop.raw, decided);
        expect((await desktop.stored.read()).accounts, isEmpty);
        expect(window.current, isNull);
      });
    }

    // Releases before 0.30: the probe also uploads an attachment and leaves
    // both for the login screen to remove after the first sync.
    for (final version in ['0.26.0', '0.29.0']) {
      test('$version: what it left on the server is removed although no '
          'account was stored', () async {
        final server = await _Server.start(version);
        final desktop = _Desktop();
        final window = await desktop.open();
        late Map<String, String> decided;
        rejectWhileCreating(
          desktop,
          server,
          'attachments',
          onDecided: (storage) => decided = storage,
        );
        LoginProbeReport? report;
        Account? candidate;
        expect(
          await loginWithProbe(
            window,
            server,
            onReport: (probe, account) {
              report = probe;
              candidate = account;
            },
          ),
          isFalse,
        );
        expect(server.created, hasLength(2));
        expect(server.stored.keys, server.created);
        expect(report!.cleanup.hasPending, isTrue);
        expect(desktop.raw, decided);

        // What the login screen does when the attempt ends without an
        // account: no sync, only the two deletes.
        server.requests.clear();
        final login = window.container.read(loginControllerProvider);
        await login.discardProbeArtifacts(
          version: login.parseVersion(version)!,
          cleanup: report!.cleanup,
          baseUrl: candidate!.baseUrl,
          personalAccessToken: candidate!.personalAccessToken,
        );
        expect(server.stored, isEmpty, reason: 'nothing is left behind');
        expect(server.requests, [
          for (final name in server.created.reversed)
            ('DELETE ${server.prefix}/$name', 'Bearer $_typedPat'),
        ]);
        expect(desktop.raw, decided);
      });
    }

    for (final version in ['26.10.0', '26.11.3']) {
      test('$version: a memo whose creation was never sent is not asked for '
          'again', () async {
        final server = await _Server.start(version);
        final desktop = _Desktop();
        final window = await desktop.open();
        // The rejection is stored while the last read before the create is
        // answered: the create itself is withheld.
        var decided = false;
        var reads = 0;
        server.before = (route) async {
          if (!decided && route == server.memos && ++reads == 2) {
            decided = true;
            await desktop.stored.update(
              (stored) => (stored ?? _state([])).withApiRoutingRejections({
                server.endpoint: (revision: 'other', compatibleVersion: ''),
              }),
            );
            server.requests.clear();
          }
          return null;
        };
        expect(
          await loginWithProbe(window, server, onReport: (_, _) {}),
          isFalse,
        );
        expect(decided, isTrue);
        expect(server.created, isEmpty);
        expect(server.requests, isEmpty, reason: 'nothing follows the stop');
      });
    }
  });
}
