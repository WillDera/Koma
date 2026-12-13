import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/library_category.dart';
import '../../core/providers.dart';
import '../../theme/app_theme.dart';
import '../../theme/tokens/app_spacing.dart';
import '../../widgets/animated_press.dart';
import '../../widgets/icon_button_round.dart';
import '../../widgets/segmented_control.dart';
import 'library_provider.dart';
import 'library_query.dart';
import 'library_section.dart';

/// Owns its [TextEditingController] so cancel/create don't dispose it while
/// the dialog route is still animating out.
class CreateGroupNameDialog extends StatefulWidget {
  const CreateGroupNameDialog({super.key, required this.colors});

  final KomaColors colors;

  @override
  State<CreateGroupNameDialog> createState() => CreateGroupNameDialogState();
}

class CreateGroupNameDialogState extends State<CreateGroupNameDialog> {
  late final TextEditingController _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.colors;
    return AlertDialog(
      backgroundColor: c.surface,
      title: Text('New group', style: TextStyle(color: c.textPrimary)),
      content: TextField(
        controller: _ctrl,
        autofocus: true,
        decoration: InputDecoration(
          labelText: 'Group name',
          labelStyle: TextStyle(color: c.textSecondary),
          border: const OutlineInputBorder(),
        ),
        onSubmitted: (v) => Navigator.pop(context, v.trim()),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text('Cancel', style: TextStyle(color: c.textTertiary)),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, _ctrl.text.trim()),
          child: Text('Create', style: TextStyle(color: c.accent)),
        ),
      ],
    );
  }
}

class LibraryFilterSheet extends StatelessWidget {
  final Map<LibraryFilterType, LibraryFilterMode> filters;
  final LibrarySortType sort;
  final LibraryTypePriority typePriority;
  final bool showTypePriority;
  final bool showSourcePills;
  final TextEditingController queryController;
  final String queryHint;
  final List<LibraryCategory> categories;
  final int? selectedCategoryId;

  /// 0 = filters and search, 1 = sort and type order. Two pages keep the sort
  /// rows out of the bottom edge of a half-height sheet.
  final int page;
  final ValueChanged<int> onPageChanged;
  final ValueChanged<int?> onCategoryChanged;
  final ValueChanged<String> onQueryChanged;
  final ValueChanged<LibraryFilterType> onFilterChanged;
  final ValueChanged<LibrarySortType> onSortChanged;
  final ValueChanged<LibraryTypePriority> onTypePriorityChanged;
  final ValueChanged<bool> onShowSourcePillsChanged;

