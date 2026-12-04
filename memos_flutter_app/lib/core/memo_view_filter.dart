// Match the editor's legacy tag clauses, skipping other CEL string literals.
const _string = r'''"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*' ''';
final _quoted = '(?:${_string.trimRight()})';
final _tagList = RegExp(
  r'\btag\s+in\s+\[\s*('
  '$_quoted'
  r')(?:\s*,\s*(?:'
  '$_quoted'
  r'))*\s*\]|'
  '$_quoted',
);

String memoViewTagsForServer(String filter) =>
    filter.replaceAllMapped(_tagList, (match) {
      if (match[1] == null) return match[0]!;
      final terms = RegExp(
        _quoted,
      ).allMatches(match[0]!).map((tag) => '${tag[0]} in tags').toList();
      return terms.length == 1 ? terms.single : '(${terms.join(' || ')})';
    });

final _tagMember =
    '$_quoted'
    r'\s+in\s+tags\b';
final _tagMembership = RegExp(
  r'(\(('
  '$_tagMember'
  r')(?:\s*\|\|\s*(?:'
  '$_tagMember'
  r'))+\))|'
  '($_tagMember)|'
  r'\btags\.exists\(\s*([A-Za-z_]\w*)\s*,\s*\4\s*==\s*('
  '$_quoted'
  r')\s*\)|'
  '$_quoted',
);

/// Maps the supported CEL tag forms to the existing local shortcut grammar.
/// Other expressions remain untouched and are not interpreted by this helper.
String memoViewTagsForLocal(String filter) =>
    filter.replaceAllMapped(_tagMembership, (match) {
      final membership = match[1] ?? match[3] ?? match[5];
      if (membership == null) return match[0]!;
      final tags = RegExp(_quoted).allMatches(membership).map((tag) => tag[0]);
      return 'tag in [${tags.join(', ')}]';
    });
