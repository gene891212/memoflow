import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_discovery.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';

void main() {
  Future<Uri> fixture(
    String version,
    List<String> requests, {
    String route = '/nested/api/instance/profile',
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      requests.add(request.uri.path);
      expect(request.method, 'GET');
      expect(request.headers.value('authorization'), isNull);
      expect(request.headers.value('cookie'), isNull);
      if (request.uri.path == route) {
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode(
            route.endsWith('/status')
                ? {
                    'profile': {'version': version},
                  }
                : {'version': version},
          ),
        );
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });
    return Uri.parse('http://127.0.0.1:${server.port}/nested/');
  }

  test(
    'Auto discovers exact 26.10.0 anonymously on the unversioned route',
    () async {
      final requests = <String>[];
      final url = await fixture('26.10.0', requests);
      final profile = await discoverMemoApiProfile(url);
      expect(resolveDiscoveredMemoApiVersion(profile).versionString, '26.10.0');
      expect(requests, ['/nested/api/instance/profile']);
    },
  );

  test(
    '26.11.3 on the new route cannot be overridden by a legacy selection',
    () async {
      final requests = <String>[];
      final url = await fixture('26.11.3', requests);
      final profile = await discoverMemoApiProfile(url);
      expect(resolveDiscoveredMemoApiVersion(profile).versionString, '26.11.3');
      expect(
        () => resolveDiscoveredMemoApiVersion(
          profile,
          selectedVersion: MemoApiVersion.v029,
        ),
        throwsFormatException,
      );
      expect(requests, ['/nested/api/instance/profile']);
    },
  );

  test(
    'Auto still discovers legacy status when both profiles are unavailable',
    () async {
      final requests = <String>[];
      final url = await fixture(
        '0.24.0',
        requests,
        route: '/nested/api/v1/status',
      );
      final profile = await discoverMemoApiProfile(url);
      expect(resolveDiscoveredMemoApiVersion(profile), MemoApiVersion.v024);
      expect(requests, contains('/nested/api/v1/status'));
    },
  );

  test('calendar release matching is exact', () {
    expect(parseMemoApiVersion('26.10.0')?.versionString, '26.10.0');
    for (final unsupported in [
      '26.10',
      'v26.10.0',
      '26.10.0-rc.2',
      '26.10.1',
      '26.11.0',
      '26.11.1',
      '26.11.2',
      '26.11.4',
      '26.11',
      'v26.11.3',
      '26.11.3-rc.1',
    ]) {
      expect(parseMemoApiVersion(unsupported), isNull);
    }
  });
}
