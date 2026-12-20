import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/memos_pilot_writes.dart';
import 'package:memos_flutter_app/data/models/shortcut.dart';
import 'package:memos_flutter_app/features/memos/widgets/memos_list_title_menu.dart';
import 'package:memos_flutter_app/features/settings/shortcut_editor_screen.dart';
import 'package:memos_flutter_app/features/settings/shortcuts_settings_screen.dart';
import 'package:memos_flutter_app/features/settings/settings_ui.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/settings/user_settings_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

void main() {
  const device = Shortcut(
    name: 'local/work',
    id: 'work',
    title: 'Device work',
    filter: 'tag in ["work"]',
  );
  const remote = Shortcut(
    name: 'users/demo/views/work',
    id: '',
    title: 'Server work',
    filter: '"work" in tags',
  );

  testWidgets('failed Views load leaves device rows and retry in settings', (
    tester,
  ) async {
    LocaleSettings.setLocale(AppLocale.en);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          shortcutsProvider.overrideWith(
            (ref, source) async => throw UnsupportedError('fixture'),
          ),
          localViewShortcutsProvider.overrideWith(
            (ref, source) async => const [device],
          ),
        ],
        child: _testApp(const ShortcutsSettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Device work (Local)'), findsOneWidget);
    expect(find.text('Failed to load'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('existing title menu selects View by name and clears it', (
    tester,
  ) async {
    LocaleSettings.setLocale(AppLocale.en);
    MemosListTitleMenuAction? selection;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          shortcutsProvider.overrideWith(
            (ref, source) async => const [remote, device],
          ),
          localViewShortcutsProvider.overrideWith(
            (ref, source) async => const [device],
          ),
        ],
        child: _testApp(
          Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  final previous = selection;
                  selection = await Navigator.of(context)
                      .push<MemosListTitleMenuAction>(
                        MaterialPageRoute(
                          builder: (context) => Scaffold(
                            body: MemosListTitleMenuDropdown(
                              selectedShortcutId: previous?.shortcutId,
                              showShortcuts: true,
                              showAccountSwitcher: false,
                              maxHeight: 440,
                              formatShortcutError: (_, _) => 'Fixture error',
                            ),
                          ),
                        ),
                      );
                },
                child: const Text('Open title menu'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open title menu'));
    await tester.pumpAndSettle();
    expect(find.text('Device work (Local)'), findsOneWidget);
    await tester.tap(find.text('Server work'));
    await tester.pumpAndSettle();
    expect(selection?.type, MemosListTitleMenuActionType.selectShortcut);
    expect(selection?.shortcutId, 'users/demo/views/work');
    await tester.tap(find.text('Open title menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('All memos'));
    await tester.pumpAndSettle();
    expect(selection?.type, MemosListTitleMenuActionType.clearShortcut);
  });

  testWidgets('delete confirmation expires across workspace visits', (
    tester,
  ) async {
    LocaleSettings.setLocale(AppLocale.en);
    final session = _WorkspaceSession();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => session),
          shortcutsProvider.overrideWith((ref, source) async => const [remote]),
        ],
        child: _testApp(const ShortcutsSettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    FilledButton confirm() => tester.widget<FilledButton>(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(FilledButton),
      ),
    );
    expect(confirm().onPressed, isNotNull);
    session.visit('workspace-b');
    session.visit('workspace-a');
    await tester.pumpAndSettle();
    expect(confirm().onPressed, isNull);
  });

  for (final (label, family, version, writes, serverViewsEditable) in [
    (
      '26.x as released',
      MemoApiVersion.v26113,
      '26.11.3',
      MemosPilotWrites.released,
      false,
    ),
    (
      '26.x with the Views switch on',
      MemoApiVersion.v26113,
      '26.11.3',
      const MemosPilotWrites(views: true),
      true,
    ),
    ('0.31', MemoApiVersion.v031, '0.31.0', MemosPilotWrites.released, true),
  ]) {
    testWidgets('$label: a server View can be changed exactly where the API '
        'would send the change', (tester) async {
      LocaleSettings.setLocale(AppLocale.en);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            // Nothing listens here: only what the screen offers is checked.
            memosApiProvider.overrideWithValue(
              MemoApiFacade.authenticated(
                baseUrl: Uri.parse('http://127.0.0.1:9/'),
                personalAccessToken: 'fixture-pat',
                version: family,
                serverVersion: version,
                pilotWrites: writes,
              ),
            ),
            shortcutsProvider.overrideWith(
              (ref, source) async => const [remote, device],
            ),
            localViewShortcutsProvider.overrideWith(
              (ref, source) async => const [device],
            ),
          ],
          child: _testApp(const ShortcutsSettingsScreen()),
        ),
      );
      await tester.pumpAndSettle();

      IconButton button(String title, IconData icon) => tester.widget(
        find.descendant(
          of: find.ancestor(
            of: find.textContaining(title),
            matching: find.byWidgetPredicate(
              (widget) => widget.runtimeType.toString() == '_ShortcutRow',
            ),
          ),
          matching: find.widgetWithIcon(IconButton, icon),
        ),
      );

      for (final icon in [Icons.edit, Icons.delete_outline]) {
        expect(
          button('Server work', icon).onPressed != null,
          serverViewsEditable,
          reason: '$icon',
        );
        // A View kept on the device is never the server's to refuse.
        expect(button('Device work', icon).onPressed, isNotNull);
      }
    });
  }

  testWidgets('empty shortcuts list uses settings seams and opens editor', (
    tester,
  ) async {
    LocaleSettings.setLocale(AppLocale.en);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          shortcutsProvider.overrideWith((ref, source) async => const []),
        ],
        child: _testApp(const ShortcutsSettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(SettingsPage), findsOneWidget);
    expect(find.byType(SettingsSection), findsOneWidget);
    expect(find.text('No shortcuts configured'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();

    expect(find.byType(ShortcutEditorScreen), findsOneWidget);
    expect(find.byType(SettingsPage), findsOneWidget);
  });
}

class _WorkspaceSession extends AppSessionController {
  _WorkspaceSession()
    : super(
        const AsyncData(
          AppSessionState(accounts: [], currentKey: 'workspace-a'),
        ),
      );
  void visit(String key) {
    state = AsyncData(AppSessionState(accounts: const [], currentKey: key));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _testApp(Widget home) => TranslationProvider(
  child: MaterialApp(
    locale: AppLocale.en.flutterLocale,
    supportedLocales: AppLocaleUtils.supportedLocales,
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: home,
  ),
);
