part of 'memos_providers.dart';

extension _RemoteSyncStateSync on RemoteSyncController {
  String _normalizeTag(String raw) {
    return normalizeTagPath(raw);
  }

  List<String> _mergeTags(List<String> remoteTags, String content) {
    final merged = <String>{};
    for (final tag in remoteTags) {
      final normalized = _normalizeTag(tag);
      if (normalized.isNotEmpty) merged.add(normalized);
    }
    for (final tag in extractTags(content)) {
      final normalized = _normalizeTag(tag);
      if (normalized.isNotEmpty) merged.add(normalized);
    }
    final list = merged.toList(growable: false);
    list.sort();
    return list;
  }

  bool _shouldDuplicateConflictWithRemote({
    required LocalMemo localMemo,
    required Memo remoteMemo,
  }) {
    final remoteUpdateSec =
        remoteMemo.updateTime.toUtc().millisecondsSinceEpoch ~/ 1000;
    final localUpdateSec =
        localMemo.updateTime.toUtc().millisecondsSinceEpoch ~/ 1000;
    if (remoteUpdateSec <= localUpdateSec) {
      return false;
    }
    return !_memoEquivalentLocalAndRemote(localMemo, remoteMemo);
  }

  bool _memoEquivalentLocalAndRemote(LocalMemo localMemo, Memo remoteMemo) {
    if (localMemo.content != remoteMemo.content) return false;
    if (localMemo.visibility != remoteMemo.visibility) return false;
    if (localMemo.pinned != remoteMemo.pinned) return false;
    if (localMemo.state != remoteMemo.state) return false;

    final localTags = List<String>.from(localMemo.tags)..sort();
    final remoteTags = _mergeTags(remoteMemo.tags, remoteMemo.content);
    if (localTags.length != remoteTags.length) return false;
    for (var i = 0; i < localTags.length; i++) {
      if (localTags[i] != remoteTags[i]) return false;
    }

    final localLocation = localMemo.location;
    final remoteLocation = remoteMemo.location;
    if (localLocation == null && remoteLocation != null) return false;
    if (localLocation != null && remoteLocation == null) return false;
    if (localLocation != null && remoteLocation != null) {
      if (localLocation.placeholder.trim() !=
          remoteLocation.placeholder.trim()) {
        return false;
      }
      if ((localLocation.latitude - remoteLocation.latitude).abs() > 1e-7) {
        return false;
      }
      if ((localLocation.longitude - remoteLocation.longitude).abs() > 1e-7) {
        return false;
      }
    }

    final localAttachments =
        localMemo.attachments.map(_attachmentSignature).toList(growable: false)
          ..sort();
    final remoteAttachments =
        remoteMemo.attachments.map(_attachmentSignature).toList(growable: false)
          ..sort();
    if (localAttachments.length != remoteAttachments.length) return false;
    for (var i = 0; i < localAttachments.length; i++) {
      if (localAttachments[i] != remoteAttachments[i]) return false;
    }
    return true;
  }

  String _attachmentSignature(Attachment attachment) {
    return [
      attachment.name.trim(),
      attachment.filename.trim(),
      attachment.type.trim(),
      attachment.size.toString(),
      attachment.externalLink.trim(),
    ].join('|');
  }

  bool _matchesRemoteSyncTarget({
    required Map<String, dynamic>? localRow,
    required String content,
    required String visibility,
    required bool pinned,
    required String state,
    required int createTimeSec,
    required int? displayTimeSec,
    required int updateTimeSec,
    required List<String> tags,
    required List<Map<String, dynamic>> attachments,
    required MemoLocation? location,
    required int relationCount,
    required int syncState,
    required String? lastError,
  }) {
    if (localRow == null) return false;

    final localContent = (localRow['content'] as String?) ?? '';
    if (localContent != content) return false;

    final localVisibility = (localRow['visibility'] as String?) ?? '';
    if (localVisibility != visibility) return false;

    final localPinned = ((localRow['pinned'] as int?) ?? 0) == 1;
    if (localPinned != pinned) return false;

    final localState = (localRow['state'] as String?) ?? '';
    if (localState != state) return false;

    final localCreateTimeSec = _readRowInt(localRow['create_time']) ?? 0;
    if (localCreateTimeSec != createTimeSec) return false;

    final localDisplayTimeSec = _readRowInt(localRow['display_time']);
    if (localDisplayTimeSec != displayTimeSec) return false;

    final localUpdateTimeSec = _readRowInt(localRow['update_time']) ?? 0;
    if (localUpdateTimeSec != updateTimeSec) return false;

    final localTags = ((localRow['tags'] as String?) ?? '').trim();
    if (localTags != tags.join(' ')) return false;

    final localAttachmentsJson =
        (localRow['attachments_json'] as String?) ?? '[]';
    if (localAttachmentsJson != jsonEncode(attachments)) return false;

    final localRelationCount = _readRowInt(localRow['relation_count']) ?? 0;
    if (localRelationCount != relationCount) return false;

    final localSyncState = _readRowInt(localRow['sync_state']) ?? 0;
    if (localSyncState != syncState) return false;

    final normalizedLocalLastError =
        (localRow['last_error'] as String?)?.trim().isEmpty ?? true
        ? null
        : (localRow['last_error'] as String?)!.trim();
    final normalizedLastError = lastError == null || lastError.trim().isEmpty
        ? null
        : lastError.trim();
    if (normalizedLocalLastError != normalizedLastError) return false;

    final localPlaceholder = _normalizeOptionalText(
      localRow['location_placeholder'],
    );
    final localLat = _readRowDouble(localRow['location_lat']);
    final localLng = _readRowDouble(localRow['location_lng']);
    final targetPlaceholder = _normalizeOptionalText(location?.placeholder);
    final targetLat = location?.latitude;
    final targetLng = location?.longitude;
    if (localPlaceholder != targetPlaceholder) return false;
    if (!_sameOptionalDouble(localLat, targetLat)) return false;
    if (!_sameOptionalDouble(localLng, targetLng)) return false;

    return true;
  }

