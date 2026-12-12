import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../core/services/app_storage.dart';

import '../../app.dart' show routeObserver;
import '../../core/models/book.dart';
import '../../core/models/chapter.dart';
import '../../core/models/library_group.dart';
import '../../core/models/manga.dart';
import '../../core/providers.dart';
import '../../core/services/cache_service.dart';
import '../../core/services/ebook_media_store.dart';
import '../../core/services/ebook_service.dart';
import '../../core/services/koma_package_store.dart';
import '../../core/services/local_cbz_prefs.dart';
import '../../core/services/local_cbz_scanner.dart';
import '../../core/services/local_source_watcher.dart';
import '../../core/services/continue_widget_service.dart';
import '../../core/services/merge_manga_use_case.dart';
import '../../core/services/metadata_enrichment_service.dart';
import '../../core/services/android_storage_access.dart';
import '../../core/services/user_profile.dart';
import '../../widgets/toast.dart';
import '../../core/services/web_scraper_service.dart';
import '../../core/utils/image_cache.dart';
import '../../core/utils/image_headers.dart';
import '../../router/book_navigation.dart';
import '../../router/router.dart';
import '../../router/shell.dart';
import '../../theme/app_icons.dart';
import '../../theme/app_theme.dart';
import '../../widgets/dialog_sheet.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/icon_button_round.dart';
import '../../widgets/import_sheet.dart';
import '../../widgets/library_group_stack_card.dart';
import '../../widgets/library_header.dart';
import '../../widgets/library_layout_sheet.dart';
import '../../widgets/loading_skeleton.dart';
import '../../widgets/media_rail.dart';
import '../../widgets/one_hand_spacer.dart';
import '../../widgets/premium_button.dart';
import '../../widgets/screen_chrome.dart';
import '../../core/recommendations/library_hub_providers.dart';
import 'ebook_export_flow.dart';
import 'hidden_library_screen.dart';
import 'library_group_modal.dart';
import 'library_nav_satellite.dart';
import 'library_provider.dart';
import 'library_filter_sheet.dart';
import 'library_query.dart';
import 'library_rails.dart';
import 'library_section.dart';
import 'library_shelves.dart';

class LibraryScreen extends ConsumerStatefulWidget {
  const LibraryScreen({super.key});

