import 'dart:ui';

import 'package:flutter/material.dart';

import '../../../platform/platform_target.dart';

/// Avoids filtering the entire background during Android IME animations.
class MemoComposeBackdrop extends StatelessWidget {
  const MemoComposeBackdrop({
    super.key,
    required this.isDark,
    required this.child,
  });

  final bool isDark;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (resolvePlatformTarget(context) == PlatformTarget.android) {
      return child;
    }
    return ClipRect(
      child: BackdropFilter(
        filter: ImageFilter.blur(
          sigmaX: isDark ? 4 : 2,
          sigmaY: isDark ? 4 : 2,
        ),
        child: child,
      ),
    );
  }
}

/// Subscribes to keyboard insets without rebuilding the compose contents.
class MemoComposeKeyboardPadding extends StatelessWidget {
  const MemoComposeKeyboardPadding({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: child,
    );
  }
}
