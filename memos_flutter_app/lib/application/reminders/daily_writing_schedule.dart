import 'package:timezone/timezone.dart' as tz;

/// Calendar arithmetic keeps the selected wall-clock time across DST changes.
tz.TZDateTime nextDailyWritingReminder(tz.TZDateTime now, int minutes) {
  if (minutes < 0 || minutes >= 24 * 60) {
    throw RangeError.range(minutes, 0, 1439, 'minutes');
  }
  final today = tz.TZDateTime(
    now.location,
    now.year,
    now.month,
    now.day,
    minutes ~/ 60,
    minutes % 60,
  );
  if (today.isAfter(now)) return today;
  return tz.TZDateTime(
    now.location,
    now.year,
    now.month,
    now.day + 1,
    minutes ~/ 60,
    minutes % 60,
  );
}
