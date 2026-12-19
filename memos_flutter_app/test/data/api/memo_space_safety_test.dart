import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_space_write_error.dart';
import 'package:memos_flutter_app/data/models/memo.dart';

import 'support/fake_memos_rest_server.dart';

const _spaceFamilies = <String>[
  '0.31.0',
  '26.10.0',
  '26.11.1',
  '26.11.2',
  '26.11.3',
];

FakeReply _grpcError(int code, String message, int status) => FakeReply({
  'code': code,
  'message': message,
  'details': [],
}, status: status);

/// A server with memos placed in a Space. Placement (`space`) and audience
/// (`visibility`) are separate: a private memo may be placed in a Space.
/// Write refusals use the messages of upstream `memo_access.go`.
class _SpaceServer {
  _SpaceServer(this.reported);

  final String reported;
  late final FakeMemosRestServer server;

  static Future<_SpaceServer> start(String reported) async {
    final fake = _SpaceServer(reported);
    fake.server = await FakeMemosRestServer.start(reported, fake._handle);
    return fake;
  }

  static final memos = <String, Map<String, Object?>>{
    'shared': fixtureMemo(
      'shared',
      visibility: 'SPACE',
      extra: {'space': 'spaces/team'},
    ),
    'placed': fixtureMemo(
      'placed',
      visibility: 'PRIVATE',
      extra: {'space': 'spaces/team'},
    ),
    'plain': fixtureMemo('plain', visibility: 'PROTECTED'),
    'unspecified': fixtureMemo(
      'unspecified',
      visibility: 'VISIBILITY_UNSPECIFIED',
    ),
    'future': fixtureMemo('future', visibility: 'ORGANIZATION'),
  };

  Object? _handle(RecordedRequest request) {
    final route = request.route!;
    if (route == 'memos' && request.method == 'GET') {
      return {'memos': memos.values.toList()};
    }
    if (request.method == 'GET' && route.startsWith('memos/')) {
      return memos[route.substring('memos/'.length)];
    }
    if (route == 'memos/shared/attachments') {
      return _grpcError(
        7,
        'active space membership is required',
        HttpStatus.forbidden,
      );
    }
    if (route == 'memos/shared' && request.method == 'PATCH') {
      return _grpcError(
        9,
        'memo space is no longer writable',
        HttpStatus.badRequest,
      );
    }
    if (route == 'memos/placed') {
      return _grpcError(7, 'permission denied', HttpStatus.forbidden);
    }
    if (route == 'memos/plain' && request.method == 'PATCH') {
      return _grpcError(
        9,
        'memo state changed: archived',
        HttpStatus.badRequest,
      );
    }
    if (route == 'memos/plain') {
      return _grpcError(7, 'permission denied', HttpStatus.forbidden);
    }
    return null;
  }
}

