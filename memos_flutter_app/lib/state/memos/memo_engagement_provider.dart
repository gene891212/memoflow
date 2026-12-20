import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/api/memo_api_version.dart';
import '../../data/api/memos_api.dart';
import '../../data/api/memos_live_refresh_api.dart';
import '../../data/api/memos_pilot_writes.dart';
import '../../data/models/memo.dart';
import '../../data/models/reaction.dart';
import '../system/session_provider.dart';
import 'memos_providers.dart';

const kMemoLikeReactionType = '\u2764\uFE0F';

final memoEngagementClientProvider = Provider<MemoEngagementClient>((ref) {
  return _MemosApiMemoEngagementClient(ref);
});

final memosLiveRefreshEventSourceProvider =
    Provider<MemosLiveRefreshEventSource?>((ref) {
      final session = ref.watch(appSessionProvider);
      final account = session.valueOrNull?.currentAccount;
      if (account == null ||
          ref.watch(currentAccountApiRoutingBlockedProvider)) {
        return null;
      }

      final sessionController = ref.read(appSessionProvider.notifier);
      final versionRaw = sessionController
          .resolveEffectiveServerVersionForAccount(account: account);
      final version = parseMemoApiVersion(versionRaw);
      if (version == null || !supportsMemosLiveRefresh(version)) return null;

      final token = account.personalAccessToken.trim();
      if (token.isEmpty) return null;

      return MemosLiveRefreshApi(
        baseUrl: account.baseUrl,
        personalAccessToken: token,
        version: version,
        isRouteCurrent: () =>
            sessionController.isAccountApiRouteCurrent(account, version),
      );
    });

final memoEngagementLiveRefreshRegistryProvider =
    Provider<MemoEngagementLiveRefreshRegistry>((ref) {
      final registry = MemoEngagementLiveRefreshRegistry();
      ref.onDispose(registry.dispose);
      return registry;
    });

final memoEngagementLiveRefreshCoordinatorProvider =
    Provider.autoDispose<MemoEngagementLiveRefreshCoordinator>((ref) {
      final coordinator = MemoEngagementLiveRefreshCoordinator(
        ref: ref,
        registry: ref.watch(memoEngagementLiveRefreshRegistryProvider),
        eventSource: ref.watch(memosLiveRefreshEventSourceProvider),
      );
      ref.onDispose(coordinator.dispose);
      coordinator.start();
      return coordinator;
    });

final memoEngagementLiveRefreshRegistrationProvider = Provider.autoDispose
    .family<void, MemoEngagementRequest>((ref, request) {
      final registry = ref.watch(memoEngagementLiveRefreshRegistryProvider);
      registry.activate(request);
      ref.watch(memoEngagementLiveRefreshCoordinatorProvider);
      ref.onDispose(() {
        registry.deactivate(request);
      });
    });

/// While watched: a comment panel of the memo is open (the detail screen,
/// its sheet, the desktop preview), not only a card. The read a server event
/// asks for (0.31, 26.x) reads again the comments and likes of these memos
/// alone, so a busy server does not keep every card on screen reading.
final memoEngagementOpenPanelProvider = Provider.autoDispose
    .family<void, MemoEngagementRequest>((ref, request) {
      final registry = ref.watch(memoEngagementLiveRefreshRegistryProvider);
      registry.openPanel(request);
      ref.onDispose(() => registry.closePanel(request));
    });

final memoEngagementControllerProvider =
    StateNotifierProvider.family<
      MemoEngagementController,
      MemoEngagementState,
      MemoEngagementRequest
    >((ref, request) {
      return MemoEngagementController(
        ref: ref,
        client: ref.watch(memoEngagementClientProvider),
        request: request,
      );
    });

abstract class MemoEngagementClient {
  Future<({List<Reaction> reactions, String nextPageToken, int totalSize})>
  listMemoReactions({required String memoUid, int pageSize = 50});

  Future<({List<Memo> memos, String nextPageToken, int totalSize})>
  listMemoComments({required String memoUid, int pageSize = 50});

