part of 'memos_providers.dart';

class RemoteSyncController extends SyncControllerBase {
  RemoteSyncController({
    required this.db,
    RemoteSyncMutationService? mutations,
    required this.api,
    required this.currentUserName,
    this.serverBaseUrl,
    required this.syncStatusTracker,
    required this.syncQueueProgressTracker,
    required this.imageBedRepository,
    required this.attachmentPreprocessor,
    this.onRelationsSynced,
    DateTime Function()? clock,
  }) : _mutations = mutations ?? RemoteSyncMutationService(db: db),
       _clock = clock ?? DateTime.now,
       super(const AsyncValue.data(null));

  final AppDatabase db;
  final RemoteSyncMutationService _mutations;
  final MemosApi api;
  final String currentUserName;
  final Uri? serverBaseUrl;
  final SyncStatusTracker syncStatusTracker;
  final SyncQueueProgressTracker syncQueueProgressTracker;
  final ImageBedSettingsRepository imageBedRepository;
  final AttachmentPreprocessor attachmentPreprocessor;
  final void Function(Set<String> memoUids)? onRelationsSynced;

  /// The time by which exact reads of missing memos are spaced out.
  final DateTime Function() _clock;

  /// Memos no list returned that were read and not found deleted, with the
  /// time before which they are not read again. Kept for the life of this
  /// controller only: a new session reads each such memo once more.
  final Map<String, DateTime> _missingMemoReadAfter = <String, DateTime>{};

  /// The user was told that much of the library is missing on the server,
  /// and no sync since found it otherwise.
  bool _massMissingNoticeGiven = false;

  /// Queued edits this run kept as memos of their own, because the server's
  /// text had changed since they started.
  int _editConflictsCopied = 0;
  int _syncRunSeq = 0;
  bool _isDisposed = false;
  final String _controllerId =
      'remote_${DateTime.now().toUtc().millisecondsSinceEpoch}_${identityHashCode(Object())}';

  static const List<Duration> _retryBackoffSteps = <Duration>[
    Duration(seconds: 3),
    Duration(seconds: 6),
    Duration(seconds: 12),
    Duration(seconds: 24),
    Duration(seconds: 45),
  ];
  static const int _bulkOutboxTaskLogHeadCount = 3;
  static const int _bulkOutboxTaskLogEvery = 250;
  static const int _outboxProgressLogEvery = 200;
  static const Duration _slowOutboxTaskThreshold = Duration(seconds: 2);

  static int? _parseUserId(String userName) {
    final raw = userName.trim();
    if (raw.isEmpty) return null;
    final lastSegment = raw.contains('/') ? raw.split('/').last : raw;
    return int.tryParse(lastSegment);
  }

  /// Whether [creator], as a server names a memo's author, is the account
  /// this controller syncs.
  bool _isCurrentUserName(String creator) {
    final c = creator.trim();
    if (c.isEmpty) return false;
    if (c == currentUserName) return true;
    final currentId = _parseUserId(currentUserName);
    final creatorId = _parseUserId(c);
    if (currentId != null && creatorId != null) return currentId == creatorId;
    if (currentId != null && c == 'users/$currentId') return true;
    if (creatorId != null && currentUserName == 'users/$creatorId') {
      return true;
    }
    return false;
  }

  String? get _creatorFilter {
    final id = _parseUserId(currentUserName);
    if (id == null) return null;
    return _buildCreatorFilterExpression(
      creatorId: id,
      useLegacyDialect: api.usesLegacySearchFilterDialect,
    );
  }

  String? get _memoParentName {
    final raw = currentUserName.trim();
    if (raw.isEmpty) return null;
    if (raw.startsWith('users/')) return raw;
    final id = _parseUserId(raw);
    if (id == null) return null;
    return 'users/$id';
  }

  @override
  void dispose() {
    final queueSnapshot = syncQueueProgressTracker.snapshot;
    if (queueSnapshot.syncing) {
      syncQueueProgressTracker.markSyncFinished();
      LogManager.instance.info(
        'RemoteSync: controller_disposed_release_queue_lock',
        context: <String, Object?>{
          'controllerId': _controllerId,
          'queueCurrentOutboxId': queueSnapshot.currentOutboxId,
          'queueTotalTasks': queueSnapshot.totalTasks,
          'queueCompletedTasks': queueSnapshot.completedTasks,
        },
      );
    }
    LogManager.instance.info(
      'RemoteSync: controller_disposed',
      context: <String, Object?>{'controllerId': _controllerId},
    );
    _isDisposed = true;
    super.dispose();
  }

  @override
  Future<MemoSyncResult> syncNow() => _sync(sendQueued: true);

  /// Reads what changed on the server and sends nothing: the queue is left
  /// as it is for the next [syncNow]. For a server event that says memos
  /// changed (0.31 and later), so that an event never makes the app write.
  Future<MemoSyncResult> pullNow() => _sync(sendQueued: false);

