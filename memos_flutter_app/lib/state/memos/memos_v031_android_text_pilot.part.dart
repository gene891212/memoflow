part of 'memos_providers.dart';

/// UI affordances only. The remote worker uses the actual routed API version.
final v031AndroidLocationWritesPausedProvider = Provider<bool>((ref) {
  // [pausesMemoLocationWrites] decides per family whether the platform
  // matters.
  final account = ref.watch(appSessionProvider).valueOrNull?.currentAccount;
  if (account == null || ref.watch(currentLocalLibraryProvider) != null) {
    return false;
  }
  ref.watch(sessionApiRoutingCommitProvider);
  try {
    return pausesMemoLocationWrites(
      ref
          .read(appSessionProvider.notifier)
          .resolveEffectiveServerVersionForAccount(account: account),
    );
  } on FormatException {
    return false; // Unresolved accounts do not have a remote sync route.
  }
});

class _V031AndroidLocationWritePaused implements Exception {
  const _V031AndroidLocationWritePaused();

  @override
  String toString() =>
      'Location changes are not sent to this server version yet. '
      'This sync task and its draft are retained for review.';
}

/// A pre-intent-flags body job can contain an existing location snapshot.
/// Non-null and equal to the confirmed remote value is a safe no-op; it must
/// never become a wire location write. Null is not evidence of a snapshot.
bool _couldBeLegacyLocationSnapshot(Map<String, dynamic> payload) =>
    payload['content'] is String &&
    payload['location'] is Map &&
    !payload.containsKey('content_changed') &&
    !payload.containsKey('visibility_changed') &&
    !payload.containsKey('location_changed') &&
    !payload.containsKey('state') &&
    !payload.containsKey('sync_attachments') &&
    !payload.containsKey(AppDatabase.outboxLocationBeforeEditKey) &&
    !payload.containsKey(AppDatabase.outboxRecoveredLocationSourceKey);
