part of 'memos_providers.dart';

final memosStreamProvider = StreamProvider.family<List<LocalMemo>, MemosQuery>((
  ref,
  query,
) {
  final coordinator = ref.watch(memoSearchCoordinatorProvider);
  ref.watch(databaseProvider);
  return coordinator.watchLocalMemos(query);
});

final remoteSearchMemosProvider =
    StreamProvider.family<List<LocalMemo>, MemosQuery>((ref, query) async* {
      final coordinator = ref.watch(memoSearchCoordinatorProvider);
      final db = ref.watch(databaseProvider);
      final account = ref.watch(appSessionProvider).valueOrNull?.currentAccount;
      if (account == null) {
        yield* coordinator.watchLocalMemos(query);
        return;
      }

      ref.watch(memosApiProvider);
      ref.watch(logManagerProvider);
      var seed = await coordinator.loadRemoteSearchSeed(query: query);
      yield seed;

      await for (final _ in db.changes) {
        seed = await coordinator.refreshRemoteSearchResults(
          seed: seed,
          query: query,
        );
        yield seed;
      }
    });

final shortcutMemosProvider =
    StreamProvider.family<List<LocalMemo>, ShortcutMemosQuery>(
      (ref, query) => _watchShortcutMemos(ref, query),
    );

typedef ScopedShortcutMemosQuery = ({
  ShortcutSource source,
  bool isMemoView,
  ShortcutMemosQuery query,
});

final scopedShortcutMemosProvider = StreamProvider.autoDispose
    .family<List<LocalMemo>, ScopedShortcutMemosQuery>((ref, request) {
      final source = ref.watch(shortcutSourceProvider);
      if (source != request.source) return Stream.value(const <LocalMemo>[]);
      var active = true;
      ref.onDispose(() => active = false);
      return _watchShortcutMemos(
        ref,
        request.query,
        isMemoView: request.isMemoView,
        isCurrent: () => active && ref.read(shortcutSourceProvider) == source,
      );
    });

Stream<List<LocalMemo>> _watchShortcutMemos(
  Ref ref,
  ShortcutMemosQuery query, {
  bool isMemoView = false,
  bool Function()? isCurrent,
}) async* {
  if (isCurrent?.call() == false) return;
  final coordinator = ref.watch(memoSearchCoordinatorProvider);
  if (isMemoView) {
    ref.watch(memosApiProvider);
    final results = await coordinator.loadShortcutRemoteSeed(
      query: query,
      isMemoView: true,
      isCurrent: isCurrent,
    );
    if (isCurrent?.call() == false) return;
    // The server alone decides which memos a View holds. A memo changed on
    // this device and not on the server yet is shown as the device has it,
    // as the home list shows it, and is followed as it changes here; the
    // server is not asked again for that.
    yield results;
    final db = ref.watch(databaseProvider);
    final unsent = _UnsentLocalEdits(results);
    // The first event reads the device rows once the changes are listened
    // to, so a write that lands meanwhile is not missed.
    await for (final _ in _coalescedWhileBusy(db.changes)) {
      if (isCurrent?.call() == false) return;
      final changed = await unsent.refresh(db);
      if (isCurrent?.call() == false) return;
      if (changed) yield unsent.shown;
    }
    return;
  }
  final db = ref.watch(databaseProvider);
  final account = ref.watch(appSessionProvider).valueOrNull?.currentAccount;
  final pageSize = query.pageSize > 0 ? query.pageSize : 200;
  const int? localCandidateLimit = null;
  final initialPredicate = _buildShortcutPredicate(query.shortcutFilter);

  if (account == null) {
    if (initialPredicate != null) {
      yield* coordinator._watchLocalFilteredMemos(
        searchQuery: query.searchQuery,
        state: query.state,
        tag: query.tag,
        startTimeSec: query.startTimeSec,
        endTimeSecExclusive: query.endTimeSecExclusive,
        advancedFilters: query.advancedFilters,
        pageSize: pageSize,
        candidateLimit: localCandidateLimit,
        predicate: initialPredicate,
      );
    } else {
      yield* coordinator.watchLocalMemos((
        searchQuery: query.searchQuery,
        state: query.state,
        tag: query.tag,
        startTimeSec: query.startTimeSec,
        endTimeSecExclusive: query.endTimeSecExclusive,
        advancedFilters: query.advancedFilters,
        sortOrder: MemoSortOrder.createDesc,
        pageSize: query.pageSize,
      ));
    }
    return;
  }

  if (initialPredicate != null) {
    yield* coordinator._watchLocalFilteredMemos(
      searchQuery: query.searchQuery,
      state: query.state,
      tag: query.tag,
      startTimeSec: query.startTimeSec,
      endTimeSecExclusive: query.endTimeSecExclusive,
      advancedFilters: query.advancedFilters,
      pageSize: pageSize,
      candidateLimit: localCandidateLimit,
      predicate: initialPredicate,
    );
    return;
  }

  ref.watch(memosApiProvider);
  var seed = await coordinator.loadShortcutRemoteSeed(
    query: query,
    isCurrent: isCurrent,
  );
  if (isCurrent?.call() == false) return;
  yield seed;

  await for (final _ in db.changes) {
    if (isCurrent?.call() == false) return;
    seed = await coordinator.refreshShortcutResults(seed: seed, query: query);
    if (isCurrent?.call() == false) return;
    yield seed;
  }
}

