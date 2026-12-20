import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import '../../core/services/app_storage.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../core/models/manga_chapter.dart';
import '../../core/models/manga_page.dart';
import '../../core/providers.dart';
import '../../core/repositories/repositories.dart';
import '../../core/services/chapter_auto_delete.dart';
import '../../core/services/continue_widget_service.dart';
import '../../core/services/download/download_manager.dart';
import '../../core/services/download_prefs.dart';
import '../../core/services/extension_manager.dart';
import '../../core/services/extension_source_resolve.dart';
import '../../core/services/keiyoushi_service.dart';
import '../../core/services/local_cbz_pages.dart';
import '../../core/services/local_cbz_source.dart';
import '../../core/services/media_export_service.dart';
import '../../core/utils/chapter_language.dart';
import '../../core/utils/chapter_memo.dart';
import '../../core/services/security_prefs.dart';
import '../../core/services/stats_service.dart';
import '../../core/services/trackers/track_chapter_use_case.dart';
import '../../core/services/trackers/track_sync_feedback.dart';
import '../../eval/dispatch_service.dart';
import '../../eval/models/m_chapter.dart';
import '../../eval/models/m_pages.dart';
import '../../eval/models/m_source.dart';
import '../../features/snippets/bookmarks_provider.dart';
import '../../router/router.dart';
import '../../theme/theme_provider.dart';
import '../../theme/tokens/app_colors.dart';
import '../../widgets/dialog_sheet.dart';
import '../../widgets/toast.dart';
import 'managers/manga_page_session_cache.dart';
import 'mixins/reader_memory_management.dart';
import 'models/page_data.dart';
import 'reader_settings_sheet.dart';
import 'views/manga_image_view_paged.dart';
import 'views/manga_image_view_webtoon.dart';
import 'views/reader_view_props.dart';
import 'widgets/chapter_list_dialog.dart';
import 'widgets/color_filter_widget.dart';
import 'widgets/image_actions_dialog.dart';
import 'widgets/navigation_overlay.dart';
import 'widgets/page_indicator.dart';
import 'widgets/reader_app_bar.dart';
import 'widgets/reader_bottom_bar.dart';

class MangaReaderScreen extends ConsumerStatefulWidget {
  final int? mangaId;
  final String sourceId;
  final String mangaUrl;
  final String chapterUrl;
  final String chapterName;
  final int? pageNumber;

  const MangaReaderScreen({
    super.key,
    this.mangaId,
    required this.sourceId,
    required this.mangaUrl,
    required this.chapterUrl,
    required this.chapterName,
    this.pageNumber,
  });

  @override
  ConsumerState<MangaReaderScreen> createState() => _MangaReaderScreenState();
}

