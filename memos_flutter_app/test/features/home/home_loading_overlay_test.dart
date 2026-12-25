import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/features/home/home_screen.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';

void main() {
  setUp(() => LocaleSettings.setLocale(AppLocale.en));

  // The home screen stacks this over its page, so no Scaffold is above it.
  testWidgets('loading overlay text is not underlined', (tester) async {
    await tester.pumpWidget(
      TranslationProvider(
        child: MaterialApp(
          home: HomeLoadingOverlay(
            progress: 0.25,
            showCloseAction: true,
            onClose: () {},
          ),
        ),
      ),
    );

    for (final label in [t.strings.legacy.msg_loading_memos, '25%']) {
      final text = tester.widget<RichText>(
        find.descendant(of: find.text(label), matching: find.byType(RichText)),
      );
      final decoration = text.text.style?.decoration;
      expect(
        decoration == null || decoration == TextDecoration.none,
        isTrue,
        reason: '"$label" has $decoration',
      );
    }
  });
}