final quickSearchMemosProvider =
    StreamProvider.family<List<LocalMemo>, QuickSearchMemosQuery>((ref, query) {
      final coordinator = ref.watch(memoSearchCoordinatorProvider);
      ref.watch(databaseProvider);
      final pageSize = query.pageSize > 0 ? query.pageSize : 200;
      const int? localCandidateLimit = null;
      return coordinator._watchLocalFilteredMemos(
        searchQuery: query.searchQuery,
        state: query.state,
        tag: query.tag,
        startTimeSec: query.startTimeSec,
        endTimeSecExclusive: query.endTimeSecExclusive,
        advancedFilters: query.advancedFilters,
        pageSize: pageSize,
        candidateLimit: localCandidateLimit,
        predicate: _buildQuickSearchPredicate(
          kind: query.kind,
          nowLocal: DateTime.now(),
        ),
      );
    });

final aiSemanticMemoSearchServiceProvider =
    Provider<AiSemanticMemoSearchService>((ref) {
      return AiSemanticMemoSearchService(
        repository: AiAnalysisRepository(
          ref.watch(databaseProvider),
          writeGateway: ref.watch(desktopDbWriteGatewayProvider),
        ),
        runtime: AiTaskRuntime(registry: ref.watch(aiProviderRegistryProvider)),
        readCurrentSettings: () => ref.read(aiSettingsProvider),
      );
    });

final aiSearchIndexPreflightProvider =
    FutureProvider.family<
      AiSemanticMemoSearchIndexPreflight,
      AiSearchMemosQuery
    >((ref, query) async {
      final normalizedSearch = MemoSearchMatcher.normalizeQuery(
        query.searchQuery,
      );
      if (normalizedSearch.isEmpty) {
        return AiSemanticMemoSearchIndexPreflight.empty;
      }
      final service = ref.watch(aiSemanticMemoSearchServiceProvider);
      final settings = ref.watch(aiSettingsProvider);
      return service.estimateIndexWorkForSearchScope(
        settings: settings,
        query: normalizedSearch,
        state: query.state,
        tag: query.tag,
        startTimeSec: query.startTimeSec,
        endTimeSecExclusive: query.endTimeSecExclusive,
      );
    });

