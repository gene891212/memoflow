import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../application/sync/sync_error.dart';
import '../../data/api/memo_api_version.dart';
import '../../data/api/memos_pilot_writes.dart';
import '../../data/api/memos_quota_error.dart';
import '../../data/db/app_database.dart';
import '../../data/models/local_memo.dart';

const int remoteMemoMaxCharsDefault = 8192;

bool get isNativeAndroidMemoClient =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// Whether a fetch of a single memo from a server that reports
/// [serverVersion] must leave a memo with unsent work alone: the calendar
/// (26.x) releases, where such a fetch can complete while a draft of the
/// same memo arrives.
bool keepsUnsentMemoOverFetched(String? serverVersion) =>
    parseMemoApiVersion(serverVersion)?.isCalendarTextPilot == true;

/// Whether the memo [uid] has work the server has not taken yet: a row that
/// is not synced, or a queued task.
Future<bool> hasUnsentMemoWork(AppDatabase db, String uid) async {
  final row = await db.getMemoByUid(uid);
  return (row != null && row['sync_state'] != 0) ||
      await db.hasPendingOutboxTaskForMemo(uid);
}

/// A memo write the app does not send to a server family yet although the
/// server would take it. Thrown before anything is saved or queued; the
/// feature layer picks the message.
enum MemoWriteNotAvailable { attachments, relations, location }

class MemoWriteNotAvailableError extends UnsupportedError {
  MemoWriteNotAvailableError({required this.write, required this.serverVersion})
    : super(
        'This change is not available on Memos $serverVersion servers yet '
        '(${write.name}).',
      );

  final MemoWriteNotAvailable write;
  final String serverVersion;
}

/// Whether the released app sends [write] to a server that reports
/// [serverVersion], for code that has no API client at hand. It says what
/// `MemosApi.allowsWrite` says for a client built for that server with
/// [MemosPilotWrites.released].
bool releasedAppSendsMemoWrite(String? serverVersion, MemosPilotWrite write) {
  final family = parseMemoApiVersion(serverVersion);
  final switched =
      family?.isCalendarTextPilot == true ||
      write == MemosPilotWrite.chunkedUpload;
  return !switched || MemosPilotWrites.released.allows(write);
}

/// Whether the app edits memos shared with a Space (SPACE) on a server that
/// reports [serverVersion]: the calendar (26.x) releases, where every
/// platform names in a write only the fields the user changed, so an edit
/// never names the memo's audience or Space. 0.31, which has Spaces too,
/// keeps such a memo read-only, as before. A SPACE memo is never deleted or
/// restored by the app, and the app never makes a memo SPACE.
bool appEditsSpaceMemos(String? serverVersion) =>
    parseMemoApiVersion(serverVersion)?.isCalendarTextPilot == true;

/// Whether a memo's text and its attachment list go to a server that
/// reports [serverVersion] together, after the memo's new files: 0.31 and
/// the calendar releases. Those servers refuse a text that shows a managed
/// image not bound to the memo, and the delete of a file the text still
/// shows (v0.31.0 to 26.11.3), so neither may go first. A version that
/// names no supported family, and every older family, keep their order:
/// the edit, then its uploads, then its deletes.
bool sendsMemoTextWithItsFiles(String? serverVersion) =>
    parseMemoApiVersion(serverVersion)?.usesGuardedTextWrites == true;

/// [tasks] of one memo, in the order a server that reports [serverVersion]
/// takes them. Where [sendsMemoTextWithItsFiles], the uploads go before the
/// first edit that waits for them, and that edit writes the attachment list
/// with the memo once they are done; its deletes stay after it.
List<Map<String, Object?>> orderMemoTasksForServer(
  List<Map<String, Object?>> tasks, {
  required String? serverVersion,
}) {
  if (!sendsMemoTextWithItsFiles(serverVersion)) return tasks;
  const pendingKey = 'has_pending_attachments';
  final edit = tasks.indexWhere((task) {
    final payload = task['payload'];
    return task['type'] == 'update_memo' &&
        payload is Map &&
        payload[pendingKey] == true;
  });
  if (edit < 0) return tasks;
  final uploads = [
    for (final task in tasks.skip(edit + 1))
      if (task['type'] == 'upload_attachment') task,
  ];
  final waiting = Map<String, Object?>.from(tasks[edit]['payload'] as Map)
    ..remove(pendingKey)
    ..['sync_attachments'] = true;
  return [
    ...tasks.take(edit),
    ...uploads,
    {...tasks[edit], 'payload': waiting},
    for (final task in tasks.skip(edit + 1))
      if (task['type'] != 'upload_attachment') task,
  ];
}

/// Whether the body of a memo waits for its inline attachment uploads on a
/// server that reports [serverVersion] instead of being rewritten from them
/// automatically: 0.31, the calendar releases, and a version that names no
/// supported family.
bool pausesInlineAttachmentSync(String? serverVersion) {
  final family = parseMemoApiVersion(serverVersion);
  return family == null || family.usesGuardedTextWrites;
}

/// Whether the queue of a server that reports [serverVersion] kept the
/// guarded rules until its text writes were released: 0.31 and the calendar
/// releases. A task an earlier build queued there is still sent by those
/// rules, and a queued location keeps their protection.
bool hadGuardedMemoQueueRules(String? serverVersion) =>
    parseMemoApiVersion(serverVersion)?.usesGuardedTextWrites == true;

/// Whether the queue of a server that reports [serverVersion] keeps the rules
/// of the build before field intents instead of recording which fields a
/// task still owes.
///
/// Two kinds of server do:
///
/// * a version that names no supported family: nothing is known about what
///   such a server accepts, and the guarded rules send less;
/// * 0.31 on every client but Android, as before location writes were
///   switched on everywhere: those rules confirm a queued location from the
///   server's answer even when the server leaves the location of a mixed
///   write unchanged, and recover one that was not confirmed. Field intents
///   send the same requests to a server that applies what it is sent, but
///   do not retire the older tasks such a recovery retires.
///
/// 0.31 on Android and the calendar releases on every platform record field
/// intents like every older family, and send locations under them.
///
/// Every place that chooses between the two sets of rules asks here, so that
/// the code that queues a task and the code that sends it cannot disagree.
bool keepsGuardedMemoQueueRules(String? serverVersion) {
  final family = parseMemoApiVersion(serverVersion);
  if (family == null) return true;
  return family.usesGuardedTextWrites &&
      !family.isCalendarTextPilot &&
      !isNativeAndroidMemoClient;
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
  // The calendar releases refuse it by a usage limit, not in words.
  if (isMemosMemoContentQuotaExceeded(errorOrRawText)) return true;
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
