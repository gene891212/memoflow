import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/desktop_runtime_role.dart';
import '../../core/storage_read.dart';
import '../../data/api/memo_api_discovery.dart';
import '../../data/api/memo_api_facade.dart';
import '../../data/api/memo_api_version.dart';
import '../../data/api/memos_api.dart';
import '../../data/api/password_sign_in_api.dart';
import '../../data/logs/log_manager.dart';
import '../../data/models/account.dart';
import '../../data/models/instance_profile.dart';
import '../../data/repositories/accounts_repository.dart';
import '../../data/repositories/ephemeral_secure_storage.dart';
import '../../data/repositories/queued_secure_storage.dart';
import '../../data/repositories/windows_locked_secure_storage.dart';
import '../../core/url.dart';
import '../../core/debug_ephemeral_storage.dart';
import 'storage_error_provider.dart';

class AppSessionState {
  const AppSessionState({required this.accounts, required this.currentKey});

  final List<Account> accounts;
  final String? currentKey;

  Account? get currentAccount {
    final key = currentKey;
    if (key == null) return null;
    for (final a in accounts) {
      if (a.key == key) return a;
    }
    return null;
  }
}

final secureStorageProvider = Provider<FlutterSecureStorage>((ref) {
  if (isEphemeralDebugStorageEnabled) {
    return EphemeralSecureStorage();
  }
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
    return WindowsLockedQueuedFlutterSecureStorage(
      runtimeRole: ref.watch(desktopRuntimeRoleProvider),
    );
  }
  if (kDebugMode && !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS) {
    return EphemeralSecureStorage();
  }
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS) {
    return QueuedFlutterSecureStorage(
      mOptions: const MacOsOptions(useDataProtectionKeyChain: false),
    );
  }
  return QueuedFlutterSecureStorage();
});

final accountsRepositoryProvider = Provider<AccountsRepository>((ref) {
  return AccountsRepository(ref.watch(secureStorageProvider));
});

final appSessionProvider =
    StateNotifierProvider<AppSessionController, AsyncValue<AppSessionState>>((
      ref,
    ) {
      return AppSessionNotifier(ref.watch(accountsRepositoryProvider), ref);
    });

typedef _AccountRoute = ({String endpoint, String accountKey});

String _routingEndpoint(Uri baseUrl) =>
    canonicalBaseUrlString(sanitizeUserBaseUrl(baseUrl).replace(userInfo: ''));

_AccountRoute _accountRoute(Account account) =>
    (endpoint: _routingEndpoint(account.baseUrl), accountKey: account.key);

final _blockedApiEndpointsProvider = StateProvider<Set<String>>(
  (_) => const {},
);

final currentAccountApiRoutingBlockedProvider = Provider<bool>((ref) {
  final route = ref.watch(
    appSessionProvider.select((session) {
      final account = session.valueOrNull?.currentAccount;
      return account == null ? null : _routingEndpoint(account.baseUrl);
    }),
  );
  return ref.watch(
    _blockedApiEndpointsProvider.select(
      (endpoints) => endpoints.contains(route),
    ),
  );
});

abstract class AppSessionController
    extends StateNotifier<AsyncValue<AppSessionState>> {
  AppSessionController(super.state);

  /// Verify the candidate with the discovery from this attempt before it is
  /// written to storage or exposed to session consumers.
  Future<bool> connectAccount({
    required Uri baseUrl,
    required String? serverVersionOverride,
    ({String username, String password})? passwordCredentials,
    String? personalAccessToken,
    required Future<bool> Function(Account, InstanceProfile) beforePublish,
  }) => throw UnsupportedError('Interactive account connection is unavailable');

  Future<void> addAccountWithPat({
    required Uri baseUrl,
    required String personalAccessToken,
    bool? useLegacyApiOverride,
    String? serverVersionOverride,
  });

  Future<void> addAccountWithPassword({
    required Uri baseUrl,
    required String username,
    required String password,
    required bool useLegacyApi,
    String? serverVersionOverride,
  });

  Future<void> setCurrentKey(String? key);

  Future<void> switchAccount(String accountKey);

  Future<void> switchWorkspace(String workspaceKey);

  Future<void> removeAccount(String accountKey);

  Future<void> reloadFromStorage();

  Future<void> refreshCurrentUser({bool ignoreErrors = true});

  bool resolveUseLegacyApiForAccount({
    required Account account,
    required bool globalDefault,
  });

  InstanceProfile resolveEffectiveInstanceProfileForAccount({
    required Account account,
  });

  String resolveEffectiveServerVersionForAccount({required Account account});

  bool isAccountApiRouteCurrent(Account account, MemoApiVersion version) =>
      true;

  Future<void> setCurrentAccountUseLegacyApiOverride(bool value);

  Future<void> setCurrentAccountServerVersionOverride(String? version);

  Future<InstanceProfile> detectCurrentAccountInstanceProfile();
}

class AppSessionNotifier extends AppSessionController {
  AppSessionNotifier(this._accountsRepository, this._ref)
    : super(const AsyncValue.loading()) {
    _initialLoad = _loadFromStorage();
  }

