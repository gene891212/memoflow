import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../access_boundary/app_capability.dart';
import '../../access_boundary/app_capability_provider.dart';
import '../../core/log_sanitizer.dart';
import '../../core/memoflow_palette.dart';
import '../../data/ai/ai_settings_models.dart';
import '../../data/logs/log_manager.dart';
import '../../i18n/strings.g.dart';
import '../../platform/widgets/platform_controls.dart';
import '../../platform/widgets/platform_page.dart';
import '../../state/settings/ai_settings_provider.dart';
import 'ai_custom_template_access.dart';
import 'ai_insight_models.dart';
import 'quick_prompt_editor_screen.dart';

class AiInsightPromptEditorScreen extends ConsumerStatefulWidget {
  const AiInsightPromptEditorScreen({super.key, required this.insightId})
    : customTemplateMode = false,
      templateId = null,
      readOnly = false;

  const AiInsightPromptEditorScreen.custom({
    super.key,
    this.templateId,
    this.readOnly = false,
  }) : insightId = AiInsightId.customTemplate,
       customTemplateMode = true;

  final AiInsightId insightId;
  final bool customTemplateMode;
  final String? templateId;
  final bool readOnly;

  @override
  ConsumerState<AiInsightPromptEditorScreen> createState() =>
      _AiInsightPromptEditorScreenState();
}

