import '../../test_support.dart';
import 'package:memos_flutter_app/application/sync/webdav_sync_service.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/data/models/memo_reminder.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/state/system/database_provider.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/app.dart';
import 'package:memos_flutter_app/application/legal/legal_consent_policy.dart';
import 'package:memos_flutter_app/application/sync/sync_coordinator.dart';
import 'package:memos_flutter_app/application/sync/sync_dependencies.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/application/sync/webdav_backup_service.dart';
import 'package:memos_flutter_app/core/storage_read.dart';
import 'package:memos_flutter_app/data/logs/sync_queue_progress_tracker.dart';
import 'package:memos_flutter_app/data/models/account.dart';

import 'package:memos_flutter_app/data/models/device_preferences.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/models/location_settings.dart';
import 'package:memos_flutter_app/data/models/memo_template_settings.dart';
import 'package:memos_flutter_app/data/models/user_setting.dart';
import 'package:memos_flutter_app/data/models/webdav_backup_state.dart';
import 'package:memos_flutter_app/data/models/webdav_settings.dart';
import 'package:memos_flutter_app/data/models/workspace_preferences.dart';
import 'package:memos_flutter_app/data/repositories/location_settings_repository.dart';
import 'package:memos_flutter_app/data/repositories/memo_template_settings_repository.dart';
import 'package:memos_flutter_app/data/repositories/scene_micro_guide_repository.dart';
import 'package:memos_flutter_app/data/repositories/webdav_backup_state_repository.dart';
import 'package:memos_flutter_app/features/auth/login_screen.dart';
import 'package:memos_flutter_app/features/home/main_home_page.dart';
import 'package:memos_flutter_app/features/memos/memo_detail_screen.dart';
import 'package:memos_flutter_app/features/memos/memo_markdown.dart';
import 'package:memos_flutter_app/features/memos/memos_list_screen.dart';
import 'package:memos_flutter_app/features/memos/widgets/memos_list_memo_card.dart';
import 'package:memos_flutter_app/features/memos/widgets/memos_list_screen_body.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';
import 'package:memos_flutter_app/state/memos/memos_list_providers.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';

import 'package:memos_flutter_app/state/memos/sync_queue_provider.dart';
import 'package:memos_flutter_app/state/settings/device_preferences_provider.dart';
import 'package:memos_flutter_app/state/settings/location_settings_provider.dart';
import 'package:memos_flutter_app/state/settings/memo_template_settings_provider.dart';
import 'package:memos_flutter_app/state/settings/preferences_migration_service.dart';
import 'package:memos_flutter_app/state/settings/preferences_provider.dart';
import 'package:memos_flutter_app/state/settings/reminder_settings_provider.dart';
import 'package:memos_flutter_app/state/settings/user_settings_provider.dart';
import 'package:memos_flutter_app/state/settings/workspace_preferences_provider.dart';
import 'package:memos_flutter_app/state/sync/sync_coordinator_provider.dart';
import 'package:memos_flutter_app/state/system/local_library_provider.dart';
import 'package:memos_flutter_app/state/system/logging_provider.dart';
import 'package:memos_flutter_app/state/system/notifications_provider.dart';
import 'package:memos_flutter_app/state/system/reminder_providers.dart';
import 'package:memos_flutter_app/state/system/scene_micro_guide_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';
import 'package:memos_flutter_app/state/tags/tag_color_lookup.dart';
import 'package:package_info_plus/package_info_plus.dart';

