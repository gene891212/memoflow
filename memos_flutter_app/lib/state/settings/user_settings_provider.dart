import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/api/memos_api.dart';
import '../../data/api/memos_pilot_writes.dart';
import '../../data/models/shortcut.dart';
import '../../data/models/user_setting.dart';
import '../../data/repositories/local_shortcuts_repository.dart';
import '../memos/memos_providers.dart';
import '../system/session_provider.dart';

final userGeneralSettingProvider = FutureProvider<UserGeneralSetting>((
  ref,
) async {
  final account = ref.watch(appSessionProvider).valueOrNull?.currentAccount;
  if (account == null) {
    return const UserGeneralSetting();
  }
  final api = ref.watch(memosApiProvider);
  return api.getUserGeneralSetting(userName: account.user.name);
});

final userWebhooksProvider = FutureProvider<List<UserWebhook>>((ref) async {
  final account = ref.watch(appSessionProvider).valueOrNull?.currentAccount;
  if (account == null) {
    return const <UserWebhook>[];
  }
  final api = ref.watch(memosApiProvider);
  return api.listUserWebhooks(userName: account.user.name);
});

final localShortcutsRepositoryProvider = Provider<LocalShortcutsRepository>((
  ref,
) {
  final session = ref.watch(appSessionProvider).valueOrNull;
  final key = session?.currentKey?.trim();
  final accountKey = (key == null || key.isEmpty) ? 'device' : key;
  return LocalShortcutsRepository(
    ref.watch(secureStorageProvider),
    accountKey: accountKey,
  );
});

typedef _ShortcutIdentity = ({
  String? workspaceKey,
  String? accountKey,
  Uri? endpoint,
  String? userName,
  String? version,
  String? versionOverride,
  bool? legacyOverride,
  bool routingBlocked,
});

/// An identity token for one uninterrupted visit to a shortcut source.
/// Returning to the same account and endpoint does not revive old work.
class ShortcutSource {
  ShortcutSource._(this._identity);

  final _ShortcutIdentity _identity;
  String get userName => _identity.userName!;
}

final shortcutScopeProvider =
    NotifierProvider<_ShortcutSourceNotifier, ShortcutSource>(
      _ShortcutSourceNotifier.new,
    );

final shortcutSourceProvider = Provider<ShortcutSource?>((ref) {
  final scope = ref.watch(shortcutScopeProvider);
  final identity = scope._identity;
  return identity.accountKey != null &&
          identity.workspaceKey != null &&
          !identity.routingBlocked
      ? scope
      : null;
});

class _ShortcutSourceNotifier extends Notifier<ShortcutSource> {
  @override
  ShortcutSource build() {
    // Listen to the session itself so even two changes in one frame count.
    ref.listen(appSessionProvider, (_, next) => _update(next));
    ref.listen(currentAccountApiRoutingBlockedProvider, (_, _) {
      _update(ref.read(appSessionProvider));
    });
    return ShortcutSource._(_identity(ref.read(appSessionProvider)));
  }

  void _update(AsyncValue<AppSessionState> session) {
    final identity = _identity(session);
    if (state._identity == identity) return;
    state = ShortcutSource._(identity);
  }

  _ShortcutIdentity _identity(AsyncValue<AppSessionState> value) {
    final session = value.asData?.value;
    final account = session?.currentAccount;
    return (
      workspaceKey: session?.currentKey,
      accountKey: account?.key,
      endpoint: account?.baseUrl.replace(userInfo: ''),
      userName: account?.user.name,
      version: account?.instanceProfile.version,
      versionOverride: account?.serverVersionOverride,
      legacyOverride: account?.useLegacyApiOverride,
      routingBlocked: ref.read(currentAccountApiRoutingBlockedProvider),
    );
  }
}

// A previous async value may only be retained for the same source. Keep local
// rows independent so a Views failure does not hide them.
final localViewShortcutsProvider = FutureProvider.autoDispose
    .family<List<Shortcut>, ShortcutSource?>((ref, source) async {
      if (source == null ||
          source != ref.watch(shortcutSourceProvider) ||
          !ref.watch(memosApiProvider).usesMemoViews) {
        return const <Shortcut>[];
      }
      return ref.watch(localShortcutsRepositoryProvider).read();
    });

final visibleShortcutsProvider = Provider.autoDispose<List<Shortcut>>((ref) {
  final source = ref.watch(shortcutSourceProvider);
  return ref.watch(shortcutsProvider(source)).valueOrNull ??
      ref.watch(localViewShortcutsProvider(source)).valueOrNull ??
      const <Shortcut>[];
});

