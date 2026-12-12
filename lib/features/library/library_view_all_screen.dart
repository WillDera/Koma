import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/models/manga.dart';
import '../../core/providers.dart';
import '../../core/services/metadata_enrichment_service.dart';
import '../../router/router.dart';
import '../../theme/app_theme.dart';
import '../../widgets/media_rail.dart';
import '../../widgets/screen_chrome.dart';
import '../../widgets/toast.dart';
import '../../widgets/icon_button_round.dart';
import 'library_covers.dart';
import 'library_filter_sheet.dart';
import 'library_open.dart';
import 'library_provider.dart';
import 'library_query.dart';
import 'library_section.dart';
import 'library_selection.dart';
import 'library_selection_actions.dart';
import 'library_selection_header.dart';
import 'library_shelves.dart';

/// Full grid for one library section.
///
/// Pushed inside the library tab branch, so the bottom nav stays and system
/// back pops it through go_router (no in-tab flag, no back interceptor).
class LibraryViewAllScreen extends ConsumerStatefulWidget {
  const LibraryViewAllScreen({super.key, required this.section});

  final LibrarySection section;

  @override
  ConsumerState<LibraryViewAllScreen> createState() =>
      _LibraryViewAllScreenState();
}

class _LibraryViewAllScreenState extends ConsumerState<LibraryViewAllScreen> {
  final ScrollController _scrollCtrl = ScrollController();
  final Map<int, String?> _mangaThumbnails = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadThumbnails());
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  LibrarySelectionActions get _actions =>
      LibrarySelectionActions(ref: ref, context: context);

  Future<void> _loadThumbnails() async {
    try {
      final paths = await loadMangaThumbnails(ref.read(libraryProvider).mangas);
      if (!mounted) return;
      setState(
        () => _mangaThumbnails
          ..clear()
          ..addAll(paths),
      );
    } catch (_) {
      // ignore thumbnail loading failures
    }
  }

  Future<void> _refresh() async {
    final notifier = ref.read(libraryProvider.notifier);
    await notifier.loadBooks();
    await ref
        .read(libraryUpdateProvider.notifier)
        .checkForNewChapters(applyRestrictions: false);
    await refreshLibraryContinue(ref);
    await _loadThumbnails();
    final error = ref.read(libraryProvider).error;
    if (error != null && mounted) {
      StashToast.show(
        context,
        message: 'Update check failed: $error',
        icon: Icons.error_outline,
      );
    }
  }

  void _openBook(int bookId) => openLibraryBook(ref, context, bookId);

  void _openManga(Manga manga) => openLibraryManga(ref, context, manga);

  String get _title => switch (widget.section) {
    LibrarySection.books => 'Books',
    LibrarySection.novels => 'Novels',
    LibrarySection.manga => 'Manga/Comics',
  };

  Widget _selectionHeader(LibraryState provider, LibrarySelection selection) {
    final section = widget.section;
    final actions = _actions;
    final showExport = section == LibrarySection.books && selection.hasBooks;
    final showMerge =
        section == LibrarySection.manga &&
        selection.hasManga &&
        actions.selectedMangaPair() != null;
    return LibrarySelectionHeader(
      count: selection.count,
      onSelectAll: () => actions.selectAll(
        books: section == LibrarySection.books,
        mangas: section == LibrarySection.manga,
        novels: section == LibrarySection.novels,
      ),
      onCancel: ref.read(librarySelectionProvider.notifier).clear,
      actions: [
        SelectionAction(
          icon: Icons.layers_outlined,
          label: 'Create group',
          onSelected: selection.count >= 2 ? actions.createGroup : null,
        ),
        SelectionAction(
          icon: Icons.playlist_add_outlined,
          label: 'Add to group',
          onSelected: selection.count > 0 && provider.groups.isNotEmpty
              ? () => actions.addToGroup(provider)
              : null,
        ),
        SelectionAction(
          icon: Icons.merge_type_rounded,
          label: 'Merge duplicates',
          onSelected: showMerge ? actions.mergeManga : null,
        ),
        SelectionAction(
          icon: Icons.folder_copy_outlined,
          label: 'Export ebooks',
          onSelected: showExport ? () => actions.exportEbooks(provider) : null,
        ),
        SelectionAction(
          icon: Icons.delete_outline,
          label: 'Delete',
          destructive: true,
          onSelected: () async {
            await actions.confirmDelete();
            await refreshLibraryContinue(ref);
          },
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final provider = ref.watch(libraryProvider);
    final visible = ref.watch(libraryVisibleProvider);
    final selection = ref.watch(librarySelectionProvider);
    final count = switch (widget.section) {
      LibrarySection.books => visible.books.length,
      LibrarySection.novels => visible.novels.length,
      LibrarySection.manga => visible.mangas.length,
    };
    return ScreenBackdrop(
      child: SafeArea(
        bottom: false,
        child: RefreshIndicator(
          color: context.colors.accent,
          backgroundColor: context.colors.surface,
          onRefresh: _refresh,
          child: CustomScrollView(
            controller: _scrollCtrl,
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              SliverToBoxAdapter(
                child: MediaRailViewAllBar(
                  title: _title,
                  countLabel: '$count titles',
                  onBack: () => context.pop(),
                  trailing: IconButtonRound(
                    icon: Icons.tune_rounded,
                    size: 40,
                    variant: IconButtonVariant.plain,
                    tooltip: 'Filter and sort',
                    onPressed: () => showLibraryFilterSheet(
                      context,
                      ref,
                      section: widget.section,
                      simple: false,
                    ),
                  ),
                ),
              ),
              if (selection.mode)
                SliverPersistentHeader(
                  pinned: true,
                  delegate: LibraryPinnedSelectionHeaderDelegate(
                    background: context.colors.bg,
                    border: context.colors.border,
                    child: _selectionHeader(provider, selection),
                  ),
                ),
              if (widget.section == LibrarySection.books)
                LibraryBookShelf(
                  key: const ValueKey('books-shelf'),
                  books: visible.books,
                  groups: const [],
                  provider: provider,
                  selection: selection,
                  onToggleSelection: _actions.toggle,
                  mangaThumbnails: _mangaThumbnails,
                  showSourcePills: provider.showCardChrome,
                  enrichingBookId: ref
                      .watch(metadataEnrichmentProvider)
                      .activeBookId,
                  onOpen: _openBook,
                  onBookLongPress: _actions.showBookActions,
                  onOpenGroup: (_) {},
                )
              else if (widget.section == LibrarySection.novels)
                LibraryMangaShelf(
                  key: const ValueKey('novels-shelf'),
                  mangas: visible.novels,
                  groups: const [],
                  provider: provider,
                  selection: selection,
                  onToggleSelection: _actions.toggle,
                  extensionNames: provider.extensionNames,
                  mangaThumbnails: _mangaThumbnails,
                  showSourcePills: provider.showCardChrome,
                  formatBadge: 'Novel',
                  emptyTitle: 'No novels found',
                  emptySubtitle: 'Try another title, author, source, or tag.',
                  onOpen: _openManga,
                  onOpenGroup: (_) {},
                )
              else ...[
                if (ref
                    .watch(libraryQueryProvider)
                    .mangaQuery
                    .trim()
                    .isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                      child: ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          Icons.travel_explore,
                          color: context.colors.accent,
                        ),
                        title: Text(
                          'Search globally for “${ref.watch(libraryQueryProvider).mangaQuery.trim()}”',
                          style: TextStyle(
                            color: context.colors.textPrimary,
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        trailing: Icon(
                          Icons.chevron_right,
                          color: context.colors.textTertiary,
                        ),
                        onTap: () => context.pushNamed(
                          Routes.globalSearch,
                          extra: ref
                              .read(libraryQueryProvider)
                              .mangaQuery
                              .trim(),
                        ),
                      ),
                    ),
                  ),
                LibraryMangaShelf(
                  key: const ValueKey('manga-shelf'),
                  mangas: visible.mangas,
                  groups: const [],
                  provider: provider,
                  selection: selection,
                  onToggleSelection: _actions.toggle,
                  extensionNames: provider.extensionNames,
                  mangaThumbnails: _mangaThumbnails,
                  showSourcePills: provider.showCardChrome,
                  onOpen: _openManga,
                  onOpenGroup: (_) {},
                ),
              ],
              const SliverToBoxAdapter(child: SizedBox(height: 100)),
            ],
          ),
        ),
      ),
    );
  }
}