const _uid = 'offline-first-seed';
const _content = 'Offline private seed';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());

  for (final firstLogin in [false, true]) {
    testWidgets(
      firstLogin
          ? 'Android 26.10.0 Auto first login shows and opens the first SQLite memo'
          : 'restored workspace shows and opens the first SQLite memo',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        const window = MethodChannel('window_manager');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(
          window,
          (call) async => switch (call.method) {
            'isVisible' => true,
            'isMaximized' || 'isMinimized' => false,
            _ => null,
          },
        );
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(420, 900);
        addTearDown(() {
          tester.view.resetDevicePixelRatio();
          tester.view.resetPhysicalSize();
          debugDefaultTargetPlatformOverride = null;
          messenger.setMockMethodCallHandler(window, null);
        });
        LocaleSettings.setLocale(AppLocale.en);
        PackageInfo.setMockInitialValues(
          appName: 'MemoFlow',
          packageName: 'test.memoflow',
          version: MemoFlowLegalConsentPolicy.requiredSinceAppVersion,
          buildNumber: '1',
          buildSignature: '',
        );
        final dbName = uniqueDbName('first_uid');
        final db = AppDatabase(dbName: dbName, workspaceKey: 'users/1');
        final session = _OfflineSession(signedIn: !firstLogin);
        final list = find.byType(MemosListScreen);
        final body = find.byType(MemosListScreenBody);
        final target = find.descendant(
          of: list,
          matching: find.byWidgetPredicate(
            (w) => w is MemoListCard && w.memo.uid == _uid,
          ),
        );
        final markdown = find.descendant(
          of: target,
          matching: find.byWidgetPredicate(
            (w) => w is MemoMarkdown && w.data == _content,
          ),
        );
        final errors = <Object>[];
        StreamProvider<List<LocalMemo>>? query;
        late ProviderContainer root;
        void captureFrame() {
          final error = tester.takeException();
          if (error != null) errors.add(error);
          if (body.evaluate().length != 1) return;
          final element = tester.element(body);
          final data = (element.widget as MemosListScreenBody).data;
          expect(ProviderScope.containerOf(element, listen: false), same(root));
          expect(data.viewState.query.sourceKind.name, 'stream');
          final active = memosStreamProvider(data.viewState.query.baseQuery);
          query ??= active;
          expect(active, query, reason: 'the list retains its workspace query');
        }

        Future<void> pump() async {
          await tester.pump(const Duration(milliseconds: 100));
          captureFrame();
          if (list.evaluate().isNotEmpty) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
          }
        }

        Future<void> awaitQuery(bool Function(List<LocalMemo>) ready) async {
          for (var i = 0; i < 100; i++) {
            final activeQuery = query;
            final rows = activeQuery == null
                ? null
                : root.read(activeQuery).valueOrNull;
            if (rows != null && ready(rows)) return;
            // Drain the FFI isolate outside the widget test's fake clock.
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await pump();
          }
          fail('The real list query did not return the expected SQLite rows');
        }

        try {
          await tester.pumpWidget(_buildHarness(db, session));
          final app = tester.element(find.byType(App));
          root = ProviderScope.containerOf(app, listen: false);
          for (var i = 0; i < 45; i++) {
            await pump();
          }
          final home = find.byType(MainHomePage);
          final initialRoute = ModalRoute.of(tester.element(home));
          expect(initialRoute?.settings.name, '/');
          if (firstLogin) {
            final login = find.byType(LoginScreen);
            final ctx = tester.element(login);
            expect(Navigator.of(ctx).canPop(), isFalse);
            expect(
              find.descendant(
                of: login,
                matching: find.text(ctx.t.strings.common.auto),
              ),
              findsOneWidget,
            );
            final fields = find.descendant(
              of: login,
              matching: find.byType(TextFormField),
            );
            await tester.enterText(fields.at(0), 'offline.invalid');
            await tester.enterText(fields.at(1), 'synthetic-user');
            await tester.enterText(fields.at(2), 'synthetic-password');
            FocusManager.instance.primaryFocus?.unfocus();
            await pump();
            final connect = find.text(ctx.t.strings.login.connect.action);
            await tester.ensureVisible(connect);
            await tester.tap(connect);
            for (var i = 0; i < 30; i++) {
              await pump();
            }
            expect(session.passwordCalls, 1);
          }
          expect(
            root.read(appSessionProvider).requireValue.currentKey,
            db.workspaceKey,
          );
          await awaitQuery((rows) => rows.isEmpty);
          expect(target, findsNothing);
          final readBack = await tester.runAsync(() async {
            await db.upsertMemo(
              uid: _uid,
              content: _content,
              visibility: 'PRIVATE',
              pinned: false,
              state: 'NORMAL',
              createTimeSec: 1760000000,
              updateTimeSec: 1760000000,
              tags: const [],
              attachments: const [],
              location: null,
              syncState: 0,
            );
            return (await db.getMemoByUid(_uid))?['uid'];
          });
          expect(readBack, _uid);
          await awaitQuery(
            (rows) => rows.length == 1 && rows.single.uid == _uid,
          );
          for (var i = 0; i < 10; i++) {
            await pump();
          }
          expect(
            target.hitTestable(),
            findsOneWidget,
            reason:
                'first UID must be hit-testable after the real list transition',
          );
          expect(markdown.hitTestable(), findsOneWidget);
          expect(errors, isEmpty);
          expect(
            find.byType(MainHomePage, skipOffstage: false),
            findsOneWidget,
          );
          expect(ModalRoute.of(tester.element(home)), same(initialRoute));
          expect(initialRoute?.isCurrent, isTrue);
          expect(find.byType(LoginScreen), findsNothing);
          final data = tester.widget<MemosListScreenBody>(body).data;
          expect(data.memosLoading, isFalse);
          expect(
            root.getAllProviderElements().where(
              (element) => element.origin == query && element.hasListeners,
            ),
            hasLength(1),
            reason: 'the mounted list still consumes the original query',
          );
          expect(data.visibleMemos.map((memo) => memo.uid), [_uid]);
          expect(
            find.descendant(
              of: body,
              matching: find.byType(SliverAnimatedList),
            ),
            findsOneWidget,
          );
          final key = tester.widget<MemoListCard>(target).key as GlobalKey;
          expect(key.currentContext, same(tester.element(target)));

          await tester.tap(target.hitTestable());
          for (var i = 0; i < 10; i++) {
            await pump();
          }
          final detail = tester.widget<MemoDetailScreen>(
            find.byType(MemoDetailScreen),
          );
          expect(detail.initialMemo.uid, _uid);
          expect(errors, isEmpty);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          debugDefaultTargetPlatformOverride = null;
          await tester.runAsync(() async {
            await db.close();
            await deleteTestDatabase(dbName);
          });
        }
      },
    );
  }
}

