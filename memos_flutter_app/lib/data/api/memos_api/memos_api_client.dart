part of '../memos_api.dart';

abstract class _MemosApiBase {
  _MemosApiBase._(
    this._dio, {
    this.useLegacyApi = false,
    this.strictRouteLock = false,
    this.strictServerVersion,
    this.pilotWrites = MemosPilotWrites.released,
    InstanceProfile? instanceProfile,
    NetworkLogStore? logStore,
    NetworkLogBuffer? logBuffer,
    BreadcrumbStore? breadcrumbStore,
    LogManager? logManager,
  }) {
    guardMemoLoginDio(_dio);
    _instanceProfileHint = instanceProfile;
    _logManager = logManager;
    _capabilities = _ApiCapabilities.resolve(
      flavor: _ServerApiFlavor.unknown,
      useLegacyApi: useLegacyApi,
    );
    _memoApiLegacy = _capabilities.memoLegacyByDefault;
    _initializeRouteMode(instanceProfile);
    _dio.interceptors.add(
      InterceptorsWrapper(
        onResponse: (response, handler) {
          _reportAuthRefusal(response.statusCode);
          handler.next(response);
        },
        onError: (error, handler) {
          _reportAuthRefusal(error.response?.statusCode);
          handler.next(error);
        },
      ),
    );
    // Servers with Spaces (0.31 and later) refuse some memo writes because
    // of the memo's Space. Give those refusals a type; they stay the
    // DioException of the request.
    _dio.interceptors.add(
      InterceptorsWrapper(
        onError: (error, handler) {
          final denied = _routeAdapter.supportsSpaces == true
              ? MemoSpaceWriteDeniedException.tryFrom(error)
              : null;
          handler.next(denied ?? error);
        },
      ),
    );
    if (logStore != null ||
        logManager != null ||
        logBuffer != null ||
        breadcrumbStore != null) {
      _dio.interceptors.add(
        NetworkLogInterceptor(
          logStore,
          buffer: logBuffer,
          breadcrumbStore: breadcrumbStore,
          logManager: logManager,
        ),
      );
    }
  }

  final Dio _dio;
  final bool useLegacyApi;
  final bool strictRouteLock;
  final String? strictServerVersion;

  /// The switched writes this client may send (see [MemosPilotWrites]).
  final MemosPilotWrites pilotWrites;
  InstanceProfile? _instanceProfileHint;
  LogManager? _logManager;
  _ServerApiFlavor _serverFlavor = _ServerApiFlavor.unknown;
  _ServerVersion? _serverVersion;
  String _serverVersionRaw = '';
  bool _serverHintsApplied = false;
  bool _serverHintsLogged = false;
  bool _memoApiLegacy = false;
  _NotificationApiMode? _notificationMode;
  _UserStatsApiMode? _userStatsMode;
  _AttachmentApiMode? _attachmentMode;
  bool? _shortcutsSupported;
  MemosRouteAdapter _routeAdapter = MemosRouteAdapters.fallback();
  _ApiCapabilities _capabilities = _ApiCapabilities.resolve(
    flavor: _ServerApiFlavor.unknown,
    useLegacyApi: false,
  );
  final Map<int, ({String commentMemoUid, String relatedMemoUid})>
  _notificationRefsById =
      <int, ({String commentMemoUid, String relatedMemoUid})>{};

  bool get _useLegacyMemos {
    if (_memoApiLegacy) return true;
    return _capabilities.forceLegacyMemoByPreference;
  }

  bool get usesLegacyMemos => _useLegacyMemos;
  bool get usesLegacySearchFilterDialect =>
      _routeAdapter.usesRowStatusMemoStateField;
  bool get supportsMemoParentQuery => _routeAdapter.supportsMemoParentQuery;

  /// Whether memos of this server can be placed in a Space.
  bool get supportsSpaces => _routeAdapter.supportsSpaces == true;

  /// Whether a new memo's pin has to be written after its create.
  bool get setsPinAfterCreate => _routeAdapter.setsPinAfterCreate == true;

