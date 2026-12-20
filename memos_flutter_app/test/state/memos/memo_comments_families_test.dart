import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/memo_comment_error.dart';
import 'package:memos_flutter_app/state/memos/memo_engagement_provider.dart';

import '../../test_support.dart';
import 'support/family_sync_fixture.dart';
import 'support/memos_family_server.dart';

/// Reading, adding, changing and deleting the comments of a memo through
/// the engagement controller the detail screen and the memo cards use,
/// against each release as upstream serves comments (upstream-facts §2, §8).
/// Comment writes go straight to the server, as they always did on 0.30:
/// a comment is never a memo of the device.
const _families = <MemosFamily>[
  MemosFamily(MemoApiVersion.v030, '0.30.0'),
  MemosFamily(MemoApiVersion.v031, '0.31.0'),
  MemosFamily(MemoApiVersion.v2610, '26.10.0'),
  MemosFamily(MemoApiVersion.v26113, '26.11.1'),
  MemosFamily(MemoApiVersion.v26113, '26.11.2'),
  MemosFamily(MemoApiVersion.v26113, '26.11.3'),
];

const _request = MemoEngagementRequest(
  memoUid: 'top',
  memoVisibility: 'PROTECTED',
);

Future<T> _real<T>(Future<T> Function() body) =>
    HttpOverrides.runWithHttpOverrides(body, RealHttp());

