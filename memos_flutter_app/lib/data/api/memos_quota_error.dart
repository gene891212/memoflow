import 'dart:convert';

import 'package:dio/dio.dart';

/// Whether [error] is a server's refusal by a usage limit (26.10 and later):
/// HTTP 429 with a `google.rpc.ErrorInfo` of reason `QUOTA_EXCEEDED`
/// (`server/api/ratelimit.go` and `server/test/usage_limit_test.go` at
/// 26.11.3). Unlike a rate limit, which answers 429 with reason
/// `RATE_LIMITED`, it does not lift with time: the user must free space or
/// an admin must raise the limit, so asking again changes nothing.
bool isMemosQuotaExceeded(Object? error) => _quotaErrorInfoOf(error) != null;

/// Whether [error] is a calendar release's refusal of a memo whose text is
/// longer than its `memo_content_bytes` usage limit (8192 bytes by
/// default): [isMemosQuotaExceeded] with metric `MEMO_CONTENT_BYTES`, as
/// real 26.10.0, 26.11.2 and 26.11.3 servers answer CreateMemo and
/// UpdateMemo. It is the same refusal 0.30 and 0.31 word as 400 `content
/// too long`: the text, not a file, is over the limit.
bool isMemosMemoContentQuotaExceeded(Object? error) {
  final metadata = _quotaErrorInfoOf(error)?['metadata'];
  return metadata is Map && metadata['metric'] == 'MEMO_CONTENT_BYTES';
}

/// The `google.rpc.ErrorInfo` of reason `QUOTA_EXCEEDED` that [error]
/// carries when it is an HTTP 429 answer.
Map<Object?, Object?>? _quotaErrorInfoOf(Object? error) {
  final data = _statusBodyOf(error, 429);
  if (data == null) return null;
  final details = data['details'];
  if (details is! List) return null;
  for (final detail in details) {
    if (detail is Map &&
        detail['reason'] == 'QUOTA_EXCEEDED' &&
        '${detail['@type']}'.endsWith('google.rpc.ErrorInfo')) {
      return detail;
    }
  }
  return null;
}

/// Whether [error] is 0.31's refusal of a file larger than its upload size
/// limit (`upload_size_limit_mb`, 32 MiB when unset): RESOURCE_EXHAUSTED,
/// HTTP 429, message `file size exceeds the limit` and no details
/// (`checkUploadSize`, `server/api/v1/attachment_service.go` at v0.31.0,
/// for CreateAttachment and `attachments:upload` alike). It is not a rate
/// limit, which names reason `RATE_LIMITED`: asking again changes nothing
/// until an admin raises the limit. The calendar releases answer the same
/// file with [isMemosQuotaExceeded].
bool isMemosUploadSizeExceeded(Object? error) {
  final data = _statusBodyOf(error, 429);
  if (data == null) return false;
  return data['message'] == 'file size exceeds the limit';
}

/// Whether [error] is a refusal of a memo write whose attachment list names
/// a file the server does not have (or will not show this user): 404
/// `attachment not found: <uid>` (`prepareMemoAttachments`,
/// `memo_attachment_service.go` at v0.30.0, v0.31.0, 26.10.0, 26.11.3). The
/// memo itself is there: the server answers a missing memo with `memo not
/// found`.
bool isMemosAttachmentNotFound(Object? error) {
  final data = _statusBodyOf(error, 404);
  if (data == null) return false;
  final message = data['message'];
  return message is String && message.startsWith('attachment not found');
}

/// The status body of [error] when it is an HTTP answer of [statusCode].
Map<Object?, Object?>? _statusBodyOf(Object? error, int statusCode) {
  if (error is! DioException) return null;
  final response = error.response;
  if (response?.statusCode != statusCode) return null;
  var data = response?.data;
  if (data is String) {
    try {
      data = jsonDecode(data);
    } on FormatException {
      return null;
    }
  }
  return data is Map ? data : null;
}