  @override
  Future<void> setCurrentKey(String? key) async {
    final current =
        state.valueOrNull ??
        const AppSessionState(accounts: [], currentKey: null);
    final trimmed = key?.trim();
    final nextKey = (trimmed == null || trimmed.isEmpty) ? null : trimmed;

    if (nextKey == current.currentKey) {
      if (kDebugMode) {
        LogManager.instance.info(
          'Session: set_current_key_skipped',
          context: <String, Object?>{
            'currentKey': current.currentKey,
            'accountCount': current.accounts.length,
          },
        );
      }
      return;
    }

    if (kDebugMode) {
      LogManager.instance.info(
        'Session: set_current_key',
        context: <String, Object?>{
          'previousKey': current.currentKey,
          'nextKey': nextKey,
          'accountCount': current.accounts.length,
        },
      );
    }

    state = const AsyncValue<AppSessionState>.loading().copyWithPrevious(state);
    state = await AsyncValue.guard(() async {
      final accounts = await _resolveAccountsForKeyWrite(
        currentAccounts: current.accounts,
        nextKey: nextKey,
        operation: 'set_current_key',
      );
      await _writeSession(
        AccountsState(accounts: accounts, currentKey: nextKey),
      );
      return AppSessionState(accounts: accounts, currentKey: nextKey);
    });
  }

  final AccountsRepository _accountsRepository;
  final Ref _ref;
  late final Future<void> _initialLoad;
  final _pendingBlocks = <String>{};
  bool _connecting = false;

  Set<String> get _blockedEndpoints => _ref.read(_blockedApiEndpointsProvider);

  void _setBlockedEndpoints(Set<String> endpoints) {
    if (!setEquals(endpoints, _blockedEndpoints)) {
      _ref.read(_blockedApiEndpointsProvider.notifier).state = Set.unmodifiable(
        endpoints,
      );
    }
  }

  Future<void> _writeSession(AccountsState snapshot) async {
    await _initialLoad;
    if (!mounted) return;
    final blocked = _blockedEndpoints;
    await _accountsRepository.write(
      AccountsState(
        accounts: snapshot.accounts,
        currentKey: snapshot.currentKey,
        blockedApiEndpoints: blocked,
      ),
    );
    _pendingBlocks.removeAll(blocked);
  }

  MemoApiVersion _resolveLoginVersion(
    Uri baseUrl,
    InstanceProfile profile,
    MemoApiVersion? selected,
    List<Account> persistedAccounts,
  ) {
    final endpoint = _routingEndpoint(baseUrl);
    if (profile.version.trim().isEmpty) {
      if (_blockedEndpoints.contains(endpoint)) {
        throw const FormatException(
          'Fresh server version metadata is required.',
        );
      }
      for (final account in persistedAccounts) {
        final savedVersion = account.instanceProfile.version.trim();
        if (savedVersion.isEmpty ||
            _routingEndpoint(account.baseUrl) != endpoint) {
          continue;
        }
        final saved = parseMemoApiVersion(savedVersion);
        if (saved == null) {
          // Report the confirmed unsupported metadata, not its manual override.
          return resolveDiscoveredMemoApiVersion(account.instanceProfile);
        }
        if (saved.requiresVerifiedLogin &&
            selected != null &&
            selected != saved) {
          // Missing fresh metadata must not authorize a downgrade to legacy.
          return resolveDiscoveredMemoApiVersion(
            account.instanceProfile,
            selectedVersion: selected,
          );
        }
      }
      return resolveDiscoveredMemoApiVersion(
        profile,
        selectedVersion: selected,
      );
    }
    return resolveDiscoveredMemoApiVersion(profile, selectedVersion: selected);
  }

  Future<void> _loadFromStorage() async {
    if (kDebugMode) {
      LogManager.instance.info('Session: load_start');
    }
    final stateBeforeLoad = state;
    try {
      final result = await _accountsRepository.readWithStatus();
      if (!mounted) return;
      if (!result.isError &&
          (identical(state, stateBeforeLoad) || state.isLoading)) {
        _setBlockedEndpoints({
          ...?result.data?.blockedApiEndpoints,
          ..._pendingBlocks,
        });
      }
      if (!identical(state, stateBeforeLoad)) return;
      if (result.isError) {
        final error = StorageLoadError(
          source: 'session',
          error: result.error!,
          stackTrace: result.stackTrace ?? StackTrace.current,
        );
        state = stateBeforeLoad;
        LogManager.instance.error(
          'Failed to load session from secure storage.',
          error: error.error,
          stackTrace: error.stackTrace,
        );
        _setStorageError(error);
        return;
      }
      _setStorageError(null);
      if (result.isEmpty) {
        state = const AsyncValue.data(
          AppSessionState(accounts: [], currentKey: null),
        );
        return;
      }
      final stored = result.data!;
      state = AsyncValue.data(
        AppSessionState(
          accounts: stored.accounts,
          currentKey: stored.currentKey,
        ),
      );
      if (kDebugMode) {
        LogManager.instance.info(
          'Session: load_complete',
          context: <String, Object?>{
            'accountCount': stored.accounts.length,
            'currentKey': stored.currentKey,
          },
        );
      }
    } catch (error, stackTrace) {
      LogManager.instance.error(
        'Failed to load session from secure storage.',
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted) return;
      if (!identical(state, stateBeforeLoad)) return;
      _setStorageError(
        StorageLoadError(
          source: 'session',
          error: error,
          stackTrace: stackTrace,
        ),
      );
    }
  }

