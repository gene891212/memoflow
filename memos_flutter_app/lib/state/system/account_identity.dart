import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/user.dart';

/// How the user a server reports as signed in relates to the user an account
/// was saved for.
enum AccountIdentityMatch {
  /// The server names the saved user as it was saved.
  same,

  /// The server names the saved user another way, and the answer proves it
  /// is the same user: Memos named users `users/{id}` up to 0.26 and names
  /// them `users/{username}` from 0.27 (26.x included).
  renamed,

  /// The answer does not prove that the server means the saved user.
  unproven,
}

/// Compares the [saved] user of an account with the user a server
/// [reported] for the account's token.
///
/// The User resource of no Memos release carries the numeric id in any other
/// field than the name (upstream `proto/api/v1/user_service.proto` up to
/// 0.31.0 and `proto/api/user_service.proto` of 26.x). From 0.27 the name
/// holds the username and GetUser looks users up by username only, so a
/// server of 0.27 or later says nothing that ties a user to the numeric id an
/// account was saved with. What links the two is the username the app saved
/// with the account: the same, exactly, on both sides.
///
/// Two id-based names that differ are two users, whatever their usernames.
/// A name of digits that the server gives as `users/{username}` is a
/// username, not an id: equal text is not the same user then.
AccountIdentityMatch matchAccountIdentity({
  required User saved,
  required User reported,
}) {
  final savedByUsername = _namedByUsername(saved);
  final reportedByUsername = _namedByUsername(reported);
  if (saved.name == reported.name) {
    return savedByUsername == reportedByUsername
        ? AccountIdentityMatch.same
        : AccountIdentityMatch.unproven;
  }
  final reportedId = _isNumericUserName(reported);
  if (!reportedByUsername && !reportedId) return AccountIdentityMatch.unproven;
  if (_isNumericUserName(saved) && reportedId) {
    return AccountIdentityMatch.unproven;
  }
  final username = saved.username;
  if (username.isEmpty || username != reported.username) {
    return AccountIdentityMatch.unproven;
  }
  return AccountIdentityMatch.renamed;
}

const _userNamePrefix = 'users/';

String? _userSegment(String name) {
  if (!name.startsWith(_userNamePrefix)) return null;
  final segment = name.substring(_userNamePrefix.length);
  if (segment.isEmpty || segment.contains('/')) return null;
  return segment;
}

bool _namedByUsername(User user) =>
    user.username.isNotEmpty &&
    _userSegment(user.name) != null &&
    user.name == '$_userNamePrefix${user.username}';

/// `users/{id}`: digits that are not the user's own username.
bool _isNumericUserName(User user) {
  final segment = _userSegment(user.name);
  return segment != null &&
      !_namedByUsername(user) &&
      RegExp(r'^[0-9]+$').hasMatch(segment);
}

/// The server answered for a user that cannot be proven to be the one the
/// account was saved for. Nothing of the account was changed, and the memo
/// sync keeps holding back as it does for a user it cannot confirm.
class UnconfirmedAccountIdentity {
  UnconfirmedAccountIdentity(this.accountKey);

  /// The account the answer was about.
  final String accountKey;
}

/// The latest account whose saved user the server could not be proven to
/// mean, in this window. Each new finding is a new value, so listeners are
/// told every time. Cleared when a later answer proves the account.
final unconfirmedAccountIdentityProvider =
    StateProvider<UnconfirmedAccountIdentity?>((_) => null);
