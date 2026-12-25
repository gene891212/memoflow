import '../../data/ai/ai_settings_models.dart';

/// How many custom AI templates can be used. The community build allows the
/// full [AiSettings.maxCustomInsightTemplateCount]; the single-template limit
/// only applies when a caller passes `canUseMultipleTemplates: false`.
class AiCustomTemplateAccess {
  const AiCustomTemplateAccess({this.canUseMultipleTemplates = true});

  static const int freeTemplateLimit = 1;

  final bool canUseMultipleTemplates;

  int get activeTemplateLimit => canUseMultipleTemplates
      ? AiSettings.maxCustomInsightTemplateCount
      : freeTemplateLimit;

  bool canCreateTemplate(int currentCount) {
    return currentCount < activeTemplateLimit &&
        currentCount < AiSettings.maxCustomInsightTemplateCount;
  }

  bool isTemplateLocked(
    List<AiCustomInsightTemplate> templates,
    String templateId,
  ) {
    if (canUseMultipleTemplates) return false;
    final normalized = templateId.trim();
    if (normalized.isEmpty) return false;
    final index = templates.indexWhere(
      (template) => template.templateId.trim() == normalized,
    );
    return index >= freeTemplateLimit;
  }
}
