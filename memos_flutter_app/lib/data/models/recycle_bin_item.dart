import 'dart:convert';

import 'attachment.dart';
import 'local_memo.dart';

enum RecycleBinItemType { memo, attachment }

class RecycleBinItem {
  const RecycleBinItem({
    required this.id,
    required this.type,
    required this.memoUid,
    required this.summary,
    required this.deletedTime,
    required this.expireTime,
    required this.payload,
  });

  final int id;
  final RecycleBinItemType type;
  final String memoUid;
  final String summary;
  final DateTime deletedTime;
  final DateTime expireTime;
  final Map<String, dynamic> payload;

  /// An entry that is kept until the user removes it is never expired,
  /// whatever date its row carries.
  bool get isExpired => !keptUntilRemoved && DateTime.now().isAfter(expireTime);

  /// How long an entry the user made is kept.
  static const Duration retention = Duration(days: 30);

  /// The `expire_time` of an entry that has no expiry: the last second of
  /// the year 9999, UTC.
  static const int noExpiryMs = 253402300799000;

  /// `origin` of an entry sync made because an exact read of the memo said
  /// the server no longer has it. Nothing was sent to the server for it, and
  /// its attachments are the server's records, not files copied here.
  static const String originRemoteDelete = 'remote_delete';

  /// In the payload of such an entry: the rows of other tables that went
  /// with the memo's row, by table, to be put back when the memo returns.
  static const String keptRowsKey = 'kept_rows';

  bool get removedByServer => payload['origin'] == originRemoteDelete;

  /// The user did not delete this memo: the app never removes the entry on
  /// its own. Only deleting it for good, or emptying the bin, does.
  bool get keptUntilRemoved => removedByServer;

  /// The memo of a recycle-bin entry, as restoring the entry reads it.
  static Map<String, dynamic> memoPayload(
    LocalMemo memo, {
    List<Attachment>? attachments,
  }) => <String, dynamic>{
    'uid': memo.uid,
    'content': memo.content,
    'visibility': memo.visibility,
    'pinned': memo.pinned,
    'state': memo.state,
    'create_time': memo.createTime.toUtc().millisecondsSinceEpoch ~/ 1000,
    'update_time': memo.updateTime.toUtc().millisecondsSinceEpoch ~/ 1000,
    'tags': memo.tags,
    'location': memo.location?.toJson(),
    'relation_count': memo.relationCount,
    'attachments': (attachments ?? memo.attachments)
        .map((item) => item.toJson())
        .toList(growable: false),
  };

  /// The line a recycle-bin entry shows for a memo.
  static String memoSummary(String content) {
    final normalized = content.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (normalized.isEmpty) return '(empty)';
    const max = 80;
    if (normalized.length <= max) return normalized;
    return '${normalized.substring(0, max - 3)}...';
  }

  factory RecycleBinItem.fromDb(Map<String, dynamic> row) {
    int readInt(dynamic value) {
      if (value is int) return value;
      if (value is num) return value.toInt();
      if (value is String) return int.tryParse(value.trim()) ?? 0;
      return 0;
    }

    RecycleBinItemType parseType(String raw) {
      final normalized = raw.trim().toLowerCase();
      if (normalized == 'attachment') return RecycleBinItemType.attachment;
      return RecycleBinItemType.memo;
    }

    final rawPayload = (row['payload_json'] as String?) ?? '{}';
    Map<String, dynamic> payload = const <String, dynamic>{};
    try {
      final decoded = jsonDecode(rawPayload);
      if (decoded is Map) {
        payload = decoded.cast<String, dynamic>();
      }
    } catch (_) {}

    final deletedMs = readInt(row['deleted_time']);
    final expireMs = readInt(row['expire_time']);

    return RecycleBinItem(
      id: readInt(row['id']),
      type: parseType((row['item_type'] as String?) ?? ''),
      memoUid: (row['memo_uid'] as String?) ?? '',
      summary: (row['summary'] as String?) ?? '',
      deletedTime: DateTime.fromMillisecondsSinceEpoch(
        deletedMs,
        isUtc: true,
      ).toLocal(),
      expireTime: DateTime.fromMillisecondsSinceEpoch(
        expireMs,
        isUtc: true,
      ).toLocal(),
      payload: payload,
    );
  }
}
