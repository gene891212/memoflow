import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('writing scheduling seams never import upper layers', () {
    for (final file in Directory(
      'lib/application/reminders',
    ).listSync().whereType<File>()) {
      final source = file.readAsStringSync();
      expect(
        source,
        isNot(
          matches(
            RegExp(
              r'''(?:import|export) ['"][^'"]*(?:state/|features/|presentation/)''',
            ),
          ),
        ),
        reason: file.path,
      );
    }
  });
}