final aiSearchMemosProvider =
    FutureProvider.family<List<LocalMemo>, AiSearchMemosQuery>((
      ref,
      query,
    ) async {
      final service = ref.watch(aiSemanticMemoSearchServiceProvider);
      final settings = ref.watch(aiSettingsProvider);
      final logManager = ref.watch(logManagerProvider);
      final pageSize = query.pageSize > 0 ? query.pageSize : 200;
      final normalizedSearch = MemoSearchMatcher.normalizeQuery(
        query.searchQuery,
      );
      if (normalizedSearch.isEmpty) return const <LocalMemo>[];

      try {
        final result = await service.search(
          settings: settings,
          query: normalizedSearch,
          state: query.state,
          tag: query.tag,
          startTimeSec: query.startTimeSec,
          endTimeSecExclusive: query.endTimeSecExclusive,
          limit: pageSize * 3,
        );
        final filtered = filterAiSearchHitsForMemoList(
          result.hits,
          advancedFilters: query.advancedFilters,
          pageSize: pageSize,
        );
        logManager.info(
          'AI search flow completed',
          context: <String, Object?>{
            'queryLength': normalizedSearch.length,
            'readyChunks': result.readyChunkCount,
            'scoredChunks': result.scoredChunkCount,
            'rawHitCount': result.hits.length,
            'resultCount': filtered.length,
          },
        );
        return filtered;
      } catch (error, stackTrace) {
        logManager.warn(
          'AI search flow failed',
          error: error,
          stackTrace: stackTrace,
          context: <String, Object?>{
            'queryLength': normalizedSearch.length,
            'state': query.state,
            'tag': query.tag,
          },
        );
        rethrow;
      }
    });

List<LocalMemo> filterAiSearchHitsForMemoList(
  Iterable<AiSemanticMemoSearchHit> hits, {
  required AdvancedSearchFilters advancedFilters,
  required int pageSize,
}) {
  final normalizedFilters = advancedFilters.normalized();
  final normalizedPageSize = pageSize > 0 ? pageSize : null;
  final filtered = <LocalMemo>[];
  for (final hit in hits) {
    if (!normalizedFilters.matches(hit.memo)) continue;
    filtered.add(hit.memo);
    if (normalizedPageSize != null && filtered.length >= normalizedPageSize) {
      break;
    }
  }
  return filtered;
}

List<LocalMemo> _applyAdvancedFiltersToRows(
  Iterable<Map<String, dynamic>> rows,
  AdvancedSearchFilters advancedFilters, {
  required int pageSize,
}) {
  return _applyAdvancedFiltersToMemos(
    rows.map(LocalMemo.fromDb),
    advancedFilters,
    pageSize: pageSize,
  );
}

List<LocalMemo> _applyAdvancedFiltersToMemos(
  Iterable<LocalMemo> memos,
  AdvancedSearchFilters advancedFilters, {
  required int pageSize,
}) {
  final normalizedFilters = advancedFilters.normalized();
  if (normalizedFilters.isEmpty) {
    if (pageSize > 0) {
      return memos.take(pageSize).toList(growable: false);
    }
    return memos.toList(growable: false);
  }

  final filtered = <LocalMemo>[];
  for (final memo in memos) {
    if (!normalizedFilters.matches(memo)) continue;
    filtered.add(memo);
    if (pageSize > 0 && filtered.length >= pageSize) {
      break;
    }
  }
  return filtered;
}

String? _buildShortcutFilter({
  required int? creatorId,
  required String searchQuery,
  required String? tag,
  required String shortcutFilter,
  int? startTimeSec,
  int? endTimeSecExclusive,
  bool includeCreatorId = true,
  bool useLegacyDialect = false,
  String? memoViewsUserName,
  String? creatorUserName,
  bool preserveViewCel = false,
}) {
  final filters = <String>[];
  final creatorName = memoViewsUserName ?? creatorUserName;
  // A saved View supplies its own creator constraint, if any. ListMemos
  // remains responsible for deciding which memos the account can read.
  if (!preserveViewCel && creatorName != null) {
    filters.add('creator == "${_escapeFilterValue(creatorName)}"');
  } else if (!preserveViewCel && includeCreatorId && creatorId != null) {
    filters.add(
      _buildCreatorFilterExpression(
        creatorId: creatorId,
        useLegacyDialect: useLegacyDialect,
      ),
    );
  }

  final normalizedSearch = MemoSearchMatcher.normalizeQuery(searchQuery);
  if (normalizedSearch.isNotEmpty) {
    filters.add('content.contains("${_escapeFilterValue(normalizedSearch)}")');
  }

  final normalizedTag = _normalizeTagInput(tag);
  if (normalizedTag.isNotEmpty) {
    final value = _escapeFilterValue(normalizedTag);
    filters.add(
      memoViewsUserName == null ? 'tag in ["$value"]' : '"$value" in tags',
    );
  }

  if (startTimeSec != null) {
    final start = preserveViewCel
        ? 'timestamp($startTimeSec)'
        : '$startTimeSec';
    filters.add('created_ts >= $start');
  }
  if (endTimeSecExclusive != null) {
    final endInclusive = endTimeSecExclusive - 1;
    if (endInclusive >= 0) {
      final end = preserveViewCel
          ? 'timestamp($endInclusive)'
          : '$endInclusive';
      filters.add('created_ts <= $end');
    }
  }

  final normalizedShortcut = shortcutFilter.trim();
  if (normalizedShortcut.isNotEmpty) {
    if (preserveViewCel && filters.isEmpty) return shortcutFilter;
    filters.add('(${preserveViewCel ? shortcutFilter : normalizedShortcut})');
  }

  if (filters.isEmpty) return null;
  return filters.join(' && ');
}

