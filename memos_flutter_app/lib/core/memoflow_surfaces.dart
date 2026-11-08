import 'package:flutter/material.dart';

import 'memoflow_palette.dart';

/// Shared look for content surfaces on MemoFlow's secondary pages.
///
/// The values mirror the phone settings hierarchy (white card, 22 radius,
/// hairline border, soft light-mode shadow) so feature pages such as monthly
/// stats, AI summary and random review read as part of the same app instead
/// of each hand-rolling its own card.
class MemoFlowSurfaces {
  const MemoFlowSurfaces._();

  static const double cardRadius = 22;
  static const EdgeInsets cardPadding = EdgeInsets.all(16);
  static const double cardGap = 12;

  static bool _isDark(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark;

  static Color cardColor(BuildContext context) =>
      _isDark(context) ? MemoFlowPalette.cardDark : MemoFlowPalette.cardLight;

  static Color borderColor(BuildContext context) => _isDark(context)
      ? MemoFlowPalette.borderDark.withValues(alpha: 0.72)
      : MemoFlowPalette.borderLight.withValues(alpha: 0.5);

  static List<BoxShadow> cardShadow(BuildContext context) {
    if (_isDark(context)) return const [];
    return [
      BoxShadow(
        color: Colors.black.withValues(alpha: 0.08),
        blurRadius: 24,
        spreadRadius: -10,
        offset: const Offset(0, 14),
      ),
    ];
  }

  static Color textMain(BuildContext context) =>
      _isDark(context) ? MemoFlowPalette.textDark : MemoFlowPalette.textLight;

  static Color textMuted(BuildContext context) =>
      textMain(context).withValues(alpha: _isDark(context) ? 0.55 : 0.6);

  /// Title of a card or section on a secondary page.
  static TextStyle cardTitleStyle(BuildContext context) => TextStyle(
    fontSize: 17,
    fontWeight: FontWeight.w700,
    color: textMain(context),
  );

  /// Large figure in a stat tile or overview card.
  static TextStyle figureStyle(BuildContext context, {double fontSize = 30}) =>
      TextStyle(
        fontSize: fontSize,
        fontWeight: FontWeight.w700,
        height: 1.1,
        color: textMain(context),
        fontFeatures: const [FontFeature.tabularFigures()],
      );
}

/// Decoration for a card-shaped [Container] on a secondary page.
///
/// [color] overrides the card fill for cards that intentionally tint their
/// surface; everything else follows [MemoFlowSurfaces].
BoxDecoration memoFlowCardDecoration(
  BuildContext context, {
  Color? color,
  double radius = MemoFlowSurfaces.cardRadius,
}) {
  return BoxDecoration(
    color: color ?? MemoFlowSurfaces.cardColor(context),
    borderRadius: BorderRadius.circular(radius),
    border: Border.all(color: MemoFlowSurfaces.borderColor(context)),
    boxShadow: MemoFlowSurfaces.cardShadow(context),
  );
}

/// A tappable or static card using the shared MemoFlow surface look.
class MemoFlowSurfaceCard extends StatelessWidget {
  const MemoFlowSurfaceCard({
    super.key,
    required this.child,
    this.padding = MemoFlowSurfaces.cardPadding,
    this.color,
    this.onTap,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(MemoFlowSurfaces.cardRadius);
    final content = Padding(padding: padding, child: child);
    return DecoratedBox(
      decoration: memoFlowCardDecoration(context, color: color),
      child: onTap == null
          ? content
          : Material(
              type: MaterialType.transparency,
              child: InkWell(
                onTap: onTap,
                borderRadius: radius,
                child: content,
              ),
            ),
    );
  }
}

/// Empty, error or status message: icon, title, optional description and
/// an optional action. Shared by collections, stats and review pages.
class MemoFlowStatusView extends StatelessWidget {
  const MemoFlowStatusView({
    super.key,
    required this.icon,
    required this.title,
    this.description,
    this.action,
    this.centered = true,
    this.compact = false,
  });

  final IconData icon;
  final String title;
  final String? description;
  final Widget? action;
  final bool centered;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? Colors.white70 : Colors.black54;
    final content = Padding(
      padding: EdgeInsets.all(compact ? 12 : 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: compact ? 36 : 46, color: muted),
          SizedBox(height: compact ? 10 : 14),
          Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: compact ? 17 : 20,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (description != null && description!.trim().isNotEmpty) ...[
            SizedBox(height: compact ? 6 : 8),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: compact ? 360 : 420),
              child: Text(
                description!,
                textAlign: TextAlign.center,
                style: TextStyle(color: muted, height: 1.45),
              ),
            ),
          ],
          if (action != null) ...[SizedBox(height: compact ? 14 : 18), action!],
        ],
      ),
    );

    if (!centered) return content;
    return Center(child: content);
  }
}
