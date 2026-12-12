import 'package:flutter/material.dart';

import '../../theme/app_theme.dart';
import '../../widgets/icon_button_round.dart';
import '../../widgets/library_header.dart';

/// One row of the selection actions sheet.
@immutable
class SelectionAction {
  const SelectionAction({
    required this.icon,
    required this.label,
    this.onSelected,
    this.destructive = false,
  });

  final IconData icon;
  final String label;

  /// Null means the action does not apply to the current selection.
  final VoidCallback? onSelected;

  final bool destructive;

  bool get enabled => onSelected != null;
}

/// Multiselect header: the count, then three icons — select all, one actions
/// menu and cancel. The menu holds group, merge, export and delete so the row
/// fits even on a narrow phone.
class LibrarySelectionHeader extends StatelessWidget {
  const LibrarySelectionHeader({
    super.key,
    required this.count,
    required this.actions,
    required this.onSelectAll,
    required this.onCancel,
  });

  final int count;
  final List<SelectionAction> actions;
  final VoidCallback onSelectAll;
  final VoidCallback onCancel;

  Future<void> _showActions(BuildContext context) async {
    if (!actions.any((a) => a.enabled)) return;
    final c = context.colors;
    final chosen = await showModalBottomSheet<SelectionAction>(
      context: context,
      backgroundColor: c.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        final sc = ctx.colors;
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 8),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: sc.border,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 4),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '$count selected',
                    style: TextStyle(
                      color: sc.textPrimary,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              for (final action in actions)
                ListTile(
                  enabled: action.enabled,
                  leading: Icon(
                    action.icon,
                    color: action.destructive
                        ? const Color(0xFFC44C4C)
                        : sc.accent,
                  ),
                  title: Text(
                    action.label,
                    style: TextStyle(
                      color: action.destructive
                          ? const Color(0xFFC44C4C)
                          : sc.textPrimary,
                    ),
                  ),
                  onTap: action.enabled
                      ? () => Navigator.pop(ctx, action)
                      : null,
                ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
    if (chosen == null) return;
    chosen.onSelected!.call();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return LibraryHeader(
      title: '$count selected',
      actions: [
        IconButtonRound(
          icon: Icons.select_all_rounded,
          size: 38,
          variant: IconButtonVariant.tonal,
          iconColor: c.textSecondary,
          tooltip: 'Select all',
          onPressed: onSelectAll,
        ),
        IconButtonRound(
          icon: Icons.more_horiz_rounded,
          size: 38,
          variant: IconButtonVariant.tonal,
          iconColor: c.accent,
          tooltip: 'More actions',
          onPressed: () => _showActions(context),
        ),
        IconButtonRound(
          icon: Icons.close,
          size: 38,
          variant: IconButtonVariant.tonal,
          iconColor: c.textSecondary,
          tooltip: 'Cancel',
          onPressed: onCancel,
        ),
      ],
    );
  }
}

/// Pins the multiselect header. [LibraryHeader] in selection mode is
/// 8 + 38 + 12 (padding, action button, padding).
class LibraryPinnedSelectionHeaderDelegate
    extends SliverPersistentHeaderDelegate {
  LibraryPinnedSelectionHeaderDelegate({
    required this.child,
    required this.background,
    required this.border,
  });

  final Widget child;
  final Color background;
  final Color border;

  static const double _extent = 58;

  @override
  double get minExtent => _extent;

  @override
  double get maxExtent => _extent;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    return ColoredBox(
      color: background,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: overlapsContent
              ? Border(bottom: BorderSide(color: border))
              : null,
        ),
        child: child,
      ),
    );
  }

  @override
  bool shouldRebuild(covariant LibraryPinnedSelectionHeaderDelegate old) {
    return old.background != background ||
        old.border != border ||
        old.child != child;
  }
}
