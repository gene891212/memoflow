import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_discovery.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';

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

  for (final (reported, family) in [
    ('26.11.0', MemoApiVersion.v26113),
    ('26.11.1', MemoApiVersion.v26113),
    ('26.11.2', MemoApiVersion.v26113),
    ('26.10.1', MemoApiVersion.v2610),
  ]) {
    test('Auto discovers $reported anonymously as its route family', () async {
      final requests = <String>[];
      final url = await fixture(reported, requests);
      final profile = await discoverMemoApiProfile(url);
      expect(profile.version, reported);
      expect(resolveDiscoveredMemoApiVersion(profile), family);
      final match = describeDiscoveredMemoServerVersion(profile)!;
      expect(match.family, family);
      expect(match.version.toString(), reported);
      expect(match.isUnverifiedNewer, isFalse);
      expect(
        () => resolveDiscoveredMemoApiVersion(
          profile,
          selectedVersion: MemoApiVersion.v029,
        ),
        throwsFormatException,
      );
      expect(requests, ['/nested/api/instance/profile']);
    });
  }

  test('a contradicted manual selection is a typed mismatch', () {
    for (final (reported, selected, detected) in [
      ('26.11.1', MemoApiVersion.v2610, MemoApiVersion.v26113),
      ('26.12.0', MemoApiVersion.v2610, MemoApiVersion.v26113),
      ('26.10.0', MemoApiVersion.v26113, MemoApiVersion.v2610),
      ('26.11.3', MemoApiVersion.v031, MemoApiVersion.v26113),
      ('0.31.0', MemoApiVersion.v26113, MemoApiVersion.v031),
      ('0.29.0', MemoApiVersion.v028, MemoApiVersion.v029),
    ]) {
      final profile = InstanceProfile(
        version: ' $reported ',
        mode: '',
        instanceUrl: '',
        owner: '',
      );
      expect(
        () =>
            resolveDiscoveredMemoApiVersion(profile, selectedVersion: selected),
        throwsA(
          isA<MemoServerVersionMismatchException>()
              .having((e) => e.reportedVersion, 'reported', reported)
              .having((e) => e.detected, 'detected', detected)
              .having((e) => e.selected, 'selected', selected)
              .having(
                (e) => e.message,
                'message',
                'Server reports ${detected.versionString}, '
                    'not ${selected.versionString}.',
              ),
        ),
        reason: reported,
      );
      // A matching selection of the same family is accepted as before.
      expect(
        resolveDiscoveredMemoApiVersion(profile, selectedVersion: detected),
        detected,
      );
    }
  });

  test('a newer unknown calendar release is admitted but flagged', () async {
    final requests = <String>[];
    final url = await fixture('26.12.0', requests);
    final profile = await discoverMemoApiProfile(url);
    expect(resolveDiscoveredMemoApiVersion(profile), MemoApiVersion.v26113);
    final match = describeDiscoveredMemoServerVersion(profile)!;
    expect(match.isUnverifiedNewer, isTrue);
    expect(match.version.toString(), '26.12.0');
  });

  test('unsupported and junk metadata keep failing discovery', () {
    for (final raw in ['26.9.0', '25.12.0', '0.32.0', '0.30.1', 'dev']) {
      final profile = InstanceProfile(
        version: raw,
        mode: '',
        instanceUrl: '',
        owner: '',
      );
      expect(
        () => resolveDiscoveredMemoApiVersion(profile),
        throwsFormatException,
        reason: raw,
      );
      expect(describeDiscoveredMemoServerVersion(profile), isNull);
    }
    expect(
      describeDiscoveredMemoServerVersion(const InstanceProfile.empty()),
      isNull,
    );
  });

  test('calendar release matching is by range', () {
    expect(parseMemoApiVersion('26.10.0')?.versionString, '26.10.0');
    for (final raw in ['26.10', 'v26.10.0', '26.10.0-rc.2', '26.10.1']) {
      expect(parseMemoApiVersion(raw), MemoApiVersion.v2610, reason: raw);
    }
    for (final raw in [
      '26.11.0',
      '26.11.1',
      '26.11.2',
      '26.11.4',
      '26.11',
      'v26.11.3',
      '26.11.3-rc.1',
    ]) {
      expect(parseMemoApiVersion(raw), MemoApiVersion.v26113, reason: raw);
    }
  });
}