void main() {
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final family in _families) {
    final edits = family.api != MemoApiVersion.v030;
    for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
      group('${family.server} ${platform.name}', () {
        late FamilySyncFixture f;
        late MemoEngagementController controller;

        MemoEngagementState state() =>
            f.container.read(memoEngagementControllerProvider(_request));

        setUp(() async {
          debugDefaultTargetPlatformOverride = platform;
          f = await FamilySyncFixture.start(family);
          f.server
            ..addMemo('top', content: 'the memo', visibility: 'PROTECTED')
            ..addMemo('w', content: 'witness')
            ..addMemo(
              'c-bob',
              content: 'from bob',
              owner: kOtherId,
              visibility: 'PROTECTED',
              parent: 'top',
            )
            ..addMemo(
              'c-alice',
              content: 'mine',
              visibility: 'PROTECTED',
              parent: 'top',
            );
          expect(await f.sync(), isA<MemoSyncSuccess>());
          controller = f.container.read(
            memoEngagementControllerProvider(_request).notifier,
          );
          await _real(() => controller.loadComments());
          f.server.requests.clear();
        });

        test('reads the comments of a memo and adds one', () async {
          expect(state().commentsError, isNull);
          expect(state().snapshot.comments.map((c) => c.uid).toSet(), {
            'c-bob',
            'c-alice',
          });
          expect(state().snapshot.visibleCommentCount, 2);

          final created = await _real(() => controller.createComment('hi'));

          expect(created?.content, 'hi');
          expect(state().snapshot.visibleCommentCount, 3);
          final stored = f.server.memos[created!.uid]!;
          expect(stored['parent'], 'top');
          expect(stored['owner'], kOwnerId);
          expect(stored['visibility'], 'PROTECTED');
          final writes = f.server.writes.toList();
          expect(writes, hasLength(1));
          expect(
            writes.single.path,
            family.listsComments
                ? '${family.prefix}/memos'
                : '${family.prefix}/memos/top/comments',
          );
          if (family.listsComments) {
            expect(writes.single.body, {
              'content': 'hi',
              'visibility': 'PROTECTED',
              'parent': 'memos/top',
            });
          }
        });

        test('comments never become memos of the device', () async {
          final created = await _real(() => controller.createComment('hi'));
          expect(await f.sync(), isA<MemoSyncSuccess>());

          expect(await f.local('top'), isNotNull);
          expect(await f.local('w'), isNotNull);
          for (final uid in ['c-bob', 'c-alice', created!.uid]) {
            expect(await f.local(uid), isNull, reason: uid);
          }
          expect(await f.recycledMemos(), isEmpty);
        });

        test('a comment gone from the server moves no memo to the recycle '
            'bin, and a memo gone takes no other memo with it', () async {
          f.server.deleteOnServer('c-bob');
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(await f.local('top'), isNotNull);
          expect(await f.local('w'), isNotNull);
          expect(await f.recycledMemos(), isEmpty);

          f.server.deleteOnServer('top');
          expect(await f.sync(), isA<MemoSyncSuccess>());
          expect(await f.local('top'), isNull);
          expect(await f.local('w'), isNotNull);
          expect((await f.recycledMemos()).map((row) => row['memo_uid']), [
            'top',
          ]);
        });

        test(
          edits
              ? 'offers to change and delete only the user\'s own comments'
              : 'offers no change or delete of a comment, as before',
          () {
            final comments = {
              for (final comment in state().snapshot.comments)
                comment.uid: comment,
            };
            expect(controller.canChangeComment(comments['c-alice']!), edits);
            expect(controller.canChangeComment(comments['c-bob']!), isFalse);
          },
        );

        if (edits) {
          test('changes the text of a comment and nothing else', () async {
            final mine = state().snapshot.comments.singleWhere(
              (c) => c.uid == 'c-alice',
            );

            final updated = await _real(
              () => controller.updateComment(mine, 'edited'),
            );

            expect(updated?.content, 'edited');
            expect(f.server.memos['c-alice']!['content'], 'edited');
            expect(f.server.memos['c-alice']!['visibility'], 'PROTECTED');
            expect(f.server.memos['c-alice']!['parent'], 'top');
            final write = f.server.writes.single;
            expect(write.method, 'PATCH');
            expect(write.path, '${family.prefix}/memos/c-alice');
            expect(write.query, {'updateMask': 'content'});
            expect(
              state().snapshot.comments
                  .singleWhere((c) => c.uid == 'c-alice')
                  .content,
              'edited',
            );
            expect(state().snapshot.visibleCommentCount, 2);
          });

          test('deletes a comment and counts one fewer', () async {
            final mine = state().snapshot.comments.singleWhere(
              (c) => c.uid == 'c-alice',
            );

            await _real(() => controller.deleteComment(mine));

            expect(f.server.memos.containsKey('c-alice'), isFalse);
            expect(f.server.memos.containsKey('top'), isTrue);
            final write = f.server.writes.single;
            expect(write.method, 'DELETE');
            expect(write.path, '${family.prefix}/memos/c-alice');
            expect(state().snapshot.comments.map((c) => c.uid), ['c-bob']);
            expect(state().snapshot.visibleCommentCount, 1);

            await _real(() => controller.loadComments(force: true));
            expect(state().snapshot.visibleCommentCount, 1);
          });

          test('the server refusing another user\'s comment is reported as '
              'such and changes nothing', () async {
            final theirs = state().snapshot.comments.singleWhere(
              (c) => c.uid == 'c-bob',
            );

            await expectLater(
              _real(() => controller.deleteComment(theirs)),
              throwsA(isA<MemoCommentWriteDeniedException>()),
            );
            await expectLater(
              _real(() => controller.updateComment(theirs, 'x')),
              throwsA(isA<MemoCommentWriteDeniedException>()),
            );

            expect(f.server.memos['c-bob']!['content'], 'from bob');
            expect(state().snapshot.visibleCommentCount, 2);
            expect(state().snapshot.comments.map((c) => c.content).toSet(), {
              'from bob',
              'mine',
            });
          });
        } else {
          test('sends no change or delete of a comment', () async {
            final mine = state().snapshot.comments.singleWhere(
              (c) => c.uid == 'c-alice',
            );

            await expectLater(
              _real(() => controller.updateComment(mine, 'edited')),
              throwsUnsupportedError,
            );
            await expectLater(
              _real(() => controller.deleteComment(mine)),
              throwsUnsupportedError,
            );
            expect(f.server.requests, isEmpty);
            expect(state().snapshot.visibleCommentCount, 2);
          });
        }
      });
    }
  }
}
