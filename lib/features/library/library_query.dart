import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/book.dart';
import '../../core/models/library_group.dart';
import '../../core/models/manga.dart';
import '../../core/providers.dart';
import 'library_provider.dart';

/// Sort order for the library shelves.
enum LibrarySortType { alphabetical, author, progress }

/// Filters the library shelves can include or exclude on.
enum LibraryFilterType { unread, newlyAdded, newChapters }

/// Tri-state for one [LibraryFilterType].
enum LibraryFilterMode { none, include, exclude }

/// Search text, filters, sort order and category for the library shelves.
///
/// This is UI state, not library data, so it lives in its own provider and
/// never touches [LibraryState].
class LibraryQuery {
  const LibraryQuery({
    this.bookQuery = '',
    this.mangaQuery = '',
    this.filters = const {},
    this.sort = LibrarySortType.alphabetical,
    this.categoryId,
  });

  /// Search text for books and novels (and the whole simple list).
  final String bookQuery;

  /// Search text for manga/comics.
  final String mangaQuery;

  final Map<LibraryFilterType, LibraryFilterMode> filters;
  final LibrarySortType sort;
  final int? categoryId;

  /// True when any filter dot should show on the header button.
  bool get hasActiveFilter =>
      filters.values.any((mode) => mode != LibraryFilterMode.none) ||
      categoryId != null ||
      bookQuery.trim().isNotEmpty ||
      mangaQuery.trim().isNotEmpty;

  LibraryQuery copyWith({
    String? bookQuery,
    String? mangaQuery,
    Map<LibraryFilterType, LibraryFilterMode>? filters,
    LibrarySortType? sort,
    int? Function()? categoryId,
  }) {
    return LibraryQuery(
      bookQuery: bookQuery ?? this.bookQuery,
      mangaQuery: mangaQuery ?? this.mangaQuery,
      filters: filters ?? this.filters,
      sort: sort ?? this.sort,
      categoryId: categoryId != null ? categoryId() : this.categoryId,
    );
  }
}

class LibraryQueryNotifier extends Notifier<LibraryQuery> {
  /// Typing settles for this long before the shelves re-filter.
  static const Duration _typeDebounce = Duration(milliseconds: 200);

  Timer? _bookTimer;
  Timer? _mangaTimer;

  @override
  LibraryQuery build() {
    ref.onDispose(() {
      _bookTimer?.cancel();
      _mangaTimer?.cancel();
    });
    return const LibraryQuery();
  }

  void setBookQuery(String value) {
    _bookTimer?.cancel();
    if (value == state.bookQuery) return;
    _bookTimer = Timer(_typeDebounce, () {
      state = state.copyWith(bookQuery: value);
    });
  }

  void setMangaQuery(String value) {
    _mangaTimer?.cancel();
    if (value == state.mangaQuery) return;
    _mangaTimer = Timer(_typeDebounce, () {
      state = state.copyWith(mangaQuery: value);
    });
  }

  /// none → include → exclude → none.
  void toggleFilter(LibraryFilterType filter) {
    final next = Map<LibraryFilterType, LibraryFilterMode>.from(state.filters);
    next[filter] = switch (next[filter] ?? LibraryFilterMode.none) {
      LibraryFilterMode.none => LibraryFilterMode.include,
      LibraryFilterMode.include => LibraryFilterMode.exclude,
      LibraryFilterMode.exclude => LibraryFilterMode.none,
    };
    state = state.copyWith(filters: next);
  }

  void setSort(LibrarySortType value) {
    if (value == state.sort) return;
    state = state.copyWith(sort: value);
  }

  void setCategory(int? id) {
    if (id == state.categoryId) return;
    state = state.copyWith(categoryId: () => id);
  }
}

final libraryQueryProvider =
    NotifierProvider<LibraryQueryNotifier, LibraryQuery>(
      LibraryQueryNotifier.new,
    );

/// One row/cell in the simple library list.
class SimpleLibraryItem {
  const SimpleLibraryItem.book(this.book) : manga = null, isNovel = false;

  const SimpleLibraryItem.manga(this.manga, {required this.isNovel})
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
    final author = manga!.author?.trim() ?? '';
    if (author.isNotEmpty) return author.toLowerCase();
    return (manga!.artist ?? '').trim().toLowerCase();
  }

}

/// The library lists after [LibraryQuery] is applied.
class LibraryVisible {
  const LibraryVisible({
    this.books = const [],
    this.novels = const [],
    this.mangas = const [],
    this.shelfMangas = const [],
    this.groups = const [],
    this.simpleItems = const [],
  });

  final List<Book> books;
  final List<Manga> novels;
  final List<Manga> mangas;

  /// Novels and manga/comics merged in the active sort order, for the hub
  /// "From your shelf" face.
  final List<Manga> shelfMangas;
  final List<LibraryGroupInfo> groups;
  final List<SimpleLibraryItem> simpleItems;
}

