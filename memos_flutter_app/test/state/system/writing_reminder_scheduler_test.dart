import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/core/storage_read.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/app_preferences.dart';
import 'package:memos_flutter_app/data/models/device_preferences.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/memo_reminder.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/state/settings/device_preferences_provider.dart';
import 'package:memos_flutter_app/state/settings/preferences_migration_service.dart';
import 'package:memos_flutter_app/state/settings/reminder_settings_provider.dart';
import 'package:memos_flutter_app/state/system/database_provider.dart';
import 'package:memos_flutter_app/state/system/reminder_scheduler.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const notifications = MethodChannel(
    'dexterous.com/flutter/local_notifications',
  );
  const permission = MethodChannel('flutter.baseflow.com/permissions/methods');
  const timezone = MethodChannel('flutter_timezone');
  final calls = <MethodCall>[];
  final pending = <int, Map<dynamic, dynamic>>{};
  var granted = true;
  var exact = true;
  var scheduleFailure = false;
  var exactFailure = false;
  var zone = 'Asia/Taipei';
  Map<String, Object?>? launch;
  Completer<void>? scheduleBlock;
  late ProviderContainer container;
  late _Session session;
  late _Database db;
  late ReminderScheduler scheduler;

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    FlutterSecureStorage.setMockInitialValues({});
    calls.clear();
    pending.clear();
    granted = true;
    exact = true;
    scheduleFailure = false;
    exactFailure = false;
    zone = 'Asia/Taipei';
    launch = null;
    scheduleBlock = null;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(timezone, (_) async => zone);
    messenger.setMockMethodCallHandler(
      permission,
      (call) async => granted ? 1 : 0,
    );
    messenger.setMockMethodCallHandler(notifications, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'initialize':
          return true;
        case 'getNotificationAppLaunchDetails':
          return launch ?? {'notificationLaunchedApp': false};
        case 'canScheduleExactNotifications':
          return exact;
        case 'cancelAll':
          pending.clear();
          return null;
        case 'cancel':
          pending.remove((call.arguments as Map)['id']);
          return null;
        case 'zonedSchedule':
          await scheduleBlock?.future;
          final args = call.arguments as Map;
          if (scheduleFailure ||
              (exactFailure &&
                  (args['platformSpecifics'] as Map)['scheduleMode'] ==
                      'exactAllowWhileIdle')) {
            throw PlatformException(code: 'exact_alarms_not_permitted');
          }
          pending[args['id'] as int] = args;
          return null;
        case 'pendingNotificationRequests':
          return pending.values
              .map(
                (args) => {
                  'id': args['id'],
                  'title': args['title'],
                  'body': args['body'],
                  'payload': args['payload'],
                },
              )
              .toList();
        default:
          return null;
      }
    });
    session = _Session();
    db = _Database();
    container = ProviderContainer(
      overrides: [
        appSessionProvider.overrideWith((_) => session),
        devicePreferencesRepositoryProvider.overrideWithValue(
          _DeviceRepository(),
        ),
        reminderSettingsRepositoryProvider.overrideWithValue(
          _SettingsRepository(),
        ),
        databaseProvider.overrideWithValue(db),
        reminderSchedulerProvider.overrideWith(
          (ref) => ReminderScheduler(ref, androidSdkInt: 37),
        ),
      ],
    );
    container.read(devicePreferencesProvider);
    container.read(reminderSettingsProvider);
    await Future<void>.delayed(Duration.zero);
    container.read(reminderSettingsLoadedProvider.notifier).state = true;
    scheduler = container.read(reminderSchedulerProvider);
  });

  tearDown(() async {
    await scheduler.dispose();
    container.dispose();
    debugDefaultTargetPlatformOverride = null;
  });

  Future<void> settings({
    bool writing = true,
    bool memos = false,
    int minutes = 1200,
  }) async {
    await container
        .read(reminderSettingsProvider.notifier)
        .setAll(
          ReminderSettings.defaultsFor(AppLanguage.en).copyWith(
            writingReminderEnabled: writing,
            enabled: memos,
            writingReminderMinutes: minutes,
            dndEnabled: true,
            dndStartMinutes: 0,
            dndEndMinutes: 1439,
          ),
          triggerSync: false,
        );
  }

  test(
    'writing reminder survives disabled memo reminders and quiet hours',
    () async {
      await settings();
      await scheduler.rescheduleAll();
      final writing = pending[ReminderScheduler.writingReminderId]!;
      expect(jsonDecode(writing['payload'] as String), {'type': 'writing'});
      expect(writing['matchDateTimeComponents'], DateTimeComponents.time.index);
      expect(writing['timeZoneName'], 'Asia/Taipei');
      expect(
        (writing['platformSpecifics'] as Map)['channelId'],
        ReminderScheduler.writingChannelId,
      );
      expect((writing['platformSpecifics'] as Map)['playSound'], true);
      expect(db.reads, 0);
    },
  );

  test(
    'empty memo list and repeated memo changes preserve daily writing',
    () async {
      await settings(memos: true);
      await scheduler.rescheduleAll();
      expect(pending.keys, [ReminderScheduler.writingReminderId]);
      await scheduler.rescheduleAll();
      expect(pending.length, 1);
      await settings();
      await scheduler.rescheduleAll();
      expect(pending.keys, [ReminderScheduler.writingReminderId]);
    },
  );

  test('disabling writing preserves scheduled memo reminders', () async {
    db.rows = [
      {
        'memo_uid': 'memo',
        'mode': 'single',
        'times_json': MemoReminder.encodeTimes([
          DateTime.now().add(const Duration(days: 1)),
        ]),
      },
    ];
    // Disable quiet hours so a normal memo schedule is generated.
    await settings(memos: true);
    final notifier = container.read(reminderSettingsProvider.notifier);
    await notifier.setAll(
      container.read(reminderSettingsProvider).copyWith(dndEnabled: false),
      triggerSync: false,
    );
    await scheduler.rescheduleAll();
    expect(pending.length, 2);
    await notifier.setAll(
      container
          .read(reminderSettingsProvider)
          .copyWith(writingReminderEnabled: false),
      triggerSync: false,
    );
    await scheduler.rescheduleAll();
    expect(pending.length, 1);
    expect(pending.containsKey(ReminderScheduler.writingReminderId), false);
    expect(jsonDecode(pending.values.single['payload'] as String), {
      'memo_uid': 'memo',
    });
  });

  test(
    'denied notifications cancel schedules without changing user preferences',
    () async {
      await settings();
      await scheduler.rescheduleAll();
      granted = false;
      await scheduler.rescheduleAll();
      expect(pending, isEmpty);
      expect(
        container.read(reminderSettingsProvider).writingReminderEnabled,
        true,
      );
      expect((await scheduler.scheduleWritingTestReminder()).ok, false);
    },
  );

  test(
    'missing exact permission or failed exact scheduling falls back',
    () async {
      await settings();
      exact = false;
      await scheduler.rescheduleAll();
      expect(
        (pending.values.single['platformSpecifics'] as Map)['scheduleMode'],
        'inexactAllowWhileIdle',
      );
      exact = true;
      exactFailure = true;
      await scheduler.rescheduleAll();
      expect(
        (pending.values.single['platformSpecifics'] as Map)['scheduleMode'],
        'inexactAllowWhileIdle',
      );
    },
  );

  test('scheduling failure propagates and retry succeeds', () async {
    await settings();
    scheduleFailure = true;
    await expectLater(
      scheduler.rescheduleAll(),
      throwsA(isA<PlatformException>()),
    );
    scheduleFailure = false;
    await scheduler.rescheduleAll();
    expect(pending.length, 1);
  });

  test(
    'rapid time changes settle on latest state and logout cancels all',
    () async {
      await settings();
      scheduleBlock = Completer<void>();
      final first = scheduler.rescheduleAll();
      // Wait until the initial pass reaches the native scheduling call.
      while (!calls.any((call) => call.method == 'zonedSchedule')) {
        await Future<void>.delayed(Duration.zero);
      }
      await settings(minutes: 735);
      final latest = scheduler.rescheduleAll();
      scheduleBlock!.complete();
      await Future.wait([first, latest]);
      expect(pending.length, 1);
      expect(pending.values.single['scheduledDateTime'], contains('12:15'));
      session.logout();
      await scheduler.rescheduleAll();
      expect(pending, isEmpty);
    },
  );

  test(
    'device zone is refreshed and test is a separate one-shot notification',
    () async {
      await settings();
      await scheduler.rescheduleAll();
      zone = 'America/New_York';
      await scheduler.rescheduleAll();
      expect(pending.values.single['timeZoneName'], zone);
      final result = await scheduler.scheduleWritingTestReminder();
      expect(result.ok, true);
      expect(pending.length, 2);
      final test = pending[ReminderScheduler.writingTestReminderId]!;
      expect(test.containsKey('matchDateTimeComponents'), false);
      expect(jsonDecode(test['payload'] as String), {
        'type': 'writing',
        'account_key': 'test',
      });
    },
  );

  test(
    'resume and settings changes keep the test at its original time',
    () async {
      await settings();
      await scheduler.scheduleWritingTestReminder();
      final original = pending[ReminderScheduler.writingTestReminderId]!;
      await scheduler.rescheduleAll(caller: 'lifecycle_resume');
      expect(pending[ReminderScheduler.writingTestReminderId], same(original));
      await settings(minutes: 735, memos: true);
      await scheduler.rescheduleAll();
      expect(pending[ReminderScheduler.writingTestReminderId], same(original));
      expect(
        pending[ReminderScheduler.writingReminderId]!['scheduledDateTime'],
        contains('12:15'),
      );
    },
  );

  test('writing test works with both reminder switches disabled', () async {
    await settings(writing: false);
    final result = await scheduler.scheduleWritingTestReminder();
    expect(result.ok, true);
    final original = pending[ReminderScheduler.writingTestReminderId]!;
    await scheduler.rescheduleAll(caller: 'lifecycle_resume');
    expect(pending.keys, [ReminderScheduler.writingTestReminderId]);
    expect(pending.values.single, same(original));
    await scheduler.cancelAll();
    expect(pending, isEmpty);
  });

  test('account switch and notification denial cancel writing tests', () async {
    await settings();
    await scheduler.scheduleWritingTestReminder();
    await session.switchAccount('other');
    await scheduler.rescheduleAll();
    expect(pending.containsKey(ReminderScheduler.writingTestReminderId), false);
    await scheduler.scheduleWritingTestReminder();
    granted = false;
    await scheduler.rescheduleAll();
    expect(pending, isEmpty);
  });

  test(
    'a recreated scheduler keeps the native test owned by this account',
    () async {
      await settings(writing: false);
      await scheduler.scheduleWritingTestReminder();
      final original = pending[ReminderScheduler.writingTestReminderId]!;
      container.invalidate(reminderSchedulerProvider);
      scheduler = container.read(reminderSchedulerProvider);
      await scheduler.rescheduleAll();
      expect(pending.values.single, same(original));
    },
  );

  test('legacy test payload without account ownership is canceled', () async {
    await settings(writing: false);
    await scheduler.scheduleWritingTestReminder();
    pending[ReminderScheduler.writingTestReminderId]!['payload'] =
        '{"type":"writing"}';
    await scheduler.rescheduleAll();
    expect(pending, isEmpty);
  });

  test(
    'cancel waits for an in-flight reconciliation and clears its result',
    () async {
      await settings();
      scheduleBlock = Completer<void>();
      final pass = scheduler.rescheduleAll();
      while (!calls.any((call) => call.method == 'zonedSchedule')) {
        await Future<void>.delayed(Duration.zero);
      }
      final cancellation = scheduler.cancelAll();
      scheduleBlock!.complete();
      await Future.wait([pass, cancellation]);
      expect(pending, isEmpty);
      await scheduler.rescheduleAll();
      expect(pending.length, 1);
    },
  );

  test(
    'reconciliation during test scheduling preserves the completed test',
    () async {
      await settings(writing: false);
      scheduleBlock = Completer<void>();
      final testing = scheduler.scheduleWritingTestReminder();
      while (!calls.any((call) => call.method == 'zonedSchedule')) {
        await Future<void>.delayed(Duration.zero);
      }
      final reconciliation = scheduler.rescheduleAll(
        caller: 'lifecycle_resume',
      );
      scheduleBlock!.complete();
      expect((await testing).ok, true);
      await reconciliation;
      expect(pending.keys, [ReminderScheduler.writingTestReminderId]);
      expect(calls.where((call) => call.method == 'zonedSchedule').length, 1);
    },
  );

  test(
    'logout during test scheduling cancels the completed native schedule',
    () async {
      await settings(writing: false);
      scheduleBlock = Completer<void>();
      final testing = scheduler.scheduleWritingTestReminder();
      while (!calls.any((call) => call.method == 'zonedSchedule')) {
        await Future<void>.delayed(Duration.zero);
      }
      session.logout();
      final reconciliation = scheduler.rescheduleAll();
      scheduleBlock!.complete();
      expect((await testing).ok, false);
      await reconciliation;
      expect(pending, isEmpty);
    },
  );

  test('test scheduling failures report an error and allow retry', () async {
    await settings(writing: false);
    scheduleFailure = true;
    await expectLater(
      scheduler.scheduleWritingTestReminder(),
      throwsA(isA<PlatformException>()),
    );
    scheduleFailure = false;
    expect((await scheduler.scheduleWritingTestReminder()).ok, true);
  });

  test('non-Android platforms do not schedule writing notifications', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    await settings();
    await scheduler.rescheduleAll();
    expect(calls.where((call) => call.method == 'zonedSchedule'), isEmpty);
  });

  test(
    'cold launch writing payload dispatches home even without a ready account',
    () async {
      session.logout();
      launch = {
        'notificationLaunchedApp': true,
        'notificationResponse': {
          'notificationResponseType': 0,
          'payload': '{"type":"writing"}',
        },
      };
      final target = Completer<ReminderTapPayload>();
      scheduler.setTapHandler((payload) async {
        target.complete(payload);
      });
      await scheduler.initialize();
      expect((await target.future).target, ReminderTapTarget.home);
      expect(db.reads, 0);
    },
  );
}

