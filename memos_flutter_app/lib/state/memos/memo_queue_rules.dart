import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/db/update_memo_outbox_payload.dart';
import '../system/session_provider.dart';
import 'memo_sync_constraints.dart';

/// Whether the current account's queue keeps the rules of the guarded
/// families, by the version the session routes its requests with. Code that
/// queues, retries or restores a memo asks here; the sync worker asks
/// [keepsGuardedMemoQueueRules] with the version its own client routes with.
bool requiresItemScopedOutboxRetry(Ref ref) {
  final account = ref.read(appSessionProvider).valueOrNull?.currentAccount;
  if (account == null) return false;
  try {
    final version = ref
        .read(appSessionProvider.notifier)
        .resolveEffectiveServerVersionForAccount(account: account);
    return keepsGuardedMemoQueueRules(version);
  } on FormatException {
    return true; // A missing route is not evidence of legacy behavior.
  }
}

/// Whether [row], a task of the queue, is an update queued under the guarded
/// rules of the current account's server: a snapshot that names no intent
/// format. Such a task is retried as it is, and the sync worker still sends
/// it by the guarded rules; read by the rules of the other families it
/// would send an audience nobody chose to send.
bool isUpdateQueuedUnderGuardedRules(Ref ref, Map<String, dynamic>? row) {
  if (row == null || row['type'] != 'update_memo') return false;
  final account = ref.read(appSessionProvider).valueOrNull?.currentAccount;
  if (account == null) return false;
  try {
    final version = ref
        .read(appSessionProvider.notifier)
        .resolveEffectiveServerVersionForAccount(account: account);
    if (!hadGuardedMemoQueueRules(version)) return false;
  } on FormatException {
    return true;
  }
  final raw = row['payload'];
  if (raw is! String) return true;
  try {
    final payload = jsonDecode(raw);
    return payload is! Map ||
        UpdateMemoOutboxPayload.isSnapshotWithoutFormat(
          payload.cast<String, dynamic>(),
        );
  } on FormatException {
    return true;
  }
}
