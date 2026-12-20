/// What one user has stored on the server and the limits in effect for
/// that user (`users/{user}/usage`, 26.10 and later).
class UserUsage {
  const UserUsage({
    required this.name,
    required this.memoCount,
    required this.storageBytes,
    required this.limits,
  });

  factory UserUsage.fromJson(Map<String, dynamic> json) {
    final limits = json['limits'];
    return UserUsage(
      name: (json['name'] as String?) ?? '',
      memoCount: _readInt(json['memoCount'] ?? json['memo_count']) ?? 0,
      storageBytes:
          _readInt(json['storageBytes'] ?? json['storage_bytes']) ?? 0,
      limits: limits is Map
          ? UserUsageLimits.fromJson(limits.cast<String, dynamic>())
          : const UserUsageLimits(),
    );
  }

  final String name;

  /// Memos the user created, including comments and archived memos.
  final int memoCount;

  /// Total size of the user's uploads.
  final int storageBytes;

  final UserUsageLimits limits;
}

/// A null limit is unlimited: the server leaves it unset or sends 0.
class UserUsageLimits {
  const UserUsageLimits({
    this.memoCount,
    this.memoContentBytes,
    this.storageBytes,
    this.uploadBytes,
  });

  factory UserUsageLimits.fromJson(Map<String, dynamic> json) {
    int? limit(String camel, String snake) {
      final value = _readInt(json[camel] ?? json[snake]);
      return value == null || value <= 0 ? null : value;
    }

    return UserUsageLimits(
      memoCount: limit('memoCount', 'memo_count'),
      memoContentBytes: limit('memoContentBytes', 'memo_content_bytes'),
      storageBytes: limit('storageBytes', 'storage_bytes'),
      uploadBytes: limit('uploadBytes', 'upload_bytes'),
    );
  }

  /// Memos the user may have created.
  final int? memoCount;

  /// UTF-8 size of one memo's content.
  final int? memoContentBytes;

  /// Total size of the user's uploads.
  final int? storageBytes;

  /// Size of one uploaded file.
  final int? uploadBytes;
}

// int64 fields arrive as JSON strings.
int? _readInt(Object? value) {
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim());
  return null;
}
