import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'package:memos_flutter_app/application/legal/legal_consent_policy.dart';
import 'package:memos_flutter_app/core/storage_read.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/memo_login_dispatch.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/app_preferences.dart';
import 'package:memos_flutter_app/data/models/device_preferences.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/data/repositories/accounts_repository.dart';
import 'package:memos_flutter_app/features/auth/login_screen.dart';
import 'package:memos_flutter_app/features/home/main_home_page.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';
import 'package:memos_flutter_app/platform/widgets/platform_primary_action.dart';
import 'package:memos_flutter_app/state/memos/login_provider.dart';
import 'package:memos_flutter_app/state/settings/device_preferences_provider.dart';
import 'package:memos_flutter_app/state/settings/preferences_migration_service.dart';
import 'package:memos_flutter_app/state/system/local_library_provider.dart';
import 'package:memos_flutter_app/state/system/login_draft_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

class _RootLoginHttpOverrides extends HttpOverrides {}

class _EmptyRootLoginAccounts extends AccountsRepository {
  _EmptyRootLoginAccounts() : super(const FlutterSecureStorage());

  @override
  Future<StorageReadResult<AccountsState>> readWithStatus() async =>
      StorageReadResult.empty();

  @override
  Future<AccountsState?> update(
    AccountsState? Function(AccountsState?) transform,
  ) async {
    final result = transform(null);
    expect(result, isNull, reason: 'this fixture only compares routing state');
    return result;
  }
}

class _RootLoginPreferences extends DevicePreferencesRepository {
  _RootLoginPreferences(this._stored)
    : super(PreferencesMigrationService(const FlutterSecureStorage()));

  DevicePreferences _stored;

  @override
  Future<StorageReadResult<DevicePreferences>> readWithStatus() async =>
      StorageReadResult.success(_stored);

  @override
  Future<void> write(DevicePreferences prefs) async => _stored = prefs;
}

class _RecordingNavigatorObserver extends NavigatorObserver {
  int pushCount = 0;
  int replaceCount = 0;

  void reset() {
    pushCount = 0;
    replaceCount = 0;
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushCount += 1;
    super.didPush(route, previousRoute);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    replaceCount += 1;
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
  }
}

class _LoginTestHost extends StatefulWidget {
  const _LoginTestHost({
    super.key,
    required this.observer,
    this.showLogin = true,
  });

  final NavigatorObserver observer;
  final bool showLogin;

  @override
  State<_LoginTestHost> createState() => _LoginTestHostState();
}

class _LoginTestHostState extends State<_LoginTestHost> {
  late bool _showLogin = widget.showLogin;

  void hideLogin() {
    setState(() => _showLogin = false);
  }

  @override
  Widget build(BuildContext context) {
    LocaleSettings.setLocale(AppLocale.en);
    return TranslationProvider(
      child: MaterialApp(
        locale: AppLocale.en.flutterLocale,
        supportedLocales: AppLocaleUtils.supportedLocales,
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        navigatorObservers: [widget.observer],
        home: _showLogin ? const LoginScreen() : const SizedBox.shrink(),
      ),
    );
  }
}

class _TestSessionController extends AppSessionController {
  _TestSessionController({
    this.passwordCompleter,
    this.accountWriteCompleter,
    this.accountsRepository,
    this.passwordError,
    this.detectedVersion = '0.29.0',
    this.afterRejectedProbeError,
    Account? existingAccount,
    List<Object>? passwordErrors,
    List<Object>? passwordStateErrors,
    List<Object>? patStateErrors,
  }) : _passwordErrors = List<Object>.from(passwordErrors ?? const []),
       _passwordStateErrors = List<Object>.from(
         passwordStateErrors ?? const [],
       ),
       _patStateErrors = List<Object>.from(patStateErrors ?? const []),
       super(
         AsyncValue.data(
           AppSessionState(
             accounts: [if (existingAccount != null) existingAccount],
             currentKey: existingAccount?.key,
           ),
         ),
       );

  final Completer<void>? passwordCompleter;
  final Completer<void>? accountWriteCompleter;
  final AccountsRepository? accountsRepository;
  final Object? passwordError;
  final Object? afterRejectedProbeError;
  final String detectedVersion;
  final List<Object> _passwordErrors;
  final List<Object> _passwordStateErrors;
  final List<Object> _patStateErrors;
  int addPasswordCalls = 0;
  int accountWriteStarts = 0;
  bool Function()? firstPasswordAttemptIsActive;
  int addPatCalls = 0;

  /// The selection of every attempt, in order; null is automatic detection.
  final versionOverrides = <String?>[];
  String? lastVersionFallback;
  String? lastPassword;
  int noticesAsked = 0;

  /// Attempts that went past discovery and used the credential.
  int credentialSteps = 0;
  Uri? lastPasswordBaseUrl;
  String? lastPasswordVersionOverride;
  Uri? lastPatBaseUrl;
  String? lastPatVersionOverride;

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
    final previous = state;
    versionOverrides.add(serverVersionOverride);
    lastVersionFallback = undetectedVersionFallback;
    lastPassword = passwordCredentials?.password;
    if (passwordCredentials != null) {
      addPasswordCalls += 1;
      if (addPasswordCalls == 1) firstPasswordAttemptIsActive = isLoginActive;
      lastPasswordBaseUrl = baseUrl;
      lastPasswordVersionOverride = serverVersionOverride;
      if (passwordCompleter != null) await passwordCompleter!.future;
      if (_passwordErrors.isNotEmpty) throw _passwordErrors.removeAt(0);
      if (_passwordStateErrors.isNotEmpty) {
        state = AsyncValue.error(
          _passwordStateErrors.removeAt(0),
          StackTrace.empty,
        );
        return false;
      }
      if (passwordError != null) throw passwordError!;
    } else if (_patStateErrors.isNotEmpty) {
      lastPatVersionOverride = serverVersionOverride;
      state = AsyncValue.error(_patStateErrors.removeAt(0), StackTrace.empty);
      return false;
    }
    final version = parseMemoApiVersion(detectedVersion);
    if (version != null) onVersionResolved?.call(version);
    if (confirmUnverifiedVersion != null &&
        matchMemoServerVersion(detectedVersion)?.isUnverifiedNewer == true) {
      noticesAsked += 1;
      if (!await confirmUnverifiedVersion(detectedVersion)) {
        state = previous;
        return false;
      }
    }
    credentialSteps += 1;
    final account = _buildAccount(
      baseUrl: baseUrl,
      username: passwordCredentials?.username ?? 'token-user',
      token: personalAccessToken ?? 'token',
      serverVersionOverride: serverVersionOverride,
    );
    if (!await beforePublish(account, account.instanceProfile)) {
      final error = afterRejectedProbeError;
      state = error == null
          ? previous
          : AsyncValue<AppSessionState>.error(
              error,
              StackTrace.empty,
            ).copyWithPrevious(previous);
      return false;
    }
    if (detectedVersion == '26.10.0') {
      if (isLoginActive?.call() == false) return false;
      onCommitStarted?.call();
    }
    accountWriteStarts += 1;
    if (accountWriteCompleter != null) await accountWriteCompleter!.future;
    await accountsRepository?.write(
      AccountsState(accounts: [account], currentKey: account.key),
    );
    if (passwordCredentials == null) {
      addPatCalls += 1;
      lastPatBaseUrl = baseUrl;
      lastPatVersionOverride = serverVersionOverride;
    }
    state = AsyncValue.data(
      AppSessionState(accounts: [account], currentKey: account.key),
    );
    return true;
  }

  Account _buildAccount({
    required Uri baseUrl,
    required String username,
    required String token,
    String? serverVersionOverride,
  }) {
    return Account(
      key: 'users/1',
      baseUrl: baseUrl,
      personalAccessToken: token,
      user: User(
        name: 'users/1',
        username: username,
        displayName: username,
        avatarUrl: '',
        description: '',
      ),
      instanceProfile: InstanceProfile(
        version: detectedVersion,
        mode: '',
        instanceUrl: '',
        owner: '',
      ),
      serverVersionOverride: serverVersionOverride,
    );
  }

  @override
  Future<void> addAccountWithPat({
    required Uri baseUrl,
    required String personalAccessToken,
    bool? useLegacyApiOverride,
    String? serverVersionOverride,
  }) async {
    addPatCalls += 1;
    lastPatBaseUrl = baseUrl;
    final account = _buildAccount(
      baseUrl: baseUrl,
      username: 'token-user',
      token: personalAccessToken,
      serverVersionOverride: serverVersionOverride,
    );
    state = AsyncValue.data(
      AppSessionState(accounts: [account], currentKey: account.key),
    );
  }

  @override
  Future<void> addAccountWithPassword({
    required Uri baseUrl,
    required String username,
    required String password,
    required bool useLegacyApi,
    String? serverVersionOverride,
  }) async {
    addPasswordCalls += 1;
    lastPasswordBaseUrl = baseUrl;
    lastPasswordVersionOverride = serverVersionOverride;
    final completer = passwordCompleter;
    if (completer != null) {
      await completer.future;
    }
    if (_passwordErrors.isNotEmpty) {
      throw _passwordErrors.removeAt(0);
    }
    if (_passwordStateErrors.isNotEmpty) {
      state = AsyncValue.error(
        _passwordStateErrors.removeAt(0),
        StackTrace.empty,
      );
      return;
    }
    if (passwordError != null) {
      throw passwordError!;
    }
    final account = _buildAccount(
      baseUrl: baseUrl,
      username: username,
      token: 'token',
      serverVersionOverride: serverVersionOverride,
    );
    state = AsyncValue.data(
      AppSessionState(accounts: [account], currentKey: account.key),
    );
  }

  @override
  Future<void> removeAccount(String accountKey) async {}

  @override
  Future<void> switchAccount(String accountKey) async {}

  @override
  Future<void> setCurrentKey(String? key) async {}

  @override
  Future<void> switchWorkspace(String workspaceKey) async {}

  @override
  Future<void> refreshCurrentUser({bool ignoreErrors = true}) async {}

  @override
  Future<void> reloadFromStorage() async {}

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
      account.serverVersionOverride ?? account.instanceProfile.version;

  @override
  Future<void> setCurrentAccountUseLegacyApiOverride(bool value) async {}

  @override
  Future<void> setCurrentAccountServerVersionOverride(String? version) async {}

  @override
  Future<InstanceProfile> detectCurrentAccountInstanceProfile() async {
    return const InstanceProfile.empty();
  }
}

