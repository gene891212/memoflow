import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/server_setting.dart';
import '../../state/settings/server_settings_provider.dart';
import 'settings_ui.dart';
import '../../i18n/strings.g.dart';

class ServerSettingsScreen extends ConsumerStatefulWidget {
  const ServerSettingsScreen({super.key});

  @override
  ConsumerState<ServerSettingsScreen> createState() =>
      _ServerSettingsScreenState();
}

class _ServerSettingsScreenState extends ConsumerState<ServerSettingsScreen> {
  final _memoController = TextEditingController();
  final _attachmentController = TextEditingController();
  final _memoFocus = FocusNode();
  final _attachmentFocus = FocusNode();
  String? _memoInputError;
  String? _attachmentInputError;

  @override
  void initState() {
    super.initState();
    _memoFocus.addListener(_restoreMemoValueOnBlur);
    _attachmentFocus.addListener(_restoreAttachmentValueOnBlur);
  }

  @override
  void dispose() {
    _memoFocus.removeListener(_restoreMemoValueOnBlur);
    _attachmentFocus.removeListener(_restoreAttachmentValueOnBlur);
    _memoController.dispose();
    _attachmentController.dispose();
    _memoFocus.dispose();
    _attachmentFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(serverSettingsProvider);
    final snapshot = state.snapshot.valueOrNull;
    if (snapshot != null) {
      _syncController(
        _memoController,
        _memoFocus,
        snapshot.memoContentLimitBytes.value,
      );
      _syncController(
        _attachmentController,
        _attachmentFocus,
        snapshot.attachmentUploadLimitMiB.value,
      );
    }

    final content = state.snapshot.when<List<Widget>>(
      loading: () => const [_ServerSettingsLoadingState()],
      error: (error, _) => [
        _LoadError(
          onRetry: () => ref.read(serverSettingsProvider.notifier).refresh(),
        ),
      ],
      data: (settings) => [
        _LimitSection(
          icon: Icons.notes_outlined,
          title: context.t.strings.serverSettings.memoMaximumBytes,
          unitLabel: context.t.strings.serverSettings.bytes,
          emptyHintText: _memoContentLimitRangeHint(context),
          setting: settings.memoContentLimitBytes,
          controller: _memoController,
          focusNode: _memoFocus,
          isSaving: state.isSavingMemoContentLimit,
          inputError: _memoInputError,
          saveResult: state.memoContentSaveResult,
          onChanged: () {
            if (_memoInputError != null) {
              setState(() => _memoInputError = null);
            }
          },
          onSave: () => _saveMemoLimit(context),
        ),
        const SizedBox(height: 12),
        _LimitSection(
          icon: Icons.attach_file,
          title: context.t.strings.serverSettings.attachmentMaximumCapacity,
          unitLabel: 'MiB',
          emptyHintText: _currentServerLimitHint(
            context,
            value: settings.attachmentUploadLimitMiB.value,
            unitLabel: 'MiB',
          ),
          setting: settings.attachmentUploadLimitMiB,
          controller: _attachmentController,
          focusNode: _attachmentFocus,
          isSaving: state.isSavingAttachmentUploadLimit,
          inputError: _attachmentInputError,
          saveResult: state.attachmentUploadSaveResult,
          onChanged: () {
            if (_attachmentInputError != null) {
              setState(() => _attachmentInputError = null);
            }
          },
          onSave: () => _saveAttachmentLimit(context),
        ),
      ],
    );

    return SettingsPage(
      title: Text(_serverSettingsLabel(context)),
      actions: [
        IconButton(
          tooltip: context.t.strings.serverSettings.refresh,
          icon: const Icon(Icons.refresh),
          onPressed: state.snapshot.isLoading
              ? null
              : () => ref.read(serverSettingsProvider.notifier).refresh(),
        ),
      ],
      children: content,
    );
  }

  void _syncController(
    TextEditingController controller,
    FocusNode focusNode,
    int? value,
  ) {
    if (focusNode.hasFocus) return;
    final text = value?.toString() ?? '';
    if (controller.text != text) {
      controller.text = text;
    }
  }

  void _restoreMemoValueOnBlur() {
    if (!mounted || _memoFocus.hasFocus) return;
    final snapshot = ref.read(serverSettingsProvider).snapshot.valueOrNull;
    _syncController(
      _memoController,
      _memoFocus,
      snapshot?.memoContentLimitBytes.value,
    );
  }

  void _restoreAttachmentValueOnBlur() {
    if (!mounted || _attachmentFocus.hasFocus) return;
    final snapshot = ref.read(serverSettingsProvider).snapshot.valueOrNull;
    _syncController(
      _attachmentController,
      _attachmentFocus,
      snapshot?.attachmentUploadLimitMiB.value,
    );
  }

  Future<void> _saveMemoLimit(BuildContext context) async {
    final value = _positiveIntFrom(_memoController.text);
    if (value == null) {
      setState(() => _memoInputError = _positiveIntegerMessage(context));
      return;
    }
    setState(() => _memoInputError = null);
    await ref
        .read(serverSettingsProvider.notifier)
        .updateMemoContentLimitBytes(value);
  }

  Future<void> _saveAttachmentLimit(BuildContext context) async {
    final value = _positiveIntFrom(_attachmentController.text);
    if (value == null) {
      setState(() => _attachmentInputError = _positiveIntegerMessage(context));
      return;
    }
    setState(() => _attachmentInputError = null);
    await ref
        .read(serverSettingsProvider.notifier)
        .updateAttachmentUploadLimitMiB(value);
  }

