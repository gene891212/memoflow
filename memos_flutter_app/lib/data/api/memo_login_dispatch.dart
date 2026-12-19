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

class _LoginDispatchAdapter implements HttpClientAdapter {
  _LoginDispatchAdapter(this._delegate);

  final HttpClientAdapter _delegate;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final scope = Zone.current[_scopeKey] as _LoginScope?;
    if (scope == null ||
        !scope.open ||
        _originOf(options.uri) != scope.origin) {
      return _delegate.fetch(options, requestStream, cancelFuture);
    }

    // The platform client follows redirects on its own, where nothing can
    // look at the next hop. Inside a login each hop is taken here instead:
    // re-validated, and never to another origin.
    final follow = options.followRedirects;
    final redirects = <RedirectRecord>[];
    var hop = options;
    var body = requestStream;
    while (true) {
      try {
        await scope.gate();
      } catch (error, stack) {
        Error.throwWithStackTrace(
          MemoLoginRequestWithheldException(error),
          stack,
        );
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

      // The redirect answer itself is never handed to the caller.
      try {
        await response.stream.drain<void>();
      } catch (_) {}
      final location = response.headers.entries
          .where((header) => header.key.toLowerCase() == 'location')
          .expand((header) => header.value)
          .firstOrNull;
      if (location == null || location.trim().isEmpty) {
        throw const MemoLoginRedirectRefusedException(
          'the server redirected without a location.',
        );
      }
      final target = hop.uri.resolve(location.trim());
      if (_originOf(target) != scope.origin) {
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