final shortcutsProvider = FutureProvider.autoDispose
    .family<List<Shortcut>, ShortcutSource?>((ref, source) async {
      if (source == null || source != ref.watch(shortcutSourceProvider)) {
        return const <Shortcut>[];
      }
      final api = ref.watch(memosApiProvider);
      final repository = ref.watch(localShortcutsRepositoryProvider);
      final localViews = api.usesMemoViews
          ? ref.watch(localViewShortcutsProvider(source).future)
          : null;
      await api.ensureServerHintsLoaded();
      if (api.usesLegacySearchFilterDialect ||
          api.shortcutsSupportedHint == false) {
        return repository.read();
      }
      final local = await localViews ?? const <Shortcut>[];
      final remote = await api.listShortcuts(userName: source.userName);
      return [...remote, ...local];
    });

/// Whether the current account's server Views can be put in a new order:
/// the server stores an order (26.11.2 and later) and this client may write
/// Views there. False while there is no client for the account.
final serverViewsReorderableProvider = Provider.autoDispose<bool>((ref) {
  try {
    final api = ref.watch(memosApiProvider);
    return api.supportsMemoViewReorder &&
        api.allowsWrite(MemosPilotWrite.views);
  } catch (_) {
    return false;
  }
});

final shortcutActionsProvider = Provider<ShortcutActions>(ShortcutActions._);

class ShortcutActions {
  ShortcutActions._(this._ref);

  final Ref _ref;

  ShortcutSource _requireCurrent(ShortcutSource? source) {
    if (source == null || _ref.read(shortcutSourceProvider) != source) {
      throw StateError('Shortcut source is no longer active');
    }
    return source;
  }

  // A new shortcut stays on the device while this client may not write
  // server Views. That is the client's own answer, not the platform's: an
  // existing server View is then refused by the API itself.
  bool _usesLocal(MemosApi api, Shortcut? shortcut) => api.usesMemoViews
      ? shortcut?.isLocal == true ||
            (shortcut == null && !api.allowsWrite(MemosPilotWrite.views))
      : api.usesLegacySearchFilterDialect ||
            api.shortcutsSupportedHint == false;

  Future<Shortcut> save({
    required ShortcutSource? source,
    Shortcut? shortcut,
    required String title,
    required String filter,
  }) async {
    final active = _requireCurrent(source);
    final api = _ref.read(memosApiProvider);
    final local = _ref.read(localShortcutsRepositoryProvider);
    await api.ensureServerHintsLoaded();
    _requireCurrent(active);
    final Shortcut result;
    if (_usesLocal(api, shortcut)) {
      result = shortcut == null
          ? await local.create(title: title, filter: filter)
          : await local.update(
              shortcut: shortcut,
              title: title,
              filter: filter,
            );
    } else {
      result = shortcut == null
          ? await api.createShortcut(
              userName: active.userName,
              title: title,
              filter: filter,
            )
          : await api.updateShortcut(
              userName: active.userName,
              shortcut: shortcut,
              title: title,
              filter: filter,
            );
    }
    _requireCurrent(active);
    if (_usesLocal(api, shortcut)) {
      _ref.invalidate(localViewShortcutsProvider(active));
    }
    _ref.invalidate(shortcutsProvider(active));
    return result;
  }

  /// Whether the server Views of [source] can be put in a new order here:
  /// on a server that stores an order (26.11.2 and later) and only where
  /// this client may write Views.
  bool canReorder(ShortcutSource? source) =>
      source != null &&
      _ref.read(shortcutSourceProvider) == source &&
      _ref.read(serverViewsReorderableProvider);

  /// Stores [views] as the new order of the account's server Views and
  /// returns them in it. Views kept on the device are not the server's and
  /// are left out. The server refuses an order that does not name each of
  /// its Views once (one added or deleted on another device meanwhile); the
  /// list is read again either way.
  Future<List<Shortcut>> reorder({
    required ShortcutSource? source,
    required List<Shortcut> views,
  }) async {
    final active = _requireCurrent(source);
    final api = _ref.read(memosApiProvider);
    await api.ensureServerHintsLoaded();
    _requireCurrent(active);
    try {
      final ordered = await api.reorderMemoViews(
        userName: active.userName,
        names: [
          for (final view in views)
            if (!view.isLocal) view.name,
        ],
      );
      _requireCurrent(active);
      return ordered;
    } finally {
      if (_ref.read(shortcutSourceProvider) == active) {
        _ref.invalidate(shortcutsProvider(active));
      }
    }
  }

  Future<void> delete(
    Shortcut shortcut, {
    required ShortcutSource? source,
  }) async {
    final active = _requireCurrent(source);
    final api = _ref.read(memosApiProvider);
    final local = _ref.read(localShortcutsRepositoryProvider);
    await api.ensureServerHintsLoaded();
    _requireCurrent(active);
    if (_usesLocal(api, shortcut)) {
      await local.delete(shortcut);
    } else {
      await api.deleteShortcut(userName: active.userName, shortcut: shortcut);
    }
    _requireCurrent(active);
    if (_usesLocal(api, shortcut)) {
      _ref.invalidate(localViewShortcutsProvider(active));
    }
    _ref.invalidate(shortcutsProvider(active));
  }
}