  String? _normalizeOptionalText(Object? value) {
    final text = switch (value) {
      String raw => raw.trim(),
      _ => value?.toString().trim() ?? '',
    };
    return text.isEmpty ? null : text;
  }

  int? _readRowInt(Object? value) {
    return switch (value) {
      int raw => raw,
      num raw => raw.toInt(),
      String raw => int.tryParse(raw.trim()),
      _ => null,
    };
  }

  double? _readRowDouble(Object? value) {
    return switch (value) {
      num raw => raw.toDouble(),
      String raw => double.tryParse(raw.trim()),
      _ => null,
    };
  }

  bool _sameOptionalDouble(double? a, double? b) {
    if (a == null || b == null) return a == b;
    return (a - b).abs() <= 1e-7;
  }

  Future<String> _duplicateConflictLocalMemo({
    required LocalMemo localMemo,
    required String? localLastError,
  }) async {
    final duplicateUid = generateUid();
    final normalizedError =
        (localLastError == null || localLastError.trim().isEmpty)
        ? null
        : localLastError.trim();
    await _mutations.upsertMemo(
      uid: duplicateUid,
      content: localMemo.content,
      visibility: localMemo.visibility,
      pinned: localMemo.pinned,
      state: localMemo.state,
      createTimeSec:
          localMemo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      displayTimeSec: localMemo.displayTime == null
          ? null
          : localMemo.displayTime!.toUtc().millisecondsSinceEpoch ~/ 1000,
      displayTimeSpecified: true,
      updateTimeSec:
          localMemo.updateTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      tags: localMemo.tags,
      attachments: localMemo.attachments
          .map((attachment) => attachment.toJson())
          .toList(growable: false),
      location: localMemo.location,
      relationCount: localMemo.relationCount,
      syncState: 1,
      lastError: normalizedError,
    );
    final rewritten = await _mutations.rewriteOutboxMemoUids(
      oldUid: localMemo.uid,
      newUid: duplicateUid,
    );
    if (rewritten <= 0) {
      final allowed = await guardMemoContentForRemoteSync(
        db: db,
        enabled: true,
        memoUid: duplicateUid,
        content: localMemo.content,
      );
      if (allowed) {
        await _mutations.enqueueOutbox(
          type: 'create_memo',
          payload: buildCreateMemoOutboxPayload(
            uid: duplicateUid,
            content: localMemo.content,
            visibility: localMemo.visibility,
            pinned: localMemo.pinned,
            createTimeSec:
                localMemo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
            displayTimeSec: localMemo.displayTime == null
                ? null
                : localMemo.displayTime!.toUtc().millisecondsSinceEpoch ~/ 1000,
            hasAttachments: false,
            location: localMemo.location,
          ),
        );
      }
    }
    return duplicateUid;
  }

  Future<bool> _allowPrivateVisibilityPruneForCurrentServer() async {
    // 0.24 deployments may intermittently omit private items from list responses.
    // Keep private/protected rows locally to avoid accidental data loss.
    if (api.isRouteProfileV024) {
      return false;
    }
    return _isAuthenticatedAsCurrentUser();
  }

  Future<bool> _isAuthenticatedAsCurrentUser() async {
    final expectedName = currentUserName.trim();
    if (expectedName.isEmpty) return false;

    try {
      final user = await api.getCurrentUser();
      final actualName = user.name.trim();
      if (actualName.isEmpty) return false;
      if (actualName == expectedName) return true;

      final expectedId = RemoteSyncController._parseUserId(expectedName);
      final actualId = RemoteSyncController._parseUserId(actualName);
      if (expectedId != null && actualId != null) {
        return expectedId == actualId;
      }

      return false;
    } catch (_) {
      return false;
    }
  }

