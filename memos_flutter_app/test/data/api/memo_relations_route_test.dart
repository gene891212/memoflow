import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/fake_memos_rest_server.dart';

/// Relations of `memos/one` as each release serves them (upstream
/// `memo_relation_service.go`): 0.30 ignores a COMMENT entry in a write;
/// 0.31 and later refuse the whole request for anything but REFERENCE, and
/// 26.11.2+ no longer know the COMMENT value at all.
class _RelationServer {
  _RelationServer(this.reported);

  final String reported;
  late final FakeMemosRestServer server;

  bool get isStrict => reported != '0.30.0';
  bool get knowsCommentType => reported != '26.11.2' && reported != '26.11.3';

  static Future<_RelationServer> start(String reported) async {
    final fake = _RelationServer(reported);
    fake.server = await FakeMemosRestServer.start(reported, fake._handle);
    return fake;
  }

  Object? _handle(RecordedRequest request) {
    final route = request.route!;
    if (route == 'memos/missing/relations') return null;
    if (route != 'memos/one/relations') return null;
    if (request.method == 'GET') {
      return {
        'relations': [
          {
            'memo': {'name': 'memos/one', 'snippet': 'one'},
            'relatedMemo': {'name': 'memos/two', 'snippet': 'two'},
            'type': 'REFERENCE',
          },
          {
            'memo': {'name': 'memos/three', 'snippet': 'three'},
            'relatedMemo': {'name': 'memos/one', 'snippet': 'one'},
            'type': 'REFERENCE',
          },
          if (knowsCommentType)
            {
              'memo': {'name': 'memos/reply'},
              'relatedMemo': {'name': 'memos/one'},
              'type': 'COMMENT',
            },
        ],
        'nextPageToken': request.query['pageToken'] == null ? 'next' : '',
      };
    }
    if (request.method != 'PATCH') return null;
    if (isStrict) {
      for (final relation in request.jsonBody['relations'] as List) {
        final entry = relation as Map;
        if (entry['relatedMemo'] is! Map) {
          return const FakeReply({
            'code': 3,
            'message': 'related memo is required',
          }, status: HttpStatus.badRequest);
        }
        if (entry['type'] != 'REFERENCE') {
          return FakeReply({
            'code': 3,
            'message': entry['type'] == 'COMMENT' && knowsCommentType
                ? 'COMMENT relations are output only'
                : 'relation type must be REFERENCE',
          }, status: HttpStatus.badRequest);
        }
      }
    }
    return <String, Object?>{};
  }
}

const _reference = <String, dynamic>{
  'relatedMemo': <String, dynamic>{'name': 'memos/two'},
  'type': 'REFERENCE',
};

const _comment = <String, dynamic>{
  'memo': <String, dynamic>{'name': 'memos/reply'},
  'relatedMemo': <String, dynamic>{'name': 'memos/one'},
  'type': 'COMMENT',
};

void main() {
  for (final reported in kFixtureServerVersions) {
    group('$reported relations', () {
      late _RelationServer fake;
      late FakeMemosRestServer server;
      setUp(() async {
        fake = await _RelationServer.start(reported);
        server = fake.server;
        addTearDown(server.close);
      });

      test('reads both directions and the page token', () async {
        final api = server.api();

        final (relations, nextToken) = await api.listMemoRelations(
          memoUid: 'one',
          pageSize: 200,
        );
        final (_, lastToken) = await api.listMemoRelations(
          memoUid: 'one',
          pageSize: 200,
          pageToken: nextToken,
        );

        expect(nextToken, 'next');
        expect(lastToken, '');
        expect(
          relations.map(
            (r) => '${r.memo.name}>${r.relatedMemo.name}:${r.type}',
          ),
          [
            'memos/one>memos/two:REFERENCE',
            'memos/three>memos/one:REFERENCE',
            if (fake.knowsCommentType) 'memos/reply>memos/one:COMMENT',
          ],
        );
        expect(relations.first.relatedMemo.snippet, 'two');
        expect(server.lines, [
          'GET ${server.prefix}/memos/one/relations',
          'GET ${server.prefix}/memos/one/relations',
        ]);
        expect(
          server.requests.first.query,
          server.isCalendar
              ? {'pageSize': '200'}
              : {'pageSize': '200', 'page_size': '200'},
        );
        expect(
          server.requests.last.query,
          server.isCalendar
              ? {'pageSize': '200', 'pageToken': 'next'}
              : {
                  'pageSize': '200',
                  'page_size': '200',
                  'pageToken': 'next',
                  'page_token': 'next',
                },
        );
        expect(server.goneRequests, isEmpty);
      });

      test('a memo the server no longer has reads as no relations', () async {
        final (relations, nextToken) = await server.api().listMemoRelations(
          memoUid: 'missing',
        );

        expect(relations, isEmpty);
        expect(nextToken, '');
        expect(server.goneRequests, isEmpty);
      });

      test('replaces the reference relations of a memo', () async {
        final api = server.api(writes: const MemosPilotWrites(relations: true));

        await api.setMemoRelations(memoUid: 'one', relations: [_reference]);

        final request = server.requests.single;
        expect(request.line, 'PATCH ${server.prefix}/memos/one/relations');
        expect(request.query, isEmpty);
        expect(request.jsonBody, {
          'name': 'memos/one',
          'relations': [_reference],
        });
      });

      test('clears the relations with an empty list', () async {
        final api = server.api(writes: const MemosPilotWrites(relations: true));

        await api.setMemoRelations(memoUid: 'one', relations: const []);

        expect(server.requests.single.jsonBody, {
          'name': 'memos/one',
          'relations': <Object?>[],
        });
      });

      test('a comment link read back from the server does not fail the '
          'write', () async {
        final api = server.api(writes: const MemosPilotWrites(relations: true));

        await api.setMemoRelations(
          memoUid: 'one',
          relations: [_comment, _reference],
        );

        expect(server.requests.single.jsonBody['relations'], [
          // 0.30 ignores the entry itself; newer servers refuse the request.
          if (!fake.isStrict) _comment,
          _reference,
        ]);
      });
    });
  }

  for (final reported in kCalendarFixtureServerVersions) {
    test('$reported refuses a relation write while the pilot gate is '
        'shut', () async {
      final fake = await _RelationServer.start(reported);
      addTearDown(fake.server.close);

      await expectLater(
        fake.server
            .api(writes: const MemosPilotWrites())
            .setMemoRelations(memoUid: 'one', relations: [_reference]),
        throwsUnsupportedError,
      );

      expect(fake.server.requests, isEmpty);
    });
  }
}
