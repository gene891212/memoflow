import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:memos_flutter_app/core/storage_read.dart';
import 'package:memos_flutter_app/core/url.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/data/repositories/accounts_repository.dart';
import 'package:memos_flutter_app/state/system/account_identity.dart';
import 'package:memos_flutter_app/state/system/local_library_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

/// An account saved while the server named users by numeric id
/// (`users/7`, Memos up to 0.26) meets a server that names them by username
/// (`users/alice`, Memos 0.27 and later, 26.x included), and the reverse.
///
/// The app confirms the session before a sync started on resume
/// ([AppSessionController.refreshCurrentUser]). There it may correct the
/// saved user name only when the server provably answers for the same
/// account; otherwise it changes nothing and says so. Everything is observed
/// at the HTTP boundary of a local fake server and in what is stored.

/// A synthetic credential. Requests record only whether it was sent.
const _pat = 'memos_pat_fixture-account';

/// One user of a fake server.
typedef _ServerUser = ({int id, String username});

const _alice = (id: 7, username: 'alice');

/// One Memos release as the session layer meets it (upstream-facts.md §3,
/// §11, §12):
///
/// * a user's `name` is `users/{id}` up to 0.26 and `users/{username}` from
///   0.27; the User resource has no other id field on any release;
/// * the current user is `GET /api/v1/auth/sessions/current` on 0.25 and
///   `GET {prefix}/auth/me` from 0.26;
/// * 26.x serves `/api`, and answers 410 under `/api/v1`.
class _Release {
  const _Release(this.version);

  final String version;

  bool get calendar => !version.startsWith('0.');
  bool get namesById =>
      MemoServerVersion.tryParse(
        version,
      )!.compareTo(const MemoServerVersion(0, 27, 0)) <
      0;
  bool get servesSessionsCurrent => version.startsWith('0.25.');
  String get prefix => calendar ? '/api' : '/api/v1';

  @override
  String toString() => version;
}

typedef _Request = ({String route, bool withToken});

class _Server {
  _Server._(this._server, this.release);

  final HttpServer _server;
  final _Release release;
  final requests = <_Request>[];

  /// Who the account's token signs in, request by request: the first entry
  /// answers the first current-user request, and so on; the last one answers
  /// all later ones.
  List<_ServerUser> signedIn = [_alice];

  /// Answers a current-user request itself when it returns true; told how
  /// many current-user requests arrived so far, this one included.
  Future<bool> Function(HttpRequest request, int currentUserReads)? intercept;

  int _currentUserReads = 0;

  Uri get url => Uri.parse('http://127.0.0.1:${_server.port}');
  List<String> get routes => [for (final r in requests) r.route];

  static Future<_Server> start(String version) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final fixture = _Server._(server, _Release(version));
    server.listen(fixture._handle);
    return fixture;
  }

  Map<String, Object?> userJson(_ServerUser user) => {
    'name': release.namesById ? 'users/${user.id}' : 'users/${user.username}',
    'username': user.username,
    'displayName': 'Alice of ${release.version}',
    'role': 'USER',
    'state': 'NORMAL',
  };

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final route = '${request.method} $path';
    final auth = request.headers.value(HttpHeaders.authorizationHeader);
    final withToken = auth == 'Bearer $_pat';
    requests.add((route: route, withToken: withToken));
    await request.drain<void>();
    final response = request.response;
    final isCurrentUser =
        request.method == 'GET' &&
        (path == '${release.prefix}/auth/me' &&
                !release.servesSessionsCurrent ||
            path == '/api/v1/auth/sessions/current' &&
                release.servesSessionsCurrent);
    if (isCurrentUser) _currentUserReads += 1;
    final intercept = this.intercept;
    if (isCurrentUser &&
        intercept != null &&
        await intercept(request, _currentUserReads)) {
      return;
    }
    response.headers.contentType = ContentType.json;
    Object? data;
    var status = HttpStatus.ok;
    if (release.calendar && path.startsWith('/api/v1/')) {
      status = HttpStatus.gone;
    } else if (request.method == 'GET' &&
        (path == '${release.prefix}/instance/profile' ||
            !release.calendar && path == '/api/v1/workspace/profile')) {
      data = {'version': release.version};
    } else if (isCurrentUser) {
      if (withToken) {
        final index = (_currentUserReads - 1).clamp(0, signedIn.length - 1);
        data = {'user': userJson(signedIn[index])};
      } else {
        status = HttpStatus.unauthorized;
      }
    } else {
      status = HttpStatus.notFound;
    }
    response.statusCode = status;
    response.write(jsonEncode(data ?? {'message': 'fixture: $status'}));
    await response.close();
  }
}

