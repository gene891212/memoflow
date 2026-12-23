const String kLocalOnlySyncPausedPrefix = 'LOCAL_ONLY_SYNC_PAUSED:';

bool isLocalOnlySyncPausedError(String? raw) =>
    raw?.trim().startsWith(kLocalOnlySyncPausedPrefix) ?? false;
