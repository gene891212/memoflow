// Rewrite only simple time comparisons, not filter text inside CEL strings.
const _quoted = r'''"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*' ''';
const _comparison = r'\b(created_ts|updated_ts)\s*(>=|<=|==|>|<)\s*';
const _endOfValue = r'(?=\s*(?:$|\)|&&|\|\|))';
final _legacyTime = RegExp(
  '${_quoted.trimRight()}|$_comparison'
  r'(?:now\s*\(\s*\)\s*-\s*(\d+)|(-?\d+))'
  '$_endOfValue',
);
final _timestampTime = RegExp(
  '${_quoted.trimRight()}|$_comparison'
  r'''(?:timestamp\(\s*(-?\d+|"[^"]+"|'[^']+')\s*\)|'''
  r'''(now)(?:\s*-\s*duration\(\s*["']([0-9hms]+)["']\s*\))?)'''
  '$_endOfValue',
);

/// Translates MemoFlow's existing time filters to the Memos 0.30 CEL dialect.
String memoTimestampFilterForServer(String filter) {
  return filter.replaceAllMapped(_legacyTime, (match) {
    final field = match[1];
    if (field == null) return match[0]!;
    final seconds = match[3];
    final value = seconds == null
        ? 'timestamp(${match[4]})'
        : 'now - duration("${seconds}s")';
    return '$field ${match[2]} $value';
  });
}

/// Restores the simple time comparison subset shared by local views/editor.
/// Unrecognized CEL expressions are left intact for the caller to handle.
String memoTimestampFilterForLocal(String filter, {int? nowSec}) {
  return filter.replaceAllMapped(_timestampTime, (match) {
    final field = match[1];
    if (field == null) return match[0]!;
    final literal = match[3];
    if (literal != null) {
      final seconds = int.tryParse(literal) ?? _parseTimestamp(literal);
      return seconds == null ? match[0]! : '$field ${match[2]} $seconds';
    }
    final duration = match[5];
    final seconds = duration == null ? 0 : _parseDurationSeconds(duration);
    if (seconds == null) return match[0]!;
    final value = nowSec == null ? 'now() - $seconds' : '${nowSec - seconds}';
    return '$field ${match[2]} $value';
  });
}

int? _parseTimestamp(String literal) {
  if (!(literal.startsWith('"') || literal.startsWith("'"))) return null;
  final iso = literal.substring(1, literal.length - 1);
  final date = DateTime.tryParse(iso);
  if (date == null ||
      !date.isUtc ||
      date.millisecond != 0 ||
      date.microsecond != 0) {
    return null;
  }
  return date.millisecondsSinceEpoch ~/ 1000;
}

int? _parseDurationSeconds(String duration) {
  var end = 0;
  var seconds = 0;
  for (final part in RegExp(r'(\d+)([hms])').allMatches(duration)) {
    if (part.start != end) return null;
    final amount = int.tryParse(part[1]!);
    final factor = switch (part[2]) {
      'h' => 3600,
      'm' => 60,
      _ => 1,
    };
    // Go durations are signed 64-bit nanoseconds; cap before multiplication.
    if (amount == null || amount > (9223372036 - seconds) ~/ factor) {
      return null;
    }
    seconds += amount * factor;
    end = part.end;
  }
  return end == duration.length ? seconds : null;
}
