import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_coordinator.dart';
import 'package:memos_flutter_app/application/sync/sync_request.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/logs/sync_queue_progress_tracker.dart';
import 'package:memos_flutter_app/data/logs/sync_status_tracker.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/features/home/home_navigation_host.dart';
import 'package:memos_flutter_app/features/sync/sync_queue_screen.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_models.dart';
import 'package:memos_flutter_app/state/memos/sync_queue_provider.dart';
import 'package:memos_flutter_app/state/sync/memo_sync_service.dart';
import 'package:memos_flutter_app/state/sync/sync_coordinator_provider.dart';
import 'package:memos_flutter_app/state/system/logging_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    LocaleSettings.setLocale(AppLocale.en);
  });

  testWidgets('desktop embedded sync queue has local back action', (
    tester,
  ) async {
    var backCount = 0;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => _TestSessionController()),
          syncQueueItemsProvider.overrideWith(
            (ref) => Stream.value(const <SyncQueueItem>[]),
          ),
          syncQueueAttentionItemsProvider.overrideWith(
            (ref) => Stream.value(const <SyncQueueItem>[]),
          ),
          syncQueuePendingCountProvider.overrideWith((ref) => Stream.value(0)),
          syncQueueAttentionCountProvider.overrideWith(
            (ref) => Stream.value(0),
          ),
          syncQueueProgressTrackerProvider.overrideWith(
            (ref) => SyncQueueProgressTracker(),
          ),
          syncStatusTrackerProvider.overrideWith((ref) => SyncStatusTracker()),
          syncCoordinatorProvider.overrideWith(
            (ref) => _TestDesktopSyncFacade(),
          ),
          memoBridgeServiceProvider.overrideWith((ref) => null),
        ],
        child: TranslationProvider(
          child: MaterialApp(
            locale: AppLocale.en.flutterLocale,
            supportedLocales: AppLocaleUtils.supportedLocales,
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            theme: ThemeData(platform: TargetPlatform.macOS),
            home: MediaQuery(
              data: const MediaQueryData(size: Size(900, 700)),
              child: SyncQueueScreen(
                presentation: HomeScreenPresentation.desktopEmbedded,
                onDesktopEmbeddedBack: () => backCount++,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sync queue'), findsOneWidget);
    expect(find.byType(AppBar), findsNothing);
    expect(find.byIcon(Icons.arrow_back), findsOneWidget);

    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();

    expect(backCount, 1);
  });

  // What the queue tells the user about a task it holds: a sentence of the
  // catalogue of the user's language, never the worker's raw error.
  const heldTexts = <String, (String, String)>{
    'remote_memo_create_conflict': (
      'The server already has another memo under this ID, so this one was '
          'not created and nothing was written to that memo. Your text is '
          'kept on this device and has not been synced. Open the memo to '
          'copy it; delete this task to stop trying.',
      '伺服器上已有另一則使用這個 ID 的筆記，因此沒有建立這則筆記，也沒有寫入'
          '那則筆記。你的內文保留在這台裝置上，尚未同步。可開啟筆記複製內文；'
          '刪除這項任務即不再嘗試。',
    ),
    'memo_create_unconfirmed': (
      'The server\'s answer did not confirm that this memo was created. It '
          'is not sent again unasked. Retry to check: a memo the server '
          'already has is not created twice.',
      '伺服器的回應無法確認這則筆記已建立，因此不會自動重送。可以重試以確認：'
          '伺服器已有的筆記不會被重複建立。',
    ),
    'memo_write_not_enabled': (
      'This task needs attachment or linked-memo changes, which the app does '
          'not send to this server version yet. It is kept here and has not '
          'been synced.',
      '這項任務需要變更附件或關聯筆記，App 尚未向此伺服器版本送出這類變更。'
          '任務保留在此處，尚未同步。',
    ),
  };

  for (final (locale, pick) in <(AppLocale, String Function((String, String)))>[
    (AppLocale.en, (texts) => texts.$1),
    (AppLocale.zhHantTw, (texts) => texts.$2),
  ]) {
    testWidgets('held tasks are explained in ${locale.languageTag}', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1000, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      var id = 0;
      await _pumpQueue(
        tester,
        locale: locale,
        attention: [
          for (final code in heldTexts.keys)
            _held(
              ++id,
              code == 'memo_write_not_enabled'
                  ? 'upload_attachment'
                  : 'create_memo',
              code,
            ),
        ],
      );

      for (final texts in heldTexts.values) {
        expect(find.text(pick(texts)), findsOneWidget);
      }
      expect(find.textContaining('raw worker error'), findsNothing);
    });

    testWidgets('a task held with its text offers the text in '
        '${locale.languageTag}', (tester) async {
      tester.view.physicalSize = const Size(1000, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await _pumpQueue(
        tester,
        locale: locale,
        attention: [
          _held(1, 'update_memo', 'v031_android_location_write_paused'),
        ],
      );

      expect(find.text(pick(('View saved text', '檢視已儲存的內文'))), findsOneWidget);
    });
  }
}

Future<void> _pumpQueue(
  WidgetTester tester, {
  required AppLocale locale,
  required List<SyncQueueItem> attention,
}) async {
  LocaleSettings.setLocale(locale);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        appSessionProvider.overrideWith((ref) => _TestSessionController()),
        syncQueueItemsProvider.overrideWith(
          (ref) => Stream.value(const <SyncQueueItem>[]),
        ),
        syncQueueAttentionItemsProvider.overrideWith(
          (ref) => Stream.value(attention),
        ),
        syncQueuePendingCountProvider.overrideWith((ref) => Stream.value(0)),
        syncQueueAttentionCountProvider.overrideWith(
          (ref) => Stream.value(attention.length),
        ),
        syncQueueProgressTrackerProvider.overrideWith(
          (ref) => SyncQueueProgressTracker(),
        ),
        syncStatusTrackerProvider.overrideWith((ref) => SyncStatusTracker()),
        syncCoordinatorProvider.overrideWith((ref) => _TestDesktopSyncFacade()),
        memoBridgeServiceProvider.overrideWith((ref) => null),
      ],
      child: TranslationProvider(
        child: MaterialApp(
          locale: locale.flutterLocale,
          supportedLocales: AppLocaleUtils.supportedLocales,
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: const MediaQuery(
            data: MediaQueryData(size: Size(900, 1600)),
            child: SyncQueueScreen(),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

SyncQueueItem _held(int id, String type, String failureCode) => SyncQueueItem(
  id: id,
  type: type,
  state: SyncQueueOutboxState.quarantined,
  attempts: 1,
  createdAt: DateTime.utc(2026, 12, 1),
  preview: 'note $id',
  filename: null,
  lastError: 'raw worker error $id',
  memoUid: 'memo$id',
  attachmentUid: null,
  retryAt: null,
  failureCode: failureCode,
);

class _TestSessionController extends AppSessionController {
  _TestSessionController()
    : super(
        const AsyncValue.data(
          AppSessionState(accounts: <Account>[], currentKey: null),
        ),
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestDesktopSyncFacade extends DesktopSyncFacade {
  _TestDesktopSyncFacade() : super(SyncCoordinatorState.initial);

  @override
  Future<SyncRunResult> requestSync(SyncRequest request) async {
    return const SyncRunStarted();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