String? _buildShortcutParent(int? creatorId) {
  if (creatorId == null) return null;
  return 'users/$creatorId';
}

/// The id of the account user, where the server's name for a user carries
/// one. From 0.27 the name carries the username, which may be all digits and
/// is still not an id.
int? _accountUserId(MemosApi api, String userName) =>
    api.namesUsersByUsername ? null : _parseUserId(userName);

int? _parseUserId(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final last = trimmed.contains('/') ? trimmed.split('/').last : trimmed;
  return int.tryParse(last.trim());
}

String _buildCreatorFilterExpression({
  required int creatorId,
  required bool useLegacyDialect,
}) {
  if (useLegacyDialect) {
    return "creator == 'users/$creatorId'";
  }
  return 'creator_id == $creatorId';
}

String _escapeFilterValue(String raw) {
  return raw
      .replaceAll('\\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll('\n', ' ');
}

String _normalizeTagInput(String? raw) {
  final normalized = normalizeTagPath(raw ?? '');
  return normalized;
}

String _memoRemoteKey(Memo memo) {
  final uid = memo.uid.trim();
  if (uid.isNotEmpty) return uid;
  return memo.name.trim();
}

String _searchTokenPreview(String token) {
  final trimmed = token.trim();
  if (trimmed.isEmpty) return '';
  if (trimmed.length <= 24) return trimmed;
  return '${trimmed.substring(0, 24)}...';
}

bool _matchesRemoteSearchMemoLocally({
  required Memo memo,
  required String currentUserName,
  required int? currentUserId,
  required String normalizedSearch,
  required String normalizedTag,
  required int? startTimeSec,
  required int? endTimeSecExclusive,
  Set<String> matchedLocalMemoKeys = const <String>{},
}) {
  final memoKey = _memoRemoteKey(memo);
  final matchedLocally =
      memoKey.isNotEmpty && matchedLocalMemoKeys.contains(memoKey);

  if (!matchedLocally) {
    final creatorRaw = memo.creator.trim();
    if (!_memoCreatorMatchesCurrentUser(
      creatorRaw,
      currentUserName: currentUserName,
      currentUserId: currentUserId,
    )) {
      return false;
    }
  }

  if (normalizedSearch.isNotEmpty) {
    if (!matchedLocally &&
        !MemoSearchMatcher.matchesText(
          text: MemoSearchDocumentBuilder.buildCanonical(
            content: memo.content,
            tagsText: memo.tags.join(' '),
          ),
          query: normalizedSearch,
        )) {
      return false;
    }
  }

  if (normalizedTag.isNotEmpty) {
    final tags = <String>{};
    for (final tag in memo.tags) {
      final normalized = _normalizeTagInput(tag);
      if (normalized.isNotEmpty) {
        tags.add(normalized);
      }
    }
    if (!tags.contains(normalizedTag)) {
      for (final tag in extractTags(memo.content)) {
        final normalized = _normalizeTagInput(tag);
        if (normalized.isNotEmpty) {
          tags.add(normalized);
        }
      }
    }
    if (!tags.contains(normalizedTag)) {
      return false;
    }
  }

  final createdSec = memo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000;
  if (startTimeSec != null && createdSec < startTimeSec) {
    return false;
  }
  if (endTimeSecExclusive != null && createdSec >= endTimeSecExclusive) {
    return false;
  }

  return true;
}

bool _memoCreatorMatchesCurrentUser(
  String rawCreator, {
  required String currentUserName,
  required int? currentUserId,
}) {
  final creator = rawCreator.trim();
  if (creator.isEmpty) return false;

  final normalizedCurrentName = currentUserName.trim();
  if (normalizedCurrentName.isNotEmpty && creator == normalizedCurrentName) {
    return true;
  }

  final creatorId = _parseUserId(creator);
  if (creatorId != null && currentUserId != null) {
    return creatorId == currentUserId;
  }

  if (currentUserId != null && creator == 'users/$currentUserId') {
    return true;
  }

  return false;
}

bool _shouldFallbackShortcutFilter(DioException e) {
  final status = e.response?.statusCode;
  if (status == null) {
    return e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.receiveTimeout ||
        e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.unknown;
  }
  return status == 400 || status == 404 || status == 405 || status == 500;
}

Future<List<LocalMemo>?> _tryListShortcutMemosLocally({
  required AppDatabase db,
  required String searchQuery,
  required String state,
  required String? tag,
  required String shortcutFilter,
  required AdvancedSearchFilters advancedFilters,
  int? startTimeSec,
  int? endTimeSecExclusive,
  required int? candidateLimit,
}) async {
  final predicate = _buildShortcutPredicate(shortcutFilter);
  if (predicate == null) return null;

  final normalizedSearch = MemoSearchMatcher.normalizeQuery(searchQuery);
  final normalizedTag = _normalizeTagInput(tag);
  final rows = await db.listMemos(
    searchQuery: normalizedSearch.isEmpty ? null : normalizedSearch,
    state: state,
    tag: normalizedTag.isEmpty ? null : normalizedTag,
    startTimeSec: startTimeSec,
    endTimeSecExclusive: endTimeSecExclusive,
    limit: candidateLimit,
  );

  final memos = rows
      .map(LocalMemo.fromDb)
      .where(predicate)
      .toList(growable: true);
  return _applyAdvancedFiltersToMemos(
    _sortShortcutMemos(memos),
    advancedFilters,
    pageSize: 0,
  );
}

typedef _MemoPredicate = bool Function(LocalMemo memo);

Future<List<LocalMemo>> _loadLocalSearchMemos({
  required AppDatabase db,
  required String searchQuery,
  required String state,
  required String? tag,
  required AdvancedSearchFilters advancedFilters,
  required int? candidateLimit,
  MemoSortOrder sortOrder = MemoSortOrder.createDesc,
  int? startTimeSec,
  int? endTimeSecExclusive,
}) async {
  final rows = await db.listMemos(
    searchQuery: searchQuery.isEmpty ? null : searchQuery,
    state: state,
    tag: tag,
    startTimeSec: startTimeSec,
    endTimeSecExclusive: endTimeSecExclusive,
    sortOrder: sortOrder,
    limit: candidateLimit,
  );
  return _applyAdvancedFiltersToRows(
    rows,
    advancedFilters,
    pageSize: candidateLimit ?? 0,
  );
}

String _memoLocalKey(LocalMemo memo) {
  final uid = memo.uid.trim();
  if (uid.isNotEmpty) return uid;
  return memo.contentFingerprint;
}

List<LocalMemo> _sortShortcutMemos(List<LocalMemo> memos) {
  memos.sort((a, b) {
    if (a.pinned != b.pinned) {
      return a.pinned ? -1 : 1;
    }
    return b.updateTime.compareTo(a.updateTime);
  });
  return memos;
}

List<LocalMemo> _filterShortcutMemosFromRows(
  Iterable<Map<String, dynamic>> rows,
  _MemoPredicate predicate,
) {
  final memos = rows
      .map(LocalMemo.fromDb)
      .where(predicate)
      .toList(growable: true);
  return _sortShortcutMemos(memos);
}

Future<List<LocalMemo>> _refreshRemoteSeedWithLocal({
  required List<LocalMemo> seed,
  required AppDatabase db,
}) async {
  if (seed.isEmpty) return seed;
  final refreshed = <LocalMemo>[];
  for (final memo in seed) {
    final uid = memo.uid.trim();
    if (uid.isEmpty) continue;
    final row = await db.getMemoByUid(uid);
    if (row != null) {
      refreshed.add(LocalMemo.fromDb(row));
    } else {
      refreshed.add(memo);
    }
  }
  return refreshed;
}

List<LocalMemo> _mergeRemoteSearchSeedWithLocalMatches({
  required Iterable<LocalMemo> seed,
  required Iterable<LocalMemo> localMatches,
  required AdvancedSearchFilters advancedFilters,
  required int pageSize,
}) {
  final merged = <LocalMemo>[];
  final seen = <String>{};

  void addMemo(LocalMemo memo) {
    final key = _memoLocalKey(memo);
    if (key.isNotEmpty && !seen.add(key)) {
      return;
    }
    if (!advancedFilters.matches(memo)) {
      return;
    }
    merged.add(memo);
  }

  for (final memo in seed) {
    addMemo(memo);
    if (pageSize > 0 && merged.length >= pageSize) {
      return merged;
    }
  }

  for (final memo in localMatches) {
    addMemo(memo);
    if (pageSize > 0 && merged.length >= pageSize) {
      return merged;
    }
  }

  return merged;
}

Future<List<LocalMemo>> _refreshShortcutSeedWithLocal({
  required List<LocalMemo> seed,
  required AppDatabase db,
}) async {
  if (seed.isEmpty) return seed;
  final refreshed = <LocalMemo>[];
  for (final memo in seed) {
    final uid = memo.uid.trim();
    if (uid.isEmpty) continue;
    final row = await db.getMemoByUid(uid);
    if (row != null) {
      refreshed.add(LocalMemo.fromDb(row));
    } else {
      refreshed.add(memo);
    }
  }
  return _sortShortcutMemos(refreshed);
}

/// The memos a server View holds ([listed]), each shown as the device has
/// it when the device row has changes the server does not have yet, or had
/// them while this list was shown: the list was read before they were
/// sent. A memo the device holds in another state (archived, say) stays as
/// the server lists it, and the device is only read: what the View holds
/// and what is sent do not change.
class _UnsentLocalEdits {
  _UnsentLocalEdits(this.listed) : shown = listed;

  final List<LocalMemo> listed;

  /// What to show, as of the last [refresh].
  List<LocalMemo> shown;

  final _editedHere = <String>{};
  Map<String, Map<String, dynamic>> _rowsShown = const {};

  /// Reads the device rows of [listed] in one query (a few for a long
  /// list). Whether [shown] changed: when no shown row changed, the list
  /// is not built again.
  Future<bool> refresh(AppDatabase db) async {
    if (listed.isEmpty) return false;
    final Map<String, Map<String, dynamic>> rows;
    try {
      rows = await db.listMemosByUids([for (final memo in listed) memo.uid]);
    } catch (_) {
      return false; // Only what is shown: the last list stands.
    }
    final picked = <String, Map<String, dynamic>>{};
    final next = <LocalMemo>[];
    for (final memo in listed) {
      final uid = memo.uid.trim();
      final row = rows[uid];
      final local = row == null ? null : LocalMemo.fromDb(row);
      if (local != null &&
          local.state == memo.state &&
          (local.syncState != SyncState.synced || _editedHere.contains(uid))) {
        _editedHere.add(uid);
        picked[uid] = row!;
        next.add(local);
      } else {
        next.add(memo);
      }
    }
    if (_sameRows(picked, _rowsShown)) return false;
    _rowsShown = picked;
    shown = next;
    return true;
  }

  static bool _sameRows(
    Map<String, Map<String, dynamic>> a,
    Map<String, Map<String, dynamic>> b,
  ) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!mapEquals(entry.value, b[entry.key])) return false;
    }
    return true;
  }
}

