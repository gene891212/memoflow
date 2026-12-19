part of 'memos_providers.dart';

final calendarAndroidReadOnlyProvider = Provider<bool>((ref) {
  final version = ref.watch(
    appSessionProvider.select(
      (session) =>
          session.valueOrNull?.currentAccount?.instanceProfile.version.trim(),
    ),
  );
  // Use discovered workspace metadata even if API routing is currently blocked.
  return isCalendarAndroidPilot(version);
});

void ensureCalendarMemoMutationAllowed(Ref ref) {
  if (ref.read(calendarAndroidReadOnlyProvider)) {
    throw calendarReadOnlyError();
  }
}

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