  /// Takes in every page of the [state] list. Returns the memos of the
  /// account the list named when it was read to its end, each with the
  /// audience the server gave it, and null when it was not: a list that was
  /// cut short says nothing about which memos the server has.
  Future<({Map<String, String> listed, bool validHistoryPages})?>
  _syncStateMemos({
    required String runId,
    required String state,
    required bool allowPrivateVisibilityPrune,
  }) async {
    bool creatorMatchesCurrentUser(String creator) =>
        _isCurrentUserName(creator);

    var pageToken = '';
    // 0.23 creator-scoped filters are much slower on some deployments.
    var syncPageSize = api.requiresCreatorScopedListMemos ? 200 : 300;
    // For 0.23, cold list queries can exceed the default large-list timeout.
    // Keep this override scoped to the creator-filter route profile only.
    final syncListReceiveTimeout = api.requiresCreatorScopedListMemos
        ? const Duration(seconds: 180)
        : null;
    final creatorFilter = _creatorFilter;
    final memoParent = _memoParentName;
    final legacyCompat = api.useLegacyApi;
    final needsCreatorScopedList =
        legacyCompat || api.requiresCreatorScopedListMemos;
    final preferParentScopedList = api.isRouteProfileV024;
    var useParent =
        (legacyCompat || preferParentScopedList) &&
        memoParent != null &&
        memoParent.isNotEmpty &&
        api.supportsMemoParentQuery;
    // 0.23 requires creator-scoped list requests to include private memos.
    // Some 0.24.x deployments reject creator filters, so those versions should
    // fall back to local creator filtering.
    var usedServerFilter =
        needsCreatorScopedList && !useParent && creatorFilter != null;
    final remoteUids = <String, String>{};
    final requireArchivedOwner =
        _prunesReviewHistory && !legacyCompat && state == 'ARCHIVED';
    final trackHistoryPrune =
        requireArchivedOwner ||
        (_prunesReviewHistory && allowPrivateVisibilityPrune);
    var validHistoryPages = trackHistoryPrune;
    final historyPageNames = <String>{};
    final seenPageTokens = <String>{};
    var completed = false;
    var pageCount = 0;
    var remoteFetchedCount = 0;
    var creatorFilteredOutCount = 0;
    var upsertedCount = 0;
    var skippedUnchangedCount = 0;
    var preservedDraftCount = 0;
    var duplicateConflictCount = 0;
    final duplicateConflictSampleUids = <String>[];
    final pendingOutboxMemoUids = await db.listPendingOutboxMemoUids();
    final deletedMemoMarkerUids = await db.listMemoDeleteMarkerUids();
    final serverRemoved = await db.listReturnableServerRemovedMemos();

    LogManager.instance.info(
      'RemoteSync state: start',
      context: <String, Object?>{
        'controllerId': _controllerId,
        'runId': runId,
        'state': state,
        'allowPrivateVisibilityPrune': allowPrivateVisibilityPrune,
        'syncPageSize': syncPageSize,
        'usedServerFilter': usedServerFilter,
        'usedParentQuery': useParent,
      },
    );

    while (true) {
      if (_isDisposed) {
        _logSyncAbortDisposed(
          runId: runId,
          stage: 'sync_state_loop_before_request',
          syncState: state,
        );
        return null;
      }
      try {
        final (memos, nextToken) = await api.listMemoSyncPage(
          pageSize: syncPageSize,
          pageToken: pageToken.isEmpty ? null : pageToken,
          state: state,
          filter: usedServerFilter ? creatorFilter : null,
          parent: useParent ? memoParent : null,
          receiveTimeout: syncListReceiveTimeout,
          onV031HistoryPrunePage: validHistoryPages
              ? (valid) => validHistoryPages = valid
              : null,
        );
        if (_isDisposed) {
          _logSyncAbortDisposed(
            runId: runId,
            stage: 'sync_state_loop_after_request',
            syncState: state,
          );
          return null;
        }
        if (trackHistoryPrune &&
            nextToken.isNotEmpty &&
            !seenPageTokens.add(nextToken)) {
          // Never declare an interrupted or cyclic pagination chain complete.
          break;
        }
        if (validHistoryPages) {
          for (final memo in memos) {
            if (!historyPageNames.add(memo.name)) validHistoryPages = false;
          }
        }
        pageCount++;
        remoteFetchedCount += memos.length;
        LogManager.instance.debug(
          'RemoteSync state: page_received',
          context: <String, Object?>{
            'state': state,
            'page': pageCount,
            'pageSize': syncPageSize,
            'receivedCount': memos.length,
            'hasNextToken': nextToken.isNotEmpty,
          },
        );

        // Read after the network response: a draft may have been queued while
        // the page was in flight, and older ACKs may have left its row clean.
        final pendingContentStates = memos.isEmpty
            ? const <String, int>{}
            : await db.listPendingMemoContentSyncStates(
                includeLocations: _protectsQueuedLocations,
              );
        for (final memo in memos) {
          if (_isDisposed) {
            _logSyncAbortDisposed(
              runId: runId,
              stage: 'sync_state_loop_each_memo',
              syncState: state,
            );
            return null;
          }
          final creator = memo.creator.trim();
          if (requireArchivedOwner &&
              (creator.isEmpty || memo.creator != currentUserName)) {
            // Tagged ListMemos scopes ARCHIVED to the authenticated creator.
            // A contradictory row on any page invalidates the whole scan as
            // deletion evidence. Never ingest the contradictory row either.
            validHistoryPages = false;
            creatorFilteredOutCount++;
            continue;
          }
          if (creator.isNotEmpty && !creatorMatchesCurrentUser(creator)) {
            creatorFilteredOutCount++;
            continue;
          }
          final memoUid = memo.uid.trim();
          if (memoUid.isNotEmpty) {
            remoteUids[memoUid] = memo.visibility.trim().toUpperCase();
          }
          // The server lists again the name of a memo sync put in the
          // recycle bin because the server no longer had it. A memo the user
          // deleted stays deleted.
          var readopts = false;
          if (memoUid.isNotEmpty && deletedMemoMarkerUids.contains(memoUid)) {
            final removedCreateTimeSec = serverRemoved[memoUid];
            if (removedCreateTimeSec == null) continue;
            if (!api.reusesMemoNames &&
                removedCreateTimeSec ==
                    memo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000) {
              // The same memo (a restored backup): its entry leaves the bin
              // once the row below is written.
              readopts = true;
            } else {
              // Another memo under that name: a server that numbers its
              // memos gives a number again, and a memo written at another
              // time is another memo. The entry is kept under a name of its
              // own, and this one is taken in beside it.
              if (!await _mutations.detachServerRemovedRecycleBinMemo(
                memoUid,
                newUid: generateUid(),
              )) {
                continue;
              }
              deletedMemoMarkerUids.remove(memoUid);
              serverRemoved.remove(memoUid);
            }
          }
          Future<void> finishReadopt() async {
            if (!readopts) return;
            readopts = false;
            if (await _mutations.readoptServerRemovedMemo(memoUid)) {
              deletedMemoMarkerUids.remove(memoUid);
              serverRemoved.remove(memoUid);
            }
          }

          final local = await db.getMemoByUid(memo.uid);
          final localSync = (local?['sync_state'] as int?) ?? 0;
          final localMemo = local == null ? null : LocalMemo.fromDb(local);
          final pendingContentState = pendingContentStates[memoUid];
          var effectiveLocalSync = localSync == 0 && localMemo != null
              ? pendingContentState ?? 0
              : localSync;
          var preserveLocalDraft = localMemo != null && effectiveLocalSync != 0;
          final hasPendingOutboxForMemo =
              localMemo != null &&
              pendingOutboxMemoUids.contains(localMemo.uid.trim());
          if (localMemo != null &&
              localSync != 0 &&
              pendingContentState != 2 &&
              hasPendingOutboxForMemo &&
              _shouldDuplicateConflictWithRemote(
                localMemo: localMemo,
                remoteMemo: memo,
              ) &&
              // Keep the original write target for body and attachment
              // tasks of v0.31 and the calendar releases, as before their
              // text writes were released. Pin/pull's queue-derived state
              // also repairs persisted false-clean rows without copying or
              // retargeting.
              !(_protectsQueuedLocations &&
                  (pendingContentState != null ||
                      await db.hasPendingOutboxTaskForMemo(
                        localMemo.uid,
                        types: const {'upload_attachment'},
                      )))) {
            final duplicateUid = await _duplicateConflictLocalMemo(
              localMemo: localMemo,
              localLastError: (local?['last_error'] as String?)?.trim(),
            );
            pendingOutboxMemoUids.remove(localMemo.uid.trim());
            pendingOutboxMemoUids.add(duplicateUid.trim());
            duplicateConflictCount++;
            if (duplicateConflictSampleUids.length < 8) {
              duplicateConflictSampleUids.add(localMemo.uid.trim());
            }
            preserveLocalDraft = false;
            effectiveLocalSync = 0;
          }
          if (preserveLocalDraft) {
            preservedDraftCount++;
          }
          final draftMemo = preserveLocalDraft ? localMemo! : null;
          final preserveLocalCreateTime =
              draftMemo == null &&
              shouldPreserveLocalCreateTime(
                localMemo: localMemo,
                localSyncState: localSync,
                remoteMemo: memo,
              );
          final tags = draftMemo != null
              ? draftMemo.tags
              : _mergeTags(memo.tags, memo.content);
          final attachments = memo.attachments
              .map((a) => a.toJson())
              .toList(growable: false);
          final mergedAttachments = draftMemo != null
              ? draftMemo.attachments
                    .map((a) => a.toJson())
                    .toList(growable: false)
              : attachments;
          final relationCount = draftMemo != null
              ? draftMemo.relationCount
              : countReferenceRelations(
                  memoUid: memo.uid,
                  relations: memo.relations,
                );
          final localLastErrorRaw = local?['last_error'];
          final localLastError = localLastErrorRaw is String
              ? localLastErrorRaw
              : null;
          final content = draftMemo != null ? draftMemo.content : memo.content;
          final visibility = draftMemo != null
              ? draftMemo.visibility
              : memo.visibility;
          final pinned = draftMemo != null ? draftMemo.pinned : memo.pinned;
          final memoState = draftMemo != null ? draftMemo.state : memo.state;
          final createTimeSec = draftMemo != null
              ? draftMemo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000
              : preserveLocalCreateTime
              ? localMemo!.createTime.toUtc().millisecondsSinceEpoch ~/ 1000
              : memo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000;
          final displayTimeSec = draftMemo != null
              ? (draftMemo.displayTime == null
                    ? null
                    : draftMemo.displayTime!.toUtc().millisecondsSinceEpoch ~/
                          1000)
              : (memo.displayTime ?? memo.createTime)
                        .toUtc()
                        .millisecondsSinceEpoch ~/
                    1000;
          final updateTimeSec = draftMemo != null
              ? draftMemo.updateTime.toUtc().millisecondsSinceEpoch ~/ 1000
              : memo.updateTime.toUtc().millisecondsSinceEpoch ~/ 1000;
          final location = draftMemo != null
              ? draftMemo.location
              : memo.location;
          final relationsJson = draftMemo == null
              ? encodeMemoRelationsJson(memo.relations)
              : null;
          final shouldSkipUpsert =
              _matchesRemoteSyncTarget(
                localRow: local,
                content: content,
                visibility: visibility,
                pinned: pinned,
                state: memoState,
                createTimeSec: createTimeSec,
                displayTimeSec: displayTimeSec,
                updateTimeSec: updateTimeSec,
                tags: tags,
                attachments: mergedAttachments,
                location: location,
                relationCount: relationCount,
                syncState: effectiveLocalSync == 0 ? 0 : effectiveLocalSync,
                lastError: preserveLocalDraft ? localLastError : null,
              ) &&
              (relationsJson == null ||
                  await db.getMemoRelationsCacheJson(memo.uid) ==
                      relationsJson);
          if (shouldSkipUpsert) {
            await finishReadopt();
            skippedUnchangedCount++;
            continue;
          }
          if (relationsJson != null) {
            await _mutations.upsertMemoRelationsCache(
              memo.uid,
              relationsJson: relationsJson,
            );
          }

          await _mutations.upsertMemo(
            uid: memo.uid,
            content: content,
            visibility: visibility,
            pinned: pinned,
            state: memoState,
            createTimeSec: createTimeSec,
            displayTimeSec: displayTimeSec,
            displayTimeSpecified: true,
            updateTimeSec: updateTimeSec,
            tags: tags,
            attachments: mergedAttachments,
            location: location,
            relationCount: relationCount,
            syncState: effectiveLocalSync == 0 ? 0 : effectiveLocalSync,
            lastError: preserveLocalDraft ? localLastError : null,
          );
          await finishReadopt();
          upsertedCount++;
        }

        pageToken = nextToken;
        if (pageToken.isEmpty) {
          completed = true;
          break;
        }
      } on DioException catch (e) {
        if (_isDisposed) {
          _logSyncAbortDisposed(
            runId: runId,
            stage: 'sync_state_dio_exception',
            syncState: state,
          );
          return null;
        }
        if ((e.type == DioExceptionType.receiveTimeout ||
                e.type == DioExceptionType.connectionTimeout) &&
            syncPageSize > 200) {
          final previousPageSize = syncPageSize;
          syncPageSize = syncPageSize > 600 ? 600 : (syncPageSize ~/ 2);
          if (syncPageSize < 200) {
            syncPageSize = 200;
          }
          pageToken = '';
          remoteUids.clear();
          historyPageNames.clear();
          seenPageTokens.clear();
          completed = false;
          pageCount = 0;
          remoteFetchedCount = 0;
          creatorFilteredOutCount = 0;
          upsertedCount = 0;
          preservedDraftCount = 0;
          duplicateConflictCount = 0;
          duplicateConflictSampleUids.clear();
          LogManager.instance.warn(
            'RemoteSync state: reduce_page_size_after_timeout',
            context: <String, Object?>{
              'state': state,
              'previousPageSize': previousPageSize,
              'nextPageSize': syncPageSize,
            },
          );
          continue;
        }
        final status = e.response?.statusCode;
        if (useParent && (status == 400 || status == 404 || status == 405)) {
          useParent = false;
          usedServerFilter = needsCreatorScopedList && creatorFilter != null;
          pageToken = '';
          remoteUids.clear();
          historyPageNames.clear();
          seenPageTokens.clear();
          completed = false;
          pageCount = 0;
          remoteFetchedCount = 0;
          creatorFilteredOutCount = 0;
          upsertedCount = 0;
          preservedDraftCount = 0;
          duplicateConflictCount = 0;
          duplicateConflictSampleUids.clear();
          LogManager.instance.warn(
            'RemoteSync state: fallback_parent_query_to_filter',
            context: <String, Object?>{'state': state, 'status': status},
          );
          continue;
        }
        if (usedServerFilter &&
            creatorFilter != null &&
            (status == 400 || status == 500)) {
          // Some deployments behave unexpectedly when client-supplied filters are present.
          // Fall back to the default ListMemos behavior and filter locally.
          usedServerFilter = false;
          pageToken = '';
          remoteUids.clear();
          historyPageNames.clear();
          seenPageTokens.clear();
          completed = false;
          pageCount = 0;
          remoteFetchedCount = 0;
          creatorFilteredOutCount = 0;
          upsertedCount = 0;
          preservedDraftCount = 0;
          duplicateConflictCount = 0;
          duplicateConflictSampleUids.clear();
          LogManager.instance.warn(
            'RemoteSync state: fallback_server_filter_to_local_filter',
            context: <String, Object?>{'state': state, 'status': status},
          );
          continue;
        }
        throw _summarizeHttpError(e);
      }
    }

    LogManager.instance.info(
      'RemoteSync state: completed',
      context: <String, Object?>{
        'controllerId': _controllerId,
        'runId': runId,
        'state': state,
        'completed': completed,
        'pages': pageCount,
        'remoteFetched': remoteFetchedCount,
        'creatorFilteredOut': creatorFilteredOutCount,
        'upserted': upsertedCount,
        'skippedUnchanged': skippedUnchangedCount,
        'preservedDraft': preservedDraftCount,
        'duplicateConflict': duplicateConflictCount,
        if (duplicateConflictSampleUids.isNotEmpty)
          'duplicateConflictSample': duplicateConflictSampleUids,
        'remoteUidCount': remoteUids.length,
      },
    );
    if (_isDisposed || !completed) return null;
    // A tagged ARCHIVED list holds the signed-in user's memos only. One that
    // named another creator, or was not a well-formed page, is not a list of
    // this account's archive, so no memo is read as missing because of it.
    if (requireArchivedOwner && !validHistoryPages) return null;
    return (listed: remoteUids, validHistoryPages: validHistoryPages);
  }