/// [source] for a reader that is sometimes busy, starting with one event
/// of its own as soon as it is listened to: the events that arrive while
/// the reader is paused are passed on as one, once it reads again, so a
/// burst of writes is answered by one more read, not one per write.
Stream<void> _coalescedWhileBusy(Stream<void> source) {
  StreamSubscription<void>? subscription;
  var missed = false;
  late final StreamController<void> out;
  out = StreamController<void>(
    onListen: () {
      subscription = source.listen(
        (_) {
          if (out.isPaused) {
            missed = true;
          } else {
            out.add(null);
          }
        },
        onError: out.addError,
        onDone: out.close,
      );
      out.add(null);
    },
    onResume: () {
      if (!missed) return;
      missed = false;
      out.add(null);
    },
    onCancel: () => subscription?.cancel(),
  );
  return out.stream;
}

_MemoPredicate? _buildShortcutPredicate(String filter) {
  final trimmed = filter.trim();
  if (trimmed.isEmpty) return (_) => true;
  try {
    final normalized = _normalizeShortcutFilterForLocal(trimmed);
    final parser = _ShortcutFilterParser(_tokenizeShortcutFilter(normalized));
    final predicate = parser.parse();
    if (predicate == null || !parser.isAtEnd) return null;
    return predicate;
  } catch (_) {
    return null;
  }
}