  /// What deleting a memo removes besides the memo.
  MemoDeleteCommentCascade get deleteCascadesComments =>
      _routeAdapter.deleteCascadesComments;
  bool get requiresCreatorScopedListMemos =>
      _routeAdapter.requiresCreatorScopedListMemos;
  bool get isRouteProfileV024 =>
      _routeAdapter.profile.flavor == MemosServerFlavor.v0_24;
  bool? get shortcutsSupportedHint => _shortcutsSupported;
  bool get usesMemoViews => _routeAdapter.usesMemoViews;

  /// Whether this server names a user, and so the creator of a memo,
  /// `users/{username}` (0.27 and later) instead of `users/{id}`. On such a
  /// server the last part of a user name is never an id, even when it is all
  /// digits.
  bool get namesUsersByUsername {
    if (_usesCalendarRest) return true;
    final version = _serverVersion;
    return version != null && version.major == 0 && version.minor >= 27;
  }

  /// Whether reading a memo by its name may answer "memo not found" for a
  /// memo the server has: from 0.27 an archived memo reads so for anyone but
  /// its author, a session the server no longer accepts included. A server
  /// whose release is not known is taken to do the same.
  bool get hidesMemosAsNotFound {
    if (_usesCalendarRest) return true;
    final version = _serverVersion;
    return version == null || version.major != 0 || version.minor >= 27;
  }

  /// Whether the server numbers its memos (`memos/{id}`, up to 0.23), so
  /// that the name of a deleted memo can come back as another memo's. A
  /// server whose release is not known is taken to do so.
  bool get reusesMemoNames {
    if (_usesCalendarRest) return false;
    final version = _serverVersion;
    return version == null || (version.major == 0 && version.minor <= 23);
  }

  static final Object _authRefusalListener = Object();

  static void _reportAuthRefusal(int? status) {
    if (status != 401 && status != 403) return;
    final listener = Zone.current[_authRefusalListener];
    if (listener is void Function()) listener();
  }

  /// Runs [body], calling [onRefused] for every answer with status 401 or
  /// 403 to a request made inside it (by any client of this kind): the
  /// server did not take the session for who the caller thinks it is.
  Future<T> watchingAuthRefusals<T>(
    void Function() onRefused,
    Future<T> Function() body,
  ) => runZoned(
    body,
    zoneValues: <Object?, Object?>{_authRefusalListener: onRefused},
  );

  /// Whether `attachments:upload` exists on this server.
  bool get supportsChunkedAttachmentUpload =>
      _routeAdapter.usesChunkedUpload == true;

  /// Whether the server can store a new order for saved Views.
  bool get supportsMemoViewReorder =>
      usesMemoViews && _routeAdapter.supportsViewReorder == true;
  bool get isStrictRouteLocked => strictRouteLock;
  bool get _usesCalendarRest => _routeAdapter.apiPrefix == 'api';

  /// Writes the app does not send to the calendar (26.x) servers yet and
  /// that have no switch in [MemosPilotWrites]: reactions.
  /// [what] names the write for the message.
  void _ensureNotSwitchedOffOnCalendar(String what) {
    if (_usesCalendarRest) {
      throw UnsupportedError(
        '$what are not available on Memos $effectiveServerVersion servers yet.',
      );
    }
  }

  /// Whether this client may send [write] to its server: always on a server
  /// where the write is not switched, otherwise as [pilotWrites] says.
  bool allowsWrite(MemosPilotWrite write) =>
      !(_usesCalendarRest || write == MemosPilotWrite.chunkedUpload) ||
      pilotWrites.allows(write);

  /// The last guard of a switched write: no caller, on any platform, gets a
  /// request out before the write is turned on in [MemosPilotWrites].
  void _ensureWriteEnabled(MemosPilotWrite write) {
    if (!allowsWrite(write)) {
      throw MemosWriteNotEnabledError(
        write: write,
        serverVersion: effectiveServerVersion,
      );
    }
  }

  /// The route family of [effectiveServerVersion] (for example 0.31.x).
  MemoApiVersion? get _effectiveApiFamily =>
      parseMemoApiVersion(effectiveServerVersion);

  /// Capability flags for the exact server version this client routes with.
  MemosRouteAdapter get routeAdapter => _routeAdapter;

  /// The server reported a version newer than every verified release and is
  /// served by the newest known route family.
  bool get isUnverifiedNewerServerVersion =>
      matchMemoServerVersion(effectiveServerVersion)?.isUnverifiedNewer ??
      false;