  /// How many memos missing from the lists one sync reads by name.
  static const int _maxMissingMemoReadsPerSync = 20;

  /// After this many reads without a plain answer the rest wait for the next
  /// sync: the server or the network is failing.
  static const int _maxUnansweredMissingMemoReads = 3;

  /// A memo the server still has although no list returns it is read again
  /// after this long; one whose read got no plain answer, after the shorter.
  static const Duration _presentMemoReadAgainAfter = Duration(hours: 24);
  static const Duration _unansweredMemoReadAgainAfter = Duration(hours: 1);

  /// Whether so much of the synced library is missing from the lists at once
  /// that nothing is removed: every memo of it, or more than half, and two
  /// at the least. That is a server that lost its data or an account pointed
  /// elsewhere, not a user deleting, whatever the size of the library.
  static bool _isMassMissing({required int missing, required int synced}) =>
      missing >= 2 && (missing >= synced || missing * 2 > synced);

  /// The first memo the lists of this run named that the server shows to a
  /// signed-in user only: a private memo, else an archived one, else a
  /// protected one. Reading it by name proves the session is not a
  /// visitor's. Null when the lists named none.
  static String? _memoOnlyASignedInUserReads({
    required Map<String, String> normal,
    required Map<String, String> archived,
  }) {
    for (final listed in [normal, archived]) {
      for (final entry in listed.entries) {
        if (entry.value == 'PRIVATE') return entry.key;
      }
    }
    if (archived.isNotEmpty) return archived.keys.first;
    for (final entry in normal.entries) {
      if (entry.value == 'PROTECTED') return entry.key;
    }
    return null;
  }