  const LibraryFilterSheet({
    super.key,
    required this.filters,
    required this.sort,
    required this.typePriority,
    required this.showTypePriority,
    required this.showSourcePills,
    required this.queryController,
    required this.queryHint,
    this.categories = const [],
    this.selectedCategoryId,
    required this.page,
    required this.onPageChanged,
    required this.onCategoryChanged,
    required this.onQueryChanged,
    required this.onFilterChanged,
    required this.onSortChanged,
    required this.onTypePriorityChanged,
    required this.onShowSourcePillsChanged,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final bottomClearance = MediaQuery.paddingOf(context).bottom + 24;
    return Container(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        border: Border(top: BorderSide(color: c.border, width: 0.5)),
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: c.textTertiary,
                  borderRadius: AppSpacing.brPill,
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Filter',
                    style: TextStyle(
                      color: c.textPrimary,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                IconButtonRound(
                  icon: Icons.close_rounded,
                  size: 36,
                  variant: IconButtonVariant.filled,
                  backgroundColor: c.surfaceMuted,
                  iconColor: c.textSecondary,
                  tooltip: 'Close',
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
            const SizedBox(height: 12),
            SegmentedControl<int>(
              segments: const {0: 'Filters', 1: 'Sort'},
              value: page,
              onChanged: onPageChanged,
            ),
            const SizedBox(height: 4),
            if (page == 0) ...[
              TextField(
                controller: queryController,
                onChanged: onQueryChanged,
                decoration: InputDecoration(
                  hintText: queryHint,
                  prefixIcon: const Icon(Icons.search, size: 19),
                ),
              ),
              const SizedBox(height: 8),
              FilterOption(
                icon: Icons.markunread_outlined,
                label: 'Unread',
                mode:
                    filters[LibraryFilterType.unread] ?? LibraryFilterMode.none,
                onTap: () => onFilterChanged(LibraryFilterType.unread),
              ),
              FilterOption(
                icon: Icons.fiber_new_rounded,
                label: 'Newly added',
                mode:
                    filters[LibraryFilterType.newlyAdded] ??
                    LibraryFilterMode.none,
                onTap: () => onFilterChanged(LibraryFilterType.newlyAdded),
              ),
              FilterOption(
                icon: Icons.new_releases_outlined,
                label: 'New chapters',
                mode:
                    filters[LibraryFilterType.newChapters] ??
                    LibraryFilterMode.none,
                onTap: () => onFilterChanged(LibraryFilterType.newChapters),
              ),
              if (categories.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  child: Divider(color: c.border, height: 1),
                ),
                Text(
                  'Categories',
                  style: TextStyle(
                    color: c.textTertiary,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    ChoiceChip(
                      label: const Text('All'),
                      selected: selectedCategoryId == null,
                      onSelected: (_) => onCategoryChanged(null),
                    ),
                    for (final cat in categories)
                      ChoiceChip(
                        label: Text(cat.name),
                        selected: selectedCategoryId == cat.id,
                        onSelected: (_) => onCategoryChanged(
                          selectedCategoryId == cat.id ? null : cat.id,
                        ),
                      ),
                  ],
                ),
              ],
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 14),
                child: Divider(color: c.border, height: 1),
              ),
              AnimatedPress(
                onTap: () => onShowSourcePillsChanged(!showSourcePills),
                child: SizedBox(
                  height: 50,
                  child: Row(
                    children: [
                      Icon(
                        Icons.label_outline_rounded,
                        size: 21,
                        color: c.textSecondary,
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Text(
                          'Show source pills',
                          style: TextStyle(
                            color: c.textPrimary,
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      TriStateGlyph(
                        mode: showSourcePills
                            ? LibraryFilterMode.include
                            : LibraryFilterMode.none,
                      ),
                    ],
                  ),
                ),
              ),
            ] else ...[
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Divider(color: c.border, height: 1),
              ),
              Text(
                'Sort',
                style: TextStyle(
                  color: c.textTertiary,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 6),
              SortOption(
                icon: Icons.sort_by_alpha_rounded,
                label: 'Alphabetical order',
                selected: sort == LibrarySortType.alphabetical,
                onTap: () => onSortChanged(LibrarySortType.alphabetical),
              ),
              SortOption(
                icon: Icons.person_outline_rounded,
                label: 'Author',
                selected: sort == LibrarySortType.author,
                onTap: () => onSortChanged(LibrarySortType.author),
              ),
              SortOption(
                icon: Icons.donut_large_rounded,
                label: 'Progress',
                selected: sort == LibrarySortType.progress,
                onTap: () => onSortChanged(LibrarySortType.progress),
              ),
              if (showTypePriority) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  child: Divider(color: c.border, height: 1),
                ),
                Text(
                  'Type order',
                  style: TextStyle(
                    color: c.textTertiary,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                SortOption(
                  icon: Icons.merge_type_rounded,
                  label: 'Mixed (sort only)',
                  selected: typePriority == LibraryTypePriority.none,
                  onTap: () => onTypePriorityChanged(LibraryTypePriority.none),
                ),
                SortOption(
                  icon: Icons.book_outlined,
                  label: 'Ebooks first',
                  selected: typePriority == LibraryTypePriority.ebooks,
                  onTap: () =>
                      onTypePriorityChanged(LibraryTypePriority.ebooks),
                ),
                SortOption(
                  icon: Icons.collections_outlined,
                  label: 'Manga first',
                  selected: typePriority == LibraryTypePriority.manga,
                  onTap: () => onTypePriorityChanged(LibraryTypePriority.manga),
                ),
                SortOption(
                  icon: Icons.auto_stories_outlined,
                  label: 'Novels first',
                  selected: typePriority == LibraryTypePriority.novels,
                  onTap: () =>
                      onTypePriorityChanged(LibraryTypePriority.novels),
                ),
              ],
            ],
            // Clearance inside the scroll view: the last option must be able
            // to scroll above the system gesture bar, or taps go to the OS.
            SizedBox(height: bottomClearance),
          ],
        ),
      ),
    );
  }
}

class FilterOption extends StatelessWidget {
  final IconData icon;
  final String label;
  final LibraryFilterMode mode;
  final VoidCallback onTap;

