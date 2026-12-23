import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/sync/sync_request.dart';
import '../../core/desktop_runtime_role.dart';
import '../../data/api/memo_api_version.dart';
import '../../data/api/memos_change_signal_api.dart';
import '../../data/api/server_route_adapter.dart';
import '../memos/memos_providers.dart';
import '../system/session_provider.dart';
import 'pull_refresh_extras_provider.dart';
import 'sync_coordinator_provider.dart';

/// The change stream of the signed-in account's server, where the server
/// announces changes without naming the memo (0.31 and 26.x; upstream-facts
/// §6). Null on every other server, without an account or a token, while
/// the account's routing is blocked, and in every window but the main one
/// (the main window syncs for all of them).
final memosChangeEventSourceProvider = Provider<MemosChangeEventSource?>((ref) {
  if (ref.watch(desktopRuntimeRoleProvider) != DesktopRuntimeRole.mainApp) {
    return null;
  }
  // What the stream depends on. An Account has no value equality, and the
  // session writes a new one on every user refresh: watching it would
  // reopen the stream, and read again, each time.
  final identity = ref.watch(
    appSessionProvider.select((session) {
      final account = session.valueOrNull?.currentAccount;
      return account == null
          ? null
          : (
              key: account.key,
              baseUrl: account.baseUrl.toString(),
              token: account.personalAccessToken.trim(),
              version: account.instanceProfile.version.trim(),
              versionOverride: account.serverVersionOverride,
              legacyOverride: account.useLegacyApiOverride,
            );
    }),
  );
  if (identity == null || ref.watch(currentAccountApiRoutingBlockedProvider)) {
    return null;
  }
  final account = ref.read(appSessionProvider).valueOrNull?.currentAccount;
  if (account == null) return null;
  final token = account.personalAccessToken.trim();
  if (token.isEmpty) return null;
  final MemosRouteAdapter routeAdapter;
  try {
    routeAdapter = ref.watch(memosApiProvider).routeAdapter;
  } catch (_) {
    return null; // No client for the account.
  }
  final session = ref.read(appSessionProvider.notifier);
  final version = parseMemoApiVersion(
    session.resolveEffectiveServerVersionForAccount(account: account),
  );
  if (version == null) return null;
  final source = MemosChangeSignalApi(
    baseUrl: account.baseUrl,
    personalAccessToken: token,
    routeAdapter: routeAdapter,
    isRouteCurrent: () => session.isAccountApiRouteCurrent(account, version),
  );
  return source.isSupported ? source : null;
});

/// The least time between two reads asked for by server events. 0.31 and
/// 26.x send every change of every user to every connection, so a busy
/// server would otherwise keep the app reading.
final memosChangeSyncMinGapProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 15),
);

/// While watched: keeps the account's change stream open and asks for one
/// read of the server per burst of changes (the stream's listener waits for
/// it to go quiet), at most one per [memosChangeSyncMinGapProvider].
///
/// A read sends nothing (`SyncRequest.pullOnly`): an event never makes the
/// app write. After it, the server Views and the comments and likes of an
/// open comment panel are read again ([pullRefreshExtrasProvider]). Signing
/// out or switching accounts closes the stream. A stream the server or a
/// proxy refuses (401, 403, 404, 410, a redirect) is not
/// asked for again until the account changes, and signs nobody out: the
/// stream uses its own client, outside the session's.
final memosChangeSyncProvider = Provider.autoDispose<void>((ref) {
  final source = ref.watch(memosChangeEventSourceProvider);
  if (source == null) return;
  final minGap = ref.watch(memosChangeSyncMinGapProvider);
  var active = true;
  final listener = MemosChangeSignalListener(
    source: source,
    onChanged: (_) async {
      if (!active) return;
      await ref
          .read(syncCoordinatorProvider.notifier)
          .requestSync(
            const SyncRequest(
              kind: SyncRequestKind.memos,
              reason: SyncRequestReason.auto,
              pullOnly: true,
            ),
          );
      // The event names no memo, and a comment, a like or a View of another
      // device changes nothing the memo sync reads: read again the Views
      // and the open comment panel (not every card on screen).
      if (active) {
        await ref.read(pullRefreshExtrasProvider).refreshAfterServerEvent();
      }
      // Changes that come in meanwhile are asked for once, after the gap.
      if (active && minGap > Duration.zero) await Future<void>.delayed(minGap);
    },
  );
  ref.onDispose(() {
    active = false;
    listener.dispose();
  });
  listener.start();
});
