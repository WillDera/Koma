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
import '../../core/models/library_category.dart';
import '../../core/models/library_group.dart';
import '../../core/models/manga.dart';
import '../../core/providers.dart';
import '../../core/services/cache_service.dart';
import '../../core/services/ebook_media_store.dart';
import '../../core/services/ebook_service.dart';
import '../../core/services/group_display_prefs.dart';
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
import '../../theme/tokens/app_spacing.dart';
import '../../widgets/animated_press.dart';
import '../../widgets/catalog_card_layout.dart';
import '../../widgets/dialog_sheet.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/icon_button_round.dart';
import '../../widgets/import_sheet.dart';
import '../../widgets/library_book_card.dart';
import '../../widgets/library_group_stack_card.dart';
import '../../widgets/library_header.dart';
import '../../widgets/library_layout_sheet.dart';
import '../../widgets/glass_pill_nav.dart';
import '../../widgets/loading_skeleton.dart';
import '../../widgets/media_rail.dart';
import '../../widgets/new_chapter_badge.dart';
import '../../widgets/one_hand_spacer.dart';
import '../../widgets/premium_button.dart';
import '../../widgets/library_hub_ring.dart';
import '../../widgets/screen_chrome.dart';
import '../../widgets/catalog_cover_card.dart';
import '../../core/recommendations/library_hub_providers.dart';
import '../../core/recommendations/library_hub_models.dart';
import 'ebook_export_flow.dart';
import 'hidden_library_screen.dart';
import 'library_group_modal.dart';
import 'library_nav_satellite.dart';
import 'library_provider.dart';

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
  _LibrarySection? _viewAllSection;
  _LibrarySort _sort = _LibrarySort.alphabetical;
  final Map<_LibraryFilter, _FilterMode> _filters = {
    for (final filter in _LibraryFilter.values) filter: _FilterMode.none,
  };
  int? _selectedCategoryId;
  final Map<int, String?> _mangaThumbnails = {};
  final LocalSourceWatcher _localWatcher = LocalSourceWatcher();
  bool _localScanBusy = false;

  _LibrarySection get _section =>
      _viewAllSection ?? _LibrarySection.books;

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
    // A pushed route (e.g. reader) was popped and we're visible again.
    ref.read(libraryProvider.notifier).loadBooks();
    _loadContinue();
  }

  void _onSatelliteAdd() => _showImportOptions(context);

  void _onSatelliteHide() {
    _hideSelected(context, ref.read(libraryProvider));
  }

  void _syncNavSatellite(LibraryState provider) {
    final showActions = !provider.loading &&
        (provider.books.isNotEmpty || provider.mangas.isNotEmpty);
    final showHide =
        showActions && provider.selectionMode && provider.selectedIds.isNotEmpty;
    ref.read(libraryNavSatelliteProvider.notifier).configure(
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
    final interceptBack =
        !provider.isSimpleDisplay && _viewAllSection != null;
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

  void _openViewAll(_LibrarySection section) {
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
              child: _LibraryRailsSection(
                provider: provider,
                books: _visibleBooks(provider),
                novels: _visibleNovels(provider),
                mangas: _visibleMangas(provider),
                groups: _uniqueVisibleGroups(provider),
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
                  _LibrarySection.books => 'Books',
                  _LibrarySection.novels => 'Novels',
                  _LibrarySection.manga => 'Manga/Comics',
                  null => 'Library',
                },
                countLabel: switch (_viewAllSection) {
                  _LibrarySection.books =>
                    '${_visibleBooks(provider).length} titles',
                  _LibrarySection.novels =>
                    '${_visibleNovels(provider).length} titles',
                  _LibrarySection.manga =>
                    '${_visibleMangas(provider).length} titles',
                  null => '',
                },
                onBack: _backToRails,
              ),
            ),
            if (_viewAllSection == _LibrarySection.books)
              _BookShelf(
                key: const ValueKey('books-shelf'),
                books: _visibleBooks(provider),
                groups: const [],
                provider: provider,
                notifier: ref.read(libraryProvider.notifier),
                mangaThumbnails: _mangaThumbnails,
                showSourcePills: provider.showCardChrome,
                enrichingBookId:
                    ref.watch(metadataEnrichmentProvider).activeBookId,
                onOpen: (id) => _openBook(context, id),
                onBookLongPress: _showBookActions,
                onOpenGroup: (g) => _openGroup(context, g),
                emptyWhenNoNovels: true,
              )
            else if (_viewAllSection == _LibrarySection.novels)
              _MangaShelf(
                key: const ValueKey('novels-shelf'),
                mangas: _visibleNovels(provider),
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
              _MangaShelf(
                key: const ValueKey('manga-shelf'),
                mangas: _visibleMangas(provider),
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
    final items = _simpleItems(provider);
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
            _SimpleLibraryShelf(
              items: items,
              provider: provider,
              notifier: ref.read(libraryProvider.notifier),
              mangaThumbnails: _mangaThumbnails,
              bookCover: _bookCoverProvider,
              mangaCover: _mangaCoverProvider,
              enrichingBookId:
                  ref.watch(metadataEnrichmentProvider).activeBookId,
              onOpenBook: _openBook,
              onOpenManga: _openManga,
              onBookLongPress: _showBookActions,
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 100)),
        ],
      ),
    );
  }

  /// Merged, filtered, sorted list for simple mode:
  /// type priority → sort → MRU pins on top.
  /// Grouped titles stay visible — simple mode has no Collections rail.
  List<_SimpleLibraryItem> _simpleItems(LibraryState provider) {
    // One search field drives every type in simple mode.
    final query = _bookSearchCtrl.text.trim().toLowerCase();
    final typePriority = provider.typePriority;
    final mruIndex = <String, int>{
      for (var i = 0; i < provider.simpleMruKeys.length; i++)
        provider.simpleMruKeys[i]: i,
    };

    final books = <_SimpleLibraryItem>[];
    for (final book in provider.books) {
      if (query.isNotEmpty) {
        final haystack = [
          book.title,
          book.author ?? '',
          book.genre,
          book.fileExtension,
        ].join(' ').toLowerCase();
        if (!haystack.contains(query)) continue;
      }
      if (!_filters.entries.every(
        (entry) => _matchesFilter(entry.value, _bookMatches(book, entry.key)),
      )) {
        continue;
      }
      books.add(_SimpleLibraryItem.book(book));
    }

    final mangaLike = <_SimpleLibraryItem>[];
    for (final manga in provider.mangas) {
      final isNovel = provider.isNovelManga(manga);
      if (query.isNotEmpty) {
        final haystack = [
          manga.name,
          manga.author ?? '',
          manga.artist ?? '',
          manga.sourceId,
          provider.extensionNames[manga.sourceId] ?? '',
          ...manga.genres,
          ...manga.alternateTitles,
        ].join(' ').toLowerCase();
        if (!haystack.contains(query)) continue;
      }
      if (_selectedCategoryId != null &&
          !manga.categoryIds.contains(_selectedCategoryId)) {
        continue;
      }
      if (!_filters.entries.every(
        (entry) => _matchesFilter(
          entry.value,
          _mangaMatches(provider, manga, entry.key),
        ),
      )) {
        continue;
      }
      mangaLike.add(_SimpleLibraryItem.manga(manga, isNovel: isNovel));
    }

    int typeRank(_SimpleLibraryItem a) => switch (typePriority) {
      LibraryTypePriority.none => 0,
      LibraryTypePriority.ebooks => a.isBook ? 0 : 1,
      LibraryTypePriority.manga => a.isBook || a.isNovel ? 1 : 0,
      LibraryTypePriority.novels => a.isNovel ? 0 : 1,
    };

    int sortRank(_SimpleLibraryItem a, _SimpleLibraryItem b) =>
        switch (_sort) {
          _LibrarySort.alphabetical => a.sortTitle.compareTo(b.sortTitle),
          _LibrarySort.author =>
            (a.sortAuthor).compareTo(b.sortAuthor),
          _LibrarySort.progress => b.progressValue.compareTo(a.progressValue),
        };

    final all = [...books, ...mangaLike];
    all.sort((a, b) {
      // Recently opened always pin to the top (newest first).
      final ma = mruIndex[a.memberKey];
      final mb = mruIndex[b.memberKey];
      if (ma != null || mb != null) {
        if (ma == null) return 1;
        if (mb == null) return -1;
        return ma.compareTo(mb);
      }
      final tr = typeRank(a).compareTo(typeRank(b));
      if (tr != 0) return tr;
      return sortRank(a, b);
    });
    return all;
  }

  ImageProvider? _bookCoverProvider(Book book) {
    final path = book.coverPath;
    if (path != null && path.isNotEmpty && File(path).existsSync()) {
      return ResizeImage(FileImage(File(path)), width: kMangaCoverDecodeWidth);
    }
    return null;
  }

  ImageProvider? _mangaCoverProvider(Manga manga) {
    final headers =
        ref.read(sourceImageHeadersProvider(manga.sourceId)).value;
    return mangaCoverProvider(
      manga,
      localThumbPath: _mangaThumbnails[manga.id],
      headers: headers,
    );
  }

  List<GroupCoverSlot> _groupCovers(
    LibraryGroupInfo g,
    LibraryState provider,
  ) {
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
      final inMangaOnly = _viewAllSection == _LibrarySection.manga;
      final inBooksOnly = _viewAllSection == _LibrarySection.books;
      final inNovelsOnly = _viewAllSection == _LibrarySection.novels;
      final showExport = hasBooks && !inMangaOnly && !inNovelsOnly;
      final showMerge = hasManga &&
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
              _LibrarySection.books => _booksSectionSubtitle(provider),
              _LibrarySection.novels => _novelsSectionSubtitle(provider),
              _LibrarySection.manga =>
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
            if (_filters.values.any((mode) => mode != _FilterMode.none) ||
                _selectedCategoryId != null ||
                _bookSearchCtrl.text.trim().isNotEmpty ||
                _mangaSearchCtrl.text.trim().isNotEmpty)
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
    final filters = Map<_LibraryFilter, _FilterMode>.from(_filters);
    var selectedSort = _sort;
    var selectedTypePriority = ref.read(libraryProvider).typePriority;
    var showSourcePills = ref.read(libraryProvider).showSourcePills;
    var selectedCategoryId = _selectedCategoryId;
    final categories = ref.read(libraryProvider).categories;
    final simple = ref.read(libraryProvider).isSimpleDisplay;
    // Simple mode merges every type into one list — search all with one field.
    final queryCtrl = simple ||
            _section == _LibrarySection.books ||
            _section == _LibrarySection.novels
        ? _bookSearchCtrl
        : _mangaSearchCtrl;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) => _LibraryFilterSheet(
          filters: filters,
          sort: selectedSort,
          typePriority: selectedTypePriority,
          showTypePriority: simple,
          showSourcePills: showSourcePills,
          queryController: queryCtrl,
          queryHint: simple
              ? 'Filter library'
              : switch (_section) {
                  _LibrarySection.books => 'Filter books',
                  _LibrarySection.novels => 'Filter novels',
                  _LibrarySection.manga => 'Filter manga',
                },
          categories: simple || _section == _LibrarySection.manga
              ? categories
              : const [],
          selectedCategoryId: selectedCategoryId,
          onCategoryChanged: (id) {
            setSheetState(() => selectedCategoryId = id);
            setState(() => _selectedCategoryId = id);
          },
          onQueryChanged: (_) => setState(() {}),
          onFilterChanged: (filter) {
            final next = switch (filters[filter] ?? _FilterMode.none) {
              _FilterMode.none => _FilterMode.include,
              _FilterMode.include => _FilterMode.exclude,
              _FilterMode.exclude => _FilterMode.none,
            };
            setSheetState(() => filters[filter] = next);
            setState(() => _filters[filter] = next);
          },
          onSortChanged: (sort) {
            setSheetState(() => selectedSort = sort);
            setState(() => _sort = sort);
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

  List<Book> _visibleBooks(LibraryState provider) {
    final grouped = provider.groupedMemberKeys;
    final books = provider.books
        .where((b) => !grouped.contains('b:${b.id}'))
        .toList();
    final query = _bookSearchCtrl.text.trim().toLowerCase();
    final searched = query.isEmpty
        ? books.toList()
        : books.where((book) {
            final haystack = [
              book.title,
              book.author ?? '',
              book.genre,
              book.fileExtension,
            ].join(' ').toLowerCase();
            return haystack.contains(query);
          }).toList();
    final filtered = searched
        .where(
          (book) => _filters.entries.every(
            (entry) =>
                _matchesFilter(entry.value, _bookMatches(book, entry.key)),
          ),
        )
        .toList();
    filtered.sort(
      (a, b) => switch (_sort) {
        _LibrarySort.alphabetical => a.title.toLowerCase().compareTo(
          b.title.toLowerCase(),
        ),
        _LibrarySort.author => (a.author ?? '').toLowerCase().compareTo(
          (b.author ?? '').toLowerCase(),
        ),
        _LibrarySort.progress => b.progress.compareTo(a.progress),
      },
    );
    return filtered;
  }

  List<Manga> _visibleMangas(LibraryState provider) {
    final grouped = provider.groupedMemberKeys;
    final mangas = provider.comicMangas
        .where((m) => !grouped.contains('m:${m.id}'))
        .toList();
    final query = _mangaSearchCtrl.text.trim().toLowerCase();
    final searched = query.isEmpty
        ? mangas.toList()
        : mangas.where((manga) {
            final haystack = [
              manga.name,
              manga.author ?? '',
              manga.artist ?? '',
              manga.sourceId,
              ...manga.genres,
              ...manga.alternateTitles,
            ].join(' ').toLowerCase();
            return haystack.contains(query);
          }).toList();
    final inCategory = _selectedCategoryId == null
        ? searched
        : searched
            .where((m) => m.categoryIds.contains(_selectedCategoryId))
            .toList();
    final filtered = inCategory
        .where(
          (manga) => _filters.entries.every(
            (entry) =>
                _matchesFilter(
                  entry.value,
                  _mangaMatches(provider, manga, entry.key),
                ),
          ),
        )
        .toList();
    filtered.sort(
      (a, b) => switch (_sort) {
        _LibrarySort.alphabetical => a.name.toLowerCase().compareTo(
          b.name.toLowerCase(),
        ),
        _LibrarySort.author =>
          (a.author ?? a.artist ?? '').toLowerCase().compareTo(
            (b.author ?? b.artist ?? '').toLowerCase(),
          ),
        _LibrarySort.progress => b.readingStatus.compareTo(a.readingStatus),
      },
    );
    return filtered;
  }

  /// Web novels (itemType novel) — own rail / view-all, not under Books.
  List<Manga> _visibleNovels(LibraryState provider) {
    final grouped = provider.groupedMemberKeys;
    final novels = provider.novelMangas
        .where((m) => !grouped.contains('m:${m.id}'))
        .toList();
    final query = _bookSearchCtrl.text.trim().toLowerCase();
    final searched = query.isEmpty
        ? novels.toList()
        : novels.where((manga) {
            final haystack = [
              manga.name,
              manga.author ?? '',
              manga.artist ?? '',
              manga.sourceId,
              provider.extensionNames[manga.sourceId] ?? '',
              ...manga.genres,
              ...manga.alternateTitles,
            ].join(' ').toLowerCase();
            return haystack.contains(query);
          }).toList();
    final filtered = searched
        .where(
          (manga) => _filters.entries.every(
            (entry) =>
                _matchesFilter(
                  entry.value,
                  _mangaMatches(provider, manga, entry.key),
                ),
          ),
        )
        .toList();
    filtered.sort(
      (a, b) => switch (_sort) {
        _LibrarySort.alphabetical => a.name.toLowerCase().compareTo(
          b.name.toLowerCase(),
        ),
        _LibrarySort.author =>
          (a.author ?? a.artist ?? '').toLowerCase().compareTo(
            (b.author ?? b.artist ?? '').toLowerCase(),
          ),
        _LibrarySort.progress => b.readingStatus.compareTo(a.readingStatus),
      },
    );
    return filtered;
  }

  List<LibraryGroupInfo> _visibleBookGroups(LibraryState provider) {
    final q = _bookSearchCtrl.text.trim().toLowerCase();
    return provider.groups.where((g) {
      if (!g.hasBooks) return false;
      if (q.isEmpty) return true;
      return g.name.toLowerCase().contains(q);
    }).toList();
  }

  List<LibraryGroupInfo> _visibleNovelGroups(LibraryState provider) {
    final q = _bookSearchCtrl.text.trim().toLowerCase();
    return provider.groups.where((g) {
      if (!_groupHasNovels(g, provider)) return false;
      if (q.isEmpty) return true;
      return g.name.toLowerCase().contains(q);
    }).toList();
  }

  List<LibraryGroupInfo> _visibleMangaGroups(LibraryState provider) {
    final q = _mangaSearchCtrl.text.trim().toLowerCase();
    return provider.groups.where((g) {
      if (!_groupHasComics(g, provider)) return false;
      if (q.isEmpty) return true;
      return g.name.toLowerCase().contains(q);
    }).toList();
  }

  /// Book + novel + manga groups, deduped (a group can hold both kinds).
  List<LibraryGroupInfo> _uniqueVisibleGroups(LibraryState provider) {
    final groups = [
      ..._visibleBookGroups(provider),
      ..._visibleNovelGroups(provider),
      ..._visibleMangaGroups(provider),
    ];
    final seen = <int>{};
    final unique = <LibraryGroupInfo>[];
    for (final g in groups) {
      if (seen.add(g.id)) unique.add(g);
    }
    return unique;
  }

  bool _groupHasNovels(LibraryGroupInfo g, LibraryState provider) {
    for (final m in g.members) {
      if (!m.isManga) continue;
      Manga? manga;
      for (final candidate in provider.mangas) {
        if (candidate.id == m.itemId) {
          manga = candidate;
          break;
        }
      }
      if (manga != null && provider.isNovelManga(manga)) return true;
    }
    return false;
  }

  bool _groupHasComics(LibraryGroupInfo g, LibraryState provider) {
    for (final m in g.members) {
      if (!m.isManga) continue;
      Manga? manga;
      for (final candidate in provider.mangas) {
        if (candidate.id == m.itemId) {
          manga = candidate;
          break;
        }
      }
      if (manga != null && !provider.isNovelManga(manga)) return true;
    }
    return false;
  }

  /// Select-all scoped to the visible shelf (books / novels / manga / home).
  void _selectAllInView(LibraryState provider) {
    final onManga = _viewAllSection == _LibrarySection.manga;
    final onBooks = _viewAllSection == _LibrarySection.books;
    final onNovels = _viewAllSection == _LibrarySection.novels;
    final home = _viewAllSection == null;
    ref.read(libraryProvider.notifier).selectAll(
          books: home || onBooks,
          mangas: home || onManga,
          novels: home || onNovels,
        );
  }

  Future<void> _createGroupFromSelection(BuildContext context) async {
    final c = context.colors;
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => _CreateGroupNameDialog(colors: c),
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
      StashToast.show(
        context,
        message: '$e',
        icon: Icons.error_outline,
      );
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
      StashToast.show(
        context,
        message: '$e',
        icon: Icons.error_outline,
      );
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

  bool _bookMatches(Book book, _LibraryFilter filter) => switch (filter) {
    _LibraryFilter.unread => book.progress <= 0,
    _LibraryFilter.newlyAdded => book.createdAt.isAfter(
      DateTime.now().subtract(const Duration(days: 7)),
    ),
    _LibraryFilter.newChapters => false,
  };

  bool _mangaMatches(
    LibraryState provider,
    Manga manga,
    _LibraryFilter filter,
  ) => switch (filter) {
    _LibraryFilter.unread => manga.readingStatus == 0,
    _LibraryFilter.newlyAdded => manga.createdAt.isAfter(
      DateTime.now().subtract(const Duration(days: 7)),
    ),
    _LibraryFilter.newChapters => (provider.newChapters[manga.id] ?? 0) > 0,
  };

  bool _matchesFilter(_FilterMode mode, bool applies) => switch (mode) {
    _FilterMode.none => true,
    _FilterMode.include => applies,
    _FilterMode.exclude => !applies,
  };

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
        await KomaPackageStore.compileEpub(
          bookId: bookId,
          epubPath: filePath,
        );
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

/// One row/cell in the simple library list.
class _SimpleLibraryItem {
  const _SimpleLibraryItem.book(this.book)
    : manga = null,
      isNovel = false;

  const _SimpleLibraryItem.manga(this.manga, {required this.isNovel})
    : book = null;

  final Book? book;
  final Manga? manga;
  final bool isNovel;

  bool get isBook => book != null;

  String get memberKey => isBook ? 'b:${book!.id}' : 'm:${manga!.id}';

  String get sortTitle =>
      isBook ? book!.title.toLowerCase() : manga!.name.toLowerCase();

  String get sortAuthor {
    if (isBook) return (book!.author ?? '').toLowerCase();
    return (manga!.author ?? manga!.artist ?? '').toLowerCase();
  }

  double get progressValue =>
      isBook ? book!.progress : manga!.readingStatus.toDouble();
}

/// Vertical grid/list of mixed books + manga + novels for simple mode.
class _SimpleLibraryShelf extends StatelessWidget {
  const _SimpleLibraryShelf({
    required this.items,
    required this.provider,
    required this.notifier,
    required this.mangaThumbnails,
    required this.bookCover,
    required this.mangaCover,
    required this.onOpenBook,
    required this.onOpenManga,
    required this.onBookLongPress,
    this.enrichingBookId,
  });

  final List<_SimpleLibraryItem> items;
  final LibraryState provider;
  final LibraryNotifier notifier;
  final Map<int, String?> mangaThumbnails;
  final ImageProvider? Function(Book) bookCover;
  final ImageProvider? Function(Manga) mangaCover;
  final void Function(BuildContext, int) onOpenBook;
  final void Function(BuildContext, Manga) onOpenManga;
  final ValueChanged<Book> onBookLongPress;
  final int? enrichingBookId;

  @override
  Widget build(BuildContext context) {
    final variant = provider.cardVariant;
    if (variant == LibraryCardVariant.list) {
      return SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        sliver: SliverList(
          delegate: SliverChildBuilderDelegate((ctx, index) {
            if (index.isOdd) return const SizedBox(height: 8);
            final i = index ~/ 2;
            return StaggeredFadeScale(
              scope: 'library-simple-shelf',
              index: i,
              child: _tile(ctx, i, LibraryCardVariant.list),
            );
          }, childCount: items.length * 2 - 1),
        ),
      );
    }
    return SliverPadding(
      padding: CatalogCardLayout.paddingFor(variant),
      sliver: SliverGrid(
        gridDelegate: CatalogCardLayout.gridDelegate(
          columns: provider.gridColumns,
          variant: variant,
        ),
        delegate: SliverChildBuilderDelegate(
          (ctx, i) => StaggeredFadeScale(
            scope: 'library-simple-shelf',
            index: i,
            child: _tile(ctx, i, variant),
          ),
          childCount: items.length,
        ),
      ),
    );
  }

  Widget _tile(BuildContext context, int i, LibraryCardVariant variant) {
    final item = items[i];
    if (item.isBook) {
      final book = item.book!;
      return LibraryBookCard(
        book: book,
        variant: variant,
        selected: provider.selectedIds.contains('b:${book.id}'),
        selectionMode: provider.selectionMode,
        showSourcePills: provider.showCardChrome,
        minimalChrome: provider.minimalCards,
        enriching: enrichingBookId == book.id,
        onTap: () => provider.selectionMode
            ? notifier.toggleSelection('b:${book.id}')
            : onOpenBook(context, book.id),
        onLongPress: () => provider.selectionMode
            ? notifier.toggleSelection('b:${book.id}')
            : onBookLongPress(book),
      );
    }
    final manga = item.manga!;
    if (variant == LibraryCardVariant.list) {
      return _MangaLibraryRow(
        manga: manga,
        newChapterCount: provider.newChapters[manga.id] ?? 0,
        localImagePath: mangaThumbnails[manga.id],
        selected: provider.selectedIds.contains('m:${manga.id}'),
        selectionMode: provider.selectionMode,
        extensionName:
            provider.extensionNames[manga.sourceId] ?? manga.sourceId,
        showSourcePills: provider.showCardChrome,
        onTap: () => provider.selectionMode
            ? notifier.toggleSelection('m:${manga.id}')
            : onOpenManga(context, manga),
        onLongPress: () => notifier.toggleSelection('m:${manga.id}'),
      );
    }
    return _MangaLibraryCard(
      manga: manga,
      newChapterCount: provider.newChapters[manga.id] ?? 0,
      localImagePath: mangaThumbnails[manga.id],
      selected: provider.selectedIds.contains('m:${manga.id}'),
      selectionMode: provider.selectionMode,
      extensionName:
          provider.extensionNames[manga.sourceId] ?? manga.sourceId,
      showSourcePills: provider.showCardChrome,
      showUnreadBadge: true,
      showContinueButton: provider.showContinueButton,
      formatBadge: item.isNovel && !provider.minimalCards ? 'Novel' : null,
      variant: variant,
      onContinue: () => onOpenManga(context, manga),
      onTap: () => provider.selectionMode
          ? notifier.toggleSelection('m:${manga.id}')
          : onOpenManga(context, manga),
      onLongPress: () => notifier.toggleSelection('m:${manga.id}'),
    );
  }
}

enum _LibrarySection { books, novels, manga }

/// Rails (hub + category shelves) in their own [Consumer] so enrichment,
/// hub-async, and groupDisplay updates rebuild only this sliver — not the
/// whole library screen mid-scroll.
class _LibraryRailsSection extends ConsumerWidget {
  const _LibraryRailsSection({
    required this.provider,
    required this.books,
    required this.novels,
    required this.mangas,
    required this.groups,
    required this.mangaThumbnails,
    required this.bookCover,
    required this.mangaCover,
    required this.groupCovers,
    required this.onViewAll,
    required this.onOpenBook,
    required this.onOpenManga,
    required this.onOpenGroup,
  });

  final LibraryState provider;
  final List<Book> books;
  final List<Manga> novels;
  final List<Manga> mangas;
  final List<LibraryGroupInfo> groups;
  final Map<int, String?> mangaThumbnails;
  final ImageProvider? Function(Book) bookCover;
  final ImageProvider? Function(Manga) mangaCover;
  final List<GroupCoverSlot> Function(LibraryGroupInfo) groupCovers;
  final void Function(_LibrarySection) onViewAll;
  final void Function(BuildContext, int) onOpenBook;
  final void Function(BuildContext, Manga) onOpenManga;
  final void Function(BuildContext, LibraryGroupInfo) onOpenGroup;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final enrichment = ref.watch(metadataEnrichmentProvider);
    final continueAsync = ref.watch(libraryHubContinueProvider);
    final rankedAsync = ref.watch(libraryHubRankedProvider);
    final exploreAsync = ref.watch(libraryHubExploreProvider);
    final groupDisplay =
        ref.watch(groupDisplayProvider).value ?? const GroupDisplaySettings();

    final children = <Widget>[];
    final salt = hubCoverSalt();

    // Shelf always from the same lists the rails use — never wait on the
    // recommendation engine for covers / View more to work.
    final shelfEntries = hubShelfFromLibrary(
      books: provider.books,
      mangas: provider.mangas,
    );
    final continueEntries = () {
      final fromAsync = continueAsync.asData?.value;
      if (fromAsync != null && fromAsync.isNotEmpty) return fromAsync;
      final fromBooks = hubContinueFromBooks(provider.books);
      if (fromBooks.isNotEmpty) return fromBooks;
      // Soft fallback: recent shelf so Continue isn't dead with a full library.
      return shelfEntries.take(8).toList(growable: false);
    }();
    final rankedEntries = rankedAsync.asData?.value;
    final libraryEntries =
        (rankedEntries != null && rankedEntries.isNotEmpty)
            ? rankedEntries
            : shelfEntries;
    final exploreFace = exploreAsync.asData?.value ??
        LibraryHubSnapshot.faceFor(
          LibraryHubKind.exploration,
          const [],
          salt: salt,
        );

    if (shelfEntries.isNotEmpty ||
        continueEntries.isNotEmpty ||
        !exploreFace.isEmpty ||
        continueAsync.isLoading ||
        rankedAsync.isLoading ||
        exploreAsync.isLoading) {
      final snapshot = LibraryHubSnapshot(
        faces: [
          LibraryHubSnapshot.faceFor(
            LibraryHubKind.continueReading,
            continueEntries,
            salt: salt,
          ),
          LibraryHubSnapshot.faceFor(
            LibraryHubKind.libraryRecommended,
            libraryEntries,
            salt: salt,
          ),
          exploreFace,
        ],
      );
      children.add(
        LibraryHubRing(
          snapshot: snapshot,
          mangaThumbnails: mangaThumbnails,
          minimalChrome: provider.minimalCards,
          loading: (continueAsync.isLoading && continueAsync.asData == null) ||
              (rankedAsync.isLoading && rankedAsync.asData == null),
        ),
      );
    }

    if (books.isNotEmpty) {
      final preview = books.take(12).toList();
      children.add(
        MediaRail(
          title: 'Books',
          subtitle: '${books.length} titles',
          onViewAll: () => onViewAll(_LibrarySection.books),
          itemCount: preview.length,
          itemBuilder: (context, i) {
            final item = preview[i];
            final ext = item.fileExtension.trim();
            final variant = CatalogCardLayout.gridVariant(provider.cardVariant);
            return MediaRailCover(
              child: StaggeredFadeScale(
                scope: 'library-books',
                index: i,
                child: CatalogCoverCard(
                  minimalChrome: provider.minimalCards,
                  title: item.title,
                  subtitle: item.author,
                  imageProvider: bookCover(item),
                  formatBadge: ext.isNotEmpty ? ext.toUpperCase() : null,
                  variant: variant,
                  enriching: enrichment.running &&
                      enrichment.activeBookId == item.id,
                  onTap: () => onOpenBook(context, item.id),
                ),
              ),
            );
          },
        ),
      );
    }

    if (novels.isNotEmpty) {
      final preview = novels.take(12).toList();
      children.add(
        MediaRail(
          title: 'Novels',
          subtitle: '${novels.length} titles',
          onViewAll: () => onViewAll(_LibrarySection.novels),
          itemCount: preview.length,
          itemBuilder: (context, i) {
            final manga = preview[i];
            final variant = CatalogCardLayout.gridVariant(provider.cardVariant);
            return MediaRailCover(
              child: StaggeredFadeScale(
                scope: 'library-novels',
                index: i,
                child: CatalogCoverCard(
                  minimalChrome: provider.minimalCards,
                  title: manga.name,
                  subtitle: manga.author,
                  imageProvider: mangaCover(manga),
                  imageUrl: manga.imageUrl,
                  formatBadge: 'Novel',
                  variant: variant,
                  newChapterCount: provider.newChapters[manga.id] ?? 0,
                  showNewChapterBadge: true,
                  onTap: () => onOpenManga(context, manga),
                ),
              ),
            );
          },
        ),
      );
    }

    if (mangas.isNotEmpty) {
      final preview = mangas.take(12).toList();
      children.add(
        MediaRail(
          title: 'Manga/Comics',
          subtitle: '${mangas.length} titles',
          onViewAll: () => onViewAll(_LibrarySection.manga),
          itemCount: preview.length,
          itemBuilder: (context, i) {
            final manga = preview[i];
            final variant = CatalogCardLayout.gridVariant(provider.cardVariant);
            return MediaRailCover(
              child: StaggeredFadeScale(
                scope: 'library-manga',
                index: i,
                child: CatalogCoverCard(
                  minimalChrome: provider.minimalCards,
                  title: manga.name,
                  subtitle: manga.author,
                  imageProvider: mangaCover(manga),
                  imageUrl: manga.imageUrl,
                  variant: variant,
                  newChapterCount: provider.newChapters[manga.id] ?? 0,
                  showNewChapterBadge: true,
                  onTap: () => onOpenManga(context, manga),
                ),
              ),
            );
          },
        ),
      );
    }

    if (groups.isNotEmpty) {
      final preview = groups.take(10).toList();
      final groupLabel =
          groups.length == 1 ? '1 group' : '${groups.length} groups';
      final stackVariant = switch (groupDisplay.mode) {
        GroupDisplayMode.overlay => LibraryCardVariant.overlay,
        GroupDisplayMode.coverOnly => LibraryCardVariant.coverOnly,
      };
      children.add(
        MediaRail(
          title: 'Collections',
          subtitle: groupLabel,
          onViewAll: () => context.pushNamed(Routes.collections),
          itemCount: preview.length,
          separatorWidth: 22,
          itemBuilder: (context, i) {
            final g = preview[i];
            final covers = groupCovers(g);
            return MediaRailCover(
              width: 128,
              child: StaggeredFadeScale(
                scope: 'library-collections',
                index: i,
                child: LibraryGroupStackCard(
                  groupId: g.id,
                  name: g.name,
                  memberCount: g.members.length,
                  covers: covers,
                  variant: stackVariant,
                  minimalChrome: provider.minimalCards,
                  showSourcePills: provider.showCardChrome,
                  onTap: () => onOpenGroup(context, g),
                ),
              ),
            );
          },
        ),
      );
    }

    if (children.isEmpty) {
      children.add(
        const MediaRailEmptyHint(
          message: 'Your library will show up here as rails once you add titles.',
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }
}

String _libraryHomeSubtitle(LibraryState provider) {
  final parts = <String>[
    '${provider.books.length} books',
  ];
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

enum _LibrarySort { alphabetical, author, progress }

enum _LibraryFilter { unread, newlyAdded, newChapters }

enum _FilterMode { none, include, exclude }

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

/// Owns its [TextEditingController] so cancel/create don't dispose it while
/// the dialog route is still animating out.
class _CreateGroupNameDialog extends StatefulWidget {
  const _CreateGroupNameDialog({required this.colors});

  final KomaColors colors;

  @override
  State<_CreateGroupNameDialog> createState() => _CreateGroupNameDialogState();
}

class _CreateGroupNameDialogState extends State<_CreateGroupNameDialog> {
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

class _LibraryFilterSheet extends StatelessWidget {
  final Map<_LibraryFilter, _FilterMode> filters;
  final _LibrarySort sort;
  final LibraryTypePriority typePriority;
  final bool showTypePriority;
  final bool showSourcePills;
  final TextEditingController queryController;
  final String queryHint;
  final List<LibraryCategory> categories;
  final int? selectedCategoryId;
  final ValueChanged<int?> onCategoryChanged;
  final ValueChanged<String> onQueryChanged;
  final ValueChanged<_LibraryFilter> onFilterChanged;
  final ValueChanged<_LibrarySort> onSortChanged;
  final ValueChanged<LibraryTypePriority> onTypePriorityChanged;
  final ValueChanged<bool> onShowSourcePillsChanged;

  const _LibraryFilterSheet({
    required this.filters,
    required this.sort,
    required this.typePriority,
    required this.showTypePriority,
    required this.showSourcePills,
    required this.queryController,
    required this.queryHint,
    this.categories = const [],
    this.selectedCategoryId,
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
    // Sheet sits in the tab navigator while [AppBottomNav] stays visible
    // (extendBody shell) — clear the 72px bar + system inset.
    final bottomClearance =
        AppBottomNav.bodyHeight + MediaQuery.paddingOf(context).bottom + 28;
    return Container(
      padding: EdgeInsets.fromLTRB(20, 10, 20, bottomClearance),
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
            TextField(
              controller: queryController,
              onChanged: onQueryChanged,
              decoration: InputDecoration(
                hintText: queryHint,
                prefixIcon: const Icon(Icons.search, size: 19),
              ),
            ),
            const SizedBox(height: 8),
            _FilterOption(
              icon: Icons.markunread_outlined,
              label: 'Unread',
              mode: filters[_LibraryFilter.unread] ?? _FilterMode.none,
              onTap: () => onFilterChanged(_LibraryFilter.unread),
            ),
            _FilterOption(
              icon: Icons.fiber_new_rounded,
              label: 'Newly added',
              mode: filters[_LibraryFilter.newlyAdded] ?? _FilterMode.none,
              onTap: () => onFilterChanged(_LibraryFilter.newlyAdded),
            ),
            _FilterOption(
              icon: Icons.new_releases_outlined,
              label: 'New chapters',
              mode: filters[_LibraryFilter.newChapters] ?? _FilterMode.none,
              onTap: () => onFilterChanged(_LibraryFilter.newChapters),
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
                    _TriStateGlyph(
                      mode: showSourcePills
                          ? _FilterMode.include
                          : _FilterMode.none,
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 14),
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
            _SortOption(
              icon: Icons.sort_by_alpha_rounded,
              label: 'Alphabetical order',
              selected: sort == _LibrarySort.alphabetical,
              onTap: () => onSortChanged(_LibrarySort.alphabetical),
            ),
            _SortOption(
              icon: Icons.person_outline_rounded,
              label: 'Author',
              selected: sort == _LibrarySort.author,
              onTap: () => onSortChanged(_LibrarySort.author),
            ),
            _SortOption(
              icon: Icons.donut_large_rounded,
              label: 'Progress',
              selected: sort == _LibrarySort.progress,
              onTap: () => onSortChanged(_LibrarySort.progress),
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
              _SortOption(
                icon: Icons.merge_type_rounded,
                label: 'Mixed (sort only)',
                selected: typePriority == LibraryTypePriority.none,
                onTap: () => onTypePriorityChanged(LibraryTypePriority.none),
              ),
              _SortOption(
                icon: Icons.book_outlined,
                label: 'Ebooks first',
                selected: typePriority == LibraryTypePriority.ebooks,
                onTap: () => onTypePriorityChanged(LibraryTypePriority.ebooks),
              ),
              _SortOption(
                icon: Icons.collections_outlined,
                label: 'Manga first',
                selected: typePriority == LibraryTypePriority.manga,
                onTap: () => onTypePriorityChanged(LibraryTypePriority.manga),
              ),
              _SortOption(
                icon: Icons.auto_stories_outlined,
                label: 'Novels first',
                selected: typePriority == LibraryTypePriority.novels,
                onTap: () => onTypePriorityChanged(LibraryTypePriority.novels),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _FilterOption extends StatelessWidget {
  final IconData icon;
  final String label;
  final _FilterMode mode;
  final VoidCallback onTap;

  const _FilterOption({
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
        _FilterMode.none => 'not applied',
        _FilterMode.include => 'included',
        _FilterMode.exclude => 'excluded',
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
              _TriStateGlyph(mode: mode),
            ],
          ),
        ),
      ),
    );
  }
}

class _SortOption extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _SortOption({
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

class _TriStateGlyph extends StatelessWidget {
  final _FilterMode mode;

  const _TriStateGlyph({required this.mode});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final (color, glyph) = switch (mode) {
      _FilterMode.none => (c.textTertiary, null),
      _FilterMode.include => (c.accent, Icons.check_rounded),
      _FilterMode.exclude => (const Color(0xFFC44C4C), Icons.close_rounded),
    };
    return AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      width: 24,
      height: 24,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: mode == _FilterMode.none ? Colors.transparent : color,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color, width: 1.5),
      ),
      child: glyph == null ? null : Icon(glyph, size: 17, color: c.onAccent),
    );
  }
}

class _BookShelf extends StatelessWidget {
  final List<Book> books;
  final List<LibraryGroupInfo> groups;
  final LibraryState provider;
  final LibraryNotifier notifier;
  final Map<int, String?> mangaThumbnails;
  final ValueChanged<int> onOpen;
  final ValueChanged<Book> onBookLongPress;
  final ValueChanged<LibraryGroupInfo> onOpenGroup;
  final bool showSourcePills;

  /// When novels are also shown below this shelf, skip the empty state here.
  final bool emptyWhenNoNovels;

  /// Book id currently fetching metadata, if any.
  final int? enrichingBookId;

  const _BookShelf({
    super.key,
    required this.books,
    required this.groups,
    required this.provider,
    required this.notifier,
    required this.mangaThumbnails,
    required this.onOpen,
    required this.onBookLongPress,
    required this.onOpenGroup,
    this.showSourcePills = true,
    this.emptyWhenNoNovels = true,
    this.enrichingBookId,
  });

  int get _total => groups.length + books.length;

  @override
  Widget build(BuildContext context) {
    if (_total == 0) {
      if (!emptyWhenNoNovels) {
        return const SliverToBoxAdapter(child: SizedBox.shrink());
      }
      return const SliverToBoxAdapter(
        child: SizedBox(
          height: 280,
          child: EmptyState(
            icon: AppIcons.search,
            emoji: '🔎',
            title: 'No books found',
            subtitle: 'Try another title, author, genre, or format.',
          ),
        ),
      );
    }
    if (provider.cardVariant != LibraryCardVariant.list) {
      final variant = provider.cardVariant;
      return SliverPadding(
        padding: CatalogCardLayout.paddingFor(variant),
        sliver: SliverGrid(
          gridDelegate: CatalogCardLayout.gridDelegate(
            columns: provider.gridColumns,
            variant: variant,
            forGroupStacks: groups.isNotEmpty,
          ),
          delegate: SliverChildBuilderDelegate(
            (ctx, i) => StaggeredFadeScale(
              scope: 'library-book-shelf',
              index: i,
              child: _tile(ctx, i, variant),
            ),
            childCount: _total,
          ),
        ),
      );
    }
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      sliver: SliverList(
        delegate: SliverChildBuilderDelegate((ctx, index) {
          if (index.isOdd) return const SizedBox(height: 8);
          final i = index ~/ 2;
          return StaggeredFadeScale(
            scope: 'library-book-shelf',
            index: i,
            child: _tile(ctx, i, LibraryCardVariant.list),
          );
        }, childCount: _total * 2 - 1),
      ),
    );
  }

  Widget _tile(BuildContext context, int i, LibraryCardVariant variant) {
    if (i < groups.length) {
      final group = groups[i];
      return LibraryGroupStackCard(
        groupId: group.id,
        name: group.name,
        memberCount: group.members.length,
        covers: _groupCovers(context, group),
        listLayout: variant == LibraryCardVariant.list,
        variant: variant,
        minimalChrome: provider.minimalCards,
        showSourcePills: provider.showCardChrome,
        onTap: () => onOpenGroup(group),
      );
    }
    final book = books[i - groups.length];
    return LibraryBookCard(
      book: book,
      variant: variant,
      selected: provider.selectedIds.contains('b:${book.id}'),
      selectionMode: provider.selectionMode,
      showSourcePills: provider.showCardChrome,
      minimalChrome: provider.minimalCards,
      enriching: enrichingBookId == book.id,
      onTap: () => provider.selectionMode
          ? notifier.toggleSelection('b:${book.id}')
          : onOpen(book.id),
      onLongPress: () => provider.selectionMode
          ? notifier.toggleSelection('b:${book.id}')
          : onBookLongPress(book),
    );
  }

  List<GroupCoverSlot> _groupCovers(
    BuildContext context,
    LibraryGroupInfo group,
  ) {
    final booksById = {for (final b in provider.books) b.id: b};
    final mangasById = {for (final m in provider.mangas) m.id: m};
    final slots = <GroupCoverSlot>[];
    for (final m in group.orderedMembers) {
      if (m.isBook) {
        final book = booksById[m.itemId];
        if (book == null) continue;
        final path = book.coverPath;
        final ext = book.fileExtension.trim();
        slots.add(
          GroupCoverSlot(
            title: book.title,
            memberKey: m.memberKey,
            readingOrder: m.readingOrder,
            image: path != null && path.isNotEmpty && File(path).existsSync()
                ? ResizeImage(FileImage(File(path)), width: kMangaCoverDecodeWidth)
                : null,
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
            image: mangaCoverProvider(
              manga,
              localThumbPath: mangaThumbnails[manga.id],
            ),
            badge: provider.isNovelManga(manga)
                ? 'Novel'
                : (provider.extensionNames[manga.sourceId] ?? manga.sourceId),
          ),
        );
      }
    }
    return slots;
  }
}

class _MangaShelf extends StatelessWidget {
  final List<Manga> mangas;
  final List<LibraryGroupInfo> groups;
  final LibraryState provider;
  final LibraryNotifier notifier;
  final ValueChanged<Manga> onOpen;
  final ValueChanged<LibraryGroupInfo> onOpenGroup;
  final Map<int, String?> mangaThumbnails;
  final Map<String, String> extensionNames;
  final bool showSourcePills;
  final String? formatBadge;
  final String emptyTitle;
  final String emptySubtitle;

  const _MangaShelf({
    super.key,
    required this.mangas,
    required this.groups,
    required this.provider,
    required this.notifier,
    required this.onOpen,
    required this.onOpenGroup,
    this.mangaThumbnails = const {},
    this.extensionNames = const {},
    this.showSourcePills = true,
    this.formatBadge,
    this.emptyTitle = 'No manga found',
    this.emptySubtitle = 'Try another title, author, source, or genre.',
  });

  int get _total => groups.length + mangas.length;

  @override
  Widget build(BuildContext context) {
    if (_total == 0) {
      return SliverToBoxAdapter(
        child: SizedBox(
          height: 280,
          child: EmptyState(
            icon: AppIcons.search,
            emoji: '🔎',
            title: emptyTitle,
            subtitle: emptySubtitle,
          ),
        ),
      );
    }
    if (provider.cardVariant != LibraryCardVariant.list) {
      final variant = provider.cardVariant;
      return SliverPadding(
        padding: CatalogCardLayout.paddingFor(variant),
        sliver: SliverGrid(
          gridDelegate: CatalogCardLayout.gridDelegate(
            columns: provider.gridColumns,
            variant: variant,
            forGroupStacks: groups.isNotEmpty,
          ),
          delegate: SliverChildBuilderDelegate((ctx, i) {
            return StaggeredFadeScale(
              scope: 'library-manga-shelf-${formatBadge ?? 'manga'}',
              index: i,
              child: _tile(ctx, i, variant),
            );
          }, childCount: _total),
        ),
      );
    }
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      sliver: SliverList(
        delegate: SliverChildBuilderDelegate((ctx, index) {
          if (index.isOdd) return const SizedBox(height: 8);
          final i = index ~/ 2;
          return StaggeredFadeScale(
            scope: 'library-manga-shelf-${formatBadge ?? 'manga'}',
            index: i,
            child: _tile(ctx, i, LibraryCardVariant.list),
          );
        }, childCount: _total * 2 - 1),
      ),
    );
  }

  Widget _tile(BuildContext context, int i, LibraryCardVariant variant) {
    if (i < groups.length) {
      final group = groups[i];
      return LibraryGroupStackCard(
        groupId: group.id,
        name: group.name,
        memberCount: group.members.length,
        covers: _groupCovers(group),
        listLayout: variant == LibraryCardVariant.list,
        variant: variant,
        minimalChrome: provider.minimalCards,
        showSourcePills: provider.showCardChrome,
        onTap: () => onOpenGroup(group),
      );
    }
    final manga = mangas[i - groups.length];
    if (variant == LibraryCardVariant.list) {
      return _MangaLibraryRow(
        manga: manga,
        newChapterCount: provider.newChapters[manga.id] ?? 0,
        localImagePath: mangaThumbnails[manga.id],
        selected: provider.selectedIds.contains('m:${manga.id}'),
        selectionMode: provider.selectionMode,
        extensionName: extensionNames[manga.sourceId] ?? manga.sourceId,
        showSourcePills: showSourcePills,
        onTap: () => provider.selectionMode
            ? notifier.toggleSelection('m:${manga.id}')
            : onOpen(manga),
        onLongPress: () => notifier.toggleSelection('m:${manga.id}'),
      );
    }
    return _MangaLibraryCard(
      manga: manga,
      newChapterCount: provider.newChapters[manga.id] ?? 0,
      localImagePath: mangaThumbnails[manga.id],
      selected: provider.selectedIds.contains('m:${manga.id}'),
      selectionMode: provider.selectionMode,
      extensionName: extensionNames[manga.sourceId] ?? manga.sourceId,
      showSourcePills: showSourcePills,
      showUnreadBadge: true,
      showContinueButton: provider.showContinueButton,
      formatBadge: provider.minimalCards ? null : formatBadge,
      variant: variant,
      onContinue: () => onOpen(manga),
      onTap: () => provider.selectionMode
          ? notifier.toggleSelection('m:${manga.id}')
          : onOpen(manga),
      onLongPress: () => notifier.toggleSelection('m:${manga.id}'),
    );
  }

  List<GroupCoverSlot> _groupCovers(LibraryGroupInfo group) {
    final booksById = {for (final b in provider.books) b.id: b};
    final mangasById = {for (final m in provider.mangas) m.id: m};
    final slots = <GroupCoverSlot>[];
    for (final m in group.orderedMembers) {
      if (m.isBook) {
        final book = booksById[m.itemId];
        if (book == null) continue;
        final path = book.coverPath;
        final ext = book.fileExtension.trim();
        slots.add(
          GroupCoverSlot(
            title: book.title,
            memberKey: m.memberKey,
            readingOrder: m.readingOrder,
            image: path != null && path.isNotEmpty && File(path).existsSync()
                ? ResizeImage(FileImage(File(path)), width: kMangaCoverDecodeWidth)
                : null,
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
            image: mangaCoverProvider(
              manga,
              localThumbPath: mangaThumbnails[manga.id],
            ),
            badge: provider.isNovelManga(manga)
                ? 'Novel'
                : (extensionNames[manga.sourceId] ?? manga.sourceId),
          ),
        );
      }
    }
    return slots;
  }
}

// ── Manga library cards ────────────────────────────────────────────────

class _MangaLibraryCard extends ConsumerWidget {
  final Manga manga;
  final VoidCallback onTap;
  final String? localImagePath;
  final bool selected;
  final bool selectionMode;
  final VoidCallback? onLongPress;
  final String? extensionName;
  final bool showSourcePills;
  final LibraryCardVariant variant;
  final int newChapterCount;
  final bool showUnreadBadge;
  final bool showContinueButton;
  final VoidCallback? onContinue;
  final String? formatBadge;

  const _MangaLibraryCard({
    required this.manga,
    required this.onTap,
    this.localImagePath,
    this.selected = false,
    this.selectionMode = false,
    this.onLongPress,
    this.extensionName,
    this.showSourcePills = true,
    this.variant = LibraryCardVariant.grid,
    this.newChapterCount = 0,
    this.showUnreadBadge = true,
    this.showContinueButton = false,
    this.onContinue,
    this.formatBadge,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final headers = ref.watch(sourceImageHeadersProvider(manga.sourceId)).value;
    final coverOnly = variant == LibraryCardVariant.coverOnly;
    if (variant == LibraryCardVariant.overlay || coverOnly) {
      return AnimatedPress(
        onTap: onTap,
        onLongPress: onLongPress,
        scaleDown: 0.99,
        child: RepaintBoundary(
          child: ClipRRect(
          borderRadius: AppSpacing.brMd,
          child: AspectRatio(
            aspectRatio: 0.65,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Positioned.fill(
                  child: localImagePath != null
                      ? Image.file(
                          File(localImagePath!),
                          width: double.infinity,
                          fit: BoxFit.cover,
                          cacheWidth: kMangaCoverDecodeWidth,
                          gaplessPlayback: true,
                          filterQuality: FilterQuality.low,
                          errorBuilder: (_, _, _) => _placeholder(c),
                        )
                      : manga.imageUrl != null && manga.imageUrl!.isNotEmpty
                      ? Image(
                          image: cachedCover(manga.imageUrl!, headers: headers),
                          width: double.infinity,
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                          filterQuality: FilterQuality.low,
                          errorBuilder: (_, _, _) => _placeholder(c),
                        )
                      : _placeholder(c),
                ),
                if (!coverOnly)
                  Positioned.fill(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: [
                            Colors.black.withValues(alpha: 0.75),
                            Colors.black.withValues(alpha: 0.35),
                            Colors.transparent,
                          ],
                          stops: const [0.0, 0.35, 1.0],
                        ),
                      ),
                    ),
                  ),
                  if (showSourcePills)
                    Positioned(
                      top: 6,
                      left: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.7),
                          borderRadius: AppSpacing.brPill,
                        ),
                        child: Text(
                          extensionName ?? manga.sourceId,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  if (formatBadge != null && formatBadge!.isNotEmpty)
                    Positioned(
                      left: 6,
                      bottom: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.7),
                          borderRadius: AppSpacing.brPill,
                        ),
                        child: Text(
                          formatBadge!,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  if (showUnreadBadge && newChapterCount > 0)
                  Positioned(
                    top: 6,
                    right: 6,
                    child: NewChapterCountBadge(count: newChapterCount),
                  ),
                if (showContinueButton &&
                    newChapterCount > 0 &&
                    onContinue != null &&
                    !selectionMode)
                  Positioned(
                    right: 8,
                    bottom: 8,
                    child: _ContinueFab(onTap: onContinue!),
                  ),
                if (selectionMode)
                  Positioned(
                    top: 8,
                    right: 8,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 180),
                      width: 24,
                      height: 24,
                      decoration: BoxDecoration(
                        color: selected
                            ? c.accent
                            : Colors.black.withValues(alpha: 0.4),
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white, width: 1.5),
                      ),
                      child: selected
                          ? Icon(Icons.check, size: 14, color: c.onAccent)
                          : null,
                    ),
                  ),
                if (!coverOnly)
                  Positioned(
                    left: 8,
                    right: showContinueButton && newChapterCount > 0 ? 48 : 8,
                    bottom: 8,
                    child: Text(
                      manga.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        height: 1.3,
                        shadows: const [
                          Shadow(
                            blurRadius: 4,
                            color: Colors.black54,
                            offset: Offset(0, 1),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        ),
      );
    }
    return AnimatedPress(
      onTap: onTap,
      onLongPress: onLongPress,
      scaleDown: 0.97,
      child: RepaintBoundary(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: AppSpacing.brMd,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    localImagePath != null
                        ? Image.file(
                            File(localImagePath!),
                            fit: BoxFit.cover,
                            cacheWidth: kMangaCoverDecodeWidth,
                            gaplessPlayback: true,
                            filterQuality: FilterQuality.low,
                            errorBuilder: (_, _, _) => _placeholder(c),
                          )
                        : manga.imageUrl != null && manga.imageUrl!.isNotEmpty
                        ? Image(
                            image: cachedCover(
                              manga.imageUrl!,
                              headers: headers,
                            ),
                            fit: BoxFit.cover,
                            gaplessPlayback: true,
                            filterQuality: FilterQuality.low,
                            errorBuilder: (_, _, _) => _placeholder(c),
                          )
                        : _placeholder(c),
                  if (showSourcePills)
                    Positioned(
                      top: 6,
                      left: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.65),
                          borderRadius: AppSpacing.brPill,
                        ),
                        child: Text(
                          extensionName ?? manga.sourceId,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 9,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                if (showUnreadBadge && newChapterCount > 0)
                  Positioned(
                    top: 6,
                    right: 6,
                    child: NewChapterCountBadge(count: newChapterCount),
                  ),
                if (showContinueButton &&
                    newChapterCount > 0 &&
                    onContinue != null &&
                    !selectionMode)
                  Positioned(
                    right: 8,
                    bottom: 8,
                    child: _ContinueFab(onTap: onContinue!),
                  ),
                if (selectionMode)
                  Positioned(
                    top: 8,
                    right: 8,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 180),
                      width: 24,
                      height: 24,
                      decoration: BoxDecoration(
                        color: selected
                            ? c.accent
                            : Colors.black.withValues(alpha: 0.4),
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white, width: 1.5),
                      ),
                      child: selected
                          ? Icon(Icons.check, size: 14, color: c.onAccent)
                          : null,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            manga.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: c.textSecondary,
              fontSize: 12,
              fontWeight: FontWeight.w500,
              height: 16 / 12,
            ),
          ),
          if (!showSourcePills &&
              extensionName != null &&
              extensionName!.isNotEmpty)
            Text(
              extensionName!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: c.textSecondary, fontSize: 11),
            )
          else if (manga.author != null && manga.author!.isNotEmpty)
            Text(
              manga.author!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: c.textSecondary, fontSize: 11),
            ),
          ],
        ),
        ),
    );
  }

  Widget _placeholder(KomaColors c) => ColoredBox(
    color: c.iconWell,
    child: Center(
      child: Icon(Icons.image_outlined, size: 28, color: c.textTertiary),
    ),
  );
}

