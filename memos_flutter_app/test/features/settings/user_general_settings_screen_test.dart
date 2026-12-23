import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/core/storage_read.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/app_preferences.dart';
import 'package:memos_flutter_app/data/models/device_preferences.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/data/models/user_setting.dart';
import 'package:memos_flutter_app/features/settings/user_general_settings_screen.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/settings/device_preferences_provider.dart';
import 'package:memos_flutter_app/state/settings/preferences_migration_service.dart';
import 'package:memos_flutter_app/state/settings/user_settings_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

// Nothing listens here: the write must be refused before any request.
final _server = Uri.parse('http://127.0.0.1:9/');

void main() {
  testWidgets('a 26.x account is told the change is not available yet, and '
      'can try again', (tester) async {
    LocaleSettings.setLocale(AppLocale.en);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => _CalendarSession()),
          devicePreferencesProvider.overrideWith(
            (ref) => _TestDevicePreferencesController(ref),
          ),
          // Built exactly as the app builds it: no write is switched on.
          memosApiProvider.overrideWithValue(
            MemoApiFacade.authenticated(
              baseUrl: _server,
              personalAccessToken: 'fixture-pat',
              version: MemoApiVersion.v26113,
              serverVersion: '26.11.3',
            ),
          ),
          userGeneralSettingProvider.overrideWith(
            (ref) async => const UserGeneralSetting(
              locale: 'en',
              memoVisibility: 'PRIVATE',
            ),
          ),
        ],
        child: TranslationProvider(
          child: MaterialApp(
            locale: AppLocale.en.flutterLocale,
            supportedLocales: AppLocaleUtils.supportedLocales,
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: const UserGeneralSettingsScreen(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Default visibility'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Public').last);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    // In the user's language, not the API's English diagnostic.
    expect(
      find.text(
        'Update failed: This change is not available on this server '
        'version yet.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('(userSettings)'), findsNothing);
    expect(find.textContaining('Update failed'), findsOneWidget);
    // The value on screen is still the server's, and the row works again.
    expect(find.text('Private'), findsOneWidget);
    await tester.tap(find.text('Default visibility'));
    await tester.pumpAndSettle();
    expect(find.text('Public'), findsOneWidget);
  });
}

class _CalendarSession extends AppSessionController {
  _CalendarSession()
    : super(
        AsyncData(
          AppSessionState(
            accounts: [
              Account(
                key: 'users/demo',
                baseUrl: _server,
                personalAccessToken: 'fixture-pat',
                user: const User(
                  name: 'users/demo',
                  username: 'demo',
                  displayName: 'Demo',
                  avatarUrl: '',
                  description: '',
                ),
                instanceProfile: const InstanceProfile(
                  version: '26.11.3',
                  mode: '',
                  instanceUrl: '',
                  owner: '',
                ),
              ),
            ],
            currentKey: 'users/demo',
          ),
        ),
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestDevicePreferencesController extends DevicePreferencesController {
  _TestDevicePreferencesController(Ref ref)
    : super(ref, _TestDevicePreferencesRepository());
}

class _TestDevicePreferencesRepository extends DevicePreferencesRepository {
  _TestDevicePreferencesRepository()
    : super(PreferencesMigrationService(const FlutterSecureStorage()));

  @override
  Future<StorageReadResult<DevicePreferences>> readWithStatus() async {
    return StorageReadResult.success(
      DevicePreferences.defaultsForLanguage(AppLanguage.en),
    );
  }

  @override
  Future<DevicePreferences> read() async {
    return DevicePreferences.defaultsForLanguage(AppLanguage.en);
  }

  @override
  Future<void> write(DevicePreferences prefs) async {}
}