  int? _positiveIntFrom(String raw) {
    final parsed = int.tryParse(raw.trim());
    if (parsed == null || parsed <= 0) return null;
    return parsed;
  }

  String _positiveIntegerMessage(BuildContext context) {
    return context.t.strings.serverSettings.enterAnIntegerGreaterThan;
  }

  String _memoContentLimitRangeHint(BuildContext context) {
    return context.t.strings.serverSettings.allowedRange12147483647Bytes;
  }

  String? _currentServerLimitHint(
    BuildContext context, {
    required int? value,
    required String unitLabel,
  }) {
    if (value == null) return null;
    return context.t.strings.serverSettings.currentServerLimit(value: value, unit: unitLabel);
  }
}

class _LimitSection extends StatelessWidget {
  const _LimitSection({
    required this.icon,
    required this.title,
    required this.unitLabel,
    this.emptyHintText,
    required this.setting,
    required this.controller,
    required this.focusNode,
    required this.isSaving,
    required this.inputError,
    required this.saveResult,
    required this.onChanged,
    required this.onSave,
  });

  final IconData icon;
  final String title;
  final String unitLabel;
  final String? emptyHintText;
  final ServerSettingValue<int> setting;
  final TextEditingController controller;
  final FocusNode focusNode;
  final bool isSaving;
  final String? inputError;
  final ServerSettingSaveResult? saveResult;
  final VoidCallback onChanged;
  final Future<void> Function() onSave;

  @override
  Widget build(BuildContext context) {
    final tokens = settingsPageTokens(context);
    final colorScheme = Theme.of(context).colorScheme;
    final editable = setting.isKnown && setting.editable && !isSaving;
    final message =
        inputError ??
        _saveMessage(context, saveResult) ??
        _availabilityMessage(context, setting);
    final isError =
        inputError != null ||
        (saveResult != null &&
            saveResult!.status != ServerSettingSaveStatus.saved);
    final isSaved = saveResult?.status == ServerSettingSaveStatus.saved;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsSection(
          header: Row(
            children: [
              Icon(icon, size: 18, color: tokens.textMuted),
              const SizedBox(width: 8),
              Flexible(child: Text(title)),
            ],
          ),
          footer: message.isEmpty
              ? null
              : Text(
                  message,
                  style: TextStyle(
                    color: isError
                        ? colorScheme.error
                        : isSaved
                        ? colorScheme.primary
                        : tokens.textMuted,
                    height: 1.35,
                  ),
                ),
          children: [
            SettingsInputRow(
              label: unitLabel,
              controller: controller,
              focusNode: focusNode,
              hint: editable ? emptyHintText : null,
              enabled: editable,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              onChanged: (_) => onChanged(),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Align(
          alignment: Alignment.centerRight,
          child: SettingsAction(
            onPressed: editable ? onSave : null,
            icon: isSaving
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.save_outlined),
            label: Text(context.t.strings.serverSettings.save),
          ),
        ),
      ],
    );
  }

  String _availabilityMessage(
    BuildContext context,
    ServerSettingValue<int> setting,
  ) {
    if (setting.isKnown && setting.editable) return '';
    if (setting.isKnown && !setting.editable) {
      return context.t.strings.serverSettings.theCurrentAccountCanRead;
    }
    return switch (setting.unavailableReason) {
      ServerSettingUnavailableReason.localLibrary => context.t.strings.serverSettings.serverSettingsAreUnavailableIn,
      ServerSettingUnavailableReason.unsupportedVersion => context.t.strings.serverSettings.thisSettingIsNotSupported,
      ServerSettingUnavailableReason.permissionDenied => context.t.strings.serverSettings.theCurrentAccountDoesNot,
      ServerSettingUnavailableReason.endpointUnavailable => context.t.strings.serverSettings.thisServerDoesNotExpose,
      ServerSettingUnavailableReason.invalidResponse => context.t.strings.serverSettings.theServerReturnedAnInvalid,
      ServerSettingUnavailableReason.nonPositiveLimit => context.t.strings.serverSettings.theServerReturnedANon,
      ServerSettingUnavailableReason.requestFailed || null => context.t.strings.serverSettings.thisSettingCouldNotBe,
    };
  }

  String? _saveMessage(BuildContext context, ServerSettingSaveResult? result) {
    if (result == null) return null;
    return switch (result.status) {
      ServerSettingSaveStatus.saved => context.t.strings.serverSettings.saved,
      ServerSettingSaveStatus.invalidInput => context.t.strings.serverSettings.enterAnIntegerGreaterThan,
      ServerSettingSaveStatus.unsupported => context.t.strings.serverSettings.thisMemosVersionCannotSave,
      ServerSettingSaveStatus.permissionDenied => context.t.strings.serverSettings.theCurrentAccountDoesNot2,
      ServerSettingSaveStatus.unavailable => context.t.strings.serverSettings.theServerCouldNotSave,
      ServerSettingSaveStatus.failed => context.t.strings.serverSettings.saveFailed,
    };
  }
}

class _ServerSettingsLoadingState extends StatelessWidget {
  const _ServerSettingsLoadingState();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: 48),
      child: Center(child: CircularProgressIndicator()),
    );
  }
}

class _LoadError extends StatelessWidget {
  const _LoadError({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsSection(
          children: [
            SettingsInfoRow(
              description: context.t.strings.serverSettings.serverSettingsFailedToLoad,
            ),
          ],
        ),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.center,
          child: SettingsAction(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh),
            label: Text(context.t.strings.serverSettings.retry),
          ),
        ),
      ],
    );
  }
}

String _serverSettingsLabel(BuildContext context) {
  return context.t.strings.serverSettings.serverSettings;
}