class _Session extends AppSessionController {
  _Session()
    : super(
        AsyncValue.data(
          AppSessionState(
            accounts: [
              Account(
                key: 'test',
                baseUrl: Uri.parse('https://example.invalid'),
                personalAccessToken: '',
                user: const User.empty(),
                instanceProfile: const InstanceProfile.empty(),
              ),
            ],
            currentKey: 'test',
          ),
        ),
      );
  void logout() => state = const AsyncValue.data(
    AppSessionState(accounts: [], currentKey: null),
  );
  @override
  Future<void> switchAccount(String key) async {
    state = AsyncValue.data(
      AppSessionState(
        accounts: [
          Account(
            key: key,
            baseUrl: Uri.parse('https://example.invalid'),
            personalAccessToken: '',
            user: const User.empty(),
            instanceProfile: const InstanceProfile.empty(),
          ),
        ],
        currentKey: key,
      ),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SettingsRepository extends ReminderSettingsRepository {
  _SettingsRepository()
    : super(const FlutterSecureStorage(), accountKey: 'test');
  ReminderSettings value = ReminderSettings.defaultsFor(AppLanguage.en);
  @override
  Future<ReminderSettings?> read() async => value;
  @override
  Future<void> write(ReminderSettings settings) async {
    value = settings;
  }
}

class _DeviceRepository extends DevicePreferencesRepository {
  _DeviceRepository()
    : super(PreferencesMigrationService(const FlutterSecureStorage()));
  @override
  Future<StorageReadResult<DevicePreferences>> readWithStatus() async =>
      StorageReadResult.success(
        DevicePreferences.defaultsForLanguage(AppLanguage.en),
      );
}

class _Database extends AppDatabase {
  _Database() : super(dbName: 'writing-test');
  int reads = 0;
  List<Map<String, dynamic>> rows = [];
  @override
  Future<List<Map<String, dynamic>>> listMemoReminders() async {
    reads++;
    return rows;
  }

  @override
  Future<void> upsertMemoReminder({
    required String memoUid,
    required String mode,
    required String timesJson,
  }) async {
    rows = [
      {'memo_uid': memoUid, 'mode': mode, 'times_json': timesJson},
    ];
  }
}