  @override
  ConsumerState<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends ConsumerState<LibraryScreen> with RouteAware {
  final ScrollController _scrollCtrl = ScrollController();
  final TextEditingController _bookSearchCtrl = TextEditingController();
  final TextEditingController _mangaSearchCtrl = TextEditingController();
  bool _importingFile = false;

  /// `null` = home rails; otherwise full grid for that section.
  LibrarySection? _viewAllSection;

  /// Sort, filters and search text live in [libraryQueryProvider] so a query
  /// change filters the shelves once, not on every screen rebuild.
  LibraryQuery get _query => ref.read(libraryQueryProvider);
  LibrarySortType get _sort => _query.sort;
  Map<LibraryFilterType, LibraryFilterMode> get _filters => _query.filters;
  int? get _selectedCategoryId => _query.categoryId;
  final Map<int, String?> _mangaThumbnails = {};
  final LocalSourceWatcher _localWatcher = LocalSourceWatcher();
  bool _localScanBusy = false;

  LibrarySection get _section => _viewAllSection ?? LibrarySection.books;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(libraryProvider.notifier).loadBooks();
      _loadThumbnails();
      _loadContinue();
      _startLocalWatcher();
      _syncNavSatellite(ref.read(libraryProvider));
    });
    // In-app notification when an auto poll discovers new chapters. Cleared
    // by checkForNewChapters' loadBooks rebuild; a system notification is
    // deferred to the infra task (workmanager + flutter_local_notifications).
    ref.listenManual(libraryUpdateResultProvider, (prev, next) {
      if (next == null || next.totalNew == 0) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        StashToast.show(
          context,
          message:
              '${next.totalNew} new chapter${next.totalNew == 1 ? '' : 's'} in ${next.updatedNames.length} manga',
          icon: Icons.auto_awesome,
          duration: const Duration(seconds: 3),
        );
      });
    });
    ref.listenManual(historyRevisionProvider, (prev, next) {
      _loadContinue();
    });
    ref.listenManual(libraryProvider, (prev, next) {
      _syncNavSatellite(next);
    });
  }

  Future<void> _loadContinue() async {
    try {
      final repos = ref.read(repositoriesProvider);
      unawaited(ContinueWidgetService.updateFromRepos(repos));
      ref.invalidate(libraryHubContinueProvider);
      ref.invalidate(libraryHubRankedProvider);
    } catch (_) {
      // Continue / hub refresh is best-effort.
    }
  }

  Future<void> _startLocalWatcher() async {
    final path = await LocalCbzPrefs.folderPath();
    if (!mounted) return;
    if (path == null || path.isEmpty) {
      _localWatcher.stop();
      return;
    }
    _localWatcher.start(
      mangaPath: path,
      onChanged: () => unawaited(_onLocalFolderChanged()),
    );
  }

  Future<void> _onLocalFolderChanged() async {
    if (_localScanBusy || !mounted) return;
    _localScanBusy = true;
    try {
      final path = await LocalCbzPrefs.folderPath();
      if (path == null || path.isEmpty) return;
      await LocalCbzScanner(ref.read(repositoriesProvider)).scanFolder(path);
      if (!mounted) return;
      await ref.read(libraryProvider.notifier).loadBooks();
    } catch (_) {
      // Quiet rescan — failures are non-fatal.
    } finally {
      _localScanBusy = false;
    }
  }

  Future<void> _loadThumbnails() async {
    try {
      final appDir = await AppStorage.documents();
      final thumbDir = Directory('${appDir.path}/thumbnails');
      if (!await thumbDir.exists()) return;
      final provider = ref.read(libraryProvider);
      final paths = <int, String?>{};
      for (final manga in provider.mangas) {
        if (manga.imageUrl != null && manga.imageUrl!.isNotEmpty) {
          final hash = sha256.convert(utf8.encode(manga.imageUrl!)).toString();
          final path = '${thumbDir.path}/$hash.jpg';
          paths[manga.id] = File(path).existsSync() ? path : null;
        }
      }
      if (mounted) setState(() => _mangaThumbnails.addAll(paths));
    } catch (_) {
      // ignore thumbnail loading failures
    }
  }

  @override
  void dispose() {
    _localWatcher.stop();
    // Provider may already be disposed if the whole tree is tearing down.
    try {
      ref.read(libraryNavSatelliteProvider.notifier).clear();
    } catch (_) {}
    try {
      ref.read(shellBackInterceptorProvider.notifier).set(false);
    } catch (_) {}
    _scrollCtrl.dispose();
    _bookSearchCtrl.dispose();
    _mangaSearchCtrl.dispose();
    routeObserver.unsubscribe(this);
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    routeObserver.subscribe(this, ModalRoute.of(context)!);
  }

  @override
  void didPopNext() {
    // A pushed route (e.g. reader) was popped and we're visible again. Reload
    // only when that route changed library data: the reader marks the library
    // stale on a progress save, so a plain back-out costs nothing.
    final notifier = ref.read(libraryProvider.notifier);
    if (!notifier.consumeStale()) return;
    notifier.loadBooks();
    _loadContinue();
  }

  void _onSatelliteAdd() => _showImportOptions(context);

  void _onSatelliteHide() {
    _hideSelected(context, ref.read(libraryProvider));
  }

  void _syncNavSatellite(LibraryState provider) {
    final showActions =
        !provider.loading &&
        (provider.books.isNotEmpty || provider.mangas.isNotEmpty);
    final showHide =
        showActions &&
        provider.selectionMode &&
        provider.selectedIds.isNotEmpty;
    ref
        .read(libraryNavSatelliteProvider.notifier)
        .configure(
          onAdd: showActions ? _onSatelliteAdd : null,
          onHideSelected: showHide ? _onSatelliteHide : null,
        );
  }

  @override
  Widget build(BuildContext context) {
    final provider = ref.watch(libraryProvider);
    // Simple mode has no view-all shelves — force home and skip back intercept.
    if (provider.isSimpleDisplay && _viewAllSection != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _viewAllSection != null) _backToRails();
      });
    }
    // View-all is in-tab UI (not a route). MainShell allows Library root to
    // exit the app — claim the shell interceptor so back returns to rails.
    final interceptBack = !provider.isSimpleDisplay && _viewAllSection != null;
    final claimed = ref.read(shellBackInterceptorProvider);
    if (claimed != interceptBack) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.read(shellBackInterceptorProvider.notifier).set(interceptBack);
      });
    }
    return PopScope(
      canPop: !interceptBack,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_viewAllSection != null) _backToRails();
      },
      child: ScreenBackdrop(
        child: Stack(
          children: [
            SafeArea(bottom: false, child: _body(context, provider)),
            if (_importingFile)
              Positioned.fill(
                child: AbsorbPointer(
                  child: ColoredBox(
                    color: Colors.black38,
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 20,
                          vertical: 18,
                        ),
                        decoration: BoxDecoration(
                          color: context.colors.surface,
                          borderRadius: BorderRadius.circular(18),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            CircularProgressIndicator(
                              color: context.colors.accent,
                            ),
                            const SizedBox(height: 14),
                            Text(
                              'Preparing MOBI...',
                              style: TextStyle(
                                color: context.colors.textPrimary,
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  // ── Body dispatcher ─────────────────────────────────────────────────

  Widget _body(BuildContext context, LibraryState provider) {
    if (provider.loading && provider.books.isEmpty && provider.mangas.isEmpty) {
      return _loading(context, provider.gridColumns);
    }
    if (provider.error != null) return _error(context, provider);
    if (provider.books.isEmpty && provider.mangas.isEmpty) {
      return _empty(context);
    }
    return _combined(context, provider);
  }

  // ── States ──────────────────────────────────────────────────────────

  Widget _loading(BuildContext context, int gridColumns) {
    return CustomScrollView(
      slivers: [
        const SliverToBoxAdapter(child: OneHandSpacer()),
        const SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.fromLTRB(20, 8, 20, 0),
            child: Skeleton(height: 18, width: 120),
          ),
        ),
        const SliverToBoxAdapter(child: SizedBox(height: 16)),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          sliver: SliverGrid(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: gridColumns,
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: 0.58,
            ),
            delegate: SliverChildBuilderDelegate(
              (_, _) => LayoutBuilder(
                builder: (context, constraints) {
                  // Cover + 8 gap + 12 title skeleton must fit the cell height.
                  final coverH = (constraints.maxHeight - 20).clamp(
                    48.0,
                    200.0,
                  );
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Skeleton(
                        height: coverH,
                        borderRadius: const BorderRadius.all(
                          Radius.circular(14),
                        ),
                      ),
                      const SizedBox(height: 8),
                      const Skeleton(height: 12, width: 100),
                    ],
                  );
                },
              ),
              childCount: 6,
            ),
          ),
        ),
      ],
    );
  }

  Widget _error(BuildContext context, LibraryState provider) {
    return Column(
      children: [
        _header(context, provider),
        Expanded(
          child: EmptyState(
            icon: AppIcons.alert,
            title: 'Something went wrong',
            subtitle: provider.error!,
            primaryActionLabel: 'Try again',
            primaryActionIcon: AppIcons.refresh,
            onPrimaryAction: () =>
                ref.read(libraryProvider.notifier).loadBooks(),
          ),
        ),
      ],
    );
  }

  Widget _empty(BuildContext context) {
    return Column(
      children: [
        _header(context, ref.read(libraryProvider)),
        Expanded(
          child: EmptyState(
            icon: AppIcons.bookOpen,
            emoji: '📚',
            title: 'You have not added a title',
            subtitle:
                'Add an extension repository to browse manga, or import an ebook to start reading.',
            primaryActionLabel: 'Browse Extensions',
            onPrimaryAction: () => context.pushNamed(Routes.extensions),
            secondaryActionLabel: 'Import ebook',
            onSecondaryAction: () => _showImportOptions(context),
            pillPrimary: true,
          ),
        ),
      ],
    );
  }

  // ── Normal content (scrolling includes spacer → header → rails/grid) ──

  void _openViewAll(LibrarySection section) {
    setState(() => _viewAllSection = section);
    ref.read(shellBackInterceptorProvider.notifier).set(true);
  }

  void _backToRails() {
    setState(() => _viewAllSection = null);
    ref.read(shellBackInterceptorProvider.notifier).set(false);
  }

  Widget _combined(BuildContext context, LibraryState provider) {
    // Simple mode: one vertical list of every title — no rails, no view-all.
    if (provider.isSimpleDisplay) return _simpleBody(context, provider);
    final viewingAll = _viewAllSection != null;
    final visible = ref.watch(libraryVisibleProvider);
    return RefreshIndicator(
      color: context.colors.accent,
      backgroundColor: context.colors.surface,
      onRefresh: () async {
        await _scanLocalCbzQuietly();
        await ref.read(libraryProvider.notifier).loadBooks();
        await _loadContinue();
        await _loadThumbnails();
      },
      child: CustomScrollView(
        controller: _scrollCtrl,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          const SliverToBoxAdapter(child: OneHandSpacer()),
          if (viewingAll && provider.selectionMode)
            SliverPersistentHeader(
              pinned: true,
              delegate: _PinnedSelectionHeaderDelegate(
                background: context.colors.bg,
                border: context.colors.border,
                child: _header(context, provider),
              ),
            )
          else
            SliverToBoxAdapter(child: _header(context, provider)),
          if (!viewingAll)
            // Isolated Consumer: hub / enrichment / groupDisplay ticks rebuild
            // only this sliver, not the whole library screen mid-scroll.
            SliverToBoxAdapter(
              child: LibraryRailsSection(
                provider: provider,
                books: visible.books,
                novels: visible.novels,
                mangas: visible.mangas,
                groups: visible.groups,
                mangaThumbnails: _mangaThumbnails,
                bookCover: _bookCoverProvider,
                mangaCover: _mangaCoverProvider,
                groupCovers: (g) => _groupCovers(g, provider),
                onViewAll: _openViewAll,
                onOpenBook: _openBook,
                onOpenManga: _openManga,
                onOpenGroup: _openGroup,
              ),
            )
          else ...[
            SliverToBoxAdapter(
              child: MediaRailViewAllBar(
                title: switch (_viewAllSection) {
                  LibrarySection.books => 'Books',
                  LibrarySection.novels => 'Novels',
                  LibrarySection.manga => 'Manga/Comics',
                  null => 'Library',
                },
                countLabel: switch (_viewAllSection) {
                  LibrarySection.books => '${visible.books.length} titles',
                  LibrarySection.novels => '${visible.novels.length} titles',
                  LibrarySection.manga => '${visible.mangas.length} titles',
                  null => '',
                },
                onBack: _backToRails,
              ),
            ),
            if (_viewAllSection == LibrarySection.books)
              LibraryBookShelf(
                key: const ValueKey('books-shelf'),
                books: visible.books,
                groups: const [],
                provider: provider,
                notifier: ref.read(libraryProvider.notifier),
                mangaThumbnails: _mangaThumbnails,
                showSourcePills: provider.showCardChrome,
                enrichingBookId: ref
                    .watch(metadataEnrichmentProvider)
                    .activeBookId,
                onOpen: (id) => _openBook(context, id),
                onBookLongPress: _showBookActions,
                onOpenGroup: (g) => _openGroup(context, g),
                emptyWhenNoNovels: true,
              )
            else if (_viewAllSection == LibrarySection.novels)
              LibraryMangaShelf(
                key: const ValueKey('novels-shelf'),
                mangas: visible.novels,
                groups: const [],
                provider: provider,
                notifier: ref.read(libraryProvider.notifier),
                extensionNames: provider.extensionNames,
                mangaThumbnails: _mangaThumbnails,
                showSourcePills: provider.showCardChrome,
                formatBadge: 'Novel',
                emptyTitle: 'No novels found',
                emptySubtitle: 'Try another title, author, source, or tag.',
                onOpen: (manga) => _openManga(context, manga),
                onOpenGroup: (g) => _openGroup(context, g),
              )
            else ...[
              if (_mangaSearchCtrl.text.trim().isNotEmpty)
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
                        'Search globally for “${_mangaSearchCtrl.text.trim()}”',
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
                        extra: _mangaSearchCtrl.text.trim(),
                      ),
                    ),
                  ),
                ),
              LibraryMangaShelf(
                key: const ValueKey('manga-shelf'),
                mangas: visible.mangas,
                groups: const [],
                provider: provider,
                notifier: ref.read(libraryProvider.notifier),
                extensionNames: provider.extensionNames,
                mangaThumbnails: _mangaThumbnails,
                showSourcePills: provider.showCardChrome,
                onOpen: (manga) => _openManga(context, manga),
                onOpenGroup: (g) => _openGroup(context, g),
              ),
            ],
          ],
          const SliverToBoxAdapter(child: SizedBox(height: 100)),
        ],
      ),
    );
  }

  /// Simple mode: every title in one vertical grid/list (no rails/groups).
  Widget _simpleBody(BuildContext context, LibraryState provider) {
    final items = ref.watch(libraryVisibleProvider).simpleItems;
    return RefreshIndicator(
      color: context.colors.accent,
      backgroundColor: context.colors.surface,
      onRefresh: () async {
        await _scanLocalCbzQuietly();
        await ref.read(libraryProvider.notifier).loadBooks();
        await _loadContinue();
        await _loadThumbnails();
      },
      child: CustomScrollView(
        controller: _scrollCtrl,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          const SliverToBoxAdapter(child: OneHandSpacer()),
          if (provider.selectionMode)
            SliverPersistentHeader(
              pinned: true,
              delegate: _PinnedSelectionHeaderDelegate(
                background: context.colors.bg,
                border: context.colors.border,
                child: _header(context, provider),
              ),
            )
          else
            SliverToBoxAdapter(child: _header(context, provider)),
          if (items.isEmpty)
            const SliverToBoxAdapter(
              child: SizedBox(
                height: 280,
                child: EmptyState(
                  icon: AppIcons.search,
                  emoji: '🔎',
                  title: 'No titles found',
                  subtitle: 'Try another title, author, source, or tag.',
                ),
              ),
            )
          else
            SimpleLibraryShelf(
              items: items,
              provider: provider,
              notifier: ref.read(libraryProvider.notifier),
              mangaThumbnails: _mangaThumbnails,
              bookCover: _bookCoverProvider,
              mangaCover: _mangaCoverProvider,
              enrichingBookId: ref
                  .watch(metadataEnrichmentProvider)
                  .activeBookId,
              onOpenBook: _openBook,
              onOpenManga: _openManga,
              onBookLongPress: _showBookActions,
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 100)),
        ],
      ),
    );
  }

  ImageProvider? _bookCoverProvider(Book book) {
    final path = book.coverPath;
    if (path != null && path.isNotEmpty && File(path).existsSync()) {
      return ResizeImage(FileImage(File(path)), width: kMangaCoverDecodeWidth);
    }
    return null;
  }

  ImageProvider? _mangaCoverProvider(Manga manga) {
    final headers = ref.read(sourceImageHeadersProvider(manga.sourceId)).value;
    return mangaCoverProvider(
      manga,
      localThumbPath: _mangaThumbnails[manga.id],
      headers: headers,
    );
  }

  List<GroupCoverSlot> _groupCovers(LibraryGroupInfo g, LibraryState provider) {
    final booksById = {for (final b in provider.books) b.id: b};
    final mangasById = {for (final m in provider.mangas) m.id: m};
    final slots = <GroupCoverSlot>[];
    for (final m in g.orderedMembers.take(3)) {
      if (m.isBook) {
        final book = booksById[m.itemId];
        if (book == null) continue;
        final ext = book.fileExtension.trim();
        slots.add(
          GroupCoverSlot(
            title: book.title,
            memberKey: m.memberKey,
            readingOrder: m.readingOrder,
            image: _bookCoverProvider(book),
            badge: ext.isNotEmpty ? ext.toUpperCase() : null,
          ),
        );
      } else {
        final manga = mangasById[m.itemId];
        if (manga == null) continue;
        slots.add(
          GroupCoverSlot(
            title: manga.name,
            memberKey: m.memberKey,
            readingOrder: m.readingOrder,
            image: _mangaCoverProvider(manga),
            badge: provider.isNovelManga(manga)
                ? 'Novel'
                : (provider.extensionNames[manga.sourceId] ?? manga.sourceId),
          ),
        );
      }
    }
    return slots;
  }

  // ── Header ──────────────────────────────────────────────────────────

  Widget _header(BuildContext context, LibraryState provider) {
    final c = context.colors;
    if (provider.selectionMode) {
      final hasBooks = provider.selectedIds.any((k) => k.startsWith('b:'));
      final hasManga = provider.selectedIds.any((k) => k.startsWith('m:'));
      final inMangaOnly = _viewAllSection == LibrarySection.manga;
      final inBooksOnly = _viewAllSection == LibrarySection.books;
      final inNovelsOnly = _viewAllSection == LibrarySection.novels;
      final showExport = hasBooks && !inMangaOnly && !inNovelsOnly;
      final showMerge =
          hasManga &&
          !inBooksOnly &&
          !inNovelsOnly &&
          _selectedMangaPair(provider) != null;
      final showGroup = provider.selectedIds.length >= 2;
      final showAddToGroup =
          provider.selectedIds.isNotEmpty && provider.groups.isNotEmpty;
      return LibraryHeader(
        title: '${provider.selectedIds.length} selected',
        actions: [
          if (showGroup)
            IconButtonRound(
              icon: Icons.layers_outlined,
              size: 38,
              variant: IconButtonVariant.tonal,
              iconColor: c.accent,
              tooltip: 'Create group',
              onPressed: () => _createGroupFromSelection(context),
            ),
          if (showAddToGroup)
            IconButtonRound(
              icon: Icons.playlist_add_outlined,
              size: 38,
              variant: IconButtonVariant.tonal,
              iconColor: c.accent,
              tooltip: 'Add to group',
              onPressed: () => _addSelectionToGroup(context, provider),
            ),
          if (showMerge)
            IconButtonRound(
              icon: Icons.merge_type_rounded,
              size: 38,
              variant: IconButtonVariant.tonal,
              iconColor: c.accent,
              tooltip: 'Merge duplicates',
              onPressed: () => _mergeSelectedManga(context, provider),
            ),
          IconButtonRound(
            icon: Icons.select_all_rounded,
            size: 38,
            variant: IconButtonVariant.tonal,
            iconColor: c.textSecondary,
            tooltip: 'Select all',
            onPressed: () => _selectAllInView(provider),
          ),
          if (showExport)
            IconButtonRound(
              icon: Icons.folder_copy_outlined,
              size: 38,
              variant: IconButtonVariant.tonal,
              iconColor: c.accent,
              tooltip: 'Export ebooks',
              onPressed: () => _exportSelectedEbooks(context, provider),
            ),
          IconButtonRound(
            icon: Icons.delete_outline,
            size: 38,
            variant: IconButtonVariant.tonal,
            iconColor: const Color(0xFFC44C4C),
            tooltip: 'Delete',
            onPressed: () => _confirmDelete(context, provider),
          ),
          IconButtonRound(
            icon: Icons.close,
            size: 38,
            variant: IconButtonVariant.tonal,
            tooltip: 'Cancel',
            onPressed: ref.read(libraryProvider.notifier).clearSelection,
          ),
        ],
      );
    }
    return LibraryHeader(
      title: ref.watch(userProfileProvider).libraryTitle,
      subtitle: _viewAllSection == null
          ? _libraryHomeSubtitle(provider)
          : switch (_viewAllSection!) {
              LibrarySection.books => _booksSectionSubtitle(provider),
              LibrarySection.novels => _novelsSectionSubtitle(provider),
              LibrarySection.manga =>
                '${provider.comicMangas.length} manga/comics',
            },
      titleFontSize: 28,
      titleFontWeight: FontWeight.w600,
      onTitleLongPress: () => openHiddenLibrary(context, ref),
      actions: [
        IconButtonRound(
          iconData: AppIcons.search,
          size: 44,
          variant: IconButtonVariant.plain,
          tooltip: 'Search library',
          onPressed: () => context.pushNamed(Routes.search),
        ),
        IconButtonRound(
          iconData: AppIcons.grid,
          size: 44,
          variant: IconButtonVariant.plain,
          tooltip: 'Library layout',
          onPressed: _showLayoutSheet,
        ),
        Stack(
          clipBehavior: Clip.none,
          children: [
            IconButtonRound(
              icon: Icons.tune_rounded,
              size: 44,
              variant: IconButtonVariant.plain,
              tooltip: 'Filter and sort library',
              onPressed: _showFilterSheet,
            ),
            if (ref.watch(libraryQueryProvider).hasActiveFilter)
              Positioned(
                top: 8,
                right: 8,
                child: Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: c.accent,
                    shape: BoxShape.circle,
                    border: Border.all(color: c.bg, width: 1.5),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }

  // ── Layout sheet ────────────────────────────────────────────────────

  void _showLayoutSheet() {
    LibraryLayoutSheet.show(context);
  }

  // ── Filter / sort sheet ─────────────────────────────────────────────

  void _showFilterSheet() {
    final filters = Map<LibraryFilterType, LibraryFilterMode>.from(_filters);
    var selectedSort = _sort;
    var selectedTypePriority = ref.read(libraryProvider).typePriority;
    var showSourcePills = ref.read(libraryProvider).showSourcePills;
    var selectedCategoryId = _selectedCategoryId;
    final categories = ref.read(libraryProvider).categories;
    final simple = ref.read(libraryProvider).isSimpleDisplay;
    // Simple mode merges every type into one list — search all with one field.
    final queryCtrl =
        simple ||
            _section == LibrarySection.books ||
            _section == LibrarySection.novels
        ? _bookSearchCtrl
        : _mangaSearchCtrl;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) => LibraryFilterSheet(
          filters: filters,
          sort: selectedSort,
          typePriority: selectedTypePriority,
          showTypePriority: simple,
          showSourcePills: showSourcePills,
          queryController: queryCtrl,
          queryHint: simple
              ? 'Filter library'
              : switch (_section) {
                  LibrarySection.books => 'Filter books',
                  LibrarySection.novels => 'Filter novels',
                  LibrarySection.manga => 'Filter manga',
                },
          categories: simple || _section == LibrarySection.manga
              ? categories
              : const [],
          selectedCategoryId: selectedCategoryId,
          onCategoryChanged: (id) {
            setSheetState(() => selectedCategoryId = id);
            ref.read(libraryQueryProvider.notifier).setCategory(id);
          },
          onQueryChanged: (value) {
            final notifier = ref.read(libraryQueryProvider.notifier);
            if (queryCtrl == _mangaSearchCtrl) {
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
  }

  /// Select-all scoped to the visible shelf (books / novels / manga / home).
  void _selectAllInView(LibraryState provider) {
    final onManga = _viewAllSection == LibrarySection.manga;
    final onBooks = _viewAllSection == LibrarySection.books;
    final onNovels = _viewAllSection == LibrarySection.novels;
    final home = _viewAllSection == null;
    ref
        .read(libraryProvider.notifier)
        .selectAll(
          books: home || onBooks,
          mangas: home || onManga,
          novels: home || onNovels,
        );
  }

  Future<void> _createGroupFromSelection(BuildContext context) async {
    final c = context.colors;
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => CreateGroupNameDialog(colors: c),
    );
    if (name == null || name.isEmpty || !context.mounted) return;
    try {
      await ref.read(libraryProvider.notifier).createGroupFromSelection(name);
      if (!context.mounted) return;
      StashToast.show(
        context,
        message: 'Group “$name” created',
        icon: Icons.layers_outlined,
      );
    } catch (e) {
      if (!context.mounted) return;
      StashToast.show(context, message: '$e', icon: Icons.error_outline);
    }
  }

  Future<void> _addSelectionToGroup(
    BuildContext context,
    LibraryState provider,
  ) async {
    final groups = provider.groups;
    if (groups.isEmpty) return;
    final c = context.colors;
    final chosen = await showModalBottomSheet<LibraryGroupInfo>(
      context: context,
      backgroundColor: c.bgElevated,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                child: Text(
                  'Add to group',
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(ctx).height * 0.5,
                ),
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: groups.length,
                  itemBuilder: (ctx, i) {
                    final g = groups[i];
                    return ListTile(
                      leading: Icon(Icons.layers_outlined, color: c.accent),
                      title: Text(
                        g.name,
                        style: TextStyle(color: c.textPrimary),
                      ),
                      subtitle: Text(
                        '${g.members.length} titles',
                        style: TextStyle(color: c.textTertiary, fontSize: 12),
                      ),
                      onTap: () => Navigator.pop(ctx, g),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
    if (chosen == null || !context.mounted) return;
    try {
      await ref.read(libraryProvider.notifier).addSelectionToGroup(chosen.id);
      if (!context.mounted) return;
      StashToast.show(
        context,
        message: 'Added to “${chosen.name}”',
        icon: Icons.layers_outlined,
      );
    } catch (e) {
      if (!context.mounted) return;
      StashToast.show(context, message: '$e', icon: Icons.error_outline);
    }
  }

  /// Returns exactly two selected library manga, else null.
  (Manga, Manga)? _selectedMangaPair(LibraryState provider) {
    final ids = <int>[];
    for (final key in provider.selectedIds) {
      if (!key.startsWith('m:')) continue;
      final id = int.tryParse(key.substring(2));
      if (id != null) ids.add(id);
    }
    if (ids.length != 2) return null;
    Manga? a;
    Manga? b;
    for (final m in provider.mangas) {
      if (m.id == ids[0]) a = m;
      if (m.id == ids[1]) b = m;
    }
    if (a == null || b == null) return null;
    return (a, b);
  }

  Future<void> _mergeSelectedManga(
    BuildContext context,
    LibraryState provider,
  ) async {
    final pair = _selectedMangaPair(provider);
    if (pair == null) return;
    final keep = pair.$1;
    final absorb = pair.$2;
    final repos = ref.read(repositoriesProvider);
    final merge = MergeMangaUseCase(repos);
    final keepLabel = await merge.sourceLabel(keep);
    final absorbLabel = await merge.sourceLabel(absorb);
    if (!context.mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Merge duplicates?'),
        content: Text(
          'Keep "${keep.name}" and absorb "${absorb.name}" '
          '($absorbLabel). The duplicate leaves the library.\n\n'
          'Keeping source: $keepLabel',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Merge'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    try {
      await merge.invoke(keep: keep, absorb: absorb);
      if (!context.mounted) return;
      ref.read(libraryProvider.notifier).clearSelection();
      await ref.read(libraryProvider.notifier).loadBooks();
      if (!context.mounted) return;
      StashToast.show(
        context,
        message: 'Merged into "${keep.name}"',
        icon: Icons.merge_type_rounded,
      );
    } on MergeValidationException catch (e) {
      if (!context.mounted) return;
      StashToast.show(context, message: e.message, icon: Icons.error_outline);
    } catch (e) {
      if (!context.mounted) return;
      StashToast.show(context, message: '$e', icon: Icons.error_outline);
    }
  }

  void _openGroup(BuildContext context, LibraryGroupInfo group) {
    showLibraryGroupModal(
      context: context,
      ref: ref,
      group: group,
      mangaThumbnails: _mangaThumbnails,
      onOpenBook: (book) => _openBook(context, book.id),
      onOpenManga: (manga) => _openManga(context, manga),
    );
  }

  // ── Dialogs / import ────────────────────────────────────────────────

  Future<void> _exportSelectedEbooks(
    BuildContext context,
    LibraryState provider,
  ) async {
    final books = <Book>[];
    for (final key in provider.selectedIds) {
      if (!key.startsWith('b:')) continue;
      final id = int.tryParse(key.substring(2));
      if (id == null) continue;
      for (final book in provider.books) {
        if (book.id == id) {
          books.add(book);
          break;
        }
      }
    }
    final result = await exportEbooksToPickedFolder(context, books: books);
    if (result != null && result.exported > 0 && context.mounted) {
      ref.read(libraryProvider.notifier).clearSelection();
    }
  }

  void _confirmDelete(BuildContext context, LibraryState provider) async {
    final confirmed = await StashDialog.show<bool>(
      context,
      title: 'Remove titles?',
      content:
          'Delete ${provider.selectedIds.length} title${provider.selectedIds.length == 1 ? '' : 's'}?',
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(
            'Cancel',
            style: TextStyle(color: context.colors.textSecondary),
          ),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text(
            'Delete',
            style: TextStyle(color: Color(0xFFC44C4C)),
          ),
        ),
      ],
    );
    if (confirmed == true) {
      await ref.read(libraryProvider.notifier).deleteSelected();
      if (mounted) await _loadContinue();
    }
  }

  Future<void> _hideSelected(
    BuildContext context,
    LibraryState provider,
  ) async {
    final n = provider.selectedIds.length;
    if (n == 0) return;
    final count = await ref.read(libraryProvider.notifier).hideSelected();
    if (!mounted) return;
    await _loadContinue();
    if (!context.mounted) return;
    StashToast.show(
      context,
      message: count == 1
          ? '1 title hidden — long-press Library title to open'
          : '$count titles hidden — long-press Library title to open',
      icon: Icons.visibility_off_outlined,
    );
  }

  void _showImportOptions(BuildContext context) {
    ImportSheet.show(
      context,
      options: [
        ImportOption(
          icon: Icons.file_present_outlined,
          title: 'Import file',
          subtitle: 'EPUB, PDF, TXT, or Markdown',
          onTap: () => _importFile(context),
        ),
        ImportOption(
          icon: Icons.folder_zip_outlined,
          title: 'Import CBZ folder',
          subtitle: 'One series folder = one manga with chapters',
          onTap: () => _importCbzFolder(context),
        ),
        ImportOption(
          icon: Icons.link,
          title: 'Add URL',
          subtitle: 'Save a web article for offline',
          onTap: () => _showAddUrlDialog(context),
        ),
        ImportOption(
          icon: Icons.edit_note,
          title: 'New snippet',
          subtitle: 'Capture a thought or quote',
          onTap: () => _showAddNoteDialog(context),
        ),
      ],
    );
  }

  Future<void> _scanLocalCbzQuietly() async {
    final path = await LocalCbzPrefs.folderPath();
    if (path == null) return;
    try {
      await LocalCbzScanner(ref.read(repositoriesProvider)).scanFolder(path);
    } catch (_) {}
  }

  Future<void> _importCbzFolder(BuildContext context) async {
    try {
      if (AndroidStorageAccess.needsAllFilesAccess('/storage/emulated/0') &&
          !await AndroidStorageAccess.hasAllFilesAccess()) {
        await AndroidStorageAccess.requestAllFilesAccess();
        if (!context.mounted) return;
        StashToast.show(
          context,
          message: 'Grant All files access, then try again',
          icon: Icons.info_outline,
        );
        return;
      }
      final picked = await FilePicker.getDirectoryPath(
        dialogTitle: 'Choose local manga folder',
      );
      if (picked == null || !context.mounted) return;
      if (AndroidStorageAccess.needsAllFilesAccess(picked) &&
          !await AndroidStorageAccess.hasAllFilesAccess()) {
        if (!context.mounted) return;
        StashToast.show(
          context,
          message:
              'Android blocked this folder. Grant All files access, then try again.',
          icon: Icons.error_outline,
        );
        return;
      }

      await LocalCbzPrefs.setFolderPath(picked);
      if (!context.mounted) return;
      StashToast.show(context, message: 'Scanning CBZ folder…');

      final result = await LocalCbzScanner(
        ref.read(repositoriesProvider),
      ).scanFolder(picked, forceInLibrary: true);
      await ref.read(libraryProvider.notifier).loadBooks();
      if (!context.mounted) return;

      if (!result.ok) {
        StashToast.show(
          context,
          message: result.error ?? 'Scan failed',
          icon: Icons.error_outline,
        );
        return;
      }
      StashToast.show(
        context,
        message: result.seriesUpserted == 0
            ? 'No CBZ series found'
            : 'Added ${result.seriesUpserted} series'
                  '${result.chaptersAdded > 0 ? ', ${result.chaptersAdded} new chapters' : ''}',
        icon: Icons.check_circle_outline,
      );
    } catch (e) {
      if (context.mounted) {
        StashToast.show(
          context,
          message: 'Import failed: $e',
          icon: Icons.error_outline,
        );
      }
    }
  }

  // ── File / web import ───────────────────────────────────────────────

  bool _isMobiFile(String filePath) {
    final ext = filePath.split('.').last.toLowerCase();
    return const {'mobi', 'azw', 'azw3', 'kf8'}.contains(ext);
  }

  Future<void> _importFile(BuildContext context) async {
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: [
          'epub',
          'pdf',
          'fb2',
          'txt',
          'mobi',
          'azw',
          'azw3',
          'kf8',
          'md',
          'html',
        ],
        allowMultiple: false,
      );
      if (result == null || result.files.isEmpty) return;
      if (!context.mounted) return;
      final pickedPath = result.files.single.path!;
      final ebookSvc = EbookService();
      final filePath = await ebookSvc.persistImportCopy(pickedPath);
      final showMobiLoader = _isMobiFile(filePath);
      if (showMobiLoader && mounted) {
        setState(() => _importingFile = true);
      }
      final repos = ref.read(repositoriesProvider);
      final ln = ref.read(libraryProvider.notifier);
      final parsed = await ebookSvc.parse(filePath);
      if (parsed == null) throw Exception('Unsupported format');
      if (!context.mounted) return;
      final existing = await repos.books.findLocalBook(
        parsed.book.title,
        parsed.book.author,
      );
      if (existing != null) {
        if (context.mounted) {
          StashToast.show(
            context,
            message: '"${parsed.book.title}" is already in your library',
            icon: Icons.info_outline,
          );
          openBookReader(context, bookId: existing.id);
        }
        return;
      }
      final bookId = await ln.addBook(parsed.book);
      final chapters = await EbookMediaStore.promote(
        sessionId: parsed.mediaSessionId,
        bookId: bookId,
        chapters: parsed.chapters,
      );
      for (final ch in chapters) {
        await repos.books.insertChapter(ch);
      }
      if (filePath.toLowerCase().endsWith('.epub')) {
        await KomaPackageStore.compileEpub(bookId: bookId, epubPath: filePath);
      }
      if (context.mounted) {
        StashToast.show(
          context,
          message:
              '"${parsed.book.title}" added (${parsed.chapters.length} chapters)',
          icon: Icons.check,
        );
      }
    } catch (e) {
      if (context.mounted) {
        StashToast.show(
          context,
          message: 'Import failed: $e',
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted && _importingFile) {
        setState(() => _importingFile = false);
      }
    }
  }

  void _showAddUrlDialog(BuildContext context) {
    UrlImportDialog.show(
      context,
      onSubmit: (url) => _fetchWebContent(context, url),
    );
  }

  Future<void> _fetchWebContent(BuildContext context, String url) async {
    if (url.isEmpty) return;
    if (!context.mounted) return;
    try {
      StashToast.show(
        context,
        message: 'Fetching content…',
        icon: Icons.cloud_download_outlined,
        duration: const Duration(seconds: 3),
      );
      final scraper = WebScraperService();
      final result = await scraper.fetchContent(url);
      if (!context.mounted) return;
      final repos = ref.read(repositoriesProvider);
      final cache = CacheService(repos);
      final cached = await cache.getCached(url);
      if (cached != null) {
        if (context.mounted) {
          final provider = ref.read(libraryProvider.notifier);
          final book = Book(
            id: 0,
            title: cached.title,
            source: 'web',
            sourceUrl: url,
            totalChapters: 1,
          );
          final bookId = await provider.addBook(book);
          await repos.books.insertChapter(cached.copyWith(bookId: bookId));
          if (context.mounted) {
            StashToast.show(
              context,
              message: 'Loaded from cache',
              icon: Icons.check,
            );
          }
        }
        return;
      }
      final provider = ref.read(libraryProvider.notifier);
      final book = Book(
        id: 0,
        title: result.title,
        author: result.author,
        source: 'web',
        sourceUrl: url,
        totalChapters: 1,
      );
      final bookId = await provider.addBook(book);
      await repos.books.insertChapter(
        Chapter(
          id: 0,
          bookId: bookId,
          title: result.title,
          content: result.contentHtml,
          index: 0,
        ),
      );
      await cache.cacheContent(url, result.title, result.contentHtml);
      if (context.mounted) {
        StashToast.show(
          context,
          message: '"${result.title}" added',
          icon: Icons.check,
        );
      }
    } catch (e) {
      if (context.mounted) {
        StashToast.show(
          context,
          message: 'Failed to fetch: $e',
          icon: Icons.error_outline,
        );
      }
    }
  }

  Future<void> _fetchMetadata(Book book) async {
    final enrichment = ref.read(metadataEnrichmentProvider.notifier);
    await enrichment.enrichOne(book);
    if (!mounted) return;
    await ref.read(libraryProvider.notifier).loadBooks();
    if (!mounted) return;
    final progress = ref.read(metadataEnrichmentProvider);
    StashToast.show(
      context,
      message: progress.lastMessage ?? 'Done',
      icon: progress.errors.isEmpty ? Icons.auto_awesome : Icons.error_outline,
    );
  }

  void _showBookActions(Book book) {
    final notifier = ref.read(libraryProvider.notifier);
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final c = ctx.colors;
        return Material(
          color: c.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          clipBehavior: Clip.antiAlias,
          child: SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(height: 8),
                Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: c.border,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                ListTile(
                  leading: Icon(Icons.auto_awesome, color: c.accent),
                  title: const Text('Fetch metadata'),
                  subtitle: Text(
                    'Author, cover, genres, release date',
                    style: TextStyle(color: c.textSecondary, fontSize: 13),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    _fetchMetadata(book);
                  },
                ),
                ListTile(
                  leading: Icon(
                    Icons.check_circle_outline,
                    color: c.textPrimary,
                  ),
                  title: const Text('Select'),
                  onTap: () {
                    Navigator.pop(ctx);
                    notifier.toggleSelection('b:${book.id}');
                  },
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _showAddNoteDialog(BuildContext context) async {
    final titleCtrl = TextEditingController();
    final contentCtrl = TextEditingController();
    try {
      await StashDialog.show<void>(
        context,
        title: 'New note',
        contentWidget: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: titleCtrl,
              autofocus: true,
              decoration: const InputDecoration(labelText: 'Title'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: contentCtrl,
              maxLines: 5,
              decoration: const InputDecoration(labelText: 'Content'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(
              'Cancel',
              style: TextStyle(color: context.colors.textSecondary),
            ),
          ),
          PremiumButton(
            label: 'Save',
            size: PremiumButtonSize.sm,
            onPressed: () {
              final t = titleCtrl.text.trim();
              final c = contentCtrl.text.trim();
              if (t.isEmpty || c.isEmpty) return;
              Navigator.pop(context);
              _createNote(context, t, c);
            },
          ),
        ],
      );
    } finally {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        titleCtrl.dispose();
        contentCtrl.dispose();
      });
    }
  }

  Future<void> _createNote(
    BuildContext context,
    String title,
    String content,
  ) async {
    if (title.isEmpty || content.isEmpty) return;
    if (!context.mounted) return;
    try {
      await ref
          .read(snippetsProvider.notifier)
          .createSnippet(text: content, sourceTitle: title, tags: ['note']);
      if (context.mounted) {
        StashToast.show(context, message: 'Note created', icon: Icons.check);
      }
    } catch (e) {
      if (context.mounted) {
        StashToast.show(
          context,
          message: 'Failed: $e',
          icon: Icons.error_outline,
        );
      }
    }
  }

  void _openBook(BuildContext context, int bookId) {
    ref.read(libraryProvider.notifier).noteOpened('b:$bookId');
    openBookFromCollection(context, bookId);
  }

  void _openManga(BuildContext context, Manga manga) {
    ref.read(libraryProvider.notifier).noteOpened('m:${manga.id}');
    context.pushNamed(
      Routes.mangaDetail,
      extra:
          (
                sourceId: manga.sourceId,
                url: manga.url,
                title: manga.name,
                manga: manga, // Pass full Manga object for instant first frame
                memo: manga.memo,
              )
              as MangaDetailArgs,
    );
  }
}

String _libraryHomeSubtitle(LibraryState provider) {
  final parts = <String>['${provider.books.length} books'];
  if (provider.novelMangas.isNotEmpty) {
    parts.add('${provider.novelMangas.length} novels');
  }
  parts.add('${provider.comicMangas.length} manga/comics');
  return parts.join(' · ');
}

String _booksSectionSubtitle(LibraryState provider) {
  return '${provider.books.length} books';
}

String _novelsSectionSubtitle(LibraryState provider) {
  return '${provider.novelMangas.length} novels';
}

/// Pins the multiselect header. [LibraryHeader] in selection mode is
/// 8 + 38 + 12 (padding, action button, padding).
class _PinnedSelectionHeaderDelegate extends SliverPersistentHeaderDelegate {
  _PinnedSelectionHeaderDelegate({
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
  bool shouldRebuild(covariant _PinnedSelectionHeaderDelegate oldDelegate) {
    return oldDelegate.background != background ||
        oldDelegate.border != border ||
        oldDelegate.child != child;
  }
}
