import 'package:dio/dio.dart';

import '../models/instance_profile.dart';
import 'memo_api_version.dart';
import 'memos_api.dart';

/// Discovers version metadata without a password, cookie, or access token.
Future<InstanceProfile> discoverMemoApiProfile(Uri baseUrl) async {
  try {
    return await MemosApi.unauthenticated(
      baseUrl,
    ).getInstanceProfile(requireVersion: true);
  } on DioException catch (error) {
    // Bring forward transport failures instead of sending credentials to a URL
    // for which discovery could not establish a connection.
    final status = error.response?.statusCode;
    if (status != 401 && status != 403 && status != 404 && status != 405) {
      rethrow;
    }
    return const InstanceProfile.empty();
  } on FormatException {
    return const InstanceProfile.empty();
  }
}

/// The exact discovered version, its route family, and whether it is newer
/// than every verified release. Null when the metadata is missing or
/// unsupported; [resolveDiscoveredMemoApiVersion] decides admission.
MemoServerVersionMatch? describeDiscoveredMemoServerVersion(
  InstanceProfile profile,
) => matchMemoServerVersion(profile.version);

MemoApiVersion resolveDiscoveredMemoApiVersion(
  InstanceProfile profile, {
  MemoApiVersion? selectedVersion,
}) {
  final raw = profile.version.trim();
  final detected = parseMemoApiVersion(raw);
  if (raw.isNotEmpty && detected == null) {
    throw FormatException(
      'Unsupported server version "$raw". Supported: 0.21.0–0.30.0, 0.31.x, 26.10.x, 26.11.x and newer.',
    );
  }
  if (detected == null &&
      (selectedVersion == null || selectedVersion.requiresVerifiedLogin)) {
    throw const FormatException(
      'Unable to detect backend version. Check server version metadata or select a legacy API version manually.',
    );
  }
  if (detected != null &&
      selectedVersion != null &&
      detected != selectedVersion) {
    throw MemoServerVersionMismatchException(
      reportedVersion: raw,
      detected: detected,
      selected: selectedVersion,
    );
  }
  return selectedVersion ?? detected!;
}
