import 'memo_api_version.dart';
import 'server_api_profile.dart';

enum MemosCurrentUserRoute {
  authSessionCurrent,
  authMe,
  authStatusPost,
  authStatusGet,
  authStatusV2,
  userMeV1,
  usersMeV1,
  userMeLegacy,
}

/// What DeleteMemo removes besides the named memo (upstream-facts.md §2).
enum MemoDeleteCommentCascade {
  /// Not checked upstream for this version.
  unverified,

  /// v0.30: direct COMMENT children are deleted with the memo.
  directComments,

  /// v0.31: only the named memo; comments stay, relations are detached.
  memoOnly,

  /// 26.10+: the whole comment subtree and the attachments they own.
  subtreeAndAttachments,
}

class MemosRouteAdapter {
  const MemosRouteAdapter({
    required this.profile,
    required this.currentUserRoutes,
    required this.requiresMemoFullView,
    required this.usesLegacyRowStatusFilterInListMemos,
    required this.sendsStateInListMemos,
    this.usesTimestampMemoFilters = false,
    this.usesMemoViews = false,
    this.apiPrefix = 'api/v1',
    bool? supportsMemoParentQuery,
    this.serverVersion,
  }) : _supportsMemoParentQuery = supportsMemoParentQuery;

  final MemosServerApiProfile profile;
  final List<MemosCurrentUserRoute> currentUserRoutes;
  final bool requiresMemoFullView;
  final bool usesLegacyRowStatusFilterInListMemos;
  final bool sendsStateInListMemos;
  final bool usesTimestampMemoFilters;
  final bool usesMemoViews;
  final String apiPrefix;
  final bool? _supportsMemoParentQuery;

  /// The exact server version this adapter was resolved for, if known.
  final MemosVersionNumber? serverVersion;

  bool get usesRowStatusMemoStateField =>
      profile.memoStateField == MemosMemoStateRouteField.rowStatus;

  bool get requiresCreatorScopedListMemos =>
      profile.requiresCreatorScopedListMemos;

  bool get supportsMemoParentQuery =>
      _supportsMemoParentQuery ?? profile.supportsMemoParentQuery;

  // Capability flags, derived from [serverVersion] per
  // openspec/changes/memos-full-compat/upstream-facts.md, which covers v0.30
  // and later. A nullable flag is null ("unknown") wherever that document does
  // not cover the version (0.21–0.29, unsupported, or no version); callers
  // must not read null as yes or no. Versions newer than 26.11.3 inherit
  // 26.11.3's values (unverified, see [isUnverifiedNewerVersion]).

  MemoServerVersionMatch? get _match => serverVersion == null
      ? null
      : matchMemoServerVersion(serverVersion.toString());

  /// The route family serving [serverVersion]; null when unknown/unsupported.
  MemoApiVersion? get apiFamily => _match?.family;

  /// Newer than every verified release; served by the newest known family.
  bool get isUnverifiedNewerVersion => _match?.isUnverifiedNewer ?? false;

  bool get _isCalendarFamily => apiFamily?.isCalendarTextPilot ?? false;

  bool get _isV031OrLater =>
      apiFamily == MemoApiVersion.v031 || _isCalendarFamily;

  /// upstream-facts.md covers this version (v0.30.0 and later).
  bool get _isVerifiedFamily =>
      apiFamily == MemoApiVersion.v030 || _isV031OrLater;

  bool? _known(bool value) => _isVerifiedFamily ? value : null;

  bool _atLeast(int major, int minor, int patch) {
    final version = serverVersion;
    return version != null &&
        version >= MemosVersionNumber(major, minor, patch);
  }

  /// ListMemos returns comments unless filtered with `parent == null`
  /// (26.11.2 and later, §8). Null: unknown.
  bool? get listMemosIncludesComments =>
      _known(_isCalendarFamily && _atLeast(26, 11, 2));

  /// ListMemoComments/CreateMemoComment exist (v0.30 – 26.11.1, §8).
  /// Null: unknown (the app's existing comment code does not consult this).
  bool? get hasCommentEndpoints =>
      _known(!(_isCalendarFamily && _atLeast(26, 11, 2)));

  /// §2. [MemoDeleteCommentCascade.unverified] where not covered.
  MemoDeleteCommentCascade get deleteCascadesComments {
    if (_isCalendarFamily) {
      return MemoDeleteCommentCascade.subtreeAndAttachments;
    }
    return switch (apiFamily) {
      MemoApiVersion.v030 => MemoDeleteCommentCascade.directComments,
      MemoApiVersion.v031 => MemoDeleteCommentCascade.memoOnly,
      _ => MemoDeleteCommentCascade.unverified,
    };
  }