  @override
  Future<void> reloadFromStorage() async {
    await _loadFromStorage();
  }

  void _setStorageError(StorageLoadError? error) {
    _ref.read(appSessionStorageErrorProvider.notifier).state = error;
  }

  Future<List<Account>> _resolveAccountsForKeyWrite({
    required List<Account> currentAccounts,
    required String? nextKey,
    required String operation,
  }) async {
    if (currentAccounts.isNotEmpty) {
      return currentAccounts;
    }
    final stored = await _accountsRepository.readWithStatus();
    if (!stored.isSuccess) {
      return currentAccounts;
    }
    final persistedAccounts = stored.data?.accounts ?? const <Account>[];
    if (persistedAccounts.isEmpty) {
      return currentAccounts;
    }
    if (kDebugMode) {
      LogManager.instance.info(
        'Session: restored_accounts_for_key_write',
        context: <String, Object?>{
          'operation': operation,
          'restoredAccountCount': persistedAccounts.length,
          'nextKey': nextKey,
        },
      );
    }
    return persistedAccounts;
  }

  Future<Account> _prepareAccount({
    required Uri baseUrl,
    required String personalAccessToken,
    required MemoApiVersion resolvedVersion,
    required InstanceProfile detectedProfile,
    bool? useLegacyApiOverride,
  }) async {
    final instanceProfile = InstanceProfile(
      version: detectedProfile.version.isEmpty
          ? resolvedVersion.versionString
          : detectedProfile.version,
      mode: detectedProfile.mode,
      instanceUrl: detectedProfile.instanceUrl,
      owner: detectedProfile.owner,
    );

    final api = MemoApiFacade.authenticated(
      baseUrl: baseUrl,
      personalAccessToken: personalAccessToken,
      version: resolvedVersion,
      logManager: LogManager.instance,
    );
    final user = await api.getCurrentUser();
    if (resolvedVersion.requiresVerifiedLogin) {
      if (user.name.trim().isEmpty) {
        throw const FormatException('Server did not return a current user.');
      }
      // Validate the authenticated read route before publication in every
      // build, even when the interactive write diagnostics are disabled.
      await api.verifyLoginMemoPage();
    }

    final normalizedBaseUrl = sanitizeUserBaseUrl(baseUrl);
    final accountKey =
        '${canonicalBaseUrlString(normalizedBaseUrl)}|${user.name}';

    final resolvedUseLegacyApiOverride =
        useLegacyApiOverride ?? resolvedVersion.defaultUseLegacyApi;
    final resolvedServerVersionOverride = resolvedVersion.versionString;

    return Account(
      key: accountKey,
      baseUrl: normalizedBaseUrl,
      personalAccessToken: personalAccessToken,
      user: user,
      instanceProfile: instanceProfile,
      useLegacyApiOverride: resolvedUseLegacyApiOverride,
      serverVersionOverride: resolvedServerVersionOverride,
    );
  }

  AppSessionState _applyConfirmedLoginProfile(
    AppSessionState current,
    Uri baseUrl,
    InstanceProfile profile,
  ) {
    final raw = profile.version.trim();
    if (raw.isEmpty) return current;
    final reported = parseMemoApiVersion(raw);
    final server = _routingEndpoint(baseUrl);
    var changed = false;
    final accounts = current.accounts
        .map((account) {
          if (_routingEndpoint(account.baseUrl) != server) return account;
          final saved = account.instanceProfile.version.trim();
          final fixed =
              parseMemoApiVersion(account.serverVersionOverride) ??
              parseMemoApiVersion(saved);
          if (fixed == null) return account;
          if (saved == raw ||
              (reported != null && reported == parseMemoApiVersion(saved))) {
            return account;
          }
          changed = true;
          return Account(
            key: account.key,
            baseUrl: account.baseUrl,
            personalAccessToken: account.personalAccessToken,
            user: account.user,
            instanceProfile: _mergeInstanceProfile(
              oldProfile: account.instanceProfile,
              newProfile: profile,
            ),
            useLegacyApiOverride: account.useLegacyApiOverride,
            serverVersionOverride: fixed.versionString,
          );
        })
        .toList(growable: false);
    return changed
        ? AppSessionState(accounts: accounts, currentKey: current.currentKey)
        : current;
  }

  Future<void> _persistVersionConflict({
    required Uri baseUrl,
    required InstanceProfile profile,
    required MemoApiVersion? selected,
    required AppSessionState current,
  }) async {
    final raw = profile.version.trim();
    final version = parseMemoApiVersion(raw);
    final endpoint = _routingEndpoint(baseUrl);
    final conflicts =
        raw.isNotEmpty &&
        (version == null ||
            (selected != null && selected != version) ||
            current.accounts.any((account) {
              if (_accountRoute(account).endpoint != endpoint) return false;
              try {
                return _resolveStoredAccountVersion(account) != version;
              } on FormatException {
                return true;
              }
            }));
    if (!conflicts && !_pendingBlocks.contains(endpoint)) return;
    if (_blockedEndpoints.contains(endpoint) &&
        !_pendingBlocks.contains(endpoint)) {
      return;
    }
    _pendingBlocks.add(endpoint);
    _setBlockedEndpoints({..._blockedEndpoints, endpoint});
    // Persist the rejection without changing any account, credential or key.
    await _writeSession(
      AccountsState(accounts: current.accounts, currentKey: current.currentKey),
    );
  }