  /// Removes from the device the memos another client deleted on the server.
  ///
  /// [normal] and [archived] are what the two lists named, both read to
  /// their end in this run, so a memo that only changed state is in one of
  /// them. A synced local memo that is in neither is only a candidate: it is
  /// read by its own name, and leaves the device only when that read returns
  /// the answer this release gives for a memo that does not exist, to the
  /// user who wrote it. It then goes to the recycle bin, where it stays
  /// until the user removes it, and nothing is sent to the server.
  ///
  /// From 0.27 a server gives that same answer for an archived memo to
  /// anyone but its author, and a server that stopped accepting the token
  /// goes on answering lists and reads as for a visitor. So the answers
  /// count only when the session is the account's own before the reads and
  /// still after them, and nothing in the run says otherwise:
  ///
  /// * no request of the run was answered with 401 or 403 ([authRefused]);
  /// * the NORMAL list did not come back with public memos only while
  ///   memos of the account that are not public are missing from it;
  /// * after the reads the server names the account's user again, and,
  ///   where it hides memos, still returns a memo only a signed-in user
  ///   reads. When the lists name no such memo, the memos the device holds
  ///   as archived are not read and stay: with nothing to show that the
  ///   archive is not hidden, their "not found" says nothing.
  ///
  /// When any of these fails the whole batch is dropped: nothing moves, and
  /// the memos count as not answered.
  ///
  /// A memo with anything queued, or not in the synced state, is not a
  /// candidate: its queued write meets the missing memo and is held for the
  /// user as any refused write is.
  ///
  /// Returns what the user is told: how many memos moved, or that so many
  /// are missing that none was.
  Future<List<SyncNotice>> _convergeRemoteDeletes({
    required String runId,
    required Map<String, String> normal,
    required Map<String, String> archived,
    required bool validHistoryPages,
    required bool? signedInAsAccountUser,
    required bool Function() authRefused,
    _MassMissingRun? massMissing,
  }) async {
    final locals = await db.listMemoUidSyncStates();
    final queued = await db.listPendingOutboxMemoUids();
    final marked = await db.listMemoDeleteMarkerUids();
    if (_isDisposed) return const <SyncNotice>[];
    var synced = 0;
    final missing = <String>[];
    final missingWithQueuedRows = <String>[];
    final missingNotPublic = <String>{};
    for (final row in locals) {
      final uid = row['uid'];
      if (uid is! String || uid.trim().isEmpty) continue;
      if ((row['sync_state'] as int? ?? 0) != 0 || marked.contains(uid)) {
        continue;
      }
      final isMissing = !normal.containsKey(uid) && !archived.containsKey(uid);
      if (queued.contains(uid)) {
        if (isMissing) missingWithQueuedRows.add(uid);
        continue;
      }
      synced++;
      if (!isMissing) continue;
      missing.add(uid);
      final visibility = (row['visibility'] as String?)?.trim().toUpperCase();
      if (visibility != 'PUBLIC') missingNotPublic.add(uid);
    }
    final candidates = missing.toSet();
    _missingMemoReadAfter.removeWhere((uid, _) => !candidates.contains(uid));
    if (missing.isEmpty && missingWithQueuedRows.isEmpty) {
      _massMissingNoticeGiven = false;
      massMissing?.outcome = const MassMissingNoLongerHeld(0);
      return const <SyncNotice>[];
    }

    final massMissingHeld = _isMassMissing(
      missing: missing.length,
      synced: synced,
    );
    if (massMissingHeld && massMissing != null) {
      return _reviewMassMissing(
        runId: runId,
        run: massMissing,
        missing: missing,
        missingNotPublic: missingNotPublic,
        normal: normal,
        archived: archived,
        signedInAsAccountUser: signedInAsAccountUser,
        authRefused: authRefused,
      );
    }
    if (massMissingHeld) {
      LogManager.instance.warn(
        'RemoteSync: remote_delete_skipped_mass_missing',
        context: <String, Object?>{
          'controllerId': _controllerId,
          'runId': runId,
          'missing': missing.length,
          'synced': synced,
        },
      );
      // Said once, and again only after a sync found the library whole.
      if (_massMissingNoticeGiven) return const <SyncNotice>[];
      _massMissingNoticeGiven = true;
      return <SyncNotice>[
        SyncNotice(
          code: SyncNotice.remoteDeletesHeldMassMissing,
          count: missing.length,
          canConfirm: await _massMissingMayBeConfirmed(
            normal: normal,
            archived: archived,
            missingNotPublic: missingNotPublic,
            signedInAsAccountUser: signedInAsAccountUser,
            authRefused: authRefused,
          ),
        ),
      ];
    }
    _massMissingNoticeGiven = false;

    void skip(String reason) => LogManager.instance.warn(
      'RemoteSync: remote_delete_skipped_session_unconfirmed',
      context: <String, Object?>{
        'controllerId': _controllerId,
        'runId': runId,
        'reason': reason,
        'missing': missing.length,
        'missingWithQueuedRows': missingWithQueuedRows.length,
      },
    );

    var trusted = true;
    if (authRefused()) {
      skip('request_refused');
      trusted = false;
    } else if (await _listIsWhatAVisitorSees(
      normal: normal,
      missingNotPublic: missingNotPublic,
    )) {
      // What a visitor is shown: the account's own memos that are not
      // public are missing from a list of public memos.
      skip('normal_list_public_only');
      trusted = false;
    }
    // Where the server hides memos, reading this one after the others shows
    // the session is still a signed-in user's.
    final proofUid = api.hidesMemosAsNotFound
        ? _memoOnlyASignedInUserReads(normal: normal, archived: archived)
        : null;
    // With no such memo listed, an archived memo that reads as not found
    // may only be hidden, as the whole archive is from a visitor: the memos
    // the device holds as archived are not read, and stay.
    final unprovable = <String>{};
    if (trusted && api.hidesMemosAsNotFound && proofUid == null) {
      for (final row in await db.listMemoUidSyncStates(state: 'ARCHIVED')) {
        final uid = row['uid'];
        if (uid is String &&
            (candidates.contains(uid) || missingWithQueuedRows.contains(uid))) {
          unprovable.add(uid);
        }
      }
      if (unprovable.isNotEmpty) {
        LogManager.instance.warn(
          'RemoteSync: remote_delete_skipped_archive_unconfirmed',
          context: <String, Object?>{
            'controllerId': _controllerId,
            'runId': runId,
            'archivedMissing': unprovable.length,
          },
        );
      }
    }
    if (_isDisposed) return const <SyncNotice>[];

    final now = _clock();
    final due = <String>[
      for (final uid in missing)
        if (!unprovable.contains(uid) &&
            _missingMemoReadAfter[uid]?.isAfter(now) != true)
          uid,
    ];
    final gone = <String>[];
    var reads = 0;
    var unanswered = 0;
    if (trusted &&
        due.isNotEmpty &&
        (signedInAsAccountUser ?? await _isAuthenticatedAsCurrentUser())) {
      final read = await _readMissingMemos(
        due,
        maxReads: _maxMissingMemoReadsPerSync,
        now: now,
        authRefused: authRefused,
      );
      if (read == null) return const <SyncNotice>[];
      gone.addAll(read.gone);
      reads = read.reads;
      unanswered = read.unanswered;
      if (read.refused) {
        skip('read_refused');
        trusted = false;
      }
    }

    // v0.31 off Android, as before: a memo whose only queued rows are records
    // kept for review also leaves once the strict read confirms it is gone.
    // That is where the queue keeps the guarded rules.
    final goneWithHistory = <String>[];
    if (trusted &&
        validHistoryPages &&
        missingWithQueuedRows.isNotEmpty &&
        _protectsQueuedLocations &&
        _keepsGuardedQueueRules &&
        !_isDisposed) {
      final drafts = await db.listPendingOutboxMemoUids(
        includeReviewOnly: false,
      );
      final historyOnly = missingWithQueuedRows
          .where((uid) => !drafts.contains(uid) && !unprovable.contains(uid))
          .toList(growable: false);
      if (historyOnly.isNotEmpty &&
          !_isDisposed &&
          await api.verifyV031HistoryPruneAccount(currentUserName)) {
        for (final uid in historyOnly) {
          if (_isDisposed) return const <SyncNotice>[];
          if (await api.confirmsV031MemoMissingForHistoryPrune(uid)) {
            goneWithHistory.add(uid);
          }
        }
      }
    }

    // The answers count only if the session is still the account's own now
    // that the reads are done.
    if (gone.isNotEmpty || goneWithHistory.isNotEmpty) {
      if (_isDisposed) return const <SyncNotice>[];
      final doubt = trusted
          ? await _doubtAfterMissingReads(
              authRefused: authRefused,
              proofUid: proofUid,
              historyAccount: goneWithHistory.isNotEmpty,
            )
          : 'request_refused';
      if (doubt != null) {
        if (trusted) {
          skip(doubt);
          // Not answered: read again later, not on every sync.
          for (final uid in gone) {
            _missingMemoReadAfter[uid] = now.add(_unansweredMemoReadAgainAfter);
          }
        }
        gone.clear();
        goneWithHistory.clear();
      }
    }

    if (_isDisposed) return const <SyncNotice>[];
    final moved = gone.isEmpty && goneWithHistory.isEmpty
        ? 0
        : await _mutations.recycleRemotelyDeletedMemos(
            memoUids: gone,
            historyOnlyUids: goneWithHistory,
            deletedTimeMs: now.toUtc().millisecondsSinceEpoch,
          );
    LogManager.instance.info(
      'RemoteSync: remote_delete_convergence',
      context: <String, Object?>{
        'controllerId': _controllerId,
        'runId': runId,
        'missing': missing.length,
        'missingWithQueuedRows': missingWithQueuedRows.length,
        'reads': reads,
        'unanswered': unanswered,
        'notFound': gone.length + goneWithHistory.length,
        'movedToRecycleBin': moved,
      },
    );
    massMissing?.outcome = MassMissingNoLongerHeld(moved);
    return <SyncNotice>[
      if (moved > 0)
        SyncNotice(code: SyncNotice.remoteDeletesRecycled, count: moved),
    ];
  }