  /// The SSE stream path (§6). Null means the app does not use SSE for this
  /// version (not that the server lacks it). 0.27–0.29 are an app assumption
  /// that restates the existing live-refresh gating, not a verified fact.
  String? get ssePath => switch (apiFamily) {
    MemoApiVersion.v027 ||
    MemoApiVersion.v028 ||
    MemoApiVersion.v029 ||
    MemoApiVersion.v030 ||
    MemoApiVersion.v031 => 'api/v1/sse',
    MemoApiVersion.v2610 || MemoApiVersion.v26113 => 'api/sse',
    _ => null,
  };

  /// SSE events are typed and carry the memo name: verified for v0.30 (§6);
  /// v0.31+ only send subjectless `memo.changed` / `space.changed`. True for
  /// 0.27–0.29 is the app's existing assumption. Null: unknown.
  bool? get sseEventsCarryMemoName {
    if (ssePath == null) return null;
    return !_isV031OrLater;
  }

  /// `attachments:upload` chunked upload exists (v0.31.0 and later, absent in
  /// v0.30, §7). Whether to prefer it over inline upload is decided by the
  /// attachment work. Null: unknown.
  bool? get usesChunkedUpload => _known(_isV031OrLater);

  /// Upload limits come from the `USAGE_LIMITS` setting instead of
  /// `upload_size_limit_mb` (26.10 and later, §7). Null: unknown.
  bool? get usesUsageLimits => _known(_isCalendarFamily);

  /// `SPACE` visibility and `Memo.space` exist (v0.31 and later, §14).
  /// Null: unknown.
  bool? get supportsSpaces => _known(_isV031OrLater);

  /// CreateMemo does not take the pin (`memo_create_helpers.go` at v0.31.0
  /// and 26.11.3 never reads it; the 26.11.3 proto says "Ignored on
  /// creation; change it with UpdateMemo"; the CreateMemo of v0.23.0,
  /// v0.25.0, v0.29.0 and v0.30.0 does not read it either), so the app
  /// writes it with an update of its own after the create. From 0.24, where
  /// the pin is a field of the memo's body. 0.21 to 0.23 are left as they
  /// were: 0.22 and 0.23 have no such field, and the create itself writes
  /// the pin there through the organizer route. Null: unknown.
  bool? get setsPinAfterCreate {
    final family = apiFamily;
    if (family == null) return null;
    return family.index >= MemoApiVersion.v024.index;
  }

  /// `views:reorder` exists (26.11.2 and later, §4). Views themselves are
  /// [usesMemoViews]; v0.30 has shortcuts instead. Null: unknown.
  bool? get supportsViewReorder =>
      _known(_isCalendarFamily && _atLeast(26, 11, 2));
}

class MemosRouteAdapters {
  static MemosRouteAdapter fallback() {
    return resolve(
      profile: MemosServerApiProfiles.fallbackProfile,
      parsedVersion: MemosServerApiProfiles.tryParseVersion(
        MemosServerApiProfiles.fallbackVersion,
      ),
    );
  }

