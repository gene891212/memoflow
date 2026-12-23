part of '../memos_api.dart';

mixin _MemosApiMemos on _MemosApiBase {
  static const String _kGrpcWebContentType = 'application/grpc-web+proto';
  static const String _kGrpcWebUpdateMemoPath =
      '/memos.api.v1.MemoService/UpdateMemo';

  bool _supportsLegacyMemoUpdateEndpoint() {
    return _serverFlavor == _ServerApiFlavor.v0_21;
  }

  bool _legacyMemoUpdateEndpointAllowed() {
    return _legacyMemoEndpointsAllowed() && _supportsLegacyMemoUpdateEndpoint();
  }

  Future<(List<Memo> memos, String nextPageToken)> listMemos({
    int pageSize = 50,
    String? pageToken,
    String? state,
    String? filter,
    String? parent,
    String? orderBy,
    String? oldFilter,
    Duration? receiveTimeout,
    bool preferModern = false,
    bool filterIsServerCel = false,
  }) async {
    await _ensureServerHints();
    if (_useLegacyMemos) {
      if (!_ensureLegacyMemoEndpointAllowed(
        'api/v1/memo',
        operation: 'list_memos_force_legacy',
      )) {
        throw StateError(
          'Legacy memo endpoint is disabled for ${_serverFlavor.name}',
        );
      }
      return _listMemosLegacy(
        pageSize: pageSize,
        pageToken: pageToken,
        state: state,
        filter: filter,
      );
    }
    return _listMemosModern(
      pageSize: pageSize,
      pageToken: pageToken,
      state: state,
      filter: filter,
      parent: parent,
      orderBy: orderBy,
      oldFilter: oldFilter,
      receiveTimeout: receiveTimeout,
      filterIsServerCel: usesMemoViews && filterIsServerCel,
    );
  }

  /// Sync can request raw page evidence without changing general list decoding.
  Future<(List<Memo> memos, String nextPageToken)> listMemoSyncPage({
    required int pageSize,
    String? pageToken,
    required String state,
    String? filter,
    String? parent,
    Duration? receiveTimeout,
    void Function(bool)? onV031HistoryPrunePage,
  }) async {
    if (onV031HistoryPrunePage != null) {
      await _ensureServerHints();
      if (_effectiveApiFamily == MemoApiVersion.v031 && !_useLegacyMemos) {
        return _listMemosModern(
          pageSize: pageSize,
          pageToken: pageToken,
          state: state,
          filter: filter,
          parent: parent,
          receiveTimeout: receiveTimeout,
          onV031HistoryPrunePage: onV031HistoryPrunePage,
        );
      }
      onV031HistoryPrunePage(false);
    }
    return listMemos(
      pageSize: pageSize,
      pageToken: pageToken,
      state: state,
      filter: filter,
      parent: parent,
      receiveTimeout: receiveTimeout,
    );
  }

  Future<({List<Memo> memos, String nextPageToken, bool usedLegacyAll})>
  listExploreMemos({
    int pageSize = 50,
    String? pageToken,
    String? state,
    String? filter,
    String? orderBy,
  }) async {
    await _ensureServerHints();
    if (_useLegacyMemos) {
      final (legacyMemos, legacyToken) = await _listMemosAllLegacy(
        pageSize: pageSize,
        pageToken: pageToken,
      );
      return (
        memos: legacyMemos,
        nextPageToken: legacyToken,
        usedLegacyAll: true,
      );
    }

    final effectiveFilter = _normalizeExploreFilterForServer(
      filter: filter,
      state: state,
    );
    final (memos, nextToken) = await _listMemosModern(
      pageSize: pageSize,
      pageToken: pageToken,
      state: state,
      filter: effectiveFilter,
      orderBy: orderBy,
    );
    return (memos: memos, nextPageToken: nextToken, usedLegacyAll: false);
  }

  String _normalizeExploreFilterForServer({
    String? filter,
    String? state,
    bool forceLegacyDialect = false,
  }) {
    final normalized = (filter ?? '').trim();
    if (!forceLegacyDialect &&
        _serverFlavor != _ServerApiFlavor.v0_22 &&
        _serverFlavor != _ServerApiFlavor.v0_23) {
      return normalized;
    }

    final conditions = <String>[];
    final rowStatus = _normalizeLegacyRowStatus(state);
    if (rowStatus != null && rowStatus.isNotEmpty) {
      conditions.add('row_status == "${_escapeLegacyFilterString(rowStatus)}"');
    }

    var includeProtected = true;
    final visibilityMatch = RegExp(
      r'''visibility\s+in\s+\[([^\]]*)\]''',
    ).firstMatch(normalized);
    if (visibilityMatch != null) {
      includeProtected = RegExp(
        r'''["']PROTECTED["']''',
      ).hasMatch(visibilityMatch.group(1) ?? '');
    }
    final visibilities = includeProtected
        ? "'PUBLIC', 'PROTECTED'"
        : "'PUBLIC'";
    conditions.add('visibilities == [$visibilities]');

    final query = _extractExploreModernContentQuery(normalized);
    if (query.isNotEmpty) {
      conditions.add('content_search == [${jsonEncode(query)}]');
    }

    return conditions.join(' && ');
  }

  String? _compatibleMemoListOrderBy(String? orderBy) {
    final normalized = (orderBy ?? '').trim();
    if (normalized.isEmpty) return null;
    if (!_isMemos028OrNewer()) return normalized;

    final parts = normalized
        .split(',')
        .map(_compatibleMemoListOrderByPart)
        .where((part) => part.isNotEmpty)
        .toList(growable: false);
    if (parts.isEmpty) return null;
    return parts.join(', ');
  }

  String _compatibleMemoListOrderByPart(String rawPart) {
    final part = rawPart.trim();
    if (part.isEmpty) return '';

    final tokens = part.split(RegExp(r'\s+'));
    final field = tokens.first.trim();
    final mappedField = _isDisplayTimeOrderField(field) ? 'create_time' : field;
    if (tokens.length == 1) return mappedField;
    return <String>[mappedField, ...tokens.skip(1)].join(' ');
  }

  bool _isDisplayTimeOrderField(String field) {
    final normalized = field.trim();
    return normalized == 'display_time' || normalized == 'displayTime';
  }

  /// Verify the authenticated text memo route before publishing a login.
  Future<void> verifyLoginMemoPage() async {
    await _ensureServerHints();
    await _listMemosModern(
      pageSize: 1,
      state: 'NORMAL',
      requireMemoObjects: true,
    );
  }

  Future<(List<Memo> memos, String nextPageToken)> _listMemosModern({
    required int pageSize,
    String? pageToken,
    String? state,
    String? filter,
    String? parent,
    String? orderBy,
    String? oldFilter,
    Duration? receiveTimeout,
    bool requireMemoObjects = false,
    bool filterIsServerCel = false,
    void Function(bool)? onV031HistoryPrunePage,
  }) async {
    final normalizedPageToken = (pageToken ?? '').trim();
    final normalizedParent = (parent ?? '').trim();
    final normalizedOldFilter = (oldFilter ?? '').trim();
    final effectiveFilter = _routeAdapter.usesLegacyRowStatusFilterInListMemos
        ? _mergeLegacyRowStatusFilter(filter: filter, state: state)
        : filter;
    var wireFilter = effectiveFilter == null || effectiveFilter.isEmpty
        ? null
        : filterIsServerCel
        ? effectiveFilter
        : _memoFilterForServer(effectiveFilter);
    // 26.11.2+ includes comments in ListMemos by default. Keep every list
    // top-level, a saved server View's too, as the web client of 26.11.2
    // does unless the viewer asks for comments (`buildMemoFilter`,
    // web/src/hooks/useMemoFilters.ts@26.11.2).
    // 26.11.0/.1 exclude comments and reject a `parent` filter.
    if (_usesCalendarRest && _routeAdapter.listMemosIncludesComments == true) {
      wireFilter = wireFilter == null || wireFilter.trim().isEmpty
          ? 'parent == null'
          : '($wireFilter) && parent == null';
    }
    final effectiveOrderBy = _compatibleMemoListOrderBy(orderBy);
    final timeout =
        receiveTimeout ?? (pageSize >= 500 ? _largeListReceiveTimeout : null);
    final response = await _dio.get(
      _restPath('memos'),
      options: timeout == null ? null : Options(receiveTimeout: timeout),
      queryParameters: <String, Object?>{
        'pageSize': pageSize,
        if (!_usesCalendarRest) 'page_size': pageSize,
        if (_routeAdapter.requiresMemoFullView) 'view': 'MEMO_VIEW_FULL',
        if (normalizedPageToken.isNotEmpty) 'pageToken': normalizedPageToken,
        if (!_usesCalendarRest && normalizedPageToken.isNotEmpty)
          'page_token': normalizedPageToken,
        if (_routeAdapter.supportsMemoParentQuery &&
            normalizedParent.isNotEmpty)
          'parent': normalizedParent,
        if (_routeAdapter.sendsStateInListMemos &&
            state != null &&
            state.isNotEmpty)
          'state': state,
        if (wireFilter != null) 'filter': wireFilter,
        if (effectiveOrderBy != null && effectiveOrderBy.isNotEmpty)
          'orderBy': effectiveOrderBy,
        if (!_usesCalendarRest &&
            effectiveOrderBy != null &&
            effectiveOrderBy.isNotEmpty)
          'order_by': effectiveOrderBy,
        if (!_usesCalendarRest && normalizedOldFilter.isNotEmpty)
          'oldFilter': normalizedOldFilter,
        if (!_usesCalendarRest && normalizedOldFilter.isNotEmpty)
          'old_filter': normalizedOldFilter,
      },
    );
    final body = _expectJsonMap(response.data);
    final list = body['memos'];
    if (onV031HistoryPrunePage != null) {
      onV031HistoryPrunePage(
        _effectiveApiFamily == MemoApiVersion.v031 &&
            response.statusCode == 200 &&
            _isDirectJsonResponse(response) &&
            _validV031HistoryListPage(body, state, pageSize),
      );
    }
    // The pinned v0.30.0 and v0.31.0 REST gateways emit empty repeated fields as [].
    if (requireMemoObjects &&
        (list is! List || list.any((item) => item is! Map))) {
      throw const FormatException('Expected a memos array of JSON objects.');
    }
    if (_usesCalendarRest &&
        requireMemoObjects &&
        (!_isDirectJsonResponse(response) ||
            !_validV031HistoryListPage(
              body,
              state,
              pageSize,
              creatorPattern: User.usernameResource,
            ))) {
      throw const FormatException('Invalid authenticated memo page.');
    }
    // A 26.11 route resolved before a server upgrade to 26.11.2+ sends no
    // `parent` filter; drop replies here so they never read as top-level
    // memos. Only a non-empty `parent` counts as a reply, so a top-level memo
    // serialised with `"parent": ""` or `null` is never dropped. On a real
    // 26.11.0/.1 (ListMemos excludes comments) this is a no-op.
    final dropsReplies =
        _usesCalendarRest &&
        _effectiveApiFamily == MemoApiVersion.v26113 &&
        _routeAdapter.listMemosIncludesComments != true &&
        !filterIsServerCel;
    final memos = <Memo>[];
    if (list is List) {
      for (final item in list) {
        if (item is Map) {
          final memo = _memoFromJson(item.cast<String, dynamic>());
          if (dropsReplies && memo.isReply) continue;
          memos.add(memo);
        }
      }
    }
    final nextToken = _readStringField(
      body,
      'nextPageToken',
      'next_page_token',
    );
    return (memos, nextToken);
  }

  static final _v031MemoUid = RegExp(
    r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,34}[a-zA-Z0-9])?$',
  );
  // v0.31 names a user, and so a memo's creator, `users/{username}` (as every
  // release from 0.27 does); a username may also be all digits.
  static final _v031UserName = User.usernameResource;

  static bool _isDirectJsonResponse(Response<dynamic> response) =>
      response.redirects.isEmpty &&
      response.headers
              .value('content-type')
              ?.split(';')
              .first
              .trim()
              .toLowerCase() ==
          'application/json';

  // Strict evidence only for dropping a row with review history. Keep the
  // normal list decoder tolerant, including for previously supported tags.
  static bool _validV031HistoryListPage(
    Map<String, dynamic> body,
    String? state,
    int pageSize, {
    RegExp? creatorPattern,
  }) {
    final list = body['memos'];
    final token = body['nextPageToken'];
    if (list is! List ||
        list.length > pageSize ||
        body.containsKey('next_page_token') ||
        (body.containsKey('nextPageToken') && token is! String) ||
        (token is String &&
            token.isNotEmpty &&
            (list.length != pageSize || token.contains(RegExp(r'\s'))))) {
      return false;
    }
    for (final entry in list) {
      if (entry is! Map<String, dynamic>) return false;
      final name = entry['name'];
      final creator = entry['creator'];
      if (name is! String ||
          !name.startsWith('memos/') ||
          !_v031MemoUid.hasMatch(name.substring('memos/'.length)) ||
          creator is! String ||
          !(creatorPattern ?? _v031UserName).hasMatch(creator) ||
          entry['state'] != state) {
        return false;
      }
      for (final key in [
        'content',
        'snippet',
        'parent',
        'space',
        'visibility',
        'createTime',
        'updateTime',
      ]) {
        if (entry.containsKey(key) && entry[key] is! String) return false;
      }
      if (entry.containsKey('pinned') && entry['pinned'] is! bool) return false;
      for (final key in ['attachments', 'relations', 'reactions', 'tags']) {
        if (!entry.containsKey(key)) continue;
        final values = entry[key];
        if (values is! List ||
            values.any((v) => key == 'tags' ? v is! String : v is! Map)) {
          return false;
        }
      }
      try {
        _decodeV031Location(entry);
      } on FormatException {
        return false;
      }
    }
    return true;
  }

  /// Require the tagged auth envelope, not a name synthesized by User.fromJson.
  Future<bool> verifyV031HistoryPruneAccount(String expectedName) async {
    if (_effectiveApiFamily != MemoApiVersion.v031 ||
        _useLegacyMemos ||
        !_v031UserName.hasMatch(expectedName)) {
      return false;
    }
    try {
      final response = await _dio.get(
        'api/v1/auth/me',
        options: Options(followRedirects: false),
      );
      final data = response.data;
      return response.statusCode == 200 &&
          _isDirectJsonResponse(response) &&
          data is Map &&
          data['user'] is Map &&
          data['user']['name'] == expectedName;
    } on DioException {
      return false;
    }
  }

  /// The tagged GetMemo reports "memo not found"; grpc-gateway reports
  /// unmatched routes as "Not Found". This is resource absence for this
  /// account, not proof of physical deletion (the server can mask resources).
  Future<bool> confirmsV031MemoMissingForHistoryPrune(String memoUid) async {
    if (_effectiveApiFamily != MemoApiVersion.v031 ||
        _useLegacyMemos ||
        !_v031MemoUid.hasMatch(memoUid)) {
      return false;
    }
    try {
      await _dio.get(
        'api/v1/memos/$memoUid',
        options: Options(followRedirects: false),
      );
      return false;
    } on DioException catch (error) {
      final response = error.response;
      if (response == null ||
          response.statusCode != 404 ||
          !_isDirectJsonResponse(response)) {
        return false;
      }
      final body = response.data;
      return body is Map &&
          body.length == 3 &&
          body['code'] is int &&
          body['code'] == 5 &&
          body['message'] == 'memo not found' &&
          body['details'] is List &&
          (body['details'] as List).isEmpty;
    }
  }

  static final _singleMemoName = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]*$');

  /// Reads the memo [memoUid] by its own name, without following redirects,
  /// and reports whether the server says there is no such memo.
  ///
  /// [MemoRemotePresence.notFound] is only the answer upstream gives for a
  /// memo that does not exist: HTTP 404 with a JSON body that is
  /// `{"code":5,"message":"memo not found"}` from 0.22 on (GetMemo through
  /// grpc-gateway), or `{"message":"Memo not found: <id>"}` from the 0.21
  /// REST handler. A 404 for a route the server does not have reads
  /// `Not Found`, and one for a memo whose creator is gone reads
  /// `memo creator not found`: neither is this answer.
  ///
  /// From 0.27 on the server gives the same answer for an archived memo read
  /// by anyone but its author, a session it no longer accepts included (see
  /// [hidesMemosAsNotFound]), so the caller must know that the session is
  /// the author's, before and after the read, to take "not found" for
  /// "deleted".
  ///
  /// This never throws for an HTTP or network failure and sends no write.
  Future<MemoRemotePresence> probeMemoPresence({
    required String memoUid,
  }) async {
    final uid = _normalizeMemoUid(memoUid);
    if (!_singleMemoName.hasMatch(uid)) return MemoRemotePresence.unknown;
    try {
      await _ensureServerHints();
      final legacy = _useLegacyMemos;
      if (legacy &&
          !_ensureLegacyMemoEndpointAllowed(
            'api/v1/memo',
            operation: 'probe_memo_presence_legacy',
          )) {
        return MemoRemotePresence.unknown;
      }
      final response = await _dio.get(
        legacy ? 'api/v1/memo/$uid' : _restPath('memos/$uid'),
        queryParameters: <String, Object?>{
          if (!legacy && _routeAdapter.requiresMemoFullView)
            'view': 'MEMO_VIEW_FULL',
        },
        options: Options(followRedirects: false),
      );
      final body = response.data;
      final named =
          body is Map &&
          (legacy
              ? _readString(body['id']) == uid
              : body['name'] == 'memos/$uid');
      return response.statusCode == 200 &&
              _isDirectJsonResponse(response) &&
              named
          ? MemoRemotePresence.present
          : MemoRemotePresence.unknown;
    } on DioException catch (error) {
      final response = error.response;
      if (response == null ||
          response.statusCode != 404 ||
          !_isDirectJsonResponse(response)) {
        return MemoRemotePresence.unknown;
      }
      final body = response.data;
      if (body is! Map) return MemoRemotePresence.unknown;
      final saysNotFound = _useLegacyMemos
          ? body['message'] == 'Memo not found: $uid'
          : body['code'] == 5 &&
                body['message'] == 'memo not found' &&
                (body['details'] == null ||
                    (body['details'] is List &&
                        (body['details'] as List).isEmpty));
      return saysNotFound
          ? MemoRemotePresence.notFound
          : MemoRemotePresence.unknown;
    } on FormatException {
      return MemoRemotePresence.unknown;
    } on StateError {
      return MemoRemotePresence.unknown;
    }
  }

  Future<(List<Memo> memos, String nextPageToken)> _listMemosAllLegacy({
    required int pageSize,
    String? pageToken,
  }) async {
    if (!_ensureLegacyMemoEndpointAllowed(
      'api/v1/memo/all',
      operation: 'list_memos_all_legacy',
    )) {
      throw StateError(
        'Legacy memo/all endpoint is blocked for server flavor ${_serverFlavor.name}',
      );
    }
    final normalizedToken = (pageToken ?? '').trim();
    final offset = int.tryParse(normalizedToken) ?? 0;
    final limit = pageSize > 0 ? pageSize : 0;
    final response = await _dio.get(
      'api/v1/memo/all',
      queryParameters: <String, Object?>{
        if (limit > 0) 'limit': limit,
        if (offset > 0) 'offset': offset,
      },
    );

    final list = _readListPayload(response.data);
    final memos = <Memo>[];
    for (final item in list) {
      if (item is Map) {
        memos.add(_memoFromLegacy(item.cast<String, dynamic>()));
      }
    }
    if (limit <= 0) {
      return (memos, '');
    }
    if (memos.isEmpty) {
      return (memos, '');
    }
    final nextOffset = offset + memos.length;
    final nextToken = memos.length < limit ? '' : nextOffset.toString();
    return (memos, nextToken);
  }

  Future<Memo> getMemo({required String memoUid}) async {
    await _ensureServerHints();
    if (_useLegacyMemos) {
      if (!_ensureLegacyMemoEndpointAllowed(
        'api/v1/memo',
        operation: 'get_memo_force_legacy',
      )) {
        throw StateError(
          'Legacy memo endpoint is disabled for ${_serverFlavor.name}',
        );
      }
      return _getMemoLegacy(memoUid);
    }
    return _getMemoModern(memoUid);
  }

  /// Reads the tagged v0.31 fields without the display model's PRIVATE default.
  /// This check does not make the subsequent PATCH conditional. [content] and
  /// [updateTime] are the memo's text and edit time as the server has them,
  /// null when it does not name them.
  Future<
    ({
      String visibility,
      bool? pinned,
      MemoLocation? location,
      String? content,
      DateTime? updateTime,
    })
  >
  readMemoFieldsForQueuedUpdate({
    required String memoUid,
    bool includeLocation = false,
  }) async {
    final body = await _readMemoModern(memoUid);
    final visibility = body['visibility'];
    final space = body['space'];
    if (body['name'] != 'memos/$memoUid' ||
        visibility is! String ||
        !const {
          'PRIVATE',
          'PROTECTED',
          'PUBLIC',
          'SPACE',
        }.contains(visibility) ||
        (space != null && space is! String)) {
      throw const FormatException(
        'Remote memo visibility could not be verified.',
      );
    }
    final pinned = body['pinned'];
    final content = body['content'];
    final updateTime = body['updateTime'];
    return (
      visibility: space is String && space.isNotEmpty ? 'SPACE' : visibility,
      pinned: pinned is bool ? pinned : null,
      location: includeLocation ? _decodeV031Location(body) : null,
      content: content is String ? content : null,
      updateTime: updateTime is String
          ? DateTime.tryParse(updateTime.trim())?.toUtc()
          : null,
    );
  }

  /// The recovery write cannot carry content, audience, or other fields. A
  /// dropped/ignored mask is not a successful location acknowledgement.
  /// 0.31 and the calendar releases only, where queued locations are
  /// confirmed from the answer.
  Future<void> patchV031QueuedMemoLocation({
    required String memoUid,
    required MemoLocation? location,
  }) async {
    if (!_confirmsQueuedLocations || _useLegacyMemos) {
      throw const FormatException('Queued location update is unsupported');
    }
    final response = await _dio.patch(
      _restPath('memos/$memoUid'),
      queryParameters: const {'updateMask': 'location'},
      data: {'name': 'memos/$memoUid', 'location': location?.toJson()},
    );
    final body = _expectJsonMap(response.data);
    if (body['name'] != 'memos/$memoUid' ||
        !_matchesV031LocationAck(body, location)) {
      throw const FormatException('Queued location was not acknowledged');
    }
  }

  /// 0.31 and the calendar releases: a queued location is confirmed from the
  /// memo the server answers with, which omits an unset location.
  bool get _confirmsQueuedLocations =>
      _effectiveApiFamily?.usesGuardedTextWrites == true;

  static MemoLocation? _decodeV031Location(Map<String, dynamic> body) {
    // The tagged gateway omits an unset optional message, never emits null.
    if (!body.containsKey('location')) return null;
    final raw = body['location'];
    if (raw is! Map) throw const FormatException('Invalid v0.31 location');
    return MemoLocation.decodeQueuedField(raw);
  }

  static bool _matchesV031LocationAck(
    Map<String, dynamic> body,
    MemoLocation? expected,
  ) {
    try {
      return MemoLocation.sameValue(_decodeV031Location(body), expected);
    } on FormatException {
      return false;
    }
  }

  Future<Memo> _getMemoModern(String memoUid) async =>
      _memoFromJson(await _readMemoModern(memoUid));

  Future<Map<String, dynamic>> _readMemoModern(String memoUid) async {
    final response = await _dio.get(
      _restPath('memos/$memoUid'),
      queryParameters: <String, Object?>{
        if (_routeAdapter.requiresMemoFullView) 'view': 'MEMO_VIEW_FULL',
      },
    );
    return _expectJsonMap(response.data);
  }

  Future<Memo> _getMemoLegacy(String memoUid) async {
    if (!_ensureLegacyMemoEndpointAllowed(
      'api/v1/memo',
      operation: 'get_memo_legacy',
    )) {
      throw StateError(
        'Legacy memo endpoint is disabled for ${_serverFlavor.name}',
      );
    }
    return _getMemoLegacyV1(memoUid);
  }

  Future<Memo> getMemoCompat({required String memoUid}) async {
    return getMemo(memoUid: memoUid);
  }

  Future<Memo> _getMemoLegacyV1(String memoUid) async {
    final response = await _dio.get('api/v1/memo/$memoUid');
    return _memoFromLegacy(_expectJsonMap(response.data));
  }

  Future<Memo> createMemo({
    required String memoId,
    required String content,
    String visibility = 'PRIVATE',
    bool pinned = false,
    MemoLocation? location,
    DateTime? createTime,
    DateTime? displayTime,
    List<String> attachmentNames = const <String>[],
    List<Map<String, dynamic>> relations = const <Map<String, dynamic>>[],
  }) async {
    await _ensureServerHints();
    if (_useLegacyMemos) {
      if (!_ensureLegacyMemoEndpointAllowed(
        'api/v1/memo',
        operation: 'create_memo_force_legacy',
      )) {
        throw StateError(
          'Legacy memo endpoint is disabled for ${_serverFlavor.name}',
        );
      }
      return _createMemoLegacy(
        memoId: memoId,
        content: content,
        visibility: visibility,
        pinned: pinned,
      );
    }
    return _createMemoModern(
      memoId: memoId,
      content: content,
      visibility: visibility,
      pinned: pinned,
      location: location,
      createTime: createTime,
      displayTime: displayTime,
      attachmentNames: attachmentNames,
      relations: relations,
    );
  }

  bool get supportsCreateMemoTimestampsInCreateBody =>
      _supportsCreateMemoTimestampFieldsInModernBody();

  bool get supportsCreateMemoRelationsInCreateBody =>
      _supportsCreateMemoRelationsInModernBody();

  bool get supportsCreateMemoAttachmentsInCreateBody {
    if (_useLegacyMemos) return false;
    return switch (_serverFlavor) {
      _ServerApiFlavor.v0_23 ||
      _ServerApiFlavor.v0_24 ||
      _ServerApiFlavor.v0_25Plus => true,
      _ => false,
    };
  }

  bool get supportsMemoCreateTimeUpdate => _supportsMemoCreateTimeUpdate();

  Future<Memo> _createMemoModern({
    required String memoId,
    required String content,
    required String visibility,
    required bool pinned,
    MemoLocation? location,
    DateTime? createTime,
    DateTime? displayTime,
    required List<String> attachmentNames,
    required List<Map<String, dynamic>> relations,
  }) async {
    final supportsLocation = _supportsMemoLocationField();
    final supportsPinned = _supportsPinnedInModernMemoBody();
    final supportsCreateTimestamps =
        _supportsCreateMemoTimestampFieldsInModernBody();
    final supportsDisplayTime = _supportsDisplayTimeInModernMemoBody();
    final supportsCreateRelations = _supportsCreateMemoRelationsInModernBody();
    final supportsCreateAttachments = supportsCreateMemoAttachmentsInCreateBody;
    final attachmentField = _createMemoAttachmentFieldName();
    final resolvedDisplayTime = displayTime ?? createTime;
    final normalizedAttachmentNames = attachmentNames
        .map((name) => name.trim())
        .where((name) => name.isNotEmpty)
        .toList(growable: false);
    if (_usesCalendarRest) {
      // The last guard of what is still switched off on these servers: no
      // caller gets a create out that carries one of them.
      if (normalizedAttachmentNames.isNotEmpty) {
        _ensureWriteEnabled(MemosPilotWrite.attachments);
      }
      if (relations.isNotEmpty) _ensureWriteEnabled(MemosPilotWrite.relations);
    }
    final response = await _dio.post(
      _restPath('memos'),
      queryParameters: <String, Object?>{'memoId': memoId},
      data: <String, Object?>{
        'content': content,
        'visibility': visibility,
        if (supportsPinned) 'pinned': pinned,
        if (supportsLocation && location != null) 'location': location.toJson(),
        if (supportsCreateTimestamps && createTime != null)
          'createTime': createTime.toUtc().toIso8601String(),
        if (supportsCreateTimestamps &&
            supportsDisplayTime &&
            resolvedDisplayTime != null)
          'displayTime': resolvedDisplayTime.toUtc().toIso8601String(),
        if (supportsCreateAttachments &&
            attachmentField != null &&
            normalizedAttachmentNames.isNotEmpty)
          attachmentField: normalizedAttachmentNames
              .map((name) => <String, Object?>{'name': name})
              .toList(growable: false),
        if (supportsCreateRelations && relations.isNotEmpty)
          'relations': relations,
      },
    );
    final body = _expectJsonMap(response.data);
    if (_usesCalendarRest &&
        (!_isDirectJsonResponse(response) ||
            body['name'] != 'memos/$memoId' ||
            body['visibility'] != visibility ||
            body['content'] != content)) {
      final storedName = body['name'];
      throw UnconfirmedMemoCreateException(
        'Unconfirmed $effectiveServerVersion memo create.',
        storedName: storedName is String ? storedName : null,
      );
    }
    final memo = _memoFromJson(body);
    if (!pinned || supportsPinned) {
      return memo;
    }
    return _setMemoPinnedWithLegacyOrganizer(
      memoUid: memo.uid,
      pinned: true,
      fallbackMemo: memo,
      operation: 'create_memo_pinned_legacy_organizer',
    );
  }

  Future<Memo> updateMemo({
    required String memoUid,
    String? content,
    String? visibility,
    bool? pinned,
    String? state,
    DateTime? createTime,
    DateTime? displayTime,
    DateTime? updateTime,
    Object? location = _unset,
    List<String>? attachmentNames,
    void Function(bool)? onV031QueuedLocationAck,
    void Function(Object error)? onPinnedNotWritten,
  }) async {
    await _ensureServerHints();
    if (attachmentNames != null) {
      if (!updatesAttachmentsWithMemo) {
        throw UnsupportedError(
          'This server does not take a memo\'s attachments with its update',
        );
      }
      _ensureWriteEnabled(MemosPilotWrite.attachments);
    }
    final canUseLegacyUpdateEndpoint = _legacyMemoUpdateEndpointAllowed();
    if (_useLegacyMemos) {
      if (!canUseLegacyUpdateEndpoint ||
          !_ensureLegacyMemoEndpointAllowed(
            'api/v1/memo',
            operation: 'update_memo_force_legacy',
          )) {
        throw StateError(
          'Legacy memo endpoint is disabled for ${_serverFlavor.name}',
        );
      }
      return _updateMemoLegacy(
        memoUid: memoUid,
        content: content,
        visibility: visibility,
        pinned: pinned,
        state: state,
        createTime: createTime,
        displayTime: displayTime,
      );
    }
    return _updateMemoModern(
      memoUid: memoUid,
      content: content,
      visibility: visibility,
      pinned: pinned,
      state: state,
      createTime: createTime,
      displayTime: displayTime,
      updateTime: updateTime,
      location: location,
      attachmentNames: attachmentNames,
      onV031QueuedLocationAck: onV031QueuedLocationAck,
      onPinnedNotWritten: onPinnedNotWritten,
    );
  }

  /// Whether a memo's update takes its attachment list with the rest of it
  /// (`attachments` in the update mask), checked against its text as one
  /// change: 0.31 and the calendar releases, which refuse a text that shows
  /// a managed image not bound to the memo
  /// (`resolveMemoAttachmentReferences`, v0.31.0 to 26.11.3).
  bool get updatesAttachmentsWithMemo =>
      _effectiveApiFamily?.usesGuardedTextWrites == true;

  Future<Memo> _updateMemoModern({
    required String memoUid,
    String? content,
    String? visibility,
    bool? pinned,
    String? state,
    DateTime? createTime,
    DateTime? displayTime,
    DateTime? updateTime,
    required Object? location,
    List<String>? attachmentNames,
    void Function(bool)? onV031QueuedLocationAck,
    void Function(Object error)? onPinnedNotWritten,
  }) async {
    final updateMask = <String>[];
    final data = <String, Object?>{'name': 'memos/$memoUid'};
    final supportsPinned = _supportsPinnedInModernMemoBody();
    final supportsDisplayTime = _supportsDisplayTimeUpdate();
    if (content != null) {
      updateMask.add('content');
      data['content'] = content;
    }
    if (visibility != null) {
      updateMask.add('visibility');
      data['visibility'] = visibility;
    }
    final pinnedNeedsLegacyOrganizer = pinned != null && !supportsPinned;
    if (pinned != null && supportsPinned) {
      updateMask.add('pinned');
      data['pinned'] = pinned;
    }
    if (state != null) {
      final normalizedState = _normalizeLegacyRowStatus(state) ?? state;
      if (_usesRowStatusStateField()) {
        updateMask.add('row_status');
        data['rowStatus'] = _rowStatusStateForUpdate(normalizedState);
      } else {
        updateMask.add('state');
        data['state'] = state;
      }
    }
    if (createTime != null && _supportsMemoCreateTimeUpdate()) {
      updateMask.add('create_time');
      data['createTime'] = createTime.toUtc().toIso8601String();
    }
    if (displayTime != null && supportsDisplayTime) {
      updateMask.add(_displayTimeUpdateMaskField());
      data['displayTime'] = displayTime.toUtc().toIso8601String();
    }
    if (updateTime != null && _supportsMemoUpdateTimeUpdate()) {
      updateMask.add('update_time');
      data['updateTime'] = updateTime.toUtc().toIso8601String();
    }
    final supportsLocation = _supportsMemoLocationField();
    final locationRequested = !identical(location, _unset);
    if (locationRequested && supportsLocation) {
      updateMask.add('location');
      data['location'] = location == null
          ? null
          : (location as MemoLocation).toJson();
    }
    if (attachmentNames != null) {
      updateMask.add('attachments');
      data['attachments'] = [
        for (final name in attachmentNames) <String, Object?>{'name': name},
      ];
    }
    final droppedUnsupportedLocation = locationRequested && !supportsLocation;
    final droppedUnsupportedDisplayTime =
        displayTime != null && !supportsDisplayTime;
    final droppedUnsupportedUpdateTime =
        updateTime != null && !_supportsMemoUpdateTimeUpdate();
    if (updateMask.isEmpty) {
      if (pinnedNeedsLegacyOrganizer) {
        return _setMemoPinnedWithLegacyOrganizer(
          memoUid: memoUid,
          pinned: pinned,
          operation: 'update_memo_pinned_legacy_organizer',
        );
      }
      if (droppedUnsupportedLocation) {
        return getMemo(memoUid: memoUid);
      }
      if (droppedUnsupportedDisplayTime) {
        return getMemo(memoUid: memoUid);
      }
      if (droppedUnsupportedUpdateTime) {
        return getMemo(memoUid: memoUid);
      }
      throw ArgumentError('updateMemo requires at least one field');
    }

    if (_serverFlavor == _ServerApiFlavor.v0_22) {
      final resolvedDisplayTime = await _resolveGrpcWebV022DisplayTime(
        memoUid: memoUid,
        updateMask: updateMask,
        displayTime: displayTime,
      );
      if (resolvedDisplayTime != null &&
          !updateMask.contains(_displayTimeUpdateMaskField())) {
        updateMask.add(_displayTimeUpdateMaskField());
        data['displayTime'] = resolvedDisplayTime.toUtc().toIso8601String();
      }
      try {
        await _updateMemoModernV022GrpcWeb(
          memoUid: memoUid,
          data: data,
          updateMask: updateMask,
        );
        final memo = await getMemo(memoUid: memoUid);
        if (!pinnedNeedsLegacyOrganizer) {
          return memo;
        }
        return _setMemoPinnedWithLegacyOrganizer(
          memoUid: memoUid,
          pinned: pinned,
          fallbackMemo: memo,
          onNotWritten: onPinnedNotWritten,
          operation: 'update_memo_pinned_legacy_organizer',
        );
      } on DioException catch (e) {
        if (!_shouldFallbackFromGrpcWebUpdateMemoV022(e)) {
          rethrow;
        }
      }
    }

    final response = await _dio.patch(
      _restPath('memos/$memoUid'),
      queryParameters: <String, Object?>{'updateMask': updateMask.join(',')},
      data: data,
    );
    final body = _expectJsonMap(response.data);
    if (onV031QueuedLocationAck != null && _confirmsQueuedLocations) {
      final confirmed =
          locationRequested &&
          supportsLocation &&
          body['name'] == 'memos/$memoUid' &&
          _matchesV031LocationAck(body, location as MemoLocation?);
      onV031QueuedLocationAck(confirmed);
      // The caller consumes the raw location verdict separately. A malformed
      // location must not prevent it from recording a valid body ACK.
      if (!confirmed) return _memoFromJson({...body}..remove('location'));
    }
    final memo = _memoFromJson(body);
    if (!pinnedNeedsLegacyOrganizer) {
      return memo;
    }
    return _setMemoPinnedWithLegacyOrganizer(
      memoUid: memoUid,
      pinned: pinned,
      fallbackMemo: memo,
      onNotWritten: onPinnedNotWritten,
      operation: 'update_memo_pinned_legacy_organizer',
    );
  }

  bool _usesRowStatusStateField() {
    return _routeAdapter.usesRowStatusMemoStateField;
  }

  String _rowStatusStateForUpdate(String state) {
    final normalized = state.trim().toUpperCase();
    if (_serverFlavor == _ServerApiFlavor.v0_22 && normalized == 'NORMAL') {
      return 'ACTIVE';
    }
    return normalized;
  }

  String _displayTimeUpdateMaskField() {
    if (_serverFlavor == _ServerApiFlavor.v0_22) {
      return 'display_ts';
    }
    return 'display_time';
  }

  bool _supportsMemoLocationField() {
    return _serverFlavor != _ServerApiFlavor.v0_22 &&
        _serverFlavor != _ServerApiFlavor.v0_21;
  }

  bool _supportsPinnedInModernMemoBody() {
    return _serverFlavor != _ServerApiFlavor.v0_22 &&
        _serverFlavor != _ServerApiFlavor.v0_23;
  }

  bool _supportsCreateMemoTimestampFieldsInModernBody() {
    if (_shouldAvoidCreateMemoTimestampFieldsInModernBodyForCompatibility()) {
      return false;
    }
    return _supportsModernCreateMemoBodyFields(
      minimum: const _ServerVersion(0, 26, 0),
    );
  }

  bool _shouldAvoidCreateMemoTimestampFieldsInModernBodyForCompatibility() {
    final version = _serverVersion;
    if (version == null) {
      return false;
    }
    return version.major == 0 && version.minor == 26;
  }

  bool _supportsDisplayTimeInModernMemoBody() {
    return !_isMemos028OrNewer();
  }

  bool _supportsCreateMemoRelationsInModernBody() {
    return _supportsModernCreateMemoBodyFields(
      minimum: const _ServerVersion(0, 26, 0),
    );
  }

  bool _supportsMemoCreateTimeUpdate() {
    return _supportsModernCreateMemoBodyFields(
      minimum: const _ServerVersion(0, 26, 0),
    );
  }

  bool _supportsMemoUpdateTimeUpdate() {
    if (_serverFlavor == _ServerApiFlavor.v0_24) {
      return true;
    }
    if (_serverFlavor != _ServerApiFlavor.v0_25Plus) {
      return false;
    }
    final version = _serverVersion;
    if (version == null) {
      return true;
    }
    if (version.major > 0) {
      return true;
    }
    return version >= const _ServerVersion(0, 25, 0);
  }

  bool _supportsDisplayTimeUpdate() {
    return !_isMemos028OrNewer();
  }

  String? _createMemoAttachmentFieldName() {
    return switch (_serverFlavor) {
      _ServerApiFlavor.v0_23 || _ServerApiFlavor.v0_24 => 'resources',
      _ServerApiFlavor.v0_25Plus => 'attachments',
      _ => null,
    };
  }

  bool _supportsModernCreateMemoBodyFields({required _ServerVersion minimum}) {
    final version = _serverVersion;
    if (version == null) {
      return false;
    }
    if (version.major > 0) {
      return true;
    }
    return version >= minimum;
  }

  bool _isMemos028OrNewer() {
    final version = _serverVersion;
    if (version == null) return false;
    if (version.major > 0) return true;
    return version.major == 0 && version.minor >= 28;
  }

  /// With a [fallbackMemo], the write that produced it already succeeded
  /// and a pin that cannot be written does not undo it: the memo is returned
  /// with the requested pin all the same. [onNotWritten] is told when that
  /// pin is not what the server holds.
  Future<Memo> _setMemoPinnedWithLegacyOrganizer({
    required String memoUid,
    required bool pinned,
    Memo? fallbackMemo,
    void Function(Object error)? onNotWritten,
    required String operation,
  }) async {
    if (memoUid.trim().isEmpty) {
      final error = ArgumentError(
        'setMemoPinnedWithLegacyOrganizer requires memoUid',
      );
      if (fallbackMemo != null) {
        onNotWritten?.call(error);
        return _copyMemoWithPinned(fallbackMemo, pinned);
      }
      throw error;
    }
    if (!_ensureLegacyMemoEndpointAllowed(
      'api/v1/memo/$memoUid/organizer',
      operation: operation,
    )) {
      final error = StateError(
        'Legacy memo organizer endpoint is disabled for ${_serverFlavor.name}',
      );
      if (fallbackMemo != null) {
        onNotWritten?.call(error);
        return _copyMemoWithPinned(fallbackMemo, pinned);
      }
      throw error;
    }
    try {
      final response = await _dio.post(
        'api/v1/memo/$memoUid/organizer',
        data: <String, Object?>{'pinned': pinned},
      );
      return _memoFromLegacy(_expectJsonMap(response.data));
    } catch (error) {
      if (fallbackMemo != null) {
        onNotWritten?.call(error);
        return _copyMemoWithPinned(fallbackMemo, pinned);
      }
      rethrow;
    }
  }

  Future<DateTime?> _resolveGrpcWebV022DisplayTime({
    required String memoUid,
    required List<String> updateMask,
    required DateTime? displayTime,
  }) async {
    if (displayTime != null) {
      return displayTime;
    }
    if (_serverFlavor != _ServerApiFlavor.v0_22) {
      return null;
    }
    final needsPrimaryUpdate =
        updateMask.contains('content') ||
        updateMask.contains('visibility') ||
        updateMask.contains('row_status');
    if (!needsPrimaryUpdate) {
      return null;
    }
    try {
      final memo = await getMemo(memoUid: memoUid);
      return memo.displayTime ?? memo.createTime;
    } catch (_) {
      return null;
    }
  }

  Future<void> _updateMemoModernV022GrpcWeb({
    required String memoUid,
    required Map<String, Object?> data,
    required List<String> updateMask,
  }) async {
    final requestMessage = _encodeGrpcWebV022UpdateMemoRequest(
      memoUid: memoUid,
      data: data,
      updateMask: updateMask,
    );
    final response = await _dio.post(
      _kGrpcWebUpdateMemoPath,
      data: _wrapGrpcWebDataFrame(requestMessage),
      options: Options(
        responseType: ResponseType.bytes,
        headers: <String, Object?>{
          'Content-Type': _kGrpcWebContentType,
          'Accept': _kGrpcWebContentType,
          'X-Grpc-Web': '1',
          'X-User-Agent': 'grpc-web-dart',
          'grpc-accept-encoding': 'identity',
          'accept-encoding': 'identity',
        },
      ),
    );

    final responseBytes = _asUint8List(response.data);
    final decoded = _parseGrpcWebResponse(responseBytes);
    final trailerStatus =
        int.tryParse(decoded.trailers['grpc-status'] ?? '') ?? 0;
    if (trailerStatus != 0) {
      throw DioException.badResponse(
        statusCode: _grpcStatusToHttpStatus(trailerStatus),
        requestOptions: response.requestOptions,
        response: Response<dynamic>(
          requestOptions: response.requestOptions,
          statusCode: _grpcStatusToHttpStatus(trailerStatus),
          data:
              decoded.trailers['grpc-message'] ?? 'grpc-web update memo failed',
        ),
      );
    }
  }

  bool _shouldFallbackFromGrpcWebUpdateMemoV022(DioException error) {
    final status = error.response?.statusCode ?? 0;
    if (status == 404 || status == 405 || status == 501) {
      return true;
    }
    final message = [
      error.message ?? '',
      error.error?.toString() ?? '',
      error.response?.data?.toString() ?? '',
    ].join(' | ').toLowerCase();
    return message.contains('unimplemented') ||
        message.contains('not found') ||
        message.contains('unsupported media type');
  }

  Uint8List _encodeGrpcWebV022UpdateMemoRequest({
    required String memoUid,
    required Map<String, Object?> data,
    required List<String> updateMask,
  }) {
    final memoBuffer = BytesBuilder();
    _writeProtoStringField(memoBuffer, 1, 'memos/$memoUid');

    final rowStatus = (data['rowStatus'] ?? '').toString().trim().toUpperCase();
    final rowStatusValue = switch (rowStatus) {
      'ACTIVE' => 1,
      'ARCHIVED' => 2,
      _ => null,
    };
    if (rowStatusValue != null) {
      _writeProtoVarintField(memoBuffer, 3, rowStatusValue);
    }

    final displayTime = _parseOptionalGrpcWebUpdateTime(data['displayTime']);
    if (displayTime != null) {
      final timestampBuffer = BytesBuilder();
      _writeProtoVarintField(
        timestampBuffer,
        1,
        displayTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      );
      _writeProtoMessageField(memoBuffer, 7, timestampBuffer.toBytes());
    }

    final content = data['content'] as String?;
    if (content != null) {
      _writeProtoStringField(memoBuffer, 8, content);
    }

    final visibility = (data['visibility'] ?? '')
        .toString()
        .trim()
        .toUpperCase();
    final visibilityValue = switch (visibility) {
      'PRIVATE' => 1,
      'PROTECTED' => 2,
      'PUBLIC' => 3,
      _ => null,
    };
    if (visibilityValue != null) {
      _writeProtoVarintField(memoBuffer, 10, visibilityValue);
    }

    final requestBuffer = BytesBuilder();
    _writeProtoMessageField(requestBuffer, 1, memoBuffer.toBytes());

    final fieldMaskBuffer = BytesBuilder();
    for (final path in updateMask) {
      _writeProtoStringField(fieldMaskBuffer, 1, path);
    }
    _writeProtoMessageField(requestBuffer, 2, fieldMaskBuffer.toBytes());
    return requestBuffer.toBytes();
  }

  DateTime? _parseOptionalGrpcWebUpdateTime(Object? raw) {
    if (raw is DateTime) {
      return raw.toUtc();
    }
    if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return null;
      final parsed = DateTime.tryParse(trimmed);
      if (parsed == null) return null;
      return parsed.isUtc ? parsed : parsed.toUtc();
    }
    return null;
  }

  void _writeProtoStringField(
    BytesBuilder buffer,
    int fieldNumber,
    String value,
  ) {
    final bytes = utf8.encode(value);
    _writeProtoTag(buffer, fieldNumber, 2);
    _writeProtoVarint(buffer, bytes.length);
    buffer.add(bytes);
  }

  void _writeProtoVarintField(BytesBuilder buffer, int fieldNumber, int value) {
    _writeProtoTag(buffer, fieldNumber, 0);
    _writeProtoVarint(buffer, value);
  }

  void _writeProtoMessageField(
    BytesBuilder buffer,
    int fieldNumber,
    Uint8List value,
  ) {
    _writeProtoTag(buffer, fieldNumber, 2);
    _writeProtoVarint(buffer, value.length);
    buffer.add(value);
  }

  void _writeProtoTag(BytesBuilder buffer, int fieldNumber, int wireType) {
    _writeProtoVarint(buffer, (fieldNumber << 3) | wireType);
  }

  void _writeProtoVarint(BytesBuilder buffer, int value) {
    var current = value;
    while (current >= 0x80) {
      buffer.addByte((current & 0x7F) | 0x80);
      current >>= 7;
    }
    buffer.addByte(current);
  }

  Uint8List _wrapGrpcWebDataFrame(Uint8List message) {
    final buffer = BytesBuilder();
    buffer.addByte(0x00);
    buffer.add(_uint32BigEndian(message.length));
    buffer.add(message);
    return buffer.toBytes();
  }

  Uint8List _uint32BigEndian(int value) {
    return Uint8List.fromList(<int>[
      (value >> 24) & 0xFF,
      (value >> 16) & 0xFF,
      (value >> 8) & 0xFF,
      value & 0xFF,
    ]);
  }

  Uint8List _asUint8List(dynamic data) {
    if (data is Uint8List) return data;
    if (data is List<int>) return Uint8List.fromList(data);
    if (data is List) return Uint8List.fromList(data.cast<int>());
    throw const FormatException('Expected binary grpc-web response');
  }

  _GrpcWebDecoded _parseGrpcWebResponse(Uint8List bytes) {
    final message = BytesBuilder();
    final trailers = <String, String>{};
    var offset = 0;
    while (offset + 5 <= bytes.length) {
      final flag = bytes[offset];
      final length =
          (bytes[offset + 1] << 24) |
          (bytes[offset + 2] << 16) |
          (bytes[offset + 3] << 8) |
          bytes[offset + 4];
      offset += 5;
      if (offset + length > bytes.length) {
        throw const FormatException('Invalid grpc-web frame length');
      }
      final frame = Uint8List.sublistView(bytes, offset, offset + length);
      offset += length;
      if ((flag & 0x80) != 0) {
        final text = utf8.decode(frame, allowMalformed: true);
        for (final line in text.split('\r\n')) {
          if (line.isEmpty) continue;
          final separator = line.indexOf(':');
          if (separator <= 0) continue;
          trailers[line.substring(0, separator).trim().toLowerCase()] = line
              .substring(separator + 1)
              .trim();
        }
      } else {
        message.add(frame);
      }
    }
    return _GrpcWebDecoded(messageBytes: message.toBytes(), trailers: trailers);
  }

  int _grpcStatusToHttpStatus(int grpcStatus) {
    return switch (grpcStatus) {
      3 => 400,
      16 => 401,
      7 => 403,
      5 => 404,
      14 => 503,
      _ => 500,
    };
  }

  String? _mergeLegacyRowStatusFilter({
    required String? filter,
    required String? state,
  }) {
    final normalizedState = _normalizeLegacyRowStatus(state);
    final normalizedFilter = (filter ?? '').trim();
    if (normalizedState == null || normalizedState.isEmpty) {
      return normalizedFilter.isEmpty ? null : normalizedFilter;
    }

    if (RegExp(r'\brow_status\b').hasMatch(normalizedFilter)) {
      return normalizedFilter;
    }

    final rowStatusClause =
        'row_status == "${_escapeLegacyFilterString(normalizedState)}"';
    if (normalizedFilter.isEmpty) {
      return rowStatusClause;
    }
    return '($normalizedFilter) && ($rowStatusClause)';
  }

  /// Removes the memo a login probe created moments ago on a calendar-family
  /// server. Only an id with [kMemoApiProbeMemoIdPrefix] is accepted, which
  /// no memo of the app's library has: a probe never deletes a user's memo.
  /// Other families delete through [deleteMemo].
  Future<void> deleteProbeMemo({required String memoUid}) async {
    final normalized = _normalizeMemoUid(memoUid);
    if (!_usesCalendarRest ||
        !normalized.startsWith(kMemoApiProbeMemoIdPrefix)) {
      throw UnsupportedError(
        'Only a calendar login probe memo can be removed.',
      );
    }
    await _ensureServerHints();
    await _deleteMemoModern(memoUid: normalized, force: false);
  }

  Future<void> deleteMemo({required String memoUid, bool force = false}) async {
    await _ensureServerHints();
    final normalized = _normalizeMemoUid(memoUid);
    if (_useLegacyMemos) {
      if (!_ensureLegacyMemoEndpointAllowed(
        'api/v1/memo',
        operation: 'delete_memo_force_legacy',
      )) {
        throw StateError(
          'Legacy memo endpoint is disabled for ${_serverFlavor.name}',
        );
      }
      await _deleteMemoLegacy(memoUid: normalized, force: force);
      return;
    }
    await _deleteMemoModern(memoUid: normalized, force: force);
  }

  Future<void> _deleteMemoModern({
    required String memoUid,
    required bool force,
  }) async {
    await _dio.delete(
      _restPath('memos/$memoUid'),
      queryParameters: <String, Object?>{if (force) 'force': true},
    );
  }

  Future<void> _deleteMemoLegacy({
    required String memoUid,
    required bool force,
  }) async {
    if (!_ensureLegacyMemoEndpointAllowed(
      'api/v1/memo',
      operation: 'delete_memo_legacy',
    )) {
      throw StateError(
        'Legacy memo endpoint is disabled for ${_serverFlavor.name}',
      );
    }

    await _dio.delete('api/v1/memo/$memoUid');
  }

  Future<void> setMemoRelations({
    required String memoUid,
    required List<Map<String, dynamic>> relations,
  }) async {
    _ensureWriteEnabled(MemosPilotWrite.relations);
    if (_useLegacyMemos) {
      return;
    }
    await _setMemoRelationsModern(memoUid, relations);
  }

  Future<void> _setMemoRelationsModern(
    String memoUid,
    List<Map<String, dynamic>> relations,
  ) async {
    await _dio.patch(
      _restPath('memos/$memoUid/relations'),
      data: <String, Object?>{
        'name': 'memos/$memoUid',
        'relations': _relationWritesAcceptOnlyReferences
            ? [
                for (final relation in relations)
                  if (relation['type'] != 'COMMENT') relation,
              ]
            : relations,
      },
    );
  }

  /// 0.31 and later refuse a whole relation write that carries a COMMENT
  /// entry (26.11.2+ cannot even parse one); 0.30 and earlier skip such an
  /// entry themselves. A comment's link to its parent is never client-set.
  bool get _relationWritesAcceptOnlyReferences =>
      _usesCalendarRest || _effectiveApiFamily == MemoApiVersion.v031;

  Future<(List<MemoRelation> relations, String nextPageToken)>
  listMemoRelations({
    required String memoUid,
    int pageSize = 50,
    String? pageToken,
  }) async {
    try {
      final response = await _dio.get(
        _restPath('memos/$memoUid/relations'),
        queryParameters: <String, Object?>{
          if (pageSize > 0) 'pageSize': pageSize,
          if (!_usesCalendarRest && pageSize > 0) 'page_size': pageSize,
          if (pageToken != null && pageToken.trim().isNotEmpty)
            'pageToken': pageToken,
          if (!_usesCalendarRest &&
              pageToken != null &&
              pageToken.trim().isNotEmpty)
            'page_token': pageToken,
        },
      );
      final body = _expectJsonMap(response.data);
      final list = body['relations'];
      final relations = <MemoRelation>[];
      if (list is List) {
        for (final item in list) {
          if (item is Map) {
            relations.add(MemoRelation.fromJson(item.cast<String, dynamic>()));
          }
        }
      }
      final nextToken = _readStringField(
        body,
        'nextPageToken',
        'next_page_token',
      );
      return (relations, nextToken);
    } on DioException catch (e) {
      final status = e.response?.statusCode ?? 0;
      if (status == 404) {
        return (const <MemoRelation>[], '');
      }
      rethrow;
    }
  }

  Future<({List<Memo> memos, String nextPageToken, int totalSize})>
  listMemoComments({
    required String memoUid,
    int pageSize = 30,
    String? pageToken,
    String? orderBy,
  }) async {
    if (_useLegacyMemos) {
      return _listMemoCommentsLegacyV2(memoUid: memoUid);
    }
    if (_commentsAreMemosWithParent) {
      return _listMemoCommentsByParent(
        memoUid: memoUid,
        pageSize: pageSize,
        pageToken: pageToken,
        orderBy: orderBy,
      );
    }
    try {
      return await _listMemoCommentsModern(
        memoUid: memoUid,
        pageSize: pageSize,
        pageToken: pageToken,
        orderBy: orderBy,
      );
    } on DioException catch (error, stackTrace) {
      if (!_usesCalendarRest || error.response?.statusCode != 404) rethrow;
      // 404 is a memo that is gone, or a server upgraded to 26.11.2+ since
      // this route was resolved, which has no comment endpoints any more.
      // Reading through the parent filter tells them apart: a server that
      // still has the endpoints refuses that filter.
      try {
        return await _listMemoCommentsByParent(
          memoUid: memoUid,
          pageSize: pageSize,
          pageToken: pageToken,
          orderBy: orderBy,
        );
      } on DioException {
        Error.throwWithStackTrace(error, stackTrace);
      }
    }
  }

  Future<({List<Memo> memos, String nextPageToken, int totalSize})>
  _listMemoCommentsModern({
    required String memoUid,
    required int pageSize,
    String? pageToken,
    String? orderBy,
  }) async {
    final hasToken = pageToken != null && pageToken.trim().isNotEmpty;
    final hasOrder = orderBy != null && orderBy.trim().isNotEmpty;
    final response = await _dio.get(
      _restPath('memos/$memoUid/comments'),
      queryParameters: <String, Object?>{
        if (pageSize > 0) 'pageSize': pageSize,
        if (!_usesCalendarRest && pageSize > 0) 'page_size': pageSize,
        if (hasToken) 'pageToken': pageToken,
        if (!_usesCalendarRest && hasToken) 'page_token': pageToken,
        if (hasOrder) 'orderBy': orderBy.trim(),
        if (!_usesCalendarRest && hasOrder) 'order_by': orderBy.trim(),
      },
    );
    return _decodeMemoCommentPage(
      _expectJsonMap(response.data),
      // 26.10 renamed the response field from `memos` to `comments`.
      _usesCalendarRest ? 'comments' : 'memos',
    );
  }

  /// 26.11.2 and later have no comment endpoints: a comment is a memo whose
  /// `parent` names the memo it comments on.
  bool get _commentsAreMemosWithParent =>
      _usesCalendarRest && _routeAdapter.hasCommentEndpoints == false;

  Future<({List<Memo> memos, String nextPageToken, int totalSize})>
  _listMemoCommentsByParent({
    required String memoUid,
    required int pageSize,
    String? pageToken,
    String? orderBy,
  }) async {
    final hasToken = pageToken != null && pageToken.trim().isNotEmpty;
    final order = _compatibleMemoListOrderBy(orderBy);
    final response = await _dio.get(
      _restPath('memos'),
      queryParameters: <String, Object?>{
        if (pageSize > 0) 'pageSize': pageSize,
        if (hasToken) 'pageToken': pageToken,
        // A CEL string literal takes the same escapes as a JSON string.
        'filter': 'parent == ${jsonEncode('memos/$memoUid')}',
        if (order != null && order.isNotEmpty) 'orderBy': order,
      },
    );
    return _decodeMemoCommentPage(_expectJsonMap(response.data), 'memos');
  }

  ({List<Memo> memos, String nextPageToken, int totalSize})
  _decodeMemoCommentPage(Map<String, dynamic> body, String listKey) {
    final list = body[listKey];
    final memos = <Memo>[];
    if (list is List) {
      for (final item in list) {
        if (item is Map) {
          memos.add(_memoFromJson(item.cast<String, dynamic>()));
        }
      }
    }
    final nextToken = _readStringField(
      body,
      'nextPageToken',
      'next_page_token',
    );
    var totalSize = 0;
    final totalRaw = body['totalSize'] ?? body['total_size'];
    if (totalRaw is num) {
      totalSize = totalRaw.toInt();
    } else if (totalRaw is String) {
      totalSize = int.tryParse(totalRaw) ?? memos.length;
    } else {
      totalSize = memos.length;
    }
    return (memos: memos, nextPageToken: nextToken, totalSize: totalSize);
  }

  Future<({List<Memo> memos, String nextPageToken, int totalSize})>
  _listMemoCommentsLegacyV2({required String memoUid}) async {
    final response = await _dio.get('api/v2/memos/$memoUid/comments');
    final body = _expectJsonMap(response.data);
    final list = body['memos'];
    final memos = <Memo>[];
    if (list is List) {
      for (final item in list) {
        if (item is Map) {
          memos.add(_memoFromJson(item.cast<String, dynamic>()));
        }
      }
    }
    return (memos: memos, nextPageToken: '', totalSize: memos.length);
  }

  Future<({List<Reaction> reactions, String nextPageToken, int totalSize})>
  listMemoReactions({
    required String memoUid,
    int pageSize = 50,
    String? pageToken,
  }) async {
    if (_useLegacyMemos) {
      return _listMemoReactionsLegacyV2(memoUid: memoUid);
    }
    return _listMemoReactionsModern(
      memoUid: memoUid,
      pageSize: pageSize,
      pageToken: pageToken,
    );
  }

  Future<({List<Reaction> reactions, String nextPageToken, int totalSize})>
  _listMemoReactionsModern({
    required String memoUid,
    required int pageSize,
    String? pageToken,
  }) async {
    final response = await _dio.get(
      _restPath('memos/$memoUid/reactions'),
      // 26.11.3 refuses a field named in both spellings (400 `duplicate
      // field`): the calendar releases are asked in one.
      queryParameters: <String, Object?>{
        if (pageSize > 0) 'pageSize': pageSize,
        if (pageSize > 0 && !_usesCalendarRest) 'page_size': pageSize,
        if (pageToken != null && pageToken.trim().isNotEmpty)
          'pageToken': pageToken,
        if (pageToken != null &&
            pageToken.trim().isNotEmpty &&
            !_usesCalendarRest)
          'page_token': pageToken,
      },
    );
    final body = _expectJsonMap(response.data);
    final list = body['reactions'];
    final reactions = <Reaction>[];
    if (list is List) {
      for (final item in list) {
        if (item is Map) {
          reactions.add(Reaction.fromJson(item.cast<String, dynamic>()));
        }
      }
    }
    final nextToken = _readStringField(
      body,
      'nextPageToken',
      'next_page_token',
    );
    var totalSize = 0;
    final totalRaw = body['totalSize'] ?? body['total_size'];
    if (totalRaw is num) {
      totalSize = totalRaw.toInt();
    } else if (totalRaw is String) {
      totalSize = int.tryParse(totalRaw) ?? reactions.length;
    } else {
      totalSize = reactions.length;
    }
    return (
      reactions: reactions,
      nextPageToken: nextToken,
      totalSize: totalSize,
    );
  }

  Future<({List<Reaction> reactions, String nextPageToken, int totalSize})>
  _listMemoReactionsLegacyV2({required String memoUid}) async {
    final response = await _dio.get('api/v2/memos/$memoUid/reactions');
    final body = _expectJsonMap(response.data);
    final list = body['reactions'];
    final reactions = <Reaction>[];
    if (list is List) {
      for (final item in list) {
        if (item is Map) {
          reactions.add(Reaction.fromJson(item.cast<String, dynamic>()));
        }
      }
    }
    return (
      reactions: reactions,
      nextPageToken: '',
      totalSize: reactions.length,
    );
  }

  Future<Reaction> upsertMemoReaction({
    required String memoUid,
    required String reactionType,
  }) async {
    _ensureWriteEnabled(MemosPilotWrite.reactions);
    if (_useLegacyMemos) {
      return _upsertMemoReactionLegacyV2(
        memoUid: memoUid,
        reactionType: reactionType,
      );
    }
    return _upsertMemoReactionModern(
      memoUid: memoUid,
      reactionType: reactionType,
    );
  }

  Future<Reaction> _upsertMemoReactionModern({
    required String memoUid,
    required String reactionType,
  }) async {
    final name = 'memos/$memoUid';
    final response = await _dio.post(
      _restPath('memos/$memoUid/reactions'),
      // 26.x: UpsertMemoReactionRequest{parent, reaction}; a Reaction has no
      // content id there (nor in v0.31, whose gateway drops it).
      data: _usesCalendarRest
          ? <String, Object?>{
              'parent': name,
              'reaction': <String, Object?>{'reactionType': reactionType},
            }
          : <String, Object?>{
              'name': name,
              'reaction': <String, Object?>{
                'contentId': name,
                'reactionType': reactionType,
              },
            },
    );
    return Reaction.fromJson(_expectJsonMap(response.data));
  }

  Future<Reaction> _upsertMemoReactionLegacyV2({
    required String memoUid,
    required String reactionType,
  }) async {
    final normalizedType = _normalizeLegacyReactionType(reactionType);
    final response = await _dio.post(
      'api/v2/memos/$memoUid/reactions',
      queryParameters: <String, Object?>{
        'reaction.contentId': 'memos/$memoUid',
        'reaction.reactionType': normalizedType,
      },
    );
    final body = _expectJsonMap(response.data);
    final reactionJson = body['reaction'];
    if (reactionJson is Map) {
      return Reaction.fromJson(reactionJson.cast<String, dynamic>());
    }
    return Reaction.fromJson(body);
  }

  Future<void> deleteMemoReaction({required Reaction reaction}) async {
    _ensureWriteEnabled(MemosPilotWrite.reactions);
    final rawName = reaction.name.trim();
    final contentId = reaction.contentId.trim();
    final parsedId = _parseReactionIdFromName(rawName);
    final legacyId = reaction.legacyId ?? parsedId;
    final normalizedName = _normalizeReactionName(rawName, contentId, parsedId);

    if (_useLegacyMemos) {
      if (legacyId == null || legacyId <= 0) {
        throw ArgumentError('deleteMemoReaction requires legacy id');
      }
      await _deleteMemoReactionLegacyV2(reactionId: legacyId);
      return;
    }

    if (normalizedName != null && normalizedName.isNotEmpty) {
      await _deleteMemoReactionModern(name: normalizedName);
      return;
    }

    // There is no `reactions/{id}` route outside `/api/v1`.
    if (!_usesCalendarRest && legacyId != null && legacyId > 0) {
      await _deleteMemoReactionLegacyV1(reactionId: legacyId);
      return;
    }

    throw ArgumentError(
      'deleteMemoReaction requires reaction name or legacy id',
    );
  }

  int? _parseReactionIdFromName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    final parts = trimmed.split('/');
    if (parts.isEmpty) return null;
    final last = parts.last.trim();
    if (last.isEmpty) return null;
    return int.tryParse(last);
  }

  String? _normalizeReactionName(String name, String contentId, int? parsedId) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('memos/')) {
      final segments = trimmed.split('/');
      if (segments.length >= 4) {
        return trimmed;
      }
    }
    final reactionId = parsedId ?? _parseReactionIdFromName(trimmed);
    if (reactionId == null) return trimmed;
    if (contentId.startsWith('memos/')) {
      return '$contentId/reactions/$reactionId';
    }
    return trimmed;
  }

  Future<void> _deleteMemoReactionModern({required String name}) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('deleteMemoReaction requires name');
    }
    final path =
        (trimmed.startsWith('memos/') || trimmed.startsWith('reactions/'))
        ? _restPath(trimmed)
        : _restPath('memos/$trimmed');
    await _dio.delete(path);
  }

  Future<void> _deleteMemoReactionLegacyV1({required int reactionId}) async {
    if (reactionId <= 0) {
      throw ArgumentError('deleteMemoReaction requires legacy id');
    }
    await _dio.delete('api/v1/reactions/$reactionId');
  }

  Future<void> _deleteMemoReactionLegacyV2({required int reactionId}) async {
    if (reactionId <= 0) {
      throw ArgumentError('deleteMemoReaction requires legacy id');
    }
    await _dio.delete('api/v2/reactions/$reactionId');
  }

  /// [visibility] left out is PUBLIC where the server has comment endpoints,
  /// as it always was. Where a comment is a memo with a parent it is left to
  /// the server, which then stores a private one.
  Future<Memo> createMemoComment({
    required String memoUid,
    required String content,
    String? visibility,
  }) async {
    _ensureWriteEnabled(MemosPilotWrite.comments);
    return _commentWrite(
      'memos/$memoUid',
      newComment: true,
      () => _createMemoComment(
        memoUid: memoUid,
        content: content,
        visibility: visibility,
      ),
    );
  }

  /// Whether the app offers changing and deleting a comment: 0.31 and the
  /// calendar releases. A comment is a memo of its own there, changed with
  /// `UpdateMemo` and removed with `DeleteMemo` by its author or an
  /// instance admin. Older releases keep what the app always offered them:
  /// comments are read and added.
  bool get editsMemoComments =>
      !_useLegacyMemos && _effectiveApiFamily?.usesGuardedTextWrites == true;

  /// Changes the text of the comment [commentUid] and nothing else
  /// (`update_mask=content`): its visibility and its parent stay as the
  /// server has them.
  Future<Memo> updateMemoComment({
    required String commentUid,
    required String content,
  }) async {
    _ensureWriteEnabled(MemosPilotWrite.comments);
    _ensureEditsMemoComments();
    final uid = _normalizeMemoUid(commentUid);
    return _commentWrite('memos/$uid', () async {
      final response = await _dio.patch(
        _restPath('memos/$uid'),
        queryParameters: const <String, Object?>{'updateMask': 'content'},
        data: <String, Object?>{'name': 'memos/$uid', 'content': content},
      );
      return _memoFromJson(_expectJsonMap(response.data));
    });
  }

  /// Deletes the comment [commentUid]. From 26.10 the server deletes the
  /// replies under it with it (upstream-facts §2); 0.31 deletes it alone.
  Future<void> deleteMemoComment({required String commentUid}) async {
    _ensureWriteEnabled(MemosPilotWrite.comments);
    _ensureEditsMemoComments();
    final uid = _normalizeMemoUid(commentUid);
    await _commentWrite(
      'memos/$uid',
      () => _deleteMemoModern(memoUid: uid, force: false),
    );
  }

  void _ensureEditsMemoComments() {
    if (!editsMemoComments) {
      throw UnsupportedError(
        'Comments are not changed or deleted on Memos '
        '$effectiveServerVersion servers.',
      );
    }
  }

  /// Runs a comment write; a 403 becomes [MemoCommentWriteDeniedException].
  Future<T> _commentWrite<T>(
    String memo,
    Future<T> Function() write, {
    bool newComment = false,
  }) async {
    try {
      return await write();
    } on DioException catch (error, stackTrace) {
      if (error.response?.statusCode != 403) rethrow;
      Error.throwWithStackTrace(
        MemoCommentWriteDeniedException(memo: memo, newComment: newComment),
        stackTrace,
      );
    }
  }

  Future<Memo> _createMemoComment({
    required String memoUid,
    required String content,
    String? visibility,
  }) async {
    if (_useLegacyMemos) {
      return _createMemoCommentLegacyV2(
        memoUid: memoUid,
        content: content,
        visibility: visibility ?? 'PUBLIC',
      );
    }
    final space = await _spaceOfSpaceComment(memoUid, visibility);
    if (_commentsAreMemosWithParent) {
      return _createMemoCommentAsMemo(
        memoUid: memoUid,
        content: content,
        visibility: visibility,
        space: space,
      );
    }
    return _createMemoCommentModern(
      memoUid: memoUid,
      content: content,
      visibility: visibility ?? 'PUBLIC',
      space: space,
    );
  }

  /// The Space a comment of [visibility] on the memo [memoUid] goes to, or
  /// null when it names none. The releases with Spaces (0.31 and the
  /// calendar releases) refuse a SPACE memo without a Space (`SPACE
  /// visibility requires a space`, `prepareMemoCreate` at v0.31.0, 26.11.1
  /// and 26.11.3), so a SPACE comment carries the Space of its memo, read
  /// from the server. Older releases have no Spaces and are left as they were.
  Future<String?> _spaceOfSpaceComment(
    String memoUid,
    String? visibility,
  ) async {
    if (!supportsSpaces || visibility?.trim().toUpperCase() != 'SPACE') {
      return null;
    }
    return (await _getMemoModern(memoUid)).space;
  }

  /// 26.11.2 and later: `CreateMemo` with a `parent`. A server older than
  /// this client was told ignores the parent and would keep the text as a
  /// top-level memo, with the visibility meant for the comment. So nothing
  /// is created before the server has shown that it knows a memo's parent,
  /// and a memo that still comes back without it is deleted again.
  Future<Memo> _createMemoCommentAsMemo({
    required String memoUid,
    required String content,
    required String? visibility,
    String? space,
  }) async {
    final parent = 'memos/$memoUid';
    try {
      // Only a server that stores comments as memos accepts this filter.
      await _listMemoCommentsByParent(memoUid: memoUid, pageSize: 1);
    } on DioException catch (error) {
      if (error.response?.statusCode != 400) rethrow;
      throw MemoCommentNotRecordedException(parent: parent);
    }
    final response = await _dio.post(
      _restPath('memos'),
      data: <String, Object?>{
        'content': content,
        'visibility': ?visibility,
        'space': ?space,
        'parent': parent,
      },
    );
    final comment = _memoFromJson(_expectJsonMap(response.data));
    if (comment.parent == parent) return comment;

    String? stray = comment.name;
    if (comment.uid.isNotEmpty && comment.name == 'memos/${comment.uid}') {
      try {
        await _deleteMemoModern(memoUid: comment.uid, force: false);
        stray = null;
      } on DioException {
        // Reported to the caller, which can try again.
      }
    }
    throw MemoCommentNotRecordedException(parent: parent, strayMemo: stray);
  }

  Future<Memo> _createMemoCommentModern({
    required String memoUid,
    required String content,
    required String visibility,
    String? space,
  }) async {
    final response = await _dio.post(
      _restPath('memos/$memoUid/comments'),
      data: <String, Object?>{
        'content': content,
        'visibility': visibility,
        'space': ?space,
      },
    );
    return _memoFromJson(_expectJsonMap(response.data));
  }

  Future<Memo> _createMemoCommentLegacyV2({
    required String memoUid,
    required String content,
    required String visibility,
  }) async {
    final response = await _dio.post(
      'api/v2/memos/$memoUid/comments',
      queryParameters: <String, Object?>{
        'comment.content': content,
        'comment.visibility': visibility,
      },
    );
    final body = _expectJsonMap(response.data);
    final memoJson = body['memo'];
    if (memoJson is Map) {
      return _memoFromJson(memoJson.cast<String, dynamic>());
    }
    return _memoFromJson(body);
  }

  Future<(List<Memo> memos, String nextPageToken)> _listMemosLegacy({
    required int pageSize,
    String? pageToken,
    String? state,
    String? filter,
  }) async {
    if (!_ensureLegacyMemoEndpointAllowed(
      'api/v1/memo',
      operation: 'list_memos_legacy',
    )) {
      throw StateError(
        'Legacy memo endpoint is blocked for server flavor ${_serverFlavor.name}',
      );
    }
    final normalizedToken = (pageToken ?? '').trim();
    final offset = int.tryParse(normalizedToken) ?? 0;
    final limit = pageSize > 0 ? pageSize : 0;
    final rowStatus = _normalizeLegacyRowStatus(state);
    final creatorId = _tryParseLegacyCreatorId(filter);
    final response = await _dio.get(
      'api/v1/memo',
      queryParameters: <String, Object?>{
        if (rowStatus != null) 'rowStatus': rowStatus,
        if (creatorId != null) 'creatorId': creatorId,
        if (limit > 0) 'limit': limit,
        if (offset > 0) 'offset': offset,
      },
    );

    final list = _readListPayload(response.data);
    final memos = <Memo>[];
    for (final item in list) {
      if (item is Map) {
        memos.add(_memoFromLegacy(item.cast<String, dynamic>()));
      }
    }
    if (limit <= 0) {
      return (memos, '');
    }
    if (memos.isEmpty) {
      return (memos, '');
    }
    final nextOffset = offset + memos.length;
    return (memos, nextOffset.toString());
  }

  Future<List<Memo>> searchMemosLegacyV2({
    required String searchQuery,
    int? creatorId,
    String? state,
    String? tag,
    int? startTimeSec,
    int? endTimeSecExclusive,
    int limit = 10,
  }) async {
    await _ensureServerHints();
    final filter = _buildLegacyV2SearchFilter(
      searchQuery: searchQuery,
      creatorId: creatorId,
      state: state,
      tag: tag,
      startTimeSec: startTimeSec,
      endTimeSecExclusive: endTimeSecExclusive,
      limit: limit,
    );
    if (filter == null) {
      return const <Memo>[];
    }

    final response = await _dio.get(
      'api/v2/memos:search',
      queryParameters: <String, Object?>{'filter': filter},
    );
    final body = _expectJsonMap(response.data);
    final list = body['memos'];
    final memos = <Memo>[];
    if (list is List) {
      for (final item in list) {
        if (item is Map) {
          memos.add(_memoFromJson(item.cast<String, dynamic>()));
        }
      }
    }
    return memos;
  }

  Future<Memo> _createMemoLegacy({
    required String memoId,
    required String content,
    required String visibility,
    required bool pinned,
  }) async {
    if (!_ensureLegacyMemoEndpointAllowed(
      'api/v1/memo',
      operation: 'create_memo_legacy',
    )) {
      throw StateError(
        'Legacy memo endpoint is blocked for server flavor ${_serverFlavor.name}',
      );
    }
    final _ = memoId;
    final response = await _dio.post(
      'api/v1/memo',
      data: <String, Object?>{'content': content, 'visibility': visibility},
    );
    var memo = _memoFromLegacy(_expectJsonMap(response.data));
    if (!pinned) return memo;

    final memoUid = memo.uid;
    if (memoUid.isEmpty) {
      return _copyMemoWithPinned(memo, true);
    }

    try {
      final pinResponse = await _dio.post(
        'api/v1/memo/$memoUid/organizer',
        data: const <String, Object?>{'pinned': true},
      );
      memo = _memoFromLegacy(_expectJsonMap(pinResponse.data));
      return memo;
    } catch (_) {
      return _copyMemoWithPinned(memo, true);
    }
  }

  Future<Memo> _updateMemoLegacy({
    required String memoUid,
    String? content,
    String? visibility,
    bool? pinned,
    String? state,
    DateTime? createTime,
    DateTime? displayTime,
  }) async {
    if (!_supportsLegacyMemoUpdateEndpoint()) {
      throw StateError(
        'Legacy memo update endpoint is blocked for server flavor ${_serverFlavor.name}',
      );
    }
    if (!_ensureLegacyMemoEndpointAllowed(
      'api/v1/memo',
      operation: 'update_memo_legacy',
    )) {
      throw StateError(
        'Legacy memo endpoint is blocked for server flavor ${_serverFlavor.name}',
      );
    }
    final _ = (createTime, displayTime);
    if (pinned != null) {
      await _dio.post(
        'api/v1/memo/$memoUid/organizer',
        data: <String, Object?>{'pinned': pinned},
      );
    }

    final data = <String, Object?>{
      'id': _legacyMemoIdValue(memoUid),
      if (content != null) 'content': content,
      if (visibility != null) 'visibility': visibility,
      if (state != null) 'rowStatus': _normalizeLegacyRowStatus(state) ?? state,
    };

    if (data.length == 1) {
      return _legacyPlaceholderMemo(memoUid, pinned: pinned ?? false);
    }

    final response = await _dio.patch('api/v1/memo/$memoUid', data: data);
    return _memoFromLegacy(_expectJsonMap(response.data));
  }

  Memo _memoFromJson(Map<String, dynamic> json) {
    final normalized = Map<String, dynamic>.from(json);
    final stateRaw = _readString(
      normalized['state'] ??
          normalized['rowStatus'] ??
          normalized['row_status'],
    );
    final state = _normalizeLegacyRowStatus(stateRaw);
    if (state != null && state.isNotEmpty) {
      normalized['state'] = state;
    }
    final memo = Memo.fromJson(normalized);
    return _normalizeMemoForServer(memo);
  }

  Memo _normalizeMemoForServer(Memo memo) {
    if (_serverFlavor != _ServerApiFlavor.v0_22) return memo;
    final normalizedAttachments = _normalizeAttachmentsForServer(
      memo.attachments,
    );
    if (identical(normalizedAttachments, memo.attachments)) return memo;
    return Memo(
      name: memo.name,
      creator: memo.creator,
      content: memo.content,
      contentFingerprint: memo.contentFingerprint,
      visibility: memo.visibility,
      pinned: memo.pinned,
      state: memo.state,
      createTime: memo.createTime,
      updateTime: memo.updateTime,
      tags: memo.tags,
      attachments: normalizedAttachments,
      displayTime: memo.displayTime,
      location: memo.location,
      relations: memo.relations,
      reactions: memo.reactions,
    );
  }
}

class _GrpcWebDecoded {
  const _GrpcWebDecoded({required this.messageBytes, required this.trailers});

  final Uint8List messageBytes;
  final Map<String, String> trailers;
}