  /// Whether the NORMAL list is what a visitor is shown: public memos only,
  /// while memos of the account that are not public are missing from it.
  Future<bool> _listIsWhatAVisitorSees({
    required Map<String, String> normal,
    required Set<String> missingNotPublic,
  }) async =>
      missingNotPublic.isNotEmpty &&
      normal.isNotEmpty &&
      normal.values.every((visibility) => visibility == 'PUBLIC') &&
      (await db.listMemoUidSyncStates(
        state: 'NORMAL',
      )).any((row) => missingNotPublic.contains(row['uid']));

  /// Reads [uids] by name, as the signed-in user, until [maxReads] were read
  /// or too many got no plain answer. Null once the controller is disposed.
  /// When a request is refused the reads stop there: [refused].
  Future<({List<String> gone, int reads, int unanswered, bool refused})?>
  _readMissingMemos(
    List<String> uids, {
    required int? maxReads,
    required DateTime now,
    required bool Function() authRefused,
  }) async {
    final gone = <String>[];
    var reads = 0;
    var unanswered = 0;
    for (final uid in uids) {
      if (_isDisposed) return null;
      if ((maxReads != null && reads >= maxReads) ||
          unanswered >= _maxUnansweredMissingMemoReads) {
        break;
      }
      reads++;
      final presence = await api.probeMemoPresence(memoUid: uid);
      if (authRefused()) {
        // This memo waits its turn; the others are read on the next sync.
        _missingMemoReadAfter[uid] = now.add(_unansweredMemoReadAgainAfter);
        return (
          gone: gone,
          reads: reads,
          unanswered: unanswered,
          refused: true,
        );
      }
      switch (presence) {
        case MemoRemotePresence.notFound:
          gone.add(uid);
        case MemoRemotePresence.present:
          _missingMemoReadAfter[uid] = now.add(_presentMemoReadAgainAfter);
        case MemoRemotePresence.unknown:
          unanswered++;
          _missingMemoReadAfter[uid] = now.add(_unansweredMemoReadAgainAfter);
      }
    }
    return (gone: gone, reads: reads, unanswered: unanswered, refused: false);
  }