  @override
  Future<void> addAccountWithPat({
    required Uri baseUrl,
    required String personalAccessToken,
    bool? useLegacyApiOverride,
    String? serverVersionOverride,
  }) async {
    await _connectAccount(
      baseUrl: baseUrl,
      serverVersionOverride: serverVersionOverride,
      personalAccessToken: personalAccessToken,
      useLegacyApiOverride: useLegacyApiOverride,
    );
  }

  @override
  Future<void> addAccountWithPassword({
    required Uri baseUrl,
    required String username,
    required String password,
    required bool useLegacyApi,
    String? serverVersionOverride,
  }) async {
    await _connectAccount(
      baseUrl: baseUrl,
      serverVersionOverride: serverVersionOverride,
      passwordCredentials: (username: username, password: password),
    );
  }

  @override
  Future<bool> connectAccount({
    required Uri baseUrl,
    required String? serverVersionOverride,
    ({String username, String password})? passwordCredentials,
    String? personalAccessToken,
    required Future<bool> Function(Account, InstanceProfile) beforePublish,
  }) => _connectAccount(
    baseUrl: baseUrl,
    serverVersionOverride: serverVersionOverride,
    passwordCredentials: passwordCredentials,
    personalAccessToken: personalAccessToken,
    beforePublish: beforePublish,
  );

  Future<bool> _connectAccount({
    required Uri baseUrl,
    required String? serverVersionOverride,
    ({String username, String password})? passwordCredentials,
    String? personalAccessToken,
    bool? useLegacyApiOverride,
    Future<bool> Function(Account, InstanceProfile)? beforePublish,
  }) async {
    if (_connecting) return false;
    _connecting = true;
    await _initialLoad;
    if (!mounted) return false;
    final previous =
        state.valueOrNull ??
        const AppSessionState(accounts: [], currentKey: null);
    state = const AsyncValue<AppSessionState>.loading().copyWithPrevious(state);
    Future<bool> Function()? revokeIssuedPat;
    var storedCandidate = false;
    try {
      if ((passwordCredentials == null) == (personalAccessToken == null)) {
        throw ArgumentError('Provide exactly one type of login credentials');
      }
      final selected = parseMemoApiVersion(
        _normalizeVersionOverride(serverVersionOverride),
      );
      final profile = await discoverMemoApiProfile(baseUrl);
      if (!mounted) return false;
      final storageError = _ref.read(appSessionStorageErrorProvider);
      if (storageError != null) {
        Error.throwWithStackTrace(storageError.error, storageError.stackTrace);
      }
      final current = state.valueOrNull ?? previous;
      await _persistVersionConflict(
        baseUrl: baseUrl,
        profile: profile,
        selected: selected,
        current: current,
      );
      if (!mounted) return false;
      var knownAccounts = current.accounts;
      if (profile.version.trim().isEmpty &&
          selected != null &&
          !selected.requiresVerifiedLogin) {
        // Legacy manual fallback must also honor storage if another window
        // updated the snapshot after this session loaded it.
        final stored = await _accountsRepository.readWithStatus();
        if (!mounted) return false;
        if (stored.isError) {
          Error.throwWithStackTrace(
            stored.error!,
            stored.stackTrace ?? StackTrace.current,
          );
        }
        _setBlockedEndpoints({
          ..._blockedEndpoints,
          ...?stored.data?.blockedApiEndpoints,
        });
        knownAccounts = [...?stored.data?.accounts, ...knownAccounts];
      }
      final version = _resolveLoginVersion(
        baseUrl,
        profile,
        selected,
        knownAccounts,
      );
      var token = personalAccessToken;
      if (passwordCredentials != null) {
        final signIn = await _signInWithPassword(
          baseUrl: baseUrl,
          username: passwordCredentials.username,
          password: passwordCredentials.password,
          version: version,
        );
        token = await _createTokenFromPasswordSignIn(
          baseUrl: baseUrl,
          signIn: signIn,
          version: version,
          onV031PatIssued: (revoke) => revokeIssuedPat = revoke,
        );
      }
      if (!mounted) return false;
      final candidate = await _prepareAccount(
        baseUrl: baseUrl,
        personalAccessToken: token!,
        useLegacyApiOverride: useLegacyApiOverride,
        resolvedVersion: version,
        detectedProfile: profile,
      );
      if (beforePublish == null || await beforePublish(candidate, profile)) {
        if (!mounted) return false;
        final confirmed = _applyConfirmedLoginProfile(
          state.valueOrNull ?? previous,
          baseUrl,
          profile,
        );
        final accounts = [...confirmed.accounts];
        final index = accounts.indexWhere((a) => a.key == candidate.key);
        if (index >= 0) {
          accounts[index] = candidate;
        } else {
          accounts.add(candidate);
        }
        final endpoint = _routingEndpoint(baseUrl);
        final blocked = _blockedEndpoints;
        final next = {...blocked}..remove(endpoint);
        // Commit the validated account and the release of its endpoint together.
        await _accountsRepository.write(
          AccountsState(
            accounts: accounts,
            currentKey: candidate.key,
            blockedApiEndpoints: next,
          ),
        );
        storedCandidate = true;
        _pendingBlocks.remove(endpoint);
        _pendingBlocks.removeAll(next);
        if (mounted) {
          state = AsyncValue.data(
            AppSessionState(accounts: accounts, currentKey: candidate.key),
          );
          _setBlockedEndpoints(next);
        }
        return true;
      }
    } catch (error, stack) {
      if (mounted) {
        state = AsyncValue<AppSessionState>.error(
          error,
          stack,
        ).copyWithPrevious(AsyncValue.data(state.valueOrNull ?? previous));
      }
      return false;
    } finally {
      final revoke = revokeIssuedPat;
      if (!storedCandidate && revoke != null) {
        try {
          if (!await revoke()) {
            LogManager.instance.warn(
              'Could not identify the PAT issued for this sign-in.',
            );
          }
        } catch (_) {
          LogManager.instance.warn(
            'Could not revoke the PAT issued for this sign-in.',
          );
        }
      }
      _connecting = false;
    }
    if (mounted) state = AsyncValue.data(state.valueOrNull ?? previous);
    return false;
  }

