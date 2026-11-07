import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/features/memos/compose_toolbar_shared.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';

Widget _buildToolbar({
  required MemoToolbarPreferences preferences,
  required List<MemoComposeToolbarActionSpec> actions,
}) {
  LocaleSettings.setLocale(AppLocale.en);
  return TranslationProvider(
    child: MaterialApp(
      locale: AppLocale.en.flutterLocale,
      supportedLocales: AppLocaleUtils.supportedLocales,
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 420,
            child: MemoComposeToolbar(
              isDark: false,
              preferences: preferences,
              actions: actions,
              visibilityMessage: 'Visibility',
              visibilityIcon: Icons.lock_outline,
              visibilityColor: Colors.red,
              visibilityButtonKey: const ValueKey<String>('visibility-button'),
              onVisibilityPressed: () {},
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('filters hidden and unsupported actions', (tester) async {
    final preferences = MemoToolbarPreferences.defaults.setHidden(
      MemoToolbarActionId.attachment,
      true,
    );

    await tester.pumpWidget(
      _buildToolbar(
        preferences: preferences,
        actions: [
          MemoComposeToolbarActionSpec.builtin(id: MemoToolbarActionId.bold),
          MemoComposeToolbarActionSpec.builtin(id: MemoToolbarActionId.tag),
          MemoComposeToolbarActionSpec.builtin(
            id: MemoToolbarActionId.attachment,
          ),
          MemoComposeToolbarActionSpec.builtin(
            id: MemoToolbarActionId.location,
            supported: false,
          ),
        ],
      ),
    );

    expect(find.byTooltip('Bold'), findsOneWidget);
    expect(find.byTooltip('Tag'), findsOneWidget);
    expect(find.byTooltip('Attachment'), findsNothing);
    expect(find.byTooltip('Location'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('visibility-button')),
      findsOneWidget,
    );
  });

  testWidgets('collapses empty top row', (tester) async {
    var preferences = MemoToolbarPreferences.defaults;
    for (final action in kMemoToolbarDefaultTopRow) {
      preferences = preferences.setHidden(action, true);
    }

    await tester.pumpWidget(
      _buildToolbar(
        preferences: preferences,
        actions: [
          MemoComposeToolbarActionSpec.builtin(id: MemoToolbarActionId.bold),
          MemoComposeToolbarActionSpec.builtin(id: MemoToolbarActionId.tag),
        ],
      ),
    );

    expect(find.byKey(MemoComposeToolbar.topRowKey), findsNothing);
    expect(find.byKey(MemoComposeToolbar.bottomRowKey), findsOneWidget);
    expect(find.byTooltip('Tag'), findsOneWidget);
  });

  testWidgets('renders custom buttons from preferences', (tester) async {
    final customButton = MemoToolbarCustomButton(
      id: 'heading-1',
      label: 'H1',
      iconKey: 'hammer',
      insertContent: '# ',
    );
    final preferences = MemoToolbarPreferences.defaults
        .addCustomButton(customButton, hidden: false)
        .moveItem(
          item: customButton.itemId,
          targetRow: MemoToolbarRow.top,
          targetIndex: 1,
        );

    await tester.pumpWidget(
      _buildToolbar(
        preferences: preferences,
        actions: [
          MemoComposeToolbarActionSpec.builtin(id: MemoToolbarActionId.bold),
          MemoComposeToolbarActionSpec.custom(button: customButton),
        ],
      ),
    );

    expect(find.byTooltip('H1'), findsOneWidget);
  });

  testWidgets('default formatting exposes three heading buttons directly', (
    tester,
  ) async {
    MemoToolbarActionId? selected;
    await tester.pumpWidget(
      _buildToolbar(
        preferences: MemoToolbarPreferences.defaults,
        actions: [
          for (final id in MemoToolbarActionId.values)
            MemoComposeToolbarActionSpec.builtin(
              id: id,
              onPressed: () => selected = id,
            ),
        ],
      ),
    );
    expect(find.byIcon(Icons.title), findsNothing);
    expect(
      find.byType(PopupMenuButton<MemoComposeToolbarActionSpec>),
      findsNothing,
    );
    expect(find.byTooltip('Italic'), findsOneWidget);
    expect(find.byTooltip('Strikethrough'), findsOneWidget);
    expect(find.byTooltip('Quote'), findsNothing);
    expect(find.byTooltip('Inline Math'), findsNothing);
    expect(find.byTooltip('Block Math'), findsNothing);
    final topRow = find.byKey(MemoComposeToolbar.topRowKey);
    expect(
      find.descendant(of: topRow, matching: find.byType(IconButton)),
      findsNWidgets(10),
    );
    for (final entry in {
      'H1': MemoToolbarActionId.heading1,
      'H2': MemoToolbarActionId.heading2,
      'H3': MemoToolbarActionId.heading3,
    }.entries) {
      expect(find.text(entry.key), findsOneWidget);
      await tester.tap(find.text(entry.key));
      await tester.pump();
      expect(selected, entry.value);
    }
  });

  testWidgets(
    'heading buttons respect hidden unsupported and disabled actions',
    (tester) async {
      var called = false;
      final preferences = MemoToolbarPreferences.defaults.setHidden(
        MemoToolbarActionId.heading1,
        true,
      );
      await tester.pumpWidget(
        _buildToolbar(
          preferences: preferences,
          actions: [
            MemoComposeToolbarActionSpec.builtin(
              id: MemoToolbarActionId.heading1,
              onPressed: () {},
            ),
            MemoComposeToolbarActionSpec.builtin(
              id: MemoToolbarActionId.heading2,
              supported: false,
              onPressed: () {},
            ),
            MemoComposeToolbarActionSpec.builtin(
              id: MemoToolbarActionId.heading3,
              enabled: false,
              onPressed: () => called = true,
            ),
          ],
        ),
      );
      expect(find.text('H1'), findsNothing);
      expect(find.text('H2'), findsNothing);
      expect(find.text('H3'), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(
              find.ancestor(
                of: find.text('H3'),
                matching: find.byType(IconButton),
              ),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('H3'));
      await tester.pump();
      expect(called, isFalse);
    },
  );

  testWidgets('heading buttons retain their customized rows and callbacks', (
    tester,
  ) async {
    final preferences = MemoToolbarPreferences.defaults.moveAction(
      action: MemoToolbarActionId.heading2,
      targetRow: MemoToolbarRow.bottom,
      targetIndex: 0,
    );
    var called = false;
    await tester.pumpWidget(
      _buildToolbar(
        preferences: preferences,
        actions: [
          MemoComposeToolbarActionSpec.builtin(
            id: MemoToolbarActionId.heading1,
            enabled: false,
            onPressed: () {},
          ),
          MemoComposeToolbarActionSpec.builtin(
            id: MemoToolbarActionId.heading2,
            onPressed: () => called = true,
          ),
          MemoComposeToolbarActionSpec.builtin(
            id: MemoToolbarActionId.heading3,
          ),
        ],
      ),
    );
    final topRow = find.byKey(MemoComposeToolbar.topRowKey);
    final bottomRow = find.byKey(MemoComposeToolbar.bottomRowKey);
    expect(
      find.descendant(of: topRow, matching: find.text('H1')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: topRow, matching: find.text('H3')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: bottomRow, matching: find.text('H2')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<IconButton>(
            find.ancestor(
              of: find.text('H1'),
              matching: find.byType(IconButton),
            ),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<IconButton>(
            find.ancestor(
              of: find.text('H3'),
              matching: find.byType(IconButton),
            ),
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.text('H2'));
    await tester.pump();
    expect(called, isTrue);
  });

  testWidgets('basic formatting scrolls on narrow screens without overflow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(280, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      _buildToolbar(
        preferences: MemoToolbarPreferences.defaults,
        actions: [
          for (final id in MemoToolbarActionId.values)
            MemoComposeToolbarActionSpec.builtin(id: id, onPressed: () {}),
        ],
      ),
    );
    expect(tester.takeException(), isNull);
    await tester.drag(
      find.byType(SingleChildScrollView),
      const Offset(-500, 0),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.byTooltip('Code block'));
    expect(find.byTooltip('Code block').hitTestable(), findsOneWidget);
  });
}