/// Serves nothing; counts what reaches it.
class _OtherOrigin {
  _OtherOrigin._(this._server);

  final HttpServer _server;
  final requests = <_Request>[];

  Uri get url => Uri.parse('http://localhost:${_server.port}');

  static Future<_OtherOrigin> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final other = _OtherOrigin._(server);
    server.listen((request) async {
      final auth = request.headers.value(HttpHeaders.authorizationHeader);
      other.requests.add((
        route: '${request.method} ${request.uri.path}',
        withToken: auth == 'Bearer $_pat',
      ));
      await request.drain<void>();
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'user': {'name': 'users/alice', 'username': 'alice'},
        }),
      );
      await request.response.close();
    });
    return other;
  }
}

/// One window's handle on the storage every window of a test shares.
class _WindowStorage extends FlutterSecureStorage {
  _WindowStorage(this._shared);

  final Map<String, String> _shared;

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
    if (value == null) {
      _shared.remove(key);
    } else {
      _shared[key] = value;
    }
  }
}

class _Window {
  _Window(this.container);

  final ProviderContainer container;

  AppSessionController get session =>
      container.read(appSessionProvider.notifier);
  Account? get current =>
      container.read(appSessionProvider).valueOrNull?.currentAccount;
  UnconfirmedAccountIdentity? get notice =>
      container.read(unconfirmedAccountIdentityProvider);
}

/// The app's account storage, shared by every window opened on it, as the
/// main, settings and quick-input windows of the desktop app share it.
class _Device {
  final _shared = <String, String>{};

  late final AccountsRepository stored = AccountsRepository(
    _WindowStorage(_shared),
  );

  Future<Account?> storedAccount() async {
    final result = await stored.readWithStatus();
    expect(result.status, StorageReadStatus.success);
    return result.data!.currentAccount;
  }

  Future<void> save(Account account) =>
      stored.write(AccountsState(accounts: [account], currentKey: account.key));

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
    return _Window(container);
  }
}

/// What the app saved when the account signed in to a server of
/// [savedVersion] (route family and exact version).
Account _savedAccount(
  Uri baseUrl, {
  required String savedVersion,
  String name = 'users/7',
  String username = 'alice',
}) => Account(
  key: '${canonicalBaseUrlString(baseUrl)}|$name',
  baseUrl: baseUrl,
  personalAccessToken: _pat,
  user: User(
    name: name,
    username: username,
    displayName: 'Alice',
    avatarUrl: '',
    description: '',
  ),
  instanceProfile: InstanceProfile(
    version: savedVersion,
    mode: '',
    instanceUrl: '',
    owner: '',
  ),
  useLegacyApiOverride: false,
  serverVersionOverride: parseMemoApiVersion(savedVersion)!.versionString,
);

/// The current-user request the app sends for an account of [savedVersion].
_Request _me(String savedVersion) {
  final family = parseMemoApiVersion(savedVersion)!;
  final route = family == MemoApiVersion.v025
      ? 'GET /api/v1/auth/sessions/current'
      : family.isCalendarTextPilot
      ? 'GET /api/auth/me'
      : 'GET /api/v1/auth/me';
  return (route: route, withToken: true);
}

