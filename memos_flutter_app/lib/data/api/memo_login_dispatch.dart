import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';

/// Asked immediately before a request of one login attempt is handed to the
/// transport. Throwing keeps the request from being sent.
typedef MemoLoginDispatchGate = Future<void> Function();

/// A credentialed login request was answered with a redirect that the login
/// must not follow. Carries no credential and no response data.
class MemoLoginRedirectRefusedException implements Exception {
  const MemoLoginRedirectRefusedException(this.reason, {this.targetOrigin});

  final String reason;

  /// Scheme, host and port the server pointed to, when it named another
  /// origin. Never the path, query or user info: those may hold secrets.
  final String? targetOrigin;

  @override
  String toString() => targetOrigin == null
      ? 'Sign-in stopped: $reason'
      : 'Sign-in stopped: $reason ($targetOrigin)';
}

/// A request the gate kept from being sent; [cause] is what the gate threw.
/// The server never saw the request, so it left nothing to clean up.
class MemoLoginRequestWithheldException implements Exception {
  const MemoLoginRequestWithheldException(this.cause);

  final Object cause;

  @override
  String toString() => 'Request not sent: $cause';
}

/// Whether [error] reports a request the login gate kept off the wire.
bool isWithheldMemoLoginRequest(Object error) =>
    error is MemoLoginRequestWithheldException ||
    (error is DioException && error.error is MemoLoginRequestWithheldException);

class _LoginScope {
  _LoginScope(Uri baseUrl, this.gate) : origin = _originOf(baseUrl);

  final String origin;
  final MemoLoginDispatchGate gate;
  bool open = true;
}

final _scopeKey = Object();

String _originOf(Uri uri) =>
    '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}:${uri.port}';

/// Runs [body] as one step of a login to [baseUrl]. Until it completes, every
/// request it sends to that origin through a guarded client first passes
/// [gate], and so does each redirect hop. The zone carries the gate through
/// the version adapters, so no route or request shape changes and the data
/// layer learns nothing about account state.
Future<T> withMemoLoginDispatchGate<T>(
  Uri baseUrl,
  MemoLoginDispatchGate gate,
  Future<T> Function() body,
) {
  final scope = _LoginScope(baseUrl, gate);
  // A timer or stream started by [body] keeps this zone. Once the step is
  // over such a straggler is an ordinary request again.
  return runZoned(
    body,
    zoneValues: {_scopeKey: scope},
  ).whenComplete(() => scope.open = false);
}

/// Leaves the login scope: removing what the attempt itself created on the
/// server is decided by its own rules, not by the gate of the step that
/// created it. A gate that has just refused must not strand that data.
T withoutMemoLoginDispatchGate<T>(T Function() body) =>
    runZoned(body, zoneValues: {_scopeKey: null});

/// Makes [dio] honour the login scope it is used in. Outside a login scope
/// the client behaves exactly as before.
Dio guardMemoLoginDio(Dio dio) {
  dio.httpClientAdapter = _LoginDispatchAdapter(dio.httpClientAdapter);
  return dio;
}

/// Makes [dio], already guarded by [guardMemoLoginDio], take redirects one hop
/// at a time also outside a login scope: a hop inside the request's own
/// origin is followed with the same headers, as the platform client does; a
/// hop it would not follow, or to any other origin (another scheme, port or
/// host, the parent domain included), is answered as is, so the credential
/// is never sent there. Inside a login scope nothing changes. A client that
/// is not guarded follows no redirect at all.
Dio keepMemoRedirectsInOrigin(Dio dio) {
  final adapter = dio.httpClientAdapter;
  if (adapter is _LoginDispatchAdapter) {
    adapter.keepsRedirectsInOrigin = true;
  } else {
    dio.options.followRedirects = false;
  }
  return dio;
}

class _LoginDispatchAdapter implements HttpClientAdapter {
  _LoginDispatchAdapter(this._delegate);