class _FakeLoginController extends LoginController {
  _FakeLoginController(super.ref, {this.probeCompleter});

  final Completer<LoginProbeReport>? probeCompleter;
  int probeCalls = 0;
  String? lastProbeVersion;
  bool? loginReadsValidated;
  int cleanupCalls = 0;

  @override
  Future<LoginProbeReport> probeSingleVersion({
    required Uri baseUrl,
    required String personalAccessToken,
    required LoginApiVersion version,
    required String probeMemoNotice,
    InstanceProfile? discoveredProfile,
    bool v030LoginReadsValidated = false,
  }) async {
    probeCalls += 1;
    lastProbeVersion = version.versionString;
    loginReadsValidated = v030LoginReadsValidated;
    final completer = probeCompleter;
    if (completer != null) {
      return completer.future;
    }
    return const LoginProbeReport(
      passed: true,
      diagnostics: '',
      cleanup: LoginProbeCleanup(hasPending: false),
    );
  }

  @override
  Future<void> cleanupProbeArtifactsAfterSync({
    required LoginApiVersion version,
    required LoginProbeCleanup cleanup,
    required Uri baseUrl,
    required String personalAccessToken,
  }) async {
    cleanupCalls += 1;
  }

  /// What the screen asked to have removed from the server without a sync.
  final discarded = <(LoginProbeCleanup, String)>[];

  @override
  Future<void> discardProbeArtifacts({
    required LoginApiVersion version,
    required LoginProbeCleanup cleanup,
    required Uri baseUrl,
    required String personalAccessToken,
  }) async {
    discarded.add((cleanup, personalAccessToken));
  }
}

class _FailingAccountWrites extends _EmptyRootLoginAccounts {
  @override
  Future<void> write(AccountsState state) async =>
      throw StateError('fixture: account write failed');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Finder connectButtonFinder(BuildContext context) {
    return find.text(context.t.strings.login.connect.action);
  }

