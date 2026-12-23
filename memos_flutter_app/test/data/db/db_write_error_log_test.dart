import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/db/workspace_write_host.dart';

/// What the desktop writer logs of a write that failed names the write and
/// the statement, and never the values bound to the statement: those are
/// the user's data.
void main() {
  group('a failed write, as it is logged', () {
    const sql = 'INSERT INTO outbox (type, payload, state) VALUES (?, ?, ?)';
    const note = 'Synthetic note text #work';

    test('keeps the error class, the database message and the statement', () {
      final logged = describeDbWriteErrorForLog(
        _TextError(
          'SqfliteFfiException(sqlite_error: 1811, , SqliteException(1811): '
          'while executing statement, synthetic_marker, constraint failed '
          '(code 1811)\n  Causing statement: $sql, parameters: create_memo, '
          '{"uid":"memo101","content":"$note"}, 0}) sql \'$sql\' args '
          '[create_memo, {"uid":"memo101","content":"$note"}, 0]',
        ),
      );

      expect(logged, startsWith('SqfliteFfiException(sqlite_error: 1811'));
      expect(logged, contains('synthetic_marker'));
      expect(logged, contains('Causing statement: $sql'));
      expect(logged, isNot(contains(note)));
      expect(logged, isNot(contains('memo101')));
      expect(logged, isNot(contains('create_memo')));
    });

    test('drops the values however the driver lists them', () {
      for (final text in [
        'DatabaseException(UNIQUE constraint failed: memos.uid) sql \'$sql\' '
            'args [create_memo, $note, 0]',
        'SqliteException(19): constraint failed\n  Causing statement: $sql, '
            'parameters: create_memo, $note, 0',
        'DatabaseException(error) sql \'$sql\' arguments: [$note]',
      ]) {
        final logged = describeDbWriteErrorForLog(_TextError(text));
        expect(logged, isNot(contains(note)), reason: text);
        expect(logged, contains('INSERT INTO outbox'), reason: text);
      }
    });

    test('leaves an error without bound values as it is', () {
      expect(
        describeDbWriteErrorForLog(StateError('Unsupported write operation.')),
        'Bad state: Unsupported write operation.',
      );
    });
  });
}

class _TextError implements Exception {
  const _TextError(this.text);

  final String text;

  @override
  String toString() => text;
}
