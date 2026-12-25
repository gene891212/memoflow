import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';

import '../../core/app_localization.dart';
import '../../core/desktop/window_chrome_safe_area.dart';
import '../../core/memoflow_palette.dart';
import '../../core/top_toast.dart';
import '../../core/url.dart';
import '../../core/version_probe_gate.dart';
import '../../data/api/memo_api_version.dart';
import '../../data/api/memo_login_dispatch.dart';
import '../../data/models/account.dart';
import '../../data/models/instance_profile.dart';
import '../../i18n/strings.g.dart';
import '../../platform/widgets/platform_adaptive_layout.dart';
import '../../platform/widgets/platform_dialog.dart';
import '../../platform/widgets/platform_primary_action.dart';
import '../../state/system/login_draft_provider.dart';
import '../../state/system/home_loading_overlay_provider.dart';
import '../../state/memos/login_provider.dart';
import '../../state/settings/device_preferences_provider.dart';
import '../../state/system/session_provider.dart';
import 'login_server_url_input.dart';

enum _LoginMode { token, password }

class _LoginCommitPopEntry extends PopEntry<Object?> {
  _LoginCommitPopEntry(this._onRoutePop);

  final void Function(bool) _onRoutePop;

  @override
  void onPopInvokedWithResult(bool didPop, Object? result) =>
      _onRoutePop(didPop);

  @override
  final ValueNotifier<bool> canPopNotifier = ValueNotifier(true);
}

