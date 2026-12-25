import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';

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
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/logs/sync_queue_progress_tracker.dart';
import 'package:memos_flutter_app/data/models/account.dart';

import 'package:memos_flutter_app/data/models/device_preferences.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/models/location_settings.dart';
import 'package:memos_flutter_app/data/models/memo_template_settings.dart';
import 'package:memos_flutter_app/data/models/webdav_backup_state.dart';
import 'package:memos_flutter_app/data/models/webdav_settings.dart';
import 'package:memos_flutter_app/data/models/workspace_preferences.dart';
import 'package:memos_flutter_app/data/repositories/location_settings_repository.dart';
import 'package:memos_flutter_app/data/repositories/memo_template_settings_repository.dart';
import 'package:memos_flutter_app/data/repositories/scene_micro_guide_repository.dart';
import 'package:memos_flutter_app/data/repositories/webdav_backup_state_repository.dart';
import 'package:memos_flutter_app/data/updates/update_config.dart';
import 'package:memos_flutter_app/data/updates/update_config_service.dart';
import 'package:memos_flutter_app/features/auth/login_screen.dart';
import 'package:memos_flutter_app/features/home/main_home_page.dart';
import 'package:memos_flutter_app/features/memos/memo_detail_screen.dart';
import 'package:memos_flutter_app/features/memos/memo_markdown.dart';
import 'package:memos_flutter_app/features/memos/memos_list_screen.dart';
import 'package:memos_flutter_app/features/memos/widgets/memos_list_memo_card.dart';
import 'package:memos_flutter_app/features/memos/widgets/memos_list_screen_body.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';
import 'package:memos_flutter_app/state/memos/login_provider.dart';
import 'package:memos_flutter_app/state/memos/memo_clip_card_providers.dart';
import 'package:memos_flutter_app/state/memos/memos_list_providers.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/memos/stats_providers.dart';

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
import 'package:memos_flutter_app/state/system/reminder_scheduler.dart';
import 'package:memos_flutter_app/state/system/scene_micro_guide_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';
import 'package:memos_flutter_app/state/system/update_config_provider.dart';
import 'package:memos_flutter_app/state/tags/tag_color_lookup.dart';
import 'package:package_info_plus/package_info_plus.dart';

