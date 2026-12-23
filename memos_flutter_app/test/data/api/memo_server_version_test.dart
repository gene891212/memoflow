import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';

void main() {
  group('MemoServerVersion.tryParse', () {
    for (final (raw, expected) in <(String, String?)>[
      ('26.11.3', '26.11.3'),
      (' 26.11.3 ', '26.11.3'),
      ('v0.31.0', '0.31.0'),
      ('V0.31.0', '0.31.0'),
      ('26.11.3-rc1', '26.11.3-rc1'),
      ('26.12.0-rc.1', '26.12.0-rc.1'),
      ('26.11.19-dev.abc1234', '26.11.19-dev.abc1234'),
      ('0.31.0+build.7', '0.31.0+build.7'),
      ('0.31', '0.31.0'),
      ('', null),
      ('dev', null),
      ('26', null),
      ('version 26.11.3', null),
      ('26.11.3.4', null),
      ('26.11.x', null),
    ]) {
      test('"$raw" -> $expected', () {
        expect(MemoServerVersion.tryParse(raw)?.toString(), expected);
      });
    }

    test('compares numerically and ignores suffixes', () {
      final a = MemoServerVersion.tryParse('26.11.2')!;
      final b = MemoServerVersion.tryParse('26.11.10')!;
      final rc = MemoServerVersion.tryParse('26.11.2-rc.1')!;
      expect(a.compareTo(b), lessThan(0));
      expect(a.compareTo(rc), 0);
      expect(
        MemoServerVersion.tryParse('0.31.0')!.compareTo(
          MemoServerVersion.tryParse('26.10.0')!,
        ),
        lessThan(0),
      );
      expect(a, MemoServerVersion.tryParse(' 26.11.2 '));
      expect(a == rc, isFalse);
    });
  });

  group('matchMemoServerVersion maps a reported version to a route family', () {
    for (final (raw, family, unverifiedNewer) in <(String, MemoApiVersion?, bool)>[
      // Unchanged legacy behaviour.
      ('0.21.0', MemoApiVersion.v021, false),
      ('0.23.5', MemoApiVersion.v023, false),
      ('0.29', MemoApiVersion.v029, false),
      ('0.29.7', MemoApiVersion.v029, false),
      ('0.30.0', MemoApiVersion.v030, false),
      ('0.30', MemoApiVersion.v030, false),
      ('0.30.1', null, false),
      ('v0.29.0', null, false),
      ('0.29.0-rc.1', null, false),
      ('0.20.0', null, false),
      ('0.32.0', null, false),
      // 0.31.x.
      ('0.31.0', MemoApiVersion.v031, false),
      ('0.31.1', MemoApiVersion.v031, false),
      ('0.31', MemoApiVersion.v031, false),
      ('v0.31.0', MemoApiVersion.v031, false),
      ('0.31.0-rc.1', MemoApiVersion.v031, false),
      // Calendar releases.
      ('26.10.0', MemoApiVersion.v2610, false),
      ('26.10.1', MemoApiVersion.v2610, false),
      ('26.10.0-rc.2', MemoApiVersion.v2610, false),
      ('26.11.0', MemoApiVersion.v26113, false),
      ('26.11.1', MemoApiVersion.v26113, false),
      ('26.11.2', MemoApiVersion.v26113, false),
      ('26.11.3', MemoApiVersion.v26113, false),
      ('v26.11.3', MemoApiVersion.v26113, false),
      ('26.11.3-rc1', MemoApiVersion.v26113, false),
      // Newer than anything known: newest family, flagged.
      ('26.11.4', MemoApiVersion.v26113, true),
      ('26.12.0', MemoApiVersion.v26113, true),
      ('26.12.0-rc.1', MemoApiVersion.v26113, true),
      ('27.0.0', null, false),
      ('27.1.0', MemoApiVersion.v26113, true),
      ('27.12.4', MemoApiVersion.v26113, true),
      ('99.12.0', MemoApiVersion.v26113, true),
      // Implausible "newer" versions stay unsupported.
      ('99.0.0', null, false),
      ('100.1.0', null, false),
      ('2026.11.3', null, false),
      ('26.100.0', null, false),
      ('26.13.0', null, false),
      ('28.0.1', null, false),
      // Dev builds are YY.MM.D-dev.<sha>; D is a day, not a patch release.
      ('26.11.19-dev.abc1234', null, false),
      ('26.11.2-dev.abc1234', null, false),
      ('26.12.1-DEV.abc1234', null, false),
      // Gaps and junk stay unsupported.
      ('26.9.0', null, false),
      ('25.12.0', null, false),
      ('1.0.0', null, false),
      ('', null, false),
      ('   ', null, false),
      ('dev', null, false),
      ('latest', null, false),
      ('26.11.x', null, false),
    ]) {
      test('"$raw" -> ${family?.name} (newer: $unverifiedNewer)', () {
        final match = matchMemoServerVersion(raw);
        expect(match?.family, family);
        expect(parseMemoApiVersion(raw), family);
        if (match != null) {
          expect(match.isUnverifiedNewer, unverifiedNewer);
        }
      });
    }

    test('keeps the exact reported version beside the family', () {
      final match = matchMemoServerVersion(' 26.11.1 ')!;
      expect(match.family, MemoApiVersion.v26113);
      expect(match.version.toString(), '26.11.1');
      expect(match.version.patch, 1);
    });

    test('normalization still stores the family identifier', () {
      expect(normalizeMemoApiVersion('26.11.1'), '26.11.3');
      expect(normalizeMemoApiVersion('0.31.1'), '0.31.0');
      expect(normalizeMemoApiVersion('0.30.1'), '');
      expect(normalizeMemoApiVersion(' 0.29 '), '0.29.0');
    });
  });

  group('exactMemoServerVersionFor', () {
    test('uses the reported version when it belongs to the family', () {
      expect(
        exactMemoServerVersionFor(MemoApiVersion.v26113, '26.11.1'),
        '26.11.1',
      );
      expect(exactMemoServerVersionFor(MemoApiVersion.v031, 'v0.31.1'), '0.31.1');
      expect(
        exactMemoServerVersionFor(MemoApiVersion.v26113, '27.1.0'),
        '27.1.0',
      );
    });

    test('falls back to the family identifier otherwise', () {
      expect(
        exactMemoServerVersionFor(MemoApiVersion.v26113, '26.10.0'),
        '26.11.3',
      );
      expect(exactMemoServerVersionFor(MemoApiVersion.v26113, null), '26.11.3');
      expect(exactMemoServerVersionFor(MemoApiVersion.v2610, 'junk'), '26.10.0');
    });
  });

  test('pilot predicates are family-wide, not exact-string', () {
    for (final raw in ['26.10.1', '26.11.0', '26.11.1', '26.11.2', '27.1.0']) {
      final version = parseMemoApiVersion(raw)!;
      expect(version.isCalendarTextPilot, isTrue, reason: raw);
      expect(version.requiresVerifiedLogin, isTrue, reason: raw);
      expect(version.usesGuardedTextWrites, isTrue, reason: raw);
    }
    final v0311 = parseMemoApiVersion('0.31.1')!;
    expect(v0311.isCalendarTextPilot, isFalse);
    expect(v0311.requiresVerifiedLogin, isTrue);
    expect(v0311.usesGuardedTextWrites, isTrue);
  });
}
