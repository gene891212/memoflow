import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_error.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/features/auth/login_screen.dart';
import 'package:memos_flutter_app/features/home/server_version_change_prompter.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';

const _running = SyncFlowStatus(
  running: true,
  lastSuccessAt: null,
  lastError: null,
  hasPendingConflict: false,
);
const _ok = SyncFlowStatus(
  running: false,
  lastSuccessAt: null,
  lastError: null,
  hasPendingConflict: false,
);
const _failed = SyncFlowStatus(
  running: false,
  lastSuccessAt: null,
  lastError: SyncError(code: SyncErrorCode.unknown, retryable: true),
  hasPendingConflict: false,
);

void main() {
  late GlobalKey<NavigatorState> navigatorKey;
  late ServerVersionChangePrompter prompter;
  late int checks;

  Future<void> pumpApp(WidgetTester tester) async {
    LocaleSettings.setLocale(AppLocale.zhHantTw);
    addTearDown(() => LocaleSettings.setLocale(AppLocale.en));
    checks = 0;
    navigatorKey = GlobalKey<NavigatorState>();
    prompter = ServerVersionChangePrompter(
      navigatorKey: navigatorKey,
      check: () async {
        checks++;
        return (
          accountKey: 'a',
          baseUrl: Uri.parse('https://memos.example'),
          reportedVersion: '26.11.3',
        );
      },
    );
    await tester.pumpWidget(
      ProviderScope(
        child: TranslationProvider(
          child: MaterialApp(
            navigatorKey: navigatorKey,
            home: const Scaffold(body: Text('home')),
          ),
        ),
      ),
    );
  }

  testWidgets('a sync that succeeded or did not run asks nothing', (
    tester,
  ) async {
    await pumpApp(tester);
    await prompter.onSyncStatus(_running, _ok);
    await prompter.onSyncStatus(_failed, _failed);
    await prompter.onSyncStatus(_ok, _running);
    expect(checks, 0);
  });

  testWidgets('later closes the prompt, which then stays away', (tester) async {
    await pumpApp(tester);
    final first = prompter.onSyncStatus(_running, _failed);
    await tester.pumpAndSettle();
    expect(find.text('伺服器已升級'), findsOneWidget);
    expect(find.textContaining('26.11.3'), findsOneWidget);
    await tester.tap(find.text('稍後'));
    await tester.pumpAndSettle();
    await first;
    await prompter.onSyncStatus(_running, _failed);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('sign in again opens the login page with the server filled in '
      'and automatic version detection', (tester) async {
    await pumpApp(tester);
    prompter.onSyncStatus(_running, _failed);
    await tester.pumpAndSettle();
    await tester.tap(find.text('重新登入'));
    // The login page animates for as long as it is open.
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.text('memos.example'), findsOneWidget);
    expect(
      find.textContaining(AppLocale.zhHantTw.build().strings.common.auto),
      findsWidgets,
    );
  });
}
