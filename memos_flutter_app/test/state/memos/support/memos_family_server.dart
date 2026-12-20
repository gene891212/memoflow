import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';

/// One Memos release as the app meets it, with what upstream does at the
/// points creator matching and remote-delete detection read (see
/// openspec/changes/memos-full-compat/upstream-facts.md and the sources it
/// names):
///
/// * a user's `name` and a memo's `creator` are `users/{id}` up to 0.26 and
///   `users/{username}` from 0.27;
/// * a memo is named `memos/{id}` up to 0.23 and `memos/{uid}` from 0.24;
/// * a list returns the viewer's own memos and the public or protected memos
///   of others; a `creator` filter compares with that same resource name;
/// * reading a memo that does not exist answers 404 with gRPC code 5 and
///   `memo not found`; reading another user's private memo answers 403;
///   from 0.27 an archived memo is masked as not found for anyone but its
///   author, a visitor who is not signed in included;
/// * a token the server no longer accepts does not fail a list or a read of
///   a memo: both are public methods and go on as a visitor who is not signed
///   in (public memos only; no archive from 0.27, where a memo that is not
///   public answers 401, and 403 before), while the routes that say who is
///   signed in answer 401;
/// * 26.x serves `/api`, and answers 410 under `/api/v1`;
/// * from 0.31 UpdateMemo refuses an update-mask path it does not know with
///   400 `invalid update path`, and `display_time` with 400 (0.30 ignores an
///   unknown path), CreateMemo never reads the pin of its body
///   (`memo_create_helpers.go` at v0.31.0 and 26.11.3) and takes the create
///   time of the body, and a memo may be placed in a Space, whose members
///   alone may write it: anyone else is refused with a bare 403, and a Space
///   that takes no writes with 400 `memo space is no longer writable`;
/// * comments (§8): up to 26.11.1 `memos/{id}/comments` lists (as `memos`,
///   from 26.10 as `comments`) and creates them, ListMemos leaves them out
///   and the calendar releases refuse a `parent` filter; from 26.11.2 that
///   route is gone, ListMemos lists comments unless the filter says
///   `parent == null`, `parent == "memos/{id}"` lists those of one memo and
///   CreateMemo takes a `parent`. Only a memo's author may change or delete
///   it, a comment included (403 for anyone else).
class MemosFamily {
  const MemosFamily(this.api, this.server);

  final MemoApiVersion api;
  final String server;

  bool get calendar => api.isCalendarTextPilot;
  bool get namesUsersByUsername => api.index >= MemoApiVersion.v027.index;
  bool get namesMemosById => api.index <= MemoApiVersion.v023.index;
  bool get filtersByRowStatus => api.index <= MemoApiVersion.v023.index;
  bool get masksUnreadableArchive => api.index >= MemoApiVersion.v027.index;
  bool get hasSpaces => api.index >= MemoApiVersion.v031.index;
  bool get checksUpdateMask => api.index >= MemoApiVersion.v031.index;

  /// `attachments:upload` exists from 0.31.
  bool get hasChunkedUpload => api.index >= MemoApiVersion.v031.index;

  /// From 0.31 a memo's text may show a managed image of the server only
  /// when that attachment is bound to the memo
  /// (`resolveMemoAttachmentReferences` at v0.31.0, 26.10.0, 26.11.3).
  bool get checksManagedImages => api.index >= MemoApiVersion.v031.index;

  /// The calendar releases serve the per-user usage limits.
  bool get servesUsageLimits => calendar;

  /// The collection 0.23 and 0.24 name attachments by.
  String get attachmentCollection =>
      api.index <= MemoApiVersion.v024.index ? 'resources' : 'attachments';

  /// CreateMemo reads no pin in any of these releases (v0.23.0, v0.25.0,
  /// v0.29.0, v0.30.0, v0.31.0 and the calendar releases were read).
  bool get ignoresPinOnCreate => true;

  /// CreateMemo takes the create time of its body from 0.29.
  bool get takesCreateTimeOnCreate => api.index >= MemoApiVersion.v029.index;
  bool get listsComments =>
      calendar &&
      (MemoServerVersion.tryParse(
                server,
              )?.compareTo(const MemoServerVersion(26, 11, 2)) ??
              -1) >=
          0;
  String get prefix => calendar ? '/api' : '/api/v1';

  @override
  String toString() => server;
}

const kMemosFamilies = <MemosFamily>[
  MemosFamily(MemoApiVersion.v023, '0.23.0'),
  MemosFamily(MemoApiVersion.v025, '0.25.0'),
  MemosFamily(MemoApiVersion.v029, '0.29.0'),
  MemosFamily(MemoApiVersion.v030, '0.30.0'),
  MemosFamily(MemoApiVersion.v031, '0.31.0'),
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];

