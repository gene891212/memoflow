import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/features/home/account_identity_notice_message.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';
import 'package:memos_flutter_app/state/system/account_identity.dart';

void main() {
  final notice = UnconfirmedAccountIdentity('https://memos.example|users/7');

  test('the user is asked to sign in again, in the language of the app', () {
    final en = AppLocale.en.build();
    final english = accountIdentityNoticeMessage(
      en,
      notice: notice,
      currentAccountKey: notice.accountKey,
    );
    expect(english, contains('sign in to this account again'));

    for (final locale in [AppLocale.zhHans, AppLocale.zhHantTw]) {
      final message = accountIdentityNoticeMessage(
        locale.build(),
        notice: notice,
        currentAccountKey: notice.accountKey,
      );
      expect(message, isNotEmpty, reason: '$locale');
      expect(message, isNot(english), reason: '$locale has its own words');
    }
  });

  test('nothing is said about another account or without a finding', () {
    final en = AppLocale.en.build();
    expect(
      accountIdentityNoticeMessage(
        en,
        notice: notice,
        currentAccountKey: 'https://memos.example|users/alice',
      ),
      isNull,
    );
    expect(
      accountIdentityNoticeMessage(en, notice: notice, currentAccountKey: null),
      isNull,
    );
    expect(
      accountIdentityNoticeMessage(
        en,
        notice: null,
        currentAccountKey: notice.accountKey,
      ),
      isNull,
    );
  });
}