final class _OfflineSession extends AppSessionController {
  _OfflineSession({required bool signedIn})
    : super(
        AsyncData(
          AppSessionState(
            accounts: [if (signedIn) _account],
            currentKey: signedIn ? _account.key : null,
          ),
        ),
      );

  static final _account = Account(
    key: 'users/1',
    baseUrl: Uri.https('offline.invalid'),
    personalAccessToken: 'synthetic',
    user: const User(
      name: 'users/1',
      username: 'synthetic-user',
      displayName: 'Synthetic',
      avatarUrl: '',
      description: '',
    ),
    instanceProfile: const InstanceProfile(
      version: '26.10.0',
      mode: '',
      instanceUrl: '',
      owner: '',
    ),
  );
  int passwordCalls = 0;
  Account? get account => state.requireValue.currentAccount;

  @override
  Future<bool> connectAccount({
    required Uri baseUrl,
    required String? serverVersionOverride,
    ({String username, String password})? passwordCredentials,
    String? personalAccessToken,
    required Future<bool> Function(Account, InstanceProfile) beforePublish,
    bool Function()? isLoginActive,
    void Function()? onCommitStarted,
  }) async {
    expect(serverVersionOverride, isNull, reason: 'Auto, not a manual version');
    expect(baseUrl, _account.baseUrl);
    expect(passwordCredentials?.username, _account.user.username);
    expect(passwordCredentials?.password, isNotEmpty);
    expect(personalAccessToken, isNull);
    passwordCalls++;
    if (!await beforePublish(_account, _account.instanceProfile) ||
        isLoginActive?.call() == false) {
      return false;
    }
    onCommitStarted!.call();
    state = AsyncData(
      AppSessionState(accounts: [_account], currentKey: _account.key),
    );
    return true;
  }

  @override
  Future<void> refreshCurrentUser({bool ignoreErrors = true}) async {}

  @override
  bool resolveUseLegacyApiForAccount({
    required Account account,
    required bool globalDefault,
  }) => globalDefault;

  @override
  InstanceProfile resolveEffectiveInstanceProfileForAccount({
    required Account account,
  }) => account.instanceProfile;