class _AiInsightPromptEditorScreenState
    extends ConsumerState<AiInsightPromptEditorScreen> {
  late final TextEditingController _promptController;
  late final TextEditingController _titleController;
  late final TextEditingController _descriptionController;
  late final Listenable _editorInputsListenable;
  var _didLoadInitialValue = false;
  var _saving = false;
  var _selectedIconKey = QuickPromptIconCatalog.defaultKey;

  bool get _isCustomMode => widget.customTemplateMode;
  bool get _isReadOnly => widget.readOnly || _isLockedCustomTemplate;
  bool get _isCreatingCustomTemplate =>
      _isCustomMode && (widget.templateId?.trim().isEmpty ?? true);

  bool get _isLockedCustomTemplate {
    if (!_isCustomMode || _isCreatingCustomTemplate) return false;
    final settings = ref.read(aiSettingsProvider);
    final access = AiCustomTemplateAccess(
      canUseMultipleTemplates: ref.read(
        appCapabilityEnabledProvider(AppCapability.aiCustomSummaryTemplates),
      ),
    );
    return access.isTemplateLocked(
      settings.customInsightTemplates,
      widget.templateId ?? '',
    );
  }

  void _logEvent(String event, {Map<String, Object?> context = const {}}) {
    LogManager.instance.info(
      'AI Summary Prompt Editor: $event',
      context: context,
    );
  }

  bool get _canSave {
    if (_isReadOnly || _isLockedCustomTemplate) return false;
    if (_isCustomMode) {
      return _titleController.text.trim().isNotEmpty &&
          _descriptionController.text.trim().isNotEmpty &&
          _promptController.text.trim().isNotEmpty;
    }
    return _promptController.text.trim().isNotEmpty;
  }

  @override
  void initState() {
    super.initState();
    _promptController = TextEditingController();
    _titleController = TextEditingController();
    _descriptionController = TextEditingController();
    _editorInputsListenable = Listenable.merge(<Listenable>[
      _promptController,
      _titleController,
      _descriptionController,
    ]);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_isCustomMode) {
      if (_didLoadInitialValue) return;
      final template = _customTemplateFromSettings();
      _titleController.text = template.title;
      _descriptionController.text = template.description;
      _promptController.text = template.promptTemplate;
      _selectedIconKey = template.iconKey.trim().isEmpty
          ? QuickPromptIconCatalog.defaultKey
          : template.iconKey;
      _didLoadInitialValue = true;
      _logEvent(
        'initialized_custom',
        context: <String, Object?>{
          'template_id': widget.templateId?.trim() ?? '',
          'title_length': template.title.trim().length,
          'description_length': template.description.trim().length,
          'prompt_length': template.promptTemplate.trim().length,
          'prompt_fingerprint': LogSanitizer.fingerprint(
            template.promptTemplate.trim(),
          ),
          'icon_key': _selectedIconKey,
        },
      );
      return;
    }

    if (_didLoadInitialValue) {
      return;
    }
    _promptController.text = _templateFromSettings();
    _didLoadInitialValue = true;
    _logEvent(
      'initialized_built_in',
      context: <String, Object?>{
        'insight_id': widget.insightId.storageKey,
        'prompt_length': _promptController.text.trim().length,
        'prompt_fingerprint': LogSanitizer.fingerprint(
          _promptController.text.trim(),
        ),
      },
    );
  }

  @override
  void dispose() {
    _promptController.dispose();
    _titleController.dispose();
    _descriptionController.dispose();
    super.dispose();
  }

  String _templateFromSettings() {
    final settings = ref.read(aiSettingsProvider);
    return resolveInsightPromptTemplate(
      context,
      insightId: widget.insightId,
      templates: settings.insightPromptTemplates,
    );
  }

  AiCustomInsightTemplate _customTemplateFromSettings() {
    final settings = ref.read(aiSettingsProvider);
    final templateId = widget.templateId?.trim() ?? '';
    if (templateId.isEmpty) {
      return const AiCustomInsightTemplate();
    }
    return settings.findCustomInsightTemplate(templateId) ??
        const AiCustomInsightTemplate();
  }

  Future<void> _save() async {
    if (_saving || !_canSave || _isLockedCustomTemplate) return;
    _logEvent(
      'save_start',
      context: <String, Object?>{
        'mode': _isCustomMode ? 'custom' : 'built_in',
        'template_id': widget.templateId?.trim() ?? '',
        'insight_id': widget.insightId.storageKey,
        'title_length': _titleController.text.trim().length,
        'description_length': _descriptionController.text.trim().length,
        'prompt_length': _promptController.text.trim().length,
        'prompt_fingerprint': LogSanitizer.fingerprint(
          _promptController.text.trim(),
        ),
        'icon_key': _selectedIconKey,
      },
    );
    setState(() => _saving = true);
    if (_isCustomMode) {
      final template = AiCustomInsightTemplate(
        templateId: widget.templateId?.trim() ?? '',
        title: _titleController.text,
        description: _descriptionController.text,
        promptTemplate: _promptController.text,
        iconKey: _selectedIconKey,
      );
      if (_isCreatingCustomTemplate) {
        await ref
            .read(aiSettingsProvider.notifier)
            .addCustomInsightTemplate(template);
      } else {
        await ref
            .read(aiSettingsProvider.notifier)
            .updateCustomInsightTemplate(widget.templateId ?? '', template);
      }
    } else {
      await ref
          .read(aiSettingsProvider.notifier)
          .setInsightPromptTemplate(
            widget.insightId.storageKey,
            _promptController.text,
          );
    }
    if (!mounted) return;
    _logEvent(
      'save_complete',
      context: <String, Object?>{
        'mode': _isCustomMode ? 'custom' : 'built_in',
        'template_id': widget.templateId?.trim() ?? '',
        'insight_id': widget.insightId.storageKey,
      },
    );
    Navigator.of(context).pop(true);
  }

  void _restoreDefaultPlaceholder() {
    final template = defaultInsightPromptTemplate(context, widget.insightId);
    _logEvent(
      'restore_default',
      context: <String, Object?>{
        'insight_id': widget.insightId.storageKey,
        'template_length': template.trim().length,
        'template_fingerprint': LogSanitizer.fingerprint(template.trim()),
      },
    );
    _promptController.text = template;
    _promptController.selection = TextSelection.collapsed(
      offset: _promptController.text.length,
    );
  }

  String _pageTitle() {
    if (_isCustomMode) {
      if (_isCreatingCustomTemplate) {
        return context.t.strings.aiInsightPromptEditor.newCustomTemplate;
      }
      return context.t.strings.aiInsightPromptEditor.editCustomTemplate;
    }
    return context.t.strings.aiInsight.promptSettings.editPromptTemplate;
  }

  String _customDescription() {
    return context.t.strings.aiInsightPromptEditor.setTheTitleNoteIcon;
  }

  String _titleLabel() {
    return context.t.strings.aiInsightPromptEditor.title;
  }

  String _titleHint() {
    return context.t.strings.aiInsightPromptEditor.forExampleMyRecentEnergy;
  }

  String _descriptionLabel() {
    return context.t.strings.aiInsightPromptEditor.description;
  }

  String _descriptionHint() {
    return context
        .t
        .strings
        .aiInsightPromptEditor
        .summarizeThisTemplateSAnalysis;
  }

  String _promptLabel() {
    return context.t.strings.aiInsightPromptEditor.prompt;
  }

  String _iconLabel() {
    return context.t.strings.aiInsightPromptEditor.icon;
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final background = isDark
        ? MemoFlowPalette.backgroundDark
        : MemoFlowPalette.backgroundLight;
    final card = isDark ? MemoFlowPalette.cardDark : MemoFlowPalette.cardLight;
    final border = isDark
        ? MemoFlowPalette.borderDark
        : MemoFlowPalette.borderLight;
    final textMain = isDark
        ? MemoFlowPalette.textDark
        : MemoFlowPalette.textLight;
    final textMuted = textMain.withValues(alpha: isDark ? 0.66 : 0.58);

    if (_isCustomMode) {
      return PlatformPage(
        backgroundColor: background,
        title: Text(_pageTitle()),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
            children: [
              AnimatedBuilder(
                animation: _editorInputsListenable,
                builder: (context, _) {
                  final titleText = _titleController.text.trim().isEmpty
                      ? definitionForInsight(
                          AiInsightId.customTemplate,
                        ).title(context)
                      : _titleController.text.trim();
                  final descriptionText =
                      _descriptionController.text.trim().isEmpty
                      ? _customDescription()
                      : _descriptionController.text.trim();
                  return Container(
                    padding: const EdgeInsets.all(18),
                    decoration: BoxDecoration(
                      color: card,
                      borderRadius: BorderRadius.circular(22),
                      border: Border.all(color: border),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 52,
                          height: 52,
                          decoration: BoxDecoration(
                            color: MemoFlowPalette.primary.withValues(
                              alpha: 0.12,
                            ),
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Icon(
                            QuickPromptIconCatalog.resolve(_selectedIconKey),
                            color: MemoFlowPalette.primary,
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                titleText,
                                style: TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w700,
                                  color: textMain,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                descriptionText,
                                style: TextStyle(
                                  fontSize: 13,
                                  height: 1.5,
                                  color: textMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
              const SizedBox(height: 16),
              _EditorFieldCard(
                label: _titleLabel(),
                hintText: _titleHint(),
                controller: _titleController,
                readOnly: _isReadOnly,
                textMain: textMain,
                textMuted: textMuted,
                card: card,
                border: border,
              ),
              const SizedBox(height: 14),
              _EditorFieldCard(
                label: _descriptionLabel(),
                hintText: _descriptionHint(),
                controller: _descriptionController,
                readOnly: _isReadOnly,
                minLines: 3,
                maxLines: 4,
                textMain: textMain,
                textMuted: textMuted,
                card: card,
                border: border,
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: card,
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _iconLabel(),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: textMuted,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 12,
                      runSpacing: 12,
                      children: [
                        for (final option in QuickPromptIconCatalog.options)
                          SizedBox.square(
                            dimension: 60,
                            child: _InsightIconChoiceTile(
                              icon: option.icon,
                              selected: option.key == _selectedIconKey,
                              borderColor: border,
                              onTap: _isReadOnly
                                  ? null
                                  : () {
                                      setState(
                                        () => _selectedIconKey = option.key,
                                      );
                                    },
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              _EditorFieldCard(
                label: _promptLabel(),
                hintText: context
                    .t
                    .strings
                    .aiInsight
                    .promptSettings
                    .editorPlaceholder,
                controller: _promptController,
                readOnly: _isReadOnly,
                minLines: 8,
                maxLines: 12,
                textMain: textMain,
                textMuted: textMuted,
                card: card,
                border: border,
              ),
              if (!_isReadOnly) ...[
                const SizedBox(height: 18),
                SizedBox(
                  width: double.infinity,
                  height: 54,
                  child: AnimatedBuilder(
                    animation: _editorInputsListenable,
                    builder: (context, _) {
                      return FilledButton(
                        onPressed: _saving || !_canSave ? null : _save,
                        style: FilledButton.styleFrom(
                          backgroundColor: MemoFlowPalette.primary,
                          disabledBackgroundColor: MemoFlowPalette.primary
                              .withValues(alpha: 0.35),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(20),
                          ),
                        ),
                        child: _saving
                            ? const SizedBox.square(
                                dimension: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : Text(
                                context.t.strings.common.save,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w700,
                                  fontSize: 16,
                                ),
                              ),
                      );
                    },
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    final definition = definitionForInsight(widget.insightId);

    return PlatformPage(
      backgroundColor: background,
      title: Text(_pageTitle()),
      actions: [
        TextButton(
          onPressed: _restoreDefaultPlaceholder,
          child: Text(
            Localizations.localeOf(context).languageCode.toLowerCase() == 'zh'
                ? '\u6062\u590d\u9ed8\u8ba4'
                : 'Restore Default',
          ),
        ),
      ],
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: card,
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      definition.title(context),
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: textMain,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      context.t.strings.aiInsight.promptSettings
                          .editorDescription(
                            insight: definition.title(context),
                          ),
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.5,
                        color: textMuted,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    color: card,
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(color: border),
                  ),
                  padding: const EdgeInsets.all(16),
                  child: PlatformTextField(
                    controller: _promptController,
                    expands: true,
                    minLines: null,
                    maxLines: null,
                    textAlignVertical: TextAlignVertical.top,
                    style: TextStyle(
                      fontSize: 15,
                      height: 1.5,
                      color: textMain,
                    ),
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      hintText: context
                          .t
                          .strings
                          .aiInsight
                          .promptSettings
                          .editorPlaceholder,
                      hintStyle: TextStyle(color: textMuted),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                height: 54,
                child: AnimatedBuilder(
                  animation: _editorInputsListenable,
                  builder: (context, _) {
                    return FilledButton(
                      onPressed: _saving || !_canSave ? null : _save,
                      style: FilledButton.styleFrom(
                        backgroundColor: MemoFlowPalette.primary,
                        disabledBackgroundColor: MemoFlowPalette.primary
                            .withValues(alpha: 0.35),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(20),
                        ),
                      ),
                      child: _saving
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Text(
                              context.t.strings.common.save,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 16,
                              ),
                            ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EditorFieldCard extends StatelessWidget {
  const _EditorFieldCard({
    required this.label,
    required this.hintText,
    required this.controller,
    required this.textMain,
    required this.textMuted,
    required this.card,
    required this.border,
    this.minLines = 1,
    this.maxLines = 1,
    this.readOnly = false,
  });

  final String label;
  final String hintText;
  final TextEditingController controller;
  final Color textMain;
  final Color textMuted;
  final Color card;
  final Color border;
  final int minLines;
  final int maxLines;
  final bool readOnly;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: card,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: textMuted,
            ),
          ),
          const SizedBox(height: 10),
          PlatformTextField(
            controller: controller,
            minLines: minLines,
            maxLines: maxLines,
            readOnly: readOnly,
            enableInteractiveSelection: !readOnly,
            style: TextStyle(fontSize: 15, height: 1.5, color: textMain),
            decoration: InputDecoration(
              border: InputBorder.none,
              isDense: true,
              hintText: hintText,
              hintStyle: TextStyle(color: textMuted),
            ),
          ),
        ],
      ),
    );
  }
}

class _InsightIconChoiceTile extends StatelessWidget {
  const _InsightIconChoiceTile({
    required this.icon,
    required this.selected,
    required this.borderColor,
    required this.onTap,
  });

  final IconData icon;
  final bool selected;
  final Color borderColor;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = MemoFlowPalette.primary;
    final bg = selected
        ? accent.withValues(alpha: isDark ? 0.2 : 0.12)
        : (isDark ? MemoFlowPalette.cardDark : MemoFlowPalette.cardLight);
    final stroke = selected ? accent : borderColor;
    final iconColor = selected
        ? accent
        : (isDark ? Colors.white : Colors.black87);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: stroke),
            boxShadow: selected
                ? [
                    BoxShadow(
                      color: accent.withValues(alpha: isDark ? 0.2 : 0.18),
                      blurRadius: 8,
                      offset: const Offset(0, 4),
                    ),
                  ]
                : null,
          ),
          child: Center(child: Icon(icon, color: iconColor, size: 20)),
        ),
      ),
    );
  }
}