/// Derived, memoized view of the library. Recomputed only when the library
/// or the query changes — never six times per build.
final libraryVisibleProvider = Provider<LibraryVisible>((ref) {
  final state = ref.watch(libraryProvider);
  final query = ref.watch(libraryQueryProvider);
  return _computeVisible(state, query);
});

LibraryVisible _computeVisible(LibraryState state, LibraryQuery query) {
  final grouped = state.groupedMemberKeys;
  final cutoff = DateTime.now().subtract(const Duration(days: 7));
  final bookQuery = query.bookQuery.trim().toLowerCase();
  final mangaQuery = query.mangaQuery.trim().toLowerCase();

  bool modeAllows(LibraryFilterMode mode, bool applies) => switch (mode) {
    LibraryFilterMode.none => true,
    LibraryFilterMode.include => applies,
    LibraryFilterMode.exclude => !applies,
  };

  bool bookMatches(Book book, LibraryFilterType filter) => switch (filter) {
    LibraryFilterType.unread => book.progress <= 0,
    LibraryFilterType.newlyAdded => book.createdAt.isAfter(cutoff),
    LibraryFilterType.newChapters => false,
  };

  bool mangaMatches(Manga manga, LibraryFilterType filter) => switch (filter) {
    LibraryFilterType.unread => manga.readingStatus == 0,
    LibraryFilterType.newlyAdded => manga.createdAt.isAfter(cutoff),
    LibraryFilterType.newChapters => (state.newChapters[manga.id] ?? 0) > 0,
  };

  bool passesFilters(
    Map<LibraryFilterType, LibraryFilterMode> filters,
    bool Function(LibraryFilterType) matches,
  ) {
    for (final entry in filters.entries) {
      if (!modeAllows(entry.value, matches(entry.key))) return false;
    }
    return true;
  }

  // ── Books ──────────────────────────────────────────────────────────
  final books = <Book>[];
  for (final book in state.books) {
    if (grouped.contains('b:${book.id}')) continue;
    if (bookQuery.isNotEmpty) {
      final haystack = [
        book.title,
        book.author ?? '',
        book.genre,
        book.fileExtension,
      ].join(' ').toLowerCase();
      if (!haystack.contains(bookQuery)) continue;
    }
    if (!passesFilters(query.filters, (f) => bookMatches(book, f))) continue;
    books.add(book);
  }
  books.sort(
    (a, b) => switch (query.sort) {
      LibrarySortType.alphabetical => a.title.toLowerCase().compareTo(
        b.title.toLowerCase(),
      ),
      LibrarySortType.author => (a.author ?? '').toLowerCase().compareTo(
        (b.author ?? '').toLowerCase(),
      ),
      LibrarySortType.progress => b.progress.compareTo(a.progress),
    },
  );

  // ── Manga + novels ─────────────────────────────────────────────────
  String mangaAuthor(Manga m) {
    final author = m.author?.trim() ?? '';
    if (author.isNotEmpty) return author.toLowerCase();
    return (m.artist ?? '').trim().toLowerCase();
  }

  double mangaProgress(Manga m) => state.mangaProgress[m.id] ?? 0.0;

  int compareManga(Manga a, Manga b) => switch (query.sort) {
    LibrarySortType.alphabetical => a.name.toLowerCase().compareTo(
      b.name.toLowerCase(),
    ),
    LibrarySortType.author => mangaAuthor(a).compareTo(mangaAuthor(b)),
    LibrarySortType.progress => mangaProgress(b).compareTo(mangaProgress(a)),
  };

  List<Manga> filterMangas(List<Manga> source, String rawQuery) {
    final q = rawQuery.trim().toLowerCase();
    final out = <Manga>[];
    for (final manga in source) {
      if (grouped.contains('m:${manga.id}')) continue;
      if (q.isNotEmpty) {
        final haystack = [
          manga.name,
          manga.author ?? '',
          manga.artist ?? '',
          manga.sourceId,
          state.extensionNames[manga.sourceId] ?? '',
          ...manga.genres,
          ...manga.alternateTitles,
        ].join(' ').toLowerCase();
        if (!haystack.contains(q)) continue;
      }
      if (query.categoryId != null &&
          !manga.categoryIds.contains(query.categoryId)) {
        continue;
      }
      if (!passesFilters(query.filters, (f) => mangaMatches(manga, f))) {
        continue;
      }
      out.add(manga);
    }
    out.sort(compareManga);
    return out;
  }

  final novels = filterMangas(state.novelMangas, bookQuery);
  final mangas = filterMangas(state.comicMangas, mangaQuery);
  final shelfMangas = [...novels, ...mangas]..sort(compareManga);

  // ── Groups ─────────────────────────────────────────────────────────
  final mangasById = {for (final m in state.mangas) m.id: m};

  bool groupHasKind(LibraryGroupInfo group, {required bool novels}) {
    for (final member in group.members) {
      if (!member.isManga) continue;
      final manga = mangasById[member.itemId];
      if (manga == null) continue;
      if (state.isNovelManga(manga) == novels) return true;
    }
    return false;
  }

  bool nameMatches(LibraryGroupInfo group, String q) =>
      q.isEmpty || group.name.toLowerCase().contains(q);

  final groups = <LibraryGroupInfo>[];
  final seenGroups = <int>{};
  void addGroups(String query, bool Function(LibraryGroupInfo) inSection) {
    for (final group in state.groups) {
      if (!inSection(group)) continue;
      if (!nameMatches(group, query)) continue;
      if (seenGroups.add(group.id)) groups.add(group);
    }
  }

  // Same order as the old three passes: book groups, then novel groups, then
  // comic groups. A group with several kinds shows once, in the first pass.
  addGroups(bookQuery, (g) => g.hasBooks);
  addGroups(bookQuery, (g) => groupHasKind(g, novels: true));
  addGroups(mangaQuery, (g) => groupHasKind(g, novels: false));

  // ── Simple mode list ───────────────────────────────────────────────
  final simpleItems = _buildSimpleItems(
    state,
    query,
    bookQuery: bookQuery,
    bookMatches: bookMatches,
    mangaMatches: mangaMatches,
    modeAllows: modeAllows,
  );

  return LibraryVisible(
    books: books,
    novels: novels,
    mangas: mangas,
    shelfMangas: shelfMangas,
    groups: groups,
    simpleItems: simpleItems,
  );
}