/// A 26.11 release before 26.11.3. Not in [kMemosFamilies]: the tests of
/// text-memo writes add it to the families they run.
const kMemosFamily26111 = MemosFamily(MemoApiVersion.v26113, '26.11.1');

/// The account the app is signed in to, and another user of the server.
const kOwnerId = 1;
const kOwnerUsername = 'alice';
const kOtherId = 2;
const kOtherUsername = 'bob';

typedef RecordedRequest = ({
  String method,
  String path,
  Map<String, String> query,
  Object? body,
});

class MemosFamilyServer {
  MemosFamilyServer._(this._server, this.family);

  final HttpServer _server;
  final MemosFamily family;

  /// The memos of the server by uid, in list order. `owner` is a user id;
  /// `parent` names the memo a comment belongs to.
  final memos = <String, Map<String, Object?>>{};

  /// Attachments of the server by name, each with the `memo` it belongs to.
  final attachments = <String, Map<String, Object?>>{};

  final requests = <RecordedRequest>[];

  /// The user the app's token belongs to.
  int viewerId = kOwnerId;

  /// The server no longer accepts the app's token: every request is one of a
  /// visitor who is not signed in.
  bool anonymous = false;

  /// The token stops being accepted once this many more requests were
  /// answered with it.
  int? tokenDropsAfter;

  int? get _viewer => anonymous ? null : viewerId;

  /// The owner's username. An account made before 0.27 may have one that is
  /// all digits and is not its id.
  String ownerUsername = kOwnerUsername;

  /// Answers a request itself when it returns true.
  Future<bool> Function(HttpRequest request)? intercept;

  /// Cuts every list page down to this many memos, whatever the app asks.
  int? pageSizeLimit;

  /// Memos no list returns although the server has them.
  final hiddenFromLists = <String>{};

  /// How the server answers a write to a memo that is in a Space, an edit
  /// or a delete: null takes it, 'not_member' refuses it with a bare 403
  /// and 'not_writable' with the 400 a Space that takes no writes gives.
  String? spaceWrites;

  /// Memos whose delete is answered 400 `memo changed or no longer exists`,
  /// as 0.31 and later answer a delete that found the memo and then removed
  /// no row. The memo stays as it is.
  final changedOnDelete = <String>{};

  /// How many more creates the server takes before it answers 429, as the
  /// write limit of 0.31 and later does (120 creates a minute by default);
  /// null is no limit.
  int? createsBeforeRateLimit;

  /// The largest file one upload may carry; null is no limit. The calendar
  /// releases refuse a larger upload by their `upload_bytes` usage limit,
  /// with 429 and an ErrorInfo of reason QUOTA_EXCEEDED
  /// (`server/test/usage_limit_test.go` at 26.11.3). 0.31 refuses it by
  /// `upload_size_limit_mb` with a bare RESOURCE_EXHAUSTED, 429 `file size
  /// exceeds the limit` (`checkUploadSize`, `attachment_service.go` at
  /// v0.31.0); earlier releases with INVALID_ARGUMENT, 400.
  int? uploadBytesLimit;

  /// The most bytes a memo's text may hold; null is no limit. 0.30 and 0.31
  /// refuse longer text with 400 `content too long (max N characters)`;
  /// the calendar releases by their `memo_content_bytes` usage limit (8192
  /// by default), with 429 and an ErrorInfo of reason QUOTA_EXCEEDED and
  /// metric MEMO_CONTENT_BYTES (answers of real 0.30.0, 0.31.0, 26.10.0,
  /// 26.11.2 and 26.11.3 servers, phase 7a).
  int? memoContentLimit;

  /// The largest request body CreateAttachment takes: 256 MiB upstream
  /// (`MaxAPIRequestBytes`, v0.31.0 and the calendar releases). A test
  /// lowers it to stand for a file that does not fit in one request.
  int inlineRequestLimit = 256 << 20;

  /// The chunk size `attachments:upload` answers with.
  int maxChunkSize = 2 << 20;

  /// The bytes of each attachment the server stored, by name.
  final attachmentBytes = <String, List<int>>{};

  final _uploads = <String, Map<String, Object?>>{};

  var _nextId = 1000;

  Uri get baseUrl => Uri.parse('http://127.0.0.1:${_server.port}');

