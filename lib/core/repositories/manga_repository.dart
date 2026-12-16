import 'dart:async';

import 'package:isar_community/isar.dart';

import '../isar/collections/manga.dart' as i;
import '../isar/collections/manga_chapter.dart' as i;
import '../isar/collections/manga_extras.dart' as i;
import '../models/manga.dart';
import '../models/manga_chapter.dart';

/// Manga repository: library manga + their chapters (image-based reading).
///
/// Same dual-API pattern as [BookRepository] — legacy Futures + reactive
/// Streams. The Isar collection's `inLibrary` flag drives the "Library"
/// tab list; `sourceId` links back to an [ExtensionSource].
class MangaRepository {
  final Isar _isar;
  MangaRepository(this._isar);

  // ── Manga: Future API ──────────────────────────────────────────────

  Future<List<Manga>> getMangasInLibrary() async {
    final rows = await _isar.mangas
        .filter()
        .inLibraryEqualTo(true)
        .sortByUpdatedAtDesc()
        .findAll();
    return _toModels(rows);
  }

  Future<List<Manga>> getAllMangas() async {
    final rows = await _isar.mangas.where().sortByUpdatedAtDesc().findAll();
    return _toModels(rows);
  }

  Future<Manga?> getMangaByKey(String sourceId, String url) async {
    final row = await _isar.mangas
        .filter()
        .sourceIdEqualTo(sourceId)
        .urlEqualTo(url)
        .findFirst();
    return row == null ? null : await _toModelWithExtras(row);
  }

  /// Case-insensitive title match (for backup dedupe — avoids twin library titles).
  Future<Manga?> findMangaByNameIgnoreCase(String name) async {
    final needle = name.trim().toLowerCase();
    if (needle.isEmpty) return null;
    // Prefer an in-library row when several share the same title.
    final library = await _isar.mangas.filter().inLibraryEqualTo(true).findAll();
    for (final row in library) {
      if (row.name.trim().toLowerCase() == needle) {
        return await _toModelWithExtras(row);
      }
    }
    final all = await _isar.mangas.where().findAll();
    for (final row in all) {
      if (row.name.trim().toLowerCase() == needle) {
        return await _toModelWithExtras(row);
      }
    }
    return null;
  }

  Future<Manga?> getMangaById(int id) async {
    final row = await _isar.mangas.get(id);
    return row == null ? null : await _toModelWithExtras(row);
  }

  Future<int> insertManga(Manga manga) async {
    final id = await _isar.writeTxn(() => _isar.mangas.put(_fromModel(manga)));
    await _writeExtras(id, manga);
    return id;
  }

  Future<void> updateManga(Manga manga) async {
    await _isar.writeTxn(() => _isar.mangas.put(_fromModel(manga)));
    await _writeExtras(manga.id, manga);
  }

  /// Patch MangaExtras sidecar (categories, notes, custom cover, flags).
  Future<void> updateMangaExtras(
    int mangaId, {
    List<int>? categoryIds,
    String? notes,
    String? customCoverPath,
    int? viewerFlags,
    int? chapterFlags,
    List<String>? alternateTitles,
  }) async {
    final existing = await getMangaById(mangaId);
    if (existing == null) return;
    await _writeExtras(
      mangaId,
      existing.copyWith(
        categoryIds: categoryIds ?? existing.categoryIds,
        notes: notes ?? existing.notes,
        customCoverPath: customCoverPath ?? existing.customCoverPath,
        viewerFlags: viewerFlags ?? existing.viewerFlags,
        chapterFlags: chapterFlags ?? existing.chapterFlags,
        alternateTitles: alternateTitles ?? existing.alternateTitles,
      ),
    );
  }

  Future<void> setMangaNotes(int mangaId, String? notes) async {
    await updateMangaExtras(mangaId, notes: notes);
  }

  Future<void> setMangaInLibrary(int mangaId, bool inLibrary) async {
    await _isar.writeTxn(() async {
      final row = await _isar.mangas.get(mangaId);
      if (row == null) return;
      row.inLibrary = inLibrary;
      row.updatedAt = DateTime.now();
      await _isar.mangas.put(row);
    });
  }