  final HttpClientAdapter _delegate;
  bool keepsRedirectsInOrigin = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final current = Zone.current[_scopeKey] as _LoginScope?;
    final scope =
        current != null &&
            current.open &&
            _originOf(options.uri) == current.origin
        ? current
        : null;
    if (scope == null) {
      if (!keepsRedirectsInOrigin || !options.followRedirects) {
        return _delegate.fetch(options, requestStream, cancelFuture);
      }
      return _follow(
        options,
        requestStream,
        cancelFuture,
        origin: _originOf(options.uri),
        gate: null,
      );
    }
    return _follow(
      options,
      requestStream,
      cancelFuture,
      origin: scope.origin,
      gate: scope.gate,
    );
  }

  /// Takes the redirects of [options] one hop at a time, never leaving
  /// [origin]. With a login [gate] each hop passes it first and a hop that is
  /// not taken is refused; without one such a hop is answered as is.
  Future<ResponseBody> _follow(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture, {
    required String origin,
    required MemoLoginDispatchGate? gate,
  }) async {
    // The platform client follows redirects on its own, where nothing can
    // look at the next hop. Here each hop is taken instead: inside a login
    // re-validated, and never to another origin.
    final follow = options.followRedirects;
    final redirects = <RedirectRecord>[];
    var hop = options;
    var body = requestStream;
    while (true) {
      if (gate != null) {
        try {
          await gate();
        } catch (error, stack) {
          Error.throwWithStackTrace(
            MemoLoginRequestWithheldException(error),
            stack,
          );
        }
      }
      final ResponseBody response;
      final restore = hop.followRedirects;
      hop.followRedirects = false;
      try {
        response = await _delegate.fetch(hop, body, cancelFuture);
      } finally {
        hop.followRedirects = restore;
      }
      final method = _redirectMethod(hop.method, response.statusCode);
      if (!follow || method == null) {
        // Callers that insist on a direct answer look at the hops taken.
        if (redirects.isNotEmpty) response.redirects = redirects;
        return response;
      }

      final location = response.headers.entries
          .where((header) => header.key.toLowerCase() == 'location')
          .expand((header) => header.value)
          .firstOrNull;
      final target = location == null || location.trim().isEmpty
          ? null
          : hop.uri.resolve(location.trim());
      if (gate == null &&
          (target == null ||
              _originOf(target) != origin ||
              redirects.length >= options.maxRedirects ||
              redirects.any((record) => record.location == target))) {
        // Outside a login: as a client that does not follow redirects.
        if (redirects.isNotEmpty) response.redirects = redirects;
        return response;
      }

      // The redirect answer itself is never handed to the caller.
      try {
        await response.stream.drain<void>();
      } catch (_) {}
      if (target == null) {
        throw const MemoLoginRedirectRefusedException(
          'the server redirected without a location.',
        );
      }
      if (_originOf(target) != origin) {
        throw MemoLoginRedirectRefusedException(
          'the server redirected the request to another origin.',
          targetOrigin: target.host.isEmpty
              ? null
              : Uri(
                  scheme: target.scheme,
                  host: target.host,
                  port: target.hasPort ? target.port : null,
                ).toString(),
        );
      }
      if (redirects.length >= options.maxRedirects ||
          redirects.any((record) => record.location == target)) {
        throw const MemoLoginRedirectRefusedException(
          'the server redirected too many times.',
        );
      }
      redirects.add(RedirectRecord(response.statusCode, method, target));
      // As the platform client does: same headers, no body.
      hop = hop.copyWith(
        method: method,
        path: target.toString(),
        queryParameters: const <String, dynamic>{},
        headers: {
          for (final header in hop.headers.entries)
            if (header.key.toLowerCase() != 'content-length')
              header.key: header.value,
        },
      );
      body = null;
    }
  }

  /// The method of the follow-up request when [status] redirects [method],
  /// by the rules of `dart:io`; null when it is not a redirect to follow.
  static String? _redirectMethod(String method, int status) {
    switch (method.toUpperCase()) {
      case 'GET' || 'HEAD':
        return const {301, 302, 303, 307, 308}.contains(status) ? method : null;
      case 'POST':
        return status == 303 ? 'GET' : null;
      default:
        return null;
    }
  }

  @override
  void close({bool force = false}) => _delegate.close(force: force);
}
