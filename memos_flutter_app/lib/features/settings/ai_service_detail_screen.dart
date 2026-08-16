import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/app_localization.dart';
import '../../data/ai/adapters/_ai_provider_http.dart';
import '../../data/ai/ai_settings_log.dart';
import '../../data/logs/log_manager.dart';
import '../../core/top_toast.dart';
import '../../data/repositories/ai_settings_repository.dart';
import '../../i18n/strings.g.dart';
import '../../platform/platform_route.dart';
import '../../platform/widgets/platform_secondary_task_surface.dart';
import '../../state/settings/ai_settings_provider.dart';
import 'ai_provider_logo.dart';
import 'ai_proxy_settings_screen.dart';
import 'ai_service_model_screen.dart';
import 'settings_ui.dart';

Future<void> openAiServiceDetail(
  BuildContext context, {
  required String serviceId,
}) {
  final useTaskSurface = shouldUsePlatformSecondaryTaskSurface(context);
  final detail = AiServiceDetailScreen(
    serviceId: serviceId,
    embeddedTaskSurface: useTaskSurface,
  );
  if (useTaskSurface) {
    return showPlatformSecondaryTaskSurface<void>(
      context: context,
      size: PlatformSecondaryTaskSurfaceSize.large,
      maxWidth: 960,
      builder: (_) => detail,
    );
  }
  return Navigator.of(context).push<void>(
    buildPlatformPageRoute<void>(context: context, builder: (_) => detail),
  );
}

class AiServiceDetailScreen extends ConsumerStatefulWidget {
  const AiServiceDetailScreen({
    super.key,
    required this.serviceId,
    this.embeddedTaskSurface = false,
  });

  final String serviceId;
  final bool embeddedTaskSurface;

  @override
  ConsumerState<AiServiceDetailScreen> createState() =>
      _AiServiceDetailScreenState();
}

enum _AiServiceUnsavedCloseAction { save, discard, continueEditing }

class _AiServiceEditableSnapshot {
  const _AiServiceEditableSnapshot({
    required this.displayName,
    required this.baseUrl,
    required this.apiKey,
    required this.customHeaders,
    required this.enabled,
    required this.usesSharedProxy,
  });

  factory _AiServiceEditableSnapshot.fromService(
    AiServiceInstance service, {
    AiProviderTemplate? template,
  }) {
    return _AiServiceEditableSnapshot(
      displayName: service.displayName,
      baseUrl: service.baseUrl,
      apiKey: service.apiKey,
      customHeaders: Map<String, String>.unmodifiable(<String, String>{
        ...?template?.defaultHeaders,
        ...service.customHeaders,
      }),
      enabled: service.enabled,
      usesSharedProxy: service.usesSharedProxy,
    );
  }

  final String displayName;
  final String baseUrl;
  final String apiKey;
  final Map<String, String> customHeaders;
  final bool enabled;
  final bool usesSharedProxy;

  @override
  bool operator ==(Object other) {
    return other is _AiServiceEditableSnapshot &&
        displayName == other.displayName &&
        baseUrl == other.baseUrl &&
        apiKey == other.apiKey &&
        enabled == other.enabled &&
        usesSharedProxy == other.usesSharedProxy &&
        _mapsEqual(customHeaders, other.customHeaders);
  }

  @override
  int get hashCode => Object.hash(
    displayName,
    baseUrl,
    apiKey,
    Object.hashAll(
      customHeaders.entries
          .map((entry) => '${entry.key}\u0000${entry.value}')
          .toList()
        ..sort(),
    ),
    enabled,
    usesSharedProxy,
  );

  static bool _mapsEqual(Map<String, String> a, Map<String, String> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }
}