class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key, this.initialError})
    : _embeddedInHome = false,
      signInAgainServerUrl = null;

  const LoginScreen.embeddedInHome({super.key, this.initialError})
    : _embeddedInHome = true,
      signInAgainServerUrl = null;

  /// For an account whose server was upgraded: starts from [serverUrl].
  const LoginScreen.signInAgain({super.key, required Uri serverUrl})
    : _embeddedInHome = false,
      initialError = null,
      signInAgainServerUrl = serverUrl;

  final String? initialError;
  final bool _embeddedInHome;
  final Uri? signInAgainServerUrl;

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  static const _automaticVersion = 'auto';

  /// What automatic detection uses for a PAT when the server discloses no
  /// version: the family the PAT form preselected before it had Auto.
  static const _undetectedTokenVersion = '0.29.0';
  static const List<String> _serverVersionOptions = <String>[
    '26.11.3',
    '26.10.0',
    '0.31.0',
    '0.30.0',
    '0.29.0',
    '0.28.0',
    '0.27.0',
    '0.26.0',
    '0.25.0',
    '0.24.0',
    '0.23.0',
    '0.22.0',
    '0.21.0',
  ];

  // A calendar entry selects its whole route family, whichever release of it
  // the server reports.
  static const Map<String, String> _calendarFamilyLabels = <String, String>{
    '26.11.3': '26.11.x',
    '26.10.0': '26.10.x',
  };

  final _formKey = GlobalKey<FormState>();
  final _baseUrlController = TextEditingController();
  final _tokenController = TextEditingController();
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  var _loginMode = _LoginMode.password;
  var _useHttps = true;

  /// Always starts on automatic: the version saved with the current account
  /// may be older than what the server runs now.
  var _selectedServerVersion = _automaticVersion;
  var _probing = false;
  var _versionMenuExpanded = false;
  var _shownInitialError = false;
  var _shownHttpsHandshakeHelp = false;
  var _submitting = false;
  var _activeLoginOpId = 0;
  Completer<bool>? _savingFrame;
  late final _commitPopEntry = _LoginCommitPopEntry(_onRoutePop);
  ModalRoute<Object?>? _commitRoute;
  var _isCommitting = false;
  var _cancelOnRootBack = false;

  void _updatePopEntry() {
    _commitPopEntry.canPopNotifier.value = !_isCommitting && !_cancelOnRootBack;
  }

  void _setCommitting(bool committing) {
    // Update the route immediately, without waiting for a rebuild before
    // rejecting system Back; storage starts in the same synchronous turn.
    setState(() {
      _isCommitting = committing;
      _updatePopEntry();
    });
  }

  void _onRoutePop(bool didPop) {
    if (didPop ||
        _isCommitting ||
        !_cancelOnRootBack ||
        _commitRoute?.isCurrent != true) {
      return;
    }
    _activeLoginOpId++;
    _cancelOnRootBack = false;
    _updatePopEntry();
    _clearSavingAccount();
    // The root route has nothing to pop. Keep the normal Android exit, but
    // invalidate the attempt before resuming its asynchronous validation.
    unawaited(SystemNavigator.pop());
  }

  Future<bool> _showSavingAccount() {
    final frame = Completer<bool>();
    setState(() => _savingFrame = frame);
    return frame.future;
  }

  void _clearSavingAccount() {
    final frame = _savingFrame;
    if (frame == null) return;
    setState(() => _savingFrame = null);
    if (!frame.isCompleted) frame.complete(false);
  }

  @override
  void initState() {
    super.initState();
    final signInAgainUrl = widget.signInAgainServerUrl;
    _restoreBaseUrlDraft(
      signInAgainUrl?.toString() ?? ref.read(loginBaseUrlDraftProvider),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (identical(route, _commitRoute)) return;
    _commitRoute?.unregisterPopEntry(_commitPopEntry);
    _commitRoute = route;
    route?.registerPopEntry(_commitPopEntry);
  }

  @override
  void dispose() {
    _activeLoginOpId++;
    final frame = _savingFrame;
    if (frame != null && !frame.isCompleted) frame.complete(false);
    _commitRoute?.unregisterPopEntry(_commitPopEntry);
    _commitPopEntry.canPopNotifier.dispose();
    _baseUrlController.dispose();
    _tokenController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  int _beginLoginOp() => ++_activeLoginOpId;

  bool _isLoginOpActive(int opId) => mounted && opId == _activeLoginOpId;

  void _setStateIfActive(int opId, VoidCallback callback) {
    if (_isLoginOpActive(opId)) {
      setState(callback);
    }
  }

  void _showSnackIfActive(int opId, String message) {
    if (!_isLoginOpActive(opId)) return;
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<T?> _showDialogIfActive<T>(
    int opId, {
    required WidgetBuilder builder,
    bool barrierDismissible = true,
  }) {
    if (!_isLoginOpActive(opId)) {
      return Future<T?>.value(null);
    }
    return showPlatformDialog<T>(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: builder,
    );
  }

  String _normalizeTokenInput(String raw) {
    var token = raw.trim();
    if (token.isEmpty) return token;
    final match = RegExp(
      r'^(?:authorization:\s*)?bearer\s+',
      caseSensitive: false,
    ).firstMatch(token);
    if (match != null) {
      token = token.substring(match.end).trim();
    }
    if (token.contains(RegExp(r'\s'))) {
      token = token.replaceAll(RegExp(r'\s+'), '');
    }
    return token;
  }

  String _extractServerMessage(Object? data) {
    if (data is Map) {
      final message = data['message'] ?? data['error'] ?? data['detail'];
      if (message is String && message.trim().isNotEmpty) return message.trim();
    } else if (data is String && data.trim().isNotEmpty) {
      return data.trim();
    }
    return '';
  }

  String? _formatVersionMismatch(Object error) {
    if (error is! MemoServerVersionMismatchException) return null;
    return context.t.strings.login.errors.serverVersionMismatch(
      reported: error.reportedVersion,
      selected: _serverVersionLabel(context, error.selected.versionString),
    );
  }

  /// The server sent a sign-in request on to another address, which is never
  /// followed. Says where, so that the user can enter that address instead.
  String? _formatRefusedRedirect(Object error) {
    final cause = error is DioException ? error.error : error;
    if (cause is! MemoLoginRedirectRefusedException) return null;
    final origin = cause.targetOrigin;
    if (origin == null) return null;
    return context.t.strings.login.errors.signInRedirected(origin: origin);
  }

  String _formatLoginError(Object error, {required String token}) {
    final versionMismatch = _formatVersionMismatch(error);
    if (versionMismatch != null) return versionMismatch;
    final refusedRedirect = _formatRefusedRedirect(error);
    if (refusedRedirect != null) return refusedRedirect;
    if (error is DioException) {
      final status = error.response?.statusCode;
      if (status == 401) {
        if (token.startsWith('memos_pat_')) {
          return context.t.strings.login.errors.authFailedToken;
        }
        return context.t.strings.login.errors.authFailedPat;
      }
      final serverMessage = _extractServerMessage(error.response?.data);
      if (serverMessage.isNotEmpty) {
        return context.t.strings.login.errors.connectionFailedWithMessage(
          message: serverMessage,
        );
      }
    } else if (error is FormatException) {
      final message = error.message.trim();
      if (message.isNotEmpty) {
        return context.t.strings.login.errors.connectionFailedWithMessage(
          message: message,
        );
      }
    }
    return context.t.strings.login.errors.connectionFailed(
      error: error.toString(),
    );
  }

  String _formatPasswordLoginError(Object error) {
    if (error is IssuedPatCleanupWithheldException) {
      return context.t.strings.login.errors.issuedTokenMayRemain;
    }
    final versionMismatch = _formatVersionMismatch(error);
    if (versionMismatch != null) return versionMismatch;
    final refusedRedirect = _formatRefusedRedirect(error);
    if (refusedRedirect != null) return refusedRedirect;
    if (error is DioException) {
      final status = error.response?.statusCode;
      if (status == 401 || status == 403) {
        return context.t.strings.login.errors.signInFailed;
      }
      final serverMessage = _extractServerMessage(error.response?.data);
      if (serverMessage.isNotEmpty) {
        return context.t.strings.login.errors.signInFailedWithMessage(
          message: serverMessage,
        );
      }
    } else if (error is FormatException) {
      final message = error.message.trim();
      if (message.isNotEmpty) {
        return context.t.strings.login.errors.signInFailedWithMessage(
          message: message,
        );
      }
    }
    return context.t.strings.login.errors.signInFailedWithMessage(
      message: error.toString(),
    );
  }

  bool _isLikelyHttpsHandshakeFailure(Object error) {
    if (error is! DioException) return false;
    // Its text names an address, which must not be searched for "ssl".
    if (error.error is MemoLoginRedirectRefusedException) return false;

    if (error.type == DioExceptionType.badCertificate) {
      return true;
    }

    if (error.type != DioExceptionType.connectionError &&
        error.type != DioExceptionType.unknown) {
      return false;
    }

    final combined = <String>[
      error.message ?? '',
      error.error?.toString() ?? '',
      _extractServerMessage(error.response?.data),
    ].join(' | ').toLowerCase();

    if (combined.trim().isEmpty) return false;

    return combined.contains('handshake') ||
        combined.contains('tls') ||
        combined.contains('ssl') ||
        combined.contains('certificate') ||
        combined.contains('wrong version number') ||
        combined.contains('record overflow') ||
        combined.contains('protocol version') ||
        combined.contains('secure connection');
  }

  Future<bool> _maybeHandleHttpsHandshakeFailure(int opId, Object error) async {
    if (!_isLoginOpActive(opId) || !_useHttps || _shownHttpsHandshakeHelp) {
      return false;
    }
    if (!_isLikelyHttpsHandshakeFailure(error)) return false;

    _shownHttpsHandshakeHelp = true;
    final switchToHttp =
        await _showDialogIfActive<bool>(
          opId,
          builder: (context) => AlertDialog(
            title: Text(
              context.t.strings.login.dialogs.httpsHandshakeFailedTitle,
            ),
            content: Text(
              context.t.strings.login.dialogs.httpsHandshakeFailedMessage,
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: Text(context.t.strings.common.cancel),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: Text(context.t.strings.login.dialogs.switchToHttp),
              ),
            ],
          ),
        ) ??
        false;
    if (!_isLoginOpActive(opId)) return true;

    if (switchToHttp) {
      setState(() => _useHttps = false);
      _syncBaseUrlDraft();
      await _submitLogin(opId);
    }
    return true;
  }

  void _restoreBaseUrlDraft(String draft) {
    final restored = restoreLoginServerUrlDraft(draft);
    _useHttps = restored.useHttps;
    _baseUrlController.text = restored.suffix;
  }

  String _composeBaseUrlString([String? rawSuffix]) {
    return composeLoginServerBaseUrl(
      useHttps: _useHttps,
      rawSuffix: rawSuffix ?? _baseUrlController.text,
    );
  }

  void _syncBaseUrlDraft([String? rawSuffix]) {
    ref.read(loginBaseUrlDraftProvider.notifier).state = _composeBaseUrlString(
      rawSuffix,
    );
  }

  void _setBaseUrlSuffix(String suffix) {
    _baseUrlController.value = TextEditingValue(
      text: suffix,
      selection: TextSelection.collapsed(offset: suffix.length),
    );
  }

  void _handleBaseUrlChanged(String raw) {
    final suffix = normalizeLoginServerUrlSuffix(raw);
    if (suffix != _baseUrlController.text) {
      _setBaseUrlSuffix(suffix);
    }
    _syncBaseUrlDraft(suffix);
  }

  Future<void> _showProtocolSelector() async {
    var selectedUseHttps = _useHttps;
    final nextUseHttps = await showPlatformDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            Widget buildOption({
              required bool useHttps,
              required IconData icon,
              required String title,
              required String description,
              required Color color,
            }) {
              final selected = selectedUseHttps == useHttps;
              return InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: () => setDialogState(() => selectedUseHttps = useHttps),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: selected
                        ? color.withValues(alpha: 0.10)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: selected
                          ? color.withValues(alpha: 0.65)
                          : Theme.of(context).dividerColor,
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(icon, color: color),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              title,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              description,
                              style: TextStyle(
                                fontSize: 13,
                                height: 1.35,
                                color: Theme.of(
                                  context,
                                ).colorScheme.onSurface.withValues(alpha: 0.72),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Icon(
                        selected
                            ? Icons.radio_button_checked_rounded
                            : Icons.radio_button_unchecked_rounded,
                        color: selected
                            ? color
                            : Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              );
            }

            return AlertDialog(
              title: Text(context.t.strings.login.protocol.selectorTitle),
              content: SizedBox(
                width: 440,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    buildOption(
                      useHttps: true,
                      icon: Icons.verified_user_outlined,
                      title: context.t.strings.login.protocol.httpsTitle,
                      description:
                          context.t.strings.login.protocol.httpsDescription,
                      color: Colors.green.shade600,
                    ),
                    const SizedBox(height: 10),
                    buildOption(
                      useHttps: false,
                      icon: Icons.warning_amber_rounded,
                      title: context.t.strings.login.protocol.httpTitle,
                      description:
                          context.t.strings.login.protocol.httpDescription,
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: Text(context.t.strings.common.cancel),
                ),
                FilledButton(
                  onPressed: () =>
                      Navigator.of(dialogContext).pop(selectedUseHttps),
                  child: Text(context.t.strings.login.protocol.useSelected),
                ),
              ],
            );
          },
        );
      },
    );
    if (!mounted || nextUseHttps == null || nextUseHttps == _useHttps) {
      return;
    }
    setState(() => _useHttps = nextUseHttps);
    _syncBaseUrlDraft();
  }

  Uri? _resolveBaseUrl() {
    final baseUrlRaw = _composeBaseUrlString();
    final baseUrl = Uri.tryParse(baseUrlRaw);
    if (baseUrl == null || !(baseUrl.hasScheme && baseUrl.hasAuthority)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.t.strings.login.errors.invalidServerUrl),
        ),
      );
      return null;
    }

    final sanitizedBaseUrl = sanitizeUserBaseUrl(baseUrl);
    if (sanitizedBaseUrl.toString() != baseUrl.toString()) {
      final sanitizedScheme = sanitizedBaseUrl.scheme.toLowerCase();
      final sanitizedSuffix = loginServerUrlSuffixFromUri(sanitizedBaseUrl);
      _setBaseUrlSuffix(sanitizedSuffix);
      _useHttps = sanitizedScheme != 'http';
      ref.read(loginBaseUrlDraftProvider.notifier).state = sanitizedBaseUrl
          .toString();
      showTopToast(context, context.t.strings.login.errors.serverUrlNormalized);
    }
    return sanitizedBaseUrl;
  }

  Future<void> _connect() async {
    // A second callback can arrive before the busy button is rebuilt.
    if (!mounted || _submitting || _isCommitting) return;
    _submitting = true;
    final opId = _beginLoginOp();
    if (widget._embeddedInHome &&
        defaultTargetPlatform == TargetPlatform.android &&
        _attemptMayUseCalendarFamily() &&
        _commitRoute?.isCurrent == true &&
        _commitRoute?.popDisposition == RoutePopDisposition.bubble) {
      // A bubbling root Back does not notify PopEntry. Ask Flutter to handle
      // Back during this attempt even before the version has been resolved.
      _cancelOnRootBack = true;
      _updatePopEntry();
    }
    try {
      await _submitLogin(opId);
    } finally {
      _submitting = false;
      _cancelOnRootBack = false;
      if (mounted) _updatePopEntry();
    }
  }

  Future<void> _submitLogin(int opId) {
    if (_loginMode == _LoginMode.password) {
      return _connectWithPassword(opId);
    }
    return _connectWithToken(opId);
  }

  /// Auto can resolve to a calendar family; a manual entry may name one.
  bool _attemptMayUseCalendarFamily() {
    if (_selectedServerVersion == _automaticVersion) return true;
    return _selectedProbeVersion()?.isCalendarTextPilot ?? false;
  }

  String _normalizeServerVersion(String raw) {
    return ref.read(loginControllerProvider).normalizeServerVersion(raw);
  }

  LoginApiVersion? _selectedProbeVersion() {
    final controller = ref.read(loginControllerProvider);
    return controller.parseVersion(
      _normalizeServerVersion(_displayedServerVersion),
    );
  }

  String get _displayedServerVersion => _selectedServerVersion;

  String _serverVersionLabel(BuildContext context, String version) =>
      version == _automaticVersion
      ? context.t.strings.common.auto
      : _calendarFamilyLabels[version] ?? 'v$version';

  /// The server reports another family than the selected one. Offer to
  /// retry with the reported family. True when the error was handled here.
  Future<bool> _maybeOfferDetectedVersion(int opId, Object error) async {
    final message = _formatVersionMismatch(error);
    if (error is! MemoServerVersionMismatchException || message == null) {
      return false;
    }
    final detected = error.detected.versionString;
    if (!_serverVersionOptions.contains(detected)) return false;
    final useDetected = await _showDialogIfActive<bool>(
      opId,
      builder: (context) => AlertDialog(
        title: Text(context.t.strings.login.dialogs.versionMismatchTitle),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(context.t.strings.common.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(
              context.t.strings.login.dialogs.useDetectedVersion(
                version: _serverVersionLabel(context, detected),
              ),
            ),
          ),
        ],
      ),
    );
    if (useDetected != true || !_isLoginOpActive(opId)) return true;
    setState(() => _selectedServerVersion = detected);
    await _submitLogin(opId);
    return true;
  }

  /// The server is newer than every verified release. Say so and let the user
  /// decide. Only anonymous discovery has run: no credential has been sent.
  Future<bool> _confirmUnverifiedServerVersion(int opId, String version) async {
    final proceed = await _showDialogIfActive<bool>(
      opId,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text(context.t.strings.login.dialogs.unverifiedVersionTitle),
        content: Text(
          context.t.strings.login.dialogs.unverifiedVersionMessage(
            version: version,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(context.t.strings.common.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(
              context.t.strings.login.dialogs.unverifiedVersionContinue,
            ),
          ),
        ],
      ),
    );
    return proceed == true && _isLoginOpActive(opId);
  }

  /// Reports a probe that passed. It names [reportedVersion], the release
  /// the server reported, where it has one, and not the release its route
  /// family is named after: a 26.11.2 server uses the family of 26.11.3.
  Future<void> _showProbeSuccessDialog(
    int opId,
    LoginApiVersion version, {
    required String reportedVersion,
  }) async {
    final shown = reportedVersion.trim().isEmpty
        ? version.versionString
        : reportedVersion.trim();
    await _showDialogIfActive<void>(
      opId,
      barrierDismissible: false,
      builder: (context) {
        return AlertDialog(
          title: Text(context.t.strings.legacy.msg_version_probe_complete),
          content: Text(
            context.t.strings.legacy.msg_currently_using_api(version: shown),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(context.t.strings.common.confirm),
            ),
          ],
        );
      },
    );
  }

  Future<void> _showProbeFailureDialog(int opId, String diagnostics) async {
    await _showDialogIfActive<void>(
      opId,
      builder: (context) {
        return AlertDialog(
          title: Text(context.t.strings.legacy.msg_version_probe_failed),
          content: SizedBox(
            width: 520,
            child: SingleChildScrollView(child: SelectableText(diagnostics)),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                final copiedMessage =
                    context.t.strings.legacy.msg_diagnostics_copied;
                await Clipboard.setData(ClipboardData(text: diagnostics));
                if (!context.mounted) return;
                showTopToast(context, copiedMessage);
              },
              child: Text(context.t.strings.legacy.msg_copy_diagnostics),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(context.t.strings.legacy.msg_close),
            ),
          ],
        );
      },
    );
  }

  Future<LoginProbeReport?> _probeSingleVersion({
    required int opId,
    required Uri baseUrl,
    required String personalAccessToken,
    required LoginApiVersion version,
    required LoginController loginController,
    required InstanceProfile discoveredProfile,
  }) async {
    _setStateIfActive(opId, () => _probing = true);
    final legacyStrings = context.t.strings.legacy;
    try {
      final report = await loginController.probeSingleVersion(
        baseUrl: baseUrl,
        personalAccessToken: personalAccessToken,
        version: version,
        probeMemoNotice: legacyStrings.msg_probe_memo_can_delete,
        discoveredProfile: discoveredProfile,
        v030LoginReadsValidated: true,
      );
      // Also for an attempt that was left meanwhile: the caller still has to
      // remove what the probe created.
      return report;
    } catch (error) {
      _showSnackIfActive(opId, legacyStrings.msg_probe_failed(error: error));
      return null;
    } finally {
      _setStateIfActive(opId, () => _probing = false);
    }
  }

  Future<void> _cleanupProbeArtifactsAfterSync({
    required int opId,
    required LoginApiVersion version,
    required LoginProbeCleanup cleanup,
    required Uri baseUrl,
    required String personalAccessToken,
    required LoginController loginController,
  }) async {
    if (!_isLoginOpActive(opId)) return;
    await loginController.cleanupProbeArtifactsAfterSync(
      version: version,
      cleanup: cleanup,
      baseUrl: baseUrl,
      personalAccessToken: personalAccessToken,
    );
  }

  void _navigateAfterLogin(LoginApiVersion version) {
    // The home route observes the committed session and renders the workspace
    // itself. Pushing another '/' while it is mounted reuses its GlobalKey.
    if (widget._embeddedInHome && version.isCalendarTextPilot) return;
    if (Navigator.of(context).canPop()) {
      context.safePop();
    } else {
      Navigator.of(
        context,
        rootNavigator: true,
      ).pushNamedAndRemoveUntil('/', (route) => false);
    }
  }

  void _requestHomeLoadingOverlayForNextEntry() {
    ref.read(homeLoadingOverlayForceProvider.notifier).state = true;
  }

  Future<void> _handleBackPressed() async {
    if (_isCommitting) return;
    _activeLoginOpId++;
    _clearSavingAccount();
    final navigator = Navigator.of(context);
    if (navigator.canPop()) {
      navigator.pop();
      return;
    }
    ref.read(devicePreferencesProvider.notifier).setHasSelectedLanguage(false);
  }

  Future<void> _connectWithToken(int opId) async {
    if (!(_formKey.currentState?.validate() ?? false)) return;

    final tokenRaw = _tokenController.text.trim();
    final token = _normalizeTokenInput(tokenRaw);
    if (token != tokenRaw) {
      _tokenController.text = token;
    }
    final baseUrl = _resolveBaseUrl();
    if (baseUrl == null) {
      return;
    }
    final selectedVersion = _selectedProbeVersion();
    if (selectedVersion == null &&
        _selectedServerVersion != _automaticVersion) {
      _showSnackIfActive(
        opId,
        context.t.strings.common.selectValidServerVersion,
      );
      return;
    }

    await _connectAccount(
      opId: opId,
      baseUrl: baseUrl,
      token: token,
      requestedVersion: selectedVersion,
      undetectedVersionFallback: selectedVersion == null
          ? _undetectedTokenVersion
          : null,
    );
  }

  Future<void> _connectWithPassword(int opId) async {
    if (!(_formKey.currentState?.validate() ?? false)) return;

    final baseUrl = _resolveBaseUrl();
    if (baseUrl == null) return;

    final requestedVersion = _selectedProbeVersion();
    if (requestedVersion == null &&
        _selectedServerVersion != _automaticVersion) {
      _showSnackIfActive(
        opId,
        context.t.strings.common.selectValidServerVersion,
      );
      return;
    }

    await _connectAccount(
      opId: opId,
      baseUrl: baseUrl,
      requestedVersion: requestedVersion,
      passwordCredentials: (
        username: _usernameController.text.trim(),
        password: _passwordController.text,
      ),
    );
  }

  Future<void> _connectAccount({
    required int opId,
    required Uri baseUrl,
    required LoginApiVersion? requestedVersion,
    ({String username, String password})? passwordCredentials,
    String? token,
    String? undetectedVersionFallback,
  }) async {
    final openingRoute = ModalRoute.of(context);
    bool isLoginActive() =>
        _isLoginOpActive(opId) && (openingRoute?.isCurrent ?? true);
    final loginController = ref.read(loginControllerProvider);
    final sessionController = ref.read(appSessionProvider.notifier);
    Account? candidate;
    LoginApiVersion? version;
    LoginProbeReport? probeReport;

    Future<void> showConnectError(Object error) async {
      if (!_isLoginOpActive(opId)) return;
      // Refused before any credential was sent: the form is kept for a retry.
      if (await _maybeOfferDetectedVersion(opId, error)) return;
      if (!_isLoginOpActive(opId)) return;
      final handled = await _maybeHandleHttpsHandshakeFailure(opId, error);
      if (!_isLoginOpActive(opId) || handled) return;
      if (passwordCredentials != null) {
        _passwordController.clear();
        _showSnackIfActive(opId, _formatPasswordLoginError(error));
      } else {
        _showSnackIfActive(opId, _formatLoginError(error, token: token!));
      }
    }

    Future<bool> showRejectedProbe(Object? secondaryError) async {
      final report = probeReport;
      if (report == null || report.passed) return false;
      if (!_isLoginOpActive(opId)) return true;
      final secondaryDiagnostic = secondaryError == null
          ? null
          : passwordCredentials != null
          ? _formatPasswordLoginError(secondaryError)
          : _formatLoginError(secondaryError, token: token!);
      await _showProbeFailureDialog(
        opId,
        [
          report.diagnostics,
          if (secondaryDiagnostic != null) secondaryDiagnostic,
        ].join('\n\n'),
      );
      return true;
    }

    // Without an account nothing will sync and then remove what the debug
    // probe left on the server (releases before 0.30): remove it now, also
    // when the attempt was cancelled or the screen is gone.
    void discardProbeArtifacts() {
      final report = probeReport;
      final account = candidate;
      final resolved = version;
      if (report == null || account == null || resolved == null) return;
      unawaited(
        loginController.discardProbeArtifacts(
          version: resolved,
          cleanup: report.cleanup,
          baseUrl: account.baseUrl,
          personalAccessToken: account.personalAccessToken,
        ),
      );
    }

    final bool added;
    try {
      added = await sessionController.connectAccount(
        baseUrl: baseUrl,
        serverVersionOverride: requestedVersion?.versionString,
        passwordCredentials: passwordCredentials,
        personalAccessToken: token,
        isLoginActive: isLoginActive,
        undetectedVersionFallback: undetectedVersionFallback,
        confirmUnverifiedVersion: (reported) =>
            _confirmUnverifiedServerVersion(opId, reported),
        onVersionResolved: (version) {
          if (_cancelOnRootBack &&
              !version.isCalendarTextPilot &&
              _isLoginOpActive(opId)) {
            // A resolved legacy attempt keeps the ordinary bubbling root exit.
            _cancelOnRootBack = false;
            _updatePopEntry();
          }
        },
        onCommitStarted: () => _setCommitting(true),
        beforePublish: (account, profile) async {
          if (!_isLoginOpActive(opId)) return false;
          candidate = account;
          final resolved = loginController.parseVersion(
            account.serverVersionOverride ?? account.instanceProfile.version,
          );
          if (resolved == null) {
            _showSnackIfActive(
              opId,
              context.t.strings.common.selectValidServerVersion,
            );
            return false;
          }
          version = resolved;
          // The session already performed the required text memo reads. Only debug
          // diagnostics are optional; retain the 0.23 password bypass. The
          // calendar families run the same probe under the same gate.
          if (isVersionProbeEnabled &&
              !(passwordCredentials != null && resolved.isV023)) {
            final report = await _probeSingleVersion(
              opId: opId,
              baseUrl: account.baseUrl,
              personalAccessToken: account.personalAccessToken,
              version: resolved,
              loginController: loginController,
              discoveredProfile: profile,
            );
            probeReport = report;
            if (report?.passed != true || !_isLoginOpActive(opId)) {
              return false;
            }
          }
          if (resolved.isCalendarTextPilot) {
            // Stay cancellable until the status has been drawn. The session
            // rechecks this attempt again under the lease before locking Back.
            return await _showSavingAccount() && isLoginActive();
          }
          return true;
        },
      );
    } catch (error) {
      discardProbeArtifacts();
      if (!await showRejectedProbe(error)) await showConnectError(error);
      return;
    } finally {
      if (mounted) {
        if (_isCommitting) _setCommitting(false);
        _clearSavingAccount();
      }
    }
    if (!added) discardProbeArtifacts();
    if (!_isLoginOpActive(opId)) return;
    final session = ref.read(appSessionProvider);
    if (!added && await showRejectedProbe(session.error)) return;
    if (session.hasError) {
      await showConnectError(session.error!);
      return;
    }
    if (!added) return;
    final report = probeReport;
    final resolved = version!;
    final account = candidate!;
    if (report != null) {
      await _cleanupProbeArtifactsAfterSync(
        opId: opId,
        version: resolved,
        cleanup: report.cleanup,
        baseUrl: account.baseUrl,
        personalAccessToken: account.personalAccessToken,
        loginController: loginController,
      );
      if (!_isLoginOpActive(opId)) return;
      await _showProbeSuccessDialog(
        opId,
        resolved,
        reportedVersion: account.instanceProfile.version,
      );
      if (!_isLoginOpActive(opId)) return;
    }
    if (resolved.isV025) _requestHomeLoadingOverlayForNextEntry();
    _navigateAfterLogin(resolved);
  }

  Widget _buildField({
    required TextEditingController controller,
    required String label,
    required String hint,
    required bool enabled,
    required bool obscureText,
    required String? Function(String?) validator,
    ValueChanged<String>? onChanged,
    TextInputType? keyboardType,
    required bool isDark,
    required Color card,
    required Color textMain,
    required Color textMuted,
    String? prefixText,
    Widget? labelTrailing,
    Widget? suffixIcon,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: textMuted,
                ),
              ),
            ),
            if (labelTrailing != null) ...[
              const SizedBox(width: 12),
              labelTrailing,
            ],
          ],
        ),
        const SizedBox(height: 6),
        Container(
          decoration: BoxDecoration(
            color: card,
            borderRadius: BorderRadius.circular(16),
            boxShadow: isDark
                ? null
                : [
                    BoxShadow(
                      blurRadius: 18,
                      offset: const Offset(0, 10),
                      color: Colors.black.withValues(alpha: 0.08),
                    ),
                  ],
          ),
          child: TextFormField(
            controller: controller,
            enabled: enabled,
            obscureText: obscureText,
            keyboardType: keyboardType,
            style: TextStyle(color: textMain, fontWeight: FontWeight.w500),
            onChanged: onChanged,
            decoration: InputDecoration(
              hintText: hint,
              prefixIcon: prefixText == null
                  ? null
                  : Padding(
                      padding: const EdgeInsets.only(left: 16, right: 4),
                      child: Text(
                        prefixText,
                        style: TextStyle(
                          color: textMain,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
              prefixIconConstraints: prefixText == null
                  ? null
                  : const BoxConstraints(minWidth: 0, minHeight: 0),
              suffixIcon: suffixIcon,
              suffixIconConstraints: suffixIcon == null
                  ? null
                  : const BoxConstraints(minWidth: 52, minHeight: 44),
              hintStyle: TextStyle(
                color: textMuted.withValues(alpha: 0.6),
                fontWeight: FontWeight.w500,
              ),
              border: InputBorder.none,
              contentPadding: EdgeInsets.only(
                left: prefixText == null ? 16 : 0,
                right: 16,
                top: 14,
                bottom: 14,
              ),
            ),
            validator: validator,
          ),
        ),
      ],
    );
  }

  Widget _buildServerUrlField({
    required bool enabled,
    required bool isDark,
    required Color card,
    required Color textMain,
    required Color textMuted,
    required String? Function(String?) validator,
  }) {
    final statusColor = _useHttps
        ? Colors.green.withValues(alpha: 0.10)
        : Theme.of(context).colorScheme.error.withValues(alpha: 0.10);
    final statusForeground = _useHttps
        ? Colors.green.shade700
        : Theme.of(context).colorScheme.error;
    final statusLabel = _useHttps
        ? context.t.strings.login.protocol.encrypted
        : context.t.strings.login.protocol.unencrypted;
    final statusIcon = _useHttps
        ? Icons.shield_outlined
        : Icons.warning_amber_rounded;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          context.t.strings.login.field.serverUrlLabel,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: textMuted,
          ),
        ),
        const SizedBox(height: 6),
        Container(
          decoration: BoxDecoration(
            color: card,
            borderRadius: BorderRadius.circular(16),
            boxShadow: isDark
                ? null
                : [
                    BoxShadow(
                      blurRadius: 18,
                      offset: const Offset(0, 10),
                      color: Colors.black.withValues(alpha: 0.08),
                    ),
                  ],
          ),
          child: Row(
            children: [
              Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Tooltip(
                  message: context.t.strings.login.field.protocolLabel,
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: enabled ? _showProtocolSelector : null,
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 160),
                        height: 40,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        decoration: BoxDecoration(
                          color: _useHttps
                              ? Colors.green.withValues(alpha: 0.10)
                              : Theme.of(
                                  context,
                                ).colorScheme.error.withValues(alpha: 0.10),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: _useHttps
                                ? Colors.green.withValues(alpha: 0.32)
                                : Theme.of(
                                    context,
                                  ).colorScheme.error.withValues(alpha: 0.32),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              _useHttps ? 'HTTPS' : 'HTTP',
                              style: TextStyle(
                                color: _useHttps
                                    ? Colors.green.shade700
                                    : Theme.of(context).colorScheme.error,
                                fontWeight: FontWeight.w800,
                                fontSize: 12,
                              ),
                            ),
                            const SizedBox(width: 2),
                            Icon(
                              Icons.keyboard_arrow_down_rounded,
                              size: 18,
                              color: _useHttps
                                  ? Colors.green.shade700
                                  : Theme.of(context).colorScheme.error,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Expanded(
                child: TextFormField(
                  controller: _baseUrlController,
                  enabled: enabled,
                  keyboardType: TextInputType.url,
                  inputFormatters: const [LoginServerUrlTextInputFormatter()],
                  style: TextStyle(
                    color: textMain,
                    fontWeight: FontWeight.w500,
                  ),
                  onChanged: _handleBaseUrlChanged,
                  decoration: InputDecoration(
                    hintText: context.t.strings.login.field.serverUrlHint,
                    hintStyle: TextStyle(
                      color: textMuted.withValues(alpha: 0.6),
                      fontWeight: FontWeight.w500,
                    ),
                    border: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 14,
                    ),
                  ),
                  validator: validator,
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Tooltip(
                  message: statusLabel,
                  child: Container(
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      maxWidth: 104,
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: statusColor,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: statusForeground.withValues(alpha: 0.24),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(statusIcon, size: 15, color: statusForeground),
                        const SizedBox(width: 5),
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(
                              statusLabel,
                              maxLines: 1,
                              style: TextStyle(
                                color: statusForeground,
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildLoginModeToggle({
    required bool enabled,
    required bool isDark,
    required Color card,
    required Color textMain,
  }) {
    final border = isDark
        ? MemoFlowPalette.borderDark
        : MemoFlowPalette.borderLight;

    Widget buildButton({required _LoginMode mode, required String label}) {
      final active = _loginMode == mode;
      return Expanded(
        child: InkWell(
          onTap: enabled ? () => setState(() => _loginMode = mode) : null,
          borderRadius: BorderRadius.circular(14),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(
              color: active ? MemoFlowPalette.primary : card,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: active ? MemoFlowPalette.primary : border,
              ),
            ),
            child: Center(
              child: Text(
                label,
                style: TextStyle(
                  color: active ? Colors.white : textMain,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        buildButton(
          mode: _LoginMode.password,
          label: context.t.strings.login.mode.password,
        ),
        const SizedBox(width: 10),
        buildButton(
          mode: _LoginMode.token,
          label: context.t.strings.login.mode.token,
        ),
      ],
    );
  }

  Widget _buildServerVersionSelector({
    required bool enabled,
    required bool isDark,
    required Color card,
    required Color textMain,
    required Color textMuted,
  }) {
    final border = isDark
        ? MemoFlowPalette.borderDark
        : MemoFlowPalette.borderLight;
    final displayColor = enabled ? textMain : textMuted;

    return LayoutBuilder(
      builder: (context, constraints) {
        return PopupMenuButton<String>(
          enabled: enabled,
          tooltip: '',
          padding: EdgeInsets.zero,
          initialValue: _displayedServerVersion,
          position: PopupMenuPosition.under,
          offset: const Offset(0, 2),
          menuPadding: EdgeInsets.zero,
          elevation: isDark ? 10 : 14,
          color: card,
          constraints: BoxConstraints(
            minWidth: constraints.maxWidth,
            maxWidth: constraints.maxWidth,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          popUpAnimationStyle: const AnimationStyle(
            duration: Duration(milliseconds: 200),
            reverseDuration: Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            reverseCurve: Curves.easeInCubic,
          ),
          onOpened: () {
            if (!mounted) return;
            setState(() => _versionMenuExpanded = true);
          },
          onCanceled: () {
            if (!mounted) return;
            setState(() => _versionMenuExpanded = false);
          },
          onSelected: (value) {
            final normalized = value.trim();
            if (normalized.isEmpty) return;
            setState(() {
              _versionMenuExpanded = false;
              _selectedServerVersion = normalized;
            });
          },
          itemBuilder: (context) {
            return [_automaticVersion, ..._serverVersionOptions]
                .map(
                  (version) => PopupMenuItem<String>(
                    value: version,
                    child: Text(_serverVersionLabel(context, version)),
                  ),
                )
                .toList(growable: false);
          },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: border),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _serverVersionLabel(context, _displayedServerVersion),
                    style: TextStyle(
                      color: displayColor,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                AnimatedRotation(
                  turns: _versionMenuExpanded ? 0.5 : 0.0,
                  duration: const Duration(milliseconds: 140),
                  curve: Curves.easeOutCubic,
                  child: Icon(
                    Icons.keyboard_arrow_down_rounded,
                    color: textMuted,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final sessionAsync = ref.watch(appSessionProvider);
    final savingFrame = _savingFrame;
    final showSaving = savingFrame != null && (_commitRoute?.isCurrent ?? true);
    final isBusy =
        sessionAsync.isLoading || _probing || showSaving || _isCommitting;
    if (savingFrame != null && !savingFrame.isCompleted) {
      // Register from the build that supplies the status, not from the async
      // request that merely scheduled the rebuild.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!savingFrame.isCompleted) savingFrame.complete(showSaving);
      });
    }
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark
        ? MemoFlowPalette.backgroundDark
        : MemoFlowPalette.backgroundLight;
    final card = isDark ? MemoFlowPalette.cardDark : MemoFlowPalette.cardLight;
    final textMain = isDark
        ? MemoFlowPalette.textDark
        : MemoFlowPalette.textLight;
    final textMuted = textMain.withValues(alpha: isDark ? 0.6 : 0.7);
    final modeDescription = _loginMode == _LoginMode.password
        ? context.t.strings.login.mode.descPassword
        : context.t.strings.login.mode.descToken;
    final chromeInsets = resolveDesktopWindowChromeInsets(
      platform: defaultTargetPlatform,
      contentExtendsIntoTitleBar: true,
    );

    if (!_shownInitialError) {
      _shownInitialError = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final error = widget.initialError;
        if (error != null && error.isNotEmpty && mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(error)));
        }
      });
    }

    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        leadingWidth: kToolbarHeight + chromeInsets.leading,
        leading: Padding(
          padding: EdgeInsetsDirectional.only(start: chromeInsets.leading),
          child: IconButton(
            tooltip: context.t.strings.common.back,
            icon: const Icon(Icons.arrow_back_ios_new),
            onPressed: _isCommitting ? null : _handleBackPressed,
          ),
        ),
        title: showSaving
            ? Semantics(
                liveRegion: true,
                child: Text(context.t.strings.legacy.msg_saving_account),
              )
            : Text(context.t.strings.login.title),
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
      ),
      body: SafeArea(
        child: PlatformBoundedContent(
          desktopMaxWidth: 620,
          tabletMaxWidth: 560,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 6, 20, 24),
            children: [
              const SizedBox(height: 6),
              Text(
                modeDescription,
                textAlign: TextAlign.center,
                style: TextStyle(color: textMuted, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 20),
              Form(
                key: _formKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      context.t.strings.login.mode.signInMethod,
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        color: textMain,
                      ),
                    ),
                    const SizedBox(height: 8),
                    _buildLoginModeToggle(
                      enabled: !isBusy,
                      isDark: isDark,
                      card: card,
                      textMain: textMain,
                    ),
                    const SizedBox(height: 14),
                    _buildServerUrlField(
                      enabled: !isBusy,
                      isDark: isDark,
                      card: card,
                      textMain: textMain,
                      textMuted: textMuted,
                      validator: (v) {
                        final raw = normalizeLoginServerUrlSuffix(v ?? '');
                        if (raw.isEmpty) {
                          return context
                              .t
                              .strings
                              .login
                              .validation
                              .serverUrlRequired;
                        }
                        final uri = Uri.tryParse(_composeBaseUrlString(raw));
                        if (uri == null ||
                            !(uri.hasScheme && uri.hasAuthority)) {
                          return context
                              .t
                              .strings
                              .login
                              .validation
                              .serverUrlInvalid;
                        }
                        return null;
                      },
                    ),
                    const SizedBox(height: 14),
                    if (_loginMode == _LoginMode.password) ...[
                      _buildField(
                        controller: _usernameController,
                        label: context.t.strings.login.field.usernameLabel,
                        hint: context.t.strings.login.field.usernameHint,
                        enabled: !isBusy,
                        obscureText: false,
                        isDark: isDark,
                        card: card,
                        textMain: textMain,
                        textMuted: textMuted,
                        validator: (v) {
                          if ((v ?? '').trim().isEmpty) {
                            return context
                                .t
                                .strings
                                .login
                                .validation
                                .usernameRequired;
                          }
                          return null;
                        },
                      ),
                      const SizedBox(height: 14),
                      _buildField(
                        controller: _passwordController,
                        label: context.t.strings.login.field.passwordLabel,
                        hint: context.t.strings.login.field.passwordHint,
                        enabled: !isBusy,
                        obscureText: true,
                        isDark: isDark,
                        card: card,
                        textMain: textMain,
                        textMuted: textMuted,
                        keyboardType: TextInputType.visiblePassword,
                        validator: (v) {
                          if ((v ?? '').isEmpty) {
                            return context
                                .t
                                .strings
                                .login
                                .validation
                                .passwordRequired;
                          }
                          return null;
                        },
                      ),
                    ] else ...[
                      _buildField(
                        controller: _tokenController,
                        label: context.t.strings.login.field.tokenLabel,
                        hint: context.t.strings.login.field.tokenHint,
                        enabled: !isBusy,
                        obscureText: true,
                        isDark: isDark,
                        card: card,
                        textMain: textMain,
                        textMuted: textMuted,
                        validator: (v) {
                          if ((v ?? '').trim().isEmpty) {
                            return context
                                .t
                                .strings
                                .login
                                .validation
                                .tokenRequired;
                          }
                          return null;
                        },
                      ),
                    ],
                    const SizedBox(height: 24),
                    Container(
                      decoration: BoxDecoration(
                        color: card,
                        borderRadius: BorderRadius.circular(16),
                        boxShadow: isDark
                            ? null
                            : [
                                BoxShadow(
                                  blurRadius: 18,
                                  offset: const Offset(0, 10),
                                  color: Colors.black.withValues(alpha: 0.08),
                                ),
                              ],
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 12,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            context.t.strings.common.serverVersion,
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              color: textMain,
                            ),
                          ),
                          const SizedBox(height: 4),
                          _buildServerVersionSelector(
                            enabled: !isBusy,
                            isDark: isDark,
                            card: card,
                            textMain: textMain,
                            textMuted: textMuted,
                          ),
                          if (isVersionProbeEnabled)
                            Text(
                              context.t.strings.common.serverVersionProbeHint,
                              style: TextStyle(
                                fontSize: 12,
                                color: textMuted,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 24),
                    PlatformPrimaryAction(
                      key: const ValueKey<String>('login.connectAction'),
                      onPressed: isBusy ? null : _connect,
                      icon: isBusy
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.link),
                      desktopMaxWidth: 280,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: MemoFlowPalette.primary,
                        foregroundColor: Colors.white,
                        elevation: isDark ? 0 : 6,
                        minimumSize: const Size(0, 52),
                        shape: const StadiumBorder(),
                        textStyle: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      child: Text(
                        isBusy
                            ? context.t.strings.login.connect.connecting
                            : context.t.strings.login.connect.action,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