  String _restPath(String resource) => '${_routeAdapter.apiPrefix}/$resource';
  String get effectiveServerVersion {
    if (_serverVersionRaw.trim().isNotEmpty) return _serverVersionRaw.trim();
    final strict = (strictServerVersion ?? '').trim();
    if (strict.isNotEmpty) return strict;
    return '';
  }

  Future<void> ensureServerHintsLoaded() {
    if (strictRouteLock) return Future<void>.value();
    return _ensureServerHints();
  }

  void _initializeRouteMode(InstanceProfile? profile) {
    if (!strictRouteLock) {
      _bootstrapServerHintsFromInstanceProfile(profile);
      return;
    }

    final strictVersion = (strictServerVersion ?? profile?.version ?? '')
        .trim();
    if (strictVersion.isEmpty) {
      throw ArgumentError(
        'strictRouteLock requires strictServerVersion or instanceProfile.version',
      );
    }
    _instanceProfileHint = InstanceProfile(
      version: strictVersion,
      mode: profile?.mode ?? '',
      instanceUrl: profile?.instanceUrl ?? '',
      owner: profile?.owner ?? '',
    );
    _serverVersionRaw = strictVersion;
    _serverVersion = _ServerVersion.tryParse(strictVersion);
    final flavor = _inferServerFlavor(_serverVersion);
    _applyServerHints(flavor);
    _serverHintsApplied = true;
    _logServerHints();
  }

  void _bootstrapServerHintsFromInstanceProfile(InstanceProfile? profile) {
    final rawVersion = profile?.version ?? '';
    if (rawVersion.trim().isEmpty) return;
    _serverVersionRaw = rawVersion;
    _serverVersion = _ServerVersion.tryParse(rawVersion);
    final flavor = _inferServerFlavor(_serverVersion);
    _applyServerHints(flavor);
  }

  void _markMemoLegacy() {
    if (_legacyMemoEndpointsAllowed()) {
      _memoApiLegacy = true;
    }
  }

  Options _attachmentOptions() {
    return Options();
  }

  Future<void> _ensureServerHints() async {
    if (strictRouteLock) return;
    if (_serverHintsApplied) return;
    await _loadServerHints();
  }

  Future<void> _loadServerHints() async {
    if (strictRouteLock) return;
    if (_serverHintsApplied) return;
    InstanceProfile? profile = _instanceProfileHint;
    if (profile == null || profile.version.trim().isEmpty) {
      try {
        profile = await getInstanceProfile();
      } catch (_) {
        profile = null;
      }
    }

    _instanceProfileHint = profile ?? _instanceProfileHint;
    final rawVersion = profile?.version ?? '';
    _serverVersionRaw = rawVersion;
    _serverVersion = _ServerVersion.tryParse(rawVersion);
    final flavor = _inferServerFlavor(_serverVersion);
    _applyServerHints(flavor);
    _logServerHints();
    _serverHintsApplied = true;
  }

  _ServerApiFlavor _inferServerFlavor(_ServerVersion? version) {
    if (version == null) return _ServerApiFlavor.v0_25Plus;
    final v0_25 = _ServerVersion(0, 25, 0);
    final v0_24 = _ServerVersion(0, 24, 0);
    final v0_23 = _ServerVersion(0, 23, 0);
    final v0_22 = _ServerVersion(0, 22, 0);
    if (version >= v0_25) return _ServerApiFlavor.v0_25Plus;
    if (version >= v0_24) return _ServerApiFlavor.v0_24;
    if (version >= v0_23) return _ServerApiFlavor.v0_23;
    if (version >= v0_22) return _ServerApiFlavor.v0_22;
    return _ServerApiFlavor.v0_21;
  }

  MemosRouteAdapter _buildRouteAdapter({
    required _ServerApiFlavor flavor,
    required _ServerVersion? version,
  }) {
    final profile = MemosServerApiProfiles.byFlavor(
      _ApiCapabilities._serverFlavorToPublicFlavor(flavor),
    );
    final parsedVersion = version == null
        ? null
        : MemosVersionNumber(version.major, version.minor, version.patch);
    return MemosRouteAdapters.resolve(
      profile: profile,
      parsedVersion: parsedVersion,
    );
  }

