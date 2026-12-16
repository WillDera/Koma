import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/models/book.dart';
import '../../core/models/library_group.dart';
import '../../core/models/manga.dart';
import '../../core/services/group_display_prefs.dart';
import '../../core/services/metadata_enrichment_service.dart';
import '../../core/recommendations/library_hub_models.dart';
import '../../core/recommendations/library_hub_providers.dart';
import '../../router/router.dart';
import '../../widgets/catalog_card_layout.dart';
import '../../widgets/catalog_cover_card.dart';
import '../../widgets/library_book_card.dart';
import '../../widgets/library_group_stack_card.dart';
import '../../widgets/library_hub_ring.dart';
import '../../widgets/media_rail.dart';
import '../../widgets/screen_chrome.dart';
import 'library_provider.dart';
import 'library_section.dart';

class LibraryRailsSection extends ConsumerWidget {
  const LibraryRailsSection({
    super.key,
    required this.provider,
    required this.books,
    required this.novels,
    required this.mangas,
    required this.shelfMangas,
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
  final List<Manga> shelfMangas;
  final List<LibraryGroupInfo> groups;
  final Map<int, String?> mangaThumbnails;
  final ImageProvider? Function(Book) bookCover;
  final ImageProvider? Function(Manga) mangaCover;
  final List<GroupCoverSlot> Function(LibraryGroupInfo) groupCovers;
  final void Function(LibrarySection) onViewAll;
  final void Function(BuildContext, int) onOpenBook;
  final void Function(BuildContext, Manga) onOpenManga;
  final void Function(BuildContext, LibraryGroupInfo) onOpenGroup;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final continueAsync = ref.watch(libraryHubContinueProvider);
    final rankedAsync = ref.watch(libraryHubRankedProvider);
    final exploreAsync = ref.watch(libraryHubExploreProvider);
    final groupDisplay =
        ref.watch(groupDisplayProvider).value ?? const GroupDisplaySettings();

    final children = <Widget>[];
    final salt = hubCoverSalt();

    // Shelf always from the filtered and sorted lists the rails use — never
    // wait on the recommendation engine for covers / View more to work.
    final shelfEntries = hubShelfFromLibrary(
      books: books,
      mangas: shelfMangas,
    );
    final mangaIdByTitle = <String, int>{
      for (final m in [...provider.mangas, ...provider.allMangas])
        m.name.trim().toLowerCase(): m.id,
    };
    final continueEntries = () {
      final fromAsync = continueAsync.asData?.value;
      if (fromAsync != null && fromAsync.isNotEmpty) return fromAsync;
      final fromBooks = hubContinueFromBooks(books);
      if (fromBooks.isNotEmpty) return fromBooks;
      // Soft fallback: recent shelf so Continue isn't dead with a full library.
      return shelfEntries.take(8).toList(growable: false);
    }();
    final rankedEntries = rankedAsync.asData?.value;
    final libraryEntries = (rankedEntries != null && rankedEntries.isNotEmpty)
        ? rankedEntries
        : shelfEntries;
    final exploreFace =
        exploreAsync.asData?.value ??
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
          newChapters: provider.newChapters,
          mangaIdByTitle: mangaIdByTitle,
          minimalChrome: provider.minimalCards,
          loading:
              (continueAsync.isLoading && continueAsync.asData == null) ||
              (rankedAsync.isLoading && rankedAsync.asData == null),
        ),
      );
    }

    if (books.isNotEmpty) {
      final preview = books.take(12).toList();
      // Watch enrichment only for the Books rail so progress ticks do not
      // rebuild the hub or the other rails.
      children.add(
        Consumer(
          builder: (context, ref, _) {
            final enrichment = ref.watch(metadataEnrichmentProvider);
            return MediaRail(
              title: 'Books',
              subtitle: '${books.length} titles',
              onViewAll: () => onViewAll(LibrarySection.books),
              itemCount: preview.length,
              itemBuilder: (context, i) {
                final item = preview[i];
                final ext = item.fileExtension.trim();
                final variant = CatalogCardLayout.gridVariant(
                  provider.cardVariant,
                );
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
                      enriching:
                          enrichment.running &&
                          enrichment.activeBookId == item.id,
                      onTap: () => onOpenBook(context, item.id),
                    ),
                  ),
                );
              },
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
          onViewAll: () => onViewAll(LibrarySection.novels),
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
          onViewAll: () => onViewAll(LibrarySection.manga),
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
      final groupLabel = groups.length == 1
          ? '1 group'
          : '${groups.length} groups';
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
          message:
              'Your library will show up here as rails once you add titles.',
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }
}
