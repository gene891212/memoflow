import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/features/memos/widgets/memo_compose_backdrop.dart';
import 'package:memos_flutter_app/platform/platform_target.dart';

void main() {
  tearDown(() => debugPlatformTargetOverride = null);

  testWidgets('Android compose avoids background filtering in both themes', (
    tester,
  ) async {
    debugPlatformTargetOverride = TargetPlatform.android;
    for (final isDark in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          home: MemoComposeBackdrop(isDark: isDark, child: const Text('draft')),
        ),
      );
      expect(find.byType(BackdropFilter), findsNothing);
      expect(find.text('draft'), findsOneWidget);
    }
  });

  testWidgets('existing desktop background filter is preserved', (
    tester,
  ) async {
    debugPlatformTargetOverride = TargetPlatform.windows;
    await tester.pumpWidget(
      const MaterialApp(
        home: MemoComposeBackdrop(isDark: false, child: Text('draft')),
      ),
    );
    expect(find.byType(BackdropFilter), findsOneWidget);
  });

  testWidgets('IME frames preserve contents and only rebuild inset layout', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 780);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetViewInsets);
    final controller = TextEditingController(text: 'draft text');
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    var builds = 0;
    const contentKey = ValueKey('compose-content');

    await tester.pumpWidget(
      MaterialApp(
        home: MemoComposeKeyboardPadding(
          child: Builder(
            builder: (context) {
              builds++;
              return SizedBox.expand(
                key: contentKey,
                child: Material(
                  child: TextField(controller: controller, focusNode: focus),
                ),
              );
            },
          ),
        ),
      ),
    );
    focus.requestFocus();
    await tester.pump();
    final initialBuilds = builds;
    for (final inset in [80.0, 160.0, 260.0, 160.0, 0.0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: inset);
      await tester.pump();
      expect(tester.getSize(find.byKey(contentKey)).height, 780 - inset);
      expect(builds, initialBuilds);
      expect(focus.hasFocus, isTrue);
      expect(controller.text, 'draft text');
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