  void _applyServerHints(_ServerApiFlavor flavor) {
    _serverFlavor = flavor;
    final parsed = _serverVersion;
    // Calendar-family routes are only taken by a strict client locked to
    // that family; 26.x and newer stay on the generic adapter otherwise.
    _routeAdapter = _buildRouteAdapter(
      flavor: flavor,
      version:
          parsed != null &&
              parsed.major >= 26 &&
              (!strictRouteLock ||
                  _effectiveApiFamily?.isCalendarTextPilot != true)
          ? null
          : parsed,
    );
    if (_usesCalendarRest) _dio.options.followRedirects = false;
    _capabilities = _ApiCapabilities.resolve(
      flavor: flavor,
      useLegacyApi: useLegacyApi,
    );
    _memoApiLegacy = _capabilities.memoLegacyByDefault;
    _attachmentMode ??= _capabilities.defaultAttachmentMode;
    _userStatsMode ??= _capabilities.defaultUserStatsMode;
    _notificationMode ??= _capabilities.defaultNotificationMode;
    _shortcutsSupported ??= _capabilities.shortcutsSupportedByDefault;
  }

  void _logServerHints() {
    if (_serverHintsLogged) return;
    _serverHintsLogged = true;
    _logManager?.info(
      'Server API hints',
      context: <String, Object?>{
        'versionRaw': _serverVersionRaw,
        'versionParsed': _serverVersion == null
            ? ''
            : '${_serverVersion!.major}.${_serverVersion!.minor}.${_serverVersion!.patch}',
        'flavor': _serverFlavor.name,
        'useLegacyApi': useLegacyApi,
        'memoLegacy': _memoApiLegacy,
        'attachmentMode': _attachmentMode?.name ?? '',
        'userStatsMode': _userStatsMode?.name ?? '',
        'notificationMode': _notificationMode?.name ?? '',
        'routeProfile': _routeAdapter.profile.flavor.name,
        'routeFullView': _routeAdapter.requiresMemoFullView,
        'routeLegacyRowStatusFilter':
            _routeAdapter.usesLegacyRowStatusFilterInListMemos,
        'routeSendState': _routeAdapter.sendsStateInListMemos,
        'shortcutsSupported': _shortcutsSupported,
        'allowLegacyMemoEndpoints': _capabilities.allowLegacyMemoEndpoints,
        'preferLegacyAuthChain': _capabilities.preferLegacyAuthChain,
        'forceLegacyMemoByPreference':
            _capabilities.forceLegacyMemoByPreference,
      },
    );
  }

  Future<InstanceProfile> getInstanceProfile({
    bool requireVersion = false,
  }) async {
    InstanceProfile? fallbackProfile;
    final options = requireVersion
        ? Options(
            followRedirects: false,
            // Gone describes the route, not the server version. Read any
            // version in its body before treating the metadata as unavailable.
            validateStatus: (status) =>
                (!strictRouteLock && status == 410) ||
                _dio.options.validateStatus(status),
          )
        : null;
    bool hasProfile(InstanceProfile profile) =>
        profile.version.trim().isNotEmpty ||
        (!requireVersion &&
            (profile.mode.trim().isNotEmpty ||
                profile.instanceUrl.trim().isNotEmpty ||
                profile.owner.trim().isNotEmpty));
    if (requireVersion && !strictRouteLock) {
      try {
        final response = await _dio.get(
          'api/instance/profile',
          options: options,
        );
        final profile = InstanceProfile.fromJson(_expectJsonMap(response.data));
        if (hasProfile(profile)) return profile;
      } on DioException catch (error) {
        if (error.response == null || !_shouldFallbackProfile(error)) rethrow;
      } on FormatException {
        // Older instances can serve their SPA at this unknown route.
      }
    }
    try {
      final response = await _dio.get(
        _restPath('instance/profile'),
        options: options,
      );
      final profile = InstanceProfile.fromJson(_expectJsonMap(response.data));
      if (hasProfile(profile)) return profile;
      fallbackProfile = profile;
    } on DioException catch (e) {
      if (requireVersion && e.response == null) rethrow;
      if (!_shouldFallbackProfile(e)) rethrow;
    } on FormatException {
      // Try legacy system status below.
    }

    try {
      final response = await _dio.get('api/v1/status', options: options);
      final body = _expectJsonMap(response.data);
      final profile = _instanceProfileFromStatus(body);
      if (hasProfile(profile)) return profile;
    } on DioException {
      if (!requireVersion && fallbackProfile != null) return fallbackProfile;
      rethrow;
    } on FormatException {
      if (fallbackProfile != null) return fallbackProfile;
      rethrow;
    }

    return fallbackProfile ?? const InstanceProfile.empty();
  }