  /// Why the answers of the reads just made do not count, or null when they
  /// do: the session is still the account's own now that they are done.
  Future<String?> _doubtAfterMissingReads({
    required bool Function() authRefused,
    required String? proofUid,
    required bool historyAccount,
  }) async {
    if (authRefused()) return 'request_refused';
    if (!await _isAuthenticatedAsCurrentUser()) {
      return 'identity_not_confirmed_after_reads';
    }
    if (historyAccount &&
        !await api.verifyV031HistoryPruneAccount(currentUserName)) {
      return 'identity_not_confirmed_after_reads';
    }
    if (proofUid != null &&
        await api.probeMemoPresence(memoUid: proofUid) !=
            MemoRemotePresence.present) {
      return 'memo_only_a_signed_in_user_reads_not_returned';
    }
    if (authRefused()) return 'request_refused';
    return null;
  }

  /// Whether the user may be offered to confirm a library held back as
  /// mostly missing. Sends no request: it goes by what the sync already
  /// knows. Nothing in it may make the server's answers doubtful: no request
  /// was refused, the account's user was not found to be someone else, the
  /// lists named a memo of the account, where the server hides memos one of
  /// them only the signed-in author reads, and the NORMAL list is not what a
  /// visitor sees. A server that lost the token, or whose lists are empty
  /// or broken, is never offered.
  Future<bool> _massMissingMayBeConfirmed({
    required Map<String, String> normal,
    required Map<String, String> archived,
    required Set<String> missingNotPublic,
    required bool? signedInAsAccountUser,
    required bool Function() authRefused,
  }) async {
    if (authRefused() || signedInAsAccountUser == false) return false;
    if (normal.isEmpty && archived.isEmpty) return false;
    if (api.hidesMemosAsNotFound &&
        _memoOnlyASignedInUserReads(normal: normal, archived: archived) ==
            null) {
      return false;
    }
    return !await _listIsWhatAVisitorSees(
      normal: normal,
      missingNotPublic: missingNotPublic,
    );
  }

