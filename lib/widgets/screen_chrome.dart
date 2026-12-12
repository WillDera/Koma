import 'package:flutter/material.dart';

import '../theme/app_icons.dart';
import '../theme/app_theme.dart';
import '../theme/tokens/app_motion.dart';
import '../theme/tokens/app_spacing.dart';

/// Flat screen background in the Figma "ReadLoom" style — a single solid
/// fill, no gradient washes. Kept as a widget so screens share one entry
/// point.
class ScreenBackdrop extends StatelessWidget {
  final Widget child;

  const ScreenBackdrop({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    // Material ancestor required by TextField / ink widgets on overlay
    // routes that sit above the shell without a Scaffold (e.g. Search).
    return Material(color: context.colors.bg, child: child);
  }
}

class StaggeredEntrance extends StatefulWidget {
  final Widget child;
  final int index;
  final Offset offset;

  /// Caps staggered delay so large lists don't schedule dozens of tickers
  /// (item 50 would otherwise wait ~1.75s). History previously capped locally;
  /// this is shared for library/discover/snippets.
  static const int maxStaggerIndex = 8;

  const StaggeredEntrance({
    super.key,
    required this.child,
    this.index = 0,
    this.offset = const Offset(0, 0.08),
  });

  @override
  State<StaggeredEntrance> createState() => _StaggeredEntranceState();
}

class _StaggeredEntranceState extends State<StaggeredEntrance>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _opacity;
  late final Animation<Offset> _slide;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: AppMotion.page);
    final curved = CurvedAnimation(
      parent: _controller,
      curve: AppMotion.decelerate,
    );
    _opacity = Tween<double>(begin: 0, end: 1).animate(curved);
    _slide = Tween<Offset>(
      begin: widget.offset,
      end: Offset.zero,
    ).animate(curved);
    final capped = widget.index.clamp(0, StaggeredEntrance.maxStaggerIndex);
    Future<void>.delayed(Duration(milliseconds: 35 * capped), () {
      if (mounted) _controller.forward();
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    if (reduceMotion) return widget.child;
    return FadeTransition(
      opacity: _opacity,
      child: SlideTransition(position: _slide, child: widget.child),
    );
  }
}

/// Fade entrance with a capped stagger delay.
///
/// The first time a cell at this scroll depth appears, it fades in. After
/// that — scrolling back, or returning to the screen — it stays put. Only
/// the first [maxStaggerIndex] items animate; deeper cells are instant so a
/// long list does not schedule a ticker per row.
class StaggeredFadeScale extends StatelessWidget {
  const StaggeredFadeScale({
    super.key,
    required this.child,
    required this.index,
    this.scope,
    this.duration = const Duration(milliseconds: 420),
    this.scaleBegin = 0.88,
    this.delayStepMs = 55,
    this.maxDelayMs = 440,
  });

  final Widget child;
  final int index;

  /// Distinguishes sibling lists that share a route (for example Books vs
  /// Novels rails). When omitted, the route and scroll axis are used.
  final String? scope;
  final Duration duration;
  final double scaleBegin;
  final int delayStepMs;
  final int maxDelayMs;

  /// Cap for list stagger indices (short lists only; see class doc).
  static const int maxStaggerIndex = 8;

  /// Indices that have already played, so recycled cells and route returns
  /// do not start another ticker.
  static final Set<String> _played = {};

  /// Drop the played keys. Called when a new route is pushed so the set does
  /// not grow for the whole app session.
  static void reset() => _played.clear();

  static String memoryKey(BuildContext context, int index, String? scope) {
    if (scope != null && scope.isNotEmpty) return '$scope#$index';
    final route = ModalRoute.of(context)?.settings.name ?? '';
    final axis = Scrollable.maybeOf(context)?.position.axis.name ?? 'none';
    return '$route|$axis#$index';
  }

  @override
  Widget build(BuildContext context) {
    if (index > maxStaggerIndex || MediaQuery.disableAnimationsOf(context)) {
      return child;
    }
    final key = memoryKey(context, index, scope);
    if (_played.contains(key)) return child;
    return _StaggeredFadeScaleAnimator(
      memoryKey: key,
      index: index,
      duration: duration,
      delayStepMs: delayStepMs,
      maxDelayMs: maxDelayMs,
      child: child,
    );
  }
}