const _uid = 'offline-first-seed';
const _content = 'Offline private seed';
const _user = 'users/synthetic-user';
const _calendarPath = '/api/$_user/settings/GENERAL';
const _v1Path = '/api/v1/$_user/settings/GENERAL';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late TestSupport support;
  setUpAll(() async => support = await initializeTestSupport());
  tearDownAll(() async => support.dispose());

  for (final (label, version, firstLogin, status) in [
    ('restored workspace', '26.10.0', false, 200),
    ('Android 26.10.0 Auto first login', '26.10.0', true, 200),
    ('Android 26.11.3 Auto first login', '26.11.3', true, 200),
    ('0.31.0 v1 settings', '0.31.0', false, 200),
    ('26.10.0 settings service error', '26.10.0', false, 503),
  ]) {
    testWidgets(
      '$label ${status == 200 ? 'automatically unblocks same-UID details' : 'keeps the existing manual close'}',
      (tester) => HttpOverrides.runWithHttpOverrides(() async {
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
        const localNotifier = MethodChannel('local_notifier');
        messenger.setMockMethodCallHandler(localNotifier, (_) async => null);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(420, 900);
        addTearDown(() {
          tester.view.resetDevicePixelRatio();
          tester.view.resetPhysicalSize();
          debugDefaultTargetPlatformOverride = null;
          messenger.setMockMethodCallHandler(window, null);
          messenger.setMockMethodCallHandler(localNotifier, null);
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
        final wire = (await tester.runAsync(
          () => _SettingsWire.start(version: version, status: status),
        ))!;
        final session = _OfflineSession(
          signedIn: !firstLogin,
          version: version,
          url: wire.url,
        );
        final overlay = find.byKey(
          const ValueKey('home-loading-overlay-visible'),
        );
        final hidden = find.byKey(
          const ValueKey('home-loading-overlay-hidden'),
        );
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
            final protocol = ctx.t.strings.login.protocol;
            await tester.tap(find.text('HTTPS').hitTestable());
            await tester.pumpAndSettle();
            await tester.tap(find.text(protocol.httpTitle));
            await tester.tap(find.text(protocol.useSelected));
            await tester.pumpAndSettle();
            await tester.enterText(fields.at(0), wire.url.authority);
            await tester.enterText(fields.at(1), 'synthetic-user');
            await tester.enterText(fields.at(2), 'synthetic-password');
            FocusManager.instance.primaryFocus?.unfocus();
            await pump();
            final connect = find.text(ctx.t.strings.login.connect.action);
            // Read before the login screen leaves the tree.
            final probeDone = find.text(
              ctx.t.strings.legacy.msg_version_probe_complete,
            );
            final confirmProbe = find.text(ctx.t.strings.common.confirm);
            await tester.ensureVisible(connect);
            await tester.tap(connect);
            for (var i = 0; i < 30; i++) {
              await pump();
            }
            expect(session.passwordCalls, 1);
            // Non-release builds report the login probe, as for every other
            // family; the workspace is already rendered behind the dialog.
            expect(probeDone, findsOneWidget);
            await tester.tap(confirmProbe);
            for (var i = 0; i < 5; i++) {
              await pump();
            }
            expect(probeDone, findsNothing);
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
          expect(target, findsOneWidget);
          expect(overlay, findsOneWidget);
          expect(target.hitTestable(), findsNothing);
          expect(root.read(resourcesProvider).hasValue, isTrue);
          expect(root.read(localStatsProvider).hasValue, isTrue);
          expect(
            tester
                .widget<LinearProgressIndicator>(
                  find.descendant(
                    of: overlay,
                    matching: find.byType(LinearProgressIndicator),
                  ),
                )
                .value,
            0.75,
            reason: 'settings is the only pending startup dependency',
          );
          wire.release.complete();
          for (var i = 0; i < 70; i++) {
            await pump();
            if (!root.read(userGeneralSettingProvider).isLoading) break;
          }
          for (var i = 0; i < 10; i++) {
            await pump();
          }
          final setting = root.read(userGeneralSettingProvider);
          final wentToRetiredRoute = wire.responses.contains((
            'GET',
            _v1Path,
            410,
          ));
          if (wentToRetiredRoute || status != 200) {
            expect(setting.hasValue, isFalse);
            expect(
              (setting.error as DioException).response?.statusCode,
              wentToRetiredRoute ? 410 : status,
            );
            expect(overlay, findsOneWidget);
            expect(target.hitTestable(), findsNothing);
          }
          if (status != 200) {
            expect(wire.responses, [('GET', _calendarPath, status)]);
            final close = find.descendant(
              of: overlay,
              matching: find.byType(OutlinedButton),
            );
            expect(close, findsNothing);
            await tester.pump(const Duration(seconds: 30));
            await tester.tap(close.hitTestable());
            for (var i = 0; i < 10; i++) {
              await pump();
            }
          }
          expect(
            overlay,
            findsNothing,
            reason:
                'GENERAL must unblock the overlay (wire: ${wire.responses})',
          );
          expect(hidden, findsOneWidget);
          if (status == 200) {
            expect(wire.responses, [('GET', wire.expectedPath, 200)]);
            expect(setting.requireValue.locale, 'en');
            expect(setting.requireValue.memoVisibility, 'PROTECTED');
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
          if (version == '26.11.3' || version == '0.31.0') {
            final expected = version == '26.11.3'
                ? '/api/memos/$_uid/relations'
                : '/api/v1/memos/$_uid/relations';
            expect(wire.relations, isNotEmpty);
            expect(
              wire.relations.toSet(),
              {('GET', expected, true, 200)},
              reason:
                  'same-UID detail must use only the supported authenticated relations GET',
            );
          }
          expect(wire.responses, [('GET', wire.expectedPath, status)]);
          expect(errors, isEmpty);
        } finally {
          // Drain SQLite work while the provider tree is still mounted.
          for (var i = 0; i < 5; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump();
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          debugDefaultTargetPlatformOverride = null;
          await tester.runAsync(() async {
            if (!wire.release.isCompleted) wire.release.complete();
            await wire.server.close(force: true);
            await db.close();
            await deleteTestDatabase(dbName);
          });
          // The client's pooled connection may have a 3 s idle timer.
          await tester.pump(const Duration(seconds: 4));
        }
      }, _PassthroughHttpOverrides()),
    );
  }
}

final class _OfflineSession extends AppSessionController {
  _OfflineSession({
    required bool signedIn,
    required String version,
    required Uri url,
  }) : this._(signedIn, _accountFor(version, url));

  _OfflineSession._(bool signedIn, this._account)
    : super(
        AsyncData(
          AppSessionState(
            accounts: [if (signedIn) _account],
            currentKey: signedIn ? _account.key : null,
          ),
        ),
      );

  final Account _account;

  static Account _accountFor(String version, Uri url) => Account(
    key: 'users/1',
    baseUrl: url,
    personalAccessToken: 'synthetic',
    user: const User(
      name: _user,
      username: 'synthetic-user',
      displayName: 'Synthetic',
      avatarUrl: '',
      description: '',
    ),
    instanceProfile: InstanceProfile(
      version: version,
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
    void Function(MemoApiVersion)? onVersionResolved,
    void Function()? onCommitStarted,
    String? undetectedVersionFallback,
    Future<bool> Function(String reportedVersion)? confirmUnverifiedVersion,
  }) async {
    expect(serverVersionOverride, isNull, reason: 'Auto, not a manual version');
    expect(baseUrl, _account.baseUrl);
    expect(passwordCredentials?.username, _account.user.username);
    expect(passwordCredentials?.password, isNotEmpty);
    expect(personalAccessToken, isNull);
    passwordCalls++;
    onVersionResolved?.call(
      parseMemoApiVersion(_account.instanceProfile.version)!,
    );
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

class _PassthroughHttpOverrides extends HttpOverrides {}

class _SettingsWire {
  _SettingsWire(this.server, this.expectedPath, this.status, this.version);

  final HttpServer server;
  final String expectedPath;
  final int status;
  final String version;
  final release = Completer<void>();
  final responses = <(String, String, int)>[];
  final relations = <(String, String, bool, int)>[];

  /// The live-update stream the signed-in app opens (0.31 and 26.x); kept
  /// apart so the settings requests are checked on their own.
  final streams = <String>[];

  Uri get url => Uri.http('127.0.0.1:${server.port}');

  static Future<_SettingsWire> start({
    required String version,
    required int status,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final wire = _SettingsWire(
      server,
      const {'26.10.0', '26.11.3'}.contains(version) ? _calendarPath : _v1Path,
      status,
      version,
    );
    server.listen(wire._respond);
    return wire;
  }

  Future<void> _respond(HttpRequest request) async {
    await release.future;
    final path = request.uri.path;
    if (path.endsWith('/sse')) {
      streams.add('${request.method} $path');
      request.response
        ..statusCode = HttpStatus.notFound
        ..persistentConnection = false;
      await request.response.close();
      return;
    }
    if (path.endsWith('/relations')) {
      final expected = version == '26.11.3'
          ? '/api/memos/$_uid/relations'
          : '/api/v1/memos/$_uid/relations';
      final authorized =
          request.headers.value(HttpHeaders.authorizationHeader) ==
          'Bearer synthetic';
      final code = request.method == 'GET' && path == expected && authorized
          ? 200
          : 410;
      relations.add((request.method, path, authorized, code));
      request.response
        ..statusCode = code
        ..persistentConnection = false
        ..headers.contentType = ContentType.json
        ..write('{"relations":[],"nextPageToken":""}');
      await request.response.close();
      return;
    }
    final code =
        request.method == 'GET' &&
            path == expectedPath &&
            !request.uri.hasQuery &&
            request.headers.value(HttpHeaders.authorizationHeader) ==
                'Bearer synthetic'
        ? status
        : expectedPath == _calendarPath && path == _v1Path
        ? 410
        : 404;
    responses.add((request.method, path, code));
    request.response
      ..statusCode = code
      ..persistentConnection = false
      ..headers.contentType = ContentType.json
      ..write(
        jsonEncode(
          code == 200
              ? {
                  'name': '$_user/settings/GENERAL',
                  'generalSetting': {
                    'locale': 'en',
                    'memoVisibility': 'PROTECTED',
                  },
                }
              : {'message': 'synthetic settings error'},
        ),
      );
    await request.response.close();
  }
}

class _PassingProbeLoginController extends LoginController {
  _PassingProbeLoginController(super.ref);

  @override
  Future<LoginProbeReport> probeSingleVersion({
    required Uri baseUrl,
    required String personalAccessToken,
    required LoginApiVersion version,
    required String probeMemoNotice,
    InstanceProfile? discoveredProfile,
    bool v030LoginReadsValidated = false,
  }) async => const LoginProbeReport(
    passed: true,
    diagnostics: '',
    cleanup: LoginProbeCleanup(hasPending: false),
  );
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
      reminderSchedulerProvider.overrideWith(_NoReminderScheduler.new),
      updateConfigServiceProvider.overrideWithValue(_NoUpdateConfigService()),
      appSessionProvider.overrideWith((ref) => session),
      // 26.x runs the non-release login probe like every other family; this
      // wire fixture serves no memo writes, so the probe is stood in for.
      loginControllerProvider.overrideWith(
        (ref) => _PassingProbeLoginController(ref),
      ),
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
      if (session._account.instanceProfile.version == '26.10.0')
        memoRelationsProvider.overrideWith(
          (ref, uid) => Stream.value(const []),
        ),
      memoClipCardsProvider.overrideWith((ref) => Stream.value(const [])),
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

/// Reminders talk to the notification plugin, which a test has no host for.
class _NoReminderScheduler extends ReminderScheduler {
  _NoReminderScheduler(super.ref);

  @override
  Future<void> initialize({String? caller}) async {}

  @override
  Future<void> rescheduleAll({bool force = false, String? caller}) async {}
}

/// The startup announcement check would fetch the update config from the
/// internet; its retries can outlive the test and leave dio timers pending.
class _NoUpdateConfigService extends UpdateConfigService {
  @override
  Future<UpdateAnnouncementConfig?> fetchLatest({
    Duration timeout = kUpdateConfigTimeout,
    UpdateConfigSource source = const UpdateConfigSource.production(),
    String localeTag = '',
  }) async => null;
}