  @override
  Future<void> switchAccount(String accountKey) async {
    final current =
        state.valueOrNull ??
        const AppSessionState(accounts: [], currentKey: null);
    if (!current.accounts.any((a) => a.key == accountKey)) return;

    state = const AsyncValue<AppSessionState>.loading().copyWithPrevious(state);
    state = await AsyncValue.guard(() async {
      await _writeSession(
        AccountsState(accounts: current.accounts, currentKey: accountKey),
      );
      return AppSessionState(
        accounts: current.accounts,
        currentKey: accountKey,
      );
    });
  }

  @override
  Future<void> switchWorkspace(String workspaceKey) async {
    final current =
        state.valueOrNull ??
        const AppSessionState(accounts: [], currentKey: null);
    final key = workspaceKey.trim();
    if (key.isEmpty) return;
    final next = AppSessionState(accounts: current.accounts, currentKey: key);

    if (kDebugMode) {
      LogManager.instance.info(
        'Session: switch_workspace_start',
        context: <String, Object?>{
          'previousKey': current.currentKey,
          'nextKey': key,
          'accountCount': current.accounts.length,
        },
      );
    }

    // Optimistically switch workspace in memory first so local mode can start
    // even if secure storage is temporarily unavailable.
    state = AsyncValue.data(next);
    if (kDebugMode) {
      LogManager.instance.info(
        'Session: switch_workspace_memory_applied',
        context: <String, Object?>{'currentKey': state.valueOrNull?.currentKey},
      );
    }
    try {
      final accounts = await _resolveAccountsForKeyWrite(
        currentAccounts: current.accounts,
        nextKey: key,
        operation: 'switch_workspace',
      );
      if (mounted && current.accounts.isEmpty && accounts.isNotEmpty) {
        state = AsyncValue.data(
          AppSessionState(accounts: accounts, currentKey: key),
        );
      }
      await _writeSession(AccountsState(accounts: accounts, currentKey: key));
      if (kDebugMode) {
        LogManager.instance.info(
          'Session: switch_workspace_persisted',
          context: <String, Object?>{'currentKey': key},
        );
      }
    } catch (error, stackTrace) {
      LogManager.instance.warn(
        'Failed to persist workspace switch. Keeping in-memory session state.',
        error: error,
        stackTrace: stackTrace,
        context: {'workspaceKey': key},
      );
    }
  }

  @override
  Future<void> removeAccount(String accountKey) async {
    final current =
        state.valueOrNull ??
        const AppSessionState(accounts: [], currentKey: null);
    final accounts = current.accounts
        .where((a) => a.key != accountKey)
        .toList(growable: false);
    final nextKey = current.currentKey == accountKey
        ? (accounts.firstOrNull?.key)
        : current.currentKey;

    state = const AsyncValue<AppSessionState>.loading().copyWithPrevious(state);
    state = await AsyncValue.guard(() async {
      await _writeSession(
        AccountsState(accounts: accounts, currentKey: nextKey),
      );
      return AppSessionState(accounts: accounts, currentKey: nextKey);
    });
  }

