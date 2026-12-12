import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers.dart';

/// What the user selected on the library screen.
///
/// Kept apart from `LibraryState` so a tap changes only this small object,
/// not the book and manga lists.
@immutable
class LibrarySelection {
  const LibrarySelection({this.keys = const <String>{}, this.mode = false});

  /// Member keys: `b:<bookId>` for a book, `m:<mangaId>` for a manga.
  final Set<String> keys;

  /// True while the multiselect header is up.
  final bool mode;

  int get count => keys.length;

  bool contains(String key) => keys.contains(key);

  bool get hasBooks => keys.any((k) => k.startsWith('b:'));

  bool get hasManga => keys.any((k) => k.startsWith('m:'));

  LibrarySelection copyWith({Set<String>? keys, bool? mode}) {
    return LibrarySelection(keys: keys ?? this.keys, mode: mode ?? this.mode);
  }
}

class LibrarySelectionNotifier extends Notifier<LibrarySelection> {
  @override
  LibrarySelection build() => const LibrarySelection();

  /// Add or remove [key]. The header closes when the last key leaves.
  void toggle(String key) {
    final keys = Set<String>.from(state.keys);
    if (!keys.remove(key)) keys.add(key);
    state = LibrarySelection(keys: keys, mode: keys.isNotEmpty);
  }

  /// Drop [key] (used after a single delete).
  void remove(String key) {
    if (!state.keys.contains(key)) return;
    final keys = Set<String>.from(state.keys)..remove(key);
    state = LibrarySelection(keys: keys, mode: keys.isNotEmpty);
  }

  void clear() {
    if (state.keys.isEmpty && !state.mode) return;
    state = const LibrarySelection();
  }

  /// Select every visible title in the given sections. Group members are
  /// skipped because their group card holds them. Running it twice clears.
  void selectAll({bool books = true, bool mangas = true, bool novels = true}) {
    final library = ref.read(libraryProvider);
    final grouped = library.groupedMemberKeys;
    final keys = <String>{};
    if (books) {
      for (final book in library.books) {
        final key = 'b:${book.id}';
        if (!grouped.contains(key)) keys.add(key);
      }
    }
    if (mangas) {
      for (final manga in library.comicMangas) {
        final key = 'm:${manga.id}';
        if (!grouped.contains(key)) keys.add(key);
      }
    }
    if (novels) {
      for (final manga in library.novelMangas) {
        final key = 'm:${manga.id}';
        if (!grouped.contains(key)) keys.add(key);
      }
    }
    if (keys.isEmpty ||
        (state.keys.length == keys.length && state.keys.containsAll(keys))) {
      clear();
      return;
    }
    state = LibrarySelection(keys: keys, mode: true);
  }
}

final librarySelectionProvider =
    NotifierProvider<LibrarySelectionNotifier, LibrarySelection>(
      LibrarySelectionNotifier.new,
    );
