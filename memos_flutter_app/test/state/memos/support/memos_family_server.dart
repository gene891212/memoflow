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
/// * 26.x serves `/api`, and answers 410 under `/api/v1`.
class MemosFamily {
  const MemosFamily(this.api, this.server);

  final MemoApiVersion api;
  final String server;

  bool get calendar => api.isCalendarTextPilot;
  bool get namesUsersByUsername => api.index >= MemoApiVersion.v027.index;
  bool get namesMemosById => api.index <= MemoApiVersion.v023.index;
  bool get filtersByRowStatus => api.index <= MemoApiVersion.v023.index;
  bool get masksUnreadableArchive => api.index >= MemoApiVersion.v027.index;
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
      'attachments': [
        for (final attachment in attachments.values)
          if (attachment['memo'] == uid) attachmentJson(attachment),
      ],
      'resources': [
        for (final attachment in attachments.values)
          if (attachment['memo'] == uid) attachmentJson(attachment),
      ],
      'relations': const <Object?>[],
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

  void addAttachment(String name, {required String memo}) =>
      attachments[name] = {'name': name, 'filename': 'a.txt', 'memo': memo};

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
    Object? requestBody;
    if (request.method != 'GET') {
      final bytes = await request.fold<List<int>>(
        <int>[],
        (all, chunk) => all..addAll(chunk),
      );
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
    } else if (path == '$prefix/memos' && request.method == 'GET') {
      body = _list(query);
    } else if (path == '$prefix/memos' && request.method == 'POST') {
      final data = (requestBody as Map).cast<String, Object?>();
      final asked = query['memoId'];
      final uid = family.namesMemosById || asked == null || asked.isEmpty
          ? '${_nextId++}'
          : asked;
      if (memos.containsKey(uid)) {
        fail(409, 6, 'memo already exists');
      } else {
        final memo = addMemo(
          uid,
          content: (data['content'] as String?) ?? '',
          owner: viewerId,
          visibility: (data['visibility'] as String?) ?? 'PRIVATE',
          pinned: data['pinned'] == true,
        );
        if (data['location'] != null) memo['location'] = data['location'];
        body = memoJson(memo);
      }
    } else if (path.startsWith('$prefix/memos/')) {
      final rest = path.substring('$prefix/memos/'.length).split('/');
      final uid = rest.first;
      final memo = memos[uid];
      if (memo == null) {
        fail(404, 5, 'memo not found');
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
      } else if (rest.length == 1 && request.method == 'PATCH') {
        final data = (requestBody as Map).cast<String, Object?>();
        final mask = (query['updateMask'] ?? query['update_mask'] ?? '')
            .split(',')
            .map((field) => field.trim())
            .where((field) => field.isNotEmpty);
        for (final field in mask) {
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
          }
        }
        body = memoJson(memo);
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
        for (final attachment in attachments.values) {
          if (attachment['memo'] == uid) attachment['memo'] = null;
        }
        for (final name in names) {
          attachments[name]?['memo'] = uid;
        }
      } else {
        fail(404, 5, 'Not Found');
      }
    } else {
      fail(404, 5, 'Not Found');
    }
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await request.response.close();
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
    final topLevelOnly =
        !family.listsComments || filter.contains('parent == null');
    final scoped = creatorName != null || creatorId != null || parent != null;
    final visible = <Map<String, Object?>>[];
    for (final memo in memos.values) {
      if ((memo['state'] == 'ARCHIVED') != archived) continue;
      if (hiddenFromLists.contains(memo['uid'])) continue;
      if (topLevelOnly && memo['parent'] != null) continue;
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
