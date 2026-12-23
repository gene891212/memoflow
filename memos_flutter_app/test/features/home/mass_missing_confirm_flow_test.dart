import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/features/home/mass_missing_confirm_flow.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';
import 'package:memos_flutter_app/state/sync/memo_sync_service.dart';

/// What the user goes through after saying that memos held back as mostly
/// missing on the server really were deleted: a check, a dialog that says
/// how many memos will move, and nothing moved without the user's yes.

class _Confirmer implements MassMissingDeleteConfirmer {
  _Confirmer(this.answers);

  /// What each call answers, in order.
  final List<MassMissingCheck> answers;
  final calls = <String>[];
  final confirmed = <MassMissingReview>[];

  MassMissingCheck _next() => answers.removeAt(0);

  @override
  Future<MassMissingCheck> check() async {
    calls.add('check');
    return _next();
  }

  @override
  Future<MassMissingCheck> confirm(MassMissingReview review) async {
    calls.add('confirm');
    confirmed.add(review);
    return _next();
  }
}

MassMissingReview _review(List<String> uids, {Set<String>? missing}) =>
    MassMissingReview(
      owner: 'worker',
      missing: missing ?? uids.toSet(),
      memoUids: uids,
    );

void main() {
  setUp(() => LocaleSettings.setLocale(AppLocale.en));

  Future<List<String>> start(WidgetTester tester, _Confirmer confirmer) async {
    final told = <String>[];
    await tester.pumpWidget(
      TranslationProvider(
        child: MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  confirmMassMissingDeletes(context, confirmer, tell: told.add),
              child: const Text('start'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('start'));
    await tester.pumpAndSettle();
    return told;
  }

  testWidgets('the dialog says how many memos move; yes confirms the very '
      'review shown', (tester) async {
    final review = _review(['1', '2', '3', '4']);
    final confirmer = _Confirmer([
      MassMissingReady(review),
      const MassMissingMoved(4),
    ]);

    final told = await start(tester, confirmer);

    expect(find.textContaining('4 memo(s) were not found'), findsOneWidget);
    expect(confirmer.calls, ['check']);
    await tester.tap(find.text('Move to recycle bin'));
    await tester.pumpAndSettle();

    expect(confirmer.calls, ['check', 'confirm']);
    expect(confirmer.confirmed.single, same(review));
    expect(told.last, contains('4 memo(s) deleted on the server were moved'));
  });

  testWidgets('cancel moves nothing', (tester) async {
    final confirmer = _Confirmer([
      MassMissingReady(_review(['1', '2'])),
    ]);

    final told = await start(tester, confirmer);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(confirmer.calls, ['check']);
    expect(told, hasLength(1)); // "Checking with the server…" only
  });

  testWidgets('a list that changed is shown again with the new count, and '
      'only that one is confirmed', (tester) async {
    final first = _review(['1', '2', '3', '4']);
    final second = _review(['2', '3', '4', '5', '6']);
    final confirmer = _Confirmer([
      MassMissingReady(first),
      MassMissingReady(second, changed: true),
      const MassMissingMoved(5),
    ]);

    await start(tester, confirmer);
    await tester.tap(find.text('Move to recycle bin'));
    await tester.pumpAndSettle();

    expect(find.textContaining('changed since the last check'), findsOneWidget);
    expect(find.textContaining('5 memo(s) were not found'), findsOneWidget);
    await tester.tap(find.text('Move to recycle bin'));
    await tester.pumpAndSettle();

    expect(confirmer.confirmed, [same(first), same(second)]);
  });

  testWidgets('memos that could not be confirmed are said to stay', (
    tester,
  ) async {
    final confirmer = _Confirmer([
      MassMissingReady(_review(['1', '2'], missing: {'1', '2', '3'})),
    ]);

    await start(tester, confirmer);

    expect(find.textContaining('2 memo(s) were not found'), findsOneWidget);
    expect(
      find.textContaining('1 other missing memo(s) could not be confirmed'),
      findsOneWidget,
    );
  });

  for (final (name, answer, words) in <(String, MassMissingCheck, String)>[
    ('nothing confirmed', MassMissingReady(_review([])), 'None of these'),
    ('unconfirmed', const MassMissingUnconfirmed(), 'could not be confirmed'),
    ('busy', const MassMissingNotChecked(busy: true), 'A sync is running'),
    ('failed', const MassMissingNotChecked(busy: false), 'Could not read'),
    ('resolved', const MassMissingNoLongerHeld(0), 'no longer missing'),
    (
      'resolved by the sync',
      const MassMissingNoLongerHeld(2),
      '2 memo(s) deleted on the server were moved',
    ),
  ]) {
    testWidgets('$name: no dialog, the user is told', (tester) async {
      final confirmer = _Confirmer([answer]);

      final told = await start(tester, confirmer);

      expect(find.byType(AlertDialog), findsNothing);
      expect(confirmer.calls, ['check']);
      expect(told.last, contains(words));
    });
  }

  test('every language has words for the confirmation', () {
    for (final locale in [AppLocale.en, AppLocale.zhHans, AppLocale.zhHantTw]) {
      final s = locale.build().strings.legacy;
      for (final words in [
        s.action_sync_confirm_remote_deleted,
        s.msg_sync_mass_missing_checking,
        s.msg_sync_mass_missing_confirm_title,
        s.msg_sync_mass_missing_confirm_changed,
        s.msg_sync_mass_missing_confirm_action,
        s.msg_sync_mass_missing_none,
        s.msg_sync_mass_missing_unconfirmed,
        s.msg_sync_mass_missing_resolved,
        s.msg_sync_mass_missing_busy,
        s.msg_sync_mass_missing_failed,
      ]) {
        expect(words, isNotEmpty, reason: '$locale');
      }
      expect(s.msg_sync_mass_missing_confirm_body(count: 7), contains('7'));
      expect(
        s.msg_sync_mass_missing_confirm_some_stay(count: 3),
        contains('3'),
      );
    }
    expect(
      AppLocale.zhHantTw
          .build()
          .strings
          .legacy
          .action_sync_confirm_remote_deleted,
      '\u9019\u4e9b\u7b46\u8a18\u78ba\u5be6\u5df2\u522a\u9664',
    );
  });
}
