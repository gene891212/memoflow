import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memos_quota_error.dart';

/// The refusals of a calendar (26.x) server's usage limits and rate limit,
/// as real 26.10.0, 26.11.2 and 26.11.3 servers gave them (phase 7a): the
/// limit a memo's text breaks is told apart from the limits on files, and
/// from a rate limit, which lifts with time.
void main() {
  Map<String, Object?> quota(String metric, String limit, String usage) => {
    'code': 8,
    'message': 'quota exceeded',
    'details': [
      {
        '@type': 'type.googleapis.com/google.rpc.ErrorInfo',
        'reason': 'QUOTA_EXCEEDED',
        'domain': 'memos.api',
        'metadata': {'limit': limit, 'metric': metric, 'usage': usage},
      },
      {
        '@type': 'type.googleapis.com/google.rpc.QuotaFailure',
        'violations': [
          {
            'subject': 'users/alice',
            'description': 'over the limit',
            'apiService': '',
            'quotaMetric': '',
            'quotaId': '',
            'quotaDimensions': <String, Object?>{},
            'quotaValue': '0',
          },
        ],
      },
    ],
  };

  /// The error Dio raises for an answer of [status] with [body].
  Future<DioException> refusal(int status, Object body) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      await request.response.close();
    });
    try {
      await Dio().patch<Object?>(
        'http://127.0.0.1:${server.port}/api/memos/memo1',
        data: {'content': 'x'},
      );
    } on DioException catch (error) {
      return error;
    }
    fail('the request was not refused');
  }

  test(
    'a memo text over MEMO_CONTENT_BYTES is a refusal of its text',
    () async {
      final error = await refusal(
        429,
        quota('MEMO_CONTENT_BYTES', '8192', '9000'),
      );
      expect(isMemosMemoContentQuotaExceeded(error), isTrue);
      expect(isMemosQuotaExceeded(error), isTrue);
    },
  );

  for (final metric in const ['UPLOAD_BYTES', 'STORAGE_BYTES']) {
    test('a refusal by $metric stays a limit on files', () async {
      final error = await refusal(429, quota(metric, '33554432', '34603008'));
      expect(isMemosMemoContentQuotaExceeded(error), isFalse);
      expect(isMemosQuotaExceeded(error), isTrue);
    });
  }

  test('a rate limit is neither', () async {
    final error = await refusal(429, {
      'code': 8,
      'message': 'rate limit exceeded',
      'details': [
        {
          '@type': 'type.googleapis.com/google.rpc.ErrorInfo',
          'reason': 'RATE_LIMITED',
          'domain': 'memos.api',
        },
      ],
    });
    expect(isMemosMemoContentQuotaExceeded(error), isFalse);
    expect(isMemosQuotaExceeded(error), isFalse);
  });

  test('0.30 and 0.31 word a long text without a metric', () async {
    final error = await refusal(400, {
      'code': 3,
      'message': 'content too long (max 8192 characters)',
      'details': const <Object?>[],
    });
    expect(isMemosMemoContentQuotaExceeded(error), isFalse);
  });
}
