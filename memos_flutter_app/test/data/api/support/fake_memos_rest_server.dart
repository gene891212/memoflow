import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:memos_flutter_app/data/api/memos_pilot_writes.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/memos_api.dart';

export 'package:memos_flutter_app/data/api/memos_pilot_writes.dart';

/// The releases the newer route families are checked against
/// (openspec/changes/memos-full-compat/upstream-facts.md).
const kFixtureServerVersions = <String>[
  '0.30.0',
  '0.31.0',
  '26.10.0',
  '26.11.1',
  '26.11.2',
  '26.11.3',
];

const kCalendarFixtureServerVersions = <String>[
  '26.10.0',
  '26.11.1',
  '26.11.2',
  '26.11.3',
];

class RecordedRequest {
  RecordedRequest({
    required this.method,
    required this.path,
    required this.query,
    required this.rawBody,
    required this.route,
  });

  final String method;
  final String path;
  final Map<String, String> query;
  final String rawBody;

  /// [path] below the server's REST prefix (`memos/abc/comments`), or null
  /// when the request was not made under that prefix.
  final String? route;

  Object? get body => rawBody.isEmpty ? null : jsonDecode(rawBody);

  Map<String, dynamic> get jsonBody => body as Map<String, dynamic>;

  String get line => '$method $path';

  @override
  String toString() => line;
}

class FakeReply {
  const FakeReply(this.body, {this.status = HttpStatus.ok})
    : dropsConnection = false;

  /// The request was handled, but the connection breaks before any answer
  /// reaches the client.
  const FakeReply.dropConnection()
    : body = null,
      status = HttpStatus.ok,
      dropsConnection = true;

  final Object? body;
  final int status;
  final bool dropsConnection;
}

/// Returns a JSON-encodable body (200), a [FakeReply], or null for the
/// gateway's 404.
typedef FakeRouteHandler = FutureOr<Object?> Function(RecordedRequest request);

/// A local REST server shaped like one upstream release: 0.30 / 0.31 serve
/// `/api/v1/...`; 26.x serves `/api/...` and answers every `/api/v1/*`,
/// `/api/v2/*` and `/memos.api.v1.*` request with 410 Gone (upstream-facts §5).
class FakeMemosRestServer {
  FakeMemosRestServer._(this._server, this.reportedVersion, this._handler);

  final HttpServer _server;
  final String reportedVersion;
  final FakeRouteHandler _handler;
  final requests = <RecordedRequest>[];

  static Future<FakeMemosRestServer> start(
    String reportedVersion,
    FakeRouteHandler handler,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = FakeMemosRestServer._(server, reportedVersion, handler);
    server.listen(fake._handle);
    return fake;
  }

  bool get isCalendar => reportedVersion.startsWith('26.');

  String get prefix => isCalendar ? '/api' : '/api/v1';

  Uri get baseUrl => Uri.parse('http://127.0.0.1:${_server.port}/');

  MemoApiVersion get family => parseMemoApiVersion(reportedVersion)!;

  /// Requests this server answered with 410 Gone.
  List<RecordedRequest> get goneRequests =>
      requests.where((request) => _isRemovedRoute(request.path)).toList();

  List<String> get lines => requests.map((request) => request.line).toList();

  /// A client for this server. [writes] defaults to what the released app
  /// is built with.
  MemosApi api({MemosPilotWrites writes = MemosPilotWrites.released}) =>
      MemoApiFacade.authenticated(
        baseUrl: baseUrl,
        personalAccessToken: 'fixture-pat',
        version: family,
        serverVersion: reportedVersion,
        pilotWrites: writes,
      );

  Future<void> close() => _server.close(force: true);

  bool _isRemovedRoute(String path) =>
      isCalendar &&
      (path.startsWith('/api/v1/') ||
          path.startsWith('/api/v2/') ||
          path.startsWith('/memos.api.v1.'));

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final rawBody = await utf8.decoder.bind(request).join();
    final recorded = RecordedRequest(
      method: request.method,
      path: path,
      query: request.uri.queryParameters,
      rawBody: rawBody,
      route: path.startsWith('$prefix/')
          ? path.substring(prefix.length + 1)
          : null,
    );
    requests.add(recorded);
    final response = request.response;
    response.headers.contentType = ContentType.json;
    if (_isRemovedRoute(path)) {
      response.statusCode = HttpStatus.gone;
      response.write(
        jsonEncode({'code': 12, 'message': 'API v1 has been removed.'}),
      );
      await response.close();
      return;
    }
    final result = recorded.route == null ? null : await _handler(recorded);
    if (result is FakeReply && result.dropsConnection) {
      (await response.detachSocket(writeHeaders: false)).destroy();
      return;
    }
    if (result == null) {
      response.statusCode = HttpStatus.notFound;
      response.write(
        jsonEncode({'code': 5, 'message': 'Not Found', 'details': []}),
      );
    } else if (result is FakeReply) {
      response.statusCode = result.status;
      response.write(jsonEncode(result.body));
    } else {
      response.write(jsonEncode(result));
    }
    await response.close();
  }
}

