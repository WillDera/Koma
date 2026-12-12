import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/services/app_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import '../../core/models/book.dart';
import '../../core/models/library_category.dart';
import '../../core/models/library_group.dart';
import '../../core/models/manga.dart';
import '../../core/providers.dart';
import '../../core/services/background_task.dart';
import '../../core/services/library_update_auto_download.dart';
import '../../core/services/library_update_prefs.dart';
import '../../core/services/library_update_service.dart';
import '../../core/services/hidden_titles_prefs.dart';
import '../../core/services/local_cbz_prefs.dart';
import '../../core/services/local_cbz_source.dart';
import '../../core/services/notification_service.dart';
import '../../features/reader/reader_settings_sheet.dart';
import '../../widgets/library_book_card.dart';

/// Library shell layout: rich rails + collections, or one simple vertical list.
enum LibraryDisplayMode {
  rich,
  simple;

  static LibraryDisplayMode fromId(String? id) {
    for (final m in values) {
      if (m.name == id) return m;
    }
    return rich;
  }
}

/// Type-first ordering for the simple library list (and filter sheet).
enum LibraryTypePriority {
  /// No type grouping — pure sort order across all titles.
  none,

  /// Ebooks first, then everything else by sort.
  ebooks,

  /// Manga/comics first, then everything else by sort.
  manga,

  /// Novels first, then everything else by sort.
  novels;

  static LibraryTypePriority fromId(String? id) {
    for (final p in values) {
      if (p.name == id) return p;
    }
    return none;
  }
}

/// Immutable state for the library screen.
class LibraryState {
  const LibraryState({
    this.books = const [],
    this.mangas = const [],
    this.allMangas = const [],
    this.categories = const [],
    this.groups = const [],
    this.loading = true,
    this.error,
    this.selectedIds = const {},
    this.selectionMode = false,
    this.isGridView = true,
    this.gridColumns = 2,
    this.cardVariant = LibraryCardVariant.grid,
    this.showSourcePills = true,
    this.minimalCards = false,
    this.showUnreadBadge = true,
    this.showContinueButton = false,
    this.extensionNames = const {},
    this.extensionItemTypes = const {},
    this.newChapters = const {},
    this.displayMode = LibraryDisplayMode.rich,
    this.typePriority = LibraryTypePriority.none,
    this.simpleMruKeys = const [],
  });

  final List<Book> books;
  final List<Manga> mangas;

  /// Full library including hidden titles (for Updates when opted in).
  final List<Manga> allMangas;
  final List<LibraryCategory> categories;
  final List<LibraryGroupInfo> groups;
  final bool loading;
  final String? error;
  final Set<String> selectedIds;
  final bool selectionMode;
  final bool isGridView;
  final int gridColumns;
  final LibraryCardVariant cardVariant;
  final bool showSourcePills;

  /// Hide source / type / size pills on library and explore cover cards.
  final bool minimalCards;

  final bool showUnreadBadge;
  final bool showContinueButton;
  final Map<String, String> extensionNames;

  /// sourceId / extension id → `manga` / `anime` / `novel`.
  final Map<String, String> extensionItemTypes;

  /// mangaId → count of unopened (new) chapters. Populated by loadBooks.
  final Map<int, int> newChapters;

  /// Rich rails vs simple single-list library shell.
  final LibraryDisplayMode displayMode;

  /// Type-first ordering used when merging the simple list.
  final LibraryTypePriority typePriority;

  /// Recently opened member keys (`b:id` / `m:id`), newest first.
  /// Simple mode pins these to the top of the list.
  final List<String> simpleMruKeys;

  /// Whether chrome pills (source / type / size) should render on cards.
  bool get showCardChrome => !minimalCards && showSourcePills;

  bool get isSimpleDisplay => displayMode == LibraryDisplayMode.simple;

  int get totalNewChapters => newChapters.values.fold(0, (a, b) => a + b);

  /// Web-novel sources (Mangayomi itemType 2) — shown on the Books shelf.
  bool isNovelSource(String sourceId) {
    final t = (extensionItemTypes[sourceId] ?? '').toLowerCase();
    return t == 'novel';
  }