/// The anonymous version discovery the app sends to [release].
List<_Request> _discovery(_Release release) => [
  (route: 'GET /api/instance/profile', withToken: false),
  if (!release.calendar)
    (route: 'GET /api/v1/instance/profile', withToken: false),
];

/// What is stored for [account], without its credential: a failing
/// comparison prints both sides.
String _withoutToken(Account account) =>
    jsonEncode(account.toJson()..remove('personalAccessToken'));

void _allowLoopbackHttp() {
  final previous = HttpOverrides.current;
  HttpOverrides.global = null;
  addTearDown(() => HttpOverrides.global = previous);
}

Future<void> _refresh(_Window window) =>
    window.session.refreshCurrentUser(ignoreErrors: true);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    _allowLoopbackHttp();
  });
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  // ------------------------------------------------------------------------
  // The saved name is stale and the server proves the same account.
  // ------------------------------------------------------------------------

  // (saved release, server release now)
  const staleIdName = [
    ('0.27.0', '0.27.0'),
    ('0.30.0', '0.30.0'),
    ('0.31.0', '0.31.0'),
    ('26.11.3', '26.11.3'),
    // Signed in on 0.26 (`users/7`); the server was upgraded since. The 0.26
    // routes still reach 0.27 - 0.31.
    ('0.26.0', '0.27.0'),
    ('0.26.0', '0.30.0'),
    ('0.26.0', '0.31.0'),
  ];

  for (final (saved, now) in staleIdName) {
    test('saved users/7 on $saved, server $now answers users/alice: the '
        'name is corrected once a second, same-origin read agrees', () async {
      final server = await _Server.start(now);
      final device = _Device();
      final account = _savedAccount(server.url, savedVersion: saved);
      await device.save(account);
      final window = await device.open();

      await _refresh(window);

      final stored = (await device.storedAccount())!;
      expect(stored.user.name, 'users/alice');
      expect(stored.user.username, 'alice');
      // The account keeps its key: its local database stays its own.
      expect(stored.key, account.key);
      expect(stored.personalAccessToken == _pat, isTrue);
      expect(stored.serverVersionOverride, account.serverVersionOverride);
      // The exact version follows the server inside the saved route family;
      // another family keeps the saved route until a fresh login.
      final sameFamily = parseMemoApiVersion(now) == parseMemoApiVersion(saved);
      expect(stored.instanceProfile.version, sameFamily ? now : saved);
      expect(window.current!.user.name, 'users/alice');
      expect(window.notice, isNull);
      expect(server.requests, [
        _me(saved),
        _me(saved),
        ..._discovery(server.release),
      ]);
    });
  }

  for (final (saved, now) in const [
    ('0.31.0', '0.31.1'),
    ('26.11.1', '26.11.3'),
  ]) {
    test('saved users/7 on $saved, server now $now: name and exact version '
        'are both corrected', () async {
      final server = await _Server.start(now);
      final device = _Device();
      await device.save(_savedAccount(server.url, savedVersion: saved));
      final window = await device.open();

      await _refresh(window);

      final stored = (await device.storedAccount())!;
      expect(stored.user.name, 'users/alice');
      expect(stored.instanceProfile.version, now);
      expect(
        stored.serverVersionOverride,
        parseMemoApiVersion(saved)!.versionString,
      );
      expect(server.requests, [
        _me(saved),
        _me(saved),
        ..._discovery(server.release),
      ]);
    });
  }

  for (final now in const ['0.27.0', '0.30.0', '0.31.0', '26.11.3']) {
    test('a username of digits on $now ("123", saved as users/7) is '
        'corrected to users/123 by the username, not read as an id', () async {
      final server = await _Server.start(now)
        ..signedIn = [(id: 7, username: '123')];
      final device = _Device();
      await device.save(
        _savedAccount(server.url, savedVersion: now, username: '123'),
      );
      final window = await device.open();

      await _refresh(window);

      final stored = (await device.storedAccount())!;
      expect(stored.user.name, 'users/123');
      expect(stored.user.username, '123');
      expect(window.notice, isNull);
    });
  }

  test('the reverse: saved users/alice on 0.27, server rolled back to 0.26 '
      'answers users/7 with the same username: corrected to users/7', () async {
    final server = await _Server.start('0.26.0');
    final device = _Device();
    await device.save(
      _savedAccount(server.url, savedVersion: '0.27.0', name: 'users/alice'),
    );
    final window = await device.open();

    await _refresh(window);

    final stored = (await device.storedAccount())!;
    expect(stored.user.name, 'users/7');
    expect(stored.instanceProfile.version, '0.27.0');
    expect(window.notice, isNull);
    expect(server.requests, [
      _me('0.27.0'),
      _me('0.27.0'),
      ..._discovery(server.release),
    ]);
  });

  // ------------------------------------------------------------------------
  // The server cannot prove the same account: nothing changes, the user is
  // told to sign in again.
  // ------------------------------------------------------------------------

  Future<void> expectUnchangedWithNotice(
    _Device device,
    _Window window,
    Account saved,
  ) async {
    final stored = (await device.storedAccount())!;
    expect(_withoutToken(stored), _withoutToken(saved));
    expect(window.current!.user.name, saved.user.name);
    expect(window.notice?.accountKey, saved.key);
  }

  for (final now in const ['0.27.0', '0.30.0', '0.31.0', '26.11.3']) {
    test('$now: the token now signs in another user (bob): nothing changes '
        'and the user is told to sign in again', () async {
      final server = await _Server.start(now)
        ..signedIn = [(id: 8, username: 'bob')];
      final device = _Device();
      final saved = _savedAccount(server.url, savedVersion: now);
      await device.save(saved);
      final window = await device.open();

      await _refresh(window);

      await expectUnchangedWithNotice(device, window, saved);
      expect(server.requests, [_me(now)]);
    });

    test('$now: the user renamed their username (alice2): it cannot be told '
        'from another user, so nothing changes', () async {
      final server = await _Server.start(now)
        ..signedIn = [(id: 7, username: 'alice2')];
      final device = _Device();
      final saved = _savedAccount(server.url, savedVersion: now);
      await device.save(saved);
      final window = await device.open();

      await _refresh(window);

      await expectUnchangedWithNotice(device, window, saved);
      expect(server.requests, [_me(now)]);
    });

    test('$now: the token signs in a user named "7": users/7 again, but a '
        'username, not the saved id; nothing changes', () async {
      final server = await _Server.start(now)
        ..signedIn = [(id: 9, username: '7')];
      final device = _Device();
      final saved = _savedAccount(server.url, savedVersion: now);
      await device.save(saved);
      final window = await device.open();

      await _refresh(window);

      await expectUnchangedWithNotice(device, window, saved);
      expect(server.requests, [_me(now)]);
    });

    test('$now: an account saved without a username cannot be proven; '
        'nothing changes', () async {
      final server = await _Server.start(now);
      final device = _Device();
      final saved = _savedAccount(server.url, savedVersion: now, username: '');
      await device.save(saved);
      final window = await device.open();

      await _refresh(window);

      await expectUnchangedWithNotice(device, window, saved);
      expect(server.requests, [_me(now)]);
    });
  }

  test('0.26 answers another numeric id (users/8) with the saved username: '
      'the ids decide, nothing changes', () async {
    final server = await _Server.start('0.26.0')
      ..signedIn = [(id: 8, username: 'alice')];
    final device = _Device();
    final saved = _savedAccount(server.url, savedVersion: '0.26.0');
    await device.save(saved);
    final window = await device.open();

    await _refresh(window);

    await expectUnchangedWithNotice(device, window, saved);
    expect(server.requests, [_me('0.26.0')]);
  });

  for (final now in const ['0.30.0', '26.11.3']) {
    test('$now: the second read is redirected to another origin: it is not '
        'followed and nothing changes', () async {
      final other = await _OtherOrigin.start();
      final server = await _Server.start(now);
      server.intercept = (request, reads) async {
        if (reads != 2) return false;
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set(
            HttpHeaders.locationHeader,
            other.url.resolve(request.uri.path).toString(),
          );
        await request.response.close();
        return true;
      };
      final device = _Device();
      final saved = _savedAccount(server.url, savedVersion: now);
      await device.save(saved);
      final window = await device.open();

      await _refresh(window);

      await expectUnchangedWithNotice(device, window, saved);
      expect(other.requests, isEmpty);
      expect(server.requests, [_me(now), _me(now)]);
    });

    test('$now: the second read names another user: nothing changes', () async {
      final server = await _Server.start(now)
        ..signedIn = [_alice, (id: 8, username: 'bob')];
      final device = _Device();
      final saved = _savedAccount(server.url, savedVersion: now);
      await device.save(saved);
      final window = await device.open();

      await _refresh(window);

      await expectUnchangedWithNotice(device, window, saved);
      expect(server.requests, [_me(now), _me(now)]);
    });

    test('$now: the second read fails: nothing changes and nothing is said; '
        'the next confirmation tries again', () async {
      final server = await _Server.start(now);
      server.intercept = (request, reads) async {
        if (reads != 2) return false;
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
        return true;
      };
      final device = _Device();
      final saved = _savedAccount(server.url, savedVersion: now);
      await device.save(saved);
      final window = await device.open();

      await _refresh(window);

      final stored = (await device.storedAccount())!;
      expect(_withoutToken(stored), _withoutToken(saved));
      expect(window.notice, isNull);

      server.intercept = null;
      await _refresh(window);
      expect((await device.storedAccount())!.user.name, 'users/alice');
    });
  }

  test('a notice is withdrawn once a later confirmation proves the '
      'account', () async {
    final server = await _Server.start('0.30.0')
      ..signedIn = [(id: 8, username: 'bob')];
    final device = _Device();
    await device.save(_savedAccount(server.url, savedVersion: '0.30.0'));
    final window = await device.open();

    await _refresh(window);
    expect(window.notice, isNotNull);

    server.signedIn = [_alice];
    await _refresh(window);

    expect(window.notice, isNull);
    expect((await device.storedAccount())!.user.name, 'users/alice');
  });

  test('the notice names the account it is about', () async {
    final server = await _Server.start('0.30.0')
      ..signedIn = [(id: 8, username: 'bob')];
    final device = _Device();
    await device.save(_savedAccount(server.url, savedVersion: '0.30.0'));
    final window = await device.open();

    await _refresh(window);

    expect(
      window.notice?.accountKey,
      '${canonicalBaseUrlString(server.url)}|users/7',
    );
  });

  // ------------------------------------------------------------------------
  // Saved routes that no longer reach the server: unchanged by this change.
  // ------------------------------------------------------------------------

  for (final (saved, now) in const [
    ('0.25.0', '0.27.0'),
    ('0.26.0', '26.11.3'),
  ]) {
    test('saved on $saved, server now $now: the saved current-user route is '
        'gone; nothing is read, nothing changes (as before)', () async {
      final server = await _Server.start(now);
      final device = _Device();
      final account = _savedAccount(server.url, savedVersion: saved);
      await device.save(account);
      final window = await device.open();

      await _refresh(window);

      final stored = (await device.storedAccount())!;
      expect(_withoutToken(stored), _withoutToken(account));
      expect(window.notice, isNull);
      expect(server.requests, [_me(saved)]);
    });
  }

  // ------------------------------------------------------------------------
  // Accounts that are already consistent: the same requests as before.
  // ------------------------------------------------------------------------

  for (final version in const [
    '0.25.0',
    '0.26.0',
    '0.27.0',
    '0.30.0',
    '0.31.0',
    '26.11.3',
  ]) {
    test('$version: a consistent account sends what it sent before and keeps '
        'its name', () async {
      final server = await _Server.start(version);
      final release = server.release;
      final name = release.namesById ? 'users/7' : 'users/alice';
      final device = _Device();
      await device.save(
        _savedAccount(server.url, savedVersion: version, name: name),
      );
      final window = await device.open();

      await _refresh(window);
      await _refresh(window);

      final stored = (await device.storedAccount())!;
      expect(stored.user.name, name);
      expect(stored.user.displayName, 'Alice of $version');
      expect(window.notice, isNull);
      expect(server.requests, [
        for (var i = 0; i < 2; i++) ...[
          _me(version),
          if (release.calendar) ..._discovery(release),
        ],
      ]);
    });
  }

  // ------------------------------------------------------------------------
  // Desktop: every window sees the correction; none reverts it.
  // ------------------------------------------------------------------------

  test('desktop: a window still holding users/7 does not write it back; it '
      'takes the corrected account from storage', () async {
    final server = await _Server.start('0.30.0');
    final device = _Device();
    await device.save(_savedAccount(server.url, savedVersion: '0.30.0'));
    final main = await device.open();
    final settings = await device.open();
    expect(settings.current!.user.name, 'users/7');

    await _refresh(main);
    expect((await device.storedAccount())!.user.name, 'users/alice');

    // The settings window changes an unrelated field from its old snapshot.
    await settings.session.setCurrentAccountUseLegacyApiOverride(true);

    final stored = (await device.storedAccount())!;
    expect(stored.user.name, 'users/alice');
    expect(settings.current!.user.name, 'users/alice');

    // Reopening or reloading the settings window shows the correction too.
    await settings.session.reloadFromStorage();
    expect(settings.current!.user.name, 'users/alice');
  });

  test(
    'desktop: two windows confirming at once both end on users/alice',
    () async {
      final server = await _Server.start('26.11.3');
      final device = _Device();
      await device.save(_savedAccount(server.url, savedVersion: '26.11.3'));
      final main = await device.open();
      final settings = await device.open();

      await Future.wait([_refresh(main), _refresh(settings)]);
      await settings.session.reloadFromStorage();
      await main.session.reloadFromStorage();

      expect((await device.storedAccount())!.user.name, 'users/alice');
      expect(main.current!.user.name, 'users/alice');
      expect(settings.current!.user.name, 'users/alice');
      expect(main.notice, isNull);
      expect(settings.notice, isNull);
    },
  );

  test('desktop: a stale window that confirms later does not undo the '
      'correction', () async {
    final server = await _Server.start('0.31.0');
    final device = _Device();
    await device.save(_savedAccount(server.url, savedVersion: '0.31.0'));
    final main = await device.open();
    final settings = await device.open();

    await _refresh(main);
    // The settings window still holds users/7 and confirms on its own.
    await _refresh(settings);

    expect((await device.storedAccount())!.user.name, 'users/alice');
    expect(settings.current!.user.name, 'users/alice');
  });

  test('a login in another window while the second read is in flight wins; '
      'the correction is not written over it', () async {
    final server = await _Server.start('0.30.0');
    final device = _Device();
    final saved = _savedAccount(server.url, savedVersion: '0.30.0');
    await device.save(saved);
    final main = await device.open();
    final released = Completer<void>();
    final replaced = Account(
      key: saved.key,
      baseUrl: saved.baseUrl,
      personalAccessToken: 'memos_pat_fixture-other',
      user: saved.user,
      instanceProfile: saved.instanceProfile,
      useLegacyApiOverride: saved.useLegacyApiOverride,
      serverVersionOverride: saved.serverVersionOverride,
    );
    server.intercept = (request, reads) async {
      if (reads == 2) {
        // Another window stores a new token for the account meanwhile.
        await device.save(replaced);
        released.complete();
      }
      return false;
    };

    await _refresh(main);
    await released.future;

    final stored = (await device.storedAccount())!;
    expect(stored.personalAccessToken == replaced.personalAccessToken, isTrue);
    expect(stored.user.name, 'users/7');
  });
}