class _StaggeredFadeScaleAnimator extends StatefulWidget {
  const _StaggeredFadeScaleAnimator({
    required this.child,
    required this.memoryKey,
    required this.index,
    required this.duration,
    required this.delayStepMs,
    required this.maxDelayMs,
  });

  final Widget child;
  final String memoryKey;
  final int index;
  final Duration duration;
  final int delayStepMs;
  final int maxDelayMs;

  @override
  State<_StaggeredFadeScaleAnimator> createState() =>
      _StaggeredFadeScaleAnimatorState();
}

class _StaggeredFadeScaleAnimatorState
    extends State<_StaggeredFadeScaleAnimator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _fade;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: widget.duration);
    _fade = CurvedAnimation(parent: _controller, curve: Curves.easeOut);
    _controller.addStatusListener((status) {
      if (status == AnimationStatus.completed && mounted) {
        StaggeredFadeScale._played.add(widget.memoryKey);
        setState(() => _done = true);
      }
    });
    final delayMs = (widget.index * widget.delayStepMs).clamp(
      0,
      widget.maxDelayMs,
    );
    Future<void>.delayed(Duration(milliseconds: delayMs), () {
      if (mounted) _controller.forward();
    });
  }

  @override
  void dispose() {
    // Scrolling the cell away counts as having passed it.
    StaggeredFadeScale._played.add(widget.memoryKey);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_done) return widget.child;
    // Fade only — ScaleTransition kept a transform layer on every list cell
    // during entrance and was a common raster hitch while scrolling.
    return FadeTransition(opacity: _fade, child: widget.child);
  }
}

class FeaturePanel extends StatelessWidget {
  final AppIconData icon;
  final String title;
  final String subtitle;
  final List<Widget> stats;

  const FeaturePanel({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.stats = const [],
  });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
      child: Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: c.surface.withValues(alpha: isDark ? 0.76 : 0.88),
          borderRadius: AppSpacing.brXl,
          border: Border.all(
            color: c.border.withValues(alpha: isDark ? 0.9 : 0.72),
            width: 0.5,
          ),
          boxShadow: AppSpacing.shadow2(isDark: isDark),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              c.accentMuted.withValues(alpha: isDark ? 0.34 : 0.48),
              c.surface.withValues(alpha: 0.96),
              c.surfaceMuted.withValues(alpha: isDark ? 0.34 : 0.55),
            ],
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AppIcon(data: icon, color: c.accent, size: 44),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          color: c.textPrimary,
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          height: 1.2,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        subtitle,
                        style: TextStyle(
                          color: c.textSecondary,
                          fontSize: 13,
                          height: 1.45,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (stats.isNotEmpty) ...[
              const SizedBox(height: 16),
              Row(children: stats),
            ],
          ],
        ),
      ),
    );
  }
}

class PanelStat extends StatelessWidget {
  final String value;
  final String label;

  const PanelStat({super.key, required this.value, required this.label});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        margin: const EdgeInsets.only(right: 8),
        decoration: BoxDecoration(
          color: c.bg.withValues(alpha: 0.36),
          borderRadius: AppSpacing.brMd,
          border: Border.all(
            color: c.border.withValues(alpha: 0.55),
            width: 0.5,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: c.textPrimary,
                fontSize: 18,
                fontWeight: FontWeight.w800,
                height: 1,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: c.textTertiary,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Figma-style section label: 11px / w600 / uppercase / letterspaced,
/// tinted with [color] (defaults to the accent).
class SectionLabel extends StatelessWidget {
  final String title;
  final String? meta;
  final Widget? action;
  final Color? color;

  const SectionLabel({
    super.key,
    required this.title,
    this.meta,
    this.action,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final tint = color ?? c.accent;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 10),
      child: Row(
        children: [
          Text(
            title.toUpperCase(),
            style: TextStyle(
              color: tint,
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.8,
              height: 1.1,
            ),
          ),
          if (meta != null) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: tint.withValues(alpha: 0.13),
                borderRadius: AppSpacing.brPill,
              ),
              child: Text(
                meta!,
                style: TextStyle(
                  color: tint,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
          const Spacer(),
          ?action,
        ],
      ),
    );
  }
}