  bool isNovelManga(Manga m) => isNovelSource(m.sourceId);

  List<Manga> get novelMangas =>
      mangas.where(isNovelManga).toList(growable: false);

  List<Manga> get comicMangas =>
      mangas.where((m) => !isNovelManga(m)).toList(growable: false);

  /// Member keys currently assigned to any group.
  Set<String> get groupedMemberKeys => {
        for (final g in groups)
          for (final m in g.members) m.memberKey,
      };

  LibraryState copyWith({
    List<Book>? books,
    List<Manga>? mangas,
    List<Manga>? allMangas,
    List<LibraryCategory>? categories,
    List<LibraryGroupInfo>? groups,
    bool? loading,
    String? Function()? error,
    Set<String>? selectedIds,
    bool? selectionMode,
    bool? isGridView,
    int? gridColumns,
    LibraryCardVariant? cardVariant,
    bool? showSourcePills,
    bool? minimalCards,
    bool? showUnreadBadge,
    bool? showContinueButton,
    Map<String, String>? extensionNames,
    Map<String, String>? extensionItemTypes,
    Map<int, int>? newChapters,
    LibraryDisplayMode? displayMode,
    LibraryTypePriority? typePriority,
    List<String>? simpleMruKeys,
  }) {
    return LibraryState(
      books: books ?? this.books,
      mangas: mangas ?? this.mangas,
      allMangas: allMangas ?? this.allMangas,
      categories: categories ?? this.categories,
      groups: groups ?? this.groups,
      loading: loading ?? this.loading,
      error: error != null ? error() : this.error,
      selectedIds: selectedIds ?? this.selectedIds,
      selectionMode: selectionMode ?? this.selectionMode,
      isGridView: isGridView ?? this.isGridView,
      gridColumns: gridColumns ?? this.gridColumns,
      cardVariant: cardVariant ?? this.cardVariant,
      showSourcePills: showSourcePills ?? this.showSourcePills,
      minimalCards: minimalCards ?? this.minimalCards,
      showUnreadBadge: showUnreadBadge ?? this.showUnreadBadge,
      showContinueButton: showContinueButton ?? this.showContinueButton,
      extensionNames: extensionNames ?? this.extensionNames,
      extensionItemTypes: extensionItemTypes ?? this.extensionItemTypes,
      newChapters: newChapters ?? this.newChapters,
      displayMode: displayMode ?? this.displayMode,
      typePriority: typePriority ?? this.typePriority,
      simpleMruKeys: simpleMruKeys ?? this.simpleMruKeys,
    );
  }
}

class LibraryNotifier extends Notifier<LibraryState> {
  static const _keyIsGridView = 'library_is_grid_view';
  static const _keyShowSourcePills = 'library_show_source_pills';
  static const _keyMinimalCards = 'library_minimal_cards';
  static const _keyShowUnreadBadge = 'library_show_unread_badge';
  static const _keyShowContinueButton = 'library_show_continue_button';
  static const _keyGridColumns = 'library_grid_columns';
  static const _keyCardVariant = 'library_card_variant';
  static const _keyDisplayMode = 'library_display_mode';
  static const _keyTypePriority = 'library_type_priority';
  static const _keySimpleMru = 'library_simple_mru';

  /// One-time legacy fixup: stamp `dateFetch` on unopened chapters that were
  /// inserted without it. It is a DB write pass, so it must not run on every
  /// library reload.
  bool _backfilledRecentChapters = false;

  /// Set when a pushed route changed library data (progress, chapters).
  bool _stale = false;

  /// Mark the library as changed while it is off-screen.
  void markStale() => _stale = true;

  /// True when a reload is due. Clears the flag.
  bool consumeStale() {
    final stale = _stale;
    _stale = false;
    return stale;
  }

  /// Cap so the MRU list cannot grow without bound.
  static const _simpleMruCap = 200;

