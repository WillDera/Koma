import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app.dart' show routeObserver;
import '../../core/models/book.dart';
import '../../core/models/chapter.dart';
import '../../core/models/library_group.dart';
import '../../core/models/manga.dart';
import '../../core/providers.dart';
import '../../core/services/android_storage_access.dart';
import '../../core/services/cache_service.dart';
import '../../core/services/ebook_media_store.dart';
import '../../core/services/ebook_service.dart';
import '../../core/services/koma_package_store.dart';
import '../../core/services/local_cbz_prefs.dart';
import '../../core/services/local_cbz_scanner.dart';
import '../../core/services/local_source_watcher.dart';
import '../../core/services/metadata_enrichment_service.dart';
import '../../core/services/user_profile.dart';
import '../../core/services/web_scraper_service.dart';
import '../../core/utils/image_cache.dart';
import '../../core/utils/image_headers.dart';
import '../../router/book_navigation.dart';
import '../../router/router.dart';
import '../../theme/app_icons.dart';
import '../../theme/app_theme.dart';
import '../../widgets/dialog_sheet.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/icon_button_round.dart';
import '../../widgets/import_sheet.dart';
import '../../widgets/library_header.dart';
import '../../widgets/library_layout_sheet.dart';
import '../../widgets/loading_skeleton.dart';
import '../../widgets/one_hand_spacer.dart';
import '../../widgets/premium_button.dart';
import '../../widgets/screen_chrome.dart';
import '../../widgets/toast.dart';
import 'hidden_library_screen.dart';
import 'library_covers.dart';
import 'library_filter_sheet.dart';
import 'library_group_modal.dart';
import 'library_nav_satellite.dart';
import 'library_open.dart';
import 'library_provider.dart';
import 'library_query.dart';
import 'library_rails.dart';
import 'library_section.dart';
import 'library_selection.dart';
import 'library_selection_actions.dart';
import 'library_selection_header.dart';
import 'library_shelves.dart';

class LibraryScreen extends ConsumerStatefulWidget {
  const LibraryScreen({super.key});