class _MangaReaderScreenState extends ConsumerState<MangaReaderScreen>
    with WidgetsBindingObserver, ReaderMemoryManagement {
  late final KeiyoushiService _keiyoushi;
  late final ExtensionDispatchService _dispatch;
  late final StatsService _stats;
  DownloadManager? _downloadManager;
  MSource? _mSource;
  Repositories? _repos;
  ExtensionManager? _extensionManager;
  bool _loading = true;
  String? _error;
  final _pageCtrl = PageController();
  final ItemScrollController _itemScrollCtrl = ItemScrollController();
  final ItemPositionsListener _itemPositionsListener =
      ItemPositionsListener.create();
  final ValueNotifier<int> _currentPageNotifier = ValueNotifier<int>(0);
  final ValueNotifier<bool> _showToolbar = ValueNotifier<bool>(false);

  /// Flat page-list length. Bumped on chapter preload / transition insert so
  /// only the page stack and page-count chrome rebuild — not the whole reader.
  final ValueNotifier<int> _pageCount = ValueNotifier<int>(0);
  bool _showNavigationOverlay = false;
  bool _didShowNavigationOverlay = false;

  /// Bookmark flag for the current page. Notifier so only the app-bar
  /// bookmark button rebuilds — not the whole reader — on each page change.
  final ValueNotifier<bool> _isBookmarked = ValueNotifier<bool>(false);

  /// Last (chapter, page) the bookmark DB was queried for. Scroll handlers
  /// hit this on every page transition; skip the query when unchanged.
  int? _bookmarkChapterId;
  int? _bookmarkPageNumber;
  Timer? _saveTimer;
  Timer? _readingTimer;
  int _elapsedReadingSeconds = 0;

  // ── Webtoon scroll anchoring ─────────────────────────────────────
  // Scroll offset is measured from the top of the list, so any height
  // change *above* the viewport (placeholder → decoded strip) shifts what
  // the fixed offset points at. Compensate by moving the offset by the same
  // delta — never jumpTo a remembered index, which fights an active drag and
  // pins the user in place. Which items count as "above" comes from the live
  // layout positions, never from a remembered anchor index: during a fling
  // the anchor lags a frame or two, and a strip that is really *below* the
  // viewport would be treated as above and add its full height to the
  // offset. That is the jump that skips pages in webtoon mode.

  /// Coalesced height-delta of items above the viewport, applied next frame.
  double _pendingHeightDelta = 0;
  bool _heightDeltaScheduled = false;

  /// Flat index a resume must land on in continuous mode, or null when no
  /// resume is pending. Mirrors mangayomi's
  /// `_initialContinuousJumpPending`: while set, scroll reports from the
  /// first layout must not move the current page or save page 0 over the
  /// saved position.
  int? _restoreIndex;

  /// Drives pixel-offset compensation when strips above resize.
  final ScrollOffsetController _scrollOffsetCtrl = ScrollOffsetController();

  /// The full chapter list for this manga (cached for navigation lookups).
  List<MangaChapter> _chapters = [];

  /// Title and source memo used when downloading chapters from the reader.
  String _mangaTitle = '';
  String _mangaMemo = '';

  /// The DB chapter row for the page currently being read.
  MangaChapter? _currentChapter;

  /// Guard against duplicate next-chapter preloading.
  bool _isNextChapterPreloading = false;

  /// Set when the last chapter transition has been shown.
  bool _isLastPageTransition = false;

  /// Number of pages from the end that trigger preload.
  final int _pagePreloadAmount = 5;

  /// Bumped when a new prefetch pass starts, so older workers stop.
  int _prefetchSessionId = 0;

  /// Pages to warm ahead of the current page, and a little behind it.
  static const int _prefetchForward = 6;
  static const int _prefetchBackward = 2;

  ReaderSettings _settings = ReaderSettings();
  bool _seriesReadingModeSaved = false;
  Timer? _autoScrollTimer;

  /// Bumped on dispose so late Futures from getPageList/preload abandon work.
  int _loadSession = 0;

  /// Flip before tearing down controllers so async chains stop chaining.
  bool _leftReader = false;

  List<PageData> get _pages => pages;

  bool _isLive(int session) =>
      !_leftReader && mounted && session == _loadSession;

  @override
  void initState() {
    super.initState();
    final openedMangaId = widget.mangaId;
    if (openedMangaId != null) {
      ref.read(libraryProvider.notifier).noteOpened('m:$openedMangaId');
    }
    _keiyoushi = ref.read(keiyoushiServiceProvider);
    _dispatch = ref.read(extensionServiceProvider);
    _repos = ref.read(repositoriesProvider);
    _extensionManager = ref.read(extensionManagerProvider);
    _stats = ref.read(statsServiceProvider);
    _downloadManager = ref.read(downloadManagerProvider.notifier).manager;
    WidgetsBinding.instance.addObserver(this);
    _itemPositionsListener.itemPositions.addListener(_onWebtoonScroll);
    _initAsync();
  }

  Future<void> _initAsync() async {
    final session = _loadSession;
    await _loadSettings();
    if (!_isLive(session)) return;
    _applyOrientation();
    _applyWakelock();
    try {
      _mSource = await resolveExtensionMSource(
        ref.read(repositoriesProvider),
        widget.sourceId,
      );
    } catch (_) {
      _mSource = null;
    }
    if (!_isLive(session)) return;
    if (widget.mangaId != null && _repos != null) {
      final manga = await _repos!.manga.getMangaById(widget.mangaId!);
      if (!_isLive(session)) return;
      if (manga != null) {
        _mangaTitle = manga.name;
        _mangaMemo = manga.memo ?? '';
      }
      final ch = await _repos!.manga.getMangaChapterByUrl(
        widget.mangaId!,
        widget.chapterUrl,
      );
      if (!_isLive(session)) return;
      if (ch != null) {
        _currentChapter = ch;
        if (!ch.isOpened) {
          await _repos!.manga.markMangaChapterOpened(ch.id);
        }
      }
      if (!_isLive(session)) return;
      _chapters = await _repos!.manga.getMangaChapters(widget.mangaId!);
    }
    if (_isLive(session)) _load();
  }

  @override
  void dispose() {
    _leftReader = true;
    _loadSession++;
    _prefetchSessionId++;
    _isNextChapterPreloading = false;
    _cacheLoadedPages();
    _saveTimer?.cancel();
    _saveTimer = null;
    _autoScrollTimer?.cancel();
    _autoScrollTimer = null;
    _stopReadingTimer();
    _flushPageProgress();
    _restoreSystemUI();
    WakelockPlus.disable();
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    _itemPositionsListener.itemPositions.removeListener(_onWebtoonScroll);
    WidgetsBinding.instance.removeObserver(this);
    _pageCtrl.dispose();
    _currentPageNotifier.dispose();
    _showToolbar.dispose();
    _pageCount.dispose();
    _isBookmarked.dispose();
    disposePreloadManager();
    super.dispose();
  }

  /// Persist resolved page paths so reopening this chapter skips network work.
  void _cacheLoadedPages() {
    if (_pages.isEmpty) return;
    final sourceIds = <String>{widget.sourceId};
    final resolved = _mSource?.id;
    if (resolved != null && resolved.isNotEmpty) {
      sourceIds.add(resolved);
    }
    final byChapter = <String, List<PageData>>{};
    for (final page in _pages) {
      if (page.isTransitionPage) continue;
      final ch = page.chapter;
      if (ch == null) continue;
      byChapter.putIfAbsent(ch.url, () => []).add(page);
    }
    for (final sourceId in sourceIds) {
      for (final entry in byChapter.entries) {
        MangaPageSessionCache.store(sourceId, entry.key, entry.value);
      }
    }
  }

  void _applySystemUI() {
    if (_settings.fullscreen) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      SystemChrome.setSystemUIOverlayStyle(
        const SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          systemNavigationBarColor: Colors.black,
        ),
      );
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      SystemChrome.setSystemUIOverlayStyle(
        const SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          systemNavigationBarColor: Colors.black,
        ),
      );
    }
  }

  void _restoreSystemUI() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  /// Applies [ReaderSettings.rotationMode]. Book mode follows the same
  /// rotation preference so spreads work in portrait and landscape.
  void _applyOrientation() {
    switch (_settings.rotationMode) {
      case RotationMode.portrait:
        SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
        ]);
      case RotationMode.landscape:
        SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
      case RotationMode.free:
        SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    }
  }

  Future<void> _applyWakelock() async {
    try {
      if (_settings.keepScreenOn) {
        await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
    } catch (_) {
      // Platform may not support wakelock (e.g. some desktop targets).
    }
  }

  bool get _isContinuousMode =>
      _settings.readingMode == ReadingMode.webtoon ||
      _settings.readingMode == ReadingMode.longStrip ||
      _settings.readingMode == ReadingMode.longStripWithGaps;

  /// True when book/spread mode should drive the [PageView] item count.
  bool get _isBookModeActive => _settings.bookMode && !_isContinuousMode;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _stopReadingTimer();
      _flushPageProgress();
      WakelockPlus.disable();
    } else if (state == AppLifecycleState.resumed) {
      _applyWakelock();
      if (!_loading && _error == null) _startReadingTimer();
    }
  }

  /// Resolve the sourceId: translate old Mihon numeric IDs to the hex
  /// sourceId used by the Dalvik server cache. Falls back to [widget.sourceId]
  /// when no matching extension is found.
  Future<String> _resolveSourceId() async {
    if (_extensionManager == null) return widget.sourceId;
    final resolved = await _extensionManager!.resolveSourceId(widget.sourceId);
    return resolved.isNotEmpty ? resolved : widget.sourceId;
  }

  /// Normalize Dalvik local page paths (`file://` URI or absolute path).
  String _normalizeLocalPath(String path) {
    if (path.startsWith('file:')) {
      try {
        return Uri.parse(path).toFilePath();
      } catch (_) {
        return path.replaceFirst(RegExp(r'^file://'), '');
      }
    }
    return path;
  }

  /// Build [PageData] for [chapter], preferring on-disk downloads (Mihon
  /// DownloadPageLoader / Mangayomi isLocale pattern) before the network
  /// getPageList.
  Future<List<PageData>> _pagesForChapter(
    MangaChapter chapter, {
    required int session,
  }) async {
    if (!_isLive(session)) return const [];
    final sourceId = await _resolveSourceId();
    if (!_isLive(session)) return const [];

    // Local CBZ / folder chapters — never hit Dalvik or extension page lists.
    if (LocalCbzSource.isLocal(sourceId) ||
        LocalCbzSource.isLocal(widget.sourceId)) {
      try {
        final local = await LocalCbzPages.resolvePages(chapter.url);
        if (!_isLive(session)) return const [];
        if (local.isNotEmpty) {
          if (!chapter.isDownloaded && chapter.id > 0 && _repos != null) {
            unawaited(
              _repos!.manga.markMangaChapterDownloaded(chapter.id, true),
            );
          }
          final pages = local.asMap().entries.map((e) {
            final path = _normalizeLocalPath(local[e.key]);
            return PageData.page(
              mangaPage: MangaPage(
                index: e.key,
                imageUrl: path,
                localPath: path,
                chapterUrl: chapter.url,
              ),
              chapter: chapter,
              pageIndex: e.key,
            )..localPath = path;
          }).toList();
          MangaPageSessionCache.store(sourceId, chapter.url, pages);
          return pages;
        }
      } catch (_) {
        // Fall through to empty / error handling below.
      }
      return const [];
    }

    final source = _mSource ??
        await resolveExtensionMSource(
          ref.read(repositoriesProvider),
          sourceId,
        );
    if (!_isLive(session)) return const [];
    _mSource = source;

    // Local pages: Mihon via Dalvik; JS via the same on-disk layout the
    // download manager writes under applicationSupport/manga/...
    try {
      List<String> local = const [];
      if (source.isJs) {
        local = await _listLocalJsPages(
          sourceId: sourceId,
          mangaUrl: widget.mangaUrl,
          chapterUrl: chapter.url,
        );
      } else {
        local = await _keiyoushi.getLocalPages(
          sourceId: sourceId,
          mangaUrl: widget.mangaUrl,
          chapterUrl: chapter.url,
        );
      }
      if (!_isLive(session)) return const [];
      if (local.isNotEmpty) {
        // Heal the DB flag if files exist but isDownloaded was never set.
        if (!chapter.isDownloaded && chapter.id > 0 && _repos != null) {
          unawaited(
            _repos!.manga.markMangaChapterDownloaded(chapter.id, true),
          );
        }
        return local.asMap().entries.map((e) {
          final path = _normalizeLocalPath(local[e.key]);
          return PageData.page(
            mangaPage: MangaPage(
              index: e.key,
              imageUrl: path,
              localPath: path,
              chapterUrl: chapter.url,
            ),
            chapter: chapter,
            pageIndex: e.key,
          )..localPath = path;
        }).toList();
      }
    } catch (_) {
      // Fall through to network page list.
    }

    if (!_isLive(session)) return const [];
    final cached = MangaPageSessionCache.lookup(sourceId, chapter.url);
    if (cached != null && cached.isNotEmpty) {
      return [
        for (var i = 0; i < cached.length; i++) cached[i]..pageIndex = i,
      ];
    }

    if (!_isLive(session)) return const [];
    final chapterArg = MChapter(
      url: chapter.url,
      name: chapter.name,
      memo: enrichChapterMemo(
        chapterMemo: chapter.memo,
        mangaUrl: widget.mangaUrl,
        chapterUrl: chapter.url,
      ),
    );
    final pagesWrapped = await _getPagesWithExtensionRetry(
      source,
      chapterArg,
    );
    if (!_isLive(session)) return const [];
    final flat = [
      for (final group in pagesWrapped)
        for (final p in group.pages) p,
    ];
    return flat.asMap().entries.map((e) {
      final page = e.value;
      return PageData.page(
        mangaPage: MangaPage(
          index: e.key,
          imageUrl: page.url,
          headers: page.headers,
          chapterUrl: chapter.url,
        ),
        chapter: chapter,
        pageIndex: e.key,
      );
    }).toList();
  }

  /// Fetch the page list. When Dalvik reports that the source is not loaded
  /// (its in-memory extension cache was lost or loading failed while offline),
  /// load the installed APK again and retry once. Without this the reader
  /// stays on the error screen until the app is restarted.
  Future<List<MPages>> _getPagesWithExtensionRetry(
    MSource source,
    MChapter chapter,
  ) async {
    try {
      return await _dispatch.getPageList(source, chapter);
    } catch (e) {
      final msg = e.toString().toLowerCase();
      if (!msg.contains('not loaded') && !msg.contains('loadextension')) {
        rethrow;
      }
      final loaded = await _extensionManager?.ensureDalvikSourceLoaded(
            widget.sourceId,
          ) ??
          false;
      if (!loaded) rethrow;
      return _dispatch.getPageList(source, chapter);
    }
  }

  Future<List<String>> _listLocalJsPages({
    required String sourceId,
    required String mangaUrl,
    required String chapterUrl,
  }) async {
    final supportDir = await AppStorage.support();
    final mangaKey =
        sha256.convert(utf8.encode(mangaUrl)).toString().substring(0, 16);
    final chKey =
        sha256.convert(utf8.encode(chapterUrl)).toString().substring(0, 16);
    final dir = Directory(
      '${supportDir.path}/manga/$sourceId/$mangaKey/$chKey',
    );
    if (!await dir.exists()) return const [];
    final files = await dir.list().where((e) => e is File).cast<File>().toList();
    files.retainWhere((f) => f.path.toLowerCase().endsWith('.jpg'));
    files.sort((a, b) {
      int idx(File f) =>
          int.tryParse(p.basenameWithoutExtension(f.path)) ?? 1 << 30;
      return idx(a).compareTo(idx(b));
    });
    return [for (final f in files) f.path];
  }

  Future<void> _load() async {
    final session = _loadSession;
    // Fresh page list — pending height corrections are invalid.
    _pendingHeightDelta = 0;
    _heightDeltaScheduled = false;
    _restoreIndex = null;
    try {
      final currentCh = _getCurrentChapter();
      if (currentCh == null) {
        // Chapter may not be in DB yet — synthesize a stub for page load.
        final stub = MangaChapter(
          id: 0,
          mangaId: widget.mangaId ?? 0,
          name: widget.chapterName,
          url: widget.chapterUrl,
          dateUpload: 0,
          index: 0,
        );
        final pageDataList = await _pagesForChapter(stub, session: session);
        if (!_isLive(session)) return;
        if (pageDataList.isEmpty) {
          setState(() {
            _error = 'No pages found';
            _loading = false;
          });
          return;
        }
        _currentChapter = stub;
        initializePreloadManager(
          pageDataList,
          onPagesUpdated: () {
            if (_isLive(session)) _pageCount.value = pageCount;
          },
        );
        _pageCount.value = pageCount;
        setState(() {
          _loading = false;
        });
        await _initProgress();
        if (!_isLive(session)) return;
        _startReadingTimer();
        _prefetchPagesInOrder(); // intentionally not awaited
        _proactivePreload();
        _updateBookmarkState();
        return;
      }

      final pageDataList =
          await _pagesForChapter(currentCh, session: session);
      if (!_isLive(session)) return;

      if (pageDataList.isEmpty) {
        setState(() {
          _error = 'No pages found';
          _loading = false;
        });
        return;
      }

      // Initialize the preload manager with the current chapter's pages
      initializePreloadManager(
        pageDataList,
        onPagesUpdated: () {
          if (_isLive(session)) _pageCount.value = pageCount;
        },
      );
      _pageCount.value = pageCount;

      setState(() {
        _loading = false;
      });

      await _initProgress();
      if (!_isLive(session)) return;
      _startReadingTimer();
      _prefetchPagesInOrder(); // intentionally not awaited
      _proactivePreload();
      _updateBookmarkState();
    } catch (e) {
      if (!_isLive(session)) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  /// Returns the _currentChapter, or looks it up if null.
  MangaChapter? _getCurrentChapter() {
    if (_currentChapter != null) return _currentChapter;
    // Fallback: create a minimal chapter for the current URL
    return MangaChapter(
      id: 0,
      mangaId: widget.mangaId ?? 0,
      name: widget.chapterName,
      url: widget.chapterUrl,
      index: 0,
    );
  }

  /// Returns a reading-order list (oldest chapter first, newest chapter last)
  /// by sorting the cached chapters by their [MangaChapter.index] descending.
  ///
  /// Extensions return chapters newest-first, so lowest index = newest chapter.
  /// To get reading order we need the reverse: highest index → oldest chapter.
  /// This is equivalent to mangayomi's getChapterListForReading() which returns
  /// chapters sorted by parsed chapter number, ascending.
  List<MangaChapter> get _readingOrderChapters {
    final sorted = List<MangaChapter>.from(_chapters)
      ..sort((a, b) => b.index.compareTo(a.index));
    return sorted;
  }

  /// Finds the current chapter's position in reading order and returns the
  /// next chapter, staying on the same language when parallel translations
  /// exist (e.g. Ch.1 English → Ch.2 English, skipping Ch.1 Spanish).
  MangaChapter? _findNextChapter(MangaChapter ch) {
    return ChapterLanguage.next(_readingOrderChapters, ch);
  }

  /// Finds the previous chapter in reading order, same-language aware.
  MangaChapter? _findPrevChapter(MangaChapter ch) {
    return ChapterLanguage.previous(_readingOrderChapters, ch);
  }

  Future<void> _loadSettings() async {
    if (widget.mangaId == null) return;
    final prefs = await SharedPreferences.getInstance();
    final mangaId = widget.mangaId!;

    // Global defaults (Settings → Typography → Default manga reading mode).
    var settings = ReaderSettings();
    final globalRaw = prefs.getString('reader_settings');
    if (globalRaw != null) {
      try {
        settings = ReaderSettings.fromJson(
          json.decode(globalRaw) as Map<String, dynamic>,
        );
      } catch (_) {}
    }
    final globalMode = settings.readingMode;

    // Per-manga prefs for brightness / crop / etc.
    ReaderSettings? local;
    final localRaw = prefs.getString('reader_$mangaId');
    if (localRaw != null) {
      try {
        local = ReaderSettings.fromJson(
          json.decode(localRaw) as Map<String, dynamic>,
        );
        settings = local.copyWith(readingMode: globalMode);
      } catch (_) {}
    }

    var seriesSaved = false;
    try {
      final manga = await _repos?.manga.getMangaById(mangaId);
      if (manga != null) {
        final fromFlags = ViewerFlags.readingModeFromFlags(manga.viewerFlags);
        if (fromFlags != null) {
          // Explicit per-series override (reader sheet / Mihon backup).
          settings = settings.copyWith(readingMode: fromFlags);
          seriesSaved = true;
        } else if (await _mangaIsInProgress(mangaId)) {
          // Already reading this title: keep the last per-manga mode so a
          // global default change does not yank mid-series. First in-progress
          // open without local prefs still adopts the current global once.
          if (local != null) {
            settings = settings.copyWith(readingMode: local.readingMode);
          }
          await prefs.setString(
            'reader_$mangaId',
            json.encode(settings.toJson()),
          );
        } else {
          // Unread / unopened: always the current global default.
          settings = settings.copyWith(readingMode: globalMode);
        }
      }
    } catch (_) {}

    if (!mounted) return;
    _settings = settings;
    _seriesReadingModeSaved = seriesSaved;
    _applySystemUI();
    _syncAutoScroll();
  }

  /// True when any chapter was opened, read, or has page progress.
  Future<bool> _mangaIsInProgress(int mangaId) async {
    final chapters = await _repos?.manga.getMangaChapters(mangaId);
    if (chapters == null || chapters.isEmpty) return false;
    return chapters.any(
      (c) => c.isRead || c.isOpened || c.lastPageRead > 0,
    );
  }

  Future<void> _saveSettings() async {
    if (widget.mangaId == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'reader_${widget.mangaId}',
      json.encode(_settings.toJson()),
    );
  }

  Future<void> _persistSeriesReadingMode(ReadingMode mode) async {
    final mangaId = widget.mangaId;
    if (mangaId == null || _repos == null) return;
    final manga = await _repos!.manga.getMangaById(mangaId);
    if (manga == null) return;
    final flags = ViewerFlags.flagsForReadingMode(mode, manga.viewerFlags);
    await _repos!.manga.updateMangaExtras(mangaId, viewerFlags: flags);
    if (mounted) setState(() => _seriesReadingModeSaved = true);
  }

  void _syncAutoScroll() {
    _autoScrollTimer?.cancel();
    _autoScrollTimer = null;
    if (!_settings.autoScroll || !_isContinuousMode) return;
    final ms = (900 / _settings.autoScrollSpeed.clamp(0.25, 4.0)).round();
    _autoScrollTimer = Timer.periodic(Duration(milliseconds: ms), (_) {
      if (!mounted || !_isContinuousMode || !_settings.autoScroll) return;
      if (!_itemScrollCtrl.isAttached) return;
      final next = (_currentPageNotifier.value + 1).clamp(0, _pages.length - 1);
      if (next == _currentPageNotifier.value) return;
      _restoreIndex = null;
      _itemScrollCtrl.scrollTo(
        index: next,
        duration: Duration(milliseconds: (ms * 0.85).round()),
        curve: Curves.linear,
      );
    });
  }

  Future<void> _initProgress() async {
    if (_currentChapter == null || _pages.isEmpty) return;
    if (!_didShowNavigationOverlay) {
      _didShowNavigationOverlay = true;
      if (mounted) setState(() => _showNavigationOverlay = true);
    }

    // A bookmark deep link outranks stored progress — restoring last-read too
    // would queue a second post-frame jump that lands afterwards and wins.
    // Fall through only when the bookmarked page isn't part of this chapter.
    final bookmarked = widget.pageNumber;
    if (bookmarked != null && _jumpToPageByNumber(bookmarked)) return;

    final ch = _currentChapter;
    if (ch == null || ch.lastPageRead <= 0) return;

    int targetIdx = ch.lastPageRead.clamp(0, _pages.length - 1);
    for (int i = 0; i < _pages.length; i++) {
      if (_pages[i].chapter?.id == ch.id &&
          _pages[i].index == ch.lastPageRead) {
        targetIdx = i;
        break;
      }
    }
    _restoreToFlatIndex(targetIdx);
  }

  /// Restores the opening position (saved page or bookmark). In continuous
  /// mode the list also opens at [flatIndex] and holds it until the user
  /// scrolls or the target strip decodes (see [_onWebtoonScroll]).
  void _restoreToFlatIndex(int flatIndex) {
    if (_isContinuousMode && _pages.isNotEmpty) {
      _restoreIndex = flatIndex.clamp(0, _pages.length - 1);
    }
    _jumpToFlatIndex(flatIndex, animate: false);
  }

  /// Jumps the active reader (paged or continuous) to [flatIndex].
  ///
  /// Book mode maps the flat page index onto a spread index for the
  /// [PageController]. Used for initial progress restore and for keeping
  /// position when the user switches reading mode.
  void _jumpToFlatIndex(int flatIndex, {bool animate = false}) {
    if (_pages.isEmpty) return;
    final clamped = flatIndex.clamp(0, _pages.length - 1);
    _currentPageNotifier.value = clamped;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_isContinuousMode) {
        if (_itemScrollCtrl.isAttached) {
          if (animate && _settings.animatePageTransition) {
            _itemScrollCtrl.scrollTo(
              index: clamped,
              duration: const Duration(milliseconds: 250),
              curve: Curves.easeOut,
            );
          } else {
            _itemScrollCtrl.jumpTo(index: clamped);
          }
        }
      } else if (_pageCtrl.hasClients) {
        final pageIndex = _isBookModeActive
            ? MangaImageViewPaged.spreadIndexForPage(_pages, clamped)
            : clamped;
        if (animate && _settings.animatePageTransition) {
          _pageCtrl.animateToPage(
            pageIndex,
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeOut,
          );
        } else {
          _pageCtrl.jumpToPage(pageIndex);
        }
      }
    });
  }

  void _schedulePageSave(int flatIndex) {
    _currentPageNotifier.value = flatIndex;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 500), _flushPageProgress);
  }

  void _flushPageProgress() {
    _saveTimer?.cancel();
    _saveTimer = null;
    _saveProgress();
  }

  void _startReadingTimer() {
    if (_readingTimer != null) return;
    _readingTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      _elapsedReadingSeconds += 30;
      unawaited(_stats.trackReading(widget.mangaId ?? 0, 30));
    });
  }

  void _stopReadingTimer() {
    _readingTimer?.cancel();
    _readingTimer = null;
    final remainder = _elapsedReadingSeconds % 30;
    if (remainder > 0) {
      unawaited(_stats.trackReading(widget.mangaId ?? 0, remainder));
    }
    _elapsedReadingSeconds = 0;
  }

  void _toggleToolbar() => _showToolbar.value = !_showToolbar.value;

  // ── Scroll listener (continuous modes — webtoon, long strip) ──

  /// Topmost visible item: smallest [ItemPosition.itemLeadingEdge] among
  /// items that intersect the viewport. [ItemPositionsListener] returns an
  /// unsorted iterable (layout visit order, primary+secondary lists), so
  /// `positions.first` is *not* reliably the top of the screen. Items fully
  /// scrolled off above have leadingEdge < 0 but trailingEdge <= 0 — those
  /// must not become the anchor.
  ItemPosition _topmostVisible(Iterable<ItemPosition> positions) {
    ItemPosition? best;
    for (final p in positions) {
      if (p.itemTrailingEdge <= 0 || p.itemLeadingEdge >= 1) continue;
      if (best == null || p.itemLeadingEdge < best.itemLeadingEdge) {
        best = p;
      }
    }
    return best ?? positions.first;
  }

  /// Bottom-most visible item: largest index among items that intersect
  /// the viewport. Used for the next-chapter preload trigger.
  int _bottomVisibleIndex(Iterable<ItemPosition> positions) {
    var best = -1;
    for (final p in positions) {
      if (p.itemTrailingEdge > 0 && p.itemLeadingEdge < 1 && p.index > best) {
        best = p.index;
      }
    }
    return best < 0 ? positions.first.index : best;
  }

  /// Called from [ReaderViewProps.onItemHeightChanged] when a webtoon
  /// item's layout height changes by [delta]. Content above the viewport
  /// growing by N px means the fixed scroll offset now points N px too
  /// early — add N back so the visible strips stay put under the finger.
  /// Coalesced into one offset adjustment per frame.
  void _onItemHeightChanged(int index, double delta) {
    if (delta == 0) return;
    // Only a strip above the viewport top can shift what is on screen. A strip
    // that starts on screen or below grows downward, off screen, so its height
    // must not be added to the scroll offset.
    //
    // Items are ordered, so anything with a smaller index than the first
    // visible strip is above the screen even when the listener has already
    // dropped it from its list. The first visible strip counts as above only
    // while its top edge is above the screen top. Positions come from the last
    // layout, so they can lag behind a fast fling: a stale answer here means a
    // missed correction (a small shift), never a wrong one (a skipped page).
    final positions = _itemPositionsListener.itemPositions.value;
    if (positions.isEmpty) return;
    var firstVisible = positions.first.index;
    ItemPosition? firstVisiblePosition;
    for (final p in positions) {
      if (p.index <= firstVisible) {
        firstVisible = p.index;
        firstVisiblePosition = p;
      }
    }
    if (index > firstVisible) return;
    if (index == firstVisible &&
        (firstVisiblePosition?.itemLeadingEdge ?? 0) >= 0) {
      return;
    }

    _pendingHeightDelta += delta;
    if (_heightDeltaScheduled) return;
    _heightDeltaScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _heightDeltaScheduled = false;
      final adj = _pendingHeightDelta;
      _pendingHeightDelta = 0;
      if (adj == 0 || !mounted) return;
      _scrollOffsetCtrl.animateScroll(
        offset: adj,
        duration: Duration.zero,
      );
    });
  }

  /// Listens for scroll position changes.
  ///
  /// When the user scrolls into a page belonging to a different chapter,
  /// saves progress for the outgoing chapter and swaps the chapter tracking.
  /// This is the same pattern as mangayomi's _readProgressListener().
  void _onWebtoonScroll() {
    final positions = _itemPositionsListener.itemPositions.value;
    if (positions.isEmpty) return;

    // Hold the restored position until the user takes over. First-layout
    // reports start at index 0 and strips above the target change height as
    // they decode, so tracking them here would save page 0 over the saved
    // page. [_onUserScroll] clears this; [_onContinuousPageImageLoaded]
    // re-anchors the list while it is set.
    if (_restoreIndex != null) return;

    final top = _topmostVisible(positions);

    final flatIndex = top.index;
    if (flatIndex >= _pages.length) return;
    if (flatIndex == _currentPageNotifier.value) return;

    final page = _pages[flatIndex];
    if (page.isTransitionPage) return;

    _currentPageNotifier.value = flatIndex;

    // Chapter boundary detection — same as mangayomi:
    // when the visible page's chapter differs from the tracked chapter,
    // flush progress for the old chapter and start tracking the new one.
    if (_currentChapter != null &&
        page.chapter != null &&
        page.chapter!.id != _currentChapter!.id) {
      _flushPageProgress();
      if (mounted) {
        setState(() {
          _currentChapter = page.chapter;
        });
      }
    }

    // ── Next-chapter preload trigger when near the end ──
    final distToEnd = _pages.length - 1 - _bottomVisibleIndex(positions);
    if (distToEnd <= _pagePreloadAmount && !_isLastPageTransition) {
      _triggerNextChapterPreload();
    }

    _schedulePageSave(flatIndex);
    _updateBookmarkState();
  }

  // ── Page change listener (paged modes — L2R, RTL) ──

  void _onPageChanged(int flatIndex) {
    if (flatIndex >= _pages.length) return;
    if (_settings.hapticFeedback) {
      HapticFeedback.selectionClick();
    }
    _currentPageNotifier.value = flatIndex;
    _restoreIndex = null;

    final page = _pages[flatIndex];

    // Chapter boundary detection for paged modes
    if (_currentChapter != null &&
        page.chapter != null &&
        page.chapter!.id != _currentChapter!.id) {
      _flushPageProgress();
      if (mounted) {
        setState(() {
          _currentChapter = page.chapter;
        });
      }
    }

    // ── Next-chapter preload trigger when near the end ──
    final distToEnd = _pages.length - 1 - flatIndex;
    if (distToEnd <= _pagePreloadAmount && !_isLastPageTransition) {
      _triggerNextChapterPreload();
    }

    _schedulePageSave(flatIndex);
    _updateBookmarkState();
  }

  /// The user dragged the list: the restored position is done, so track the
  /// visible page from here on.
  void _onUserScroll() {
    if (_restoreIndex != null) _restoreIndex = null;
  }

  /// Re-anchors a pending resume when a strip's image decodes. Strips above
  /// the target were measured from placeholder height, so the list offset
  /// can drift while they resolve. Mangayomi re-jumps to the saved page on
  /// each page load until the user scrolls.
  void _onContinuousPageImageLoaded(int flatIndex) {
    final target = _restoreIndex;
    if (target == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _restoreIndex != target) return;
      if (!_itemScrollCtrl.isAttached) return;
      _itemScrollCtrl.jumpTo(index: target);
    });
  }

  void _goToPage(int flatIndex) {
    if (_pages.isEmpty) return;
    // An explicit page jump (slider, next/prev chapter) ends a resume hold.
    _restoreIndex = null;
    if (_settings.hapticFeedback) {
      HapticFeedback.lightImpact();
    }
    final clamped = flatIndex.clamp(0, _pages.length - 1);
    final animate = _settings.animatePageTransition;
    if (_isContinuousMode) {
      if (_itemScrollCtrl.isAttached) {
        if (animate) {
          _itemScrollCtrl.scrollTo(
            index: clamped,
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeOut,
          );
        } else {
          _itemScrollCtrl.jumpTo(index: clamped);
        }
      }
    } else if (_pageCtrl.hasClients) {
      final pageIndex = _isBookModeActive
          ? MangaImageViewPaged.spreadIndexForPage(_pages, clamped)
          : clamped;
      if (animate) {
        _pageCtrl.animateToPage(
          pageIndex,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      } else {
        _pageCtrl.jumpToPage(pageIndex);
      }
    }
    _schedulePageSave(clamped);
  }

  /// Jumps to [chapterRelativePage] of the chapter being read (bookmark deep
  /// link). Returns false when that page isn't in the loaded chapter.
  ///
  /// Goes through [_jumpToFlatIndex] rather than [_goToPage] because this runs
  /// before the reader's first frame: the [PageController] and
  /// [ItemScrollController] have no clients yet, so an immediate jump is
  /// silently dropped and the reader stays on whatever page it opened at.
  bool _jumpToPageByNumber(int chapterRelativePage) {
    if (_pages.isEmpty) return false;
    final target = _pages.indexWhere((p) {
      if (p.isTransitionPage) return false;
      return p.chapter?.id == _currentChapter?.id &&
          p.mangaPage?.index == chapterRelativePage;
    });
    if (target < 0) return false;
    _restoreToFlatIndex(target);
    return true;
  }

  /// Saves the chapter-relative page index (not the flat list index),
  /// same as mangayomi's setPageIndex().
  Future<void> _saveProgress() async {
    if (_currentChapter == null || _repos == null) return;
    // Prefer prefs over ref — dispose may call this after the element is gone.
    if (await SecurityPrefs.isIncognito()) return;
    final flatIdx = _currentPageNotifier.value;
    if (flatIdx >= _pages.length) return;
    final page = _pages[flatIdx];
    final chapterRelativeIndex = page.index;
    final chapterId = (page.chapter ?? _currentChapter)!.id;
    await _repos!.manga.updateMangaChapterProgress(
      chapterId,
      chapterRelativeIndex,
    );

    final ch = page.chapter;
    if (ch != null) {
      final chPages = _pages
          .where((p) => p.chapter?.id == ch.id && !p.isTransitionPage)
          .length;
      if (chPages > 0 && chapterRelativeIndex >= chPages - 1) {
        await _repos!.manga.markMangaChapterRead(chapterId);
        final chNum = ch.chapterNumber;
        unawaited(() async {
          final outcome = await TrackChapterUseCase(_repos!).invoke(
            mangaId: ch.mangaId,
            chapterNumber: chNum,
            chapterName: ch.name,
          );
          if (outcome == null || !outcome.didAnything) return;
          if (!mounted) return;
          ref.read(latestTrackSyncProvider.notifier).setOutcome(outcome);
          final fail = outcome.failureToast;
          if (fail != null) {
            StashToast.show(
              context,
              message: fail,
              icon: Icons.error_outline,
            );
          }
        }());
        if (await DownloadPrefs.isDeleteAfterReadEnabled()) {
          final manga = await _repos!.manga.getMangaById(ch.mangaId);
          final mgr = _downloadManager;
          if (manga != null && mgr != null) {
            unawaited(
              ChapterAutoDelete(
                repos: _repos!,
                keiyoushi: _keiyoushi,
                downloadManager: mgr,
              ).deleteIfDownloaded(
                mangaId: ch.mangaId,
                chapterId: chapterId,
                sourceId: manga.sourceId,
                mangaUrl: manga.url,
                chapterUrl: ch.url,
              ),
            );
          }
        }
      }
    }

    // Notify history-aware screens that progress changed so they can
    // refresh in real time (the shell-tab screens don't reliably receive
    // RouteAware.didPopNext from this root-level reader route).
    if (mounted) {
      ref.read(libraryProvider.notifier).markStale();
      ref.read(historyRevisionProvider.notifier).bump();
      unawaited(
        ContinueWidgetService.updateFromRepos(ref.read(repositoriesProvider)),
      );
    }
  }

  // ── Ordered page prefetch ──

  /// Warms the disk cache for the pages around the current one, in reading
  /// order, before the list builds and starts every visible page at once.
  ///
  /// Three workers take pages from one ordered queue: forward from the
  /// current page, then a little back. Each page's bytes go through
  /// [CustomExtendedNetworkImageProvider.getNetworkImageData], which writes
  /// the same cache file the strip later reads. Without this, the cache
  /// window fires all requests in one frame and fast pages can finish first,
  /// so the pages the reader needs next are the slowest to arrive.
  ///
  /// Port of mangayomi's `_prefetchPagesInOrder` (reader_view.dart).
  Future<void> _prefetchPagesInOrder() async {
    final sessionId = ++_prefetchSessionId;
    final list = _pages;
    if (list.isEmpty) return;
    final startIdx = _currentPageNotifier.value.clamp(0, list.length - 1);
    final forwardLimit = (startIdx + _prefetchForward).clamp(
      0,
      list.length - 1,
    );
    final backwardLimit = (startIdx - _prefetchBackward).clamp(
      0,
      list.length - 1,
    );
    final queue = <int>[
      for (var i = startIdx; i <= forwardLimit; i++) i,
      for (var i = startIdx - 1; i >= backwardLimit; i--) i,
    ];

    Future<void> worker() async {
      while (queue.isNotEmpty) {
        if (sessionId != _prefetchSessionId || !_isLive(_loadSession)) {
          return;
        }
        final page = list[queue.removeAt(0)];
        if (page.isTransitionPage) continue;
        // Local pages need no download.
        final local = page.localPath;
        if (local != null && local.isNotEmpty) continue;
        if (!page.imageUrl.startsWith('http')) continue;
        final provider = page.networkImageProvider(
          showCloudFlareError: false,
          printError: false,
        );
        if (provider == null) continue;
        try {
          await provider.getNetworkImageData();
        } catch (_) {
          // Best effort: a failed warm-up must not disturb the reader.
        }
      }
    }

    await Future.wait([worker(), worker(), worker()]);
  }

  // ── Seamless next-chapter preloading ──

  /// Proactively starts loading the next chapter at reader init.
  void _proactivePreload() {
    _triggerNextChapterPreload();
  }

  /// Fires off next-chapter page fetching if not already in progress.
  Future<void> _triggerNextChapterPreload() async {
    if (_leftReader || _isNextChapterPreloading || _isLastPageTransition) {
      return;
    }
    if (_currentChapter == null) return;

    final session = _loadSession;
    _isNextChapterPreloading = true;
    try {
      if (!_isLive(session)) {
        _isNextChapterPreloading = false;
        return;
      }
      final nextChapter = _findNextChapter(_currentChapter!);
      if (nextChapter == null) {
        // No next chapter — add the end-of-manga transition
        _isNextChapterPreloading = false;
        if (_isLive(session)) _addLastPageTransition(_currentChapter!);
        return;
      }
      if (isChapterLoaded(nextChapter)) {
        _isNextChapterPreloading = false;
        return;
      }
      final nextPages =
          await _pagesForChapter(nextChapter, session: session);
      if (!_isLive(session)) {
        _isNextChapterPreloading = false;
        return;
      }

      if (nextPages.isEmpty) {
        _isNextChapterPreloading = false;
        return;
      }

      // Use mixin to preload with memory management. Page-stack rebuild
      // comes from onPagesUpdated → _pageCount; no full-reader setState
      // and no per-page controllers to grow.
      await preloadNextChapter(nextPages, _currentChapter!);
      if (!_isLive(session)) {
        _isNextChapterPreloading = false;
        return;
      }
      // Warm the pages that are now within reach after the chapter grew.
      _prefetchPagesInOrder(); // intentionally not awaited
      _isNextChapterPreloading = false;
    } catch (_) {
      _isNextChapterPreloading = false;
    }
  }

  void _addLastPageTransition(MangaChapter chap) {
    if (_isLastPageTransition) return;
    if (!mounted || pageCount == 0) return;
    if (_pages.last.isLastChapter) return;

    final added = addLastChapterTransition(chap);
    if (added && mounted) {
      // onPagesUpdated already bumped _pageCount for the inserted page.
      _isLastPageTransition = true;
    }
  }

  // ── Chapter navigation ──

  void _navigateToNextChapter() {
    if (widget.mangaId == null || _currentChapter == null) return;

    // If next chapter is preloaded in the flat list, jump to the first
    // page after the transition separator
    for (int i = 0; i < _pages.length; i++) {
      if (_pages[i].isTransitionPage &&
          _pages[i].chapter?.id == _currentChapter!.id) {
        // Jump to the page right after this transition
        if (i + 1 < _pages.length) {
          _goToPage(i + 1);
          return;
        }
      }
    }

    // Fallback: navigate with pushReplacement
    final next = _findNextChapter(_currentChapter!);
    if (next == null) return;
    _saveProgress().then((_) {
      if (mounted) _reloadWithChapter(next);
    });
  }

  void _navigateToPrevChapter() {
    if (widget.mangaId == null || _currentChapter == null) return;
    final prev = _findPrevChapter(_currentChapter!);
    if (prev == null) return;
    _saveProgress().then((_) {
      if (mounted) _reloadWithChapter(prev);
    });
  }

  void _reloadWithChapter(MangaChapter chapter) {
    _saveProgress().then((_) {
      if (!mounted) return;
      context.pushReplacementNamed(
        Routes.mangaReader,
        extra: (
          mangaId: widget.mangaId,
          sourceId: widget.sourceId,
          mangaUrl: widget.mangaUrl,
          chapterUrl: chapter.url,
          chapterName: chapter.name,
          // A bookmark's page number belongs to the chapter it was made in.
          // Carrying it into a different chapter would drop the reader at that
          // page instead of the new chapter's own last-read position.
          pageNumber: null,
        ),
      );
    });
  }

  Future<void> _updateBookmarkState({bool force = false}) async {
    if (widget.mangaId == null) return;
    if (_pages.isEmpty) return;
    final flatIndex = _currentPageNotifier.value;
    if (flatIndex >= _pages.length) return;
    final page = _pages[flatIndex];
    final chapter = page.chapter;
    if (chapter == null) return;

    final pageNumber = page.mangaPage?.index ?? 0;
    if (!force &&
        _bookmarkChapterId == chapter.id &&
        _bookmarkPageNumber == pageNumber) {
      return;
    }
    _bookmarkChapterId = chapter.id;
    _bookmarkPageNumber = pageNumber;

    final bookmarked = await ref
        .read(bookmarksProvider.notifier)
        .isBookmarked(widget.mangaId!, chapter.id, pageNumber);

    // Discard stale responses if the user scrolled on while we queried.
    if (!mounted) return;
    if (_currentPageNotifier.value != flatIndex) return;
    _isBookmarked.value = bookmarked;
  }

  Future<void> _toggleBookmark() async {
    if (widget.mangaId == null) return;
    if (_pages.isEmpty) return;
    final flatIndex = _currentPageNotifier.value;
    if (flatIndex >= _pages.length) return;
    final page = _pages[flatIndex];
    final chapter = page.chapter;
    if (chapter == null) return;

    final pageNumber = page.mangaPage?.index ?? 0;
    await ref
        .read(bookmarksProvider.notifier)
        .toggleBookmark(
          bookId: widget.mangaId!,
          chapterId: chapter.id,
          pageNumber: pageNumber,
        );

    await _updateBookmarkState(force: true);
  }

  void _showChapterList() {
    if (widget.mangaId == null) return;
    showDialog<MangaChapter>(
      context: context,
      builder: (ctx) => ChapterListDialog(
        mangaId: widget.mangaId!,
        sourceId: widget.sourceId,
        mangaUrl: widget.mangaUrl,
        currentChapterUrl: widget.chapterUrl,
      ),
    ).then((result) {
      if (result != null && mounted) {
        _reloadWithChapter(result);
      }
    });
  }

  /// Download the current chapter, or the next few, without leaving the page.
  /// The queue keeps running while the reader is open and when the app is
  /// minimized. If the app is killed the queue resumes on the next start.
  bool get _canDownloadChapters =>
      widget.mangaId != null && !LocalCbzSource.isLocal(widget.sourceId);

  Future<void> _showDownloadSheet() async {
    final mangaId = widget.mangaId;
    final current = _getCurrentChapter();
    if (mangaId == null || current == null) return;
    final ordered = _readingOrderChapters;
    final idx = ordered.indexWhere((c) => c.url == current.url);
    final ahead = idx < 0 ? <MangaChapter>[current] : ordered.sublist(idx);
    final manager = ref.read(downloadManagerProvider.notifier).manager;

    // Downloaded chapters and chapters already in the queue need no work.
    bool needsWork(MangaChapter c) =>
        !c.isDownloaded &&
        manager.getQueuedOrNull('${widget.sourceId}|${c.url}') == null;

    int pendingUpTo(int count) =>
        ahead.take(count).where(needsWork).length;

    final count = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: const Color(0xFF1A1A1A),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 10),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: const Color(0xFF3A3A42),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 16, 20, 4),
                child: Row(
                  children: [
                    Icon(
                      Icons.download_rounded,
                      size: 20,
                      color: Color(0xFFEFEFF0),
                    ),
                    SizedBox(width: 10),
                    Text(
                      'Download chapters',
                      style: TextStyle(
                        color: Color(0xFFEFEFF0),
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(50, 0, 20, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'Runs in the background while you read.',
                    style: TextStyle(fontSize: 12, color: Color(0xFFC7C6CA)),
                  ),
                ),
              ),
              _DownloadOption(
                label: 'This chapter',
                pending: pendingUpTo(1),
                onTap: () => Navigator.pop(ctx, 1),
              ),
              _DownloadOption(
                label: 'Next 3 chapters',
                pending: pendingUpTo(4),
                onTap: () => Navigator.pop(ctx, 4),
              ),
              _DownloadOption(
                label: 'Next 5 chapters',
                pending: pendingUpTo(6),
                onTap: () => Navigator.pop(ctx, 6),
              ),
              _DownloadOption(
                label: 'Next 10 chapters',
                pending: pendingUpTo(11),
                onTap: () => Navigator.pop(ctx, 11),
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
    if (count == null || !mounted) return;

    final targets = ahead.take(count).where(needsWork).toList();
    if (targets.isEmpty) {
      StashToast.show(
        context,
        message: 'Already downloaded',
        icon: Icons.check,
      );
      return;
    }

    final title = _mangaTitle.trim().isNotEmpty
        ? _mangaTitle.trim()
        : current.name;
    await ref.read(downloadManagerProvider.notifier).downloadChapters(
      sourceId: widget.sourceId,
      mangaUrl: widget.mangaUrl,
      mangaTitle: title,
      chapters: [
        for (final c in targets)
          {
            'url': c.url,
            'name': c.name,
            'id': c.id,
            'chapter_number': c.chapterNumber,
            if ((c.memo ?? '').isNotEmpty) 'memo': c.memo,
          },
      ],
      mangaId: mangaId,
      mangaMemo: _mangaMemo.isEmpty ? null : _mangaMemo,
    );
    if (!mounted) return;
    StashToast.show(
      context,
      message: 'Queued ${targets.length} '
          'chapter${targets.length == 1 ? '' : 's'}',
      icon: Icons.download_rounded,
      actionLabel: 'Queue',
      onAction: () => context.pushNamed(Routes.downloadQueue),
    );
  }

  void _showSettings() {
    _showNavigationOverlay = false;
    StashSheet.show(
      context,
      title: 'Reader',
      subtitle: 'Reading and display options.',
      initialChildSize: 0.65,
      maxChildSize: 0.9,
      child: ReaderSettingsSheet(
        settings: _settings,
        seriesReadingModeSaved: _seriesReadingModeSaved,
        onChanged: (s) {
          final oldMode = _settings.readingMode;
          final oldBook = _settings.bookMode;
          final oldRotation = _settings.rotationMode;
          final oldKeepOn = _settings.keepScreenOn;
          final oldAuto = _settings.autoScroll;
          final oldSpeed = _settings.autoScrollSpeed;
          // Preserve the live page before the view swaps (webtoon ↔ paged
          // or book-mode toggle) so we can restore it after rebuild.
          final livePage = _currentPageNotifier.value;
          setState(() => _settings = s);
          _saveSettings();
          _applySystemUI();
          if (oldKeepOn != s.keepScreenOn) {
            _applyWakelock();
          }
          if (oldBook != s.bookMode || oldRotation != s.rotationMode) {
            _applyOrientation();
          }
          if (oldMode != s.readingMode || oldBook != s.bookMode) {
            _flushPageProgress();
            if (_isContinuousMode) {
              _restoreToFlatIndex(livePage);
            } else {
              _restoreIndex = null;
              _jumpToFlatIndex(livePage, animate: false);
            }
          }
          if (oldMode != s.readingMode) {
            unawaited(_persistSeriesReadingMode(s.readingMode));
          }
          if (oldAuto != s.autoScroll ||
              oldSpeed != s.autoScrollSpeed ||
              oldMode != s.readingMode) {
            _syncAutoScroll();
          }
        },
      ),
    );
  }

  void _toggleCropBorders() {
    // Replace the settings object instead of mutating it. The views compare
    // old and new settings to detect a crop change; with a mutation both sides
    // point at the same object, the change looks like no change, and nothing
    // re-renders.
    setState(
      () => _settings = _settings.copyWith(
        cropBorders: !_settings.cropBorders,
      ),
    );
    _saveSettings();
  }

  // ── Page actions ──

  final Map<int, int> _pageRetryTokens = {};

  void _retryPage(int index) {
    if (index < 0 || index >= _pages.length) return;
    final page = _pages[index];
    page.resolvedFilePath = null;
    final provider = page.networkImageProvider(showCloudFlareError: false);
    if (page.imageUrl.startsWith('http') && provider != null) {
      PaintingBinding.instance.imageCache.clearLiveImages();
      unawaited(provider.evict());
    }
    setState(() {
      _pageRetryTokens[index] = (_pageRetryTokens[index] ?? 0) + 1;
    });
  }

  Future<Uint8List?> _bytesForPage(int index) async {
    if (index < 0 || index >= _pages.length) return null;
    final page = _pages[index];
    final local = page.localPath ?? page.resolvedFilePath;
    if (local != null && local.isNotEmpty) {
      final file = File(local);
      if (await file.exists()) return file.readAsBytes();
    }
    if (page.imageUrl.isEmpty) return null;
    // Local absolute paths may be stored in imageUrl for downloaded pages.
    if (!page.imageUrl.startsWith('http')) {
      final file = File(_normalizeLocalPath(page.imageUrl));
      if (await file.exists()) return file.readAsBytes();
    }
    final uri = Uri.parse(page.imageUrl);
    final req = http.Request('GET', uri);
    page.headers?.forEach((k, v) => req.headers[k] = v);
    final streamed = await req.send();
    if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
      throw Exception('HTTP ${streamed.statusCode}');
    }
    return streamed.stream.toBytes();
  }

  String _galleryFileName(int index) {
    // Name the file after the page's own chapter: a long press in a strip can
    // land on a preloaded chapter that is not the tracked one.
    final chapter =
        (index >= 0 && index < _pages.length
            ? _pages[index].chapter?.name
            : null) ??
        _currentChapter?.name ??
        widget.chapterName;
    final manga = widget.mangaUrl.split('/').lastWhere(
      (s) => s.isNotEmpty,
      orElse: () => 'manga',
    );
    final safeManga = manga.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final safeChapter = chapter.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    return '$safeManga - $safeChapter - ${index + 1}.jpg';
  }

  Future<void> _saveCurrentPage(int index) async {
    try {
      final bytes = await _bytesForPage(index);
      if (bytes == null || bytes.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Nothing to save')),
          );
        }
        return;
      }
      final name = _galleryFileName(index);
      final uri = await MediaExportService().saveToGallery(
        bytes: bytes,
        displayName: name,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              uri != null && uri.startsWith('content:')
                  ? 'Saved to Pictures/Koma'
                  : 'Saved to gallery',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Save failed: $e')));
      }
    }
  }

  Future<void> _shareCurrentPage(int index) async {
    try {
      final bytes = await _bytesForPage(index);
      if (bytes == null || bytes.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Nothing to share')),
          );
        }
        return;
      }
      await MediaExportService().shareImage(
        bytes: bytes,
        displayName: _galleryFileName(index),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Share failed: $e')));
      }
    }
  }

  void _copyPage(int index) {
    if (index < 0 || index >= _pages.length) return;
    final page = _pages[index];
    final text = page.imageUrl.isNotEmpty
        ? page.imageUrl
        : (page.localPath ?? '');
    if (text.isEmpty) return;
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Copied')));
  }

  /// Opens the page actions for the page that was actually pressed.
  ///
  /// Strip modes used to act on the page indicator's index, which is the
  /// topmost visible strip — often one or two strips above the finger, so the
  /// saved or shared image was the one above the pressed section.
  void _showLongPressMenu(int index) {
    if (!_settings.showActionsOnLongTap) return;
    if (index < 0 || index >= _pages.length) return;
    final page = _pages[index];
    ImageActionsDialog.show(
      context,
      imageUrl: page.imageUrl,
      localPath: page.localPath,
      onSave: () => _saveCurrentPage(index),
      onShare: () => _shareCurrentPage(index),
      onCopyUrl: () => _copyPage(index),
    );
  }

  // ── Build ──

  ReaderViewProps _viewProps() => ReaderViewProps(
    pages: _pages,
    settings: _settings,
    currentPage: _currentPageNotifier,
    onPageChanged: _onPageChanged,
    onGoToPage: _goToPage,
    onToggleToolbar: _toggleToolbar,
    onLongPressAt: _showLongPressMenu,
    onRetryPage: _retryPage,
    pageRetryTokens: Map<int, int>.from(_pageRetryTokens),
    onItemHeightChanged: _onItemHeightChanged,
    initialScrollIndex: _restoreIndex,
    onUserScroll: _onUserScroll,
    onPageImageLoaded: _onContinuousPageImageLoaded,
  );

  @override
  Widget build(BuildContext context) {
    final theme = ref.watch(themeProvider);
    final sepia = theme.sepiaMode;
    final sepiaOnPanels = sepia && _settings.sepiaPanels;
    final readerBg = sepiaOnPanels ? AppColors.sepiaBg : Colors.black;

    if (_loading) {
      return Scaffold(
        backgroundColor: readerBg,
        body: Center(
          child: CircularProgressIndicator(
            color: sepia ? AppColors.sepiaAccent : Colors.white,
          ),
        ),
      );
    }

    if (_error != null) {
      return Scaffold(
        backgroundColor: readerBg,
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _error!,
                  style: TextStyle(
                    color: sepia ? AppColors.sepiaAccent : Colors.redAccent,
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: () {
                    setState(() {
                      _error = null;
                      _loading = true;
                    });
                    _load();
                  },
                  icon: const Icon(Icons.refresh),
                  label: const Text('Retry'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final isRtl = _settings.readingMode == ReadingMode.rightToLeft;
    final isWebtoon = _settings.readingMode == ReadingMode.webtoon;
    final isContinuous =
        isWebtoon ||
        _settings.readingMode == ReadingMode.longStrip ||
        _settings.readingMode == ReadingMode.longStripWithGaps;
    final axis = isContinuous ? Axis.vertical : Axis.horizontal;
    final reverse = isRtl;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _saveProgress().then((_) {
          if (context.mounted) Navigator.of(context).pop();
        });
      },
      child: Scaffold(
        backgroundColor: readerBg,
        body: Builder(
          builder: (context) {
            final props = _viewProps();
            return Stack(
              children: [
                // Page stack rebuilds on _pageCount (chapter preload) without
                // a full-reader setState; other chrome rebuilds stay on their
                // own listenables.
                ValueListenableBuilder<int>(
                  valueListenable: _pageCount,
                  builder: (_, _, _) {
                    final pageProps = _viewProps();
                    return RepaintBoundary(
                      child: ColorFilterWidget(
                        brightness: _settings.brightness,
                        contrast: _settings.contrast,
                        saturation: _settings.saturation,
                        invertColors: _settings.invertColors,
                        tint: _settings.tintColor,
                        tintOpacity: _settings.tintOpacity,
                        paperMultiply: sepiaOnPanels ? AppColors.sepiaBg : null,
                        child: isContinuous
                            ? MangaImageViewWebtoon(
                                props: pageProps,
                                itemScrollController: _itemScrollCtrl,
                                itemPositionsListener: _itemPositionsListener,
                                scrollOffsetController: _scrollOffsetCtrl,
                              )
                            : MangaImageViewPaged(
                                props: pageProps,
                                pageController: _pageCtrl,
                                axis: axis,
                                reverse: reverse,
                                bookMode: _isBookModeActive,
                              ),
                      ),
                    );
                  },
                ),

                if (_showNavigationOverlay)
                  NavigationOverlay(
                    onDismiss: () =>
                        setState(() => _showNavigationOverlay = false),
                    navigationLayout: 0,
                  ),

                // Must be Positioned.fill: the chrome Stack's children are all
                // positioned, so without this the overlay collapses to 0×0 and
                // eats no hits (taps/long-press appear dead).
                Positioned.fill(
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _showToolbar,
                    builder: (_, showToolbar, _) => Stack(
                      children: [
                        if (showToolbar)
                          Positioned.fill(
                            child: GestureDetector(
                              onTap: _toggleToolbar,
                              behavior: HitTestBehavior.translucent,
                              child: const SizedBox.expand(),
                            ),
                          )
                        else if (!_showNavigationOverlay)
                          Positioned.fill(
                            // Continuous: no full-screen absorb — page widgets
                            // own center taps (toolbar + Reload). Paged: L/R
                            // strips only; center passes through to the page.
                            child: isContinuous
                                ? const SizedBox.shrink()
                                : ReaderTapZones(props: props),
                          ),
                        ValueListenableBuilder<bool>(
                          valueListenable: _isBookmarked,
                          builder: (_, bookmarked, _) => ReaderAppBar(
                            chapterName:
                                _currentChapter?.name ?? widget.chapterName,
                            isBookmarked: bookmarked,
                            isVisible: showToolbar,
                            onClose: () {
                              _saveProgress().then((_) {
                                if (context.mounted) {
                                  Navigator.of(context).pop();
                                }
                              });
                            },
                            onBookmarkToggle: _toggleBookmark,
                            onChapterList: _showChapterList,
                          ),
                        ),
                        ValueListenableBuilder<int>(
                          valueListenable: _pageCount,
                          builder: (_, totalPages, _) => ReaderBottomBar(
                            pageListenable: _currentPageNotifier,
                            totalPages: totalPages,
                            showNavigator: _settings.showPageNavigator,
                            onPageChanged: _goToPage,
                            onSettings: _showSettings,
                            // Crop fits a page to the screen. Strip modes
                            // have no page box to fill, so they hide it.
                            onCropToggle: isContinuous
                                ? null
                                : _toggleCropBorders,
                            cropActive: _settings.cropBorders,
                            onDownload: _canDownloadChapters
                                ? _showDownloadSheet
                                : null,
                            onPreviousChapter: _navigateToPrevChapter,
                            onNextChapter: _navigateToNextChapter,
                            isVisible: showToolbar,
                          ),
                        ),
                        ValueListenableBuilder<int>(
                          valueListenable: _pageCount,
                          builder: (_, totalPages, _) => PageIndicator(
                            pageListenable: _currentPageNotifier,
                            totalPages: totalPages,
                            isVisible: showToolbar,
                            showPageNumbers: _settings.showPageNumber,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// One row in the reader's download sheet.
class _DownloadOption extends StatelessWidget {
  final String label;
  final int pending;
  final VoidCallback onTap;

  const _DownloadOption({
    required this.label,
    required this.pending,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = pending > 0;
    return InkWell(
      onTap: enabled ? onTap : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 14,
                  color: enabled
                      ? const Color(0xFFEFEFF0)
                      : const Color(0xFFC7C6CA).withValues(alpha: 0.5),
                ),
              ),
            ),
            Text(
              enabled ? '$pending to go' : 'Downloaded',
              style: TextStyle(
                fontSize: 12,
                color: enabled
                    ? const Color(0xFFC7C6CA)
                    : const Color(0xFFC7C6CA).withValues(alpha: 0.5),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
