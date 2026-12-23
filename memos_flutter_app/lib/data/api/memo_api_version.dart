enum MemoApiVersion {
  v021,
  v022,
  v023,
  v024,
  v025,
  v026,
  v027,
  v028,
  v029,
  v030,
  v031,
  v2610,
  v26113,
}

const List<MemoApiVersion> kMemoApiVersionsProbeOrder = <MemoApiVersion>[
  MemoApiVersion.v021,
  MemoApiVersion.v022,
  MemoApiVersion.v023,
  MemoApiVersion.v024,
  MemoApiVersion.v025,
  MemoApiVersion.v026,
  MemoApiVersion.v027,
  MemoApiVersion.v028,
  MemoApiVersion.v029,
  MemoApiVersion.v030,
  MemoApiVersion.v031,
];

extension MemoApiVersionX on MemoApiVersion {
  String get versionString {
    return switch (this) {
      MemoApiVersion.v021 => '0.21.0',
      MemoApiVersion.v022 => '0.22.0',
      MemoApiVersion.v023 => '0.23.0',
      MemoApiVersion.v024 => '0.24.0',
      MemoApiVersion.v025 => '0.25.0',
      MemoApiVersion.v026 => '0.26.0',
      MemoApiVersion.v027 => '0.27.0',
      MemoApiVersion.v028 => '0.28.0',
      MemoApiVersion.v029 => '0.29.0',
      MemoApiVersion.v030 => '0.30.0',
      MemoApiVersion.v031 => '0.31.0',
      MemoApiVersion.v2610 => '26.10.0',
      MemoApiVersion.v26113 => '26.11.3',
    };
  }

  bool get defaultUseLegacyApi {
    return this == MemoApiVersion.v021 || this == MemoApiVersion.v022;
  }

  // Route families, not exact releases: v031 is 0.31.x, v2610 is 26.10.x and
  // v26113 is 26.11.x plus any newer, unverified release (see
  // [matchMemoServerVersion]). These adapters require confirmed metadata and a
  // validated text memo read before account publication; manual fallback is
  // only for older adapters.
  bool get isCalendarTextPilot =>
      this == MemoApiVersion.v2610 || this == MemoApiVersion.v26113;

  bool get requiresVerifiedLogin =>
      this == MemoApiVersion.v030 ||
      this == MemoApiVersion.v031 ||
      isCalendarTextPilot;

  bool get usesGuardedTextWrites =>
      this == MemoApiVersion.v031 || isCalendarTextPilot;

  String get label => isCalendarTextPilot ? versionString : 'v$versionString';
}

/// The server reports a release of another route family than the one that
/// was selected manually. It stays a [FormatException] with the established
/// message; the feature layer builds a localized message from the fields.
class MemoServerVersionMismatchException extends FormatException {
  MemoServerVersionMismatchException({
    required this.reportedVersion,
    required this.detected,
    required this.selected,
  }) : super(
         'Server reports ${detected.versionString}, '
         'not ${selected.versionString}.',
       );

  /// The exact version the server reported, for example `26.11.1`.
  final String reportedVersion;

  /// The route family that serves [reportedVersion].
  final MemoApiVersion detected;

  /// The route family the user selected.
  final MemoApiVersion selected;
}

/// The resource id prefix of the memo a login probe creates and removes.
/// Ordinary memo ids are generated uids and never start with it.
const String kMemoApiProbeMemoIdPrefix = 'memoflow-probe-';

/// A version string as reported by a server: `major.minor[.patch]`, tolerant
/// of surrounding whitespace, a leading `v`, and a `-pre-release` or `+build`
/// suffix (for example `26.12.0-rc.1` or `26.11.19-dev.abc1234`).
///
/// [compareTo] orders by the numeric part only; the suffix is kept for display
/// and equality.
class MemoServerVersion implements Comparable<MemoServerVersion> {
  const MemoServerVersion(
    this.major,
    this.minor,
    this.patch, {
    this.suffix = '',
  });

  final int major;
  final int minor;
  final int patch;

  /// The raw suffix including its leading `-` or `+`, or empty.
  final String suffix;

  static final _pattern = RegExp(
    r'^[vV]?(\d+)\.(\d+)(?:\.(\d+))?([-+][0-9A-Za-z.+-]*)?$',
  );

  static MemoServerVersion? tryParse(String? raw) {
    final match = _pattern.firstMatch((raw ?? '').trim());
    if (match == null) return null;
    final major = int.tryParse(match.group(1)!);
    final minor = int.tryParse(match.group(2)!);
    final patch = int.tryParse(match.group(3) ?? '0');
    if (major == null || minor == null || patch == null) return null;
    return MemoServerVersion(major, minor, patch, suffix: match.group(4) ?? '');
  }

  @override
  int compareTo(MemoServerVersion other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    return patch.compareTo(other.patch);
  }

