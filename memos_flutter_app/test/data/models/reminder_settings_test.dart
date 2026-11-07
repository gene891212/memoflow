import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:memos_flutter_app/data/models/app_preferences.dart';
import 'package:memos_flutter_app/state/settings/reminder_settings_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final defaults = ReminderSettings.defaultsFor(AppLanguage.en);

  test('old settings disable writing even if the fallback is enabled', () {
    final old = defaults.copyWith(enabled: true).toJson()
      ..remove('writingReminderEnabled')
      ..remove('writingReminderMinutes');
    final restored = ReminderSettings.fromJson(
      old,
      fallback: defaults.copyWith(
        writingReminderEnabled: true,
        writingReminderMinutes: 60,
      ),
    );
    expect(restored.enabled, true);
    expect(restored.writingReminderEnabled, false);
    expect(restored.writingReminderMinutes, 1200);
  });

  test('writing settings round-trip independently from memo preferences', () {
    final value = defaults.copyWith(
      writingReminderEnabled: true,
      writingReminderMinutes: 1439,
      dndEnabled: true,
    );
    final restored = ReminderSettings.fromJson(
      value.toJson(),
      fallback: defaults,
    );
    expect(restored.toJson(), value.toJson());
    expect(restored.enabled, false);
    expect(
      restored.copyWith(notificationTitle: 'Memo').writingReminderMinutes,
      1439,
    );
  });

  test('invalid stored minutes are bounded or use the initial time', () {
    for (final entry in <Object, int>{-2: 0, 9999: 1439, 'bad': 1200}.entries) {
      expect(
        ReminderSettings.fromJson({
          'writingReminderMinutes': entry.key,
        }, fallback: defaults).writingReminderMinutes,
        entry.value,
      );
    }
  });

  test('repository saves and isolates writing reminders per account', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final a = ReminderSettingsRepository(
      const FlutterSecureStorage(),
      accountKey: 'a',
    );
    final b = ReminderSettingsRepository(
      const FlutterSecureStorage(),
      accountKey: 'b',
    );
    await a.write(
      defaults.copyWith(
        writingReminderEnabled: true,
        writingReminderMinutes: 735,
      ),
    );
    expect((await a.read())!.writingReminderMinutes, 735);
    expect((await a.read())!.writingReminderEnabled, true);
    expect(await b.read(), isNull);
  });
}
