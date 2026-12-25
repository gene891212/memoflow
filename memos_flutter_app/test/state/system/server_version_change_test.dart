import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/core/url.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/data/repositories/accounts_repository.dart';
import 'package:memos_flutter_app/state/system/server_version_change.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

import '../../test_support.dart';
import '../memos/support/family_sync_fixture.dart';
import '../memos/support/memos_family_server.dart';

class _Storage extends FlutterSecureStorage {
  final values = <String, String>{};

  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => values[key];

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
  }) async => value == null ? values.remove(key) : values[key] = value;
}

/// An account signed in while the server ran [saved], and what the check
/// finds now that the server answers [reported] as its version.
Future<(ServerVersionChange?, List<HttpHeaders>)> _check({
  required String saved,
  required String reported,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  final headers = <HttpHeaders>[];
  server.listen((request) async {
    headers.add(request.headers);
    final profile = request.uri.path.endsWith('/instance/profile');
    request.response
      ..statusCode = profile ? 200 : 404
      ..headers.contentType = ContentType.json
      ..write(profile ? '{"version":"$reported"}' : '{}');
    await request.response.close();
  });
  final baseUrl = Uri.parse('http://127.0.0.1:${server.port}');
  final account = Account(
    key: '${canonicalBaseUrlString(baseUrl)}|users/alice',
    baseUrl: baseUrl,
    personalAccessToken: 'fixture-only',
    user: const User(
      name: 'users/alice',
      username: 'alice',
      displayName: 'Alice',
      avatarUrl: '',
      description: '',
    ),
    instanceProfile: InstanceProfile(
      version: saved,
      mode: '',
      instanceUrl: '',
      owner: '',
    ),
    useLegacyApiOverride: false,
    serverVersionOverride: parseMemoApiVersion(saved)!.versionString,
  );
  final storage = _Storage();
  final repository = AccountsRepository(storage);
  await repository.write(
    AccountsState(accounts: [account], currentKey: account.key),
  );
  final before = Map.of(storage.values);
  final container = ProviderContainer(
    overrides: [
      secureStorageProvider.overrideWithValue(storage),
      accountsRepositoryProvider.overrideWithValue(repository),
    ],
  );
  addTearDown(container.dispose);
  container.read(appSessionProvider);
  await container.read(appSessionProvider.notifier).reloadFromStorage();
  final change = await HttpOverrides.runWithHttpOverrides(
    () => checkServerVersionChange(container.read),
    RealHttp(),
  );
  expect(storage.values, before, reason: 'the check stores nothing');
  return (change, headers);
}

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('an upgraded server is found, without sending credentials', () async {
    final (change, headers) = await _check(
      saved: '0.31.0',
      reported: '26.11.3',
    );
    expect(change?.reportedVersion, '26.11.3');
    expect(headers, isNotEmpty);
    for (final h in headers) {
      expect(h.value('authorization'), isNull);
      expect(h.value('cookie'), isNull);
    }
  });

  for (final (saved, reported, why) in [
    ('0.31.0', '0.31.0', 'the same release'),
    ('26.11.1', '26.11.3', 'another release of the same family'),
    ('0.31.0', '', 'a server that does not say'),
    ('0.31.0', 'nonsense', 'an unreadable version'),
  ]) {
    test('nothing is reported for $why', () async {
      final (change, _) = await _check(saved: saved, reported: reported);
      expect(change, isNull);
    });
  }

  test('a 0.31 account syncing with a 26.x server fails and keeps its memos, '
      'which is what sets off the check', () async {
    final f = await FamilySyncFixture.start(
      kMemosFamilies.singleWhere((x) => x.api == MemoApiVersion.v031),
    );
    f.server.addMemo('mine', content: 'mine');
    expect(await f.sync(), isA<MemoSyncSuccess>());
    f.server.intercept = (request) async {
      if (!request.uri.path.startsWith('/api/v1/')) return false;
      request.response
        ..statusCode = 410
        ..headers.contentType = ContentType.json
        ..write('{"code":12,"message":"API v1 has been removed"}');
      await request.response.close();
      return true;
    };
    expect(await f.sync(), isA<MemoSyncFailure>());
    expect(
      [for (final row in await f.db.listMemoUidSyncStates()) row['uid']],
      ['mine'],
    );
    expect(await f.recycledMemos(), isEmpty);
  });
}
