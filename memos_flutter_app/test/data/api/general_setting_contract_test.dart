import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/user_setting.dart';

void main() {
  const user = 'users/synthetic-user';
  const name = '$user/settings/GENERAL';
  const defaults = {'locale': 'en', 'memoVisibility': 'PRIVATE'};

  Future<UserGeneralSetting> readSetting(
    MemoApiVersion version,
    Map<String, Object?> body,
    List<String> requests,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      requests.add('${request.method} ${request.uri.path}');
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body));
      await request.response.close();
    });
    return MemoApiFacade.authenticated(
      baseUrl: Uri(scheme: 'http', host: '127.0.0.1', port: server.port),
      personalAccessToken: 'synthetic',
      version: version,
    ).getUserGeneralSetting(userName: user);
  }

  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final (label, body) in <(String, Map<String, Object?>)>[
    ('empty response', {}),
    ('missing object', {'name': name}),
    ('non-object value', {'name': name, 'generalSetting': []}),
    ('missing name', {'generalSetting': defaults}),
    (
      'different owner',
      {
        'name': 'users/another-user/settings/GENERAL',
        'generalSetting': defaults,
      },
    ),
    (
      'different setting',
      {'name': '$user/settings/EDITOR', 'generalSetting': defaults},
    ),
    (
      'legacy envelope',
      {
        'setting': {'name': name, 'generalSetting': defaults},
      },
    ),
  ]) {
    test('26.10.0 GENERAL rejects 200 with $label', () async {
      final requests = <String>[];
      // Observe the outcome before asserting, so the RED also verifies routing.
      Object? failure;
      try {
        await readSetting(MemoApiVersion.v2610, body, requests);
      } catch (error) {
        failure = error;
      }
      expect(requests, ['GET /api/$name']);
      expect(
        failure,
        isA<FormatException>(),
        reason: 'invalid GENERAL response',
      );
    });
  }

  test('26.10.0 GENERAL reads explicit upstream defaults', () async {
    final requests = <String>[];
    final setting = await readSetting(MemoApiVersion.v2610, {
      'name': name,
      'generalSetting': defaults,
    }, requests);
    expect(setting.locale, 'en');
    expect(setting.memoVisibility, 'PRIVATE');
    expect(setting.theme, isNull);
    expect(requests, ['GET /api/$name']);
  });

  test('26.10.0 GENERAL accepts omitted optional fields', () async {
    final requests = <String>[];
    final setting = await readSetting(MemoApiVersion.v2610, {
      'name': name,
      'generalSetting': {'theme': 'dark', 'saveMediaMetadata': true},
    }, requests);
    expect(setting.theme, 'dark');
    expect(setting.locale, isNull);
    expect(setting.memoVisibility, isNull);
    expect(requests, ['GET /api/$name']);
  });

  test('0.31.0 GENERAL retains legacy envelope and empty fallback', () async {
    final requests = <String>[];
    final setting = await readSetting(MemoApiVersion.v031, {
      'setting': <String, Object?>{},
    }, requests);
    expect(setting.toJson(), isEmpty);
    expect(requests, ['GET /api/v1/$name']);
  });
}