class _MangaLibraryRow extends ConsumerWidget {
  final Manga manga;
  final VoidCallback onTap;
  final String? localImagePath;
  final bool selected;
  final bool selectionMode;
  final VoidCallback? onLongPress;
  final String? extensionName;
  final bool showSourcePills;
  final int newChapterCount;

  const _MangaLibraryRow({
    required this.manga,
    required this.onTap,
    this.localImagePath,
    this.selected = false,
    this.selectionMode = false,
    this.onLongPress,
    this.extensionName,
    this.showSourcePills = true,
    this.newChapterCount = 0,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final headers = ref.watch(sourceImageHeadersProvider(manga.sourceId)).value;
    return Padding(
      padding: EdgeInsets.zero,
      child: AnimatedPress(
        onTap: onTap,
        onLongPress: onLongPress,
        scaleDown: 0.99,
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: selected ? c.accentMuted : c.surface,
            borderRadius: AppSpacing.brMd,
          ),
          child: Row(
            children: [
              if (selectionMode) ...[
                Icon(
                  selected ? Icons.check_circle : Icons.radio_button_unchecked,
                  size: 22,
                  color: selected ? c.accent : c.textTertiary,
                ),
                const SizedBox(width: 12),
              ],
              RepaintBoundary(
                child: Stack(
                  children: [
                    ClipRRect(
                      borderRadius: const BorderRadius.all(Radius.circular(3)),
                      child: localImagePath != null
                          ? Image.file(
                              File(localImagePath!),
                              width: 52,
                              height: 74,
                              fit: BoxFit.cover,
                              cacheWidth: kMangaCoverDecodeWidth,
                              gaplessPlayback: true,
                              filterQuality: FilterQuality.low,
                              errorBuilder: (_, _, _) => _placeholder(c, 52, 74),
                            )
                          : manga.imageUrl != null && manga.imageUrl!.isNotEmpty
                          ? Image(
                              image: cachedCover(
                                manga.imageUrl!,
                                headers: headers,
                                width: kMangaCoverDecodeWidth,
                              ),
                              width: 52,
                              height: 74,
                              fit: BoxFit.cover,
                              gaplessPlayback: true,
                              filterQuality: FilterQuality.low,
                              errorBuilder: (_, _, _) => _placeholder(c, 52, 74),
                            )
                          : _placeholder(c, 52, 74),
                    ),
                  if (showSourcePills)
                    Positioned(
                      top: 2,
                      left: 2,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.7),
                          borderRadius: AppSpacing.brPill,
                        ),
                        child: Text(
                          extensionName ?? manga.sourceId,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 9,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  if (newChapterCount > 0)
                    Positioned(
                      top: 2,
                      right: 2,
                      child: NewChapterCountBadge(
                        count: newChapterCount,
                        small: true,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      manga.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: c.textPrimary,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (!showSourcePills) ...[
                      const SizedBox(height: 2),
                      Text(
                        extensionName ?? manga.sourceId,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: c.textSecondary, fontSize: 12),
                      ),
                    ],
                    if (manga.author != null && manga.author!.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        manga.author!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: c.textSecondary, fontSize: 11),
                      ),
                    ],
                  ],
                ),
              ),
              if (newChapterCount > 0)
                NewChapterCountBadge(count: newChapterCount)
              else
                Icon(Icons.chevron_right, size: 16, color: c.textTertiary),
            ],
          ),
        ),
      ),
    );
  }

  Widget _placeholder(KomaColors c, double w, double h) => Container(
    width: w,
    height: h,
    color: c.surfaceMuted,
    child: Center(
      child: Icon(Icons.image_outlined, size: 24, color: c.textTertiary),
    ),
  );
}

/// Continue FAB overlaid on manga covers when new chapters are waiting.
class _ContinueFab extends StatelessWidget {
  const _ContinueFab({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: c.accent,
      shape: const CircleBorder(),
      elevation: 2,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Icon(Icons.play_arrow_rounded, size: 18, color: c.onAccent),
        ),
      ),
    );
  }
}