  Future<Reaction> upsertMemoReaction({
    required String memoUid,
    required String reactionType,
  });

  Future<void> deleteMemoReaction({required Reaction reaction});

  Future<Memo> createMemoComment({
    required String memoUid,
    required String content,
    required String visibility,
  });

  /// Whether this server's comments may be changed and deleted from the
  /// app: 0.31 and the calendar releases, with the comment write on.
  bool get editsMemoComments;

  Future<Memo> updateMemoComment({
    required String commentUid,
    required String content,
  });

  Future<void> deleteMemoComment({required String commentUid});
}

class _MemosApiMemoEngagementClient implements MemoEngagementClient {
  const _MemosApiMemoEngagementClient(this._ref);

  final Ref _ref;

  MemosApi get _api => _ref.read(memosApiProvider);

  @override
  Future<({List<Reaction> reactions, String nextPageToken, int totalSize})>
  listMemoReactions({required String memoUid, int pageSize = 50}) {
    return _api.listMemoReactions(memoUid: memoUid, pageSize: pageSize);
  }

  @override
  Future<({List<Memo> memos, String nextPageToken, int totalSize})>
  listMemoComments({required String memoUid, int pageSize = 50}) {
    return _api.listMemoComments(memoUid: memoUid, pageSize: pageSize);
  }

  @override
  Future<Reaction> upsertMemoReaction({
    required String memoUid,
    required String reactionType,
  }) {
    return _api.upsertMemoReaction(
      memoUid: memoUid,
      reactionType: reactionType,
    );
  }

  @override
  Future<void> deleteMemoReaction({required Reaction reaction}) {
    return _api.deleteMemoReaction(reaction: reaction);
  }

  @override
  Future<Memo> createMemoComment({
    required String memoUid,
    required String content,
    required String visibility,
  }) {
    return _api.createMemoComment(
      memoUid: memoUid,
      content: content,
      visibility: visibility,
    );
  }

  @override
  bool get editsMemoComments {
    final api = _api;
    return api.editsMemoComments && api.allowsWrite(MemosPilotWrite.comments);
  }

  @override
  Future<Memo> updateMemoComment({
    required String commentUid,
    required String content,
  }) {
    return _api.updateMemoComment(commentUid: commentUid, content: content);
  }

  @override
  Future<void> deleteMemoComment({required String commentUid}) {
    return _api.deleteMemoComment(commentUid: commentUid);
  }
}

class MemoEngagementLiveRefreshRegistry {
  MemoEngagementLiveRefreshRegistry({
    this.coalesceDelay = const Duration(milliseconds: 120),
  });

  final Duration coalesceDelay;
  final Set<MemoEngagementRequest> _activeRequests = <MemoEngagementRequest>{};
  final Map<String, _PendingEngagementRefresh> _pendingRefreshes =
      <String, _PendingEngagementRefresh>{};
  final Map<String, Timer> _pendingTimers = <String, Timer>{};
  final Set<MemoEngagementRequest> _openPanels = <MemoEngagementRequest>{};
  int _generation = 0;

  bool get hasActiveRequests => _activeRequests.isNotEmpty;

  /// Counts the pulls of the server. Comments and likes read before the
  /// latest pull are out of date: a memo shown again reads them once more.
  int get generation => _generation;

  Set<String> get activeMemoUids {
    return _activeRequests
        .map((request) => request.normalizedMemoUid)
        .where((uid) => uid.isNotEmpty)
        .toSet();
  }

  void activate(MemoEngagementRequest request) {
    if (request.normalizedMemoUid.isEmpty) return;
    _activeRequests.add(request);
  }

  void deactivate(MemoEngagementRequest request) {
    _activeRequests.remove(request);
  }

  /// The memos whose comment panel is open now.
  Set<String> get openPanelMemoUids => {
    for (final request in _openPanels)
      if (request.normalizedMemoUid.isNotEmpty) request.normalizedMemoUid,
  };

