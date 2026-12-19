import 'dart:convert';

import 'package:dio/dio.dart';

/// Why the server refused to change a memo on account of the Space it is
/// placed in.
enum MemoSpaceWriteDenial {
  /// The signed-in user is not an active member of the memo's Space.
  notActiveMember,

  /// The Space no longer accepts changes to its memos.
  spaceNotWritable,

  /// The server refused without a reason and the memo is placed in a Space:
  /// what a member who left, or was never one, gets for an edit or a delete.
  notPermittedInSpace,
}

/// A memo write the server refused because of the memo's Space. It is still
/// the [DioException] of the failed request.
class MemoSpaceWriteDeniedException extends DioException {
  MemoSpaceWriteDeniedException({
    required this.denial,
    required DioException cause,
  }) : super(
         requestOptions: cause.requestOptions,
         response: cause.response,
         type: cause.type,
         error: cause.error,
         stackTrace: cause.stackTrace,
         message: cause.message,
       );

  final MemoSpaceWriteDenial denial;

  /// The typed form of [error] when the server named the Space as the
  /// reason (the messages of `memo_access.go`, identical from v0.31.0 to
  /// 26.11.3), otherwise null.
  static MemoSpaceWriteDeniedException? tryFrom(DioException error) {
    if (error is MemoSpaceWriteDeniedException) return error;
    if (!_isWrite(error)) return null;
    final status = error.response?.statusCode;
    final message = _serverMessage(error.response?.data);
    final denial = switch ((status, message)) {
      (403, 'active space membership is required') =>
        MemoSpaceWriteDenial.notActiveMember,
      (400, 'memo space is no longer writable') =>
        MemoSpaceWriteDenial.spaceNotWritable,
      _ => null,
    };
    return denial == null
        ? null
        : MemoSpaceWriteDeniedException(denial: denial, cause: error);
  }
}

/// Why [error], the failure of a write to a memo, is about the memo's Space,
/// or null when it is not. [memoSpace] is the `space` of that memo when it
/// is known: an edit or a delete by someone who is not an active member is
/// refused with a bare 403, which only the placement can explain.
MemoSpaceWriteDenial? memoSpaceWriteDenialOf(
  Object error, {
  String? memoSpace,
}) {
  if (error is! DioException) return null;
  final named = MemoSpaceWriteDeniedException.tryFrom(error);
  if (named != null) return named.denial;
  final inSpace = memoSpace != null && memoSpace.trim().isNotEmpty;
  return inSpace && _isWrite(error) && error.response?.statusCode == 403
      ? MemoSpaceWriteDenial.notPermittedInSpace
      : null;
}

bool _isWrite(DioException error) {
  final method = error.requestOptions.method.toUpperCase();
  return method != 'GET' && method != 'HEAD' && method != 'OPTIONS';
}

String? _serverMessage(Object? data) {
  var body = data;
  if (body is String) {
    try {
      body = jsonDecode(body);
    } on FormatException {
      return null;
    }
  }
  final message = body is Map ? body['message'] : null;
  return message is String ? message.trim() : null;
}