  void prepareViewport(WidgetTester tester) {
    tester.view.physicalSize = const Size(1280, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets('PAT mode submits a manual v0.31.0 selection as chosen', (
    tester,
  ) async {
    prepareViewport(tester);
    final session = _TestSessionController(detectedVersion: '0.31.0');
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => session),
          loginControllerProvider.overrideWith(
            (ref) => _FakeLoginController(ref),
          ),
        ],
        child: _LoginTestHost(observer: _RecordingNavigatorObserver()),
      ),
    );
    await tester.pumpAndSettle();
    final context = tester.element(find.byType(LoginScreen));
    await tester.tap(find.text(context.t.strings.login.mode.token));
    await tester.pumpAndSettle();
    // Auto is the default in PAT mode too; the manual list is still there.
    expect(find.text(context.t.strings.common.auto), findsOneWidget);
    expect(find.text('v0.29.0'), findsNothing);
    await tester.tap(find.text(context.t.strings.common.auto));
    await tester.pumpAndSettle();
    expect(find.text('v0.29.0'), findsOneWidget);
    expect(find.text('v0.31.0'), findsOneWidget);
    await tester.tap(find.text('v0.31.0'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), 'fixture.invalid');
    await tester.enterText(fields.at(1), 'synthetic-pat');
    await tester.tap(connectButtonFinder(context));
    await tester.pump();
    expect(session.addPatCalls, 1);
    expect(session.lastPatVersionOverride, '0.31.0');
    expect(session.addPasswordCalls, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  Future<({_TestSessionController session, _FakeLoginController login})>
  pumpLogin(WidgetTester tester, _TestSessionController session) async {
    prepareViewport(tester);
    late _FakeLoginController login;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => session),
          loginControllerProvider.overrideWith(
            (ref) => login = _FakeLoginController(ref),
          ),
        ],
        child: _LoginTestHost(observer: _RecordingNavigatorObserver()),
      ),
    );
    await tester.pumpAndSettle();
    // The page itself asks for the controller only once it is used.
    ProviderScope.containerOf(
      tester.element(find.byType(LoginScreen)),
    ).read(loginControllerProvider);
    return (session: session, login: login);
  }

  for (final (label, family) in [
    ('26.11.x', '26.11.3'),
    ('26.10.x', '26.10.0'),
  ]) {
    testWidgets('PAT mode offers $label and submits the $family family', (
      tester,
    ) async {
      final session = _TestSessionController(detectedVersion: family);
      await pumpLogin(tester, session);
      final context = tester.element(find.byType(LoginScreen));
      await tester.tap(find.text(context.t.strings.login.mode.token));
      await tester.pumpAndSettle();
      await tester.tap(find.text(context.t.strings.common.auto));
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'fixture.invalid');
      await tester.enterText(fields.at(1), 'synthetic-pat');
      await tester.tap(connectButtonFinder(context));
      await tester.pumpAndSettle();
      expect(session.addPatCalls, 1);
      expect(session.lastPatVersionOverride, family);
      expect(session.lastVersionFallback, isNull, reason: 'a manual choice');
      expect(session.addPasswordCalls, 0);
      // A verified release needs no notice.
      expect(session.noticesAsked, 0);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }

  for (final detected in ['26.11.3', '0.31.0', '0.24.0']) {
    testWidgets('PAT mode detects $detected automatically', (tester) async {
      final session = _TestSessionController(detectedVersion: detected);
      await pumpLogin(tester, session);
      final context = tester.element(find.byType(LoginScreen));
      await tester.tap(find.text(context.t.strings.login.mode.token));
      await tester.pumpAndSettle();
      // Auto is the default; no family has to be picked first.
      expect(find.text(context.t.strings.common.auto), findsOneWidget);
      expect(find.text('v0.29.0'), findsNothing);
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'fixture.invalid');
      await tester.enterText(fields.at(1), 'synthetic-pat');
      await tester.tap(connectButtonFinder(context));
      await tester.pumpAndSettle();
      expect(session.addPatCalls, 1);
      expect(session.lastPatVersionOverride, isNull);
      // Only a server that discloses no version gets the previous default.
      expect(session.lastVersionFallback, '0.29.0');
      expect(find.byType(SnackBar), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }

  testWidgets('password mode Auto passes no fallback version', (tester) async {
    final session = _TestSessionController(detectedVersion: '0.30.0');
    await pumpLogin(tester, session);
    final context = tester.element(find.byType(LoginScreen));
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), 'fixture.invalid');
    await tester.enterText(fields.at(1), 'fixture-user');
    await tester.enterText(fields.at(2), 'fixture-password');
    await tester.tap(connectButtonFinder(context));
    await tester.pumpAndSettle();
    expect(session.addPasswordCalls, 1);
    expect(session.lastPasswordVersionOverride, isNull);
    expect(session.lastVersionFallback, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  for (final tokenMode in [false, true]) {
    for (final useDetected in [true, false]) {
      testWidgets('a selection the server contradicts is explained and the '
          'detected family is offered (${tokenMode ? 'PAT' : 'password'}, '
          '${useDetected ? 'accepted' : 'declined'})', (tester) async {
        final mismatch = MemoServerVersionMismatchException(
          reportedVersion: '26.11.1',
          detected: MemoApiVersion.v26113,
          selected: MemoApiVersion.v2610,
        );
        final session = _TestSessionController(
          detectedVersion: '26.11.1',
          passwordStateErrors: [if (!tokenMode) mismatch],
          patStateErrors: [if (tokenMode) mismatch],
        );
        await pumpLogin(tester, session);
        final context = tester.element(find.byType(LoginScreen));
        final strings = context.t.strings;
        if (tokenMode) {
          await tester.tap(find.text(strings.login.mode.token));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text(strings.common.auto));
        await tester.pumpAndSettle();
        await tester.tap(find.text('26.10.x'));
        await tester.pumpAndSettle();
        final fields = find.byType(TextFormField);
        await tester.enterText(fields.at(0), 'fixture.invalid');
        await tester.enterText(fields.at(1), 'fixture-user-or-pat');
        if (!tokenMode) {
          await tester.enterText(fields.at(2), 'fixture-password');
        }
        await tester.tap(connectButtonFinder(context));
        await tester.pumpAndSettle();
        expect(session.versionOverrides, ['26.10.0']);
        expect(
          find.text(
            strings.login.errors.serverVersionMismatch(
              reported: '26.11.1',
              selected: '26.10.x',
            ),
          ),
          findsOneWidget,
        );
        expect(session.accountWriteStarts, 0);
        final offer = find.text(
          strings.login.dialogs.useDetectedVersion(version: '26.11.x'),
        );
        expect(offer, findsOneWidget);
        await tester.tap(
          useDetected ? offer : find.text(strings.common.cancel),
        );
        await tester.pumpAndSettle();
        if (!useDetected) {
          expect(session.versionOverrides, ['26.10.0'], reason: 'no retry');
          expect(find.text('26.10.x'), findsOneWidget);
          expect(session.accountWriteStarts, 0);
          return;
        }
        // One tap retries with the family the server reported, with the
        // credential that was already in the form.
        expect(session.versionOverrides, ['26.10.0', '26.11.3']);
        expect(session.accountWriteStarts, 1);
        if (!tokenMode) expect(session.lastPassword, 'fixture-password');
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      });
    }
  }

  for (final tokenMode in [false, true]) {
    for (final answer in ['continue', 'cancel', 'system Back']) {
      testWidgets('26.12.0 asks about the unverified version before any '
          'credential (${tokenMode ? 'PAT' : 'password'}, $answer)', (
        tester,
      ) async {
        final session = _TestSessionController(detectedVersion: '26.12.0');
        final login = (await pumpLogin(tester, session)).login;
        final context = tester.element(find.byType(LoginScreen));
        final container = ProviderScope.containerOf(context);
        final strings = context.t.strings;
        if (tokenMode) {
          await tester.tap(find.text(strings.login.mode.token));
          await tester.pumpAndSettle();
        }
        final fields = find.byType(TextFormField);
        await tester.enterText(fields.at(0), 'example.com');
        await tester.enterText(fields.at(1), 'fixture-user');
        if (!tokenMode) {
          await tester.enterText(fields.at(2), 'fixture-password');
        }
        await tester.tap(connectButtonFinder(context));
        await tester.pumpAndSettle();
        expect(session.versionOverrides, [null]);
        expect(
          find.text(strings.login.dialogs.unverifiedVersionTitle),
          findsOneWidget,
        );
        expect(
          find.text(
            strings.login.dialogs.unverifiedVersionMessage(version: '26.12.0'),
          ),
          findsOneWidget,
        );
        // The session is still waiting: nothing was signed in or validated.
        expect(session.noticesAsked, 1);
        expect(session.credentialSteps, 0);
        expect(login.probeCalls, 0);
        expect(session.accountWriteStarts, 0);
        if (answer == 'system Back') {
          await tester.binding.handlePopRoute();
        } else {
          await tester.tap(
            find.text(
              answer == 'continue'
                  ? strings.login.dialogs.unverifiedVersionContinue
                  : strings.common.cancel,
            ),
          );
        }
        await tester.pumpAndSettle();
        final proceed = answer == 'continue';
        expect(session.credentialSteps, proceed ? 1 : 0);
        expect(session.accountWriteStarts, proceed ? 1 : 0);
        expect(login.probeCalls, proceed ? 1 : 0);
        expect(
          container.read(appSessionProvider).valueOrNull?.currentAccount,
          proceed ? isNotNull : isNull,
        );
        expect(find.byType(SnackBar), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      });
    }
  }

  testWidgets('the page starts on automatic, not on the saved version', (
    tester,
  ) async {
    prepareViewport(tester);
    final session = _TestSessionController(
      existingAccount: Account(
        key: 'users/1',
        baseUrl: Uri.parse('https://example.com'),
        personalAccessToken: 'old-fixture-pat',
        user: const User(
          name: 'users/1',
          username: 'fixture-user',
          displayName: '',
          avatarUrl: '',
          description: '',
        ),
        instanceProfile: const InstanceProfile(
          version: '0.29.0',
          mode: '',
          instanceUrl: '',
          owner: '',
        ),
        serverVersionOverride: '0.29.0',
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => session),
          loginControllerProvider.overrideWith(
            (ref) => _FakeLoginController(ref),
          ),
        ],
        child: _LoginTestHost(observer: _RecordingNavigatorObserver()),
      ),
    );
    await tester.pumpAndSettle();
    final context = tester.element(find.byType(LoginScreen));
    expect(find.textContaining(context.t.strings.common.auto), findsWidgets);
    expect(find.textContaining('0.29.0'), findsNothing);
  });

  testWidgets('probe cleanup diagnostics survive a secondary session error', (
    tester,
  ) async {
    prepareViewport(tester);
    final existing = Account(
      key: 'users/1',
      baseUrl: Uri.parse('https://example.com'),
      personalAccessToken: 'old-fixture-pat',
      user: const User(
        name: 'users/1',
        username: 'fixture-user',
        displayName: '',
        avatarUrl: '',
        description: '',
      ),
      instanceProfile: const InstanceProfile(
        version: '0.30.0',
        mode: '',
        instanceUrl: '',
        owner: '',
      ),
      serverVersionOverride: '0.30.0',
    );
    final session = _TestSessionController(
      existingAccount: existing,
      detectedVersion: '0.30.0',
      afterRejectedProbeError: const FormatException('fixture storage error'),
    );
    final probe = Completer<LoginProbeReport>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => session),
          loginControllerProvider.overrideWith(
            (ref) => _FakeLoginController(ref, probeCompleter: probe),
          ),
        ],
        child: _LoginTestHost(observer: _RecordingNavigatorObserver()),
      ),
    );
    await tester.pumpAndSettle();
    final context = tester.element(find.byType(LoginScreen));
    final container = ProviderScope.containerOf(context);
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), 'example.com');
    await tester.enterText(fields.at(1), 'fixture-user');
    await tester.enterText(fields.at(2), 'fixture-password');
    await tester.tap(connectButtonFinder(context));
    await tester.pump();
    expect(
      container.read(appSessionProvider).valueOrNull?.currentAccount,
      same(existing),
    );

    probe.complete(
      const LoginProbeReport(
        passed: false,
        diagnostics: 'fixture probe cleanup failure',
        cleanup: LoginProbeCleanup(hasPending: false),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('fixture probe cleanup failure'),
      findsOneWidget,
    );
    expect(find.textContaining('fixture storage error'), findsOneWidget);
    expect(
      container.read(appSessionProvider).valueOrNull?.currentAccount,
      same(existing),
    );
  });

  for (final version in ['26.10.0', '0.23.0']) {
    testWidgets('$version ignores a second submit callback in the same frame', (
      tester,
    ) async {
      prepareViewport(tester);
      final response = Completer<void>();
      final session = _TestSessionController(
        detectedVersion: version,
        passwordCompleter: response,
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appSessionProvider.overrideWith((ref) => session),
            // 26.x runs the non-release probe like every other family.
            loginControllerProvider.overrideWith(
              (ref) => _FakeLoginController(ref),
            ),
          ],
          child: _LoginTestHost(observer: _RecordingNavigatorObserver()),
        ),
      );
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(LoginScreen));
      final container = ProviderScope.containerOf(context);
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'example.com');
      await tester.enterText(fields.at(1), 'fixture-user');
      await tester.enterText(fields.at(2), 'fixture-password');
      final submit = tester
          .widget<PlatformPrimaryAction>(
            find.ancestor(
              of: connectButtonFinder(context),
              matching: find.byType(PlatformPrimaryAction),
            ),
          )
          .onPressed!;
      submit();
      submit();
      final firstRemainedActive = session.firstPasswordAttemptIsActive!();
      response.complete();
      await tester.pumpAndSettle();
      expect(firstRemainedActive, isTrue, reason: 'first submit stays active');
      expect(session.addPasswordCalls, 1);
      expect(
        container
            .read(appSessionProvider)
            .valueOrNull
            ?.currentAccount
            ?.user
            .username,
        'fixture-user',
      );
    });
  }

  Future<NavigatorState> openCommitLogin(
    WidgetTester tester,
    _TestSessionController session,
  ) async {
    prepareViewport(tester);
    final observer = _RecordingNavigatorObserver();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => session),
          // 26.x runs the non-release probe like every other family.
          loginControllerProvider.overrideWith(
            (ref) => _FakeLoginController(ref),
          ),
        ],
        child: _LoginTestHost(observer: observer, showLogin: false),
      ),
    );
    final navigator = observer.navigator!;
    unawaited(
      navigator.push<void>(
        MaterialPageRoute(builder: (_) => const LoginScreen()),
      ),
    );
    await tester.pumpAndSettle();
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), 'example.com');
    await tester.enterText(fields.at(1), 'fixture-user');
    await tester.enterText(fields.at(2), 'fixture-password');
    return navigator;
  }

  final backButton = find.widgetWithIcon(IconButton, Icons.arrow_back_ios_new);
  final savingText = find.text('Saving your account…');
  Future<
    ({BuildContext login, ModalRoute<Object?> route, int Function() exits})
  >
  openRootLogin(
    WidgetTester tester, {
    AppSessionController? session,
    String? baseUrl,
  }) async {
    prepareViewport(tester);
    PackageInfo.setMockInitialValues(
      appName: 'MemoFlow',
      packageName: 'test.memoflow',
      version: MemoFlowLegalConsentPolicy.requiredSinceAppVersion,
      buildNumber: '1',
      buildSignature: '',
    );
    FlutterSecureStorage.setMockInitialValues({});
    final prefs = _RootLoginPreferences(
      DevicePreferences.defaultsForLanguage(AppLanguage.en).copyWith(
        onboardingMode: AppOnboardingMode.server,
        lastSeenAppVersion: MemoFlowLegalConsentPolicy.requiredSinceAppVersion,
      ),
    );
    var platformExits = 0;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemNavigator.pop') platformExits++;
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    LocaleSettings.setLocale(AppLocale.en);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          if (session != null)
            appSessionProvider.overrideWith((ref) => session),
          if (baseUrl != null)
            loginBaseUrlDraftProvider.overrideWith((ref) => baseUrl),
          if (session == null)
            accountsRepositoryProvider.overrideWith(
              (ref) => _EmptyRootLoginAccounts(),
            ),
          currentLocalLibraryProvider.overrideWith((ref) => null),
          devicePreferencesRepositoryProvider.overrideWithValue(prefs),
          // 26.x runs the non-release probe like every other family.
          loginControllerProvider.overrideWith(
            (ref) => _FakeLoginController(ref),
          ),
        ],
        child: TranslationProvider(
          child: MaterialApp(
            locale: AppLocale.en.flutterLocale,
            supportedLocales: AppLocaleUtils.supportedLocales,
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: const MainHomePage(),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    final login = tester.element(find.byType(LoginScreen));
    final route = ModalRoute.of(login)!;
    expect(
      route,
      same(ModalRoute.of(tester.element(find.byType(MainHomePage)))),
    );
    expect(route.isFirst && route.isCurrent, isTrue);
    expect(route.settings.name, '/');
    expect(Navigator.of(login).canPop(), isFalse);
    expect(find.text(login.t.strings.common.auto), findsOneWidget);
    return (login: login, route: route, exits: () => platformExits);
  }

  testWidgets(
    'resolved 0.31.0 root Auto system Back exits without cancelling sign-in',
    (tester) => HttpOverrides.runWithHttpOverrides(() async {
      final signIn = Completer<void>.sync();
      final respond = Completer<void>.sync();
      final server = (await tester.runAsync(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          final response = request.response;
          switch ((request.method, request.uri.path)) {
            case ('GET', '/api/instance/profile'):
            case ('GET', '/api/v1/instance/profile'):
              response.headers.contentType = ContentType.json;
              response.write('{"version":"0.31.0"}');
            case ('POST', '/api/v1/auth/signin'):
              await request.drain<void>();
              signIn.complete();
              await respond.future;
              response.statusCode = HttpStatus.unauthorized;
            default:
              response.statusCode = HttpStatus.notFound;
          }
          await response.close();
        });
        return server;
      }))!;
      try {
        final root = await openRootLogin(
          tester,
          baseUrl: 'http://127.0.0.1:${server.port}',
        );
        final container = ProviderScope.containerOf(root.login, listen: false);
        final fields = find.byType(TextFormField);
        await tester.enterText(fields.at(1), 'fixture-user');
        await tester.enterText(fields.at(2), 'synthetic-value');
        final connect = connectButtonFinder(root.login);
        final submit = tester
            .widget<PlatformPrimaryAction>(
              find.ancestor(
                of: connect,
                matching: find.byType(PlatformPrimaryAction),
              ),
            )
            .onPressed!;
        await tester.runAsync(() async {
          submit();
          await signIn.future.timeout(const Duration(seconds: 5));
        });
        expect(container.read(appSessionProvider).isLoading, isTrue);
        expect(savingText, findsNothing);
        await tester.binding.handlePopRoute();
        expect(
          root.exits(),
          1,
          reason: 'legacy Back keeps the normal root exit',
        );
        expect(root.route.isCurrent, isTrue);
        final completed = Completer<AsyncValue<AppSessionState>>.sync();
        final listener = container.listen(appSessionProvider, (_, next) {
          if (!next.isLoading && !completed.isCompleted) {
            completed.complete(next);
          }
        });
        try {
          final result = await tester.runAsync(() {
            respond.complete();
            return completed.future.timeout(const Duration(seconds: 5));
          });
          expect(
            result?.error,
            isA<DioException>().having(
              (e) => e.response?.statusCode,
              'status',
              401,
            ),
            reason:
                'resolved legacy sign-in must consume the held response after root Back',
          );
        } finally {
          listener.close();
        }
      } finally {
        if (!respond.isCompleted) respond.complete();
        await tester.runAsync(() => server.close(force: true));
        await tester.pumpWidget(const SizedBox.shrink());
      }
    }, _RootLoginHttpOverrides()),
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  // The real session behind the real screen, against a local server.
  for (final tokenMode in [true, false]) {
    for (final proceed in [false, true]) {
      testWidgets(
        '26.12.0 real session: the notice is shown after anonymous discovery '
        'only (${tokenMode ? 'PAT' : 'password'}, '
        '${proceed ? 'continue' : 'cancel'})',
        (tester) => HttpOverrides.runWithHttpOverrides(() async {
          final requests = <(String, String?)>[];
          final credentialed = Completer<void>.sync();
          final server = (await tester.runAsync(() async {
            final server = await HttpServer.bind(
              InternetAddress.loopbackIPv4,
              0,
            );
            server.listen((request) async {
              final auth = request.headers.value(
                HttpHeaders.authorizationHeader,
              );
              final route = '${request.method} ${request.uri.path}';
              requests.add((route, auth));
              await request.drain<void>();
              final response = request.response;
              if (route == 'GET /api/instance/profile') {
                response.headers.contentType = ContentType.json;
                response.write('{"version":"26.12.0","aiFeatures":[]}');
              } else {
                // The first request that carries the credential.
                if (!credentialed.isCompleted) credentialed.complete();
                response.statusCode = HttpStatus.unauthorized;
              }
              await response.close();
            });
            return server;
          }))!;
          Future<void> settle(bool Function() done) async {
            for (var i = 0; i < 100 && !done(); i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)),
              );
              await tester.pump();
            }
            expect(done(), isTrue);
          }

          try {
            final root = await openRootLogin(
              tester,
              baseUrl: 'http://127.0.0.1:${server.port}',
            );
            final strings = root.login.t.strings;
            final container = ProviderScope.containerOf(
              root.login,
              listen: false,
            );
            if (tokenMode) {
              await tester.tap(find.text(strings.login.mode.token));
              await tester.pumpAndSettle();
            }
            final fields = find.byType(TextFormField);
            await tester.enterText(fields.at(1), 'fixture-user-or-pat');
            if (!tokenMode) {
              await tester.enterText(fields.at(2), 'synthetic-value');
            }
            final submit = tester
                .widget<PlatformPrimaryAction>(
                  find.ancestor(
                    of: connectButtonFinder(root.login),
                    matching: find.byType(PlatformPrimaryAction),
                  ),
                )
                .onPressed!;
            // Real I/O must start outside the test's fake clock.
            await tester.runAsync(() async {
              submit();
              await Future<void>.delayed(const Duration(milliseconds: 20));
            });
            final notice = find.text(
              strings.login.dialogs.unverifiedVersionTitle,
            );
            await settle(() => notice.evaluate().isNotEmpty);
            // Let anything already under way reach the server.
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 100)),
            );
            expect(requests, [('GET /api/instance/profile', null)]);
            expect(container.read(appSessionProvider).isLoading, isTrue);

            await tester.tap(
              find.text(
                proceed
                    ? strings.login.dialogs.unverifiedVersionContinue
                    : strings.common.cancel,
              ),
            );
            await tester.pump();
            await settle(() => !container.read(appSessionProvider).isLoading);
            final state = container.read(appSessionProvider);
            if (!proceed) {
              expect(requests, [('GET /api/instance/profile', null)]);
              expect(state.hasError, isFalse);
              expect(state.valueOrNull?.accounts, isEmpty);
              expect(find.byType(SnackBar), findsNothing);
              return;
            }
            // The attempt went on with the same form, on the 26.x routes.
            expect(credentialed.isCompleted, isTrue);
            expect(requests, [
              ('GET /api/instance/profile', null),
              tokenMode
                  ? ('GET /api/auth/me', 'Bearer fixture-user-or-pat')
                  : ('POST /api/auth/signin', null),
            ]);
            expect(
              state.error,
              isA<DioException>().having(
                (e) => e.response?.statusCode,
                'status',
                401,
              ),
            );
          } finally {
            await tester.runAsync(() => server.close(force: true));
            await tester.pumpWidget(const SizedBox.shrink());
          }
        }, _RootLoginHttpOverrides()),
        variant: const TargetPlatformVariant({
          TargetPlatform.android,
          TargetPlatform.windows,
        }),
      );
    }
  }

  for (final holdValidation in [true, false]) {
    final phase = holdValidation
        ? 'before version resolution'
        : 'before saving frame';
    testWidgets(
      '26.10.0 root Auto system Back $phase cancels only that attempt',
      (tester) async {
        final validation = holdValidation ? Completer<void>() : null;
        final write = Completer<void>();
        final session = _TestSessionController(
          detectedVersion: '26.10.0',
          passwordCompleter: validation,
          accountWriteCompleter: write,
        );
        final root = await openRootLogin(tester, session: session);
        final login = root.login;
        final route = root.route;
        final container = ProviderScope.containerOf(login, listen: false);
        await tester.binding.handlePopRoute();
        expect(root.exits(), 1, reason: 'ordinary root Back still exits');
        final fields = find.byType(TextFormField);
        await tester.enterText(fields.at(0), 'example.invalid');
        await tester.enterText(fields.at(1), 'first-synthetic-user');
        await tester.enterText(fields.at(2), 'synthetic-value');
        final connect = connectButtonFinder(login);
        final submit = tester
            .widget<PlatformPrimaryAction>(
              find.ancestor(
                of: connect,
                matching: find.byType(PlatformPrimaryAction),
              ),
            )
            .onPressed!;
        submit();
        submit(); // Same painted callback cannot replace the first attempt.
        await tester.idle();
        expect(session.addPasswordCalls, 1);
        expect(session.lastPasswordVersionOverride, isNull);
        expect(session.firstPasswordAttemptIsActive!(), isTrue);
        expect(savingText, findsNothing);
        expect(session.accountWriteStarts, 0);
        await tester.binding.handlePopRoute();
        expect(
          root.exits(),
          2,
          reason: 'cancelling does not swallow root exit',
        );
        validation?.complete();
        await tester.pump();
        expect(
          route.isCurrent,
          isTrue,
          reason: 'device exit is stubbed, not a route pop',
        );
        expect(
          session.accountWriteStarts,
          0,
          reason: 'root Back before presentation never starts a write',
        );
        expect(session.firstPasswordAttemptIsActive!(), isFalse);
        expect(savingText, findsNothing);
        expect(
          container.read(appSessionProvider).requireValue.accounts,
          isEmpty,
        );

        await tester.enterText(fields.at(1), 'second-synthetic-user');
        await tester.tap(connect);
        await tester.idle();
        expect(session.addPasswordCalls, 2);
        expect(session.accountWriteStarts, 0);
        await tester.pump();
        expect(savingText.hitTestable(), findsOneWidget);
        expect(session.accountWriteStarts, 1);
        await tester.binding.handlePopRoute();
        await tester.pump();
        expect(
          root.exits(),
          2,
          reason: 'write already started, so Back is blocked',
        );
        expect(savingText.hitTestable(), findsOneWidget);
        expect(
          container.read(appSessionProvider).requireValue.accounts,
          isEmpty,
        );
        write.complete();
        await tester.idle();
        final committed = container.read(appSessionProvider).requireValue;
        expect(committed.accounts, hasLength(1));
        expect(
          committed.currentAccount?.user.username,
          'second-synthetic-user',
        );
        // First-card navigation after successful login is covered by the app fixture.
        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }

  testWidgets(
    '26.10.0 root manual selection: system Back cancels only that attempt',
    (tester) async {
      final validation = Completer<void>();
      final session = _TestSessionController(
        detectedVersion: '26.10.0',
        passwordCompleter: validation,
        accountWriteCompleter: Completer<void>(),
      );
      final root = await openRootLogin(tester, session: session);
      await tester.tap(find.text(root.login.t.strings.common.auto));
      await tester.pumpAndSettle();
      await tester.tap(find.text('26.10.x'));
      await tester.pumpAndSettle();
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'example.invalid');
      await tester.enterText(fields.at(1), 'synthetic-user');
      await tester.enterText(fields.at(2), 'synthetic-value');
      await tester.tap(connectButtonFinder(root.login));
      await tester.idle();
      expect(session.addPasswordCalls, 1);
      expect(session.lastPasswordVersionOverride, '26.10.0');
      expect(session.firstPasswordAttemptIsActive!(), isTrue);
      await tester.binding.handlePopRoute();
      expect(root.exits(), 1, reason: 'cancelling does not swallow root exit');
      validation.complete();
      await tester.pump();
      expect(root.route.isCurrent, isTrue);
      expect(session.firstPasswordAttemptIsActive!(), isFalse);
      expect(session.accountWriteStarts, 0);
      expect(savingText, findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  for (final toolbarBack in [true, false]) {
    final backPath = toolbarBack ? 'toolbar Back' : 'system Back';
    testWidgets(
      '26.10.0 $backPath before the saving frame leaves without writing',
      (tester) async {
        FlutterSecureStorage.setMockInitialValues({});
        final repository = AccountsRepository(const FlutterSecureStorage());
        final session = _TestSessionController(
          detectedVersion: '26.10.0',
          accountsRepository: repository,
        );
        final navigator = await openCommitLogin(tester, session);
        final context = tester.element(find.byType(LoginScreen));
        final route = ModalRoute.of(context)!;
        await tester.tap(connectButtonFinder(context));
        await tester.idle(); // Complete validation without drawing a new frame.
        expect(session.addPasswordCalls, 1);
        expect(savingText, findsNothing);
        if (toolbarBack) {
          await tester.tap(backButton);
        } else {
          await navigator.maybePop();
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(route.isCurrent, isFalse, reason: 'Back works before render');
        expect(
          session.accountWriteStarts,
          0,
          reason: 'Back before render never starts a write',
        );
        expect((await repository.read()).accounts, isEmpty);
      },
    );
  }

  testWidgets(
    '26.10.0 rendered saving status precedes the uncancellable write',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final repository = AccountsRepository(const FlutterSecureStorage());
      final write = Completer<void>();
      final session = _TestSessionController(
        detectedVersion: '26.10.0',
        accountWriteCompleter: write,
        accountsRepository: repository,
      );
      final navigator = await openCommitLogin(tester, session);
      final context = tester.element(find.byType(LoginScreen));
      final route = ModalRoute.of(context)!;
      final oldToolbarBack = tester.widget<IconButton>(backButton).onPressed!;
      await tester.tap(connectButtonFinder(context));
      await tester.idle();
      expect(
        session.accountWriteStarts,
        0,
        reason: 'no write before saving frame',
      );
      expect(savingText, findsNothing);
      await tester.pump();
      expect(savingText.hitTestable(), findsOneWidget);
      expect(session.accountWriteStarts, 1);
      expect(route.popDisposition, RoutePopDisposition.doNotPop);
      await navigator.maybePop();
      oldToolbarBack(); // A still-painted pre-lock callback is also harmless.
      await tester.pump();
      expect(route.isCurrent, isTrue);
      expect(tester.widget<IconButton>(backButton).onPressed, isNull);
      expect(savingText.hitTestable(), findsOneWidget);
      expect((await repository.read()).accounts, isEmpty);
      write.complete();
      await tester.pumpAndSettle();
      expect(route.isCurrent, isFalse);
      final reopened = await AccountsRepository(
        const FlutterSecureStorage(),
      ).read();
      expect(reopened.accounts, hasLength(1));
      expect(reopened.currentAccount?.user.username, 'fixture-user');
    },
  );

  for (final version in ['0.30.0', '0.23.0', '26.10.0']) {
    testWidgets('Auto password login preserves the $version diagnostic gate', (
      tester,
    ) async {
      prepareViewport(tester);
      final session = _TestSessionController(detectedVersion: version);
      late _FakeLoginController login;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appSessionProvider.overrideWith((ref) => session),
            loginControllerProvider.overrideWith(
              (ref) => login = _FakeLoginController(ref),
            ),
          ],
          child: _LoginTestHost(observer: _RecordingNavigatorObserver()),
        ),
      );
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(LoginScreen));
      expect(find.text(context.t.strings.common.auto), findsOneWidget);
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'example.com');
      await tester.enterText(fields.at(1), 'fixture-user');
      await tester.enterText(fields.at(2), 'fixture-password');
      await tester.tap(connectButtonFinder(context));
      await tester.pumpAndSettle();
      expect(session.addPasswordCalls, 1);
      expect(session.lastPasswordVersionOverride, isNull);
      if (version == '0.23.0') {
        // The 0.23 password bypass.
        expect(login.probeCalls, 0);
      } else {
        // 26.x runs the same non-release probe as every other family.
        expect(login.probeCalls, 1);
        expect(login.lastProbeVersion, version);
        expect(login.loginReadsValidated, isTrue);
      }
    });
  }

  // The probe's report names the release the server reported, not the
  // release its route family is named after (a real 26.11.2 server was
  // reported as 26.11.3, phase 7a).
  for (final reported in ['26.11.2', '26.10.0', '0.30.0']) {
    testWidgets('the probe report names the reported $reported', (
      tester,
    ) async {
      prepareViewport(tester);
      final session = _TestSessionController(detectedVersion: reported);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appSessionProvider.overrideWith((ref) => session),
            loginControllerProvider.overrideWith(
              (ref) => _FakeLoginController(ref),
            ),
          ],
          child: _LoginTestHost(observer: _RecordingNavigatorObserver()),
        ),
      );
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(LoginScreen));
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'example.com');
      await tester.enterText(fields.at(1), 'fixture-user');
      await tester.enterText(fields.at(2), 'fixture-password');
      await tester.tap(connectButtonFinder(context));
      await tester.pumpAndSettle();

      final strings = context.t.strings.legacy;
      expect(find.text(strings.msg_version_probe_complete), findsOneWidget);
      expect(
        find.text(strings.msg_currently_using_api(version: reported)),
        findsOneWidget,
      );
      expect(find.textContaining('26.11.3'), findsNothing);
    });
  }

  testWidgets(
    'password login success callback is ignored after screen disposal',
    (tester) async {
      prepareViewport(tester);
      final observer = _RecordingNavigatorObserver();
      final hostKey = GlobalKey<_LoginTestHostState>();
      final passwordCompleter = Completer<void>();
      final sessionController = _TestSessionController(
        passwordCompleter: passwordCompleter,
      );
      late _FakeLoginController loginController;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appSessionProvider.overrideWith((ref) => sessionController),
            loginControllerProvider.overrideWith(
              (ref) => loginController = _FakeLoginController(ref),
            ),
          ],
          child: _LoginTestHost(key: hostKey, observer: observer),
        ),
      );
      await tester.pumpAndSettle();
      observer.reset();

      final loginContext = tester.element(find.byType(LoginScreen));
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'example.com');
      await tester.enterText(fields.at(1), 'user');
      await tester.enterText(fields.at(2), 'secret');

      await tester.tap(connectButtonFinder(loginContext));
      await tester.pump();

      hostKey.currentState!.hideLogin();
      await tester.pump();

      passwordCompleter.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(sessionController.addPasswordCalls, 1);
      expect(loginController.probeCalls, 0);
      expect(loginController.cleanupCalls, 0);
      expect(observer.pushCount, 0);
      expect(observer.replaceCount, 0);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'password login failure callback is ignored after screen disposal',
    (tester) async {
      prepareViewport(tester);
      final observer = _RecordingNavigatorObserver();
      final hostKey = GlobalKey<_LoginTestHostState>();
      final passwordCompleter = Completer<void>();
      final sessionController = _TestSessionController(
        passwordCompleter: passwordCompleter,
        passwordError: StateError('late password failure'),
      );
      late _FakeLoginController loginController;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appSessionProvider.overrideWith((ref) => sessionController),
            loginControllerProvider.overrideWith(
              (ref) => loginController = _FakeLoginController(ref),
            ),
          ],
          child: _LoginTestHost(key: hostKey, observer: observer),
        ),
      );
      await tester.pumpAndSettle();
      observer.reset();

      final loginContext = tester.element(find.byType(LoginScreen));
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'example.com');
      await tester.enterText(fields.at(1), 'user');
      await tester.enterText(fields.at(2), 'secret');

      await tester.tap(connectButtonFinder(loginContext));
      await tester.pump();

      hostKey.currentState!.hideLogin();
      await tester.pump();

      passwordCompleter.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(sessionController.addPasswordCalls, 1);
      expect(loginController.probeCalls, 0);
      expect(loginController.cleanupCalls, 0);
      expect(observer.pushCount, 0);
      expect(observer.replaceCount, 0);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('token probe ignores late callback after screen disposal', (
    tester,
  ) async {
    prepareViewport(tester);
    final observer = _RecordingNavigatorObserver();
    final hostKey = GlobalKey<_LoginTestHostState>();
    final probeCompleter = Completer<LoginProbeReport>();
    final sessionController = _TestSessionController();
    late _FakeLoginController loginController;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => sessionController),
          loginControllerProvider.overrideWith(
            (ref) => loginController = _FakeLoginController(
              ref,
              probeCompleter: probeCompleter,
            ),
          ),
        ],
        child: _LoginTestHost(key: hostKey, observer: observer),
      ),
    );
    await tester.pumpAndSettle();
    observer.reset();

    final loginContext = tester.element(find.byType(LoginScreen));
    await tester.tap(find.text(loginContext.t.strings.login.mode.token));
    await tester.pumpAndSettle();

    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), 'example.com');
    await tester.enterText(fields.at(1), 'token');

    await tester.tap(connectButtonFinder(loginContext));
    await tester.pump();

    hostKey.currentState!.hideLogin();
    await tester.pump();

    probeCompleter.complete(
      const LoginProbeReport(
        passed: true,
        diagnostics: '',
        cleanup: LoginProbeCleanup(hasPending: false),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(loginController.probeCalls, 1);
    expect(loginController.cleanupCalls, 0);
    expect(sessionController.addPatCalls, 0);
    expect(observer.pushCount, 0);
    expect(observer.replaceCount, 0);
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final tokenMode in [false, true]) {
    testWidgets('a sign-in the server redirected elsewhere names that address '
        'and says what to do (${tokenMode ? 'PAT' : 'password'})', (
      tester,
    ) async {
      final refused = DioException(
        requestOptions: RequestOptions(path: 'api/v1/auth/me'),
        error: const MemoLoginRedirectRefusedException(
          'the server redirected the request to another origin.',
          targetOrigin: 'https://memos.fixture.invalid',
        ),
      );
      final session = _TestSessionController(
        passwordStateErrors: [if (!tokenMode) refused],
        patStateErrors: [if (tokenMode) refused],
      );
      await pumpLogin(tester, session);
      final context = tester.element(find.byType(LoginScreen));
      final strings = context.t.strings;
      if (tokenMode) {
        await tester.tap(find.text(strings.login.mode.token));
        await tester.pumpAndSettle();
      }
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'fixture.invalid');
      await tester.enterText(fields.at(1), 'fixture-user-or-pat');
      if (!tokenMode) {
        await tester.enterText(fields.at(2), 'fixture-password');
      }
      await tester.tap(connectButtonFinder(context));
      await tester.pumpAndSettle();
      final message = strings.login.errors.signInRedirected(
        origin: 'https://memos.fixture.invalid',
      );
      expect(message, contains('https://memos.fixture.invalid'));
      expect(find.text(message), findsOneWidget);
      expect(find.textContaining('DioException'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }

  // Releases before 0.30: the debug probe leaves its memo and attachment on
  // the server for the screen to remove.
  const leftByProbe = LoginProbeCleanup(
    hasPending: true,
    memoUid: 'memoflow-probe-1',
    attachmentName: 'attachments/probe-file-1',
  );
  for (final outcome in [
    'the probe failed',
    'the account could not be stored',
    'the screen was left',
    'the account was stored',
  ]) {
    testWidgets('what the debug probe left on the server when $outcome', (
      tester,
    ) async {
      prepareViewport(tester);
      final hostKey = GlobalKey<_LoginTestHostState>();
      final probeCompleter = Completer<LoginProbeReport>();
      final sessionController = _TestSessionController(
        accountsRepository: outcome == 'the account could not be stored'
            ? _FailingAccountWrites()
            : null,
      );
      late _FakeLoginController loginController;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appSessionProvider.overrideWith((ref) => sessionController),
            loginControllerProvider.overrideWith(
              (ref) => loginController = _FakeLoginController(
                ref,
                probeCompleter: probeCompleter,
              ),
            ),
          ],
          child: _LoginTestHost(
            key: hostKey,
            observer: _RecordingNavigatorObserver(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final loginContext = tester.element(find.byType(LoginScreen));
      await tester.tap(find.text(loginContext.t.strings.login.mode.token));
      await tester.pumpAndSettle();
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'example.com');
      await tester.enterText(fields.at(1), 'fixture-token');
      await tester.tap(connectButtonFinder(loginContext));
      await tester.pump();
      if (outcome == 'the screen was left') {
        hostKey.currentState!.hideLogin();
        await tester.pump();
      }
      probeCompleter.complete(
        LoginProbeReport(
          passed: outcome != 'the probe failed',
          diagnostics: 'fixture diagnostics',
          cleanup: leftByProbe,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(loginController.probeCalls, 1);
      if (outcome == 'the account was stored') {
        // Unchanged: removed after the first sync of the new account.
        expect(loginController.cleanupCalls, 1);
        expect(loginController.discarded, isEmpty);
      } else {
        // No account will ever sync: removed now, with the same token.
        expect(loginController.cleanupCalls, 0);
        expect(loginController.discarded, [(leftByProbe, 'fixture-token')]);
      }
      tester.takeException();
    });
  }

  testWidgets('canceling protocol dialog keeps https', (tester) async {
    prepareViewport(tester);
    final observer = _RecordingNavigatorObserver();
    final sessionController = _TestSessionController();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => sessionController),
          loginControllerProvider.overrideWith(
            (ref) => _FakeLoginController(ref),
          ),
        ],
        child: _LoginTestHost(observer: observer),
      ),
    );
    await tester.pumpAndSettle();

    final loginContext = tester.element(find.byType(LoginScreen));
    await tester.tap(find.text('HTTPS'));
    await tester.pumpAndSettle();

    expect(
      find.text(loginContext.t.strings.login.protocol.selectorTitle),
      findsOneWidget,
    );
    expect(
      find.text(loginContext.t.strings.login.protocol.httpDescription),
      findsOneWidget,
    );

    await tester.tap(find.text(loginContext.t.strings.common.cancel));
    await tester.pumpAndSettle();

    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), 'example.com');
    await tester.enterText(fields.at(1), 'user');
    await tester.enterText(fields.at(2), 'secret');

    await tester.tap(connectButtonFinder(loginContext));
    await tester.pumpAndSettle();

    expect(sessionController.addPasswordCalls, 1);
    expect(sessionController.lastPasswordBaseUrl?.scheme, 'https');
    expect(sessionController.lastPasswordBaseUrl?.host, 'example.com');
  });

  testWidgets('confirming protocol dialog switches to http', (tester) async {
    prepareViewport(tester);
    final observer = _RecordingNavigatorObserver();
    final sessionController = _TestSessionController();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => sessionController),
          loginControllerProvider.overrideWith(
            (ref) => _FakeLoginController(ref),
          ),
        ],
        child: _LoginTestHost(observer: observer),
      ),
    );
    await tester.pumpAndSettle();

    final loginContext = tester.element(find.byType(LoginScreen));
    await tester.tap(find.text('HTTPS'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('HTTP'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.text(loginContext.t.strings.login.protocol.useSelected),
    );
    await tester.pumpAndSettle();

    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), 'example.com');
    await tester.enterText(fields.at(1), 'user');
    await tester.enterText(fields.at(2), 'secret');

    await tester.tap(connectButtonFinder(loginContext));
    await tester.pumpAndSettle();

    expect(sessionController.addPasswordCalls, 1);
    expect(sessionController.lastPasswordBaseUrl?.scheme, 'http');
    expect(sessionController.lastPasswordBaseUrl?.host, 'example.com');
  });

  testWidgets('transport status stays visible and updates with protocol', (
    tester,
  ) async {
    prepareViewport(tester);
    final observer = _RecordingNavigatorObserver();
    final sessionController = _TestSessionController();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => sessionController),
          loginControllerProvider.overrideWith(
            (ref) => _FakeLoginController(ref),
          ),
        ],
        child: _LoginTestHost(observer: observer),
      ),
    );
    await tester.pumpAndSettle();

    final loginContext = tester.element(find.byType(LoginScreen));
    expect(
      find.text(loginContext.t.strings.login.protocol.encrypted),
      findsOneWidget,
    );
    expect(
      find.text(
        'Use the shield icon on the right to switch connection protocols.',
      ),
      findsNothing,
    );

    await tester.tap(find.text('HTTPS'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('HTTP'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.text(loginContext.t.strings.login.protocol.useSelected),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(loginContext.t.strings.login.protocol.unencrypted),
      findsOneWidget,
    );
  });

  testWidgets('server url control reflects protocol selection', (tester) async {
    prepareViewport(tester);
    final observer = _RecordingNavigatorObserver();
    final sessionController = _TestSessionController();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => sessionController),
          loginControllerProvider.overrideWith(
            (ref) => _FakeLoginController(ref),
          ),
        ],
        child: _LoginTestHost(observer: observer),
      ),
    );
    await tester.pumpAndSettle();

    final loginContext = tester.element(find.byType(LoginScreen));
    expect(find.text('HTTPS'), findsOneWidget);
    expect(find.text('https://'), findsNothing);
    expect(
      find.text(loginContext.t.strings.login.protocol.encrypted),
      findsOneWidget,
    );

    final fields = find.byType(TextFormField);
    await tester.tap(fields.at(1));
    await tester.pumpAndSettle();

    expect(find.text('HTTPS'), findsOneWidget);
    expect(find.text('https://'), findsNothing);

    await tester.tap(find.text('HTTPS'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('HTTP'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.text(loginContext.t.strings.login.protocol.useSelected),
    );
    await tester.pumpAndSettle();

    expect(find.text('HTTPS'), findsNothing);
    expect(find.text('HTTP'), findsOneWidget);
    expect(
      find.text(loginContext.t.strings.login.protocol.unencrypted),
      findsOneWidget,
    );

    await tester.tap(fields.at(1));
    await tester.pumpAndSettle();

    expect(find.text('HTTP'), findsOneWidget);
    expect(find.text('http://'), findsNothing);
  });

  testWidgets(
    'fullwidth colon normalizes visible address draft and login URL',
    (tester) async {
      prepareViewport(tester);
      final observer = _RecordingNavigatorObserver();
      final sessionController = _TestSessionController();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appSessionProvider.overrideWith((ref) => sessionController),
            loginControllerProvider.overrideWith(
              (ref) => _FakeLoginController(ref),
            ),
          ],
          child: _LoginTestHost(observer: observer),
        ),
      );
      await tester.pumpAndSettle();

      final loginContext = tester.element(find.byType(LoginScreen));
      final container = ProviderScope.containerOf(loginContext);
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'localhost：5230');
      await tester.pumpAndSettle();

      final serverEditable = tester.widget<EditableText>(
        find.byType(EditableText).at(0),
      );
      expect(serverEditable.controller.text, 'localhost:5230');
      expect(
        container.read(loginBaseUrlDraftProvider),
        'https://localhost:5230',
      );

      await tester.enterText(fields.at(1), 'user');
      await tester.enterText(fields.at(2), 'secret');
      await tester.tap(connectButtonFinder(loginContext));
      await tester.pumpAndSettle();

      expect(sessionController.addPasswordCalls, 1);
      expect(sessionController.lastPasswordBaseUrl?.scheme, 'https');
      expect(sessionController.lastPasswordBaseUrl?.host, 'localhost');
      expect(sessionController.lastPasswordBaseUrl?.port, 5230);
    },
  );

  testWidgets('https handshake failure dialog can switch protocol to http', (
    tester,
  ) async {
    prepareViewport(tester);
    final observer = _RecordingNavigatorObserver();
    final sessionController = _TestSessionController(
      passwordErrors: [
        DioException(
          requestOptions: RequestOptions(path: '/api/v1/auth/signin'),
          type: DioExceptionType.connectionError,
          message: 'HandshakeException: Connection terminated during handshake',
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => sessionController),
          loginControllerProvider.overrideWith(
            (ref) => _FakeLoginController(ref),
          ),
        ],
        child: _LoginTestHost(observer: observer),
      ),
    );
    await tester.pumpAndSettle();

    final loginContext = tester.element(find.byType(LoginScreen));
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), 'example.com');
    await tester.enterText(fields.at(1), 'user');
    await tester.enterText(fields.at(2), 'secret');

    await tester.tap(connectButtonFinder(loginContext));
    await tester.pumpAndSettle();

    expect(
      find.text(loginContext.t.strings.login.dialogs.httpsHandshakeFailedTitle),
      findsOneWidget,
    );
    expect(
      find.text(loginContext.t.strings.login.dialogs.switchToHttp),
      findsOneWidget,
    );

    await tester.tap(
      find.text(loginContext.t.strings.login.dialogs.switchToHttp),
    );
    await tester.pumpAndSettle();

    expect(find.text('HTTP'), findsOneWidget);
    expect(
      find.text(loginContext.t.strings.login.protocol.unencrypted),
      findsOneWidget,
    );

    expect(sessionController.addPasswordCalls, 2);
    expect(sessionController.lastPasswordBaseUrl?.scheme, 'http');
    expect(sessionController.lastPasswordBaseUrl?.host, 'example.com');
  });

  testWidgets('session state handshake failure dialog can switch protocol', (
    tester,
  ) async {
    prepareViewport(tester);
    final observer = _RecordingNavigatorObserver();
    final sessionController = _TestSessionController(
      passwordStateErrors: [
        DioException(
          requestOptions: RequestOptions(path: '/api/v1/auth/signin'),
          type: DioExceptionType.unknown,
          error: 'HandshakeException: Connection terminated during handshake',
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith((ref) => sessionController),
          loginControllerProvider.overrideWith(
            (ref) => _FakeLoginController(ref),
          ),
        ],
        child: _LoginTestHost(observer: observer),
      ),
    );
    await tester.pumpAndSettle();

    final loginContext = tester.element(find.byType(LoginScreen));
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), 'example.com');
    await tester.enterText(fields.at(1), 'user');
    await tester.enterText(fields.at(2), 'secret');

    await tester.tap(connectButtonFinder(loginContext));
    await tester.pumpAndSettle();

    expect(
      find.text(loginContext.t.strings.login.dialogs.httpsHandshakeFailedTitle),
      findsOneWidget,
    );

    await tester.tap(
      find.text(loginContext.t.strings.login.dialogs.switchToHttp),
    );
    await tester.pumpAndSettle();

    expect(find.text('HTTP'), findsOneWidget);
    expect(
      find.text(loginContext.t.strings.login.protocol.unencrypted),
      findsOneWidget,
    );
    expect(sessionController.addPasswordCalls, 2);
    expect(sessionController.lastPasswordBaseUrl?.scheme, 'http');
    expect(sessionController.lastPasswordBaseUrl?.host, 'example.com');
  });
}