_MemoPredicate _buildQuickSearchPredicate({
  required QuickSearchKind kind,
  required DateTime nowLocal,
}) {
  return switch (kind) {
    QuickSearchKind.attachments => (memo) => memo.attachments.isNotEmpty,
    QuickSearchKind.links => _memoHasLink,
    QuickSearchKind.voice => _memoHasVoiceAttachment,
    QuickSearchKind.onThisDay => (memo) => _isMemoOnThisDay(memo, nowLocal),
  };
}

bool _memoHasLink(LocalMemo memo) {
  final content = memo.content.trim();
  if (content.isEmpty) return false;

  for (final match in _memoMarkdownLinkPattern.allMatches(content)) {
    final url = (match.group(1) ?? '').trim();
    if (_isHttpLikeUrl(url)) return true;
  }
  for (final match in _memoInlineUrlPattern.allMatches(content)) {
    final url = (match.group(0) ?? '').trim();
    if (_isHttpLikeUrl(url)) return true;
  }
  return false;
}

bool _isHttpLikeUrl(String raw) {
  var candidate = raw.trim();
  if (candidate.isEmpty) return false;
  if (candidate.startsWith('www.')) {
    candidate = 'https://$candidate';
  }

  final uri = Uri.tryParse(candidate);
  if (uri == null || !uri.hasScheme) return false;
  final scheme = uri.scheme.toLowerCase();
  return scheme == 'http' || scheme == 'https';
}