  @override
  LibraryState build() => const LibraryState();

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    final legacyList = prefs.getBool(_keyIsGridView) == false;
    final rawVariant = (prefs.getInt(_keyCardVariant) ?? 0).clamp(
      0,
      LibraryCardVariant.values.length - 1,
    );
    var variant = LibraryCardVariant.values[rawVariant];
    // Old layout toggle wrote isGridView=false without setting cardVariant.
    // That stuck View all in list forever while Settings only changed cols/style.
    if (legacyList && variant != LibraryCardVariant.list) {
      variant = LibraryCardVariant.list;
      await prefs.setInt(_keyCardVariant, variant.index);
    }
    final isGrid = variant != LibraryCardVariant.list;
    await prefs.setBool(_keyIsGridView, isGrid);
    state = state.copyWith(
      isGridView: isGrid,
      showSourcePills: prefs.getBool(_keyShowSourcePills) ?? true,
      minimalCards: prefs.getBool(_keyMinimalCards) ?? false,
      showUnreadBadge: prefs.getBool(_keyShowUnreadBadge) ?? true,
      showContinueButton: prefs.getBool(_keyShowContinueButton) ?? false,
      gridColumns: (prefs.getInt(_keyGridColumns) ?? 2).clamp(2, 5),
      cardVariant: variant,
      displayMode: LibraryDisplayMode.fromId(prefs.getString(_keyDisplayMode)),
      typePriority: LibraryTypePriority.fromId(
        prefs.getString(_keyTypePriority),
      ),
      simpleMruKeys: prefs.getStringList(_keySimpleMru) ?? const [],
    );
    // Prefetch so Library isn't empty on first paint after splash.
    await loadBooks();
  }

  void toggleLayout() {
    final next = state.cardVariant == LibraryCardVariant.list
        ? LibraryCardVariant.grid
        : LibraryCardVariant.list;
    setCardVariant(next);
  }

  void setShowSourcePills(bool value) {
    state = state.copyWith(showSourcePills: value);
    SharedPreferences.getInstance().then(
      (prefs) => prefs.setBool(_keyShowSourcePills, value),
    );
  }

  void setMinimalCards(bool value) {
    state = state.copyWith(minimalCards: value);
    SharedPreferences.getInstance().then(
      (prefs) => prefs.setBool(_keyMinimalCards, value),
    );
  }

  void setShowUnreadBadge(bool value) {
    state = state.copyWith(showUnreadBadge: value);
    SharedPreferences.getInstance().then(
      (prefs) => prefs.setBool(_keyShowUnreadBadge, value),
    );
  }

  void setShowContinueButton(bool value) {
    state = state.copyWith(showContinueButton: value);
    SharedPreferences.getInstance().then(
      (prefs) => prefs.setBool(_keyShowContinueButton, value),
    );
  }

  void setGridColumns(int value) {
    final clamped = value.clamp(2, 5);
    state = state.copyWith(gridColumns: clamped);
    SharedPreferences.getInstance().then(
      (prefs) => prefs.setInt(_keyGridColumns, clamped),
    );
  }

  void setCardVariant(LibraryCardVariant value) {
    final isGrid = value != LibraryCardVariant.list;
    state = state.copyWith(cardVariant: value, isGridView: isGrid);
    SharedPreferences.getInstance().then((prefs) async {
      await prefs.setInt(_keyCardVariant, value.index);
      await prefs.setBool(_keyIsGridView, isGrid);
    });
  }

  void setDisplayMode(LibraryDisplayMode value) {
    state = state.copyWith(displayMode: value);
    SharedPreferences.getInstance().then(
      (prefs) => prefs.setString(_keyDisplayMode, value.name),
    );
  }

  void setTypePriority(LibraryTypePriority value) {
    state = state.copyWith(typePriority: value);
    SharedPreferences.getInstance().then(
      (prefs) => prefs.setString(_keyTypePriority, value.name),
    );
  }

  /// Pin [key] (`b:id` / `m:id`) as most-recently-opened for simple mode.
  void noteOpened(String key) {
    if (key.isEmpty) return;
    final next = <String>[
      key,
      for (final k in state.simpleMruKeys)
        if (k != key) k,
    ].take(_simpleMruCap).toList(growable: false);
    state = state.copyWith(simpleMruKeys: next);
    SharedPreferences.getInstance().then(
      (prefs) => prefs.setStringList(_keySimpleMru, next),
    );
  }

  Future<void> loadBooks() async {
    state = state.copyWith(loading: true, error: () => null);
    final repos = ref.read(repositoriesProvider);
    try {
      final books = await repos.books.getBooks();
      final mangas = await repos.manga.getMangasInLibrary();
      final categories = await repos.categories.getCategories();
      final groups = await repos.groups.getAllGroups();
      if (!_backfilledRecentChapters) {
        _backfilledRecentChapters = true;
        await repos.manga.backfillRecentNewChapters();
      }
      final newChapters = await repos.manga.countNewChaptersByManga();
      final hiddenBooks = await HiddenTitlesPrefs.hiddenBookIds();
      final visibleMangas = [
        for (final m in mangas)
          if (!ViewerFlags.isHidden(m.viewerFlags)) m,
      ];
      final visibleBooks = [
        for (final b in books)
          if (!hiddenBooks.contains(b.id)) b,
      ];
      final extNames = <String, String>{
        LocalCbzSource.sourceId: LocalCbzSource.displayName,
      };
      final extTypes = <String, String>{};
      final extensions = await repos.extensions.getInstalledExtensions();
      for (final ext in extensions) {
        final type = ext.itemType.trim().toLowerCase();
        if (type.isNotEmpty) {
          if (ext.sourceId.isNotEmpty) extTypes[ext.sourceId] = type;
          if (ext.id.isNotEmpty) extTypes[ext.id] = type;
        }
        if (ext.name.isEmpty) continue;
        // Manga.sourceId may be the bridge hex id OR Mihon Source.id.
        if (ext.sourceId.isNotEmpty) extNames[ext.sourceId] = ext.name;
        if (ext.id.isNotEmpty) extNames[ext.id] = ext.name;
      }
      state = state.copyWith(
        books: visibleBooks,
        mangas: visibleMangas,
        allMangas: mangas,
        categories: categories,
        groups: groups,
        extensionNames: extNames,
        extensionItemTypes: extTypes,
        newChapters: newChapters,
        loading: false,
      );
    } catch (e) {
      state = state.copyWith(error: () => e.toString(), loading: false);
    }
  }

  /// Reload groups alone. Group edits do not change books, manga or chapters,
  /// so they must not trigger a full library reload.
  Future<void> loadGroups() async {
    try {
      final groups = await ref.read(repositoriesProvider).groups.getAllGroups();
      state = state.copyWith(groups: groups);
    } catch (_) {
      // Best-effort: the current group list stays on screen.
    }
  }

  /// Drop [keys] from the in-memory lists after a delete or hide, then refresh
  /// groups only.
  ///
  /// A hidden title stays in [LibraryState.allMangas] so the Updates tab can
  /// still poll it; only a delete removes it there.
  Future<void> _dropItems(
    Set<String> keys, {
    bool keepAllMangas = false,
  }) async {
    final bookIds = <int>{};
    final mangaIds = <int>{};
    for (final key in keys) {
      if (key.startsWith('b:')) {
        final id = int.tryParse(key.substring(2));
        if (id != null) bookIds.add(id);
      } else if (key.startsWith('m:')) {
        final id = int.tryParse(key.substring(2));
        if (id != null) mangaIds.add(id);
      }
    }
    if (bookIds.isEmpty && mangaIds.isEmpty) return;
    final newChapters = Map<int, int>.from(state.newChapters);
    for (final id in mangaIds) {
      newChapters.remove(id);
    }
    state = state.copyWith(
      books: [for (final b in state.books) if (!bookIds.contains(b.id)) b],
      mangas: [for (final m in state.mangas) if (!mangaIds.contains(m.id)) m],
      allMangas: keepAllMangas
          ? null
          : [
              for (final m in state.allMangas)
                if (!mangaIds.contains(m.id)) m,
            ],
      newChapters: newChapters,
      selectedIds: const {},
      selectionMode: false,
    );
    await loadGroups();
  }

  Future<int> addBook(Book book) async {
    final repos = ref.read(repositoriesProvider);
    final id = await repos.books.insertBook(book);
    await loadBooks();
    return id;
  }

  Future<void> deleteBook(int id) async {
    final repos = ref.read(repositoriesProvider);
    await repos.groups.removeItemEverywhere(kind: 'book', itemId: id);
    await repos.books.deleteBook(id);
    final ids = Set<String>.from(state.selectedIds)..remove('b:$id');
    state = state.copyWith(
      books: [for (final b in state.books) if (b.id != id) b],
      selectedIds: ids,
      selectionMode: ids.isNotEmpty,
    );
    await loadGroups();
    ref.read(historyRevisionProvider.notifier).bump();
  }

  Future<void> deleteManga(int id) async {
    final repos = ref.read(repositoriesProvider);
    final manga = state.mangas.firstWhereOrNull((m) => m.id == id) ??
        await repos.manga.getMangaById(id);
    if (manga != null) {
      try {
        final supportDir = await AppStorage.support();
        final mangaKey = sha256
            .convert(utf8.encode(manga.url))
            .toString()
            .substring(0, 16);
        final mangaDir = Directory(
          '${supportDir.path}/manga/${manga.sourceId}/$mangaKey',
        );
        if (await mangaDir.exists()) {
          await mangaDir.delete(recursive: true);
        }
        final docsDir = await AppStorage.documents();
        final thumbHash = sha256
            .convert(utf8.encode(manga.imageUrl ?? ''))
            .toString();
        final thumbFile = File('${docsDir.path}/thumbnails/$thumbHash.jpg');
        if (await thumbFile.exists()) {
          await thumbFile.delete();
        }
      } catch (_) {}
      if (LocalCbzSource.isLocal(manga.sourceId)) {
        await LocalCbzPrefs.excludeSeriesUrl(manga.url);
      }
    }
    await repos.groups.removeItemEverywhere(kind: 'manga', itemId: id);
    await repos.manga.deleteMangaChapters(id);
    await repos.manga.deleteManga(id);
    final ids = Set<String>.from(state.selectedIds)..remove('m:$id');
    final newChapters = Map<int, int>.from(state.newChapters)..remove(id);
    state = state.copyWith(
      mangas: [for (final m in state.mangas) if (m.id != id) m],
      allMangas: [for (final m in state.allMangas) if (m.id != id) m],
      newChapters: newChapters,
      selectedIds: ids,
      selectionMode: ids.isNotEmpty,
    );
    await loadGroups();
    ref.read(historyRevisionProvider.notifier).bump();
  }

  void toggleSelection(String key) {
    final ids = Set<String>.from(state.selectedIds);
    bool mode = state.selectionMode;
    if (ids.contains(key)) {
      ids.remove(key);
      if (ids.isEmpty) mode = false;
    } else {
      ids.add(key);
      mode = true;
    }
    state = state.copyWith(selectedIds: ids, selectionMode: mode);
  }

  void clearSelection() {
    state = state.copyWith(selectedIds: {}, selectionMode: false);
  }

  void selectAll({
    bool books = true,
    bool mangas = true,
    bool novels = true,
  }) {
    final grouped = state.groupedMemberKeys;
    final ids = <String>{};
    if (books) {
      for (final book in state.books) {
        final key = 'b:${book.id}';
        if (!grouped.contains(key)) ids.add(key);
      }
    }
    if (mangas) {
      for (final manga in state.comicMangas) {
        final key = 'm:${manga.id}';
        if (!grouped.contains(key)) ids.add(key);
      }
    }
    if (novels) {
      for (final manga in state.novelMangas) {
        final key = 'm:${manga.id}';
        if (!grouped.contains(key)) ids.add(key);
      }
    }
    if (ids.isEmpty ||
        (state.selectedIds.length == ids.length &&
            state.selectedIds.containsAll(ids))) {
      clearSelection();
      return;
    }
    state = state.copyWith(selectedIds: ids, selectionMode: true);
  }

  Future<void> deleteSelected() async {
    if (state.selectedIds.isEmpty) return;
    final repos = ref.read(repositoriesProvider);
    for (final key in state.selectedIds.toList()) {
      if (key.startsWith('b:')) {
        final id = int.parse(key.substring(2));
        await repos.groups.removeItemEverywhere(kind: 'book', itemId: id);
        await repos.books.deleteBook(id);
      } else if (key.startsWith('m:')) {
        final id = int.parse(key.substring(2));
        final manga = state.mangas.firstWhereOrNull((m) => m.id == id) ??
            await repos.manga.getMangaById(id);
        if (manga != null) {
          try {
            final supportDir = await AppStorage.support();
            final mangaKey = sha256
                .convert(utf8.encode(manga.url))
                .toString()
                .substring(0, 16);
            final mangaDir = Directory(
              '${supportDir.path}/manga/${manga.sourceId}/$mangaKey',
            );
            if (await mangaDir.exists()) {
              await mangaDir.delete(recursive: true);
            }
            final docsDir = await AppStorage.documents();
            final thumbHash = sha256
                .convert(utf8.encode(manga.imageUrl ?? ''))
                .toString();
            final thumbFile = File('${docsDir.path}/thumbnails/$thumbHash.jpg');
            if (await thumbFile.exists()) {
              await thumbFile.delete();
            }
          } catch (_) {}
          if (LocalCbzSource.isLocal(manga.sourceId)) {
            await LocalCbzPrefs.excludeSeriesUrl(manga.url);
          }
        }
        await repos.groups.removeItemEverywhere(kind: 'manga', itemId: id);
        await repos.manga.deleteMangaChapters(id);
        await repos.manga.deleteManga(id);
      }
    }
    await _dropItems(state.selectedIds);
    ref.read(historyRevisionProvider.notifier).bump();
  }

  /// Move selected books/manga to the secret shelf (does not delete).
  Future<int> hideSelected() async {
    if (state.selectedIds.isEmpty) return 0;
    final repos = ref.read(repositoriesProvider);
    final hiddenBooks = ref.read(hiddenTitlesProvider.notifier);
    var count = 0;
    for (final key in state.selectedIds.toList()) {
      if (key.startsWith('b:')) {
        final id = int.tryParse(key.substring(2));
        if (id == null) continue;
        await hiddenBooks.setBookHidden(id, true);
        count++;
      } else if (key.startsWith('m:')) {
        final id = int.tryParse(key.substring(2));
        if (id == null) continue;
        final manga = state.mangas.firstWhereOrNull((m) => m.id == id) ??
            await repos.manga.getMangaById(id);
        if (manga == null) continue;
        if (ViewerFlags.isHidden(manga.viewerFlags)) {
          count++;
          continue;
        }
        await repos.manga.updateMangaExtras(
          id,
          viewerFlags: ViewerFlags.setHidden(manga.viewerFlags, true),
        );
        count++;
      }
    }
    await _dropItems(state.selectedIds, keepAllMangas: true);
    ref.read(historyRevisionProvider.notifier).bump();
    return count;
  }

  Future<int> createGroupFromSelection(String name) async {
    final keys = state.selectedIds.toList();
    if (keys.length < 2) {
      throw ArgumentError('Select at least 2 items');
    }
    final id = await ref.read(repositoriesProvider).groups.createGroup(
          name: name,
          memberKeys: keys,
        );
    state = state.copyWith(selectedIds: {}, selectionMode: false);
    await loadGroups();
    return id;
  }

  Future<void> addSelectionToGroup(int groupId) async {
    final keys = state.selectedIds.toList();
    if (keys.isEmpty) return;
    await ref.read(repositoriesProvider).groups.addMembers(groupId, keys);
    state = state.copyWith(selectedIds: {}, selectionMode: false);
    await loadGroups();
  }

  Future<void> addMembersToGroup(int groupId, List<String> memberKeys) async {
    if (memberKeys.isEmpty) return;
    await ref
        .read(repositoriesProvider)
        .groups
        .addMembers(groupId, memberKeys);
    await loadGroups();
  }

  Future<void> renameGroup(int groupId, String name) async {
    await ref.read(repositoriesProvider).groups.renameGroup(groupId, name);
    await loadGroups();
  }

  Future<void> dissolveGroup(int groupId) async {
    await ref.read(repositoriesProvider).groups.dissolveGroup(groupId);
    await loadGroups();
  }

  Future<void> setGroupReadingOrder(String memberKey, int order) async {
    await ref
        .read(repositoriesProvider)
        .groups
        .setReadingOrder(memberKey, order);
    await loadGroups();
  }

  Future<void> clearGroupReadingOrder(String memberKey) async {
    await ref.read(repositoriesProvider).groups.clearReadingOrder(memberKey);
    await loadGroups();
  }

  Future<void> reorderGroupMembers(
    int groupId,
    List<String> orderedKeys,
  ) async {
    await ref
        .read(repositoriesProvider)
        .groups
        .reorderMembers(groupId, orderedKeys);
    await loadGroups();
  }

  Future<void> removeFromGroup(String memberKey) async {
    await ref.read(repositoriesProvider).groups.removeMember(memberKey);
    await loadGroups();
  }
}