  const FilterOption({
    super.key,
    required this.icon,
    required this.label,
    required this.mode,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      button: true,
      label: '$label filter',
      value: switch (mode) {
        LibraryFilterMode.none => 'not applied',
        LibraryFilterMode.include => 'included',
        LibraryFilterMode.exclude => 'excluded',
      },
      child: AnimatedPress(
        onTap: onTap,
        child: SizedBox(
          height: 50,
          child: Row(
            children: [
              Icon(icon, size: 21, color: c.textSecondary),
              const SizedBox(width: 14),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TriStateGlyph(mode: mode),
            ],
          ),
        ),
      ),
    );
  }
}

class SortOption extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const SortOption({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AnimatedPress(
      onTap: onTap,
      child: SizedBox(
        height: 50,
        child: Row(
          children: [
            Icon(icon, size: 21, color: c.textSecondary),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  color: c.textPrimary,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: selected ? c.accent : c.border,
                  width: selected ? 6 : 1.5,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class TriStateGlyph extends StatelessWidget {
  final LibraryFilterMode mode;

  const TriStateGlyph({super.key, required this.mode});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final (color, glyph) = switch (mode) {
      LibraryFilterMode.none => (c.textTertiary, null),
      LibraryFilterMode.include => (c.accent, Icons.check_rounded),
      LibraryFilterMode.exclude => (
        const Color(0xFFC44C4C),
        Icons.close_rounded,
      ),
    };
    return AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      width: 24,
      height: 24,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: mode == LibraryFilterMode.none ? Colors.transparent : color,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color, width: 1.5),
      ),
      child: glyph == null ? null : Icon(glyph, size: 17, color: c.onAccent),
    );
  }
}

/// Open the filter sheet for a library section.
///
/// The sheet owns its search field; the text itself lives in
/// [libraryQueryProvider], so no screen needs to keep a controller.
Future<void> showLibraryFilterSheet(
  BuildContext context,
  WidgetRef ref, {
  required LibrarySection section,
  required bool simple,
}) async {
  final provider = ref.read(libraryProvider);
  final query = ref.read(libraryQueryProvider);
  final mangaSection = !simple && section == LibrarySection.manga;
  final filters = Map<LibraryFilterType, LibraryFilterMode>.from(query.filters);
  var selectedSort = query.sort;
  var selectedTypePriority = provider.typePriority;
  var showSourcePills = provider.showSourcePills;
  var selectedCategoryId = query.categoryId;
  var page = 0;
  final categories = provider.categories;
  final queryCtrl = TextEditingController(
    text: mangaSection ? query.mangaQuery : query.bookQuery,
  );
  try {
    // Half-height sheet. Sort and type order live on their own page so their
    // rows never sit under the system gesture bar at the bottom edge.
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      isDismissible: true,
      enableDrag: true,
      useSafeArea: true,
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.62,
      ),
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheetState) => LibraryFilterSheet(
          filters: filters,
          sort: selectedSort,
          typePriority: selectedTypePriority,
          showTypePriority: simple,
          showSourcePills: showSourcePills,
          queryController: queryCtrl,
          queryHint: simple
              ? 'Filter library'
              : switch (section) {
                  LibrarySection.books => 'Filter books',
                  LibrarySection.novels => 'Filter novels',
                  LibrarySection.manga => 'Filter manga',
                },
          categories: simple || mangaSection ? categories : const [],
          selectedCategoryId: selectedCategoryId,
          page: page,
          onPageChanged: (value) => setSheetState(() => page = value),
          onCategoryChanged: (id) {
            setSheetState(() => selectedCategoryId = id);
            ref.read(libraryQueryProvider.notifier).setCategory(id);
          },
          onQueryChanged: (value) {
            final notifier = ref.read(libraryQueryProvider.notifier);
            if (mangaSection) {
              notifier.setMangaQuery(value);
            } else {
              notifier.setBookQuery(value);
            }
          },
          onFilterChanged: (filter) {
            ref.read(libraryQueryProvider.notifier).toggleFilter(filter);
            final next = ref.read(libraryQueryProvider).filters;
            setSheetState(() {
              filters
                ..clear()
                ..addAll(next);
            });
          },
          onSortChanged: (sort) {
            setSheetState(() => selectedSort = sort);
            ref.read(libraryQueryProvider.notifier).setSort(sort);
          },
          onTypePriorityChanged: (priority) {
            setSheetState(() => selectedTypePriority = priority);
            ref.read(libraryProvider.notifier).setTypePriority(priority);
          },
          onShowSourcePillsChanged: (value) {
            setSheetState(() => showSourcePills = value);
            ref.read(libraryProvider.notifier).setShowSourcePills(value);
          },
        ),
      ),
    );
  } finally {
    queryCtrl.dispose();
  }
}
