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
import 'package:memos_flutter_app/state/system/account_identity.dart';
import 'package:memos_flutter_app/state/system/local_library_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

import '../../test_support.dart';
import '../memos/support/family_sync_fixture.dart';
import '../memos/support/memos_family_server.dart';

/// From the stored account to the memo sync: an account saved as
/// `users/{id}` meets a server that names its user `users/{username}`. The
/// sync takes in nothing while the name is stale; once the session layer has
/// corrected it, the next sync takes in the account's memos and no one
/// else's.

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
  }) async {
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }
}

Future<T> _http<T>(Future<T> Function() body) =>
    HttpOverrides.runWithHttpOverrides(body, RealHttp());

Set<String> _uids(List<Map<String, dynamic>> rows) => {
  for (final row in rows) row['uid'] as String,
};

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final family in kMemosFamilies.where((f) => f.namesUsersByUsername)) {
    test('$family: a saved users/$kOwnerId takes in nothing; corrected by '
        'the session, the next sync takes in the account\'s memos', () async {
      final f = await FamilySyncFixture.start(family);
      f.server
        ..addMemo('mine-private', content: 'mine')
        ..addMemo('mine-public', content: 'mine too', visibility: 'PUBLIC')
        ..addMemo(
          'theirs-public',
          content: 'bob',
          owner: kOtherId,
          visibility: 'PUBLIC',
        );
      f.accountUserName = 'users/$kOwnerId';
      await f.restart();

      // What happens today with the stale name: the sync succeeds, takes in
      // nothing, removes nothing and tells the user nothing.
      final stale = await f.sync();
      expect(stale, isA<MemoSyncSuccess>());
      expect((stale as MemoSyncSuccess).notices, isEmpty);
      expect(_uids(await f.db.listMemoUidSyncStates()), isEmpty);
      expect(await f.recycledMemos(), isEmpty);

      // The session confirms the account before the next sync.
      final storage = _Storage();
      final repository = AccountsRepository(storage);
      final saved = Account(
        key: '${canonicalBaseUrlString(f.server.baseUrl)}|users/$kOwnerId',
        baseUrl: f.server.baseUrl,
        personalAccessToken: 'fixture-only',
        user: const User(
          name: 'users/$kOwnerId',
          username: kOwnerUsername,
          displayName: 'Alice',
          avatarUrl: '',
          description: '',
        ),
        instanceProfile: InstanceProfile(
          version: family.server,
          mode: '',
          instanceUrl: '',
          owner: '',
        ),
        useLegacyApiOverride: false,
        serverVersionOverride: family.api.versionString,
      );
      await repository.write(
        AccountsState(accounts: [saved], currentKey: saved.key),
      );
      final container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(storage),
          accountsRepositoryProvider.overrideWithValue(repository),
          currentLocalLibraryProvider.overrideWith((ref) => null),
        ],
      );
      addTearDown(container.dispose);
      container.read(appSessionProvider);
      await container.read(appSessionProvider.notifier).reloadFromStorage();
      f.server.requests.clear();

      await _http(
        () => container
            .read(appSessionProvider.notifier)
            .refreshCurrentUser(ignoreErrors: false),
      );

      final corrected = (await repository.read()).currentAccount!;
      expect(corrected.user.name, f.server.ownerName);
      expect(corrected.key, saved.key);
      expect(container.read(unconfirmedAccountIdentityProvider), isNull);
      expect(
        [
          for (final r in f.server.requests)
            if (r.path.endsWith('/auth/me')) r.path,
        ],
        ['${family.prefix}/auth/me', '${family.prefix}/auth/me'],
      );

      // The sync worker is built again with the stored name.
      f.accountUserName = corrected.user.name;
      await f.restart();
      expect(await f.sync(), isA<MemoSyncSuccess>());
      expect(_uids(await f.db.listMemoUidSyncStates()), {
        'mine-private',
        'mine-public',
      });
    });
  }
}
