import '../logs/breadcrumb_store.dart';
import '../logs/log_manager.dart';
import '../logs/network_log_buffer.dart';
import '../logs/network_log_store.dart';
import 'memo_api_version.dart';
import 'memos_api.dart';
import 'password_sign_in_api.dart';

/// Strict REST client construction for 0.30.0, 0.31.0 and the calendar pilots.
/// Each version selects its wire dialect through the route adapter.
class MemoApi030 {
  static MemosApi unauthenticated(
    Uri baseUrl, {
    required MemoApiVersion apiVersion,
    NetworkLogStore? logStore,
    NetworkLogBuffer? logBuffer,
    BreadcrumbStore? breadcrumbStore,
    LogManager? logManager,
  }) {
    return MemosApi.unauthenticated(
      baseUrl,
      useLegacyApi: false,
      strictRouteLock: true,
      strictServerVersion: apiVersion.versionString,
      logStore: logStore,
      logBuffer: logBuffer,
      breadcrumbStore: breadcrumbStore,
      logManager: logManager,
    );
  }

  static MemosApi authenticated({
    required Uri baseUrl,
    required String personalAccessToken,
    required MemoApiVersion apiVersion,
    NetworkLogStore? logStore,
    NetworkLogBuffer? logBuffer,
    BreadcrumbStore? breadcrumbStore,
    LogManager? logManager,
  }) {
    return MemosApi.authenticated(
      baseUrl: baseUrl,
      personalAccessToken: personalAccessToken,
      useLegacyApi: false,
      strictRouteLock: true,
      strictServerVersion: apiVersion.versionString,
      logStore: logStore,
      logBuffer: logBuffer,
      breadcrumbStore: breadcrumbStore,
      logManager: logManager,
    );
  }

  static Future<MemoPasswordSignInResult> passwordSignIn({
    required Uri baseUrl,
    required String username,
    required String password,
  }) {
    return MemoPasswordSignInApi.signInV1Modern(
      baseUrl: baseUrl,
      username: username,
      password: password,
    );
  }

  static MemosApi sessionAuthenticated({
    required Uri baseUrl,
    required String sessionCookie,
    required MemoApiVersion apiVersion,
    NetworkLogStore? logStore,
    NetworkLogBuffer? logBuffer,
    BreadcrumbStore? breadcrumbStore,
    LogManager? logManager,
  }) {
    return MemosApi.sessionAuthenticated(
      baseUrl: baseUrl,
      sessionCookie: sessionCookie,
      useLegacyApi: false,
      strictRouteLock: true,
      strictServerVersion: apiVersion.versionString,
      logStore: logStore,
      logBuffer: logBuffer,
      breadcrumbStore: breadcrumbStore,
      logManager: logManager,
    );
  }
}
