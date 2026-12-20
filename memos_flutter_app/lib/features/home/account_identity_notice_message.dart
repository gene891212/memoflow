import '../../i18n/strings.g.dart';
import '../../state/system/account_identity.dart';

/// The words the user is shown when the server could not be proven to mean
/// the user of the account that is open now, or null when [notice] is about
/// no account or about another one.
String? accountIdentityNoticeMessage(
  Translations t, {
  required UnconfirmedAccountIdentity? notice,
  required String? currentAccountKey,
}) {
  if (notice == null || notice.accountKey != currentAccountKey) return null;
  return t.strings.legacy.msg_account_user_unconfirmed_sign_in_again;
}
