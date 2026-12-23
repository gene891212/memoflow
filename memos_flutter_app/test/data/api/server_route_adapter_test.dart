import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/server_api_profile.dart';
import 'package:memos_flutter_app/data/api/server_route_adapter.dart';

void main() {
  group('MemosRouteAdapters.resolve', () {
    test('0.23 requires full memo view and row_status state routing', () {
      final profile = MemosServerApiProfiles.byVersionString('0.23.0');
      final adapter = MemosRouteAdapters.resolve(
        profile: profile,
        parsedVersion: MemosServerApiProfiles.tryParseVersion('0.23.0'),
      );

      expect(adapter.profile.flavor, MemosServerFlavor.v0_23);
      expect(adapter.requiresMemoFullView, isTrue);
      expect(adapter.sendsStateInListMemos, isFalse);
      expect(adapter.usesRowStatusMemoStateField, isTrue);
      expect(adapter.requiresCreatorScopedListMemos, isTrue);
    });

    test('0.24 keeps state query and supports memo parent query', () {
      final profile = MemosServerApiProfiles.byVersionString('0.24.4');
      final adapter = MemosRouteAdapters.resolve(
        profile: profile,
        parsedVersion: MemosServerApiProfiles.tryParseVersion('0.24.4'),
      );

      expect(adapter.profile.flavor, MemosServerFlavor.v0_24);
      expect(adapter.requiresMemoFullView, isFalse);
      expect(adapter.sendsStateInListMemos, isTrue);
      expect(adapter.usesRowStatusMemoStateField, isFalse);
      expect(adapter.supportsMemoParentQuery, isTrue);
    });

    test('0.25 uses auth session current as current-user route', () {
      final profile = MemosServerApiProfiles.byVersionString('0.25.0');
      final adapter = MemosRouteAdapters.resolve(
        profile: profile,
        parsedVersion: MemosServerApiProfiles.tryParseVersion('0.25.0'),
      );

      expect(adapter.profile.flavor, MemosServerFlavor.v0_25Plus);
      expect(
        adapter.currentUserRoutes.first,
        MemosCurrentUserRoute.authSessionCurrent,
      );
    });

    test('0.26 prefers auth me first', () {
      final profile = MemosServerApiProfiles.byVersionString('0.26.0');
      final adapter = MemosRouteAdapters.resolve(
        profile: profile,
        parsedVersion: MemosServerApiProfiles.tryParseVersion('0.26.0'),
      );

      expect(adapter.profile.flavor, MemosServerFlavor.v0_25Plus);
      expect(adapter.currentUserRoutes.first, MemosCurrentUserRoute.authMe);
    });

    test('0.27 keeps auth me first', () {
      final profile = MemosServerApiProfiles.byVersionString('0.27.0');
      final adapter = MemosRouteAdapters.resolve(
        profile: profile,
        parsedVersion: MemosServerApiProfiles.tryParseVersion('0.27.0'),
      );

      expect(adapter.profile.flavor, MemosServerFlavor.v0_25Plus);
      expect(adapter.currentUserRoutes.first, MemosCurrentUserRoute.authMe);
    });
  });

  MemosRouteAdapter adapterFor(String raw) => MemosRouteAdapters.resolve(
    profile: MemosServerApiProfiles.byVersionString(raw),
    parsedVersion: MemosServerApiProfiles.tryParseVersion(raw),
  );

  group('capability flags derived from the exact server version', () {
    // (version, family, apiPrefix, listIncludesComments, commentEndpoints,
    //  deleteCascade, sseTyped, ssePath, chunkedUpload, usageLimits, spaces,
    //  memoViews, viewReorder, unverifiedNewer)
    const none = MemoDeleteCommentCascade.unverified;
    const direct = MemoDeleteCommentCascade.directComments;
    const memoOnly = MemoDeleteCommentCascade.memoOnly;
    const subtree = MemoDeleteCommentCascade.subtreeAndAttachments;
    // null = upstream-facts.md does not cover this version (unknown).
    final rows =
        <
          (
            String,
            MemoApiVersion?,
            String,
            bool?,
            bool?,
            MemoDeleteCommentCascade,
            bool?,
            String?,
            bool?,
            bool?,
            bool?,
            bool,
            bool?,
            bool,
          )
        >[
          (
            '0.23.0',
            MemoApiVersion.v023,
            'api/v1',
            null,
            null,
            none,
            null,
            null,
            null,
            null,
            null,
            false,
            null,
            false,
          ),
          // 0.27–0.29 SSE values restate the app's existing live refresh.
          (
            '0.29.0',
            MemoApiVersion.v029,
            'api/v1',
            null,
            null,
            none,
            true,
            'api/v1/sse',
            null,
            null,
            null,
            false,
            null,
            false,
          ),
          (
            '0.30.0',
            MemoApiVersion.v030,
            'api/v1',
            false,
            true,
            direct,
            true,
            'api/v1/sse',
            false,
            false,
            false,
            false,
            false,
            false,
          ),
          (
            '0.31.0',
            MemoApiVersion.v031,
            'api/v1',
            false,
            true,
            memoOnly,
            false,
            'api/v1/sse',
            true,
            false,
            true,
            true,
            false,
            false,
          ),
          (
            '0.31.1',
            MemoApiVersion.v031,
            'api/v1',
            false,
            true,
            memoOnly,
            false,
            'api/v1/sse',
            true,
            false,
            true,
            true,
            false,
            false,
          ),
          (
            'v0.31.0',
            MemoApiVersion.v031,
            'api/v1',
            false,
            true,
            memoOnly,
            false,
            'api/v1/sse',
            true,
            false,
            true,
            true,
            false,
            false,
          ),
          (
            '26.10.0',
            MemoApiVersion.v2610,
            'api',
            false,
            true,
            subtree,
            false,
            'api/sse',
            true,
            true,
            true,
            true,
            false,
            false,
          ),
          (
            '26.10.1',
            MemoApiVersion.v2610,
            'api',
            false,
            true,
            subtree,
            false,
            'api/sse',
            true,
            true,
            true,
            true,
            false,
            false,
          ),
          (
            '26.11.0',
            MemoApiVersion.v26113,
            'api',
            false,
            true,
            subtree,
            false,
            'api/sse',
            true,
            true,
            true,
            true,
            false,
            false,
          ),
          (
            '26.11.1',
            MemoApiVersion.v26113,
            'api',
            false,
            true,
            subtree,
            false,
            'api/sse',
            true,
            true,
            true,
            true,
            false,
            false,
          ),
          (
            '26.11.2',
            MemoApiVersion.v26113,
            'api',
            true,
            false,
            subtree,
            false,
            'api/sse',
            true,
            true,
            true,
            true,
            true,
            false,
          ),
          (
            '26.11.3',
            MemoApiVersion.v26113,
            'api',
            true,
            false,
            subtree,
            false,
            'api/sse',
            true,
            true,
            true,
            true,
            true,
            false,
          ),
          (
            '26.11.3-rc1',
            MemoApiVersion.v26113,
            'api',
            true,
            false,
            subtree,
            false,
            'api/sse',
            true,
            true,
            true,
            true,
            true,
            false,
          ),
          (
            '26.12.0',
            MemoApiVersion.v26113,
            'api',
            true,
            false,
            subtree,
            false,
            'api/sse',
            true,
            true,
            true,
            true,
            true,
            true,
          ),
          (
            '27.1.0',
            MemoApiVersion.v26113,
            'api',
            true,
            false,
            subtree,
            false,
            'api/sse',
            true,
            true,
            true,
            true,
            true,
            true,
          ),
        ];
    for (final row in rows) {
      test(row.$1, () {
        final adapter = adapterFor(row.$1);
        expect(adapter.apiFamily, row.$2, reason: 'family');
        expect(adapter.apiPrefix, row.$3, reason: 'apiPrefix');
        expect(adapter.listMemosIncludesComments, row.$4, reason: 'list');
        expect(adapter.hasCommentEndpoints, row.$5, reason: 'comments');
        expect(adapter.deleteCascadesComments, row.$6, reason: 'delete');
        expect(adapter.sseEventsCarryMemoName, row.$7, reason: 'sse typed');
        expect(adapter.ssePath, row.$8, reason: 'sse path');
        expect(adapter.usesChunkedUpload, row.$9, reason: 'chunked');
        expect(adapter.usesUsageLimits, row.$10, reason: 'usage limits');
        expect(adapter.supportsSpaces, row.$11, reason: 'spaces');
        expect(adapter.usesMemoViews, row.$12, reason: 'views');
        expect(adapter.supportsViewReorder, row.$13, reason: 'reorder');
        expect(adapter.isUnverifiedNewerVersion, row.$14, reason: 'newer');
      });
    }

    test('the pin of a new memo is written after the create from 0.24', () {
      // CreateMemo reads no pin in these releases. 0.21 to 0.23 are left as
      // they were: 0.22 and 0.23 write it through the organizer route.
      const expected = <String, bool?>{
        '0.21.0': false,
        '0.22.0': false,
        '0.23.0': false,
        '0.24.4': true,
        '0.25.0': true,
        '0.26.0': true,
        '0.27.0': true,
        '0.28.0': true,
        '0.29.0': true,
        '0.30.0': true,
        '0.31.0': true,
        '26.10.0': true,
        '26.11.3': true,
        'dev': null,
        '0.32.0': null,
      };
      expected.forEach((raw, value) {
        expect(adapterFor(raw).setsPinAfterCreate, value, reason: raw);
      });
    });

    test('unknown and unsupported versions keep the generic adapter', () {
      for (final raw in ['0.30.1', '0.32.0', '25.0.0', '99.0.0', 'dev']) {
        final adapter = adapterFor(raw);
        expect(adapter.apiFamily, isNull, reason: raw);
        expect(adapter.apiPrefix, 'api/v1', reason: raw);
        expect(adapter.usesMemoViews, isFalse, reason: raw);
        expect(adapter.isUnverifiedNewerVersion, isFalse, reason: raw);
        expect(adapter.listMemosIncludesComments, isNull, reason: raw);
        expect(adapter.hasCommentEndpoints, isNull, reason: raw);
        expect(adapter.supportsSpaces, isNull, reason: raw);
        expect(
          adapter.deleteCascadesComments,
          MemoDeleteCommentCascade.unverified,
          reason: raw,
        );
      }
    });
  });
}
