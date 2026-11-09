import 'package:flutter/material.dart';

import '../../core/memoflow_palette.dart';
import '../../data/models/local_memo.dart';

const double memoHeroFlightBorderRadius = 22;

Object memoHeroTagForMemo(LocalMemo memo) {
  final uid = memo.uid.trim();
  final fallback = memo.contentFingerprint.trim();
  final identity = uid.isNotEmpty ? uid : fallback;
  return 'memo:$identity';
}

// How the card-to-page expansion is split over the route animation: the
// card's own content fades out early, the detail page fades in over the back
// half, and the expanding shell fades away at the end so the page underneath
// is what remains when the flight lands.
const Interval _memoHeroCardContentFade = Interval(
  0,
  0.3,
  curve: Curves.easeOut,
);
const Interval _memoHeroShellFade = Interval(0.65, 1, curve: Curves.easeIn);
const Interval _memoHeroPageFade = Interval(0.4, 1, curve: Curves.easeOut);

HeroFlightShuttleBuilder memoHeroFlightShuttleBuilder({
  required bool isPinned,
}) {
  return (
    flightContext,
    animation,
    flightDirection,
    fromHeroContext,
    toHeroContext,
  ) {
    // The list card is the "from" side when opening and the "to" side when
    // closing. Show its content inside the shell so the card visibly grows
    // instead of being swapped for a blank surface.
    final cardHeroContext = flightDirection == HeroFlightDirection.push
        ? fromHeroContext
        : toHeroContext;
    final cardHero = cardHeroContext.widget;
    final cardChild = cardHero is Hero ? cardHero.child : null;

    return AnimatedBuilder(
      animation: animation,
      builder: (context, _) {
        final t = animation.value;
        final cardContentOpacity = 1 - _memoHeroCardContentFade.transform(t);
        final shellOpacity = 1 - _memoHeroShellFade.transform(t);
        return Opacity(
          opacity: shellOpacity,
          child: Material(
            color: Colors.transparent,
            child: IgnorePointer(
              child: RepaintBoundary(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    MemoHeroFlightShell(isPinned: isPinned),
                    if (cardChild != null && cardContentOpacity > 0)
                      ClipRRect(
                        borderRadius: BorderRadius.circular(
                          memoHeroFlightBorderRadius,
                        ),
                        child: Opacity(
                          opacity: cardContentOpacity,
                          child: OverflowBox(
                            alignment: Alignment.topCenter,
                            minHeight: 0,
                            maxHeight: double.infinity,
                            child: cardChild,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  };
}

/// Route for opening a memo from its list card as a container-style
/// expansion: the card grows into the page through
/// [memoHeroFlightShuttleBuilder], and the page only fades in once the card
/// has mostly expanded, so the detail page does not appear fully formed on tap.
Route<T> buildMemoHeroPageRoute<T>({
  required WidgetBuilder builder,
  RouteSettings? settings,
}) {
  return PageRouteBuilder<T>(
    settings: settings,
    transitionDuration: const Duration(milliseconds: 420),
    reverseTransitionDuration: const Duration(milliseconds: 360),
    pageBuilder: (context, animation, secondaryAnimation) => builder(context),
    transitionsBuilder: (context, animation, secondaryAnimation, child) {
      return FadeTransition(
        opacity: CurvedAnimation(parent: animation, curve: _memoHeroPageFade),
        child: child,
      );
    },
  );
}

class MemoHeroFlightShell extends StatelessWidget {
  const MemoHeroFlightShell({super.key, required this.isPinned});

  final bool isPinned;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final borderColor = isDark
        ? MemoFlowPalette.borderDark
        : MemoFlowPalette.borderLight;
    final cardColor = isDark
        ? MemoFlowPalette.cardDark
        : MemoFlowPalette.cardLight;
    final pinColor = MemoFlowPalette.primary;
    final pinBorderColor = pinColor.withValues(alpha: isDark ? 0.5 : 0.4);
    final pinTint = pinColor.withValues(alpha: isDark ? 0.18 : 0.08);
    final cardSurface = isPinned
        ? Color.alphaBlend(pinTint, cardColor)
        : cardColor;
    final cardBorderColor = isPinned ? pinBorderColor : borderColor;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: cardSurface,
        borderRadius: BorderRadius.circular(memoHeroFlightBorderRadius),
        border: Border.all(color: cardBorderColor),
        boxShadow: [
          BoxShadow(
            blurRadius: isDark ? 20 : 12,
            offset: const Offset(0, 4),
            color: Colors.black.withValues(alpha: isDark ? 0.4 : 0.03),
          ),
        ],
      ),
      child: const SizedBox.expand(),
    );
  }
}
