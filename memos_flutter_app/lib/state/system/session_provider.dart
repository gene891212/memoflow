import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/desktop_runtime_role.dart';
import '../../core/storage_read.dart';
import '../../data/api/memo_api_discovery.dart';
import '../../data/api/memo_api_facade.dart';
import '../../data/api/memo_api_version.dart';
import '../../data/api/memo_login_dispatch.dart';
import '../../data/api/memos_api.dart';
import '../../data/api/password_sign_in_api.dart';
import '../../data/logs/log_manager.dart';
import '../../data/models/account.dart';
import '../../data/models/instance_profile.dart';
import '../../data/models/user.dart';
import '../../data/repositories/accounts_repository.dart';
import '../../data/repositories/ephemeral_secure_storage.dart';
import '../../data/repositories/queued_secure_storage.dart';
import '../../data/repositories/windows_locked_secure_storage.dart';
import '../../core/url.dart';
import '../../core/uid.dart';
import '../../core/debug_ephemeral_storage.dart';
import 'account_identity.dart';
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

/// A rejection this window decided but could not store yet. It blocks this
/// window until it is stored or a newer answer of the server retracts it.
/// [basis] is the stored state it was decided on; null once that state has
/// changed, after which only a fresh discovery of [baseUrl] settles it.
typedef _PendingRoutingRejection = ({
  AccountsState? basis,
  ApiRoutingRejection rejection,
  Uri baseUrl,
});

/// What a discovered server version means for the routes saved for one
/// endpoint. [selected] is the manual selection of the attempt, if any.
class _VersionEvidence {
  _VersionEvidence(InstanceProfile profile, this.selected)
    : raw = profile.version.trim(),
      version = parseMemoApiVersion(profile.version.trim());

  final String raw;
  final MemoApiVersion? version;
  final MemoApiVersion? selected;

  bool conflicts(Iterable<Account> accounts) =>
      raw.isNotEmpty &&
      (version == null ||
          accounts.any(
            (account) => !_accountMatchesVersion(account, version!),
          ) ||
          (accounts.isEmpty && selected != null && selected != version));

  bool keepExisting(ApiRoutingRejection? existing) =>
      existing != null &&
      version != null &&
      (existing.compatibleVersion == version!.versionString ||
          (existing.compatibleVersion.isEmpty &&
              (selected == null || selected == version)));

  ApiRoutingRejection newRejection(
    ApiRoutingRejection? existing,
    Iterable<Account> accounts,
  ) => (
    revision: generateUid(),
    // Earlier incompatible evidence cannot be weakened by discovery alone.
    compatibleVersion: existing == null && accounts.isNotEmpty
        ? version?.versionString ?? ''
        : '',
  );
}

const _emptyAccountsState = AccountsState(accounts: [], currentKey: null);

String _routingEndpoint(Uri baseUrl) =>
    canonicalBaseUrlString(sanitizeUserBaseUrl(baseUrl).replace(userInfo: ''));

_AccountRoute _accountRoute(Account account) =>
    (endpoint: _routingEndpoint(account.baseUrl), accountKey: account.key);

final _apiRoutingRejectionsProvider =
    StateProvider<Map<String, ApiRoutingRejection>>((_) => const {});

/// Also observed by the desktop window bridge: a rejection need not change
/// the selected workspace key.
final sessionApiRoutingCommitProvider = StateProvider<int>((_) => 0);

final currentAccountApiRoutingBlockedProvider = Provider<bool>((ref) {
  final account = ref.watch(
    appSessionProvider.select((s) => s.valueOrNull?.currentAccount),
  );
  if (account == null) return false;
  final rejection = ref.watch(
    _apiRoutingRejectionsProvider.select(
      (records) => records[_routingEndpoint(account.baseUrl)],
    ),
  );
  return ref.watch(appSessionStorageErrorProvider) != null ||
      _rejectsAccount(rejection, account);
});

bool _rejectsAccount(ApiRoutingRejection? rejection, Account account) =>
    rejection != null &&
    (rejection.compatibleVersion.isEmpty ||
        !_accountMatchesVersion(
          account,
          parseMemoApiVersion(rejection.compatibleVersion),
        ));

bool _accountMatchesVersion(Account account, MemoApiVersion? version) {
  if (version == null) return false;
  try {
    return _resolveStoredAccountVersion(account) == version;
  } on FormatException {
    return false;
  }
}