  /// The user says that the memos a sync held back, because so many were
  /// missing on the server at once, really were deleted. Reads the lists
  /// again, then each memo they leave out by its name, as a sync does, and
  /// says how many a confirmation would move. Sends nothing queued and moves
  /// nothing.
  Future<MassMissingCheck> checkMassMissingDeletes() =>
      _checkMassMissing(_MassMissingRun(seen: null));

  /// Moves to the recycle bin the memos of [review] that still read as not
  /// found, when the lists still leave out exactly the memos they did when
  /// [review] was made. When they do not, or [review] is of another sync
  /// worker, nothing moves: the lists as they are now are checked instead,
  /// for the user to confirm again.
  Future<MassMissingCheck> confirmMassMissingDeletes(
    MassMissingReview review,
  ) => _checkMassMissing(_MassMissingRun(seen: review));

  Future<MassMissingCheck> _checkMassMissing(_MassMissingRun run) async {
    final result = await _sync(sendQueued: false, massMissing: run);
    return switch (result) {
      MemoSyncSkipped() when run.outcome == null => const MassMissingNotChecked(
        busy: true,
      ),
      MemoSyncFailure() => const MassMissingNotChecked(busy: false),
      _ => run.outcome ?? const MassMissingNotChecked(busy: false),
    };
  }

  Future<MemoSyncResult> _sync({
    required bool sendQueued,
    _MassMissingRun? massMissing,
  }) async {
    final runId =
        'run_${DateTime.now().toUtc().millisecondsSinceEpoch}_${++_syncRunSeq}';
    final queueSnapshot = syncQueueProgressTracker.snapshot;
    final globalSyncing = queueSnapshot.syncing;
    final stateLoading = _readStateLoadingSafely(runId: runId) ?? false;
    if (stateLoading || globalSyncing) {
      LogManager.instance.debug(
        'RemoteSync: sync_skipped_loading',
        context: <String, Object?>{
          'controllerId': _controllerId,
          'runId': runId,
          'stateLoading': stateLoading,
          'globalSyncing': globalSyncing,
          'queueCurrentOutboxId': queueSnapshot.currentOutboxId,
          'queueTotalTasks': queueSnapshot.totalTasks,
          'queueCompletedTasks': queueSnapshot.completedTasks,
          'queueOverallProgress': queueSnapshot.overallProgress,
        },
      );
      return const MemoSyncSkipped();
    }
    LogManager.instance.info(
      'RemoteSync: sync_start',
      context: <String, Object?>{
        'controllerId': _controllerId,
        'runId': runId,
        'effectiveServerVersion': api.effectiveServerVersion,
        'usesLegacyMemos': api.usesLegacyMemos,
        'requiresCreatorScopedList': api.requiresCreatorScopedListMemos,
        'sendQueued': sendQueued,
      },
    );
    syncStatusTracker.markSyncStarted();
    if (sendQueued) await _mutations.recoverOutboxRunningTasks();
    final totalPendingAtStart = sendQueued ? await db.countOutboxPending() : 0;
    syncQueueProgressTracker.markSyncStarted(totalTasks: totalPendingAtStart);
    if (!_setStateSafely(
      const AsyncValue.loading(),
      runId: runId,
      stage: 'set_loading',
    )) {
      syncQueueProgressTracker.markSyncFinished();
      return const MemoSyncSkipped();
    }
    var outboxResult = const _OutboxProcessResult(
      blocked: false,
      hasQuarantined: false,
    );
    SyncAttentionInfo? latestAttention;
    var notices = const <SyncNotice>[];
    // Any request of this run that the server answers with 401 or 403: the
    // session may not be the account's, so no memo is taken for deleted.
    var authRefused = false;
    _editConflictsCopied = 0;
    Future<void> run() async {
      await api.ensureServerHintsLoaded();
      if (_isDisposed) {
        _logSyncAbortDisposed(runId: runId, stage: 'after_ensure_server_hints');
        return;
      }
      if (sendQueued) outboxResult = await _processOutbox();
      if (_isDisposed) {
        _logSyncAbortDisposed(runId: runId, stage: 'after_process_outbox');
        return;
      }
      final allowPrivateVisibilityPrune =
          await _allowPrivateVisibilityPruneForCurrentServer();
      if (_isDisposed) {
        _logSyncAbortDisposed(
          runId: runId,
          stage: 'after_resolve_visibility_prune',
        );
        return;
      }
      final normal = await _syncStateMemos(
        runId: runId,
        state: 'NORMAL',
        allowPrivateVisibilityPrune: allowPrivateVisibilityPrune,
      );
      if (_isDisposed) {
        _logSyncAbortDisposed(
          runId: runId,
          stage: 'after_sync_normal_state',
          syncState: 'NORMAL',
        );
        return;
      }
      final archived = await _syncStateMemos(
        runId: runId,
        state: 'ARCHIVED',
        allowPrivateVisibilityPrune: allowPrivateVisibilityPrune,
      );
      if (_isDisposed || normal == null || archived == null) return;
      notices = await _convergeRemoteDeletes(
        runId: runId,
        normal: normal.listed,
        archived: archived.listed,
        validHistoryPages:
            normal.validHistoryPages && archived.validHistoryPages,
        // 0.24 is not asked who is signed in on every sync; it is asked when
        // there is a memo to read.
        signedInAsAccountUser: api.isRouteProfileV024
            ? null
            : allowPrivateVisibilityPrune,
        authRefused: () => authRefused,
        massMissing: massMissing,
      );
    }

    final next = await AsyncValue.guard(
      () => api.watchingAuthRefusals(() => authRefused = true, run),
    );
    if (!next.hasError &&
        !outboxResult.blocked &&
        outboxResult.hasQuarantined) {
      latestAttention = _buildSyncAttentionInfo(
        await db.getLatestOutboxAttention(),
      );
    }
    if (_isDisposed) {
      _logSyncAbortDisposed(runId: runId, stage: 'after_guard_before_commit');
      syncQueueProgressTracker.markSyncFinished();
      return const MemoSyncSkipped();
    }
    if (!_setStateSafely(next, runId: runId, stage: 'set_result')) {
      syncQueueProgressTracker.markSyncFinished();
      return const MemoSyncSkipped();
    }
    if (next.hasError) {
      syncStatusTracker.markSyncFailed(next.error!);
      LogManager.instance.warn(
        'RemoteSync: sync_failed',
        error: next.error,
        stackTrace: next.stackTrace,
        context: <String, Object?>{
          'controllerId': _controllerId,
          'runId': runId,
          'outboxBlocked': outboxResult.blocked,
          'hasQuarantinedOutbox': outboxResult.hasQuarantined,
        },
      );
    } else {
      syncStatusTracker.markSyncSuccess();
      LogManager.instance.info(
        outboxResult.hasQuarantined
            ? 'RemoteSync: sync_success_with_attention'
            : 'RemoteSync: sync_success',
        context: <String, Object?>{
          'controllerId': _controllerId,
          'runId': runId,
          'outboxBlocked': outboxResult.blocked,
          'hasQuarantinedOutbox': outboxResult.hasQuarantined,
        },
      );
    }
    syncQueueProgressTracker.markSyncFinished();
    if (_editConflictsCopied > 0) {
      notices = [
        SyncNotice(
          code: SyncNotice.editConflictsCopied,
          count: _editConflictsCopied,
        ),
        ...notices,
      ];
    }
    if (next.hasError) {
      return MemoSyncFailure(_buildSyncError(next.error!));
    }
    if (outboxResult.blocked) {
      return MemoSyncFailure(_outboxBlockedError());
    }
    if (outboxResult.hasQuarantined) {
      return MemoSyncSuccessWithAttention(latestAttention, notices: notices);
    }
    return MemoSyncSuccess(notices: notices);
  }

