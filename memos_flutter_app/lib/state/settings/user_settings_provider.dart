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

// Independent so Views failures do not make existing local shortcuts disappear.
final localViewShortcutsProvider = FutureProvider<List<Shortcut>>((ref) async {
  final account = ref.watch(appSessionProvider).valueOrNull?.currentAccount;
  if (account == null || !ref.watch(memosApiProvider).usesMemoViews) {
    return const <Shortcut>[];
  }
  return ref.watch(localShortcutsRepositoryProvider).read();
});

final visibleShortcutsProvider = Provider<List<Shortcut>>((ref) {
  return ref.watch(shortcutsProvider).valueOrNull ??
      ref.watch(localViewShortcutsProvider).valueOrNull ??
      const <Shortcut>[];
});

final shortcutsProvider = FutureProvider<List<Shortcut>>((ref) async {
  final account = ref.watch(appSessionProvider).valueOrNull?.currentAccount;
  if (account == null) {
    return const <Shortcut>[];
  }
  final api = ref.watch(memosApiProvider);
  await api.ensureServerHintsLoaded();
  if (api.usesLegacySearchFilterDialect ||
      api.shortcutsSupportedHint == false) {
    return ref.read(localShortcutsRepositoryProvider).read();
  }
  final local = api.usesMemoViews
      ? await ref.watch(localViewShortcutsProvider.future)
      : const <Shortcut>[];
  final remote = await api.listShortcuts(userName: account.user.name);
  return [...remote, ...local];
});

final shortcutActionsProvider = Provider<ShortcutActions>(ShortcutActions._);

class ShortcutActions {
  ShortcutActions._(this._ref);

  final Ref _ref;

  bool _usesLocal(MemosApi api, Shortcut? shortcut) => api.usesMemoViews
      ? shortcut?.isLocal == true
      : api.usesLegacySearchFilterDialect ||
            api.shortcutsSupportedHint == false;

  Future<Shortcut> save({
    Shortcut? shortcut,
    required String title,
    required String filter,
  }) async {
    final account = _ref.read(appSessionProvider).valueOrNull?.currentAccount;
    if (account == null) throw StateError('Not authenticated');
    final api = _ref.read(memosApiProvider);
    final local = _ref.read(localShortcutsRepositoryProvider);
    await api.ensureServerHintsLoaded();
    final Shortcut result;
    if (_usesLocal(api, shortcut)) {
      result = shortcut == null
          ? await local.create(title: title, filter: filter)
          : await local.update(
              shortcut: shortcut,
              title: title,
              filter: filter,
            );
      _ref.invalidate(localViewShortcutsProvider);
    } else {
      result = shortcut == null
          ? await api.createShortcut(
              userName: account.user.name,
              title: title,
              filter: filter,
            )
          : await api.updateShortcut(
              userName: account.user.name,
              shortcut: shortcut,
              title: title,
              filter: filter,
            );
    }
    _ref.invalidate(shortcutsProvider);
    return result;
  }

  Future<void> delete(Shortcut shortcut) async {
    final account = _ref.read(appSessionProvider).valueOrNull?.currentAccount;
    if (account == null) throw StateError('Not authenticated');
    final api = _ref.read(memosApiProvider);
    final local = _ref.read(localShortcutsRepositoryProvider);
    await api.ensureServerHintsLoaded();
    if (_usesLocal(api, shortcut)) {
      await local.delete(shortcut);
      _ref.invalidate(localViewShortcutsProvider);
    } else {
      await api.deleteShortcut(userName: account.user.name, shortcut: shortcut);
    }
    _ref.invalidate(shortcutsProvider);
  }
}
