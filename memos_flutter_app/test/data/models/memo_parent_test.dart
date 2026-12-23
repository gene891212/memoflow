import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/models/memo.dart';

void main() {
  // isReply drives dropping list items (must never drop a top-level memo);
  // isTopLevel drives caching a memo opened by UID (must never cache a reply).
  for (final (label, fields, isReply, isTopLevel) in <(
    String,
    Map<String, Object?>,
    bool,
    bool,
  )>[
    ('absent', <String, Object?>{}, false, true),
    ('null', {'parent': null}, false, false),
    ('empty string', {'parent': ''}, false, false),
    ('blank string', {'parent': '  '}, false, false),
    ('malformed type', {'parent': 123}, false, false),
    ('memo name', {'parent': 'memos/abc'}, true, false),
  ]) {
    test('parent $label', () {
      final memo = Memo.fromJson({
        'name': 'memos/x',
        'content': 'body',
        ...fields,
      });
      expect(memo.isReply, isReply, reason: 'isReply');
      expect(memo.isTopLevel, isTopLevel, reason: 'isTopLevel');
    });
  }
}
