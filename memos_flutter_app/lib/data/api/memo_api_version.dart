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

  // These adapters require confirmed metadata and a validated text memo read
  // before account publication; manual fallback is only for older adapters.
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

MemoApiVersion? parseMemoApiVersion(String? raw) {
  final trimmed = (raw ?? '').trim();
  if (trimmed.isEmpty) return null;
  if (trimmed == '26.10.0') return MemoApiVersion.v2610;
  if (trimmed == '26.11.3') return MemoApiVersion.v26113;
  if (trimmed == '0.31.0') return MemoApiVersion.v031;
  final match = RegExp(r'^(\d+)\.(\d+)(?:\.(\d+))?$').firstMatch(trimmed);
  if (match == null) return null;
  final major = int.tryParse(match.group(1) ?? '');
  final minor = int.tryParse(match.group(2) ?? '');
  if (major != 0 || minor == null) return null;
  return switch (minor) {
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
}

String normalizeMemoApiVersion(String? raw) {
  final parsed = parseMemoApiVersion(raw);
  if (parsed == null) return '';
  return parsed.versionString;
}