/// Auto-update state + poller for library manga (mangayomi's LibUpdatesAlarm
/// parity). Watched by the library screen for the "new chapters" badge and
/// by settings for the interval toggle.
class LibraryUpdateState {
  final bool enabled;
  final Duration interval;
  final DateTime? lastCheckedAt;
  final int lastNewChapterCount;
  final bool checking;
  final String? error;
  final bool wifiOnly;
  final bool chargingOnly;

  const LibraryUpdateState({
    this.enabled = false,
    this.interval = const Duration(
      minutes: LibraryUpdatePrefs.defaultIntervalMinutes,
    ),
    this.lastCheckedAt,
    this.lastNewChapterCount = 0,
    this.checking = false,
    this.error,
    this.wifiOnly = LibraryUpdatePrefs.defaultWifiOnly,
    this.chargingOnly = LibraryUpdatePrefs.defaultChargingOnly,
  });

  LibraryUpdateState copyWith({
    bool? enabled,
    Duration? interval,
    DateTime? Function()? lastCheckedAt,
    int? lastNewChapterCount,
    bool? checking,
    String? Function()? error,
    bool? wifiOnly,
    bool? chargingOnly,
  }) {
    return LibraryUpdateState(
      enabled: enabled ?? this.enabled,
      interval: interval ?? this.interval,
      lastCheckedAt: lastCheckedAt != null
          ? lastCheckedAt()
          : this.lastCheckedAt,
      lastNewChapterCount: lastNewChapterCount ?? this.lastNewChapterCount,
      checking: checking ?? this.checking,
      error: error != null ? error() : this.error,
      wifiOnly: wifiOnly ?? this.wifiOnly,
      chargingOnly: chargingOnly ?? this.chargingOnly,
    );
  }
}

