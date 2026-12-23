import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/models/shortcut.dart';
import 'package:memos_flutter_app/features/settings/shortcut_editor_screen.dart';
import 'package:memos_flutter_app/features/settings/settings_ui.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';
import 'package:memos_flutter_app/platform/platform_target.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/tags/tag_color_lookup.dart';

void main() {
  setUp(() {
    LocaleSettings.setLocale(AppLocale.en);
    debugPlatformTargetOverride = null;
  });

  tearDown(() {
    debugPlatformTargetOverride = null;
  });

  testWidgets('desktop openShortcutEditor uses task surface chrome', (
    tester,
  ) async {
    debugPlatformTargetOverride = TargetPlatform.macOS;
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _buildTestApp(
        child: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => openShortcutEditor(context),
                child: const Text('Open editor'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open editor'));
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsOneWidget);
    expect(
      find.byKey(
        const ValueKey<String>('platform-secondary-task-surface-dialog'),
      ),
      findsOneWidget,
    );
    expect(find.byType(ShortcutEditorScreen), findsOneWidget);
    expect(find.byType(SettingsSection), findsWidgets);
    expect(find.byType(SettingsInputRow), findsWidgets);
    expect(find.byType(SettingsAction), findsWidgets);
    expect(find.byIcon(Icons.close_rounded), findsOneWidget);
    expect(find.byIcon(Icons.arrow_back), findsNothing);
    expect(find.widgetWithText(TextButton, 'Done'), findsOneWidget);
  });

  final start = DateTime(2024, 1, 1).millisecondsSinceEpoch ~/ 1000;
  final end = DateTime(2024, 1, 2).millisecondsSinceEpoch ~/ 1000;
  for (final (savedFilter, readOnly) in [
    ('tag in ["work"]', false),
    ('"work" in tags && created_ts >= now - duration("48h")', false),
    ('', false),
    ('created_ts >= now - duration("48h")', false),
    ('created_ts > now - duration("48h")', true),
    (
      'created_ts > timestamp(${start + 3600}) && created_ts < timestamp(${end - 3600})',
      true,
    ),
    ('has_link && tag in ["work"]', true),
  ]) {
    testWidgets('renaming preserves the original filter: $savedFilter', (
      tester,
    ) async {
      debugPlatformTargetOverride = TargetPlatform.android;
      ShortcutEditorResult? result;

      await tester.pumpWidget(
        _buildTestApp(
          tagStats: const <TagStat>[TagStat(tag: 'work', count: 1)],
          child: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () async {
                    result = await openShortcutEditor(
                      context,
                      shortcut: Shortcut(
                        name:
                            savedFilter.contains('in tags') ||
                                savedFilter.isEmpty
                            ? 'users/demo/views/work'
                            : 'shortcuts/work',
                        id: 'work',
                        title: 'Work',
                        filter: savedFilter,
                      ),
                    );
                  },
                  child: const Text('Open editor'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open editor'));
      await tester.pumpAndSettle();

      expect(find.byType(Dialog), findsNothing);
      expect(find.byType(ShortcutEditorScreen), findsOneWidget);
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(find.byType(SettingsSection), findsWidgets);
      expect(find.byType(SettingsInputRow), findsWidgets);
      expect(find.text('Work'), findsOneWidget);
      if (savedFilter.startsWith('tag') || savedFilter.contains('in tags')) {
        expect(find.text('#work'), findsOneWidget);
      }

      await tester.enterText(find.byType(EditableText).first, 'Renamed');
      await tester.tap(find.widgetWithText(TextButton, 'Done'));
      await tester.pumpAndSettle();

      expect(find.byType(ShortcutEditorScreen), findsNothing);
      expect(result, isNotNull);
      expect(result?.title, 'Renamed');
      expect(result?.filter, savedFilter);

      if (readOnly) {
        await tester.tap(find.text('Open editor'));
        await tester.pumpAndSettle();
        expect(find.text(savedFilter), findsOneWidget);
        expect(find.byIcon(Icons.date_range), findsNothing);
      }
    });
  }
}

Widget _buildTestApp({
  required Widget child,
  List<TagStat> tagStats = const <TagStat>[],
}) {
  return ProviderScope(
    overrides: [
      tagStatsProvider.overrideWith((ref) => Stream.value(tagStats)),
      tagColorLookupProvider.overrideWith((ref) => TagColorLookup(tagStats)),
    ],
    child: TranslationProvider(
      child: MaterialApp(
        locale: AppLocale.en.flutterLocale,
        supportedLocales: AppLocaleUtils.supportedLocales,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: child,
      ),
    ),
  );
}