  @override
  ConsumerState<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends ConsumerState<LibraryScreen> with RouteAware {
  final ScrollController _scrollCtrl = ScrollController();
  bool _importingFile = false;

  /// Sort, search and filters live in [libraryQueryProvider] so a query change
  /// filters the shelves once, not on every screen rebuild.
  final Map<int, String?> _mangaThumbnails = {};
  final LocalSourceWatcher _localWatcher = LocalSourceWatcher();
  bool _localScanBusy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(libraryProvider.notifier).loadBooks();
      _loadThumbnails();
      refreshLibraryContinue(ref);
      _startLocalWatcher();
      _syncNavSatellite(
        ref.read(libraryProvider),
        ref.read(librarySelectionProvider),
      );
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
      refreshLibraryContinue(ref);
    });
    ref.listenManual(libraryProvider, (prev, next) {
      _syncNavSatellite(next, ref.read(librarySelectionProvider));
    });
    ref.listenManual(librarySelectionProvider, (prev, next) {
      _syncNavSatellite(ref.read(libraryProvider), next);
    });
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
      final paths = await loadMangaThumbnails(ref.read(libraryProvider).mangas);
      if (!mounted) return;
      setState(() {
        _mangaThumbnails
          ..clear()
          ..addAll(paths);
      });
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
    _scrollCtrl.dispose();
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
    refreshLibraryContinue(ref);
  }

  void _onSatelliteAdd() => _showImportOptions(context);

  void _onSatelliteHide() =>
      LibrarySelectionActions(ref: ref, context: context).hideSelected();

  void _syncNavSatellite(LibraryState provider, LibrarySelection selection) {
    final showActions =
        !provider.loading &&
        (provider.books.isNotEmpty || provider.mangas.isNotEmpty);
    final showHide = showActions && selection.mode && selection.keys.isNotEmpty;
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
    return ScreenBackdrop(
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
    );
  }

  // ── Body dispatcher ─────────────────────────────────────────────────

  Widget _body(BuildContext context, LibraryState provider) {
    if (provider.loading && provider.books.isEmpty && provider.mangas.isEmpty) {
      return _loading(context, provider.gridColumns);
    }
    // A failed source poll must keep the stored library on screen; the
    // refresh toast reports it. Only a failed load with no data is fatal.
    if (provider.error != null &&
        provider.books.isEmpty &&
        provider.mangas.isEmpty) {
      return _error(context, provider);
    }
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
    context.pushNamed(Routes.librarySection, extra: section);
  }

  Widget _combined(BuildContext context, LibraryState provider) {
    // Simple mode: one vertical list of every title — no rails, no view-all.
    if (provider.isSimpleDisplay) return _simpleBody(context, provider);
    final visible = ref.watch(libraryVisibleProvider);
    final selection = ref.watch(librarySelectionProvider);
    return RefreshIndicator(
      color: context.colors.accent,
      backgroundColor: context.colors.surface,
      onRefresh: _refresh,
      child: CustomScrollView(
        controller: _scrollCtrl,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          const SliverToBoxAdapter(child: OneHandSpacer()),
          if (selection.mode)
            SliverPersistentHeader(
              pinned: true,
              delegate: LibraryPinnedSelectionHeaderDelegate(
                background: context.colors.bg,
                border: context.colors.border,
                child: _selectionHeader(provider, selection),
              ),
            )
          else
            SliverToBoxAdapter(child: _header(context, provider)),
          // Isolated Consumer: hub / enrichment / groupDisplay ticks rebuild
          // only this sliver, not the whole library screen mid-scroll.
          SliverToBoxAdapter(
            child: LibraryRailsSection(
              provider: provider,
              books: visible.books,
              novels: visible.novels,
              mangas: visible.mangas,
              shelfMangas: visible.shelfMangas,
              groups: visible.groups,
              mangaThumbnails: _mangaThumbnails,
              bookCover: bookFileCover,
              mangaCover: _mangaCoverProvider,
              groupCovers: (g) => groupCoverSlots(
                g,
                provider: provider,
                mangaThumbnails: _mangaThumbnails,
                bookCover: bookFileCover,
                mangaCover: _mangaCoverProvider,
                maxSlots: 3,
              ),
              onViewAll: _openViewAll,
              onOpenBook: _openBook,
              onOpenManga: _openManga,
              onOpenGroup: _openGroup,
            ),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 100)),
        ],
      ),
    );
  }

  /// Full refresh: rescan the local folder, reload, poll sources, refresh
  /// Continue and thumbnails. A failed source poll shows a toast.
  Future<void> _refresh() async {
    await _scanLocalCbzQuietly();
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

  /// Simple mode: every title in one vertical grid/list (no rails/groups).
  Widget _simpleBody(BuildContext context, LibraryState provider) {
    final items = ref.watch(libraryVisibleProvider).simpleItems;
    final selection = ref.watch(librarySelectionProvider);
    return RefreshIndicator(
      color: context.colors.accent,
      backgroundColor: context.colors.surface,
      onRefresh: _refresh,
      child: CustomScrollView(
        controller: _scrollCtrl,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          const SliverToBoxAdapter(child: OneHandSpacer()),
          if (selection.mode)
            SliverPersistentHeader(
              pinned: true,
              delegate: LibraryPinnedSelectionHeaderDelegate(
                background: context.colors.bg,
                border: context.colors.border,
                child: _selectionHeader(provider, selection),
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
              selection: selection,
              onToggleSelection: _toggleSelection,
              mangaThumbnails: _mangaThumbnails,
              bookCover: bookFileCover,
              mangaCover: _mangaCoverProvider,
              enrichingBookId: ref
                  .watch(metadataEnrichmentProvider)
                  .activeBookId,
              onOpenBook: _openBook,
              onOpenManga: _openManga,
              onBookLongPress: _actions.showBookActions,
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 100)),
        ],
      ),
    );
  }

  ImageProvider? _mangaCoverProvider(Manga manga) {
    final headers = ref.read(sourceImageHeadersProvider(manga.sourceId)).value;
    return mangaCoverProvider(
      manga,
      localThumbPath: _mangaThumbnails[manga.id],
      headers: headers,
    );
  }

  // ── Header ──────────────────────────────────────────────────────────

  void _toggleSelection(String key) {
    ref.read(librarySelectionProvider.notifier).toggle(key);
  }

  LibrarySelectionActions get _actions =>
      LibrarySelectionActions(ref: ref, context: context);

  /// Multiselect header: count, select all, one actions menu, cancel.
  Widget _selectionHeader(LibraryState provider, LibrarySelection selection) {
    final actions = _actions;
    final showMerge = selection.hasManga && actions.selectedMangaPair() != null;
    return LibrarySelectionHeader(
      count: selection.count,
      onSelectAll: () =>
          actions.selectAll(books: true, mangas: true, novels: true),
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
          onSelected: selection.hasBooks
              ? () => actions.exportEbooks(provider)
              : null,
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

  Widget _header(BuildContext context, LibraryState provider) {
    final c = context.colors;
    return LibraryHeader(
      title: ref.watch(userProfileProvider).libraryTitle,
      subtitle: _libraryHomeSubtitle(provider),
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
    showLibraryFilterSheet(
      context,
      ref,
      section: LibrarySection.books,
      simple: ref.read(libraryProvider).isSimpleDisplay,
    );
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

  void _openBook(BuildContext context, int bookId) =>
      openLibraryBook(ref, context, bookId);

  void _openManga(BuildContext context, Manga manga) =>
      openLibraryManga(ref, context, manga);
}

String _libraryHomeSubtitle(LibraryState provider) {
  final parts = <String>['${provider.books.length} books'];
  if (provider.novelMangas.isNotEmpty) {
    parts.add('${provider.novelMangas.length} novels');
  }
  parts.add('${provider.comicMangas.length} manga/comics');
  return parts.join(' · ');
}