/// The API versions the app would route [endpoint] through right now with
/// [snapshot]: saved accounts there that the endpoint's rejection does not
/// exclude. Accounts without a resolvable fixed version cannot route at all.
Set<MemoApiVersion> _effectiveEndpointVersions(
  AccountsState snapshot,
  String endpoint,
) {
  final rejection = snapshot.apiRoutingRejections[endpoint];
  final versions = <MemoApiVersion>{};
  for (final account in snapshot.accounts) {
    if (_routingEndpoint(account.baseUrl) != endpoint ||
        _rejectsAccount(rejection, account)) {
      continue;
    }
    try {
      versions.add(_resolveStoredAccountVersion(account));
    } on FormatException {
      continue;
    }
  }
  return versions;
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

abstract class AppSessionController
    extends StateNotifier<AsyncValue<AppSessionState>> {
  AppSessionController(super.state);

  /// Verify the candidate with the discovery from this attempt before it is
  /// written to storage or exposed to session consumers.
  /// [onVersionResolved] observes the admitted route before authentication.
  /// [confirmUnverifiedVersion] is asked next, and only when discovery reports
  /// a release newer than every verified one; false ends the attempt before
  /// any credential is sent. [undetectedVersionFallback] is the family to use
  /// when nothing was selected and the server discloses no version.
  /// [passwordCredentials] and [personalAccessToken] are accepted for every
  /// family on every platform; a PAT the caller supplies is used as is and is
  /// never revoked by a failed attempt.
  /// For the calendar pilot, [onCommitStarted] runs synchronously under the storage lease
  /// after the last cancellation check. The caller must no longer offer cancel
  /// until this future completes; that attempt now owns the write.
  Future<bool> connectAccount({
    required Uri baseUrl,
    required String? serverVersionOverride,
    ({String username, String password})? passwordCredentials,
    String? personalAccessToken,
    required Future<bool> Function(Account, InstanceProfile) beforePublish,
    bool Function()? isLoginActive,
    void Function(MemoApiVersion)? onVersionResolved,
    void Function()? onCommitStarted,
    String? undetectedVersionFallback,
    Future<bool> Function(String reportedVersion)? confirmUnverifiedVersion,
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
    await _initialLoad;
    if (!mounted) return;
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

    await _switchSessionKey(current, nextKey, optimistic: false);
  }

  final AccountsRepository _accountsRepository;
  final Ref _ref;
  late final Future<void> _initialLoad;
  final _pendingRejections = <String, _PendingRoutingRejection>{};
  Timer? _pendingRejectionRetry;
  int _pendingRejectionRetryFailures = 0;
  bool _settlingPendingRejections = false;
  bool _settlePendingRejectionsAgain = false;
  bool _connecting = false;

  @override
  void dispose() {
    _pendingRejectionRetry?.cancel();
    super.dispose();
  }

  Map<String, ApiRoutingRejection> get _rejections =>
      _ref.read(_apiRoutingRejectionsProvider);

  void _adoptRejections(Map<String, ApiRoutingRejection> stored) {
    final combined = _combineRejections(stored, {
      for (final entry in _pendingRejections.entries)
        entry.key: entry.value.rejection,
    });
    if (!mapEquals(combined, _rejections)) {
      _ref.read(_apiRoutingRejectionsProvider.notifier).state =
          Map.unmodifiable(combined);
    }
  }

  // When two observations disagree, do not let either snapshot release a
  // route until the matching account snapshot has also been published.
  Map<String, ApiRoutingRejection> _combineRejections(
    Map<String, ApiRoutingRejection> previous,
    Map<String, ApiRoutingRejection> newer,
  ) => {
    ...previous,
    for (final entry in newer.entries)
      entry.key:
          previous[entry.key] != null &&
              previous[entry.key]?.compatibleVersion !=
                  entry.value.compatibleVersion
          ? (revision: entry.value.revision, compatibleVersion: '')
          : entry.value,
  };

  void _primeRejections(Map<String, ApiRoutingRejection> stored) =>
      _adoptRejections(_combineRejections(_rejections, stored));

  /// Every fresh read of the shared state passes here. A rejection this
  /// window could not store keeps blocking it when the endpoint's stored
  /// accounts or rejection have changed meanwhile: whether another window
  /// verified a login or only changed an unrelated field cannot be told from
  /// the stored state, so the server is asked again.
  void _observeRoutingSnapshot(AccountsState? stored) {
    final latest = stored ?? _emptyAccountsState;
    var overtaken = false;
    for (final endpoint in _pendingRejections.keys.toList()) {
      final pending = _pendingRejections[endpoint]!;
      if (latest.apiRoutingRejections[endpoint] == pending.rejection) {
        _pendingRejections.remove(endpoint);
        continue;
      }
      final basis = pending.basis;
      if (basis != null && !_sameEndpointRouting(endpoint, basis, latest)) {
        _pendingRejections[endpoint] = (
          basis: null,
          rejection: pending.rejection,
          baseUrl: pending.baseUrl,
        );
        overtaken = true;
      }
    }
    _primeRejections(latest.apiRoutingRejections);
    if (overtaken) _schedulePendingRejectionRetry(now: true);
  }

  void _markRoutingCommitted() {
    _ref.read(sessionApiRoutingCommitProvider.notifier).state++;
  }

  // Other windows learn of a rejection only from storage. One that is not
  // stored is settled without waiting for this window to be used: at once
  // when its basis was overtaken, otherwise at a growing interval.
  void _schedulePendingRejectionRetry({bool now = false}) {
    if (!mounted || _pendingRejections.isEmpty) return;
    if (_settlingPendingRejections) {
      _settlePendingRejectionsAgain |= now;
      return;
    }
    if (_pendingRejectionRetry != null) {
      if (!now) return;
      _pendingRejectionRetry!.cancel();
    }
    final delay = now
        ? Duration.zero
        : Duration(seconds: 1 << _pendingRejectionRetryFailures.clamp(0, 6));
    _pendingRejectionRetry = Timer(delay, () async {
      _pendingRejectionRetry = null;
      if (!mounted) return;
      _settlingPendingRejections = true;
      _settlePendingRejectionsAgain = false;
      var settled = false;
      try {
        settled = await _settlePendingRejections();
        if (settled) _pendingRejectionRetryFailures = 0;
      } catch (_) {
        // Storage, the network or the server's answer was of no use: the
        // window stays blocked and tries again later.
        _pendingRejectionRetryFailures++;
      } finally {
        _settlingPendingRejections = false;
      }
      _schedulePendingRejectionRetry(
        now: settled && _settlePendingRejectionsAgain,
      );
    });
  }

  /// Stores each pending rejection whose basis still stands and decides the
  /// others anew, each endpoint on its own. Throws, after trying them all,
  /// when one could not be settled; false when a login of this window has to
  /// finish first.
  Future<bool> _settlePendingRejections() async {
    (Object, StackTrace)? failure;
    for (final endpoint in _pendingRejections.keys.toList()) {
      final pending = _pendingRejections[endpoint];
      if (pending == null) continue;
      if (_connecting) return false;
      try {
        final basis = pending.basis;
        if (basis != null) {
          var written = false;
          final snapshot = await _accountsRepository.update((latest) {
            final stored = latest ?? _emptyAccountsState;
            written = _sameEndpointRouting(endpoint, basis, stored);
            return written
                ? stored.withApiRoutingRejections({
                    ...stored.apiRoutingRejections,
                    endpoint: pending.rejection,
                  })
                : latest;
          });
          if (!mounted) return true;
          // An overtaken basis is marked here and decided anew below.
          _observeRoutingSnapshot(snapshot);
          if (written) {
            _markRoutingCommitted();
            continue;
          }
        }
        await _redecidePendingRejection(endpoint);
      } catch (error, stackTrace) {
        failure ??= (error, stackTrace);
      }
      if (!mounted) return true;
    }
    if (failure != null) Error.throwWithStackTrace(failure.$1, failure.$2);
    return true;
  }

  /// The stored state changed after [endpoint] was rejected. Asks the server
  /// again, without credentials, and judges its answer against what is stored
  /// now: the rejection is stored, or it gives way.
  Future<void> _redecidePendingRejection(String endpoint) async {
    final pending = _pendingRejections[endpoint];
    if (pending == null) return;
    final startingState = state;
    final read = await _accountsRepository.readWithStatus();
    if (read.isError) {
      Error.throwWithStackTrace(
        read.error!,
        read.stackTrace ?? StackTrace.current,
      );
    }
    final before = read.data ?? _emptyAccountsState;
    final evidence = _VersionEvidence(
      await discoverMemoApiProfile(pending.baseUrl),
      null,
    );
    if (!mounted) return;
    if (evidence.raw.isEmpty) {
      throw const FormatException('Fresh server version metadata is required.');
    }

    var overtaken = false;
    ApiRoutingRejection? rejection;
    final snapshot =
        await _accountsRepository.update((latest) {
          final stored = latest ?? _emptyAccountsState;
          // A login of this window decides its endpoint itself.
          overtaken =
              _connecting || !_sameEndpointRouting(endpoint, before, stored);
          if (overtaken) return latest;
          final accounts = _accountsAt(stored, endpoint);
          final existing = stored.apiRoutingRejections[endpoint];
          if (!evidence.conflicts(accounts) ||
              evidence.keepExisting(existing)) {
            return latest;
          }
          rejection = evidence.newRejection(existing, accounts);
          return stored.withApiRoutingRejections({
            ...stored.apiRoutingRejections,
            endpoint: rejection!,
          });
        }) ??
        _emptyAccountsState;
    if (!mounted) return;
    if (overtaken) {
      throw StateError('Server routing changed during discovery.');
    }
    if (rejection != null) {
      if (identical(_pendingRejections[endpoint], pending)) {
        _pendingRejections.remove(endpoint);
      }
      _observeRoutingSnapshot(snapshot);
      _markRoutingCommitted();
      return;
    }
    // The server no longer contradicts what is stored, or the stored
    // rejection already says so. Release this window only together with the
    // stored accounts it will route with.
    if (_connecting ||
        !identical(state, startingState) ||
        !identical(_pendingRejections[endpoint], pending)) {
      throw StateError('This window moved on; decide again.');
    }
    _pendingRejections.remove(endpoint);
    _publishSnapshot(snapshot);
  }

  void _publishSnapshot(AccountsState stored) {
    _observeRoutingSnapshot(stored);
    state = AsyncValue.data(
      AppSessionState(accounts: stored.accounts, currentKey: stored.currentKey),
    );
    _adoptRejections(stored.apiRoutingRejections);
    _setStorageError(null);
  }

  // Secure storage deserializes fresh Account instances for every window.
  // Compare payloads without logging credentials or accepting stale routes.
  bool _sameAccounts(Iterable<Account> before, Iterable<Account> after) =>
      jsonEncode(before.map((a) => a.toJson()).toList()) ==
      jsonEncode(after.map((a) => a.toJson()).toList());

  Iterable<Account> _accountsAt(AccountsState snapshot, String endpoint) =>
      snapshot.accounts.where(
        (account) => _accountRoute(account).endpoint == endpoint,
      );

  bool _sameEndpointRouting(
    String endpoint,
    AccountsState before,
    AccountsState after,
  ) =>
      before.apiRoutingRejections[endpoint]?.revision ==
          after.apiRoutingRejections[endpoint]?.revision &&
      _sameAccounts(
        _accountsAt(before, endpoint),
        _accountsAt(after, endpoint),
      );

  Future<void> _writeSession(
    AppSessionState previous,
    AppSessionState next,
  ) async {
    final request = state;
    await _initialLoad;
    if (!mounted || !identical(state, request)) return;
    final stored = (await _accountsRepository.update((latest) {
      if (latest != null &&
          !_sameAccounts(latest.accounts, previous.accounts)) {
        return latest;
      }
      return AccountsState(
        accounts: next.accounts,
        currentKey: latest != null && latest.currentKey != previous.currentKey
            ? latest.currentKey
            : next.currentKey,
        apiRoutingRejections: latest?.apiRoutingRejections ?? const {},
      );
    }))!;
    if (!mounted) return;
    _observeRoutingSnapshot(stored);
    if (identical(state, request)) _publishSnapshot(stored);
  }

  Future<AccountsState?> _readRoutingSnapshot({
    void Function()? checkCurrent,
  }) async {
    final result = await _accountsRepository.readWithStatus();
    checkCurrent?.call();
    if (mounted) {
      if (result.isError) {
        _setStorageError(
          StorageLoadError(
            source: 'session',
            error: result.error!,
            stackTrace: result.stackTrace ?? StackTrace.current,
          ),
        );
      } else {
        _observeRoutingSnapshot(result.data);
      }
    }
    if (result.isError) {
      Error.throwWithStackTrace(
        result.error!,
        result.stackTrace ?? StackTrace.current,
      );
    }
    return result.data;
  }

  /// [routing] is the shared state this attempt read and, where it had to,
  /// wrote. What this window remembers from before plays no part: another
  /// window may have removed an account or cleared a rejection since.
  MemoApiVersion _resolveLoginVersion(
    Uri baseUrl,
    InstanceProfile profile,
    MemoApiVersion? selected,
    AccountsState routing,
  ) {
    final endpoint = _routingEndpoint(baseUrl);
    if (profile.version.trim().isEmpty) {
      // A rejection of this window that is not stored yet counts as well.
      if (routing.apiRoutingRejections.containsKey(endpoint) ||
          _pendingRejections.containsKey(endpoint)) {
        throw const FormatException(
          'Fresh server version metadata is required.',
        );
      }
      for (final account in routing.accounts) {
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
      if (!result.isError) {
        _observeRoutingSnapshot(result.data);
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
      if (result.isEmpty) {
        state = const AsyncValue.data(
          AppSessionState(accounts: [], currentKey: null),
        );
        _adoptRejections(const {});
        _setStorageError(null);
        return;
      }
      final stored = result.data!;
      _publishSnapshot(stored);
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

  Future<void> _switchSessionKey(
    AppSessionState current,
    String? nextKey, {
    required bool optimistic,
  }) async {
    final request = optimistic
        ? AsyncValue.data(
            AppSessionState(accounts: current.accounts, currentKey: nextKey),
          )
        : const AsyncValue<AppSessionState>.loading().copyWithPrevious(state);
    state = request;
    try {
      // A key-only write must never re-save the account or routing snapshot
      // from a window that was opened before the latest account validation.
      final stored = (await _accountsRepository.update(
        (latest) => AccountsState(
          accounts: latest?.accounts ?? current.accounts,
          currentKey: nextKey,
          apiRoutingRejections: latest?.apiRoutingRejections ?? const {},
        ),
      ))!;
      if (!mounted) return;
      _observeRoutingSnapshot(stored);
      if (!identical(state, request)) return;
      _publishSnapshot(stored);
    } catch (error, stack) {
      if (!mounted || !identical(state, request)) return;
      if (optimistic) {
        LogManager.instance.warn(
          'Session: workspace key was not persisted.',
          error: error,
          stackTrace: stack,
        );
      } else {
        // Without a fresh snapshot do not publish the requested remote route.
        _setStorageError(
          StorageLoadError(source: 'session', error: error, stackTrace: stack),
        );
        state = AsyncValue<AppSessionState>.error(
          error,
          stack,
        ).copyWithPrevious(AsyncValue.data(current));
      }
    }
  }

  Future<Account> _prepareAccount({
    required Future<void> Function() checkCurrent,
    String? expectedUserName,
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
      serverVersion: instanceProfile.version,
      logManager: LogManager.instance,
    );
    await checkCurrent();
    final user = await api.getCurrentUser();
    if (expectedUserName != null && user.name != expectedUserName) {
      throw const FormatException(
        'Sign-in and persistent session users differ.',
      );
    }
    if (resolvedVersion.requiresVerifiedLogin) {
      if (user.name.trim().isEmpty) {
        throw const FormatException('Server did not return a current user.');
      }
      // Validate the authenticated read route before publication in every
      // build, even when the interactive write diagnostics are disabled.
      await checkCurrent();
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
          if (saved == raw) return account;
          if (reported != null && reported == parseMemoApiVersion(saved)) {
            // Same route family, another release (upgrade, rollback, or a
            // sibling account saved earlier): keep the route and refresh only
            // the exact version that capabilities are derived from.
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
              serverVersionOverride: account.serverVersionOverride,
            );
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

  /// [onSuperseded] receives the stored state when another window changed
  /// this endpoint while discovery ran; the caller adopts it instead of
  /// keeping what it remembered.
  Future<AccountsState> _persistVersionConflict({
    void Function()? checkCurrent,
    required void Function(AccountsState latest) onSuperseded,
    required Uri baseUrl,
    required InstanceProfile profile,
    required MemoApiVersion? selected,
    required AccountsState? beforeDiscovery,
    required AppSessionState current,
  }) async {
    final evidence = _VersionEvidence(profile, selected);
    final conflicts = evidence.conflicts;
    final keepExisting = evidence.keepExisting;
    final newRejection = evidence.newRejection;
    final endpoint = _routingEndpoint(baseUrl);
    final fallback = AccountsState(
      accounts: current.accounts,
      currentKey: current.currentKey,
    );
    final previous = beforeDiscovery?.apiRoutingRejections[endpoint];
    Iterable<Account> accountsAt(AccountsState snapshot) =>
        _accountsAt(snapshot, endpoint);
    void rememberPending(ApiRoutingRejection next, AccountsState stored) {
      _pendingRejections[endpoint] = (
        basis: stored,
        rejection: next,
        baseUrl: baseUrl,
      );
      if (mounted) _primeRejections(stored.apiRoutingRejections);
    }

    var wroteRejection = false;
    final AccountsState snapshot;
    try {
      snapshot =
          await _accountsRepository.update((latest) {
            checkCurrent?.call();
            final stored = latest ?? fallback;
            final existing = stored.apiRoutingRejections[endpoint];
            if ((checkCurrent != null &&
                    stored.currentKey !=
                        (beforeDiscovery ?? fallback).currentKey) ||
                existing?.revision != previous?.revision ||
                !_sameAccounts(
                  accountsAt(beforeDiscovery ?? fallback),
                  accountsAt(stored),
                )) {
              if (mounted) _primeRejections(stored.apiRoutingRejections);
              throw _DiscoverySuperseded(stored);
            }
            final accounts = accountsAt(stored);
            final hasConflict = conflicts(accounts);
            // One whose basis was overtaken is not written from here: it is
            // decided anew by [_redecidePendingRejection].
            final unstored = _pendingRejections[endpoint];
            final basis = unstored?.basis;
            final pending =
                basis != null && _sameEndpointRouting(endpoint, basis, stored)
                ? unstored!.rejection
                : null;
            if (pending == null && (!hasConflict || keepExisting(existing))) {
              return latest;
            }
            final next = hasConflict
                ? newRejection(existing, accounts)
                : _combineRejections(stored.apiRoutingRejections, {
                    endpoint: pending!,
                  })[endpoint]!;
            rememberPending(next, stored);
            wroteRejection = true;
            return stored.withApiRoutingRejections({
              ...stored.apiRoutingRejections,
              endpoint: next,
            });
          }) ??
          fallback;
    } on _DiscoverySuperseded catch (superseded) {
      onSuperseded(superseded.latest);
      throw const FormatException(
        'Server routing changed during discovery; retry.',
      );
    } on _LoginSuperseded {
      rethrow;
    } catch (_) {
      // The rejection stays in this window only; keep trying to store it,
      // also when this attempt has since been cancelled.
      try {
        checkCurrent?.call();
        // A failed transaction may not even have reached its transform.
        // Retain confirmed evidence in this session, without claiming it
        // reached disk.
        final known = beforeDiscovery ?? fallback;
        final accounts = accountsAt(known);
        if (!wroteRejection && conflicts(accounts) && !keepExisting(previous)) {
          rememberPending(newRejection(previous, accounts), known);
        }
      } finally {
        _schedulePendingRejectionRetry();
      }
      rethrow;
    }
    if (_pendingRejections[endpoint]?.rejection ==
        snapshot.apiRoutingRejections[endpoint]) {
      _pendingRejections.remove(endpoint);
    }
    if (mounted) {
      _observeRoutingSnapshot(snapshot);
      if (wroteRejection) _markRoutingCommitted();
    }
    return snapshot;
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
    bool Function()? isLoginActive,
    void Function(MemoApiVersion)? onVersionResolved,
    void Function()? onCommitStarted,
    String? undetectedVersionFallback,
    Future<bool> Function(String reportedVersion)? confirmUnverifiedVersion,
  }) => _connectAccount(
    baseUrl: baseUrl,
    serverVersionOverride: serverVersionOverride,
    passwordCredentials: passwordCredentials,
    personalAccessToken: personalAccessToken,
    beforePublish: beforePublish,
    isLoginActive: isLoginActive,
    onVersionResolved: onVersionResolved,
    onCommitStarted: onCommitStarted,
    undetectedVersionFallback: undetectedVersionFallback,
    confirmUnverifiedVersion: confirmUnverifiedVersion,
  );

  Future<bool> _connectAccount({
    required Uri baseUrl,
    required String? serverVersionOverride,
    ({String username, String password})? passwordCredentials,
    String? personalAccessToken,
    bool? useLegacyApiOverride,
    Future<bool> Function(Account, InstanceProfile)? beforePublish,
    bool Function()? isLoginActive,
    void Function(MemoApiVersion)? onVersionResolved,
    void Function()? onCommitStarted,
    String? undetectedVersionFallback,
    Future<bool> Function(String reportedVersion)? confirmUnverifiedVersion,
  }) async {
    if (_connecting) return false;
    _connecting = true;
    await _initialLoad;
    if (!mounted || isLoginActive?.call() == false) {
      _connecting = false;
      return false;
    }
    final previous =
        state.valueOrNull ??
        const AppSessionState(accounts: [], currentKey: null);
    final request = const AsyncValue<AppSessionState>.loading()
        .copyWithPrevious(state);
    state = request;
    var commitStarted = false;
    bool isCurrent() =>
        mounted &&
        identical(state, request) &&
        (commitStarted || isLoginActive?.call() != false);
    void requireCurrent() {
      if (!isCurrent()) throw const _LoginSuperseded();
    }

    Future<bool> Function()? revokeIssuedPat;
    var cleanupWithheld = false;
    AsyncValue<AppSessionState>? reportedFailure;
    var storedCandidate = false;
    AccountsState? supersedingSnapshot;
    try {
      if ((passwordCredentials == null) == (personalAccessToken == null)) {
        throw ArgumentError('Provide exactly one type of login credentials');
      }
      final requested = parseMemoApiVersion(
        _normalizeVersionOverride(serverVersionOverride),
      );
      final beforeDiscovery = await _readRoutingSnapshot(
        checkCurrent: requireCurrent,
      );
      requireCurrent();
      final profile = await discoverMemoApiProfile(baseUrl);
      requireCurrent();
      // Automatic detection takes the family from discovery. Only a server
      // that discloses no version is treated as if the fallback had been
      // selected, with every rule of a manual selection.
      final selected =
          requested ??
          (profile.version.trim().isEmpty
              ? parseMemoApiVersion(
                  _normalizeVersionOverride(undetectedVersionFallback),
                )
              : null);
      final current = state.valueOrNull ?? previous;
      final routing = await _persistVersionConflict(
        checkCurrent: requireCurrent,
        // Published with the failure below, once this attempt has ended.
        onSuperseded: (latest) => supersedingSnapshot = latest,
        baseUrl: baseUrl,
        profile: profile,
        selected: selected,
        beforeDiscovery: beforeDiscovery,
        current: current,
      );
      requireCurrent();
      final endpoint = _routingEndpoint(baseUrl);
      Iterable<Account> accountsAt(AccountsState snapshot) =>
          _accountsAt(snapshot, endpoint);
      Future<void> checkCurrent() async {
        requireCurrent();
        final latest = await _accountsRepository.readWithStatus();
        requireCurrent();
        if (latest.isError) {
          Error.throwWithStackTrace(
            latest.error!,
            latest.stackTrace ?? StackTrace.current,
          );
        }
        final stored =
            latest.data ?? const AccountsState(accounts: [], currentKey: null);
        if (stored.currentKey != routing.currentKey ||
            stored.apiRoutingRejections[endpoint] !=
                routing.apiRoutingRejections[endpoint] ||
            !_sameAccounts(accountsAt(stored), accountsAt(routing))) {
          supersedingSnapshot = stored;
          throw const FormatException(
            'Server routing changed during validation; retry.',
          );
        }
      }

      // Every request a step sends to this server, each redirect hop
      // included, is preceded by a fresh read of the shared state. Once one
      // read refuses, nothing further is sent, and that refusal is what the
      // attempt reports, whatever the API layer made of the unsent request.
      Object? refusal;
      StackTrace? refusalStack;
      Future<void> dispatchGate() async {
        if (refusal != null) {
          Error.throwWithStackTrace(refusal!, refusalStack!);
        }
        try {
          await checkCurrent();
        } catch (error, stack) {
          refusal = error;
          refusalStack = stack;
          rethrow;
        }
      }

      Future<T> guarded<T>(Future<T> Function() step) async {
        final T result;
        try {
          result = await withMemoLoginDispatchGate(baseUrl, dispatchGate, step);
        } catch (_) {
          if (refusal != null) {
            Error.throwWithStackTrace(refusal!, refusalStack!);
          }
          rethrow;
        }
        if (refusal != null) {
          Error.throwWithStackTrace(refusal!, refusalStack!);
        }
        return result;
      }

      final version = _resolveLoginVersion(baseUrl, profile, selected, routing);
      Future<bool> routeAllowsRevocation() async {
        final original = routing.apiRoutingRejections[endpoint];
        bool newlyRejects(ApiRoutingRejection? rejection) =>
            rejection != null &&
            rejection.revision != original?.revision &&
            rejection.compatibleVersion != version.versionString;

        // Cleanup outlives the UI and does not require a successful write. It
        // does require a fresh shared read immediately before the DELETE.
        final latest = await _accountsRepository.readWithStatus();
        if (latest.isError) return false;

        // A verified login can replace the route and clear its rejection in
        // the same write, which may make a previously saved route effective
        // again. Only revoke while every route in effect for this endpoint is
        // the version this attempt signed in with; a same-version
        // revalidation or a saved route that stays excluded is safe.
        bool blocksCleanup(AccountsState? snapshot) =>
            snapshot != null &&
            (newlyRejects(snapshot.apiRoutingRejections[endpoint]) ||
                _effectiveEndpointVersions(
                  snapshot,
                  endpoint,
                ).any((effective) => effective != version));
        return !blocksCleanup(latest.data) &&
            !blocksCleanup(supersedingSnapshot) &&
            !newlyRejects(_pendingRejections[endpoint]?.rejection);
      }

      Future<bool> canRevokeIssuedPat() async {
        final allowed = await routeAllowsRevocation();
        if (!allowed) cleanupWithheld = true;
        return allowed;
      }

      // Any platform and either credential may sign in to a calendar family,
      // with or without a manual selection ([resolveDiscoveredMemoApiVersion]
      // has already refused a selection the server contradicts). The family
      // must still come from this attempt's discovery, never from saved
      // metadata or the selection alone.
      if (version.isCalendarTextPilot &&
          parseMemoApiVersion(profile.version) != version) {
        throw FormatException(
          '${version.versionString} requires fresh server version metadata.',
        );
      }
      onVersionResolved?.call(version);
      if (confirmUnverifiedVersion != null &&
          describeDiscoveredMemoServerVersion(profile)?.isUnverifiedNewer ==
              true) {
        // Asked while only anonymous discovery has run: declining leaves no
        // credential on the wire and nothing to clean up.
        if (!await confirmUnverifiedVersion(profile.version.trim())) {
          throw const _LoginSuperseded();
        }
        // The answer may have taken any time.
        await checkCurrent();
      }
      var token = personalAccessToken;
      String? expectedUserName;
      if (passwordCredentials != null) {
        final signIn = await guarded(
          () => _signInWithPassword(
            checkCurrent: checkCurrent,
            baseUrl: baseUrl,
            username: passwordCredentials.username,
            password: passwordCredentials.password,
            version: version,
          ),
        );
        if (version.isCalendarTextPilot) {
          expectedUserName = signIn.user.name;
        }
        token = await guarded(
          () => _createTokenFromPasswordSignIn(
            checkCurrent: checkCurrent,
            canRevokeIssuedPat: canRevokeIssuedPat,
            baseUrl: baseUrl,
            signIn: signIn,
            version: version,
            onV031PatIssued: (revoke) => revokeIssuedPat = revoke,
          ),
        );
      }
      final candidate = await guarded(
        () => _prepareAccount(
          checkCurrent: checkCurrent,
          expectedUserName: expectedUserName,
          baseUrl: baseUrl,
          personalAccessToken: token!,
          useLegacyApiOverride: useLegacyApiOverride,
          resolvedVersion: version,
          detectedProfile: profile,
        ),
      );
      await checkCurrent();
      // The caller's own checks (the login screen's diagnostic probe) send
      // requests with the candidate's credentials.
      if (beforePublish == null ||
          await guarded(() => beforePublish(candidate, profile))) {
        requireCurrent();
        final observedRejection = routing.apiRoutingRejections[endpoint];
        final committed = await _accountsRepository.update((latest) {
          requireCurrent();
          final stored = latest ?? routing;
          final rejections = {...stored.apiRoutingRejections};
          // A concurrent verified login can replace the account and clear its
          // rejection; comparing only the rejection would miss that change.
          if (stored.currentKey != routing.currentKey ||
              rejections[endpoint]?.revision != observedRejection?.revision ||
              !_sameAccounts(accountsAt(routing), accountsAt(stored))) {
            supersedingSnapshot = stored;
            if (mounted) _primeRejections(rejections);
            throw const FormatException(
              'Server routing changed during validation; retry.',
            );
          }
          final confirmed = _applyConfirmedLoginProfile(
            AppSessionState(
              accounts: stored.accounts,
              currentKey: stored.currentKey,
            ),
            baseUrl,
            profile,
          );
          final accounts = [...confirmed.accounts];
          final index = accounts.indexWhere((a) => a.key == candidate.key);
          if (index < 0) {
            accounts.add(candidate);
          } else {
            accounts[index] = candidate;
          }
          if (profile.version.trim().isNotEmpty && observedRejection != null) {
            if (accounts
                .where((a) => _accountRoute(a).endpoint == endpoint)
                .every((a) => _accountMatchesVersion(a, version))) {
              rejections.remove(endpoint);
            } else {
              // Keep incompatible saved routes blocked even after this account
              // validated the replacement API.
              rejections[endpoint] = (
                revision: generateUid(),
                compatibleVersion: version.versionString,
              );
            }
          }
          final next = AccountsState(
            accounts: accounts,
            currentKey: candidate.key,
            apiRoutingRejections: rejections,
          );
          if (version.isCalendarTextPilot) {
            requireCurrent();
            onCommitStarted?.call();
            commitStarted = true;
          }
          return next;
        });
        storedCandidate = true;
        // A verified login of this window is the newest answer for the
        // endpoint: a rejection it could not store earlier is settled.
        _pendingRejections.remove(endpoint);
        if (isCurrent()) {
          _publishSnapshot(committed!);
          if (observedRejection != committed.apiRoutingRejections[endpoint]) {
            _markRoutingCommitted();
          }
        }
        return true;
      }
    } on _LoginSuperseded {
      if (mounted && identical(state, request)) {
        state = AsyncValue.data(previous);
      }
      return false;
    } catch (error, stack) {
      if (isCurrent()) {
        final superseding = supersedingSnapshot;
        if (superseding != null) _publishSnapshot(superseding);
        state = reportedFailure = AsyncValue<AppSessionState>.error(
          error,
          stack,
        ).copyWithPrevious(AsyncValue.data(state.valueOrNull ?? previous));
      } else if (mounted && identical(state, request)) {
        state = AsyncValue.data(previous);
      }
      return false;
    } finally {
      final revoke = revokeIssuedPat;
      if (!storedCandidate && revoke != null) {
        try {
          if (!await revoke()) {
            LogManager.instance.warn(
              cleanupWithheld
                  ? 'Revocation of the PAT issued for this sign-in was withheld '
                        'because server routing changed or could not be read.'
                  : 'Revocation of the PAT issued for this sign-in was not confirmed.',
            );
          }
          // Tell the user that a token may remain on the server, through the
          // same error state the login screen already reports.
          if (cleanupWithheld &&
              mounted &&
              (identical(state, reportedFailure) ||
                  (identical(state, request) && isCurrent()))) {
            state = AsyncValue<AppSessionState>.error(
              const IssuedPatCleanupWithheldException(),
              StackTrace.current,
            ).copyWithPrevious(AsyncValue.data(state.valueOrNull ?? previous));
          }
        } catch (_) {
          LogManager.instance.warn(
            'Could not revoke the PAT issued for this sign-in.',
          );
        }
      }
      _connecting = false;
      // A rejection that was overtaken waited for this attempt to end.
      if (_pendingRejections.values.any((pending) => pending.basis == null)) {
        _schedulePendingRejectionRetry(now: true);
      }
    }
    if (mounted && identical(state, request)) state = AsyncValue.data(previous);
    return false;
  }

  @override
  Future<void> switchAccount(String accountKey) async {
    await _initialLoad;
    if (!mounted) return;
    final current =
        state.valueOrNull ??
        const AppSessionState(accounts: [], currentKey: null);
    if (!current.accounts.any((a) => a.key == accountKey)) return;

    await _switchSessionKey(current, accountKey, optimistic: false);
  }

  @override
  Future<void> switchWorkspace(String workspaceKey) async {
    await _initialLoad;
    if (!mounted) return;
    final key = workspaceKey.trim();
    if (key.isEmpty) return;
    final current =
        state.valueOrNull ??
        const AppSessionState(accounts: [], currentKey: null);
    // Offline/local navigation remains available on storage failure, but it
    // cannot expose a remote account from an unvalidated account snapshot.
    final knownRemote = current.accounts.any((account) => account.key == key);
    await _switchSessionKey(current, key, optimistic: !knownRemote);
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

    final request = const AsyncValue<AppSessionState>.loading()
        .copyWithPrevious(state);
    state = request;
    try {
      await _writeSession(
        current,
        AppSessionState(accounts: accounts, currentKey: nextKey),
      );
    } catch (error, stack) {
      if (mounted && identical(state, request)) {
        state = AsyncValue<AppSessionState>.error(
          error,
          stack,
        ).copyWithPrevious(request);
      }
    }
  }

  @override
  Future<void> refreshCurrentUser({bool ignoreErrors = true}) async {
    final startingState = state;
    if (startingState.isLoading) return;
    final current = startingState.valueOrNull;
    if (current == null) return;
    final account = current.currentAccount;
    if (account == null) return;
    bool superseded() => !mounted || !identical(state, startingState);

    try {
      final parsedVersion = _resolveMemoApiVersionForAccount(account: account);
      final api = MemoApiFacade.authenticated(
        baseUrl: account.baseUrl,
        personalAccessToken: account.personalAccessToken,
        version: parsedVersion,
        serverVersion: account.instanceProfile.version,
        logManager: LogManager.instance,
      );
      var user = await api.getCurrentUser();
      if (superseded()) return;
      // The server may now name the saved user another way (users/{id} up to
      // Memos 0.26, users/{username} from 0.27). The saved name decides which
      // memos are the account's, so it is corrected only when the answer
      // proves the same user, and otherwise left as it is: the memo sync then
      // keeps holding back, and the user is asked to sign in again.
      final identity = matchAccountIdentity(
        saved: account.user,
        reported: user,
      );
      if (identity == AccountIdentityMatch.unproven) {
        _reportUnconfirmedIdentity(account);
        return;
      }
      final renamed = identity == AccountIdentityMatch.renamed;
      if (renamed) {
        final again = await _readSameUserAgain(api, account, user, superseded);
        if (superseded()) return;
        if (again == null) {
          _reportUnconfirmedIdentity(account);
          return;
        }
        user = again;
      }
      var instanceProfile = account.instanceProfile;
      if (instanceProfile.version.trim().isEmpty) {
        try {
          instanceProfile = await api.getInstanceProfile();
        } catch (_) {}
      } else if (parsedVersion.isCalendarTextPilot || renamed) {
        // Calendar families span releases whose capabilities differ (26.11.1
        // vs 26.11.2). Re-read the anonymous metadata and follow a release
        // change inside the family; a different family keeps today's
        // behaviour (the saved route stays until a fresh login validates it).
        // Older families have no such split and keep today's requests, unless
        // the user name had to be corrected: the server changed then, and
        // capabilities are derived from its exact version.
        try {
          final fresh = await discoverMemoApiProfile(account.baseUrl);
          if (fresh.version.trim() != instanceProfile.version.trim() &&
              parseMemoApiVersion(fresh.version) == parsedVersion) {
            instanceProfile = _mergeInstanceProfile(
              oldProfile: instanceProfile,
              newProfile: fresh,
            );
          }
        } catch (_) {}
      }

      // An older refresh must not restore credentials or routing superseded
      // by a login (or switch) while the HTTP request was in flight.
      if (superseded()) return;
      _clearUnconfirmedIdentity(account.key);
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
      await _writeSession(current, next);
    } catch (e) {
      if (!ignoreErrors) rethrow;
    }
  }

  /// Reads the signed-in user once more, from the account's own origin only:
  /// a redirect to another origin is refused, not followed. Returns the user
  /// when the answer names [first] again; null when it proves nothing.
  Future<User?> _readSameUserAgain(
    MemosApi api,
    Account account,
    User first,
    bool Function() superseded,
  ) async {
    final User again;
    try {
      again = await withMemoLoginDispatchGate(account.baseUrl, () async {
        if (superseded()) throw const _LoginSuperseded();
      }, api.getCurrentUser);
    } catch (error) {
      final cause = error is DioException ? error.error : error;
      if (cause is MemoLoginRedirectRefusedException) return null;
      // A client that does not follow redirects at all (26.x) sees the
      // redirect itself: the answer did not come from the account's origin.
      final status = error is DioException ? error.response?.statusCode : null;
      if (status != null && status >= 300 && status < 400) return null;
      if (superseded() && isWithheldMemoLoginRequest(error)) return null;
      rethrow;
    }
    return again.name == first.name && again.username == first.username
        ? again
        : null;
  }

  void _reportUnconfirmedIdentity(Account account) {
    LogManager.instance.warn(
      'Session: saved user not confirmed by server',
      context: <String, Object?>{'accountKey': account.key},
    );
    _ref.read(unconfirmedAccountIdentityProvider.notifier).state =
        UnconfirmedAccountIdentity(account.key);
  }

  void _clearUnconfirmedIdentity(String accountKey) {
    final notifier = _ref.read(unconfirmedAccountIdentityProvider.notifier);
    if (notifier.state?.accountKey == accountKey) notifier.state = null;
  }

  MemoApiVersion _resolveMemoApiVersionForAccount({required Account account}) {
    if (_ref.read(appSessionStorageErrorProvider) != null ||
        _rejectsAccount(
          _rejections[_accountRoute(account).endpoint],
          account,
        )) {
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

    await _writeSession(current, next);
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

    await _writeSession(current, next);
  }

  @override
  Future<InstanceProfile> detectCurrentAccountInstanceProfile() async {
    final current = state.valueOrNull;
    final account = current?.currentAccount;
    if (current == null || account == null) {
      throw StateError('No current account');
    }

    final startingState = state;
    final beforeDiscovery = await _readRoutingSnapshot();
    final profile = await discoverMemoApiProfile(account.baseUrl);
    if (!mounted) return profile;
    await _persistVersionConflict(
      // Follow what the other window stored, unless this window has itself
      // moved on to another operation in the meantime.
      onSuperseded: (latest) {
        if (mounted && identical(state, startingState) && !_connecting) {
          _publishSnapshot(latest);
        }
      },
      baseUrl: account.baseUrl,
      profile: profile,
      selected: parseMemoApiVersion(account.serverVersionOverride),
      beforeDiscovery: beforeDiscovery,
      current: current,
    );
    if (!mounted || !identical(state, startingState) || _connecting) {
      return profile;
    }
    if (_rejections.containsKey(_routingEndpoint(account.baseUrl))) {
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

    await _writeSession(current, next);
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
      throw const FormatException(
        'Supported API versions: 0.21.0–0.30.0, 0.31.x, 26.10.x, 26.11.x',
      );
    }
    return normalized;
  }

  Future<MemoPasswordSignInResult> _signInWithPassword({
    required Future<void> Function() checkCurrent,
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

      await checkCurrent();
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
    required Future<void> Function() checkCurrent,
    required Future<bool> Function() canRevokeIssuedPat,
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

    Future<String> createViaApi(MemosApi api) async {
      await checkCurrent();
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
    if (version == MemoApiVersion.v031 || version.isCalendarTextPilot) {
      if (version.isCalendarTextPilot &&
          signIn.accessTokenExpiresAt?.isAfter(DateTime.now()) != true) {
        throw const FormatException('Sign-in access token expired.');
      }
      await checkCurrent();
      final issued = await api.createPersonalAccessToken(
        userName: userName,
        description: description,
        expiresInDays: 0,
      );
      onV031PatIssued(
        // Cleanup follows [canRevokeIssuedPat] alone. It runs after the
        // attempt's steps, normally outside any login scope; leaving the
        // scope here only keeps that true wherever it is called from.
        () => withoutMemoLoginDispatchGate(
          () => api.revokeV031IssuedPat(
            issuedName: issued.personalAccessToken.name,
            signedInUser: userName,
            canDispatch: canRevokeIssuedPat,
          ),
        ),
      );
      return issued.token;
    }
    return createViaApi(api);
  }
}

/// A login attempt stopped after it issued a persistent access token on the
/// server, and that token could not be safely revoked because the endpoint's
/// version routing changed or could not be confirmed. Carries no token data.
class IssuedPatCleanupWithheldException implements Exception {
  const IssuedPatCleanupWithheldException();

  @override
  String toString() =>
      'Sign-in stopped because the server version routing changed; '
      'the login token issued for this attempt may remain on the server.';
}

class _LoginSuperseded implements Exception {
  const _LoginSuperseded();
}

class _DiscoverySuperseded implements Exception {
  const _DiscoverySuperseded(this.latest);

  /// What another window stored while discovery ran.
  final AccountsState latest;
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