  Future<void> deleteManga(int id) async {
    await _isar.writeTxn(() async {
      // Cascade chapters (mirrors Drift FK ON DELETE CASCADE).
      await _isar.mangaChapters.where().mangaIdEqualTo(id).deleteAll();
      await _isar.mangaExtras.where().mangaIdEqualTo(id).deleteAll();
      await _isar.mangas.delete(id);
    });
  }

  /// "Continue reading" shelf query — manga with at least one read
  /// chapter, ordered by most-recent read_at. Returns manga + the
  /// read/total counts the UI shows as a progress ring.
  ///
  /// Chapter aggregation runs as two scans instead of one `findAll()` per
  /// manga: read chapters only (a small subset), plus a property-only scan of
  /// every chapter's mangaId for the totals. Only the manga rows that actually
  /// have a read chapter are then fetched.
  Future<List<InProgressManga>> getInProgressManga() async {
    // A chapter counts as read when isRead is set or it carries a readAt
    // stamp — same predicate as before. Only read chapters are materialized
    // (a small subset), so mangaId/readAt stay paired on the same object
    // rather than across two independently-ordered property scans.
    final readChapters = await _isar.mangaChapters
        .filter()
        .isReadEqualTo(true)
        .or()
        .readAtIsNotNull()
        .findAll();

    if (readChapters.isEmpty) return const [];

    // Every chapter's mangaId as a primitive scan — drives totalChapters
    // without materializing the full chapter table.
    final allMangaIds = await _isar.mangaChapters
        .where()
        .mangaIdProperty()
        .findAll();

    final readCounts = <int, int>{};
    final lastReadAt = <int, DateTime>{};
    for (final c in readChapters) {
      readCounts[c.mangaId] = (readCounts[c.mangaId] ?? 0) + 1;
      final stamp = c.readAt;
      if (stamp != null) {
        final current = lastReadAt[c.mangaId];
        if (current == null || stamp.isAfter(current)) {
          lastReadAt[c.mangaId] = stamp;
        }
      }
    }

    final totalCounts = <int, int>{};
    for (final mangaId in allMangaIds) {
      totalCounts[mangaId] = (totalCounts[mangaId] ?? 0) + 1;
    }

    // Fetch only the manga that have progress, preserving read-count keys.
    final ids = readCounts.keys.toList(growable: false);
    final rows = await _isar.mangas.getAll(ids);
    final extrasRows = await _isar.mangaExtras.getAllByMangaId(ids);
    final extrasById = <int, i.MangaExtras>{};
    for (final e in extrasRows) {
      if (e != null) extrasById[e.mangaId] = e;
    }

    final result = <InProgressManga>[];
    for (var i = 0; i < ids.length; i++) {
      final row = rows[i];
      if (row == null) continue; // orphaned chapters — manga was deleted
      final mangaId = ids[i];
      result.add(
        InProgressManga(
          manga: _toModel(row, extras: extrasById[mangaId]),
          readCount: readCounts[mangaId] ?? 0,
          totalChapters: totalCounts[mangaId] ?? 0,
          lastReadAt: lastReadAt[mangaId],
        ),
      );
    }

    result.sort((a, b) {
      final at = a.lastReadAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final bt = b.lastReadAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      return bt.compareTo(at);
    });
    return result;
  }

  /// Read progress (0..1) per manga id. Same two-scan approach as
  /// [getInProgressManga]: read chapters only, plus a property-only scan of
  /// every chapter's mangaId for the totals. Mangas with no read chapters are
  /// omitted; callers default them to 0.
  Future<Map<int, double>> getReadProgressByManga() async {
    final readChapters = await _isar.mangaChapters
        .filter()
        .isReadEqualTo(true)
        .or()
        .readAtIsNotNull()
        .findAll();
    if (readChapters.isEmpty) return const {};
    final readCounts = <int, int>{};
    for (final c in readChapters) {
      readCounts[c.mangaId] = (readCounts[c.mangaId] ?? 0) + 1;
    }
    final allMangaIds = await _isar.mangaChapters
        .where()
        .mangaIdProperty()
        .findAll();
    final totalCounts = <int, int>{};
    for (final mangaId in allMangaIds) {
      totalCounts[mangaId] = (totalCounts[mangaId] ?? 0) + 1;
    }
    return {
      for (final entry in readCounts.entries)
        entry.key: totalCounts[entry.key] == null || totalCounts[entry.key] == 0
            ? 0.0
            : (entry.value / totalCounts[entry.key]!).clamp(0.0, 1.0),
    };
  }

