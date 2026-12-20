import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../application/sync/sync_error.dart';
import '../../data/api/memo_api_version.dart';
import '../../data/db/app_database.dart';
import '../../data/models/local_memo.dart';

const int remoteMemoMaxCharsDefault = 8192;

bool get isNativeAndroidMemoClient =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// The calendar (26.x) pilot and its write restrictions apply on every
/// platform that can sign in to those servers, not only Android (the name
/// predates sign-in on the other platforms).
bool isCalendarAndroidPilot(String? serverVersion) =>
    parseMemoApiVersion(serverVersion)?.isCalendarTextPilot == true;

StateError calendarReadOnlyError() => StateError(
  'Only new private text notes sync to this server. Existing drafts are retained.',
);

Future<bool> hasCalendarDraft(AppDatabase db, String uid) async {
  final row = await db.getMemoByUid(uid);
  return (row != null && row['sync_state'] != 0) ||
      await db.hasPendingOutboxTaskForMemo(uid);
}

const calendarPrivateCreateKey = 'calendar_private_create';

bool isCalendarPrivateText(String content) =>
    content.trim().isNotEmpty &&
    !RegExp(
      r'!\[|<\s*(img|video|audio|object|iframe)\b|(?:file|content|data):',
      caseSensitive: false,
    ).hasMatch(content);

/// The guarded text pilot rules (paused location writes, no inferred cleanup,
/// view-only restore). On 0.31 they apply to the Android client only, as
/// before. On the calendar (26.x) families they apply on every platform, so
/// no platform is less restricted there than Android.
bool isV031AndroidTextPilot(String? serverVersion) {
  final family = parseMemoApiVersion(serverVersion);
  if (family == null || !family.usesGuardedTextWrites) return false;
  return family.isCalendarTextPilot || isNativeAndroidMemoClient;
}

/// Whether the queue of a server that reports [serverVersion] keeps the rules
/// of the guarded families (v0.31 and the calendar releases) instead of
/// recording which fields a task still owes.
///
/// A version that names no supported family counts as guarded: nothing is
/// known about what such a server accepts, and the guarded rules send less.
/// Every place that chooses between the two sets of rules asks here, so that
/// the code that queues a task and the code that sends it cannot disagree.
bool keepsGuardedMemoQueueRules(String? serverVersion) {
  final family = parseMemoApiVersion(serverVersion);
  return family == null || family.usesGuardedTextWrites;
}

/// Whether a server that reports [serverVersion] changes a memo's creation
/// time on request: 0.26 and later, as `supportsMemoCreateTimeUpdate` of the
/// API client says once a client exists. Where tasks are queued none does.
bool serverTakesMemoTimeAdjustment(String? serverVersion) {
  final family = parseMemoApiVersion(serverVersion);
  return family != null && family.index >= MemoApiVersion.v026.index;
}

/// Queued text may only be sent to the known audience saved in that task.
/// Metadata-only tasks may omit an audience, but cannot target Space memos.
bool allowsV031QueuedMemoUpdate({
  required bool sendsContent,
  required Object? expectedVisibility,
  required String? remoteVisibility,
}) {
  if (!const {'PRIVATE', 'PROTECTED', 'PUBLIC'}.contains(remoteVisibility)) {
    return false;
  }
  if (!sendsContent && expectedVisibility == null) return true;
  return expectedVisibility is String && expectedVisibility == remoteVisibility;
}

typedef MemoSyncMutationPolicy = ({
  bool allowRemoteSync,
  String? lastError,
  int syncState,
});

int? tryParseRemoteMemoLengthLimit(Object errorOrRawText) {
  final normalized = _normalizeRemoteMemoErrorText(errorOrRawText);
  if (normalized.isEmpty) return null;
  for (final pattern in <RegExp>[
    RegExp(
      r'max(?:imum)?\s*(?:length\s*)?(?:is\s*)?(\d+)',
      caseSensitive: false,
    ),
    RegExp(r'(\d+)\s*characters', caseSensitive: false),
    RegExp(r'limit(?:ed)?\s*(?:to\s*)?(\d+)', caseSensitive: false),
  ]) {
    final match = pattern.firstMatch(normalized);
    final parsed = match == null ? null : int.tryParse(match.group(1) ?? '');
    if (parsed != null && parsed > 0) {
      return parsed;
    }
  }
  return null;
}

bool looksLikeRemoteMemoTooLongError(Object errorOrRawText) {
  final normalized = _normalizeRemoteMemoErrorText(
    errorOrRawText,
  ).toLowerCase();
  if (normalized.isEmpty) return false;
  return normalized.contains('content too long') ||
      normalized.contains('exceeds the maximum') ||
      normalized.contains('maximum length') ||
      normalized.contains('memo too long') ||
      (normalized.contains('limit') && normalized.contains('characters'));
}

String buildRemoteMemoTooLongUserMessage({
  int? maxChars,
  bool includeFallback = true,
}) {
  final primary = maxChars != null && maxChars > 0
      ? 'The current server limit is $maxChars characters. Increase the server memo length limit and retry.'
      : 'This server limits memo length. Increase the server memo length limit and retry.';
  if (!includeFallback) {
    return primary;
  }
  return '$primary If you cannot change the server, shorten this memo and retry.';
}

Future<bool> guardMemoContentForRemoteSync({
  required AppDatabase db,
  required bool enabled,
  required String memoUid,
  required String content,
}) async {
  final normalizedMemoUid = memoUid.trim();
  if (normalizedMemoUid.isEmpty) return true;
  if (!await shouldAllowMemoRemoteSync(db: db, memoUid: normalizedMemoUid)) {
    return false;
  }
  if (!enabled) return true;
  db.hashCode;
  content.length;
  return true;
}

MemoSyncMutationPolicy resolveMemoSyncMutationPolicy({
  required String? currentLastError,
  int syncStateWhenRemoteSyncAllowed = 1,
  String? lastErrorWhenRemoteSyncAllowed,
}) {
  final normalizedLastError = currentLastError?.trim();
  if (isLocalOnlySyncPausedError(normalizedLastError)) {
    return (
      allowRemoteSync: false,
      lastError: normalizedLastError,
      syncState: SyncState.error.index,
    );
  }
  return (
    allowRemoteSync: true,
    lastError: lastErrorWhenRemoteSyncAllowed,
    syncState: syncStateWhenRemoteSyncAllowed,
  );
}

Future<bool> shouldAllowMemoRemoteSync({
  required AppDatabase db,
  required String memoUid,
}) async {
  final normalizedMemoUid = memoUid.trim();
  if (normalizedMemoUid.isEmpty) return true;
  final row = await db.getMemoByUid(normalizedMemoUid);
  final currentLastError = row?['last_error'] as String?;
  return !isLocalOnlySyncPausedError(currentLastError);
}

String _normalizeRemoteMemoErrorText(Object value) {
  final parts = <String>[];
  void addPart(Object? part) {
    final text = part?.toString().trim() ?? '';
    if (text.isNotEmpty) {
      parts.add(text);
    }
  }

  addPart(value);
  if (value is DioException) {
    addPart(value.message);
    addPart(value.error);
    addPart(_extractDioErrorMessage(value.response?.data));
  }
  return parts.join(' | ');
}

String? _extractDioErrorMessage(Object? data) {
  if (data == null) return null;
  if (data is String) return data;
  if (data is Map) {
    final message = data['message'];
    if (message is String && message.trim().isNotEmpty) {
      return message;
    }
  }
  return data.toString();
}
