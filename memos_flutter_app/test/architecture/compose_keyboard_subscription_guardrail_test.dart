import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('compose and background list avoid broad MediaQuery subscriptions', () {
    for (final path in [
      'lib/features/memos/note_input_sheet.dart',
      'lib/features/memos/memos_list_screen.dart',
      'lib/features/memos/widgets/memos_list_memo_card.dart',
    ]) {
      final source = File(path).readAsStringSync();
      expect(
        RegExp(r'MediaQuery\.(of|maybeOf)\(').hasMatch(source),
        isFalse,
        reason:
            '$path must subscribe to specific metrics so unrelated IME '
            'frames do not rebuild compose or the background memo list.',
      );
    }
  });

  test('shared compose rendering stays independent of business state', () {
    final source = File(
      'lib/features/memos/widgets/memo_compose_backdrop.dart',
    ).readAsStringSync();
    expect(source, isNot(contains('/state/')));
    expect(source, isNot(contains('/application/')));
  });
}