class LibraryUpdateNotifier extends Notifier<LibraryUpdateState> {
  Timer? _timer;

  @override
  LibraryUpdateState build() {
    ref.onDispose(() {
      _timer?.cancel();
    });
    return const LibraryUpdateState(
      interval: Duration(minutes: LibraryUpdatePrefs.defaultIntervalMinutes),
    );
  }

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    final enabled = prefs.getBool(LibraryUpdatePrefs.keyEnabled) ?? false;
    final intervalMinutes = await LibraryUpdatePrefs.loadIntervalMinutes();
    final device = await LibraryUpdatePrefs.loadDeviceConstraints();
    final lastChecked = await LibraryUpdatePrefs.loadLastCheckedAt();
    state = state.copyWith(
      enabled: enabled,
      interval: Duration(minutes: intervalMinutes),
      wifiOnly: device.wifiOnly,
      chargingOnly: device.chargingOnly,
      lastCheckedAt: () => lastChecked,
    );
    _reschedule();
    await _syncBackgroundTask();
  }

  Future<void> setEnabled(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(LibraryUpdatePrefs.keyEnabled, value);
    state = state.copyWith(enabled: value);
    _reschedule();
    await _syncBackgroundTask();
  }

  Future<void> setInterval(Duration value) async {
    final minutes = value.inMinutes < 5 ? 5 : value.inMinutes;
    await LibraryUpdatePrefs.saveIntervalMinutes(minutes);
    state = state.copyWith(interval: Duration(minutes: minutes));
    _reschedule();
    await _syncBackgroundTask();
  }

  Future<void> setWifiOnly(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(LibraryUpdatePrefs.keyWifiOnly, value);
    state = state.copyWith(wifiOnly: value);
    await _syncBackgroundTask();
  }

  Future<void> setChargingOnly(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(LibraryUpdatePrefs.keyChargingOnly, value);
    state = state.copyWith(chargingOnly: value);
    await _syncBackgroundTask();
  }

  void _reschedule() {
    _timer?.cancel();
    _timer = null;
    if (!state.enabled) return;
    _timer = Timer.periodic(state.interval, (_) => checkForNewChapters());
  }

  /// Mirror the in-app timer into a WorkManager periodic task so polling keeps
  /// happening while the app is backgrounded (or killed). Android's minimum
  /// period is 15 minutes — shorter in-app intervals still use the Timer.
  ///
  /// Device constraints (Wi‑Fi / charging) apply only here — manual "Check
  /// now" and the foreground timer stay unconstrained (Mihon manual job
  /// parity).
  Future<void> _syncBackgroundTask() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    try {
      if (state.enabled) {
        await Workmanager().registerPeriodicTask(
          kLibraryPollTaskName,
          kLibraryPollTaskName,
          frequency: LibraryUpdatePrefs.workFrequency(state.interval),
          existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
          constraints: LibraryUpdatePrefs.workConstraints(
            LibraryUpdateDeviceConstraints(
              wifiOnly: state.wifiOnly,
              chargingOnly: state.chargingOnly,
            ),
          ),
        );
      } else {
        await Workmanager().cancelByUniqueName(kLibraryPollTaskName);
      }
    } catch (_) {
      // Background scheduling is best-effort (e.g. unavailable in tests or
      // on some emulators); the in-app timer still covers the foreground.
    }
  }

  /// Poll every library manga for new chapters. Safe to call manually (the
  /// library screen's refresh) or from the periodic timer.
  ///
  /// [applyRestrictions]: when true (auto / background), honor Settings skip
  /// filters. Manual "Check now" passes false so titles with unread chapters
  /// still hit the source.
  Future<void> checkForNewChapters({bool applyRestrictions = true}) async {
    if (state.checking) return;
    state = state.copyWith(checking: true, error: () => null);
    try {
      final service = LibraryUpdateService(
        ref.read(repositoriesProvider),
        ref.read(extensionServiceProvider),
        extensionManager: ref.read(extensionManagerProvider),
      );
      final report = await service.checkForNewChapters(
        restrictions: applyRestrictions
            ? null
            : LibraryUpdateMangaRestrictions.none,
      );
      // Reload library so the new-chapter badges + card state refresh.
      await ref.read(libraryProvider.notifier).loadBooks();
      if (report.totalNew > 0) {
        ref.read(libraryUpdateResultProvider.notifier).setReport(report);
        // Foreground path: also surface a system notification. The background
        // isolate posts its own (NotificationService is self-contained).
        unawaited(NotificationService.instance.notifyNewChapters(report));
        unawaited(
          enqueueNewChaptersFromUpdate(
            manager: ref.read(downloadManagerProvider.notifier).manager,
            report: report,
            repositories: ref.read(repositoriesProvider),
          ),
        );
      }
      final checkedAt = DateTime.now();
      await LibraryUpdatePrefs.saveLastCheckedAt(checkedAt);
      state = state.copyWith(
        checking: false,
        lastCheckedAt: () => checkedAt,
        lastNewChapterCount: report.totalNew,
      );
    } catch (e) {
      state = state.copyWith(checking: false, error: () => '$e');
    }
  }
}

/// Holds the most recent update report so the library screen can surface an
/// in-app "N new chapters" toast when a poll discovers something new.
class LibraryUpdateResultNotifier extends Notifier<LibraryUpdateReport?> {
  @override
  LibraryUpdateReport? build() => null;

  void setReport(LibraryUpdateReport report) => state = report;
}
