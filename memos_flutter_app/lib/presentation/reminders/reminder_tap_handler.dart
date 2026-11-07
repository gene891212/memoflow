import 'package:flutter/material.dart';

import '../../features/memos/memo_detail_screen.dart';
import '../../features/memos/memos_list_screen.dart';
import '../../i18n/strings.g.dart';
import '../../state/system/reminder_scheduler.dart';

class ReminderTapHandlerImpl {
  ReminderTapHandlerImpl(this._navigatorKey, {this.beforeHomeNavigation});

  final GlobalKey<NavigatorState> _navigatorKey;
  final Future<void> Function()? beforeHomeNavigation;
  bool _openingHome = false;

  Future<void> handle(ReminderTapPayload payload) async {
    if (payload.target == ReminderTapTarget.home) {
      if (_openingHome) return;
      _openingHome = true;
      try {
        // The root MainHomePage owns startup, login and workspace gates. Keep it
        // mounted rather than pushing a replacement that bypasses those gates.
        await beforeHomeNavigation?.call();
        await WidgetsBinding.instance.endOfFrame;
        // Lifecycle resume may lock the app during the first frame.
        await beforeHomeNavigation?.call();
        await WidgetsBinding.instance.endOfFrame;
        _navigatorKey.currentState?.popUntil((route) => route.isFirst);
      } finally {
        _openingHome = false;
      }
      return;
    }
    final navigator = _navigatorKey.currentState;
    final context = _navigatorKey.currentContext;
    if (navigator == null || context == null) return;

    switch (payload.target) {
      case ReminderTapTarget.home:
        return;
      case ReminderTapTarget.memosList:
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.t.strings.legacy.msg_memo_not_found)),
        );
        navigator.pushAndRemoveUntil(
          MaterialPageRoute<void>(
            builder: (_) => const MemosListScreen(
              title: 'MemoFlow',
              state: 'NORMAL',
              showDrawer: true,
              enableCompose: true,
            ),
          ),
          (route) => false,
        );
        return;
      case ReminderTapTarget.memoDetail:
        final memo = payload.memo;
        if (memo == null) return;
        navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => MemoDetailScreen(initialMemo: memo),
          ),
        );
        return;
    }
  }
}