  // ── Manga: Stream API ──────────────────────────────────────────────

  Stream<List<Manga>> watchLibrary({bool fireImmediately = true}) {
    return _isar.mangas
        .filter()
        .inLibraryEqualTo(true)
        .sortByUpdatedAtDesc()
        .watch(fireImmediately: fireImmediately)
        .asyncMap(_toModels);
  }

  Stream<Manga?> watchManga(int id, {bool fireImmediately = true}) {
    return _isar.mangas
        .watchObject(id, fireImmediately: fireImmediately)
        .map((row) => row == null ? null : _toModel(row));
  }

  // watchManga cannot easily join extras on every tick without a query;
  // extras are hydrated on the Future APIs used by import/detail.

  // ── MangaChapters: Future API ──────────────────────────────────────

  Future<List<MangaChapter>> getMangaChapters(int mangaId) async {
    final rows = await _isar.mangaChapters
        .where()
        .mangaIdEqualTo(mangaId)
        .sortByIndex()
        .findAll();
    return rows.map(_chapterToModel).toList(growable: false);
  }

  /// Chapter URLs only — used by library updates to skip materializing
  /// hundreds of already-known chapters from a remote list.
  Future<Set<String>> getMangaChapterUrls(int mangaId) async {
    final urls = await _isar.mangaChapters
        .where()
        .mangaIdEqualTo(mangaId)
        .urlProperty()
        .findAll();
    return {
      for (final u in urls)
        if (u.trim().isNotEmpty) u.trim(),
    };
  }

  Future<MangaChapter?> getMangaChapterByUrl(int mangaId, String url) async {
    final row = await _isar.mangaChapters
        .where()
        .mangaIdEqualTo(mangaId)
        .filter()
        .urlEqualTo(url)
        .findFirst();
    return row == null ? null : _chapterToModel(row);
  }

  Future<MangaChapter?> getMangaChapter(int id) async {
    final row = await _isar.mangaChapters.get(id);
    return row == null ? null : _chapterToModel(row);
  }

  Future<void> insertMangaChapters(
    int mangaId,
    List<MangaChapter> chapters,
  ) async {
    await _isar.writeTxn(
      () =>
          _isar.mangaChapters.putAll(chapters.map(_chapterFromModel).toList()),
    );
  }

  Future<void> putMangaChapter(MangaChapter chapter) async {
    await _isar.writeTxn(
      () => _isar.mangaChapters.put(_chapterFromModel(chapter)),
    );
  }

  /// Insert only the chapters whose URL is not already persisted, keeping
  /// existing rows (and their read/download/open state) untouched. Returns
  /// the newly added chapters — these are "new" (`isOpened == false`,
  /// `dateFetch` stamped) and drive the library badge.
  Future<List<MangaChapter>> mergeNewChapters(
    int mangaId,
    List<MangaChapter> incoming,
  ) async {
    final existing = await getMangaChapters(mangaId);
    final existingUrls = <String>{
      for (final c in existing)
        if (c.url.isNotEmpty) c.url.trim(),
    };
    final now = DateTime.now().millisecondsSinceEpoch;
    final fresh = incoming
        .where((c) => !existingUrls.contains(c.url.trim()))
        .map(
          (c) => c.copyWith(
            mangaId: mangaId,
            dateFetch: c.dateFetch > 0 ? c.dateFetch : now,
            isOpened: false,
          ),
        )
        .toList(growable: false);
    if (fresh.isNotEmpty) {
      await _isar.writeTxn(
        () => _isar.mangaChapters.putAll(fresh.map(_chapterFromModel).toList()),
      );
    }
    return fresh;
  }

  /// mangaId → count of update-discovered chapters not yet opened.
  /// Chapters from the initial library add keep `dateFetch == 0` and are
  /// excluded so badges only mark titles that gained chapters on a poll.
  Future<Map<int, int>> countNewChaptersByManga() async {
    final rows = await _isar.mangaChapters
        .filter()
        .isOpenedEqualTo(false)
        .dateFetchGreaterThan(0)
        .findAll();
    final map = <int, int>{};
    for (final r in rows) {
      final mangaId = r.mangaId;
      map[mangaId] = (map[mangaId] ?? 0) + 1;
    }
    return map;
  }