class _AiServiceDetailScreenState extends ConsumerState<AiServiceDetailScreen> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _nameController;
  late final TextEditingController _baseUrlController;
  late final TextEditingController _apiKeyController;
  late final TextEditingController _headersController;
  bool _enabled = true;
  bool _usesSharedProxy = false;
  bool _obscureApiKey = true;
  bool _isCheckingConnection = false;
  bool _isSaving = false;
  bool _isHandlingCloseRequest = false;
  _AiServiceEditableSnapshot? _baselineSnapshot;

  @override
  void initState() {
    super.initState();
    final service = ref
        .read(aiSettingsProvider)
        .services
        .firstById(widget.serviceId);
    final template = service == null
        ? null
        : findAiProviderTemplate(service.templateId);
    _nameController = TextEditingController(text: service?.displayName ?? '');
    _baseUrlController = TextEditingController(text: service?.baseUrl ?? '');
    _apiKeyController = TextEditingController(text: service?.apiKey ?? '');
    _headersController = TextEditingController(
      text: _encodeHeaders(service?.customHeaders ?? const <String, String>{}),
    );
    for (final controller in <TextEditingController>[
      _nameController,
      _baseUrlController,
      _apiKeyController,
      _headersController,
    ]) {
      controller.addListener(_handleEditableChanged);
    }
    _enabled = service?.enabled ?? true;
    _usesSharedProxy = service?.usesSharedProxy ?? false;
    if (service != null) {
      _resetBaseline(service, template);
    }
  }

  @override
  void dispose() {
    for (final controller in <TextEditingController>[
      _nameController,
      _baseUrlController,
      _apiKeyController,
      _headersController,
    ]) {
      controller.removeListener(_handleEditableChanged);
    }
    _nameController.dispose();
    _baseUrlController.dispose();
    _apiKeyController.dispose();
    _headersController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(aiSettingsProvider);
    final service = settings.services.firstById(widget.serviceId);
    final tokens = settingsPageTokens(context);
    final isZh =
        Localizations.localeOf(context).languageCode.toLowerCase() == 'zh';
    final bg = tokens.background;
    final textMain = tokens.textMain;
    final textMuted = tokens.textMuted;

    if (service == null) {
      final missingBody = Center(
        child: Text(context.t.strings.aiServiceDetail.serviceNotFound),
      );
      if (!widget.embeddedTaskSurface) {
        return SettingsPage(
          title: Text(context.t.strings.aiServiceDetail.serviceDetails),
          children: [missingBody],
        );
      }
      return PlatformSecondaryTaskFrame(
        title: Text(context.t.strings.aiServiceDetail.serviceDetails),
        closeTooltip: context.t.strings.legacy.msg_close,
        onClose: () => context.safePop(),
        backgroundColor: bg,
        body: missingBody,
      );
    }

    final template = findAiProviderTemplate(service.templateId);
    final impactedRoutes = settings.taskRouteBindings
        .where((binding) => binding.serviceId == widget.serviceId)
        .map((binding) => _routeLabel(binding.routeId, isZh))
        .toList(growable: false);
    final proxyConfigured = settings.proxySettings.isConfigured;

    final titleText = context.t.strings.aiServiceDetail.serviceDetails;
    final bodyChildren = <Widget>[
      _SectionCard(
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  AiProviderLogo(template: template, size: 48, iconSize: 26),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SettingsContentHeader(title: service.displayName),
                        const SizedBox(height: 4),
                        Text(
                          template == null
                              ? service.templateId
                              : localizedAiProviderTemplateDisplayName(
                                  template,
                                  isZh: isZh,
                                ),
                          style: TextStyle(color: textMuted),
                        ),
                      ],
                    ),
                  ),
                  _StatusBadge(
                    label: _validationLabel(service.lastValidationStatus, isZh),
                    status: service.lastValidationStatus,
                  ),
                ],
              ),
              const SizedBox(height: 18),
              TextFormField(
                controller: _nameController,
                decoration: InputDecoration(
                  labelText: context.t.strings.aiServiceDetail.serviceName,
                ),
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _baseUrlController,
                decoration: InputDecoration(
                  labelText: 'Base URL',
                  helperText: _endpointPreview(service),
                ),
              ),
              const SizedBox(height: 12),
              if (template?.requiresApiKey ?? true)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: TextFormField(
                        controller: _apiKeyController,
                        obscureText: _obscureApiKey,
                        decoration: InputDecoration(
                          labelText: 'API Key',
                          suffixIcon: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _ValidationIcon(
                                status: service.lastValidationStatus,
                                checking: _isCheckingConnection,
                              ),
                              IconButton(
                                onPressed: () {
                                  setState(() {
                                    _obscureApiKey = !_obscureApiKey;
                                  });
                                },
                                icon: Icon(
                                  _obscureApiKey
                                      ? Icons.visibility_off_outlined
                                      : Icons.visibility_outlined,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: FilledButton.tonalIcon(
                        onPressed: _isCheckingConnection
                            ? null
                            : _checkConnection,
                        icon: _isCheckingConnection
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : Icon(
                                service.lastValidationStatus ==
                                        AiValidationStatus.success
                                    ? Icons.check_circle_outline_rounded
                                    : Icons.bolt_rounded,
                              ),
                        label: Text(
                          _isCheckingConnection
                              ? (context.t.strings.aiServiceDetail.checking)
                              : (context.t.strings.aiServiceDetail.check),
                        ),
                      ),
                    ),
                  ],
                )
              else
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        context
                            .t
                            .strings
                            .aiServiceDetail
                            .thisServiceUsuallyDoesNot,
                        style: TextStyle(color: textMuted),
                      ),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: _isCheckingConnection
                          ? null
                          : _checkConnection,
                      icon: _isCheckingConnection
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(
                              service.lastValidationStatus ==
                                      AiValidationStatus.success
                                  ? Icons.check_circle_outline_rounded
                                  : Icons.bolt_rounded,
                            ),
                      label: Text(
                        context.t.strings.aiServiceDetail.checkConnection,
                      ),
                    ),
                  ],
                ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _headersController,
                minLines: 3,
                maxLines: 6,
                decoration: InputDecoration(
                  labelText: context.t.strings.aiServiceDetail.extraHeaders,
                  helperText: context
                      .t
                      .strings
                      .aiServiceDetail
                      .oneHeaderPerLineFormatted,
                ),
              ),
              const SizedBox(height: 12),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                value: _enabled,
                onChanged: (value) => setState(() => _enabled = value),
                title: Text(context.t.strings.aiServiceDetail.enableService),
              ),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                value: _usesSharedProxy,
                onChanged: (value) {
                  setState(() => _usesSharedProxy = value);
                },
                title: Text(context.t.strings.aiProxy.useSharedProxy),
                subtitle: Text(
                  context.t.strings.aiProxy.useSharedProxyDescription,
                ),
              ),
              if (_usesSharedProxy && !proxyConfigured) ...[
                const SizedBox(height: 8),
                _ProxyWarningCard(
                  message: context.t.strings.aiProxy.incompleteWarning,
                  actionLabel: context.t.strings.aiProxy.openSettings,
                  onTap: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const AiProxySettingsScreen(),
                      ),
                    );
                  },
                ),
              ],
              if (template?.docsUrl.trim().isNotEmpty ?? false) ...[
                const SizedBox(height: 4),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => _openDocs(template!.docsUrl),
                    icon: const Icon(Icons.open_in_new_rounded),
                    label: Text(
                      context.t.strings.aiServiceDetail.openDocumentation,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      const SizedBox.shrink(),
      Offstage(
        offstage: true,
        child: _SectionCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SettingsContentHeader(
                title: context.t.strings.aiServiceDetail.connectionStatus,
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  _ValidationIcon(
                    status: service.lastValidationStatus,
                    checking: _isCheckingConnection,
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      service.lastValidationMessage?.trim().isNotEmpty == true
                          ? service.lastValidationMessage!.trim()
                          : _validationDescription(
                              service.lastValidationStatus,
                              isZh,
                            ),
                      style: TextStyle(color: textMain),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                service.lastValidatedAt == null
                    ? (context.t.strings.aiServiceDetail.lastCheckedNever)
                    : '${context.t.strings.aiServiceDetail.lastChecked}: ${service.lastValidatedAt}',
                style: TextStyle(fontSize: 12, color: textMuted),
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 12),
      AiServiceModelScreen(serviceId: service.serviceId, embedded: true),
      const SizedBox(height: 12),
      _ActionTile(
        title: context.t.strings.aiServiceDetail.duplicateService,
        subtitle: context.t.strings.aiServiceDetail.copyTheServiceAndModels,
        onTap: () async {
          await ref
              .read(aiSettingsProvider.notifier)
              .duplicateService(service.serviceId);
          if (!context.mounted) return;
          showTopToast(
            context,
            context.t.strings.aiServiceDetail.serviceDuplicated,
          );
        },
      ),
      const SizedBox(height: 12),
      _ActionTile(
        title: context.t.strings.aiServiceDetail.deleteService,
        subtitle: impactedRoutes.isEmpty
            ? (context.t.strings.aiServiceDetail.thisCannotBeUndone)
            : (isZh
                  ? '会影响：${impactedRoutes.join('、')}'
                  : 'Impacts: ${impactedRoutes.join(', ')}'),
        destructive: true,
        onTap: _delete,
      ),
    ];
    final body = ListView(
      key: const ValueKey<String>('ai-service-detail-scroll-view'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: bodyChildren,
    );

    final content = SettingsPage(
      title: Text(titleText),
      contentKey: const ValueKey<String>('ai-service-detail-scroll-view'),
      actions: [
        TextButton(
          onPressed: _isSaving ? null : () => _save(showSavedToast: true),
          child: Text(context.t.strings.aiServiceDetail.save),
        ),
      ],
      children: bodyChildren,
    );

    final hasUnsavedChanges = _hasUnsavedChanges();
    return PopScope(
      canPop: !hasUnsavedChanges,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop || !hasUnsavedChanges) return;
        await _requestClose();
      },
      child: widget.embeddedTaskSurface
          ? PlatformSecondaryTaskFrame(
              title: Text(titleText),
              closeTooltip: context.t.strings.legacy.msg_close,
              onClose: _requestClose,
              backgroundColor: bg,
              actions: [
                TextButton(
                  onPressed: _isSaving
                      ? null
                      : () => _save(showSavedToast: true),
                  child: Text(context.t.strings.aiServiceDetail.save),
                ),
              ],
              body: body,
            )
          : content,
    );
  }

  String _encodeHeaders(Map<String, String> headers) {
    if (headers.isEmpty) return '';
    return headers.entries
        .map((entry) => '${entry.key}:${entry.value}')
        .join('\n');
  }

  Map<String, String> _parseHeaders() {
    final next = <String, String>{};
    for (final line in _headersController.text.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      final separator = trimmed.indexOf(':');
      if (separator <= 0) continue;
      final key = trimmed.substring(0, separator).trim();
      final value = trimmed.substring(separator + 1).trim();
      if (key.isEmpty || value.isEmpty) continue;
      next[key] = value;
    }
    return next;
  }

  AiServiceInstance? _buildDraftService(
    AiServiceInstance? current,
    AiProviderTemplate? template,
  ) {
    if (current == null) return null;
    final isZh =
        Localizations.localeOf(context).languageCode.toLowerCase() == 'zh';
    final displayName = _nameController.text.trim().isEmpty
        ? (template == null
              ? current.displayName
              : localizedAiProviderTemplateDisplayName(template, isZh: isZh))
        : _nameController.text.trim();
    final mergedHeaders = <String, String>{
      ...?template?.defaultHeaders,
      ..._parseHeaders(),
    };
    return current.copyWith(
      displayName: displayName,
      enabled: _enabled,
      usesSharedProxy: _usesSharedProxy,
      baseUrl: _baseUrlController.text.trim(),
      apiKey: _apiKeyController.text.trim(),
      customHeaders: Map<String, String>.unmodifiable(mergedHeaders),
    );
  }

  void _handleEditableChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _resetBaseline(AiServiceInstance service, AiProviderTemplate? template) {
    _baselineSnapshot = _AiServiceEditableSnapshot.fromService(
      service,
      template: template,
    );
  }

  _AiServiceEditableSnapshot? _currentEditableSnapshot() {
    final service = ref
        .read(aiSettingsProvider)
        .services
        .firstById(widget.serviceId);
    final template = service == null
        ? null
        : findAiProviderTemplate(service.templateId);
    final draft = _buildDraftService(service, template);
    if (draft == null) return null;
    return _AiServiceEditableSnapshot.fromService(draft, template: template);
  }

  bool _hasUnsavedChanges() {
    final baseline = _baselineSnapshot;
    final current = _currentEditableSnapshot();
    if (baseline == null || current == null) return false;
    return current != baseline;
  }

  Future<void> _requestClose() async {
    if (_isHandlingCloseRequest) return;
    if (!_hasUnsavedChanges()) {
      if (!mounted) return;
      context.safePop();
      return;
    }

    _isHandlingCloseRequest = true;
    try {
      final action = await _confirmUnsavedClose();
      if (!mounted || action == null) return;
      switch (action) {
        case _AiServiceUnsavedCloseAction.continueEditing:
          return;
        case _AiServiceUnsavedCloseAction.discard:
          context.safePop();
          return;
        case _AiServiceUnsavedCloseAction.save:
          final saved = await _save(showSavedToast: false);
          if (!mounted || !saved) return;
          context.safePop();
          return;
      }
    } finally {
      _isHandlingCloseRequest = false;
    }
  }

  Future<_AiServiceUnsavedCloseAction?> _confirmUnsavedClose() {
    return showDialog<_AiServiceUnsavedCloseAction>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(context.t.strings.aiServiceDetail.saveChanges),
        content: Text(
          context.t.strings.aiServiceDetail.thisAiServiceHasUnsaved,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(
              dialogContext,
            ).pop(_AiServiceUnsavedCloseAction.continueEditing),
            child: Text(context.t.strings.aiServiceDetail.continueEditing),
          ),
          TextButton(
            onPressed: () => Navigator.of(
              dialogContext,
            ).pop(_AiServiceUnsavedCloseAction.discard),
            child: Text(context.t.strings.aiServiceDetail.discard),
          ),
          FilledButton(
            onPressed: () => Navigator.of(
              dialogContext,
            ).pop(_AiServiceUnsavedCloseAction.save),
            child: Text(context.t.strings.aiServiceDetail.saveAndClose),
          ),
        ],
      ),
    );
  }

  Future<void> _checkConnection() async {
    final current = ref
        .read(aiSettingsProvider)
        .services
        .firstById(widget.serviceId);
    final template = current == null
        ? null
        : findAiProviderTemplate(current.templateId);
    final draft = _buildDraftService(current, template);
    if (draft == null) return;

    final stopwatch = Stopwatch()..start();
    LogManager.instance.info(
      'AI settings connection check started',
      context: buildAiServiceLogContext(draft, template: template),
    );
    setState(() => _isCheckingConnection = true);
    try {
      final registry = ref.read(aiProviderRegistryProvider);
      final adapter = registry.adapterFor(draft.adapterKind);
      final result = await adapter.validateConfig(
        draft,
        proxySettings: ref.read(aiSettingsProvider).proxySettings,
      );
      await ref
          .read(aiSettingsProvider.notifier)
          .upsertService(
            draft.copyWith(
              lastValidatedAt: DateTime.now(),
              lastValidationStatus: result.status,
              lastValidationMessage: result.message,
            ),
          );
      _resetBaseline(draft, template);
      LogManager.instance.info(
        'AI settings connection check finished',
        context: <String, Object?>{
          ...buildAiServiceLogContext(draft, template: template),
          'validation_status': result.status.name,
          'elapsed_ms': stopwatch.elapsedMilliseconds,
          if (result.message?.trim().isNotEmpty == true)
            'validation_message': result.message!.trim(),
        },
      );
      if (!mounted) return;
      showTopToast(
        context,
        result.status == AiValidationStatus.success
            ? (context.t.strings.aiServiceDetail.connectionCheckSucceeded)
            : (result.message?.trim().isNotEmpty == true
                  ? result.message!.trim()
                  : (context.t.strings.aiServiceDetail.connectionCheckFailed)),
      );
    } catch (error, stackTrace) {
      LogManager.instance.warn(
        'AI settings connection check failed',
        error: error,
        stackTrace: stackTrace,
        context: <String, Object?>{
          ...buildAiServiceLogContext(draft, template: template),
          'elapsed_ms': stopwatch.elapsedMilliseconds,
        },
      );
      if (!mounted) return;
      showTopToast(
        context,
        context.t.strings.aiServiceDetail.connectionCheckFailed,
      );
    } finally {
      stopwatch.stop();
      if (mounted) {
        setState(() => _isCheckingConnection = false);
      }
    }
  }

  Future<void> _openDocs(String rawUrl) async {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null) return;
    final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!launched && mounted) {
      showTopToast(context, context.t.strings.aiServiceDetail.unableToOpenLink);
    }
  }

  Future<bool> _save({required bool showSavedToast}) async {
    if (!(_formKey.currentState?.validate() ?? true)) return false;
    final service = ref
        .read(aiSettingsProvider)
        .services
        .firstById(widget.serviceId);
    final template = service == null
        ? null
        : findAiProviderTemplate(service.templateId);
    final draft = _buildDraftService(service, template);
    if (draft == null) return false;
    if (mounted) setState(() => _isSaving = true);
    try {
      await ref.read(aiSettingsProvider.notifier).upsertService(draft);
      _resetBaseline(draft, template);
    } catch (error, stackTrace) {
      LogManager.instance.warn(
        'AI settings save failed',
        error: error,
        stackTrace: stackTrace,
        context: buildAiServiceLogContext(draft, template: template),
      );
      if (mounted) {
        showTopToast(
          context,
          context.t.strings.aiServiceDetail.failedToSaveService,
        );
      }
      return false;
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
    if (!mounted) return true;
    if (!showSavedToast) return true;
    showTopToast(context, context.t.strings.aiServiceDetail.serviceSaved);
    return true;
  }

  Future<void> _delete() async {
    final settings = ref.read(aiSettingsProvider);
    final impactedRoutes = settings.taskRouteBindings
        .where((binding) => binding.serviceId == widget.serviceId)
        .map(
          (binding) => _routeLabel(
            binding.routeId,
            Localizations.localeOf(context).languageCode.toLowerCase() == 'zh',
          ),
        )
        .toList(growable: false);
    final isZh =
        Localizations.localeOf(context).languageCode.toLowerCase() == 'zh';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.t.strings.aiServiceDetail.deleteService2),
        content: Text(
          impactedRoutes.isEmpty
              ? (context.t.strings.aiServiceDetail.thisCannotBeUndone)
              : (isZh
                    ? '会影响以下默认用途：${impactedRoutes.join('、')}'
                    : 'This will affect routes: ${impactedRoutes.join(', ')}'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(context.t.strings.aiServiceDetail.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(context.t.strings.aiServiceDetail.delete),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await ref.read(aiSettingsProvider.notifier).deleteService(widget.serviceId);
    if (!mounted) return;
    context.safePop();
  }

  String _routeLabel(AiTaskRouteId routeId, bool isZh) {
    return switch (routeId) {
      AiTaskRouteId.summary => context.t.strings.aiServiceDetail.aiSummary,
      AiTaskRouteId.analysisReport =>
        context.t.strings.aiServiceDetail.analysisReport,
      AiTaskRouteId.quickPrompt =>
        context.t.strings.aiServiceDetail.quickPrompt,
      AiTaskRouteId.embeddingRetrieval =>
        context.t.strings.aiServiceDetail.embeddingRetrieval,
    };
  }

  String _validationLabel(AiValidationStatus status, bool isZh) {
    return switch (status) {
      AiValidationStatus.success => context.t.strings.aiServiceDetail.ready,
      AiValidationStatus.failed => context.t.strings.aiServiceDetail.failed,
      AiValidationStatus.unknown =>
        context.t.strings.aiServiceDetail.notChecked,
    };
  }

  String _validationDescription(AiValidationStatus status, bool isZh) {
    return switch (status) {
      AiValidationStatus.success =>
        context.t.strings.aiServiceDetail.theLastConnectivityCheckPassed,
      AiValidationStatus.failed =>
        context.t.strings.aiServiceDetail.theLastConnectivityCheckFailed,
      AiValidationStatus.unknown =>
        context.t.strings.aiServiceDetail.connectionHasNotBeenChecked,
    };
  }

  String _endpointPreview(AiServiceInstance service) {
    final baseUrl = _baseUrlController.text.trim().isEmpty
        ? service.baseUrl
        : _baseUrlController.text.trim();
    final draftService = service.copyWith(baseUrl: baseUrl);
    return switch (service.adapterKind) {
      AiProviderAdapterKind.openAiCompatible => _previewWithPath(
        normalizeOpenAiCompatibleApiBaseUrl(draftService),
        'chat/completions',
      ),
      AiProviderAdapterKind.anthropic => _previewWithPath(
        normalizeAnthropicApiBaseUrl(baseUrl),
        'messages',
      ),
      AiProviderAdapterKind.gemini => _previewWithPath(
        normalizeGeminiApiBaseUrl(baseUrl),
        'models',
      ),
      AiProviderAdapterKind.azureOpenAi => _previewWithPath(
        normalizeAzureOpenAiApiBaseUrl(baseUrl),
        'models?api-version=...',
      ),
      AiProviderAdapterKind.ollama => _previewWithPath(
        normalizeOllamaApiBaseUrl(baseUrl),
        'tags',
      ),
    };
  }

  String _previewWithPath(String baseUrl, String path) {
    if (baseUrl.isEmpty) return '';
    return '$baseUrl/$path';
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final tokens = settingsPageTokens(context);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: tokens.card,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: Theme.of(
            context,
          ).colorScheme.outlineVariant.withValues(alpha: 0.65),
        ),
      ),
      child: child,
    );
  }
}