bool _memoHasVoiceAttachment(LocalMemo memo) {
  for (final attachment in memo.attachments) {
    if (_isAudioAttachment(attachment)) {
      return true;
    }
  }
  return false;
}

bool _isAudioAttachment(Attachment attachment) {
  final type = attachment.type.trim().toLowerCase();
  if (type.startsWith('audio/')) return true;
  if (type == 'audio') return true;

  final filename = attachment.filename.trim().toLowerCase();
  if (filename.isEmpty) return false;
  const audioExtensions = <String>[
    '.aac',
    '.amr',
    '.flac',
    '.m4a',
    '.mp3',
    '.ogg',
    '.opus',
    '.wav',
    '.wma',
  ];
  for (final ext in audioExtensions) {
    if (filename.endsWith(ext)) return true;
  }
  return false;
}

bool _isMemoOnThisDay(LocalMemo memo, DateTime nowLocal) {
  final created = memo.createTime;
  if (created.year >= nowLocal.year) return false;
  return created.month == nowLocal.month && created.day == nowLocal.day;
}

LocalMemo _localMemoFromRemote(Memo memo) {
  return LocalMemo(
    uid: memo.uid,
    content: memo.content,
    contentFingerprint: memo.contentFingerprint,
    visibility: memo.visibility,
    pinned: memo.pinned,
    state: memo.state,
    createTime: memo.createTime.toLocal(),
    updateTime: memo.updateTime.toLocal(),
    tags: memo.tags,
    attachments: memo.attachments,
    relationCount: countReferenceRelations(
      memoUid: memo.uid,
      relations: memo.relations,
    ),
    location: memo.location,
    syncState: SyncState.synced,
    lastError: null,
  );
}
