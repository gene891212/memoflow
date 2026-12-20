import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/models/content_fingerprint.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/models/memo_location.dart';
import 'package:memos_flutter_app/features/memos/memo_card_action.dart';
import 'package:memos_flutter_app/features/memos/memo_write_notice.dart';
import 'package:memos_flutter_app/features/memos/memos_list_memo_action_delegate.dart';
import 'package:memos_flutter_app/features/memos/memos_list_mutation_coordinator.dart';
import 'package:memos_flutter_app/features/memos/space_memo_notice.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';
import 'package:memos_flutter_app/state/memos/memo_composer_state.dart';

/// What the list tells the user about a change the app does not make to a
/// memo shared with a Space: a localized reason, never the raw error, and
/// a delete is explained before anything is asked or changed.
void main() {
  setUp(() => LocaleSettings.setLocale(AppLocale.en));

  const readOnly = 'Space memos cannot be edited in this app.';
  const noDelete =
      'Memos shared with a Space cannot be deleted in this app. '
      'Nothing was changed.';
  const noRestore =
      'Memos shared with a Space cannot be restored in this app. '
      'Nothing was changed.';
  const noMakeSpace =
      'This app cannot share a memo with a Space. Choose another '
      'visibility. Nothing was changed.';

  Future<BuildContext> pumpContext(WidgetTester tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      TranslationProvider(
        child: MaterialApp(
          home: Builder(
            builder: (inner) {
              context = inner;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    return context;
  }

  testWidgets('each refused change has its own sentence', (tester) async {
    final context = await pumpContext(tester);
    String? notice(SpaceMemoChange change) => spaceMemoChangeNotice(
      context,
      SpaceMemoChangeNotSupportedError(change),
    );
    expect(notice(SpaceMemoChange.edit), readOnly);
    expect(notice(SpaceMemoChange.delete), noDelete);
    expect(notice(SpaceMemoChange.restore), noRestore);
    expect(notice(SpaceMemoChange.makeSpace), noMakeSpace);
    expect(spaceMemoChangeNotice(context, StateError('x')), isNull);
    expect(spaceMemoVisibilityLabel(context), 'Space');
    // The editor, the version preview and the recycle bin show it too.
    expect(
      memoWriteNotAvailableNotice(
        context,
        SpaceMemoChangeNotSupportedError(SpaceMemoChange.makeSpace),
      ),
      noMakeSpace,
    );
    expect(
      memoRestoreNotAvailableNotice(
        context,
        SpaceMemoChangeNotSupportedError(SpaceMemoChange.restore),
      ),
      noRestore,
    );
  });

  testWidgets('zh-Hant names the Space audience', (tester) async {
    LocaleSettings.setLocale(AppLocale.zhHantTw);
    final context = await pumpContext(tester);
    expect(spaceMemoVisibilityLabel(context), '\u7a7a\u9593');
    expect(
      spaceMemoChangeNotice(
        context,
        SpaceMemoChangeNotSupportedError(SpaceMemoChange.delete),
      ),
      '\u6b64 App \u7121\u6cd5\u522a\u9664\u5206\u4eab\u5230\u7a7a\u9593'
      '\u7684\u7b46\u8a18\u3002\u672a\u505a\u4efb\u4f55\u8b8a\u66f4\u3002',
    );
  });

  group('memo list actions', () {
    late _Harness h;

    Future<void> pump(WidgetTester tester) async {
      h = _Harness();
      addTearDown(h.dispose);
      await tester.pumpWidget(
        TranslationProvider(
          child: MaterialApp(
            home: Builder(
              builder: (context) {
                h.context = context;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
    }

    testWidgets('a SPACE memo is not deleted, and nothing is asked', (
      tester,
    ) async {
      await pump(tester);
      await h.delegate.handleMemoAction(
        _memo(visibility: 'SPACE'),
        MemoCardAction.delete,
      );
      expect(h.confirmCalls, 0);
      expect(h.repository.deleteCalls, 0);
      expect(h.toasts, [noDelete]);
      expect(h.snackBars, isEmpty);
    });

    testWidgets('another memo is deleted after asking', (tester) async {
      await pump(tester);
      await h.delegate.handleMemoAction(
        _memo(visibility: 'PRIVATE'),
        MemoCardAction.delete,
      );
      expect(h.confirmCalls, 1);
      expect(h.repository.deleteCalls, 1);
    });

    testWidgets('a refused archive, pin or task toggle says why', (
      tester,
    ) async {
      await pump(tester);
      h.repository.refusal = SpaceMemoChangeNotSupportedError(
        SpaceMemoChange.edit,
      );
      final memo = _memo(visibility: 'SPACE', content: '- [ ] task');
      await h.delegate.handleMemoAction(memo, MemoCardAction.archive);
      await h.delegate.handleMemoAction(memo, MemoCardAction.togglePinned);
      await h.delegate.toggleMemoCheckbox(memo, 0, skipQuotedLines: false);
      final shown = [...h.snackBars, ...h.toasts];
      expect(shown, hasLength(3));
      for (final message in shown) {
        expect(message, contains(readOnly));
        expect(message, isNot(contains('Unsupported operation')));
      }
    });

    testWidgets('a SPACE memo the server takes edits of is edited', (
      tester,
    ) async {
      await pump(tester);
      final memo = _memo(visibility: 'SPACE', content: '- [ ] task');
      await h.delegate.toggleMemoCheckbox(memo, 0, skipQuotedLines: false);
      await h.delegate.handleMemoAction(memo, MemoCardAction.togglePinned);
      expect(h.repository.contents, ['- [x] task']);
      expect(h.repository.pins, [true]);
      expect([...h.snackBars, ...h.toasts], isEmpty);
    });
  });
}

LocalMemo _memo({required String visibility, String content = 'body'}) =>
    LocalMemo(
      uid: 'memo-1',
      content: content,
      contentFingerprint: computeContentFingerprint(content),
      visibility: visibility,
      pinned: false,
      state: 'NORMAL',
      createTime: DateTime.utc(2026, 1, 1),
      updateTime: DateTime.utc(2026, 1, 1),
      tags: const [],
      attachments: const [],
      relationCount: 0,
      syncState: SyncState.synced,
      lastError: null,
    );

class _Harness {
  _Harness() {
    coordinator = MemosListMutationCoordinator(
      read: container.read,
      repositoryOverride: repository,
      syncOverride: _NoSync(),
    );
    delegate = MemosListMemoActionDelegate(
      contextResolver: () => context,
      mutationCoordinator: coordinator,
      onRetryOpenSyncQueue: (_) async {},
      confirmDelete: (_) async {
        confirmCalls++;
        return true;
      },
      removeMemoWithAnimation: (_) {},
      invalidateMemoRenderCache: (_) {},
      invalidateMemoMarkdownCache: (_) {},
      copyMemoContent: (_) async {},
      openEditor: (_) async {},
      openHistory: (_) async {},
      openReminder: (_) async {},
      openAddToCollection: (_) async {},
      pickTimeAdjustment: (_) async => null,
      handleRestoreSuccess: (_) async {},
      showTopToast: toasts.add,
      showSnackBar: snackBars.add,
    );
  }

  final container = ProviderContainer();
  final repository = _Repository();
  late final MemosListMutationCoordinator coordinator;
  late final MemosListMemoActionDelegate delegate;
  late BuildContext context;
  var confirmCalls = 0;
  final toasts = <String>[];
  final snackBars = <String>[];

  void dispose() {
    coordinator.dispose();
    container.dispose();
  }
}

class _NoSync implements MemosListMutationSyncAdapter {
  @override
  Future<void> requestMemosSync() async {}
}

class _Repository implements MemosListMutationRepositoryAdapter {
  Object? refusal;
  var deleteCalls = 0;
  final contents = <String>[];
  final pins = <bool?>[];

  void _refuse() {
    final error = refusal;
    if (error != null) throw error;
  }

  @override
  Future<void> updateMemo(LocalMemo memo, {bool? pinned, String? state}) async {
    _refuse();
    if (pinned != null) pins.add(pinned);
  }

  @override
  Future<void> updateMemoContent(
    LocalMemo memo,
    String content, {
    bool preserveUpdateTime = false,
  }) async {
    _refuse();
    contents.add(content);
  }

  @override
  Future<void> adjustMemoTime({
    required LocalMemo memo,
    required DateTime selectedTime,
  }) async => _refuse();

  @override
  Future<void> deleteMemo(
    LocalMemo memo, {
    VoidCallback? onMovedToRecycleBin,
  }) async {
    deleteCalls++;
  }

  @override
  Future<void> createQuickInputMemo({
    required String uid,
    required String content,
    required String visibility,
    required int nowSec,
    required List<String> tags,
  }) async {}

  @override
  Future<void> createInlineComposeMemo({
    required String uid,
    required String content,
    required String visibility,
    required int nowSec,
    required List<String> tags,
    required List<Map<String, dynamic>> attachments,
    required MemoLocation? location,
    required List<Map<String, dynamic>> relations,
    required List<MemoComposerPendingAttachment> pendingAttachments,
  }) async {}

  @override
  Future<int> retryOutboxErrors({required String memoUid}) async => 0;
}