  @override
  Future<void> refreshCurrentUser({bool ignoreErrors = true}) async {
    final startingState = state;
    if (startingState.isLoading) return;
    final current = startingState.valueOrNull;
    if (current == null) return;
    final account = current.currentAccount;
    if (account == null) return;

    try {
      final parsedVersion = _resolveMemoApiVersionForAccount(account: account);
      final api = MemoApiFacade.authenticated(
        baseUrl: account.baseUrl,
        personalAccessToken: account.personalAccessToken,
        version: parsedVersion,
        logManager: LogManager.instance,
      );
      final user = await api.getCurrentUser();
      if (!mounted || !identical(state, startingState)) return;
      var instanceProfile = account.instanceProfile;
      if (instanceProfile.version.trim().isEmpty) {
        try {
          instanceProfile = await api.getInstanceProfile();
        } catch (_) {}
      }

      // An older refresh must not restore credentials or routing superseded
      // by a login (or switch) while the HTTP request was in flight.
      if (!mounted || !identical(state, startingState)) return;
      final updatedAccount = Account(
        key: account.key,
        baseUrl: account.baseUrl,
        personalAccessToken: account.personalAccessToken,
        user: user,
        instanceProfile: instanceProfile,
        useLegacyApiOverride: account.useLegacyApiOverride,
        serverVersionOverride: account.serverVersionOverride,
      );
      final accounts = current.accounts
          .map((a) => a.key == account.key ? updatedAccount : a)
          .toList(growable: false);
      final next = AppSessionState(
        accounts: accounts,
        currentKey: current.currentKey,
      );
      state = AsyncValue.data(next);
      await _writeSession(
        AccountsState(accounts: accounts, currentKey: current.currentKey),
      );
    } catch (e) {
      if (!ignoreErrors) rethrow;
    }
  }

  MemoApiVersion _resolveMemoApiVersionForAccount({required Account account}) {
    if (_blockedEndpoints.contains(_accountRoute(account).endpoint)) {
      throw const FormatException('Account API version requires validation.');
    }
    return _resolveStoredAccountVersion(account);
  }

  @override
  bool isAccountApiRouteCurrent(Account account, MemoApiVersion version) {
    if (!mounted) return false;
    final route = _accountRoute(account);
    final saved = state.valueOrNull?.accounts
        .where((candidate) => _accountRoute(candidate) == route)
        .firstOrNull;
    if (saved == null ||
        saved.personalAccessToken != account.personalAccessToken) {
      return false;
    }
    try {
      return _resolveMemoApiVersionForAccount(account: saved) == version;
    } on FormatException {
      return false;
    }
  }

  MemoApiVersion _resolveStoredAccountVersion(Account account) {
    final manual = parseMemoApiVersion(account.serverVersionOverride);
    if (account.instanceProfile.version.trim().isNotEmpty) {
      return resolveDiscoveredMemoApiVersion(
        account.instanceProfile,
        selectedVersion: manual,
      );
    }
    if (manual != null && !manual.requiresVerifiedLogin) return manual;

    throw const FormatException(
      'No fixed API version selected. Please select version manually.',
    );
  }

  @override
  bool resolveUseLegacyApiForAccount({
    required Account account,
    required bool globalDefault,
  }) {
    final _ = globalDefault;
    final override = account.useLegacyApiOverride;
    if (override != null) {
      return override;
    }
    return _resolveMemoApiVersionForAccount(
      account: account,
    ).defaultUseLegacyApi;
  }

  @override
  InstanceProfile resolveEffectiveInstanceProfileForAccount({
    required Account account,
  }) {
    final version = _resolveMemoApiVersionForAccount(
      account: account,
    ).versionString;
    if (version == account.instanceProfile.version.trim()) {
      return account.instanceProfile;
    }
    return InstanceProfile(
      version: version,
      mode: account.instanceProfile.mode,
      instanceUrl: account.instanceProfile.instanceUrl,
      owner: account.instanceProfile.owner,
    );
  }

  @override
  String resolveEffectiveServerVersionForAccount({required Account account}) {
    return _resolveMemoApiVersionForAccount(account: account).versionString;
  }

  @override
  Future<void> setCurrentAccountUseLegacyApiOverride(bool value) async {
    final current = state.valueOrNull;
    final account = current?.currentAccount;
    if (current == null || account == null) {
      return;
    }
    if (account.useLegacyApiOverride == value) {
      return;
    }

    final updatedAccount = Account(
      key: account.key,
      baseUrl: account.baseUrl,
      personalAccessToken: account.personalAccessToken,
      user: account.user,
      instanceProfile: account.instanceProfile,
      useLegacyApiOverride: value,
      serverVersionOverride: account.serverVersionOverride,
    );
    final accounts = current.accounts
        .map((a) => a.key == account.key ? updatedAccount : a)
        .toList(growable: false);
    final next = AppSessionState(
      accounts: accounts,
      currentKey: current.currentKey,
    );

    state = AsyncValue.data(next);
    await _writeSession(
      AccountsState(accounts: accounts, currentKey: current.currentKey),
    );
  }

  @override
  Future<void> setCurrentAccountServerVersionOverride(String? version) async {
    final current = state.valueOrNull;
    final account = current?.currentAccount;
    if (current == null || account == null) {
      return;
    }

    final normalized = _normalizeVersionOverride(version);
    final derivedLegacyOverride = normalized == null
        ? account.useLegacyApiOverride
        : (parseMemoApiVersion(normalized)?.defaultUseLegacyApi ??
              account.useLegacyApiOverride);

    if (account.serverVersionOverride == normalized &&
        account.useLegacyApiOverride == derivedLegacyOverride) {
      return;
    }

    final updatedAccount = Account(
      key: account.key,
      baseUrl: account.baseUrl,
      personalAccessToken: account.personalAccessToken,
      user: account.user,
      instanceProfile: account.instanceProfile,
      useLegacyApiOverride: derivedLegacyOverride,
      serverVersionOverride: normalized,
    );
    final accounts = current.accounts
        .map((a) => a.key == account.key ? updatedAccount : a)
        .toList(growable: false);
    final next = AppSessionState(
      accounts: accounts,
      currentKey: current.currentKey,
    );

    state = AsyncValue.data(next);
    await _writeSession(
      AccountsState(accounts: accounts, currentKey: current.currentKey),
    );
  }

