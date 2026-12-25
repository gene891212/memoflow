import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/core/app_motion.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('motion consumers ignore IME changes but track accessibility', (
    tester,
  ) async {
    final metrics = ValueNotifier(const MediaQueryData());
    addTearDown(metrics.dispose);
    var builds = 0;
    var enabled = false;
    await tester.pumpWidget(
      ValueListenableBuilder<MediaQueryData>(
        valueListenable: metrics,
        builder: (context, data, child) =>
            MediaQuery(data: data, child: child!),
        child: Builder(
          builder: (context) {
            builds++;
            enabled = AppMotion.isEnabled(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(enabled, isTrue);
    final initialBuilds = builds;
    for (final inset in [80.0, 180.0, 300.0, 0.0]) {
      metrics.value = metrics.value.copyWith(
        viewInsets: EdgeInsets.only(bottom: inset),
      );
      await tester.pump();
      expect(builds, initialBuilds);
    }
    metrics.value = metrics.value.copyWith(disableAnimations: true);
    await tester.pump();
    expect(enabled, isFalse);
    expect(builds, initialBuilds + 1);
    metrics.value = metrics.value.copyWith(disableAnimations: false);
    await tester.pump();
    expect(enabled, isTrue);
    metrics.value = metrics.value.copyWith(accessibleNavigation: true);
    await tester.pump();
    expect(enabled, isFalse);
    metrics.value = metrics.value.copyWith(accessibleNavigation: false);
    await tester.pump();
    expect(enabled, isTrue);
  });

  testWidgets('motion remains enabled without a MediaQuery ancestor', (
    tester,
  ) async {
    await tester.pumpWidget(
      Builder(
        builder: (context) {
          expect(AppMotion.isEnabled(context), isTrue);
          return const SizedBox.shrink();
        },
      ),
    );
  });

  testWidgets('returns configured durations when motion is enabled', (
    tester,
  ) async {
    late BuildContext capturedContext;

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            capturedContext = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    expect(AppMotion.isEnabled(capturedContext), isTrue);
    expect(
      AppMotion.effectiveDuration(capturedContext, AppMotion.fast),
      AppMotion.fast,
    );
    expect(
      AppMotion.effectiveDuration(capturedContext, AppMotion.medium),
      AppMotion.medium,
    );
  });

  testWidgets('returns zero duration when motion is disabled', (tester) async {
    late BuildContext capturedContext;

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) {
          final mediaQuery = MediaQuery.of(context);
          return MediaQuery(
            data: mediaQuery.copyWith(disableAnimations: true),
            child: child!,
          );
        },
        home: Builder(
          builder: (context) {
            capturedContext = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    expect(AppMotion.isEnabled(capturedContext), isFalse);
    expect(
      AppMotion.effectiveDuration(capturedContext, AppMotion.fast),
      Duration.zero,
    );
    expect(
      AppMotion.effectiveDuration(capturedContext, AppMotion.route),
      Duration.zero,
    );
  });
}