  void openPanel(MemoEngagementRequest request) {
    if (request.normalizedMemoUid.isEmpty) return;
    _openPanels.add(request);
  }

  void closePanel(MemoEngagementRequest request) {
    _openPanels.remove(request);
  }

  void scheduleEvent(Ref ref, MemosLiveRefreshEvent event) {
    final uid = event.targetMemoUid?.trim();
    if (uid == null || uid.isEmpty) return;
    if (!event.refreshesReactions && !event.refreshesComments) return;
    if (!_hasActiveRequestForUid(uid)) return;

    final pending = _pendingRefreshes.putIfAbsent(
      uid,
      _PendingEngagementRefresh.new,
    );
    pending.reactions = pending.reactions || event.refreshesReactions;
    pending.comments = pending.comments || event.refreshesComments;
    _pendingTimers[uid] ??= Timer(coalesceDelay, () {
      final refresh = _pendingRefreshes.remove(uid);
      _pendingTimers.remove(uid);
      if (refresh == null) return;
      unawaited(
        _refreshUid(
          ref,
          uid,
          reactions: refresh.reactions,
          comments: refresh.comments,
        ),
      );
    });
  }

  Future<void> refreshFromEvent(Ref ref, MemosLiveRefreshEvent event) async {
    final uid = event.targetMemoUid?.trim();
    if (uid == null || uid.isEmpty) return;
    if (!event.refreshesReactions && !event.refreshesComments) return;
    await _refreshUid(
      ref,
      uid,
      reactions: event.refreshesReactions,
      comments: event.refreshesComments,
    );
  }

  /// After pull-to-refresh: every memo on screen reads its comments
  /// and likes again now, and every other memo the next time it is shown.
  /// Another device's comments, edited comments and likes change nothing the
  /// memo sync reads (not even the memo's update time), so only this shows
  /// them before the app starts again.
  Future<void> refreshAfterPull(Ref ref) {
    _generation += 1;
    return refreshAll(ref);
  }

  /// After the read a server event asks for (0.31, 26.x): the memos whose
  /// comment panel is open read their comments and likes again; cards do
  /// not, and nothing is marked out of date.
  Future<void> refreshOpenPanels(Ref ref) async {
    final requests = List<MemoEngagementRequest>.from(_openPanels);
    await Future.wait(
      requests.map(
        (request) =>
            _refreshRequest(ref, request, reactions: true, comments: true),
      ),
    );
  }

  Future<void> refreshAll(Ref ref) async {
    final requests = List<MemoEngagementRequest>.from(_activeRequests);
    await Future.wait(
      requests.map(
        (request) =>
            _refreshRequest(ref, request, reactions: true, comments: true),
      ),
    );
  }

  void dispose() {
    for (final timer in _pendingTimers.values) {
      timer.cancel();
    }
    _pendingTimers.clear();
    _pendingRefreshes.clear();
    _activeRequests.clear();
    _openPanels.clear();
  }

  bool _hasActiveRequestForUid(String uid) {
    return _activeRequests.any((request) => request.normalizedMemoUid == uid);
  }

  Future<void> _refreshUid(
    Ref ref,
    String uid, {
    required bool reactions,
    required bool comments,
  }) async {
    final requests = _activeRequests
        .where((request) => request.normalizedMemoUid == uid)
        .toList(growable: false);
    await Future.wait(
      requests.map(
        (request) => _refreshRequest(
          ref,
          request,
          reactions: reactions,
          comments: comments,
        ),
      ),
    );
  }

  Future<void> _refreshRequest(
    Ref ref,
    MemoEngagementRequest request, {
    required bool reactions,
    required bool comments,
  }) async {
    final controller = ref.read(
      memoEngagementControllerProvider(request).notifier,
    );
    await Future.wait(<Future<void>>[
      if (reactions) controller.loadReactions(force: true),
      if (comments) controller.loadComments(force: true),
    ]);
  }
}

