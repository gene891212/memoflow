import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/presentation/reminders/reminder_tap_handler.dart';
import 'package:memos_flutter_app/state/system/reminder_scheduler.dart';

void main() {
  testWidgets(
    'writing tap waits for unlock then returns to the existing home',
    (tester) async {
      final key = GlobalKey<NavigatorState>();
      final unlock = Completer<void>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: key,
          home: const Scaffold(body: Text('home and draft')),
        ),
      );
      unawaited(
        key.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('settings')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final handler = ReminderTapHandlerImpl(
        key,
        beforeHomeNavigation: () => unlock.future,
      );
      final navigation = handler.handle(
        const ReminderTapPayload(target: ReminderTapTarget.home),
      );
      await tester.pump();
      expect(find.text('settings'), findsOneWidget);
      // A duplicate click while the gate is pending must not navigate twice.
      await handler.handle(
        const ReminderTapPayload(target: ReminderTapTarget.home),
      );
      unlock.complete();
      await tester.pump();
      await tester.pumpAndSettle();
      await navigation;
      expect(find.text('home and draft'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
    },
  );

  testWidgets('cold-start writing tap waits for the first navigation frame', (
    tester,
  ) async {
    final key = GlobalKey<NavigatorState>();
    final handler = ReminderTapHandlerImpl(key);
    final navigation = handler.handle(
      const ReminderTapPayload(target: ReminderTapTarget.home),
    );
    await tester.pumpWidget(
      MaterialApp(navigatorKey: key, home: const Text('startup/login gate')),
    );
    await tester.pumpAndSettle();
    await navigation;
    expect(find.text('startup/login gate'), findsOneWidget);
  });
}