  bool operator >(MemoServerVersion other) => compareTo(other) > 0;

  @override
  bool operator ==(Object other) =>
      other is MemoServerVersion &&
      other.major == major &&
      other.minor == minor &&
      other.patch == patch &&
      other.suffix == suffix;

  @override
  int get hashCode => Object.hash(major, minor, patch, suffix);

  @override
  String toString() => '$major.$minor.$patch$suffix';
}

/// A reported server version together with the route family that serves it.
class MemoServerVersionMatch {
  const MemoServerVersionMatch({
    required this.family,
    required this.version,
    required this.isUnverifiedNewer,
  });

  final MemoApiVersion family;

  /// The exact reported version; capabilities depend on it (26.11.1 and
  /// 26.11.2 share a family but not a comment model).
  final MemoServerVersion version;

  /// The server is newer than [kNewestVerifiedMemoServerVersion] and is served
  /// by the newest known family without having been checked against it.
  final bool isUnverifiedNewer;
}

/// The newest upstream release checked in upstream-facts.md.
const MemoServerVersion kNewestVerifiedMemoServerVersion = MemoServerVersion(
  26,
  11,
  3,
);

/// Maps a reported version to its route family, or null when unsupported.
///
/// 0.21–0.30 keep their historical exact matching (no `v` prefix or suffix;
/// 0.30 only as 0.30.0). 0.31.x, 26.10.x and 26.11.x map by range. A plausible
/// calendar release newer than 26.11.3 (`YY.MM.N` with YY 26–99 and MM 1–12,
/// e.g. 26.11.4, 26.12.0, 27.1.0) maps to the 26.11 family and is flagged;
/// other "newer" numbers (99.0.0, 2026.11.3, 26.100.0) are rejected.
///
/// Development builds (`YY.MM.D-dev.<sha>`, where D is a day, upstream-facts
/// §12) are rejected: their numbers do not name a release, so no capability
/// can be derived from them.
MemoServerVersionMatch? matchMemoServerVersion(String? raw) {
  final trimmed = (raw ?? '').trim();
  if (trimmed.isEmpty) return null;
  final legacy = _matchLegacyMemoApiVersion(trimmed);
  if (legacy != null) return legacy;
  final version = MemoServerVersion.tryParse(trimmed);
  if (version == null) return null;
  if (version.suffix.toLowerCase().startsWith('-dev')) return null;
  final newer =
      version > kNewestVerifiedMemoServerVersion &&
      version.major >= 26 &&
      version.major <= 99 &&
      version.minor >= 1 &&
      version.minor <= 12;
  final family = switch ((version.major, version.minor)) {
    (0, 31) => MemoApiVersion.v031,
    (26, 10) => MemoApiVersion.v2610,
    (26, 11) => MemoApiVersion.v26113,
    _ when newer => MemoApiVersion.v26113,
    _ => null,
  };
  if (family == null) return null;
  return MemoServerVersionMatch(
    family: family,
    version: version,
    isUnverifiedNewer: newer,
  );
}

MemoServerVersionMatch? _matchLegacyMemoApiVersion(String trimmed) {
  final match = RegExp(r'^(\d+)\.(\d+)(?:\.(\d+))?$').firstMatch(trimmed);
  if (match == null) return null;
  final major = int.tryParse(match.group(1) ?? '');
  final minor = int.tryParse(match.group(2) ?? '');
  if (major != 0 || minor == null) return null;
  final family = switch (minor) {
    21 => MemoApiVersion.v021,
    22 => MemoApiVersion.v022,
    23 => MemoApiVersion.v023,
    24 => MemoApiVersion.v024,
    25 => MemoApiVersion.v025,
    26 => MemoApiVersion.v026,
    27 => MemoApiVersion.v027,
    28 => MemoApiVersion.v028,
    29 => MemoApiVersion.v029,
    30 when match.group(3) == null || match.group(3) == '0' =>
      MemoApiVersion.v030,
    _ => null,
  };
  if (family == null) return null;
  return MemoServerVersionMatch(
    family: family,
    version: MemoServerVersion.tryParse(trimmed)!,
    isUnverifiedNewer: false,
  );
}

MemoApiVersion? parseMemoApiVersion(String? raw) =>
    matchMemoServerVersion(raw)?.family;

/// The version string a strict client for [family] should route with: the
/// exact [reported] version when it belongs to [family], else the family's
/// canonical [MemoApiVersionX.versionString].
String exactMemoServerVersionFor(MemoApiVersion family, String? reported) {
  final match = matchMemoServerVersion(reported);
  if (match == null || match.family != family) return family.versionString;
  return match.version.toString();
}

String normalizeMemoApiVersion(String? raw) {
  final parsed = parseMemoApiVersion(raw);
  if (parsed == null) return '';
  return parsed.versionString;
}
