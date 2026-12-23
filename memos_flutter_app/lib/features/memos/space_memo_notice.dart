import 'package:flutter/widgets.dart';

import '../../data/models/local_memo.dart';
import '../../i18n/strings.g.dart';

/// The name of the SPACE audience.
String spaceMemoVisibilityLabel(BuildContext context) =>
    context.t.strings.legacy.msg_visibility_space;

/// Why a SPACE memo opens read-only where the app does not edit them.
String spaceMemoEditNotice(BuildContext context) =>
    context.t.strings.legacy.msg_space_memo_read_only;

/// What to tell the user when [error] is a change the app does not make to
/// a SPACE memo, or null when it is not.
String? spaceMemoChangeNotice(BuildContext context, Object error) {
  if (error is! SpaceMemoChangeNotSupportedError) return null;
  final strings = context.t.strings.legacy;
  return switch (error.change) {
    SpaceMemoChange.edit => strings.msg_space_memo_read_only,
    SpaceMemoChange.makeSpace =>
      strings.msg_space_memo_make_space_not_supported,
    SpaceMemoChange.delete => strings.msg_space_memo_delete_not_supported,
    SpaceMemoChange.restore => strings.msg_space_memo_restore_not_supported,
  };
}