class MemoEngagementLiveRefreshCoordinator {
  MemoEngagementLiveRefreshCoordinator({
    required Ref ref,
    required MemoEngagementLiveRefreshRegistry registry,
    required MemosLiveRefreshEventSource? eventSource,
    this.initialReconnectDelay = const Duration(seconds: 1),
    this.maxReconnectDelay = const Duration(seconds: 30),
  }) : _ref = ref,
       _registry = registry,
       _eventSource = eventSource;

  final Ref _ref;
  final MemoEngagementLiveRefreshRegistry _registry;
  final MemosLiveRefreshEventSource? _eventSource;
  final Duration initialReconnectDelay;
  final Duration maxReconnectDelay;

  StreamSubscription<MemosLiveRefreshEvent>? _subscription;
  Timer? _reconnectTimer;
  bool _disposed = false;
  bool _started = false;
  int _reconnectAttempt = 0;

  void start() {
    if (_started) return;
    _started = true;
    _connect();
  }

  void dispose() {
    _disposed = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
  }

  void _connect() {
    if (_disposed || !_registry.hasActiveRequests) return;
    final eventSource = _eventSource;
    if (eventSource == null || !eventSource.isSupported) return;

    var connected = false;
    _subscription = eventSource
        .watchEvents(
          onConnected: () {
            connected = true;
            _reconnectAttempt = 0;
            scheduleMicrotask(() {
              if (_disposed || !_registry.hasActiveRequests) return;
              unawaited(_registry.refreshAll(_ref));
            });
          },
        )
        .listen(
          (event) {
            _registry.scheduleEvent(_ref, event);
          },
          onError: (_, _) {
            _subscription = null;
            _scheduleReconnect();
          },
          onDone: () {
            _subscription = null;
            if (connected) {
              _scheduleReconnect();
            }
          },
        );
  }

  void _scheduleReconnect() {
    if (_disposed || !_registry.hasActiveRequests) return;
    final eventSource = _eventSource;
    if (eventSource == null || !eventSource.isSupported) return;

    _reconnectTimer?.cancel();
    _reconnectAttempt += 1;
    final delay = _nextReconnectDelay();
    _reconnectTimer = Timer(delay, _connect);
  }

  Duration _nextReconnectDelay() {
    var delayMs = initialReconnectDelay.inMilliseconds;
    for (var i = 1; i < _reconnectAttempt; i += 1) {
      delayMs *= 2;
      if (delayMs >= maxReconnectDelay.inMilliseconds) {
        return maxReconnectDelay;
      }
    }
    return Duration(milliseconds: delayMs);
  }
}

class _PendingEngagementRefresh {
  bool reactions = false;
  bool comments = false;
}

class MemoEngagementRequest {
  const MemoEngagementRequest({
    required this.memoUid,
    required this.memoVisibility,
  });

  final String memoUid;
  final String memoVisibility;

  String get normalizedMemoUid => memoUid.trim();

  String get normalizedMemoVisibility {
    final value = memoVisibility.trim();
    return value.isEmpty ? 'PUBLIC' : value;
  }

  @override
  bool operator ==(Object other) {
    return other is MemoEngagementRequest &&
        other.memoUid == memoUid &&
        other.memoVisibility == memoVisibility;
  }

  @override
  int get hashCode => Object.hash(memoUid, memoVisibility);
}

class MemoReactionSummary {
  const MemoReactionSummary({required this.reactionType, required this.count});

  final String reactionType;
  final int count;

  @override
  bool operator ==(Object other) {
    return other is MemoReactionSummary &&
        other.reactionType == reactionType &&
        other.count == count;
  }

  @override
  int get hashCode => Object.hash(reactionType, count);

  @override
  String toString() {
    return 'MemoReactionSummary(reactionType: $reactionType, count: $count)';
  }
}

class MemoEngagementSnapshot {
  const MemoEngagementSnapshot({
    this.reactions = const <Reaction>[],
    this.comments = const <Memo>[],
    this.likeTotal = 0,
    this.commentTotal = 0,
  });