  static Future<MemosFamilyServer> start(MemosFamily family) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final f = MemosFamilyServer._(server, family);
    server.listen(f._handle);
    addTearDown(() => server.close(force: true));
    return f;
  }

  String userName(int id) => family.namesUsersByUsername
      ? 'users/${id == kOwnerId ? ownerUsername : kOtherUsername}'
      : 'users/$id';

  String get ownerName => userName(kOwnerId);

  Map<String, Object?> userJson(int id) => {
    'name': userName(id),
    if (!family.namesUsersByUsername) 'id': id,
    'username': id == kOwnerId ? ownerUsername : kOtherUsername,
    'role': 'USER',
    'displayName': id == kOwnerId ? 'Alice' : 'Bob',
  };

  Map<String, Object?> addMemo(
    String uid, {
    String content = 'body',
    int owner = kOwnerId,
    String visibility = 'PRIVATE',
    String state = 'NORMAL',
    bool pinned = false,
    String? parent,
    String time = '2026-03-13T18:00:00Z',
  }) => memos[uid] = {
    'uid': uid,
    'owner': owner,
    'content': content,
    'visibility': visibility,
    'state': state,
    'pinned': pinned,
    'parent': parent,
    'createTime': time,
    'updateTime': time,
  };

  /// What the release returns for a memo.
  Map<String, Object?> memoJson(Map<String, Object?> memo) {
    final uid = memo['uid'] as String;
    final parent = memo['parent'] as String?;
    return {
      'name': 'memos/$uid',
      if (!family.calendar) 'uid': uid,
      'creator': userName(memo['owner'] as int),
      'content': memo['content'],
      'visibility': memo['visibility'],
      'pinned': memo['pinned'],
      'state': memo['state'],
      if (family.filtersByRowStatus)
        'rowStatus': memo['state'] == 'ARCHIVED' ? 'ARCHIVED' : 'ACTIVE',
      'createTime': memo['createTime'],
      'updateTime': memo['updateTime'],
      'displayTime': memo['createTime'],
      'tags': const <Object?>[],
      if (memo['location'] != null) 'location': memo['location'],
      if (memo['space'] != null) 'space': memo['space'],
      'attachments': [
        for (final attachment in attachments.values)
          if (attachment['memo'] == uid) attachmentJson(attachment),
      ],
      'resources': [
        for (final attachment in attachments.values)
          if (attachment['memo'] == uid) attachmentJson(attachment),
      ],
      'relations': memo['relations'] ?? const <Object?>[],
      'reactions': const <Object?>[],
      if (parent != null) 'parent': 'memos/$parent',
    };
  }

  Map<String, Object?> attachmentJson(Map<String, Object?> attachment) => {
    'name': attachment['name'],
    'filename': attachment['filename'],
    'type': 'text/plain',
    'size': 3,
    'createTime': '2026-03-13T18:00:00Z',
    if (attachment['memo'] != null) 'memo': 'memos/${attachment['memo']}',
  };

  void addAttachment(String name, {required String? memo}) =>
      attachments[name] = {'name': name, 'filename': 'a.txt', 'memo': memo};

  /// [relations] as the server keeps them: each names [uid] as its memo.
  static List<Map<String, Object?>> _relationsOf(
    String uid,
    Object? relations,
  ) => [
    if (relations is List)
      for (final relation in relations.whereType<Map>())
        {
          ...relation.cast<String, Object?>(),
          'memo': {'name': 'memos/$uid'},
        },
  ];

  /// The names of the attachments bound to the memo [uid].
  List<String> boundTo(String uid) => [
    for (final attachment in attachments.values)
      if (attachment['memo'] == uid) attachment['name'] as String,
  ];

  /// The managed images [content] shows, by attachment name.
  Set<String> managedImagesOf(String content) => {
    for (final match in RegExp(
      r'/file/attachments/([^/)\s?#]+)',
    ).allMatches(content))
      'attachments/${match.group(1)}',
  };

  /// The refusal of a memo whose text would be [content] with the
  /// attachments [bound], or null where the release takes it.
  String? _unboundManagedImage(String content, Iterable<String> bound) {
    if (!family.checksManagedImages) return null;
    final names = bound.toSet();
    for (final image in managedImagesOf(content)) {
      if (!names.contains(image)) {
        return 'managed image attachment ${image.split('/').last} '
            'must be bound to the memo';
      }
    }
    return null;
  }

  /// Binds [names] to the memo [uid], in place of what it had. From 0.31 a
  /// file the memo had and no longer names is deleted with that change, as
  /// the server's memo mutation does.
  void _bind(String uid, Iterable<String> names) {
    final kept = names.toSet();
    for (final entry in attachments.entries.toList()) {
      if (entry.value['memo'] != uid) continue;
      if (family.checksManagedImages && !kept.contains(entry.key)) {
        attachments.remove(entry.key);
        attachmentBytes.remove(entry.key);
      } else {
        entry.value['memo'] = null;
      }
    }
    for (final name in names) {
      attachments[name]?['memo'] = uid;
    }
  }

  /// The refusal of a list of attachment [names] naming one the server does
  /// not have: from 0.31 the whole write is refused with 404
  /// `attachment not found: UID` (`prepareMemoAttachments`,
  /// `memo_attachment_service.go`
  /// at v0.31.0, 26.10.0, 26.11.3), or null where the release takes it.
  String? _unknownAttachment(Iterable<String> names) {
    if (!family.checksManagedImages) return null;
    for (final name in names) {
      if (!attachments.containsKey(name)) {
        return 'attachment not found: ${name.split('/').last}';
      }
    }
    return null;
  }

  /// Answers an upload of [size] bytes over [uploadBytesLimit] as this
  /// release does.
  void _refuseUploadSize(
    int size,
    void Function(int http, int code, String message) fail,
    void Function(Object? body) answer429,
  ) {
    if (family.servesUsageLimits) {
      answer429(_quotaExceeded(size));
    } else if (family.checksManagedImages) {
      fail(429, 8, 'file size exceeds the limit');
    } else {
      fail(400, 3, 'file size exceeds the limit');
    }
  }

  /// The names a memo body lists under `attachments` (or `resources`).
  static List<String>? _namesIn(Map<String, Object?> data) {
    final list = data['attachments'] ?? data['resources'];
    if (list is! List) return null;
    return [for (final item in list) (item as Map)['name'] as String];
  }

  /// The answer to a memo whose text is [content] when it is longer than
  /// [memoContentLimit], as the real servers gave it.
  (int, Object?)? _contentRefusal(Object? content) {
    final limit = memoContentLimit;
    if (limit == null || content is! String) return null;
    final size = utf8.encode(content).length;
    if (size <= limit) return null;
    if (!family.servesUsageLimits) {
      return (
        400,
        {
          'code': 3,
          'message': 'content too long (max $limit characters)',
          'details': const <Object?>[],
        },
      );
    }
    return (
      429,
      {
        'code': 8,
        'message': 'quota exceeded',
        'details': [
          {
            '@type': 'type.googleapis.com/google.rpc.ErrorInfo',
            'reason': 'QUOTA_EXCEEDED',
            'domain': 'memos.api',
            'metadata': {
              'limit': '$limit',
              'metric': 'MEMO_CONTENT_BYTES',
              'usage': '$size',
            },
          },
          {
            '@type': 'type.googleapis.com/google.rpc.QuotaFailure',
            'violations': [
              {
                'subject': ownerName,
                'description':
                    'The content is larger than the limit of $limit bytes '
                    'per memo.',
                'apiService': '',
                'quotaMetric': '',
                'quotaId': '',
                'quotaDimensions': <String, Object?>{},
                'quotaValue': '0',
              },
            ],
          },
        ],
      },
    );
  }

  Map<String, Object?> _quotaExceeded(int size) => {
    'code': 8,
    'message': 'quota exceeded',
    'details': [
      {
        '@type': 'type.googleapis.com/google.rpc.ErrorInfo',
        'reason': 'QUOTA_EXCEEDED',
        'domain': 'memos.api',
        'metadata': {
          'metric': 'UPLOAD_BYTES',
          'limit': '$uploadBytesLimit',
          'usage': '$size',
        },
      },
      {
        '@type': 'type.googleapis.com/google.rpc.QuotaFailure',
        'violations': [
          {'subject': ownerName},
        ],
      },
    ],
  };

  Map<String, Object?> _storeAttachment(
    String id,
    Map<String, Object?> data,
    List<int> bytes,
  ) {
    final name = '${family.attachmentCollection}/$id';
    final memo = data['memo'];
    attachments[name] = {
      'name': name,
      'filename': data['filename'] ?? 'a.txt',
      'memo': memo is String && memo.startsWith('memos/')
          ? memo.substring('memos/'.length)
          : null,
    };
    attachmentBytes[name] = bytes;
    return attachmentJson(attachments[name]!);
  }

  bool _viewerMayList(Map<String, Object?> memo) {
    final viewer = _viewer;
    if (viewer == null) {
      // From 0.27 the archive is listed to its author alone.
      if (memo['state'] == 'ARCHIVED' && family.masksUnreadableArchive) {
        return false;
      }
      return memo['visibility'] == 'PUBLIC';
    }
    if (memo['owner'] == viewer) return true;
    if (memo['state'] == 'ARCHIVED') return false;
    return memo['visibility'] == 'PUBLIC' || memo['visibility'] == 'PROTECTED';
  }

  /// The memo paths this server answers, without query.
  Iterable<RecordedRequest> get memoReads => requests.where(
    (r) =>
        r.method == 'GET' &&
        RegExp(r'/memos?/[^/]+$').hasMatch(r.path) &&
        !r.path.endsWith('/memos'),
  );

  Iterable<RecordedRequest> get writes => requests.where(
    (r) =>
        r.method != 'GET' &&
        !r.path.contains('/auth/') &&
        !r.path.endsWith('/auth/status'),
  );

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final query = request.uri.queryParameters;
    // The bytes of a stored file: /file/{attachments|resources}/{id}/{name}.
    final file = RegExp(r'^/file/([^/]+/[^/]+)/').firstMatch(path);
    if (request.method == 'GET' && file != null) {
      final bytes = attachmentBytes[file.group(1)];
      request.response.statusCode = bytes == null ? 404 : 200;
      if (bytes != null) request.response.add(bytes);
      await request.response.close();
      return;
    }
    Object? requestBody;
    var requestBytes = 0;
    if (request.method != 'GET') {
      final bytes = await request.fold<List<int>>(
        <int>[],
        (all, chunk) => all..addAll(chunk),
      );
      requestBytes = bytes.length;
      try {
        requestBody = bytes.isEmpty ? null : jsonDecode(utf8.decode(bytes));
      } catch (_) {
        requestBody = '<${bytes.length} bytes>';
      }
    }
    requests.add((
      method: request.method,
      path: path,
      query: query,
      body: requestBody,
    ));
    final remaining = tokenDropsAfter;
    if (remaining != null) {
      if (remaining <= 0) {
        anonymous = true;
      } else {
        tokenDropsAfter = remaining - 1;
      }
    }
    if (intercept != null && await intercept!(request)) return;
    final viewer = _viewer;

    var status = 200;
    Object? body = <String, Object?>{};
    void fail(int http, int code, String message) {
      status = http;
      body = {'code': code, 'message': message, 'details': const <Object?>[]};
    }

    final prefix = family.prefix;
    if (family.calendar && path.startsWith('/api/v1/')) {
      status = 410;
      body = {'code': 12, 'message': 'API v1 has been removed'};
    } else if (path.endsWith('/instance/profile') ||
        path.endsWith('/workspace/profile')) {
      body = {'version': family.server, 'owner': userName(kOwnerId)};
    } else if (path == '/api/v1/status') {
      body = {
        'profile': {'version': family.server},
      };
    } else if (viewer == null &&
        (path.contains('/auth/') || request.method != 'GET')) {
      fail(401, 16, 'user not authenticated');
    } else if (path == '$prefix/auth/me' ||
        path == '/api/v1/auth/sessions/current') {
      body = {'user': userJson(viewerId)};
    } else if (path == '/api/v1/auth/status') {
      body = userJson(viewerId);
    } else if (RegExp(r'^/api/v1/memo/[^/]+/organizer$').hasMatch(path) &&
        family.namesMemosById) {
      // 0.21 to 0.23 write the pin through this route.
      final memo = memos[path.split('/')[4]];
      if (memo == null || memo['owner'] != viewerId) {
        fail(404, 5, 'memo not found');
      } else {
        memo['pinned'] = (requestBody as Map)['pinned'] == true;
        body = memoJson(memo);
      }
    } else if (path == '$prefix/memos' &&
        request.method == 'GET' &&
        family.calendar &&
        !family.listsComments &&
        (query['filter'] ?? '').contains('parent')) {
      fail(400, 3, 'undeclared reference to parent');
    } else if (path == '$prefix/memos' && request.method == 'GET') {
      body = _list(query);
    } else if (path == '$prefix/memos' && request.method == 'POST') {
      final data = (requestBody as Map).cast<String, Object?>();
      final asked = query['memoId'];
      final uid = family.namesMemosById || asked == null || asked.isEmpty
          ? '${_nextId++}'
          : asked;
      final tooLong = _contentRefusal(data['content']);
      if (createsBeforeRateLimit == 0) {
        fail(429, 8, 'rate limit exceeded');
      } else if (tooLong != null) {
        (status, body) = tooLong;
      } else if (memos.containsKey(uid)) {
        fail(409, 6, 'memo already exists');
      } else {
        if (createsBeforeRateLimit case final left?) {
          createsBeforeRateLimit = left - 1;
        }
        final memo = addMemo(
          uid,
          content: (data['content'] as String?) ?? '',
          owner: viewerId,
          visibility: (data['visibility'] as String?) ?? 'PRIVATE',
          pinned: !family.ignoresPinOnCreate && data['pinned'] == true,
        );
        if (data['location'] != null) memo['location'] = data['location'];
        // Before 26.11.2 a memo's parent is output only.
        final parent = data['parent'];
        if (family.listsComments &&
            parent is String &&
            parent.startsWith('memos/')) {
          memo['parent'] = parent.substring('memos/'.length);
        }
        if (family.takesCreateTimeOnCreate && data['createTime'] is String) {
          memo['createTime'] = data['createTime'];
        }
        final names = _namesIn(data) ?? const <String>[];
        final unknown = _unknownAttachment(names);
        final refusal = _unboundManagedImage(memo['content'] as String, names);
        if (unknown != null) {
          memos.remove(uid);
          fail(404, 5, unknown);
        } else if (refusal != null) {
          memos.remove(uid);
          fail(400, 9, refusal);
        } else {
          _bind(uid, names);
          if (data['relations'] is List) {
            memo['relations'] = _relationsOf(uid, data['relations']);
          }
          body = memoJson(memo);
        }
      }
    } else if (path.startsWith('$prefix/memos/')) {
      final rest = path.substring('$prefix/memos/'.length).split('/');
      final uid = rest.first;
      final memo = memos[uid];
      if (memo == null) {
        fail(404, 5, 'memo not found');
      } else if (rest.length == 2 &&
          rest[1] == 'comments' &&
          !family.listsComments) {
        if (request.method == 'GET') {
          body = {
            family.calendar ? 'comments' : 'memos': [
              for (final comment in memos.values)
                if (comment['parent'] == uid && _viewerMayList(comment))
                  memoJson(comment),
            ],
          };
        } else if (request.method == 'POST') {
          final data = (requestBody as Map).cast<String, Object?>();
          final comment = addMemo(
            '${_nextId++}',
            content: (data['content'] as String?) ?? '',
            owner: viewerId,
            visibility: (data['visibility'] as String?) ?? 'PRIVATE',
            parent: uid,
          );
          body = memoJson(comment);
        } else {
          fail(404, 5, 'Not Found');
        }
      } else if (rest.length == 1 && request.method == 'GET') {
        if (memo['owner'] != viewer &&
            memo['state'] == 'ARCHIVED' &&
            family.masksUnreadableArchive) {
          fail(404, 5, 'memo not found');
        } else if (viewer == null && memo['visibility'] != 'PUBLIC') {
          if (family.masksUnreadableArchive) {
            fail(401, 16, 'user not authenticated');
          } else {
            fail(403, 7, 'permission denied');
          }
        } else if (memo['owner'] != viewer && memo['visibility'] == 'PRIVATE') {
          fail(403, 7, 'permission denied');
        } else {
          body = memoJson(memo);
        }
      } else if (memo['owner'] != viewerId) {
        fail(403, 7, 'permission denied');
      } else if (memo['space'] != null && spaceWrites == 'not_member') {
        fail(403, 7, 'permission denied');
      } else if (memo['space'] != null && spaceWrites == 'not_writable') {
        fail(400, 9, 'memo space is no longer writable');
      } else if (rest.length == 1 &&
          request.method == 'DELETE' &&
          changedOnDelete.contains(uid)) {
        fail(400, 9, 'memo changed or no longer exists');
      } else if (rest.length == 1 && request.method == 'PATCH') {
        final data = (requestBody as Map).cast<String, Object?>();
        final mask = (query['updateMask'] ?? query['update_mask'] ?? '')
            .split(',')
            .map((field) => field.trim())
            .where((field) => field.isNotEmpty)
            .toList();
        const known = {
          'content',
          'visibility',
          'space',
          'pinned',
          'state',
          'create_time',
          'update_time',
          'location',
          'attachments',
          'relations',
        };
        final unknown = family.checksUpdateMask
            ? mask.where((field) => !known.contains(field)).toList()
            : const <String>[];
        if (family.checksUpdateMask && mask.isEmpty) {
          fail(400, 3, 'update mask is required');
        } else if (unknown.contains('display_time')) {
          fail(400, 3, 'display_time is not supported');
        } else if (unknown.isNotEmpty) {
          fail(400, 3, 'invalid update path: ${unknown.first}');
        } else if (mask.contains('content') &&
            _contentRefusal(data['content']) != null) {
          (status, body) = _contentRefusal(data['content'])!;
        } else if (mask.contains('content') || mask.contains('attachments')) {
          final refusal = _unboundManagedImage(
            mask.contains('content')
                ? data['content'] as String? ?? ''
                : memo['content'] as String,
            mask.contains('attachments')
                ? _namesIn(data) ?? const <String>[]
                : boundTo(uid),
          );
          final unknown = mask.contains('attachments')
              ? _unknownAttachment(_namesIn(data) ?? const <String>[])
              : null;
          if (unknown != null) {
            fail(404, 5, unknown);
          } else if (refusal != null) {
            fail(400, 9, refusal);
          }
        }
        for (final field in status == 200 ? mask : const <String>[]) {
          switch (field) {
            case 'content' || 'visibility' || 'pinned' || 'location':
              memo[field] = data[field];
            case 'state':
              memo['state'] = data['state'];
            case 'row_status':
              memo['state'] = data['rowStatus'] == 'ARCHIVED'
                  ? 'ARCHIVED'
                  : 'NORMAL';
            case 'update_time':
              memo['updateTime'] = data['updateTime'];
            case 'create_time':
              memo['createTime'] = data['createTime'];
            case 'relations':
              memo['relations'] = _relationsOf(uid, data['relations']);
            case 'attachments':
              _bind(uid, _namesIn(data) ?? const <String>[]);
          }
        }
        if (status == 200) body = memoJson(memo);
      } else if (rest.length == 1 && request.method == 'DELETE') {
        deleteOnServer(uid);
      } else if (rest.length == 2 &&
          (rest[1] == 'attachments' || rest[1] == 'resources') &&
          request.method == 'PATCH') {
        final data = (requestBody as Map).cast<String, Object?>();
        final names = [
          for (final item in (data[rest[1]] as List? ?? const []))
            (item as Map)['name'] as String,
        ];
        final unknown = _unknownAttachment(names);
        final refusal = _unboundManagedImage(memo['content'] as String, names);
        if (unknown != null) {
          fail(404, 5, unknown);
        } else if (refusal != null) {
          fail(400, 9, refusal);
        } else {
          _bind(uid, names);
        }
      } else if (rest.length == 2 &&
          (rest[1] == 'attachments' || rest[1] == 'resources') &&
          request.method == 'GET') {
        body = {
          rest[1]: [
            for (final name in boundTo(uid)) attachmentJson(attachments[name]!),
          ],
        };
      } else if (rest.length == 2 &&
          rest[1] == 'relations' &&
          request.method == 'PATCH') {
        final data = (requestBody as Map).cast<String, Object?>();
        memo['relations'] = _relationsOf(uid, data['relations']);
      } else {
        fail(404, 5, 'Not Found');
      }
    } else if (path == '$prefix/${family.attachmentCollection}' &&
        request.method == 'POST') {
      final data = (requestBody as Map).cast<String, Object?>();
      final id = query['attachmentId'] ?? query['resourceId'] ?? '${_nextId++}';
      final bytes = base64Decode(data['content'] as String? ?? '');
      final limit = uploadBytesLimit;
      if (requestBytes > inlineRequestLimit) {
        fail(413, 8, 'request body too large');
      } else if (limit != null && bytes.length > limit) {
        _refuseUploadSize(bytes.length, fail, (quota) {
          status = 429;
          body = quota;
        });
      } else if (attachments.containsKey(
        '${family.attachmentCollection}/$id',
      )) {
        fail(409, 6, 'attachment already exists');
      } else {
        body = _storeAttachment(id, data, bytes);
      }
    } else if (path == '$prefix/attachments:upload' &&
        family.hasChunkedUpload &&
        request.method == 'POST') {
      body = _upload((requestBody as Map).cast<String, Object?>(), fail);
      if (body is int) {
        _refuseUploadSize(body as int, fail, (quota) {
          status = 429;
          body = quota;
        });
      }
    } else if (path.startsWith('$prefix/${family.attachmentCollection}/') &&
        request.method == 'DELETE') {
      final name = '${family.attachmentCollection}/${path.split('/').last}';
      final boundMemo = memos[attachments[name]?['memo']];
      if (!attachments.containsKey(name)) {
        fail(404, 5, 'attachment not found');
      } else if (family.checksManagedImages &&
          boundMemo != null &&
          managedImagesOf(boundMemo['content'] as String).contains(name)) {
        // `validateAttachmentDeletionPreflight`, v0.31.0 to 26.11.3.
        fail(
          400,
          9,
          'attachment ${name.split('/').last} is referenced by memo content',
        );
      } else {
        attachments.remove(name);
        attachmentBytes.remove(name);
      }
    } else if (family.servesUsageLimits &&
        RegExp('^$prefix/users/[^/]+/usage\$').hasMatch(path)) {
      body = {
        'name': '${path.substring(prefix.length + 1, path.length - 6)}/usage',
        'memoCount': '${memos.length}',
        'storageBytes': '0',
        'limits': {
          if (uploadBytesLimit != null) 'uploadBytes': '$uploadBytesLimit',
        },
      };
    } else {
      fail(404, 5, 'Not Found');
    }
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await request.response.close();
  }

  /// One request of `attachments:upload` (`upload_session.go` at v0.31.0
  /// and 26.11.3): a spec opens an upload, data at the committed offset is
  /// appended, `finishWrite` stores the attachment. Returns the answer, or
  /// the size of a file the usage limit refuses.
  Object? _upload(
    Map<String, Object?> data,
    void Function(int http, int code, String message) fail,
  ) {
    final spec = data['spec'];
    Map<String, Object?>? session;
    String uploadId;
    if (spec is Map) {
      final total = int.parse('${spec['totalSize']}');
      final limit = uploadBytesLimit;
      if (limit != null && total > limit) return total;
      uploadId = 'upload${_nextId++}';
      session = _uploads[uploadId] = {
        'spec': spec.cast<String, Object?>(),
        'bytes': <int>[],
        'total': total,
      };
    } else {
      uploadId = data['uploadId'] as String? ?? '';
      session = _uploads[uploadId];
      if (session == null) {
        fail(404, 5, 'upload not found');
        return null;
      }
    }
    final bytes = session['bytes'] as List<int>;
    final offset = int.parse('${data['writeOffset'] ?? 0}');
    final chunk = data['data'] is String
        ? base64Decode(data['data'] as String)
        : const <int>[];
    if (chunk.length > maxChunkSize) {
      fail(400, 3, 'chunk too large');
      return null;
    }
    if (offset == bytes.length) {
      bytes.addAll(chunk);
    } else if (offset + chunk.length != bytes.length) {
      fail(400, 9, 'write offset does not match');
      return null;
    }
    if (data['finishWrite'] == true) {
      final total = session['total'] as int;
      if (bytes.length != total) {
        fail(400, 9, 'upload is incomplete');
        return null;
      }
      final spec = session['spec'] as Map<String, Object?>;
      final attachment = (spec['attachment'] as Map).cast<String, Object?>();
      final id = spec['attachmentId'] as String? ?? '${_nextId++}';
      _uploads.remove(uploadId);
      if (attachments.containsKey('attachments/$id')) {
        fail(409, 6, 'attachment already exists');
        return null;
      }
      return {
        'uploadId': uploadId,
        'committedSize': '${bytes.length}',
        'maxChunkSize': '$maxChunkSize',
        'attachment': _storeAttachment(id, attachment, List.of(bytes)),
      };
    }
    return {
      'uploadId': uploadId,
      'committedSize': '${bytes.length}',
      'maxChunkSize': '$maxChunkSize',
    };
  }

  /// DeleteMemo as the release does it (upstream-facts section 2): 0.30
  /// removes direct comments, 0.31 the memo alone, 26.x the whole comment
  /// subtree. Attachments of what is removed go with it.
  void deleteOnServer(String uid) {
    final removed = <String>{uid};
    if (family.calendar) {
      var grew = true;
      while (grew) {
        grew = false;
        for (final memo in memos.values) {
          if (removed.contains(memo['parent']) &&
              removed.add(memo['uid'] as String)) {
            grew = true;
          }
        }
      }
    } else if (family.api != MemoApiVersion.v031) {
      for (final memo in memos.values) {
        if (memo['parent'] == uid) removed.add(memo['uid'] as String);
      }
    }
    memos.removeWhere((key, _) => removed.contains(key));
    attachments.removeWhere((_, value) => removed.contains(value['memo']));
  }

  Map<String, Object?> _list(Map<String, String> query) {
    final filter = query['filter'] ?? '';
    final archived =
        query['state'] == 'ARCHIVED' ||
        RegExp(r'''row_status\s*==\s*["']ARCHIVED["']''').hasMatch(filter);
    final creatorName = RegExp(
      r'''creator\s*==\s*["']([^"']+)["']''',
    ).firstMatch(filter)?.group(1);
    final creatorId = int.tryParse(
      RegExp(r'creator_id\s*==\s*(\d+)').firstMatch(filter)?.group(1) ?? '',
    );
    final parent = query['parent'];
    final commentsOf = family.listsComments
        ? RegExp(r'parent == "memos/([^"]+)"').firstMatch(filter)?.group(1)
        : null;
    final topLevelOnly =
        !family.listsComments || filter.contains('parent == null');
    final scoped = creatorName != null || creatorId != null || parent != null;
    final visible = <Map<String, Object?>>[];
    for (final memo in memos.values) {
      if ((memo['state'] == 'ARCHIVED') != archived) continue;
      if (hiddenFromLists.contains(memo['uid'])) continue;
      if (topLevelOnly && memo['parent'] != null) continue;
      if (commentsOf != null && memo['parent'] != commentsOf) continue;
      if (!_viewerMayList(memo)) continue;
      final creator = userName(memo['owner'] as int);
      if (creatorName != null && creator != creatorName) continue;
      if (creatorId != null && memo['owner'] != creatorId) continue;
      if (parent != null && creator != parent) continue;
      // 0.23 returns private memos only to a list scoped to their creator.
      if (family.filtersByRowStatus &&
          !scoped &&
          memo['visibility'] == 'PRIVATE') {
        continue;
      }
      visible.add(memo);
    }
    final asked =
        int.tryParse(query['pageSize'] ?? query['page_size'] ?? '') ?? 50;
    final size = pageSizeLimit == null || pageSizeLimit! > asked
        ? asked
        : pageSizeLimit!;
    final offset =
        int.tryParse(query['pageToken'] ?? query['page_token'] ?? '') ?? 0;
    final page = visible.skip(offset).take(size).toList();
    final next = offset + page.length;
    return {
      'memos': [for (final memo in page) memoJson(memo)],
      'nextPageToken': next < visible.length ? '$next' : '',
    };
  }
}

class RealHttp extends HttpOverrides {}
