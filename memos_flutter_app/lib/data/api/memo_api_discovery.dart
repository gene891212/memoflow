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

MemoApiVersion resolveDiscoveredMemoApiVersion(
  InstanceProfile profile, {
  MemoApiVersion? selectedVersion,
}) {
  final raw = profile.version.trim();
  final detected = parseMemoApiVersion(raw);
  if (raw.isNotEmpty && detected == null) {
    throw FormatException(
      'Unsupported server version "$raw". Supported: 0.21.0–0.31.0, 26.10.0, 26.11.3.',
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
    throw FormatException(
      'Server reports ${detected.versionString}, not ${selectedVersion.versionString}.',
    );
  }
  return selectedVersion ?? detected!;
}
