import 'package:flutter/material.dart';

import '../../core/models/book.dart';
import '../../core/models/library_group.dart';
import '../../core/models/manga.dart';
import '../../theme/app_icons.dart';
import '../../widgets/catalog_card_layout.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/library_book_card.dart';
import '../../widgets/library_group_stack_card.dart';
import '../../widgets/screen_chrome.dart';
import 'library_cards.dart';
import 'library_covers.dart';
import 'library_provider.dart';
import 'library_query.dart';
import 'library_selection.dart';

class SimpleLibraryShelf extends StatelessWidget {
  const SimpleLibraryShelf({
    super.key,
    required this.items,
    required this.provider,
    required this.selection,
    required this.onToggleSelection,
    required this.mangaThumbnails,
    required this.bookCover,
    required this.mangaCover,
    required this.onOpenBook,
    required this.onOpenManga,
    required this.onBookLongPress,
    this.enrichingBookId,
  });

  final List<SimpleLibraryItem> items;
  final LibraryState provider;
  final LibrarySelection selection;
  final void Function(String key) onToggleSelection;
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
        selected: selection.contains('b:${book.id}'),
        selectionMode: selection.mode,
        showSourcePills: provider.showCardChrome,
        minimalChrome: provider.minimalCards,
        enriching: enrichingBookId == book.id,
        onTap: () => selection.mode
            ? onToggleSelection('b:${book.id}')
            : onOpenBook(context, book.id),
        onLongPress: () => selection.mode
            ? onToggleSelection('b:${book.id}')
            : onBookLongPress(book),
      );
    }
    final manga = item.manga!;
    if (variant == LibraryCardVariant.list) {
      return MangaLibraryRow(
        manga: manga,
        newChapterCount: provider.newChapters[manga.id] ?? 0,
        localImagePath: mangaThumbnails[manga.id],
        selected: selection.contains('m:${manga.id}'),
        selectionMode: selection.mode,
        extensionName:
            provider.extensionNames[manga.sourceId] ?? manga.sourceId,
        showSourcePills: provider.showCardChrome,
        onTap: () => selection.mode
            ? onToggleSelection('m:${manga.id}')
            : onOpenManga(context, manga),
        onLongPress: () => onToggleSelection('m:${manga.id}'),
      );
    }
    return MangaLibraryCard(
      manga: manga,
      newChapterCount: provider.newChapters[manga.id] ?? 0,
      localImagePath: mangaThumbnails[manga.id],
      selected: selection.contains('m:${manga.id}'),
      selectionMode: selection.mode,
      extensionName: provider.extensionNames[manga.sourceId] ?? manga.sourceId,
      showSourcePills: provider.showCardChrome,
      showUnreadBadge: true,
      showContinueButton: provider.showContinueButton,
      formatBadge: item.isNovel && !provider.minimalCards ? 'Novel' : null,
      variant: variant,
      onContinue: () => onOpenManga(context, manga),
      onTap: () => selection.mode
          ? onToggleSelection('m:${manga.id}')
          : onOpenManga(context, manga),
      onLongPress: () => onToggleSelection('m:${manga.id}'),
    );
  }
}

class LibraryBookShelf extends StatelessWidget {
  final List<Book> books;
  final List<LibraryGroupInfo> groups;
  final LibraryState provider;
  final LibrarySelection selection;
  final void Function(String key) onToggleSelection;
  final Map<int, String?> mangaThumbnails;
  final ValueChanged<int> onOpen;
  final ValueChanged<Book> onBookLongPress;
  final ValueChanged<LibraryGroupInfo> onOpenGroup;
  final bool showSourcePills;

  /// When novels are also shown below this shelf, skip the empty state here.
  final bool emptyWhenNoNovels;

  /// Book id currently fetching metadata, if any.
  final int? enrichingBookId;

  const LibraryBookShelf({
    super.key,
    required this.books,
    required this.groups,
    required this.provider,
    required this.selection,
    required this.onToggleSelection,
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
        covers: groupCoverSlots(
          group,
          provider: provider,
          mangaThumbnails: mangaThumbnails,
        ),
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
      selected: selection.contains('b:${book.id}'),
      selectionMode: selection.mode,
      showSourcePills: provider.showCardChrome,
      minimalChrome: provider.minimalCards,
      enriching: enrichingBookId == book.id,
      onTap: () =>
          selection.mode ? onToggleSelection('b:${book.id}') : onOpen(book.id),
      onLongPress: () => selection.mode
          ? onToggleSelection('b:${book.id}')
          : onBookLongPress(book),
    );
  }
}

class LibraryMangaShelf extends StatelessWidget {
  final List<Manga> mangas;
  final List<LibraryGroupInfo> groups;
  final LibraryState provider;
  final LibrarySelection selection;
  final void Function(String key) onToggleSelection;
  final ValueChanged<Manga> onOpen;
  final ValueChanged<LibraryGroupInfo> onOpenGroup;
  final Map<int, String?> mangaThumbnails;
  final Map<String, String> extensionNames;
  final bool showSourcePills;
  final String? formatBadge;
  final String emptyTitle;
  final String emptySubtitle;

  const LibraryMangaShelf({
    super.key,
    required this.mangas,
    required this.groups,
    required this.provider,
    required this.selection,
    required this.onToggleSelection,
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
        covers: groupCoverSlots(
          group,
          provider: provider,
          mangaThumbnails: mangaThumbnails,
        ),
        listLayout: variant == LibraryCardVariant.list,
        variant: variant,
        minimalChrome: provider.minimalCards,
        showSourcePills: provider.showCardChrome,
        onTap: () => onOpenGroup(group),
      );
    }
    final manga = mangas[i - groups.length];
    if (variant == LibraryCardVariant.list) {
      return MangaLibraryRow(
        manga: manga,
        newChapterCount: provider.newChapters[manga.id] ?? 0,
        localImagePath: mangaThumbnails[manga.id],
        selected: selection.contains('m:${manga.id}'),
        selectionMode: selection.mode,
        extensionName: extensionNames[manga.sourceId] ?? manga.sourceId,
        showSourcePills: showSourcePills,
        onTap: () =>
            selection.mode ? onToggleSelection('m:${manga.id}') : onOpen(manga),
        onLongPress: () => onToggleSelection('m:${manga.id}'),
      );
    }
    return MangaLibraryCard(
      manga: manga,
      newChapterCount: provider.newChapters[manga.id] ?? 0,
      localImagePath: mangaThumbnails[manga.id],
      selected: selection.contains('m:${manga.id}'),
      selectionMode: selection.mode,
      extensionName: extensionNames[manga.sourceId] ?? manga.sourceId,
      showSourcePills: showSourcePills,
      showUnreadBadge: true,
      showContinueButton: provider.showContinueButton,
      formatBadge: provider.minimalCards ? null : formatBadge,
      variant: variant,
      onContinue: () => onOpen(manga),
      onTap: () =>
          selection.mode ? onToggleSelection('m:${manga.id}') : onOpen(manga),
      onLongPress: () => onToggleSelection('m:${manga.id}'),
    );
  }
}
