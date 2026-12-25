import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/features/review/ai_insight_default_prompts_zh_hant.dart';
import 'package:memos_flutter_app/features/review/ai_insight_models.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';

/// Pumps an app in [locale] and returns a context under its localizations.
Future<BuildContext> _contextFor(WidgetTester tester, AppLocale locale) async {
  LocaleSettings.setLocale(locale);
  late BuildContext captured;
  await tester.pumpWidget(
    TranslationProvider(
      child: MaterialApp(
        locale: locale.flutterLocale,
        supportedLocales: AppLocaleUtils.supportedLocales,
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: Builder(
          builder: (context) {
            captured = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    ),
  );
  return captured;
}

const _builtinInsights = <AiInsightId>[
  AiInsightId.todayClues,
  AiInsightId.emotionMap,
  AiInsightId.themeResonance,
  AiInsightId.thoughtTrace,
  AiInsightId.blindSpotDiscovery,
  AiInsightId.relationshipView,
  AiInsightId.actionExtraction,
  AiInsightId.longTermTrajectory,
];

void main() {
  test('every built-in insight has a Traditional Chinese prompt', () {
    // Characters that only appear in Simplified Chinese; none of them should
    // leak into the Traditional prompts.
    const simplifiedOnly = ['这', '们', '说', '为', '时', '会', '笔', '让', '记'];
    for (final id in _builtinInsights) {
      final prompt = zhHantDefaultInsightPrompt(id);
      expect(prompt, isNotNull, reason: '$id has no zh-Hant prompt');
      for (final char in simplifiedOnly) {
        expect(
          prompt!.contains(char),
          isFalse,
          reason: '$id zh-Hant prompt contains Simplified "$char"',
        );
      }
    }
    expect(zhHantDefaultInsightPrompt(AiInsightId.customTemplate), isNull);
  });

  testWidgets('default prompt follows the app script', (tester) async {
    final hant = await _contextFor(tester, AppLocale.zhHantTw);
    expect(
      defaultInsightPromptTemplate(hant, AiInsightId.todayClues),
      startsWith('你現在是一個'),
    );

    final hans = await _contextFor(tester, AppLocale.zhHans);
    expect(
      defaultInsightPromptTemplate(hans, AiInsightId.todayClues),
      startsWith('你现在是一个'),
    );

    final en = await _contextFor(tester, AppLocale.en);
    expect(
      defaultInsightPromptTemplate(en, AiInsightId.todayClues),
      startsWith('Focus on'),
    );
  });

  testWidgets(
    'a stored Simplified default resolves to the Traditional default',
    (tester) async {
      final hans = await _contextFor(tester, AppLocale.zhHans);
      final storedHansDefault = defaultInsightPromptTemplate(
        hans,
        AiInsightId.emotionMap,
      );
      final templates = {AiInsightId.emotionMap.storageKey: storedHansDefault};

      final hant = await _contextFor(tester, AppLocale.zhHantTw);
      expect(
        resolveInsightPromptTemplate(
          hant,
          insightId: AiInsightId.emotionMap,
          templates: templates,
        ),
        zhHantDefaultInsightPrompt(AiInsightId.emotionMap),
      );
      expect(
        hasMeaningfulCustomInsightPromptTemplate(
          hant,
          templates,
          AiInsightId.emotionMap,
        ),
        isFalse,
      );
    },
  );

  testWidgets('a real customization is kept in Traditional Chinese', (
    tester,
  ) async {
    const custom = '請只用三句話總結我最近的狀態。';
    final templates = {AiInsightId.todayClues.storageKey: custom};

    final hant = await _contextFor(tester, AppLocale.zhHantTw);
    expect(
      resolveInsightPromptTemplate(
        hant,
        insightId: AiInsightId.todayClues,
        templates: templates,
      ),
      custom,
    );
    expect(
      hasMeaningfulCustomInsightPromptTemplate(
        hant,
        templates,
        AiInsightId.todayClues,
      ),
      isTrue,
    );
  });
}