  @override
  String resolveEffectiveServerVersionForAccount({required Account account}) =>
      account.instanceProfile.version;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _buildHarness(AppDatabase db, _OfflineSession session) {
  final prefs = _TestDevicePreferencesRepository(
    DevicePreferences.defaultsForLanguage(AppLanguage.en).copyWith(
      onboardingMode: AppOnboardingMode.server,
      lastSeenAppVersion: MemoFlowLegalConsentPolicy.requiredSinceAppVersion,
    ),
  );
  return ProviderScope(
    overrides: [
      databaseProvider.overrideWithValue(db),
      appSessionProvider.overrideWith((ref) => session),
      currentWorkspacePreferencesProvider.overrideWith(
        (ref) => _TestWorkspacePreferencesController(
          ref,
          initial: WorkspacePreferences.defaults,
        ),
      ),
      secureStorageProvider.overrideWithValue(_MemorySecureStorage()),
      appPreferencesProvider.overrideWith(
        (ref) => _TestAppPreferencesController(ref),
      ),

      devicePreferencesRepositoryProvider.overrideWithValue(prefs),
      locationSettingsProvider.overrideWith(
        (ref) => _TestLocationSettingsController(ref),
      ),
      reminderSettingsProvider.overrideWith(
        (ref) => _TestReminderSettingsController(ref),
      ),
      memoTemplateSettingsProvider.overrideWith(
        (ref) => _TestMemoTemplateSettingsController(ref),
      ),
      sceneMicroGuideProvider.overrideWith(
        (ref) => _TestSceneMicroGuideController(),
      ),
      syncCoordinatorProvider.overrideWith(
        (ref) => _TestSyncCoordinator(db, session),
      ),
      shortcutsProvider.overrideWith((ref, source) async => const []),
      tagStatsProvider.overrideWith((ref) => Stream.value(const <TagStat>[])),
      tagColorLookupProvider.overrideWith((ref) => TagColorLookup(const [])),
      memoReminderMapProvider.overrideWith(
        (ref) => const <String, MemoReminder>{},
      ),
      currentLocalLibraryProvider.overrideWith((ref) => null),
      memosListOutboxStatusProvider.overrideWith(
        (ref) => Stream.value(const OutboxMemoStatus.empty()),
      ),
      memosListNormalMemoCountProvider.overrideWith((ref) => Stream.value(1)),
      userGeneralSettingProvider.overrideWith(
        (ref) async => const UserGeneralSetting(),
      ),
      syncQueueProgressTrackerProvider.overrideWith(
        (ref) => SyncQueueProgressTracker(),
      ),
      unreadNotificationCountProvider.overrideWith((ref) => 0),
      syncQueuePendingCountProvider.overrideWith((ref) => Stream.value(0)),
      syncQueueAttentionCountProvider.overrideWith((ref) => Stream.value(0)),
    ],
    child: const App(),
  );
}

class _MemorySecureStorage extends FlutterSecureStorage {
  final Map<String, String> _values = <String, String>{};

  @override
  Future<void> write({
    required String key,
    required String? value,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      _values.remove(key);
      return;
    }
    _values[key] = value;
  }

  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    return _values[key];
  }

  @override
  Future<void> delete({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    _values.remove(key);
  }
}

class _TestAppPreferencesRepository extends AppPreferencesRepository {
  _TestAppPreferencesRepository()
    : super(_MemorySecureStorage(), accountKey: null);

  @override
  Future<void> clear() async {}

  @override
  Future<AppPreferences> read() async {
    return AppPreferences.defaultsForLanguage(AppLanguage.en);
  }

  @override
  Future<StorageReadResult<AppPreferences>> readWithStatus() async {
    return StorageReadResult.success(
      AppPreferences.defaultsForLanguage(AppLanguage.en),
    );
  }

  @override
  Future<void> write(AppPreferences prefs) async {}
}

class _TestAppPreferencesController extends AppPreferencesController {
  _TestAppPreferencesController(Ref ref)
    : super(
        ref,
        _TestAppPreferencesRepository(),
        onLoaded: () {
          ref.read(appPreferencesLoadedProvider.notifier).state = true;
        },
      );
}

class _TestDevicePreferencesRepository extends DevicePreferencesRepository {
  _TestDevicePreferencesRepository(this._stored)
    : super(PreferencesMigrationService(const FlutterSecureStorage()));

  DevicePreferences _stored;

  DevicePreferences get stored => _stored;

  @override
  Future<StorageReadResult<DevicePreferences>> readWithStatus() async {
    return StorageReadResult.success(_stored);
  }

  @override
  Future<DevicePreferences> read() async {
    return _stored;
  }