/// Merged, filtered, sorted list for simple mode:
/// type priority → sort → recently opened pinned on top.
/// Grouped titles stay visible — simple mode has no Collections rail.
List<SimpleLibraryItem> _buildSimpleItems(
  LibraryState state,
  LibraryQuery query, {
  required String bookQuery,
  required bool Function(Book, LibraryFilterType) bookMatches,
  required bool Function(Manga, LibraryFilterType) mangaMatches,
  required bool Function(LibraryFilterMode, bool) modeAllows,
}) {
  final mruIndex = <String, int>{
    for (var i = 0; i < state.simpleMruKeys.length; i++)
      state.simpleMruKeys[i]: i,
  };

  final books = <SimpleLibraryItem>[];
  for (final book in state.books) {
    if (bookQuery.isNotEmpty) {
      final haystack = [
        book.title,
        book.author ?? '',
        book.genre,
        book.fileExtension,
      ].join(' ').toLowerCase();
      if (!haystack.contains(bookQuery)) continue;
    }
    var keep = true;
    for (final entry in query.filters.entries) {
      if (!modeAllows(entry.value, bookMatches(book, entry.key))) {
        keep = false;
        break;
      }
    }
    if (keep) books.add(SimpleLibraryItem.book(book));
  }

  final mangaLike = <SimpleLibraryItem>[];
  for (final manga in state.mangas) {
    if (bookQuery.isNotEmpty) {
      final haystack = [
        manga.name,
        manga.author ?? '',
        manga.artist ?? '',
        manga.sourceId,
        state.extensionNames[manga.sourceId] ?? '',
        ...manga.genres,
        ...manga.alternateTitles,
      ].join(' ').toLowerCase();
      if (!haystack.contains(bookQuery)) continue;
    }
    if (query.categoryId != null &&
        !manga.categoryIds.contains(query.categoryId)) {
      continue;
    }
    var keep = true;
    for (final entry in query.filters.entries) {
      if (!modeAllows(entry.value, mangaMatches(manga, entry.key))) {
        keep = false;
        break;
      }
    }
    if (!keep) continue;
    mangaLike.add(
      SimpleLibraryItem.manga(manga, isNovel: state.isNovelManga(manga)),
    );
  }

  int typeRank(SimpleLibraryItem a) => switch (state.typePriority) {
    LibraryTypePriority.none => 0,
    LibraryTypePriority.ebooks => a.isBook ? 0 : 1,
    LibraryTypePriority.manga => a.isBook || a.isNovel ? 1 : 0,
    LibraryTypePriority.novels => a.isNovel ? 0 : 1,
  };

  double progressOf(SimpleLibraryItem item) => item.isBook
      ? item.book!.progress
      : (state.mangaProgress[item.manga!.id] ?? 0.0);

  int sortRank(SimpleLibraryItem a, SimpleLibraryItem b) =>
      switch (query.sort) {
        LibrarySortType.alphabetical => a.sortTitle.compareTo(b.sortTitle),
        LibrarySortType.author => a.sortAuthor.compareTo(b.sortAuthor),
        LibrarySortType.progress =>
          progressOf(b).compareTo(progressOf(a)),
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
    final typeOrder = typeRank(a).compareTo(typeRank(b));
    if (typeOrder != 0) return typeOrder;
    return sortRank(a, b);
  });
  return all;
}