void main() {
  group('Memo.fromJson', () {
    test('keeps the audience and the placement as the server sent them', () {
      final shared = Memo.fromJson(_SpaceServer.memos['shared']!.cast());
      final placed = Memo.fromJson(_SpaceServer.memos['placed']!.cast());
      final plain = Memo.fromJson(_SpaceServer.memos['plain']!.cast());

      expect(shared.visibility, 'SPACE');
      expect(shared.audience, MemoAudience.space);
      expect(shared.space, 'spaces/team');
      expect(shared.isInSpace, isTrue);
      // A private memo placed in a Space is still private.
      expect(placed.visibility, 'PRIVATE');
      expect(placed.audience, MemoAudience.private);
      expect(placed.isInSpace, isTrue);
      expect(plain.space, isNull);
      expect(plain.isInSpace, isFalse);
      expect(plain.audience, MemoAudience.protected);
    });

    test('a visibility this app does not know is unknown, never private '
        'or public', () {
      for (final raw in [
        'VISIBILITY_UNSPECIFIED',
        'ORGANIZATION',
        '',
        '  ',
        'public-ish',
      ]) {
        final memo = Memo.fromJson({
          ...fixtureMemo('x').cast<String, dynamic>(),
          'visibility': raw,
        });
        expect(memo.visibility, raw, reason: raw);
        expect(memo.audience, MemoAudience.unknown, reason: raw);
      }
      expect(memoAudienceOf(null), MemoAudience.unknown);
      expect(memoAudienceOf(' public '), MemoAudience.public);
      expect(memoAudienceOf('Space'), MemoAudience.space);
    });

    test('a malformed space is no placement and does not throw', () {
      for (final raw in <Object?>[null, '', '  ', 42, <String>[], {}]) {
        final memo = Memo.fromJson({
          ...fixtureMemo('x').cast<String, dynamic>(),
          'space': raw,
        });
        expect(memo.space, isNull, reason: '$raw');
        expect(memo.visibility, 'PRIVATE');
      }
    });
  });

  for (final reported in _spaceFamilies) {
    group('$reported Space memos', () {
      late FakeMemosRestServer server;
      setUp(() async {
        server = (await _SpaceServer.start(reported)).server;
        addTearDown(server.close);
      });

      test('are listed and read with their audience and placement', () async {
        final api = server.api();

        final (listed, _) = await api.listMemos(pageSize: 50, state: 'NORMAL');
        final one = await api.getMemo(memoUid: 'shared');

        expect(
          {for (final memo in listed) memo.uid: memo.audience},
          {
            'shared': MemoAudience.space,
            'placed': MemoAudience.private,
            'plain': MemoAudience.protected,
            'unspecified': MemoAudience.unknown,
            'future': MemoAudience.unknown,
          },
        );
        expect(
          {for (final memo in listed) memo.uid: memo.space},
          {
            'shared': 'spaces/team',
            'placed': 'spaces/team',
            'plain': null,
            'unspecified': null,
            'future': null,
          },
        );
        expect(one.visibility, 'SPACE');
        expect(one.space, 'spaces/team');
      });

      test('a write refused for want of Space membership is a typed '
          'error', () async {
        final api = server.api(
          writes: const MemosPilotWrites(attachments: true),
        );

        Object? error;
        try {
          await api.setMemoAttachments(
            memoUid: 'shared',
            attachmentNames: const ['attachments/a'],
          );
        } catch (caught) {
          error = caught;
        }

        expect(error, isA<MemoSpaceWriteDeniedException>());
        final denied = error! as MemoSpaceWriteDeniedException;
        expect(denied.denial, MemoSpaceWriteDenial.notActiveMember);
        // Still the HTTP failure existing handlers expect.
        expect(denied, isA<DioException>());
        expect(denied.type, DioExceptionType.badResponse);
        expect(denied.response?.statusCode, HttpStatus.forbidden);
        expect(memoSpaceWriteDenialOf(denied), denied.denial);
      });

      test('tells the refusals of a write apart', () async {
        final api = server.api();
        // 26.x memo edits are behind the pilot gate, so the refusals are
        // read from the requests the app can already send.
        final dio = Dio(BaseOptions(baseUrl: '${server.baseUrl}'));
        Future<DioException> refused(String method, String path) async {
          try {
            await dio.request<Object?>(
              '${server.prefix.substring(1)}/$path',
              options: Options(method: method),
              data: method == 'PATCH' ? <String, Object?>{} : null,
            );
          } on DioException catch (error) {
            return error;
          }
          fail('expected $method $path to fail');
        }

        final frozen = await refused('PATCH', 'memos/shared');
        final placed = await refused('DELETE', 'memos/placed');
        final plain = await refused('DELETE', 'memos/plain');
        final stale = await refused('PATCH', 'memos/plain');

        expect(
          memoSpaceWriteDenialOf(frozen),
          MemoSpaceWriteDenial.spaceNotWritable,
        );
        // Update and delete answer a plain 403 to a non-member: only the
        // memo's own placement says that the Space is the reason.
        expect(memoSpaceWriteDenialOf(placed), isNull);
        expect(
          memoSpaceWriteDenialOf(placed, memoSpace: 'spaces/team'),
          MemoSpaceWriteDenial.notPermittedInSpace,
        );
        expect(memoSpaceWriteDenialOf(plain), isNull);
        expect(memoSpaceWriteDenialOf(plain, memoSpace: ''), isNull);
        expect(memoSpaceWriteDenialOf(stale, memoSpace: 'spaces/team'), isNull);
        expect(memoSpaceWriteDenialOf(StateError('x')), isNull);
        expect(api.routeAdapter.supportsSpaces, isTrue);
      });

      test('a read is never reported as a Space write refusal', () async {
        final api = server.api();

        await expectLater(
          api.listMemoAttachments(memoUid: 'shared'),
          throwsA(
            isA<DioException>().having(
              (error) => error is MemoSpaceWriteDeniedException,
              'typed',
              isFalse,
            ),
          ),
        );
      });
    });
  }

  test('0.30.0 has no Spaces: the same answer stays a plain failure', () async {
    final server = (await _SpaceServer.start('0.30.0')).server;
    addTearDown(server.close);

    await expectLater(
      server.api().setMemoAttachments(
        memoUid: 'shared',
        attachmentNames: const [],
      ),
      throwsA(
        isA<DioException>().having(
          (error) => error is MemoSpaceWriteDeniedException,
          'typed',
          isFalse,
        ),
      ),
    );
  });
}