  bool _legacyMemoEndpointsAllowed() {
    return _capabilities.allowLegacyMemoEndpoints;
  }

  String _memoFilterForServer(String filter) {
    return _routeAdapter.usesTimestampMemoFilters
        ? memoTimestampFilterForServer(filter)
        : filter;
  }

  bool _shouldFallbackProfile(DioException e) {
    if (strictRouteLock) return false;
    final status = e.response?.statusCode ?? 0;
    if (status == 401 || status == 403 || status == 404 || status == 405) {
      return true;
    }
    if (status == 0) {
      return e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.receiveTimeout ||
          e.type == DioExceptionType.sendTimeout ||
          e.type == DioExceptionType.connectionError ||
          e.type == DioExceptionType.unknown;
    }
    return false;
  }

  void _logMemoFallbackDecision({
    required String operation,
    required bool allowed,
    required String reason,
    DioException? error,
    String? endpoint,
  }) {
    final requestPath = error?.requestOptions.path;
    final statusCode = error?.response?.statusCode;
    final safeEndpoint = (endpoint ?? requestPath ?? '').trim();
    _logManager?.log(
      allowed ? LogLevel.info : LogLevel.warn,
      allowed ? 'Memo legacy fallback enabled' : 'Memo legacy fallback blocked',
      error: error,
      context: <String, Object?>{
        'operation': operation,
        'reason': reason,
        'status': statusCode,
        'endpoint': safeEndpoint,
        'serverFlavor': _serverFlavor.name,
        'serverVersion': _serverVersionRaw,
        'memoLegacy': _memoApiLegacy,
        'useLegacyApi': useLegacyApi,
      },
    );
  }

  bool _ensureLegacyMemoEndpointAllowed(
    String endpoint, {
    required String operation,
  }) {
    if (_legacyMemoEndpointsAllowed()) return true;
    final wasLegacy = _memoApiLegacy;
    if (wasLegacy) {
      _memoApiLegacy = false;
    }
    _logMemoFallbackDecision(
      operation: operation,
      allowed: false,
      reason: 'legacy_endpoint_forbidden_by_flavor',
      endpoint: endpoint,
    );
    return false;
  }

  List<Attachment> _normalizeAttachmentsForServer(
    List<Attachment> attachments,
  ) {
    if (attachments.isEmpty) return attachments;
    var changed = false;
    final normalized = <Attachment>[];
    for (final attachment in attachments) {
      final next = _normalizeAttachmentForServer(attachment);
      if (!identical(next, attachment)) {
        changed = true;
      }
      normalized.add(next);
    }
    return changed ? normalized : attachments;
  }

  Attachment _normalizeAttachmentForServer(Attachment attachment) {
    final name = attachment.name.trim();
    final isLegacyResource = name.startsWith('resources/');
    if (!isLegacyResource) return attachment;
    final external = attachment.externalLink.trim();
    if (_serverFlavor == _ServerApiFlavor.v0_22) {
      if (external.isNotEmpty) return attachment;
      return Attachment(
        name: attachment.name,
        filename: attachment.filename,
        type: attachment.type,
        size: attachment.size,
        externalLink: '/file/$name',
      );
    }

    // Repair stale links generated by old client logic on 0.23+.
    if (external.isNotEmpty &&
        RegExp(r'^/file/resources/\d+$').hasMatch(external) &&
        attachment.filename.trim().isNotEmpty) {
      return Attachment(
        name: attachment.name,
        filename: attachment.filename,
        type: attachment.type,
        size: attachment.size,
        externalLink: '/file/$name/${attachment.filename}',
      );
    }
    return attachment;
  }
}