  @override
  Future<void> write(DevicePreferences prefs) async {
    _stored = prefs;
  }
}

class _TestLocationSettingsController extends LocationSettingsController {
  _TestLocationSettingsController(Ref ref)
    : super(ref, _TestLocationSettingsRepository());
}

class _TestLocationSettingsRepository extends LocationSettingsRepository {
  _TestLocationSettingsRepository()
    : super(_MemorySecureStorage(), accountKey: 'test-account');

  @override
  Future<void> clear() async {}

  @override
  Future<LocationSettings> read() async => LocationSettings.defaults;

  @override
  Future<void> write(LocationSettings settings) async {}
}

class _TestReminderSettingsController extends ReminderSettingsController {
  _TestReminderSettingsController(Ref ref)
    : super(
        ref,
        _TestReminderSettingsRepository(),
        onLoaded: () {
          ref.read(reminderSettingsLoadedProvider.notifier).state = true;
        },
      );
}

class _TestReminderSettingsRepository extends ReminderSettingsRepository {
  _TestReminderSettingsRepository()
    : super(_MemorySecureStorage(), accountKey: null);

  @override
  Future<ReminderSettings?> read() async {
    return ReminderSettings.defaultsFor(AppLanguage.en);
  }

  @override
  Future<void> write(ReminderSettings settings) async {}
}

class _TestMemoTemplateSettingsController
    extends MemoTemplateSettingsController {
  _TestMemoTemplateSettingsController(Ref ref)
    : super(ref, _TestMemoTemplateSettingsRepository());
}

class _TestMemoTemplateSettingsRepository
    extends MemoTemplateSettingsRepository {
  _TestMemoTemplateSettingsRepository()
    : super(_MemorySecureStorage(), accountKey: 'test-account');

  @override
  Future<MemoTemplateSettings> read() async => MemoTemplateSettings.defaults;

  @override
  Future<void> write(MemoTemplateSettings settings) async {}

  @override
  Future<void> clear() async {}
}

class _TestSceneMicroGuideController extends SceneMicroGuideController {
  _TestSceneMicroGuideController()
    : super(SceneMicroGuideRepository(_MemorySecureStorage()));
}

class _TestSyncCoordinator extends SyncCoordinator {
  _TestSyncCoordinator(AppDatabase db, _OfflineSession session)
    : super(
        SyncDependencies(
          webDavSyncService: _FakeWebDavSyncService(),
          webDavBackupService: _FakeWebDavBackupService(),
          webDavBackupStateRepository: _FakeWebDavBackupStateRepository(),
          readWebDavSettings: () => WebDavSettings.defaults,
          readCurrentAccountKey: () => session.account?.key,
          readCurrentAccount: () => session.account,
          readCurrentLocalLibrary: () => null,
          readDatabase: () => db,
          runMemosSync: () async => const MemoSyncSuccess(),
        ),
      );
}

class _FakeWebDavSyncService implements WebDavSyncService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeWebDavBackupService implements WebDavBackupService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeWebDavBackupStateRepository implements WebDavBackupStateRepository {
  @override
  Future<void> clear() async {}

  @override
  Future<WebDavBackupState> read() async => WebDavBackupState.empty;

  @override
  Future<void> write(WebDavBackupState state) async {}
}

class _TestWorkspacePreferencesRepository
    extends WorkspacePreferencesRepository {
  _TestWorkspacePreferencesRepository(this._stored)
    : super(
        PreferencesMigrationService(const FlutterSecureStorage()),
        workspaceKey: 'test-workspace',
      );

  WorkspacePreferences _stored;

  @override
  Future<StorageReadResult<WorkspacePreferences>> readWithStatus() async {
    return StorageReadResult.success(_stored);
  }

  @override
  Future<WorkspacePreferences> read() async {
    return _stored;
  }

  @override
  Future<void> write(WorkspacePreferences prefs) async {
    _stored = prefs;
  }
}

class _TestWorkspacePreferencesController
    extends WorkspacePreferencesController {
  _TestWorkspacePreferencesController(
    Ref ref, {
    required WorkspacePreferences initial,
  }) : super(
         ref,
         _TestWorkspacePreferencesRepository(initial),
         onLoaded: () {
           ref.read(workspacePreferencesLoadedProvider.notifier).state = true;
         },
       ) {
    state = initial;
  }
}
