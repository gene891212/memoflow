import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/api/memo_api_discovery.dart';
import '../../data/api/memo_api_version.dart';
import '../../data/logs/log_manager.dart';
import '../../data/models/account.dart';
import 'session_provider.dart';

/// The server of an account now runs a release of another API family than the
/// one the account was signed in with. The app keeps the saved routes, which
/// that server may no longer have, until the user signs in again.
typedef ServerVersionChange = ({
  String accountKey,
  Uri baseUrl,
  String reportedVersion,
});

/// Asks the server of the account that is open now for its version, without
/// credentials, and returns the change, or null when there is none, when the
/// server does not say, or when another account was opened meanwhile. Nothing
/// is stored: only a sign-in proves a new route.
Future<ServerVersionChange?> checkServerVersionChange(
  T Function<T>(ProviderListenable<T> provider) read,
) async {
  Account? current() => read(appSessionProvider).valueOrNull?.currentAccount;
  final account = current();
  if (account == null) return null;
  final saved = parseMemoApiVersion(
    account.serverVersionOverride ?? account.instanceProfile.version,
  );
  if (saved == null) return null;

  final String reported;
  try {
    final profile = await discoverMemoApiProfile(account.baseUrl);
    reported = profile.version.trim();
  } catch (_) {
    // Unreachable: the failed sync already told the user so.
    return null;
  }
  final detected = parseMemoApiVersion(reported);
  if (detected == null || detected == saved) return null;
  final after = current();
  if (after?.key != account.key ||
      after?.serverVersionOverride != account.serverVersionOverride) {
    return null;
  }
  LogManager.instance.warn(
    'Session: server runs another API family than the account',
    context: <String, Object?>{
      'savedVersion': saved.versionString,
      'reportedVersion': reported,
    },
  );
  return (
    accountKey: account.key,
    baseUrl: account.baseUrl,
    reportedVersion: reported,
  );
}