Map<String, Object?> fixtureMemo(
  String uid, {
  String content = 'body',
  String visibility = 'PRIVATE',
  String? parent,
  Map<String, Object?> extra = const {},
}) => {
  'name': 'memos/$uid',
  'creator': 'users/demo',
  'state': 'NORMAL',
  'content': content,
  'visibility': visibility,
  'createTime': '2026-11-01T00:00:00Z',
  'updateTime': '2026-11-01T00:00:00Z',
  'pinned': false,
  if (parent != null) 'parent': parent,
  ...extra,
};

const fixtureNotification = <String, Object?>{
  'name': 'users/demo/notifications/7',
  'sender': 'users/alice',
  'status': 'UNREAD',
  'type': 'MEMO_COMMENT',
  'createTime': '2026-11-01T00:00:00Z',
  'memoComment': {'memo': 'memos/reply', 'relatedMemo': 'memos/one'},
};

const fixtureWebhook = <String, Object?>{
  'name': 'users/demo/webhooks/w1',
  'displayName': 'Hook',
  'url': 'https://example.com/hook',
};

/// Answers every route under the server's prefix with a plausible body, so
/// a test that uses it decides only where a call was sent, or whether it
/// was sent at all.
Object? fixtureAnyRoute(RecordedRequest request) {
  final route = request.route!;
  if (route == 'memos') {
    return request.method == 'GET'
        ? {
            'memos': [fixtureMemo('one')],
          }
        : fixtureMemo(
            request.query['memoId'] ?? 'created',
            content: request.jsonBody['content'] as String,
            // A comment created through CreateMemo comes back with its parent.
            parent: request.jsonBody['parent'] as String?,
          );
  }
  if (route == 'auth/me') {
    return {
      'user': {'name': 'users/demo', 'username': 'demo'},
    };
  }
  if (route == 'users/demo') return {'name': 'users/demo', 'username': 'demo'};
  if (route == 'users/demo/usage') {
    return {
      'name': 'users/demo/usage',
      'limits': {'uploadBytes': '1048576'},
    };
  }
  if (route == 'users/demo/settings/GENERAL') {
    return {
      'name': 'users/demo/settings/GENERAL',
      'generalSetting': {'locale': 'en', 'memoVisibility': 'PRIVATE'},
    };
  }
  if (route == 'instance/settings/STORAGE') {
    return {
      'storageSetting': {'uploadSizeLimitMb': 32},
    };
  }
  if (route == 'users/demo/views' || route == 'users/demo/shortcuts') {
    final view = {
      'name': '$route/one',
      'id': 'one',
      'title': 'One',
      'filter': 'pinned',
    };
    return request.method == 'GET'
        ? {
            'memoViews': [view],
            'shortcuts': [view],
          }
        : view;
  }
  if (route.startsWith('users/demo/views/') ||
      route.startsWith('users/demo/shortcuts/')) {
    return {'name': route, 'id': 'one', 'title': 'One', 'filter': 'pinned'};
  }
  if (route == 'attachments:upload') {
    // Finished at once: enough to see that the upload was sent.
    return {
      'uploadId': 'upload-1',
      'committedSize': '3',
      'attachment': {'name': 'attachments/file', 'filename': 'a.txt'},
    };
  }
  if (route == 'users/demo/views:reorder') return {'memoViews': []};
  if (route == 'attachments' || route.startsWith('attachments/')) {
    return {
      'name': 'attachments/file',
      'filename': 'a.txt',
      'type': 'text/plain',
      'size': '3',
    };
  }
  if (route.endsWith('/comments')) {
    return request.method == 'GET'
        ? {'memos': [], 'comments': []}
        : fixtureMemo('reply', parent: 'memos/one');
  }
  if (route == 'users/demo/notifications') {
    return {
      'notifications': [fixtureNotification],
      'nextPageToken': '',
    };
  }
  if (route.startsWith('users/demo/notifications/')) {
    return request.method == 'DELETE'
        ? <String, Object?>{}
        : fixtureNotification;
  }
  if (route == 'users/demo/webhooks') {
    return request.method == 'GET'
        ? {
            'webhooks': [fixtureWebhook],
          }
        : fixtureWebhook;
  }
  if (route.startsWith('users/demo/webhooks/')) {
    return request.method == 'DELETE' ? <String, Object?>{} : fixtureWebhook;
  }
  if (route == 'users/demo/personalAccessTokens') {
    return {'personalAccessTokens': [], 'nextPageToken': ''};
  }
  if (route == 'users/demo:getStats') {
    return {'name': 'users/demo', 'totalMemoCount': 1};
  }
  if (route.endsWith('/relations')) return {'relations': []};
  if (route.endsWith('/reactions')) {
    return request.method == 'GET'
        ? {'reactions': []}
        : {'name': '$route/r1', 'creator': 'users/demo', 'reactionType': '👍'};
  }
  if (route.endsWith('/attachments')) return {'attachments': []};
  if (route.startsWith('memos/')) return fixtureMemo(route.substring(6));
  return null;
}