  static MemosRouteAdapter resolve({
    required MemosServerApiProfile profile,
    required MemosVersionNumber? parsedVersion,
  }) {
    return switch (profile.flavor) {
      MemosServerFlavor.v0_21 => MemosRouteAdapter(
        profile: profile,
        currentUserRoutes: const <MemosCurrentUserRoute>[
          MemosCurrentUserRoute.authStatusV2,
          MemosCurrentUserRoute.userMeV1,
          MemosCurrentUserRoute.userMeLegacy,
          MemosCurrentUserRoute.usersMeV1,
          MemosCurrentUserRoute.authStatusPost,
          MemosCurrentUserRoute.authStatusGet,
          MemosCurrentUserRoute.authSessionCurrent,
          MemosCurrentUserRoute.authMe,
        ],
        requiresMemoFullView: false,
        usesLegacyRowStatusFilterInListMemos: false,
        sendsStateInListMemos: true,
        serverVersion: parsedVersion,
      ),
      MemosServerFlavor.v0_22 => MemosRouteAdapter(
        profile: profile,
        currentUserRoutes: const <MemosCurrentUserRoute>[
          MemosCurrentUserRoute.authStatusPost,
          MemosCurrentUserRoute.authStatusGet,
          MemosCurrentUserRoute.userMeV1,
          MemosCurrentUserRoute.userMeLegacy,
          MemosCurrentUserRoute.usersMeV1,
          MemosCurrentUserRoute.authStatusV2,
          MemosCurrentUserRoute.authSessionCurrent,
          MemosCurrentUserRoute.authMe,
        ],
        requiresMemoFullView: false,
        usesLegacyRowStatusFilterInListMemos: true,
        sendsStateInListMemos: false,
        serverVersion: parsedVersion,
      ),
      MemosServerFlavor.v0_23 => MemosRouteAdapter(
        profile: profile,
        currentUserRoutes: const <MemosCurrentUserRoute>[
          MemosCurrentUserRoute.authStatusPost,
          MemosCurrentUserRoute.authStatusGet,
          MemosCurrentUserRoute.userMeV1,
          MemosCurrentUserRoute.userMeLegacy,
          MemosCurrentUserRoute.usersMeV1,
          MemosCurrentUserRoute.authStatusV2,
          MemosCurrentUserRoute.authSessionCurrent,
          MemosCurrentUserRoute.authMe,
        ],
        requiresMemoFullView: true,
        usesLegacyRowStatusFilterInListMemos: true,
        sendsStateInListMemos: false,
        serverVersion: parsedVersion,
      ),
      MemosServerFlavor.v0_24 => MemosRouteAdapter(
        profile: profile,
        currentUserRoutes: const <MemosCurrentUserRoute>[
          MemosCurrentUserRoute.authStatusPost,
          MemosCurrentUserRoute.authStatusGet,
          MemosCurrentUserRoute.userMeV1,
          MemosCurrentUserRoute.userMeLegacy,
          MemosCurrentUserRoute.usersMeV1,
          MemosCurrentUserRoute.authStatusV2,
          MemosCurrentUserRoute.authSessionCurrent,
          MemosCurrentUserRoute.authMe,
        ],
        requiresMemoFullView: false,
        usesLegacyRowStatusFilterInListMemos: false,
        sendsStateInListMemos: true,
        serverVersion: parsedVersion,
      ),
      MemosServerFlavor.v0_25Plus => _resolveV025Plus(
        profile: profile,
        parsedVersion: parsedVersion,
      ),
    };
  }

  static MemosRouteAdapter _resolveV025Plus({
    required MemosServerApiProfile profile,
    required MemosVersionNumber? parsedVersion,
  }) {
    final family = parsedVersion == null
        ? null
        : parseMemoApiVersion(parsedVersion.toString());
    final unversioned = family?.isCalendarTextPilot == true;
    if (unversioned ||
        family == MemoApiVersion.v030 ||
        family == MemoApiVersion.v031) {
      return MemosRouteAdapter(
        profile: profile,
        currentUserRoutes: const [MemosCurrentUserRoute.authMe],
        requiresMemoFullView: false,
        usesLegacyRowStatusFilterInListMemos: false,
        sendsStateInListMemos: true,
        supportsMemoParentQuery: false,
        usesTimestampMemoFilters: true,
        usesMemoViews: unversioned || family == MemoApiVersion.v031,
        apiPrefix: unversioned ? 'api' : 'api/v1',
        serverVersion: parsedVersion,
      );
    }
    final isV025Series =
        parsedVersion != null &&
        parsedVersion.major == 0 &&
        parsedVersion.minor == 25;
    final currentUserRoutes = isV025Series
        ? const <MemosCurrentUserRoute>[
            MemosCurrentUserRoute.authSessionCurrent,
            MemosCurrentUserRoute.authMe,
            MemosCurrentUserRoute.authStatusV2,
            MemosCurrentUserRoute.userMeV1,
            MemosCurrentUserRoute.usersMeV1,
            MemosCurrentUserRoute.userMeLegacy,
            MemosCurrentUserRoute.authStatusPost,
            MemosCurrentUserRoute.authStatusGet,
          ]
        : const <MemosCurrentUserRoute>[
            MemosCurrentUserRoute.authMe,
            MemosCurrentUserRoute.authStatusV2,
            MemosCurrentUserRoute.authSessionCurrent,
            MemosCurrentUserRoute.userMeV1,
            MemosCurrentUserRoute.usersMeV1,
            MemosCurrentUserRoute.userMeLegacy,
            MemosCurrentUserRoute.authStatusPost,
            MemosCurrentUserRoute.authStatusGet,
          ];
    return MemosRouteAdapter(
      profile: profile,
      currentUserRoutes: currentUserRoutes,
      requiresMemoFullView: false,
      usesLegacyRowStatusFilterInListMemos: false,
      sendsStateInListMemos: true,
      serverVersion: parsedVersion,
    );
  }
}
