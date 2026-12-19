import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../system/session_provider.dart';
import 'memo_sync_constraints.dart';

/// Whether the current account's queue keeps the rules of the guarded
/// families, by the version the session routes its requests with. Code that
/// queues, retries or restores a memo asks here; the sync worker asks
/// [keepsGuardedMemoQueueRules] with the version its own client routes with.
bool requiresItemScopedOutboxRetry(Ref ref) {
  final account = ref.read(appSessionProvider).valueOrNull?.currentAccount;
  if (account == null) return false;
  try {
    final version = ref
        .read(appSessionProvider.notifier)
        .resolveEffectiveServerVersionForAccount(account: account);
    return keepsGuardedMemoQueueRules(version);
  } on FormatException {
    return true; // A missing route is not evidence of legacy behavior.
  }
}