class MemosApi extends _MemosApiBase
    with
        _MemosApiAuth,
        _MemosApiNotifications,
        _MemosApiResources,
        _MemosApiMemos {
  /// The chunk size `attachments:upload` accepts when the server does not
  /// report one: 2 MiB of data in a request of at most 4 MiB.
  static const int defaultAttachmentUploadChunkBytes = 2 << 20;

  /// The largest request body these servers take (`MaxAPIRequestBytes`,
  /// 256 MiB, v0.31.0 to 26.11.3). CreateAttachment carries the file in
  /// it as base64.
  static const int maxApiRequestBytes = 256 << 20;

  /// Whether a file of [bytes] fits in one CreateAttachment request, the
  /// base64 of the file and room for the rest of the body.
  static bool attachmentFitsOneRequest(int bytes) =>
      (bytes + 2) ~/ 3 * 4 + (64 << 10) <= maxApiRequestBytes;

  MemosApi._(
    super.dio, {
    super.useLegacyApi,
    super.strictRouteLock,
    super.strictServerVersion,
    super.pilotWrites,
    super.instanceProfile,
    super.logStore,
    super.logBuffer,
    super.breadcrumbStore,
    super.logManager,
  }) : super._();

  /// Prevents a retained session client from sending requests on a stale route.
  void guardSessionRequests(bool Function() isRouteCurrent) {
    _dio.interceptors.insert(
      0,
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (isRouteCurrent()) {
            handler.next(options);
          } else {
            handler.reject(
              DioException(
                requestOptions: options,
                type: DioExceptionType.cancel,
                message: 'Account API route is no longer available.',
              ),
            );
          }
        },
      ),
    );
  }

  factory MemosApi.unauthenticated(
    Uri baseUrl, {
    bool useLegacyApi = false,
    bool strictRouteLock = false,
    String? strictServerVersion,
    InstanceProfile? instanceProfile,
    NetworkLogStore? logStore,
    NetworkLogBuffer? logBuffer,
    BreadcrumbStore? breadcrumbStore,
    LogManager? logManager,
  }) {
    return MemosApi._(
      Dio(
        BaseOptions(
          baseUrl: dioBaseUrlString(baseUrl),
          connectTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 20),
        ),
      ),
      useLegacyApi: useLegacyApi,
      strictRouteLock: strictRouteLock,
      strictServerVersion: strictServerVersion,
      instanceProfile: instanceProfile,
      logStore: logStore,
      logBuffer: logBuffer,
      breadcrumbStore: breadcrumbStore,
      logManager: logManager,
    );
  }

  factory MemosApi.authenticated({
    required Uri baseUrl,
    required String personalAccessToken,
    bool useLegacyApi = false,
    bool strictRouteLock = false,
    String? strictServerVersion,
    MemosPilotWrites pilotWrites = MemosPilotWrites.released,
    InstanceProfile? instanceProfile,
    NetworkLogStore? logStore,
    NetworkLogBuffer? logBuffer,
    BreadcrumbStore? breadcrumbStore,
    LogManager? logManager,
  }) {
    final dio = Dio(
      BaseOptions(
        baseUrl: dioBaseUrlString(baseUrl),
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 30),
        headers: <String, Object?>{
          'Authorization': 'Bearer $personalAccessToken',
        },
      ),
    );
    return MemosApi._(
      dio,
      useLegacyApi: useLegacyApi,
      strictRouteLock: strictRouteLock,
      strictServerVersion: strictServerVersion,
      pilotWrites: pilotWrites,
      instanceProfile: instanceProfile,
      logStore: logStore,
      logBuffer: logBuffer,
      breadcrumbStore: breadcrumbStore,
      logManager: logManager,
    );
  }

  factory MemosApi.sessionAuthenticated({
    required Uri baseUrl,
    required String sessionCookie,
    bool useLegacyApi = false,
    bool strictRouteLock = false,
    String? strictServerVersion,
    InstanceProfile? instanceProfile,
    NetworkLogStore? logStore,
    NetworkLogBuffer? logBuffer,
    BreadcrumbStore? breadcrumbStore,
    LogManager? logManager,
  }) {
    final dio = Dio(
      BaseOptions(
        baseUrl: dioBaseUrlString(baseUrl),
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 30),
        headers: <String, Object?>{'Cookie': sessionCookie},
      ),
    );
    return MemosApi._(
      dio,
      useLegacyApi: useLegacyApi,
      strictRouteLock: strictRouteLock,
      strictServerVersion: strictServerVersion,
      instanceProfile: instanceProfile,
      logStore: logStore,
      logBuffer: logBuffer,
      breadcrumbStore: breadcrumbStore,
      logManager: logManager,
    );
  }
}
