import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/api/memos_api.dart';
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

typedef ShortcutSource = ({
  String workspaceKey,
  String accountKey,
  Uri endpoint,
  String userName,
  String version,
  String? versionOverride,
});

final shortcutSourceProvider = Provider<ShortcutSource?>((ref) {
  final session = ref.watch(appSessionProvider).asData?.value;
  final account = session?.currentAccount;
  final workspaceKey = session?.currentKey;
  if (account == null ||
      workspaceKey == null ||
      ref.watch(currentAccountApiRoutingBlockedProvider)) {
    return null;
  }
  return (
    workspaceKey: workspaceKey,
    accountKey: account.key,
    endpoint: account.baseUrl.replace(userInfo: ''),
    userName: account.user.name,
    version: account.instanceProfile.version,
    versionOverride: account.serverVersionOverride,
  );
});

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

  bool _usesLocal(MemosApi api, Shortcut? shortcut) => api.usesMemoViews
      ? shortcut?.isLocal == true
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
      _ref.invalidate(localViewShortcutsProvider(active));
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
    _ref.invalidate(shortcutsProvider(active));
    _requireCurrent(active);
    return result;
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
      _ref.invalidate(localViewShortcutsProvider(active));
    } else {
      await api.deleteShortcut(userName: active.userName, shortcut: shortcut);
    }
    _ref.invalidate(shortcutsProvider(active));
  }
}
