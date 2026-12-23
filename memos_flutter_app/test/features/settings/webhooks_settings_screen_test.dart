import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/core/storage_read.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/memos_pilot_writes.dart';
import 'package:memos_flutter_app/data/models/app_preferences.dart';
import 'package:memos_flutter_app/data/models/device_preferences.dart';
import 'package:memos_flutter_app/data/models/user_setting.dart';
import 'package:memos_flutter_app/features/settings/webhooks_settings_screen.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/settings/device_preferences_provider.dart';
import 'package:memos_flutter_app/state/settings/preferences_migration_service.dart';
import 'package:memos_flutter_app/state/settings/user_settings_provider.dart';

import 'settings_test_harness.dart';

// Nothing listens here: these tests only look at what the screen offers.
final _server = Uri.parse('http://127.0.0.1:9/');

const _hook = UserWebhook(
  name: 'users/demo/webhooks/w1',
  url: 'https://example.com/hook',
  displayName: 'Hook',
  createTime: null,
  updateTime: null,
  legacyId: null,
);

const _readOnlyText =
    'Adding, editing and deleting webhooks is not available on this server '
    'version yet.';

Widget _screen({
  required String serverVersion,
  required MemoApiVersion family,
  MemosPilotWrites writes = MemosPilotWrites.released,
}) => buildSettingsTestApp(
  home: const WebhooksSettingsScreen(),
  overrides: [
    devicePreferencesProvider.overrideWith(
      (ref) => _TestDevicePreferencesController(ref),
    ),
    memosApiProvider.overrideWithValue(
      MemoApiFacade.authenticated(
        baseUrl: _server,
        personalAccessToken: 'fixture-pat',
        version: family,
        serverVersion: serverVersion,
        pilotWrites: writes,
      ),
    ),
    userWebhooksProvider.overrideWith((ref) async => const [_hook]),
  ],
);

IconButton _button(WidgetTester tester, IconData icon) =>
    tester.widget<IconButton>(find.widgetWithIcon(IconButton, icon));

void main() {
  testWidgets('26.x says webhooks cannot be changed yet and offers no '
      'change', (tester) async {
    await tester.pumpWidget(
      _screen(serverVersion: '26.11.3', family: MemoApiVersion.v26113),
    );
    await tester.pumpAndSettle();

    expect(find.text('Hook'), findsOneWidget);
    expect(find.text(_readOnlyText), findsOneWidget);
    expect(_button(tester, Icons.add).onPressed, isNull);
    expect(_button(tester, Icons.edit_outlined).onPressed, isNull);
    expect(_button(tester, Icons.delete_outline).onPressed, isNull);
  });

  testWidgets('26.x with the webhooks switch on offers every change', (
    tester,
  ) async {
    await tester.pumpWidget(
      _screen(
        serverVersion: '26.11.3',
        family: MemoApiVersion.v26113,
        writes: const MemosPilotWrites(webhooks: true),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(_readOnlyText), findsNothing);
    expect(_button(tester, Icons.add).onPressed, isNotNull);
    expect(_button(tester, Icons.edit_outlined).onPressed, isNotNull);
    expect(_button(tester, Icons.delete_outline).onPressed, isNotNull);
  });

  testWidgets('0.31 keeps offering every change without a switch', (
    tester,
  ) async {
    await tester.pumpWidget(
      _screen(serverVersion: '0.31.0', family: MemoApiVersion.v031),
    );
    await tester.pumpAndSettle();

    expect(find.text(_readOnlyText), findsNothing);
    expect(_button(tester, Icons.add).onPressed, isNotNull);
    expect(_button(tester, Icons.edit_outlined).onPressed, isNotNull);
    expect(_button(tester, Icons.delete_outline).onPressed, isNotNull);
  });
}

class _TestDevicePreferencesController extends DevicePreferencesController {
  _TestDevicePreferencesController(Ref ref)
    : super(ref, _TestDevicePreferencesRepository()) {
    state = DevicePreferences.defaultsForLanguage(AppLanguage.en);
  }
}

class _TestDevicePreferencesRepository extends DevicePreferencesRepository {
  _TestDevicePreferencesRepository()
    : super(PreferencesMigrationService(const FlutterSecureStorage()));

  @override
  Future<StorageReadResult<DevicePreferences>> readWithStatus() async =>
      StorageReadResult.success(
        DevicePreferences.defaultsForLanguage(AppLanguage.en),
      );

  @override
  Future<DevicePreferences> read() async =>
      DevicePreferences.defaultsForLanguage(AppLanguage.en);

  @override
  Future<void> write(DevicePreferences prefs) async {}
}