  /// The user said the memos held back as mostly missing really were
  /// deleted ([run]). [missing] are the memos the lists of this run leave
  /// out, synced and with nothing queued.
  ///
  /// The checks of every sync hold, and those that offer the confirmation:
  /// see [_massMissingMayBeConfirmed]. When the lists leave out what they did
  /// when the user was shown the count ([MassMissingRun.seen]), the memos of
  /// that review are read again and those that still read as not found
  /// move to the recycle bin. Otherwise every memo of [missing] is read, and
  /// the count of those not found is returned for the user to confirm;
  /// nothing moves. The identity is confirmed before the reads and after
  /// them, as on every sync; the memos of a confirmation are read whatever
  /// their number.
  Future<List<SyncNotice>> _reviewMassMissing({
    required String runId,
    required _MassMissingRun run,
    required List<String> missing,
    required Set<String> missingNotPublic,
    required Map<String, String> normal,
    required Map<String, String> archived,
    required bool? signedInAsAccountUser,
    required bool Function() authRefused,
  }) async {
    void unconfirmed(String reason) {
      LogManager.instance.warn(
        'RemoteSync: mass_missing_confirm_unconfirmed',
        context: <String, Object?>{
          'controllerId': _controllerId,
          'runId': runId,
          'reason': reason,
          'missing': missing.length,
        },
      );
      run.outcome = const MassMissingUnconfirmed();
    }

    if (!await _massMissingMayBeConfirmed(
      normal: normal,
      archived: archived,
      missingNotPublic: missingNotPublic,
      signedInAsAccountUser: signedInAsAccountUser,
      authRefused: authRefused,
    )) {
      unconfirmed('not_offered');
      return const <SyncNotice>[];
    }
    if (_isDisposed) return const <SyncNotice>[];
    final current = missing.toSet();
    final seen = run.seen;
    final confirmed =
        seen != null &&
        identical(seen.owner, this) &&
        setEquals(seen.missing, current);
    final toRead = confirmed ? seen.memoUids : missing;
    if (!(signedInAsAccountUser ?? await _isAuthenticatedAsCurrentUser())) {
      unconfirmed('identity_not_confirmed');
      return const <SyncNotice>[];
    }
    final now = _clock();
    final read = await _readMissingMemos(
      toRead,
      maxReads: null,
      now: now,
      authRefused: authRefused,
    );
    if (read == null) return const <SyncNotice>[];
    if (read.refused) {
      unconfirmed('read_refused');
      return const <SyncNotice>[];
    }
    if (read.gone.isNotEmpty) {
      if (_isDisposed) return const <SyncNotice>[];
      final doubt = await _doubtAfterMissingReads(
        authRefused: authRefused,
        proofUid: api.hidesMemosAsNotFound
            ? _memoOnlyASignedInUserReads(normal: normal, archived: archived)
            : null,
        historyAccount: false,
      );
      if (doubt != null) {
        unconfirmed(doubt);
        return const <SyncNotice>[];
      }
    }
    if (_isDisposed) return const <SyncNotice>[];
    LogManager.instance.info(
      'RemoteSync: mass_missing_confirm',
      context: <String, Object?>{
        'controllerId': _controllerId,
        'runId': runId,
        'missing': missing.length,
        'confirmed': confirmed,
        'reads': read.reads,
        'unanswered': read.unanswered,
        'notFound': read.gone.length,
      },
    );
    if (!confirmed) {
      run.outcome = MassMissingReady(
        MassMissingReview(owner: this, missing: current, memoUids: read.gone),
        changed: seen != null,
      );
      return const <SyncNotice>[];
    }
    final moved = read.gone.isEmpty
        ? 0
        : await _mutations.recycleRemotelyDeletedMemos(
            memoUids: read.gone,
            historyOnlyUids: const <String>[],
            deletedTimeMs: now.toUtc().millisecondsSinceEpoch,
          );
    run.outcome = MassMissingMoved(moved);
    return <SyncNotice>[
      if (moved > 0)
        SyncNotice(code: SyncNotice.remoteDeletesRecycled, count: moved),
    ];
  }
}

/// One check, or confirmation, the user asked for of a library held back
/// as mostly missing on the server, and what it found.
class _MassMissingRun {
  _MassMissingRun({required this.seen});

  /// The review the user confirmed; null for a check.
  final MassMissingReview? seen;

  MassMissingCheck? outcome;
}
