import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/api/memos_pilot_writes.dart';
import '../../i18n/strings.g.dart';
import '../../state/memos/memos_providers.dart';

/// Whether the current account's client may send [MemosPilotWrite] to its
/// server. While there is no client for the account nothing is hidden: the
/// action then fails as it always did, and the API stays the last guard.
final serverWriteAllowedProvider = Provider.autoDispose
    .family<bool, MemosPilotWrite>((ref, write) {
      try {
        return ref.watch(memosApiProvider).allowsWrite(write);
      } catch (_) {
        return true;
      }
    });

/// [error] as a screen shows it: a change this app does not send to the
/// account's server version yet ([MemosWriteNotEnabledError]) becomes a
/// sentence in the user's language; any other error is returned unchanged.
Object presentServerWriteError(BuildContext context, Object error) =>
    error is MemosWriteNotEnabledError
    ? context.t.strings.legacy.msg_change_not_available_server_version
    : error;