  final List<Reaction> reactions;
  final List<Memo> comments;
  final int likeTotal;
  final int commentTotal;

  int get likeCount {
    if (likeTotal > 0) return likeTotal;
    return countMemoLikeCreators(reactions);
  }

  int get visibleCommentCount {
    if (commentTotal > 0) return commentTotal;
    return comments.length;
  }

  bool get hasEngagement {
    return likeCount > 0 ||
        visibleCommentCount > 0 ||
        otherReactionSummaries.isNotEmpty;
  }

  List<Reaction> get likeReactions {
    return reactions.where(isMemoLikeReaction).toList(growable: false);
  }

  List<MemoReactionSummary> get otherReactionSummaries {
    return memoOtherReactionSummaries(reactions);
  }

  bool hasUserLike(String currentUser) {
    return hasCurrentUserMemoLike(reactions, currentUser);
  }

  bool hasUserComment(String currentUser) {
    final normalized = currentUser.trim();
    if (normalized.isEmpty) return false;
    return comments.any((comment) => comment.creator.trim() == normalized);
  }

  MemoEngagementSnapshot copyWith({
    List<Reaction>? reactions,
    List<Memo>? comments,
    int? likeTotal,
    int? commentTotal,
  }) {
    return MemoEngagementSnapshot(
      reactions: reactions ?? this.reactions,
      comments: comments ?? this.comments,
      likeTotal: likeTotal ?? this.likeTotal,
      commentTotal: commentTotal ?? this.commentTotal,
    );
  }
}

const Object _unset = Object();

class MemoEngagementState {
  const MemoEngagementState({
    this.snapshot = const MemoEngagementSnapshot(),
    this.reactionsLoaded = false,
    this.commentsLoaded = false,
    this.reactionsLoading = false,
    this.commentsLoading = false,
    this.reactionUpdating = false,
    this.commentSending = false,
    this.reactionsError,
    this.commentsError,
  });

  final MemoEngagementSnapshot snapshot;
  final bool reactionsLoaded;
  final bool commentsLoaded;
  final bool reactionsLoading;
  final bool commentsLoading;
  final bool reactionUpdating;
  final bool commentSending;
  final String? reactionsError;
  final String? commentsError;

  bool get loaded => reactionsLoaded && commentsLoaded;
  bool get loading => reactionsLoading || commentsLoading;

  MemoEngagementState copyWith({
    MemoEngagementSnapshot? snapshot,
    bool? reactionsLoaded,
    bool? commentsLoaded,
    bool? reactionsLoading,
    bool? commentsLoading,
    bool? reactionUpdating,
    bool? commentSending,
    Object? reactionsError = _unset,
    Object? commentsError = _unset,
  }) {
    return MemoEngagementState(
      snapshot: snapshot ?? this.snapshot,
      reactionsLoaded: reactionsLoaded ?? this.reactionsLoaded,
      commentsLoaded: commentsLoaded ?? this.commentsLoaded,
      reactionsLoading: reactionsLoading ?? this.reactionsLoading,
      commentsLoading: commentsLoading ?? this.commentsLoading,
      reactionUpdating: reactionUpdating ?? this.reactionUpdating,
      commentSending: commentSending ?? this.commentSending,
      reactionsError: identical(reactionsError, _unset)
          ? this.reactionsError
          : reactionsError as String?,
      commentsError: identical(commentsError, _unset)
          ? this.commentsError
          : commentsError as String?,
    );
  }
}

class MemoEngagementController extends StateNotifier<MemoEngagementState> {
  MemoEngagementController({
    required Ref ref,
    required MemoEngagementClient client,
    required MemoEngagementRequest request,
  }) : _ref = ref,
       _client = client,
       _request = request,
       super(const MemoEngagementState());

  final Ref _ref;
  final MemoEngagementClient _client;
  final MemoEngagementRequest _request;

  Future<void>? _reactionsLoadFuture;
  Future<void>? _commentsLoadFuture;

