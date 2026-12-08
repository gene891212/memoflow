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

  bool get usesRowStatusMemoStateField =>
      profile.memoStateField == MemosMemoStateRouteField.rowStatus;

  bool get requiresCreatorScopedListMemos =>
      profile.requiresCreatorScopedListMemos;

  bool get supportsMemoParentQuery =>
      _supportsMemoParentQuery ?? profile.supportsMemoParentQuery;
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
    final unversioned =
        parseMemoApiVersion(parsedVersion?.toString())?.isCalendarTextPilot ==
        true;
    if (unversioned ||
        (parsedVersion?.major == 0 &&
            (parsedVersion?.minor == 30 || parsedVersion?.minor == 31) &&
            parsedVersion?.patch == 0)) {
      return MemosRouteAdapter(
        profile: profile,
        currentUserRoutes: const [MemosCurrentUserRoute.authMe],
        requiresMemoFullView: false,
        usesLegacyRowStatusFilterInListMemos: false,
        sendsStateInListMemos: true,
        supportsMemoParentQuery: false,
        usesTimestampMemoFilters: true,
        usesMemoViews: unversioned || parsedVersion?.minor == 31,
        apiPrefix: unversioned ? 'api' : 'api/v1',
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
    );
  }
}
