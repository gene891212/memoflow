import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/data/latest.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;
import 'package:memos_flutter_app/application/reminders/daily_writing_schedule.dart';
import 'package:memos_flutter_app/application/reminders/reminder_reconciler.dart';

void main() {
  setUpAll(tz_data.initializeTimeZones);

  test('next reminder is strictly future, including midnight and year end', () {
    final taipei = tz.getLocation('Asia/Taipei');
    final before = tz.TZDateTime(taipei, 2026, 12, 31, 19, 59);
    expect(
      nextDailyWritingReminder(before, 1200),
      tz.TZDateTime(taipei, 2026, 12, 31, 20),
    );
    expect(
      nextDailyWritingReminder(tz.TZDateTime(taipei, 2026, 12, 31, 20), 1200),
      tz.TZDateTime(taipei, 2027, 1, 1, 20),
    );
    expect(
      nextDailyWritingReminder(before, 0),
      tz.TZDateTime(taipei, 2027, 1, 1),
    );
    expect(() => nextDailyWritingReminder(before, 1440), throwsRangeError);
  });

  test('calendar scheduling keeps wall-clock time across DST transitions', () {
    final ny = tz.getLocation('America/New_York');
    for (final date in [
      tz.TZDateTime(ny, 2026, 3, 7, 20),
      tz.TZDateTime(ny, 2026, 10, 31, 20),
    ]) {
      final next = nextDailyWritingReminder(date, 1200);
      expect(next.hour, 20);
      expect(next.day, date.month == 3 ? 8 : 1);
      expect(next.difference(date).inHours, date.month == 3 ? 23 : 25);
    }
  });

  test('uses the supplied device zone rather than a previous local zone', () {
    final la = tz.getLocation('America/Los_Angeles');
    final taipei = tz.getLocation('Asia/Taipei');
    final instant = tz.TZDateTime(taipei, 2026, 10, 5, 21);
    final relocated = tz.TZDateTime.from(instant, la);
    expect(nextDailyWritingReminder(relocated, 1200).location, la);
    expect(nextDailyWritingReminder(relocated, 1200).day, 5);
  });

  test('rapid updates collapse into a fresh serialized pass', () async {
    final release = Completer<void>();
    var state = 1;
    final observed = <int>[];
    var active = 0;
    final reconciler = ReminderReconciler(() async {
      expect(++active, 1);
      observed.add(state);
      if (observed.length == 1) await release.future;
      active--;
    });
    final first = reconciler.run();
    state = 2;
    final second = reconciler.run();
    state = 3;
    final third = reconciler.run();
    release.complete();
    await Future.wait([first, second, third]);
    expect(observed, [1, 3]);
  });

  test('failure is reported and a later retry remains usable', () async {
    var failed = true;
    final reconciler = ReminderReconciler(() async {
      if (failed) throw StateError('notification scheduling failed');
    });
    await expectLater(reconciler.run(), throwsStateError);
    failed = false;
    await reconciler.run();
  });

  test('a newer successful state supersedes an obsolete failed pass', () async {
    final release = Completer<void>();
    var first = true;
    final reconciler = ReminderReconciler(() async {
      if (first) {
        first = false;
        await release.future;
        throw StateError('obsolete schedule');
      }
    });
    final old = reconciler.run();
    final latest = reconciler.run();
    release.complete();
    await Future.wait([old, latest]);
  });
}
