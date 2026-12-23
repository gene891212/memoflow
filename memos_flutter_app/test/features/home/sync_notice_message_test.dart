import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/features/home/sync_notice_message.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';

void main() {
  const moved = SyncNotice(code: SyncNotice.remoteDeletesRecycled, count: 3);
  const held = SyncNotice(
    code: SyncNotice.remoteDeletesHeldMassMissing,
    count: 40,
  );
  const copied = SyncNotice(code: SyncNotice.editConflictsCopied, count: 2);

  test('a notice of a memo sync is worded in the language of the app', () {
    final en = AppLocale.en.build();
    expect(
      syncNoticeMessage(en, moved),
      '3 memo(s) deleted on the server were moved to the recycle bin.',
    );
    expect(
      syncNoticeMessage(en, held),
      'Many memos are missing on the server; nothing was removed. '
      'Check the server address and account.',
    );
    expect(
      syncNoticeMessage(en, copied),
      '2 memo(s) were changed on another device while your edit waited. '
      'The other text was kept, and yours was saved as a separate memo.',
    );

    for (final locale in [AppLocale.zhHans, AppLocale.zhHantTw]) {
      final t = locale.build();
      for (final notice in [moved, held, copied]) {
        final message = syncNoticeMessage(t, notice);
        expect(message, isNotEmpty, reason: '$locale ${notice.code}');
        expect(
          message,
          isNot(syncNoticeMessage(en, notice)),
          reason: '$locale has its own words for ${notice.code}',
        );
      }
      expect(syncNoticeMessage(t, moved), contains('3'));
      expect(syncNoticeMessage(t, copied), contains('2'));
    }
  });

  test('several notices are one message, a notice the app has no words for '
      'is left out', () {
    final en = AppLocale.en.build();
    const unknown = SyncNotice(code: 'from_a_newer_version', count: 1);

    expect(syncNoticeMessage(en, unknown), isNull);
    expect(syncNoticesMessage(en, const [unknown]), isEmpty);
    expect(
      syncNoticesMessage(en, const [moved, unknown, held]),
      '${syncNoticeMessage(en, moved)}\n${syncNoticeMessage(en, held)}',
    );
  });

  test('the recycle bin has words for an entry that has no expiry, and for '
      'attachments a restore could not bring back', () {
    for (final locale in [AppLocale.en, AppLocale.zhHans, AppLocale.zhHantTw]) {
      final strings = locale.build().strings.legacy;
      expect(strings.msg_recycle_bin_deleted_on_server, isNotEmpty);
      expect(
        strings.msg_restored_missing_attachments(names: 'a.txt, b.png'),
        contains('a.txt, b.png'),
      );
    }
  });
}