  SyncAttentionInfo? _buildSyncAttentionInfo(Map<String, dynamic>? row) {
    if (row == null) return null;
    final outboxId = switch (row['id']) {
      int value => value,
      num value => value.toInt(),
      String value => int.tryParse(value.trim()),
      _ => null,
    };
    if (outboxId == null || outboxId <= 0) return null;
    final occurredAtMs = switch (row['occurred_at'] ?? row['quarantined_at']) {
      int value => value,
      num value => value.toInt(),
      String value => int.tryParse(value.trim()),
      _ => null,
    };
    return SyncAttentionInfo(
      outboxId: outboxId,
      failureCode: ((row['failure_code'] as String?) ?? '').trim(),
      memoUid: (row['memo_uid'] as String?)?.trim(),
      message: (row['last_error'] as String?)?.trim(),
      occurredAt: occurredAtMs == null || occurredAtMs <= 0
          ? DateTime.now()
          : DateTime.fromMillisecondsSinceEpoch(
              occurredAtMs > 10000000000 ? occurredAtMs : occurredAtMs * 1000,
              isUtc: true,
            ).toLocal(),
    );
  }

  bool? _readStateLoadingSafely({required String runId}) {
    try {
      return state.isLoading;
    } catch (error, stackTrace) {
      LogManager.instance.warn(
        'RemoteSync: read_state_loading_failed',
        error: error,
        stackTrace: stackTrace,
        context: <String, Object?>{
          'controllerId': _controllerId,
          'runId': runId,
        },
      );
      return null;
    }
  }

  bool _setStateSafely(
    AsyncValue<void> next, {
    required String runId,
    required String stage,
  }) {
    if (_isDisposed) {
      _logSyncAbortDisposed(runId: runId, stage: 'state_set_skipped_$stage');
      return false;
    }
    try {
      state = next;
      return true;
    } catch (error, stackTrace) {
      LogManager.instance.warn(
        'RemoteSync: set_state_failed',
        error: error,
        stackTrace: stackTrace,
        context: <String, Object?>{
          'controllerId': _controllerId,
          'runId': runId,
          'stage': stage,
        },
      );
      return false;
    }
  }

  void _logSyncAbortDisposed({
    required String runId,
    required String stage,
    String? syncState,
  }) {
    LogManager.instance.info(
      'RemoteSync: sync_aborted_disposed',
      context: <String, Object?>{
        'controllerId': _controllerId,
        'runId': runId,
        'stage': stage,
        if (syncState != null) 'syncState': syncState,
      },
    );
  }
}
