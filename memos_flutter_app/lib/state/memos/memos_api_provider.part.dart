part of 'memos_providers.dart';

/// Whether the saved views the current account's server keeps are read-only
/// in this build: the app does not send view writes to the calendar (26.x)
/// servers yet. Views kept on the device are not affected.
final serverViewsReadOnlyProvider = Provider<bool>((ref) {
  final version = ref.watch(
    appSessionProvider.select(
      (session) =>
          session.valueOrNull?.currentAccount?.instanceProfile.version.trim(),
    ),
  );
  // Use discovered workspace metadata even if API routing is currently blocked.
  return !releasedAppSendsMemoWrite(version, MemosPilotWrite.views);
});

/// Whether the app edits memos shared with a Space (SPACE) on the current
/// account's server, by the version the account's requests are routed by:
/// the one the memo writes are checked against.
final spaceMemosEditableProvider = Provider<bool>((ref) {
  final session = ref.watch(appSessionProvider);
  final account = session.valueOrNull?.currentAccount;
  if (account == null) return false;
  try {
    return appEditsSpaceMemos(
      ref
          .read(appSessionProvider.notifier)
          .resolveEffectiveServerVersionForAccount(account: account),
    );
  } on FormatException {
    return false;
  }
});

/// What deleting a memo on the current account's server removes besides the
/// memo. Unverified without an account or a route: nothing is claimed then.
final memoDeleteCommentCascadeProvider = Provider<MemoDeleteCommentCascade>((
  ref,
) {
  if (ref.watch(currentLocalLibraryProvider) != null) {
    return MemoDeleteCommentCascade.unverified;
  }
  try {
    return ref.watch(memosApiProvider).deleteCascadesComments;
  } catch (_) {
    return MemoDeleteCommentCascade.unverified; // No account, or no route.
  }
});

final memosApiProvider = Provider<MemosApi>((ref) {
  final authContext = ref.watch(
    appSessionProvider.select(_currentAccountAuthContext),
  );
  if (authContext == null) {
    throw StateError('Not authenticated');
  }
  if (ref.watch(currentAccountApiRoutingBlockedProvider)) {
    throw const FormatException('Account API version requires validation.');
  }
  final account = ref.read(appSessionProvider).valueOrNull?.currentAccount;
  if (account == null) {
    throw StateError('Not authenticated');
  }
  final sessionController = ref.read(appSessionProvider.notifier);
  final effectiveVersion = sessionController
      .resolveEffectiveServerVersionForAccount(account: account);
  final parsedVersion = parseMemoApiVersion(effectiveVersion);
  if (parsedVersion == null) {
    throw StateError(
      'No fixed API version selected for current account. Please select API version manually.',
    );
  }
  final logStore = ref.watch(networkLogStoreProvider);
  final logBuffer = ref.watch(networkLogBufferProvider);
  final breadcrumbStore = ref.watch(breadcrumbStoreProvider);
  final logManager = ref.watch(logManagerProvider);
  return MemoApiFacade.authenticated(
    baseUrl: account.baseUrl,
    personalAccessToken: account.personalAccessToken,
    version: parsedVersion,
    serverVersion: account.instanceProfile.version,
    logStore: logStore,
    logBuffer: logBuffer,
    breadcrumbStore: breadcrumbStore,
    logManager: logManager,
  )..guardSessionRequests(
    () => sessionController.isAccountApiRouteCurrent(account, parsedVersion),
  );
});