  // The pull generation each list was last read in, and the one the read on
  // its way was sent in (see MemoEngagementLiveRefreshRegistry.generation).
  int? _reactionsGeneration;
  int? _commentsGeneration;
  int? _reactionsLoadGeneration;
  int? _commentsLoadGeneration;

  int get _generation =>
      _ref.read(memoEngagementLiveRefreshRegistryProvider).generation;

  Future<void> load({bool force = false}) async {
    await Future.wait(<Future<void>>[
      loadReactions(force: force),
      loadComments(force: force),
    ]);
  }

  Future<void> loadReactions({bool force = false}) {
    final uid = _request.normalizedMemoUid;
    if (uid.isEmpty) return Future<void>.value();
    final generation = _generation;
    if (!force && state.reactionsLoaded && _reactionsGeneration == generation) {
      return Future<void>.value();
    }
    final inFlight = _reactionsLoadFuture;
    if (inFlight != null) {
      // A read sent before the latest pull does not stand for it.
      if (_reactionsLoadGeneration == generation) return inFlight;
      return inFlight.then((_) => loadReactions(force: force));
    }
    final future = _loadReactions(uid, generation);
    _reactionsLoadFuture = future;
    _reactionsLoadGeneration = generation;
    future.whenComplete(() {
      if (identical(_reactionsLoadFuture, future)) {
        _reactionsLoadFuture = null;
      }
    });
    return future;
  }

  Future<void> loadComments({bool force = false}) {
    final uid = _request.normalizedMemoUid;
    if (uid.isEmpty) return Future<void>.value();
    final generation = _generation;
    if (!force && state.commentsLoaded && _commentsGeneration == generation) {
      return Future<void>.value();
    }
    final inFlight = _commentsLoadFuture;
    if (inFlight != null) {
      // A read sent before the latest pull does not stand for it.
      if (_commentsLoadGeneration == generation) return inFlight;
      return inFlight.then((_) => loadComments(force: force));
    }
    final future = _loadComments(uid, generation);
    _commentsLoadFuture = future;
    _commentsLoadGeneration = generation;
    future.whenComplete(() {
      if (identical(_commentsLoadFuture, future)) {
        _commentsLoadFuture = null;
      }
    });
    return future;
  }

  Future<void> _loadReactions(String uid, int generation) async {
    state = state.copyWith(reactionsLoading: true, reactionsError: null);
    try {
      final result = await _client.listMemoReactions(
        memoUid: uid,
        pageSize: 50,
      );
      final reactions = result.reactions;
      state = state.copyWith(
        snapshot: state.snapshot.copyWith(
          reactions: reactions,
          likeTotal: countMemoLikeCreators(reactions),
        ),
        reactionsLoaded: true,
        reactionsError: null,
      );
      _reactionsGeneration = generation;
    } catch (error) {
      state = state.copyWith(reactionsError: error.toString());
    } finally {
      state = state.copyWith(reactionsLoading: false);
    }
  }

  Future<void> _loadComments(String uid, int generation) async {
    state = state.copyWith(commentsLoading: true, commentsError: null);
    try {
      final result = await _client.listMemoComments(memoUid: uid, pageSize: 50);
      final comments = result.memos;
      final total = result.totalSize > 0 ? result.totalSize : comments.length;
      state = state.copyWith(
        snapshot: state.snapshot.copyWith(
          comments: comments,
          commentTotal: total,
        ),
        commentsLoaded: true,
        commentsError: null,
      );
      _commentsGeneration = generation;
    } catch (error) {
      state = state.copyWith(commentsError: error.toString());
    } finally {
      state = state.copyWith(commentsLoading: false);
    }
  }