  /// Titles already being read sometimes gained chapters without a `dateFetch`
  /// stamp (detail refresh inserted them as ordinary rows). Stamp a short
  /// run of unopened chapters past the furthest read/opened chapter so the
  /// library pill can see them. A long unread backlog is left alone.
  Future<void> backfillRecentNewChapters() async {
    final rows = await _isar.mangaChapters.where().findAll();
    if (rows.isEmpty) return;
    final byManga = <int, List<i.MangaChapter>>{};
    for (final row in rows) {
      byManga.putIfAbsent(row.mangaId, () => []).add(row);
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final dirty = <i.MangaChapter>[];
    for (final chapters in byManga.values) {
      double? frontier;
      var hasProgress = false;
      for (final ch in chapters) {
        if (!ch.isRead && !ch.isOpened) continue;
        hasProgress = true;
        if (ch.chapterNumber < 0) continue;
        frontier = frontier == null
            ? ch.chapterNumber
            : (ch.chapterNumber > frontier ? ch.chapterNumber : frontier);
      }
      if (!hasProgress || frontier == null) continue;
      final ahead = [
        for (final ch in chapters)
          if (!ch.isOpened &&
              !ch.isRead &&
              ch.dateFetch <= 0 &&
              ch.chapterNumber > frontier)
            ch,
      ];
      if (ahead.isEmpty || ahead.length > 40) continue;
      for (final ch in ahead) {
        ch.dateFetch = now;
        ch.isOpened = false;
        dirty.add(ch);
      }
    }
    if (dirty.isEmpty) return;
    await _isar.writeTxn(() => _isar.mangaChapters.putAll(dirty));
  }

  Future<void> deleteMangaChapters(int mangaId) async {
    await _isar.writeTxn(
      () => _isar.mangaChapters.where().mangaIdEqualTo(mangaId).deleteAll(),
    );
  }

  Future<void> markMangaChapterRead(int chapterId) async {
    await _isar.writeTxn(() async {
      final row = await _isar.mangaChapters.get(chapterId);
      if (row == null) return;
      row.isRead = true;
      row.isOpened = true;
      // Clear in-progress page so the list no longer shows "Page N".
      row.lastPageRead = 0;
      row.scrollPosition = 0;
      row.readAt = DateTime.now();
      await _isar.mangaChapters.put(row);
    });
  }

  /// Clears read flag; keeps [lastPageRead] / scroll so Continue can resume.
  Future<void> markMangaChapterUnread(int chapterId) async {
    await _isar.writeTxn(() async {
      final row = await _isar.mangaChapters.get(chapterId);
      if (row == null) return;
      row.isRead = false;
      row.readAt = null;
      await _isar.mangaChapters.put(row);
    });
  }

  Future<void> setMangaChapterBookmarked(int chapterId, bool value) async {
    await _isar.writeTxn(() async {
      final row = await _isar.mangaChapters.get(chapterId);
      if (row == null) return;
      row.isBookmarked = value;
      await _isar.mangaChapters.put(row);
    });
  }

  /// Library titles whose name matches [name] (case-insensitive), optionally
  /// excluding one id — used by duplicate merge.
  Future<List<Manga>> findLibraryMangaByNameIgnoreCase(
    String name, {
    int? excludeId,
  }) async {
    final needle = name.trim().toLowerCase();
    if (needle.isEmpty) return const [];
    final library = await _isar.mangas.filter().inLibraryEqualTo(true).findAll();
    final out = <Manga>[];
    for (final row in library) {
      if (excludeId != null && row.id == excludeId) continue;
      if (row.name.trim().toLowerCase() == needle) {
        out.add(await _toModelWithExtras(row));
      }
    }
    return out;
  }

  Future<MangaChapter?> getMangaChapterById(int chapterId) async {
    final row = await _isar.mangaChapters.get(chapterId);
    return row == null ? null : _chapterToModel(row);
  }

  Future<void> markMangaChapterOpened(int chapterId) async {
    await _isar.writeTxn(() async {
      final row = await _isar.mangaChapters.get(chapterId);
      if (row == null) return;
      row.isOpened = true;
      await _isar.mangaChapters.put(row);
    });
  }

  Future<void> updateMangaChapterProgress(int chapterId, int page) async {
    await _isar.writeTxn(() async {
      final row = await _isar.mangaChapters.get(chapterId);
      if (row == null) return;
      row.lastPageRead = page;
      row.readAt = DateTime.now();
      await _isar.mangaChapters.put(row);
    });
  }

  Future<void> updateMangaChapterScrollPosition(
    int chapterId,
    double position, {
    int? readingCharOffset,
  }) async {
    await _isar.writeTxn(() async {
      final row = await _isar.mangaChapters.get(chapterId);
      if (row == null) return;
      row.scrollPosition = position;
      if (readingCharOffset != null) {
        row.readingCharOffset = readingCharOffset;
      }
      row.readAt = DateTime.now();
      await _isar.mangaChapters.put(row);
    });
  }

  Future<void> updateMangaChapterReadingOffset(
    int chapterId,
    int charOffset,
  ) async {
    await _isar.writeTxn(() async {
      final row = await _isar.mangaChapters.get(chapterId);
      if (row == null) return;
      row.readingCharOffset = charOffset;
      row.readAt = DateTime.now();
      await _isar.mangaChapters.put(row);
    });
  }

  Future<void> markMangaChapterDownloaded(
    int chapterId,
    bool downloaded,
  ) async {
    await _isar.writeTxn(() async {
      final row = await _isar.mangaChapters.get(chapterId);
      if (row == null) return;
      row.isDownloaded = downloaded;
      await _isar.mangaChapters.put(row);
    });
  }

  Future<void> clearMangaChapterHistory(int mangaId) async {
    await _isar.writeTxn(() async {
      final chapters = await _isar.mangaChapters
          .where()
          .mangaIdEqualTo(mangaId)
          .findAll();
      for (final c in chapters) {
        c.isRead = false;
        c.isOpened = false;
        c.lastPageRead = 0;
        c.scrollPosition = 0.0;
        c.readingCharOffset = null;
        c.readAt = null;
      }
      await _isar.mangaChapters.putAll(chapters);
    });
  }

  // ── MangaChapters: Stream API ──────────────────────────────────────

  Stream<List<MangaChapter>> watchMangaChapters(
    int mangaId, {
    bool fireImmediately = true,
  }) {
    return _isar.mangaChapters
        .where()
        .mangaIdEqualTo(mangaId)
        .sortByIndex()
        .watch(fireImmediately: fireImmediately)
        .map((rows) => rows.map(_chapterToModel).toList());
  }

  // ── Conversions ────────────────────────────────────────────────────

  Future<List<Manga>> _toModels(List<i.Manga> rows) async {
    if (rows.isEmpty) return const [];
    final extras = await _isar.mangaExtras.where().findAll();
    final byId = {for (final e in extras) e.mangaId: e};
    return [
      for (final row in rows) _toModel(row, extras: byId[row.id ?? 0]),
    ];
  }

  Future<Manga> _toModelWithExtras(i.Manga row) async {
    final extras = await _isar.mangaExtras
        .where()
        .mangaIdEqualTo(row.id ?? 0)
        .findFirst();
    return _toModel(row, extras: extras);
  }

  Future<void> _writeExtras(int mangaId, Manga manga) async {
    final hasCats = manga.categoryIds.isNotEmpty;
    final hasNotes = manga.notes != null && manga.notes!.isNotEmpty;
    final hasCover =
        manga.customCoverPath != null && manga.customCoverPath!.isNotEmpty;
    final hasFlags = manga.viewerFlags != 0 || manga.chapterFlags != 0;
    final hasAlts = manga.alternateTitles.isNotEmpty;
    await _isar.writeTxn(() async {
      final existing = await _isar.mangaExtras
          .where()
          .mangaIdEqualTo(mangaId)
          .findFirst();
      if (!hasCats && !hasNotes && !hasCover && !hasFlags && !hasAlts) {
        if (existing != null) {
          await _isar.mangaExtras.delete(existing.id ?? 0);
        }
        return;
      }
      if (existing == null) {
        await _isar.mangaExtras.put(
          i.MangaExtras(
            mangaId: mangaId,
            categoryIds: manga.categoryIds,
            notes: manga.notes,
            customCoverPath: manga.customCoverPath,
            viewerFlags: manga.viewerFlags,
            chapterFlags: manga.chapterFlags,
            alternateTitles: manga.alternateTitles,
          ),
        );
      } else {
        existing.categoryIds = manga.categoryIds;
        existing.notes = manga.notes;
        existing.customCoverPath = manga.customCoverPath;
        existing.viewerFlags = manga.viewerFlags;
        existing.chapterFlags = manga.chapterFlags;
        existing.alternateTitles = manga.alternateTitles;
        await _isar.mangaExtras.put(existing);
      }
    });
  }

  static Manga _toModel(i.Manga m, {i.MangaExtras? extras}) => Manga(
    id: m.id ?? 0,
    name: m.name,
    url: m.url,
    imageUrl: m.imageUrl,
    author: m.author,
    artist: m.artist,
    description: m.description,
    status: m.status,
    genres: m.genres ?? const [],
    sourceId: m.sourceId,
    inLibrary: m.inLibrary,
    readingStatus: m.readingStatus,
    memo: m.memo,
    categoryIds: extras?.categoryIds,
    notes: extras?.notes,
    customCoverPath: extras?.customCoverPath,
    viewerFlags: extras?.viewerFlags ?? 0,
    chapterFlags: extras?.chapterFlags ?? 0,
    alternateTitles: extras?.alternateTitles,
    createdAt: m.createdAt,
    updatedAt: m.updatedAt,
  );

  static i.Manga _fromModel(Manga m) => i.Manga(
    id: m.id == 0 ? Isar.autoIncrement : m.id,
    name: m.name,
    url: m.url,
    imageUrl: m.imageUrl,
    author: m.author,
    artist: m.artist,
    description: m.description,
    status: m.status,
    genres: m.genres,
    sourceId: m.sourceId,
    inLibrary: m.inLibrary,
    readingStatus: m.readingStatus,
    memo: m.memo,
    createdAt: m.createdAt,
    updatedAt: m.updatedAt,
  );

  static MangaChapter _chapterToModel(i.MangaChapter c) => MangaChapter(
    id: c.id ?? 0,
    mangaId: c.mangaId,
    name: c.name,
    url: c.url,
    scanlator: c.scanlator,
    dateUpload: c.dateUpload,
    index: c.index,
    isRead: c.isRead,
    lastPageRead: c.lastPageRead,
    scrollPosition: c.scrollPosition,
    readingCharOffset: c.readingCharOffset,
    chapterNumber: c.chapterNumber,
    isBookmarked: c.isBookmarked,
    isDownloaded: c.isDownloaded,
    isOpened: c.isOpened,
    readAt: c.readAt,
    dateFetch: c.dateFetch,
    memo: c.memo,
  );

  static i.MangaChapter _chapterFromModel(MangaChapter c) => i.MangaChapter(
    id: c.id == 0 ? Isar.autoIncrement : c.id,
    mangaId: c.mangaId,
    name: c.name,
    url: c.url,
    scanlator: c.scanlator,
    dateUpload: c.dateUpload,
    index: c.index,
    isRead: c.isRead,
    lastPageRead: c.lastPageRead,
    scrollPosition: c.scrollPosition,
    readingCharOffset: c.readingCharOffset,
    chapterNumber: c.chapterNumber,
    isBookmarked: c.isBookmarked,
    isDownloaded: c.isDownloaded,
    isOpened: c.isOpened,
    readAt: c.readAt,
    dateFetch: c.dateFetch,
    memo: c.memo,
  );
}

/// A manga row + its read progress, for the "Continue Reading" shelf.
/// Replaces the raw `Map<String, dynamic>` the Drift version returned.
class InProgressManga {
  final Manga manga;
  final int readCount;
  final int totalChapters;
  final DateTime? lastReadAt;

  const InProgressManga({
    required this.manga,
    required this.readCount,
    required this.totalChapters,
    required this.lastReadAt,
  });

  double get progress => totalChapters == 0 ? 0.0 : readCount / totalChapters;
}
