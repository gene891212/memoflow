import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/url.dart';
import '../../core/storage_read.dart';
import '../models/account.dart';
import 'windows_locked_secure_storage.dart';

// An empty version denotes an unsupported (or legacy unscoped) rejection.
typedef ApiRoutingRejection = ({String revision, String compatibleVersion});

class AccountsState {
  const AccountsState({
    required this.accounts,
    required this.currentKey,
    Set<String> blockedApiEndpoints = const {},
    Map<String, ApiRoutingRejection>? apiRoutingRejections,
  }) : _legacyBlocks = blockedApiEndpoints,
       _rejections = apiRoutingRejections;

  final Set<String> _legacyBlocks;
  final Map<String, ApiRoutingRejection>? _rejections;
  Map<String, ApiRoutingRejection> get apiRoutingRejections =>
      _rejections ??
      {
        for (final endpoint in _legacyBlocks)
          endpoint: (revision: '', compatibleVersion: ''),
      };

  Set<String> get blockedApiEndpoints => apiRoutingRejections.keys.toSet();

  AccountsState withApiRoutingRejections(
    Map<String, ApiRoutingRejection> value,
  ) => AccountsState(
    accounts: accounts,
    currentKey: currentKey,
    apiRoutingRejections: value,
  );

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

  AccountsState copyWith({List<Account>? accounts, String? currentKey}) {
    return AccountsState(
      accounts: accounts ?? this.accounts,
      currentKey: currentKey ?? this.currentKey,
      apiRoutingRejections: apiRoutingRejections,
    );
  }

  Map<String, dynamic> toJson() => {
    'currentKey': currentKey,
    if (blockedApiEndpoints.isNotEmpty)
      'apiRoutingRejections': {
        for (final entry in apiRoutingRejections.entries)
          entry.key: [entry.value.revision, entry.value.compatibleVersion],
      },
    'accounts': accounts.map((a) => a.toJson()).toList(growable: false),
  };

  factory AccountsState.fromJson(Map<String, dynamic> json) {
    final rawAccounts = json['accounts'];
    final accounts = <Account>[];
    if (rawAccounts is List) {
      for (final item in rawAccounts) {
        if (item is Map) {
          accounts.add(Account.fromJson(item.cast<String, dynamic>()));
        }
      }
    }
    return AccountsState(
      accounts: accounts,
      currentKey: json['currentKey'] as String?,
      blockedApiEndpoints:
          (json['blockedApiEndpoints'] as List?)?.cast<String>().toSet() ??
          const {},
      apiRoutingRejections: (json['apiRoutingRejections'] as Map?)?.map((
        endpoint,
        raw,
      ) {
        final fields = raw as List;
        return MapEntry(endpoint as String, (
          revision: fields[0] as String,
          compatibleVersion: fields[1] as String,
        ));
      }),
    );
  }
}

class AccountsRepository {
  AccountsRepository(this._storage);

  static const _kStateKey = 'accounts_state_v1';

  final FlutterSecureStorage _storage;
  static Future<void> _updates = Future.value();

  static AccountsState? _decode(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    return AccountsState.fromJson(
      (jsonDecode(raw) as Map).cast<String, dynamic>(),
    );
  }

  Future<StorageReadResult<AccountsState>> readWithStatus() async {
    try {
      final state = _decode(await _storage.read(key: _kStateKey));
      return state == null
          ? StorageReadResult.empty()
          : StorageReadResult.success(state);
    } catch (error, stackTrace) {
      return StorageReadResult.failure(cause: error, stackTrace: stackTrace);
    }
  }

  Future<AccountsState> read() async {
    final result = await readWithStatus();
    if (result.isSuccess) {
      return result.data!;
    }
    return const AccountsState(accounts: [], currentKey: null);
  }

  Future<void> write(AccountsState state) async {
    await update(
      (stored) => stored == null
          ? state
          : state.withApiRoutingRejections(stored.apiRoutingRejections),
    );
  }

  /// Read/modify/write the account snapshot under one storage lease. Callers
  /// return the unchanged snapshot to perform a compare-only operation.
  Future<AccountsState?> update(
    AccountsState? Function(AccountsState?) transform,
  ) {
    AccountsState? result;
    String? apply(String? raw) {
      final stored = _decode(raw);
      result = transform(stored);
      final next = result;
      return next == null || identical(next, stored) ? null : _encode(next);
    }

    final storage = _storage;
    if (storage is WindowsLockedQueuedFlutterSecureStorage) {
      return storage
          .updateValue(key: _kStateKey, transform: apply)
          .then((_) => result);
    }
    final operation = _updates.then((_) async {
      final next = apply(await storage.read(key: _kStateKey));
      if (next != null) await storage.write(key: _kStateKey, value: next);
    });
    _updates = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operation.then((_) => result);
  }

  String _encode(AccountsState state) {
    final sanitizedAccounts = state.accounts
        .map(
          (a) => Account(
            key: a.key,
            baseUrl: sanitizeUserBaseUrl(a.baseUrl),
            personalAccessToken: a.personalAccessToken,
            user: a.user,
            instanceProfile: a.instanceProfile,
            useLegacyApiOverride: a.useLegacyApiOverride,
            serverVersionOverride: a.serverVersionOverride,
          ),
        )
        .toList(growable: false);
    final sanitized = state.copyWith(accounts: sanitizedAccounts);
    return jsonEncode(sanitized.toJson());
  }

  Future<void> clear() async {
    await _storage.delete(key: _kStateKey);
  }
}