  Future<void> toggleLike() async {
    final uid = _request.normalizedMemoUid;
    if (uid.isEmpty || state.reactionUpdating) return;
    final currentUser = _currentUserName();
    if (currentUser.isEmpty) return;

    final previous = List<Reaction>.from(state.snapshot.reactions);
    final mine = previous
        .where(
          (reaction) =>
              isMemoLikeReaction(reaction) &&
              reaction.creator.trim() == currentUser,
        )
        .toList(growable: false);

    state = state.copyWith(reactionUpdating: true);
    try {
      if (mine.isNotEmpty) {
        final updated = previous
            .where((reaction) => !mine.contains(reaction))
            .toList(growable: false);
        _updateReactions(updated);
        for (final reaction in mine) {
          await _client.deleteMemoReaction(reaction: reaction);
        }
      } else {
        final optimistic = Reaction(
          name: '',
          creator: currentUser,
          contentId: 'memos/$uid',
          reactionType: kMemoLikeReactionType,
        );
        final updated = [...previous, optimistic];
        _updateReactions(updated);
        final created = await _client.upsertMemoReaction(
          memoUid: uid,
          reactionType: kMemoLikeReactionType,
        );
        final current = List<Reaction>.from(state.snapshot.reactions);
        final index = current.indexWhere(
          (reaction) =>
              isMemoLikeReaction(reaction) &&
              reaction.creator.trim() == currentUser &&
              reaction.name.trim().isEmpty,
        );
        if (index >= 0) {
          current[index] = created;
        } else {
          current.add(created);
        }
        _updateReactions(current);
      }
    } catch (_) {
      _updateReactions(previous);
      rethrow;
    } finally {
      state = state.copyWith(reactionUpdating: false);
    }
  }

  Future<Memo?> createComment(String content) async {
    final uid = _request.normalizedMemoUid;
    final trimmed = content.trim();
    if (uid.isEmpty || trimmed.isEmpty || state.commentSending) return null;

    state = state.copyWith(commentSending: true);
    try {
      final created = await _client.createMemoComment(
        memoUid: uid,
        content: trimmed,
        visibility: _request.normalizedMemoVisibility,
      );
      final comments = <Memo>[created, ...state.snapshot.comments];
      final currentTotal = state.snapshot.visibleCommentCount;
      state = state.copyWith(
        snapshot: state.snapshot.copyWith(
          comments: comments,
          commentTotal: currentTotal + 1,
        ),
        commentsLoaded: true,
        commentsError: null,
      );
      // A list never read counts as read now, as it did before pulls were
      // counted; one read before the latest pull stays out of date.
      _commentsGeneration ??= _generation;
      return created;
    } catch (_) {
      rethrow;
    } finally {
      state = state.copyWith(commentSending: false);
    }
  }

  /// Whether the app offers to change and delete [comment]: the user's own
  /// comment, on a server where comments are changed from the app. Only its
  /// author or an instance admin may change a comment; the app offers it to
  /// the author alone, and the server stays the judge (403).
  bool canChangeComment(Memo comment) {
    final currentUser = _currentUserName();
    if (currentUser.isEmpty || comment.creator.trim() != currentUser) {
      return false;
    }
    if (comment.uid.trim().isEmpty || comment.name.startsWith('local/')) {
      return false;
    }
    try {
      return _client.editsMemoComments;
    } catch (_) {
      return false;
    }
  }

  /// Changes the text of [comment] on the server and shows the server's
  /// answer. Nothing changes here when the server refuses.
  Future<Memo?> updateComment(Memo comment, String content) async {
    final trimmed = content.trim();
    final uid = comment.uid.trim();
    if (uid.isEmpty || trimmed.isEmpty || state.commentSending) return null;
    if (trimmed == comment.content.trim()) return comment;

    state = state.copyWith(commentSending: true);
    try {
      final updated = await _client.updateMemoComment(
        commentUid: uid,
        content: trimmed,
      );
      state = state.copyWith(
        snapshot: state.snapshot.copyWith(
          comments: [
            for (final current in state.snapshot.comments)
              current.uid == uid ? updated : current,
          ],
        ),
      );
      return updated;
    } finally {
      state = state.copyWith(commentSending: false);
    }
  }

