import 'content_fingerprint.dart';
import 'attachment.dart';
import 'memo_relation.dart';
import 'memo_location.dart';
import 'reaction.dart';

class Memo {
  const Memo({
    required this.name,
    required this.creator,
    required this.content,
    required this.contentFingerprint,
    required this.visibility,
    required this.pinned,
    required this.state,
    required this.createTime,
    required this.updateTime,
    required this.tags,
    required this.attachments,
    this.displayTime,
    this.location,
    this.relations = const [],
    this.reactions = const [],
    this.isTopLevel = true,
    this.isReply = false,
    this.parent,
    this.commentCount,
    this.space,
  });

  final String name;
  final String creator;
  final String content;
  final String contentFingerprint;
  final String visibility;
  final bool pinned;
  final String state;
  final DateTime createTime;
  final DateTime updateTime;
  final DateTime? displayTime;
  final MemoLocation? location;
  final List<String> tags;
  final List<Attachment> attachments;
  final List<MemoRelation> relations;
  final List<Reaction> reactions;

  /// False whenever the server sent a `parent` key at all, even null, empty
  /// or malformed: callers use it to avoid caching a possible reply.
  final bool isTopLevel;

  /// True only when `parent` names a memo (a non-empty string): callers use
  /// it to drop replies without ever dropping a top-level memo serialised
  /// with `"parent": ""` or `null`.
  final bool isReply;

  /// The memo this one comments on (`memos/{id}`), when [isReply].
  final String? parent;

  /// Comments directly on this memo that the caller can read. Null when the
  /// server does not report it (before 26.11.2).
  final int? commentCount;

  /// The Space the memo is placed in (`spaces/{space}`), if any. Placement
  /// is separate from [visibility]: a private memo may be placed in a Space.
  final String? space;

  bool get isInSpace => space != null;

  MemoAudience get audience => memoAudienceOf(visibility);

  String get uid =>
      name.startsWith('memos/') ? name.substring('memos/'.length) : name;

  factory Memo.fromJson(Map<String, dynamic> json) {
    final content = (json['content'] as String?) ?? '';
    final contentFingerprint = computeContentFingerprint(content);
    return Memo(
      name: (json['name'] as String?) ?? '',
      creator: (json['creator'] as String?) ?? '',
      content: content,
      contentFingerprint: contentFingerprint,
      visibility: (json['visibility'] as String?) ?? 'PRIVATE',
      pinned: (json['pinned'] as bool?) ?? false,
      state: (json['state'] as String?) ?? 'NORMAL',
      createTime: _parseTime(json['createTime']),
      updateTime: _parseTime(json['updateTime']),
      displayTime: _parseOptionalTime(
        json['displayTime'] ?? json['display_time'],
      ),
      location: _parseLocation(json['location']),
      tags: _parseStringList(json['tags']),
      attachments: _parseAttachmentList(
        json['attachments'] ?? json['resources'],
      ),
      relations: _parseRelations(json['relations']),
      reactions: _parseReactions(json['reactions']),
      // The tagged gateway omits the optional parent for top-level memos.
      // A present but malformed parent is not evidence of a top-level memo.
      isTopLevel: !json.containsKey('parent'),
      isReply:
          json['parent'] is String &&
          (json['parent'] as String).trim().isNotEmpty,
      parent: _parseResourceName(json['parent']),
      commentCount: _parseCount(json['commentCount'] ?? json['comment_count']),
      space: _parseResourceName(json['space']),
    );
  }

  // A resource name, or null when absent, empty or not a string.
  static String? _parseResourceName(dynamic v) {
    if (v is! String) return null;
    final trimmed = v.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static int? _parseCount(dynamic v) {
    if (v is int) return v < 0 ? null : v;
    if (v is String) {
      final parsed = int.tryParse(v.trim());
      return parsed == null || parsed < 0 ? null : parsed;
    }
    return null;
  }

  Map<String, dynamic> toJson() {
    return {
      'name': name,
      'creator': creator,
      'content': content,
      'visibility': visibility,
      'pinned': pinned,
      'state': state,
      'createTime': createTime.toUtc().toIso8601String(),
      'updateTime': updateTime.toUtc().toIso8601String(),
      if (displayTime != null)
        'displayTime': displayTime!.toUtc().toIso8601String(),
      if (location != null) 'location': location!.toJson(),
      'tags': tags,
      'attachments': attachments.map((a) => a.toJson()).toList(),
      'relations': relations
          .map(
            (r) => {
              'memo': {'name': r.memo.name, 'snippet': r.memo.snippet},
              'relatedMemo': {
                'name': r.relatedMemo.name,
                'snippet': r.relatedMemo.snippet,
              },
              'type': r.type,
            },
          )
          .toList(),
      'reactions': reactions.map((r) => r.toJson()).toList(),
    };
  }

  static DateTime _parseTime(dynamic v) {
    if (v is String && v.isNotEmpty) {
      return DateTime.tryParse(v) ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    }
    return DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  }

  static List<String> _parseStringList(dynamic v) {
    if (v is List) {
      return v.whereType<String>().toList(growable: false);
    }
    return const [];
  }

  static List<Attachment> _parseAttachmentList(dynamic v) {
    if (v is List) {
      return v
          .whereType<Map>()
          .map((e) => Attachment.fromJson(e.cast<String, dynamic>()))
          .toList(growable: false);
    }
    return const [];
  }

  static DateTime? _parseOptionalTime(dynamic v) {
    if (v is String && v.isNotEmpty) {
      return DateTime.tryParse(v);
    }
    return null;
  }

  static List<MemoRelation> _parseRelations(dynamic v) {
    if (v is List) {
      return v
          .whereType<Map>()
          .map((e) => MemoRelation.fromJson(e.cast<String, dynamic>()))
          .toList(growable: false);
    }
    return const [];
  }

  static List<Reaction> _parseReactions(dynamic v) {
    if (v is List) {
      return v
          .whereType<Map>()
          .map((e) => Reaction.fromJson(e.cast<String, dynamic>()))
          .toList(growable: false);
    }
    return const [];
  }

  static MemoLocation? _parseLocation(dynamic v) {
    if (v is Map) {
      return MemoLocation.fromJson(v.cast<String, dynamic>());
    }
    return null;
  }
}

/// Who may read a memo, as far as this app understands the server's
/// `visibility`. [unknown] is a value the app does not know, or none: show
/// it as unknown, never as private or public.
enum MemoAudience { private, protected, public, space, unknown }

MemoAudience memoAudienceOf(String? visibility) =>
    switch (visibility?.trim().toUpperCase()) {
      'PRIVATE' => MemoAudience.private,
      'PROTECTED' => MemoAudience.protected,
      'PUBLIC' => MemoAudience.public,
      'SPACE' => MemoAudience.space,
      _ => MemoAudience.unknown,
    };