  @override
  Future<InstanceProfile> detectCurrentAccountInstanceProfile() async {
    final current = state.valueOrNull;
    final account = current?.currentAccount;
    if (current == null || account == null) {
      throw StateError('No current account');
    }

    final startingState = state;
    final profile = await discoverMemoApiProfile(account.baseUrl);
    if (!mounted || !identical(state, startingState) || _connecting) {
      return profile;
    }
    await _persistVersionConflict(
      baseUrl: account.baseUrl,
      profile: profile,
      selected: parseMemoApiVersion(account.serverVersionOverride),
      current: current,
    );
    if (!mounted || !identical(state, startingState) || _connecting) {
      return profile;
    }
    if (_blockedEndpoints.contains(_routingEndpoint(account.baseUrl))) {
      // Discovery alone is not account validation. Keep the old fixed route
      // until a successful account connection proves the replacement.
      return profile;
    }
    final mergedProfile = _mergeInstanceProfile(
      oldProfile: account.instanceProfile,
      newProfile: profile,
    );

    final updatedAccount = Account(
      key: account.key,
      baseUrl: account.baseUrl,
      personalAccessToken: account.personalAccessToken,
      user: account.user,
      instanceProfile: mergedProfile,
      useLegacyApiOverride: account.useLegacyApiOverride,
      serverVersionOverride: account.serverVersionOverride,
    );
    final accounts = current.accounts
        .map((a) => a.key == account.key ? updatedAccount : a)
        .toList(growable: false);
    final next = AppSessionState(
      accounts: accounts,
      currentKey: current.currentKey,
    );

    state = AsyncValue.data(next);
    await _writeSession(
      AccountsState(accounts: accounts, currentKey: current.currentKey),
    );
    return mergedProfile;
  }

  static InstanceProfile _mergeInstanceProfile({
    required InstanceProfile oldProfile,
    required InstanceProfile newProfile,
  }) {
    return InstanceProfile(
      version: newProfile.version.trim().isNotEmpty
          ? newProfile.version
          : oldProfile.version,
      mode: newProfile.mode.trim().isNotEmpty
          ? newProfile.mode
          : oldProfile.mode,
      instanceUrl: newProfile.instanceUrl.trim().isNotEmpty
          ? newProfile.instanceUrl
          : oldProfile.instanceUrl,
      owner: newProfile.owner.trim().isNotEmpty
          ? newProfile.owner
          : oldProfile.owner,
    );
  }

  static String? _normalizeVersionOverride(String? version) {
    final trimmed = (version ?? '').trim();
    if (trimmed.isEmpty) return null;
    final normalized = normalizeMemoApiVersion(trimmed);
    if (normalized.isEmpty) {
      throw const FormatException('Only API 0.21.0 ~ 0.31.0 are supported');
    }
    return normalized;
  }

  Future<MemoPasswordSignInResult> _signInWithPassword({
    required Uri baseUrl,
    required String username,
    required String password,
    required MemoApiVersion version,
  }) async {
    final usernameCandidates = _buildSignInUsernameCandidates(username);
    LogManager.instance.info(
      'Password sign-in start',
      context: <String, Object?>{
        'baseUrl': canonicalBaseUrlString(baseUrl),
        'version': version.versionString,
        'usernameCandidateCount': usernameCandidates.length,
      },
    );

    for (
      var candidateIndex = 0;
      candidateIndex < usernameCandidates.length;
      candidateIndex++
    ) {
      final signInUsername = usernameCandidates[candidateIndex];
      final hasNextCandidate = candidateIndex < usernameCandidates.length - 1;

      try {
        final result = await MemoApiFacade.passwordSignIn(
          baseUrl: baseUrl,
          username: signInUsername,
          password: password,
          version: version,
        );
        LogManager.instance.info(
          'Password sign-in success',
          context: <String, Object?>{
            'endpoint': result.endpoint.label,
            'user': result.user.name,
            'hasAccessToken': result.accessToken?.isNotEmpty ?? false,
          },
        );
        return result;
      } on DioException catch (e) {
        LogManager.instance.warn(
          'Password sign-in failed',
          error: e,
          context: <String, Object?>{
            'status': e.response?.statusCode,
            'message': _extractDioMessage(e),
            'url': e.requestOptions.uri.toString(),
          },
        );
        if (hasNextCandidate && _shouldTryNextUsernameCandidate(e)) {
          LogManager.instance.warn(
            'Password sign-in retry with normalized username',
            context: <String, Object?>{
              'candidateIndex': candidateIndex + 2,
              'candidateCount': usernameCandidates.length,
            },
          );
          continue;
        }
        rethrow;
      } catch (e, stackTrace) {
        LogManager.instance.error(
          'Password sign-in failed',
          error: e,
          stackTrace: stackTrace,
        );
        rethrow;
      }
    }

    throw StateError('Unable to sign in');
  }