class _ProxyWarningCard extends StatelessWidget {
  const _ProxyWarningCard({
    required this.message,
    required this.actionLabel,
    required this.onTap,
  });

  final String message;
  final String actionLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colorScheme.secondaryContainer.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.warning_amber_rounded,
            color: colorScheme.onSecondaryContainer,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(message),
                const SizedBox(height: 8),
                TextButton(onPressed: onTap, child: Text(actionLabel)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.label, required this.status});

  final String label;
  final AiValidationStatus status;

  @override
  Widget build(BuildContext context) {
    final color = switch (status) {
      AiValidationStatus.success => Colors.green,
      AiValidationStatus.failed => Colors.redAccent,
      AiValidationStatus.unknown => Colors.orange,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontWeight: FontWeight.w700,
          fontSize: 12,
        ),
      ),
    );
  }
}

class _ValidationIcon extends StatelessWidget {
  const _ValidationIcon({
    required this.status,
    required this.checking,
    this.size = 18,
  });

  final AiValidationStatus status;
  final bool checking;
  final double size;

  @override
  Widget build(BuildContext context) {
    if (checking) {
      return SizedBox(
        width: size,
        height: size,
        child: const CircularProgressIndicator(strokeWidth: 2),
      );
    }
    return Icon(
      switch (status) {
        AiValidationStatus.success => Icons.check_circle_rounded,
        AiValidationStatus.failed => Icons.error_rounded,
        AiValidationStatus.unknown => Icons.help_outline_rounded,
      },
      size: size,
      color: switch (status) {
        AiValidationStatus.success => Colors.green,
        AiValidationStatus.failed => Colors.redAccent,
        AiValidationStatus.unknown => Colors.orange,
      },
    );
  }
}

class _ActionTile extends StatelessWidget {
  const _ActionTile({
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.destructive = false,
  });

  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final tokens = settingsPageTokens(context);
    return Material(
      color: tokens.card,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SettingsRowTitle(
                      title,
                      color: destructive ? Colors.redAccent : null,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle,
                      style: TextStyle(fontSize: 12, color: tokens.textMuted),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right_rounded, color: tokens.textMuted),
            ],
          ),
        ),
      ),
    );
  }
}