  /// Deletes [comment] on the server, then drops it from the list and the
  /// count. Nothing changes here when the server refuses.
  Future<void> deleteComment(Memo comment) async {
    final uid = comment.uid.trim();
    if (uid.isEmpty || state.commentSending) return;

    state = state.copyWith(commentSending: true);
    try {
      await _client.deleteMemoComment(commentUid: uid);
      final remaining = [
        for (final current in state.snapshot.comments)
          if (current.uid != uid) current,
      ];
      final removed = state.snapshot.comments.length - remaining.length;
      final total = state.snapshot.visibleCommentCount - removed;
      state = state.copyWith(
        snapshot: state.snapshot.copyWith(
          comments: remaining,
          commentTotal: total < 0 ? 0 : total,
        ),
      );
    } finally {
      state = state.copyWith(commentSending: false);
    }
  }

  void _updateReactions(List<Reaction> reactions) {
    state = state.copyWith(
      snapshot: state.snapshot.copyWith(
        reactions: reactions,
        likeTotal: countMemoLikeCreators(reactions),
      ),
      reactionsLoaded: true,
      reactionsError: null,
    );
    // As for a new comment: never read counts as read now.
    _reactionsGeneration ??= _generation;
  }

  String _currentUserName() {
    return _ref
            .read(appSessionProvider)
            .valueOrNull
            ?.currentAccount
            ?.user
            .name
            .trim() ??
        '';
  }
}

bool isMemoLikeReaction(Reaction reaction) {
  final type = reaction.reactionType.trim();
  return type == kMemoLikeReactionType || type == 'HEART';
}

int countMemoLikeCreators(Iterable<Reaction> reactions) {
  final creators = <String>{};
  for (final reaction in reactions) {
    if (!isMemoLikeReaction(reaction)) continue;
    final creator = reaction.creator.trim();
    if (creator.isEmpty) continue;
    creators.add(creator);
  }
  return creators.length;
}

bool hasCurrentUserMemoLike(Iterable<Reaction> reactions, String currentUser) {
  final normalized = currentUser.trim();
  if (normalized.isEmpty) return false;
  return reactions.any(
    (reaction) =>
        isMemoLikeReaction(reaction) && reaction.creator.trim() == normalized,
  );
}

List<Reaction> uniqueMemoCreatorReactions(Iterable<Reaction> reactions) {
  final seen = <String>{};
  final unique = <Reaction>[];
  for (final reaction in reactions) {
    final creator = reaction.creator.trim();
    if (creator.isEmpty) continue;
    if (seen.add(creator)) {
      unique.add(reaction);
    }
  }
  return unique;
}

List<MemoReactionSummary> memoOtherReactionSummaries(
  Iterable<Reaction> reactions,
) {
  final creatorsByType = <String, Set<String>>{};
  final anonymousCounts = <String, int>{};
  for (final reaction in reactions) {
    if (isMemoLikeReaction(reaction)) continue;
    final type = reaction.reactionType.trim();
    if (type.isEmpty) continue;
    final creator = reaction.creator.trim();
    if (creator.isEmpty) {
      anonymousCounts[type] = (anonymousCounts[type] ?? 0) + 1;
      continue;
    }
    creatorsByType.putIfAbsent(type, () => <String>{}).add(creator);
  }

  final summaries = <MemoReactionSummary>[];
  for (final entry in creatorsByType.entries) {
    summaries.add(
      MemoReactionSummary(reactionType: entry.key, count: entry.value.length),
    );
  }
  for (final entry in anonymousCounts.entries) {
    final index = summaries.indexWhere(
      (summary) => summary.reactionType == entry.key,
    );
    if (index >= 0) {
      final current = summaries[index];
      summaries[index] = MemoReactionSummary(
        reactionType: current.reactionType,
        count: current.count + entry.value,
      );
    } else {
      summaries.add(
        MemoReactionSummary(reactionType: entry.key, count: entry.value),
      );
    }
  }
  summaries.sort((a, b) {
    final countCompare = b.count.compareTo(a.count);
    if (countCompare != 0) return countCompare;
    return a.reactionType.compareTo(b.reactionType);
  });
  return summaries;
}