  Future<String> _createTokenFromPasswordSignIn({
    required Uri baseUrl,
    required MemoPasswordSignInResult signIn,
    required MemoApiVersion version,
    required void Function(Future<bool> Function()) onV031PatIssued,
  }) async {
    final bearerToken = (signIn.accessToken ?? '').trim();
    final sessionCookie = (signIn.sessionCookie ?? '').trim();

    if ((version == MemoApiVersion.v021 || version == MemoApiVersion.v023) &&
        bearerToken.isNotEmpty) {
      LogManager.instance.debug(
        'Use sign-in access token directly',
        context: <String, Object?>{
          'baseUrl': canonicalBaseUrlString(baseUrl),
          'user': signIn.user.name,
          'version': version.versionString,
        },
      );
      return bearerToken;
    }

    final description = _kPasswordLoginTokenDescription;
    final userName = signIn.user.name;

    Future<String> createViaApi(MemosApi api) {
      return api.createUserAccessToken(
        userName: userName,
        description: description,
        expiresInDays: 0,
      );
    }

    if (version == MemoApiVersion.v025) {
      if (sessionCookie.isNotEmpty) {
        final api = MemoApiFacade.sessionAuthenticated(
          baseUrl: baseUrl,
          sessionCookie: sessionCookie,
          version: version,
          logManager: LogManager.instance,
        );
        LogManager.instance.debug(
          'Create access token (session cookie)',
          context: <String, Object?>{
            'baseUrl': canonicalBaseUrlString(baseUrl),
            'user': userName,
            'version': version.versionString,
          },
        );
        return createViaApi(api);
      }

      if (bearerToken.isNotEmpty) {
        final api = MemoApiFacade.authenticated(
          baseUrl: baseUrl,
          personalAccessToken: bearerToken,
          version: version,
          logManager: LogManager.instance,
        );
        LogManager.instance.debug(
          'Create access token (bearer)',
          context: <String, Object?>{
            'baseUrl': canonicalBaseUrlString(baseUrl),
            'user': userName,
            'version': version.versionString,
          },
        );
        return createViaApi(api);
      }

      throw StateError('Missing auth credential for access token creation');
    }

    if (bearerToken.isEmpty) {
      throw StateError('Missing access token for access token creation');
    }

    final api = MemoApiFacade.authenticated(
      baseUrl: baseUrl,
      personalAccessToken: bearerToken,
      version: version,
      logManager: LogManager.instance,
    );
    LogManager.instance.debug(
      'Create access token (bearer)',
      context: <String, Object?>{
        'baseUrl': canonicalBaseUrlString(baseUrl),
        'user': userName,
        'version': version.versionString,
      },
    );
    if (version == MemoApiVersion.v031) {
      final issued = await api.createPersonalAccessToken(
        userName: userName,
        description: description,
        expiresInDays: 0,
      );
      onV031PatIssued(
        () => api.revokeV031IssuedPat(
          issuedName: issued.personalAccessToken.name,
          signedInUser: userName,
        ),
      );
      return issued.token;
    }
    return createViaApi(api);
  }
}

extension _FirstOrNullAccountExt<T> on List<T> {
  T? get firstOrNull => isEmpty ? null : first;
}

const String _kPasswordLoginTokenDescription = 'MemoFlow (password login)';

List<String> _buildSignInUsernameCandidates(String username) {
  final raw = username.trim();
  if (raw.isEmpty) return const <String>[];

  final candidates = <String>[raw];
  void add(String value) {
    final normalized = value.trim();
    if (normalized.isEmpty) return;
    if (!candidates.contains(normalized)) {
      candidates.add(normalized);
    }
  }

  if (raw.startsWith('users/') && raw.length > 'users/'.length) {
    add(raw.substring('users/'.length));
  }
  final slashIndex = raw.lastIndexOf('/');
  if (slashIndex > 0 && slashIndex < raw.length - 1) {
    add(raw.substring(slashIndex + 1));
  }
  final atIndex = raw.indexOf('@');
  if (atIndex > 0) {
    add(raw.substring(0, atIndex));
  }
  add(raw.toLowerCase());
  return candidates;
}

bool _shouldTryNextUsernameCandidate(DioException e) {
  final status = e.response?.statusCode;
  if (status == null) return false;
  if (status != 400 && status != 401) return false;
  final message = _extractDioMessage(e).toLowerCase();
  if (message.isEmpty) return false;
  return message.contains('user not found') ||
      message.contains('unmatched username') ||
      message.contains('unmatched email') ||
      message.contains('incorrect login credentials');
}

String _extractDioMessage(DioException e) {
  final data = e.response?.data;
  if (data is Map) {
    final message = data['message'] ?? data['error'] ?? data['detail'];
    if (message is String && message.trim().isNotEmpty) return message.trim();
  } else if (data is String) {
    final trimmed = data.trim();
    if (trimmed.isNotEmpty) return trimmed;
  }
  return '';
}
