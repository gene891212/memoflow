import 'package:flutter/widgets.dart';

/// Tells a home root screen whether its tab is the one the user is on.
///
/// Home shells keep every tab alive while another one is showing, so a
/// screen cannot tell from its own lifecycle that the user left it. Screens
/// outside a tabbed shell have no [HomeDestinationActivity] above them and
/// count as active.
class HomeDestinationActivity extends InheritedWidget {
  const HomeDestinationActivity({
    super.key,
    required this.isActive,
    required super.child,
  });

  final bool isActive;

  static bool isActiveOf(BuildContext context) {
    return context
            .dependOnInheritedWidgetOfExactType<HomeDestinationActivity>()
            ?.isActive ??
        true;
  }

  @override
  bool updateShouldNotify(HomeDestinationActivity oldWidget) {
    return isActive != oldWidget.isActive;
  }
}
