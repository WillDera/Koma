import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/models/highlight.dart';
import '../../core/models/manga_chapter.dart';
import '../../core/providers.dart';
import '../../core/services/novel_html_content_service.dart';
import '../../core/services/security_prefs.dart';
import '../../core/services/trackers/track_chapter_use_case.dart';
import '../../core/services/trackers/track_sync_feedback.dart';
import '../../core/utils/share_quote.dart';
import '../../core/utils/text_extractor.dart';
import '../../features/reader/chapter_finish.dart';
import '../../features/reader/pagination/highlight_range.dart';
import '../../features/reader/text_progress_pill_prefs.dart';
import '../../features/reader/tts_provider.dart';
import '../../router/router.dart';
import '../../theme/app_icons.dart';
import '../../theme/app_theme.dart';
import '../../theme/theme_provider.dart';
import '../../theme/tokens/app_colors.dart';
import '../../theme/tokens/app_type.dart';
import '../../widgets/bionic_text.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/reader_bottom_bar.dart';
import '../../widgets/reader_settings_sheet.dart';
import '../../widgets/reader_top_bar.dart';
import '../../widgets/reading_progress_pill.dart';
import '../../widgets/text_selection_toolbar.dart';
import '../../widgets/toast.dart';
import '../../widgets/tts_controls.dart';
import '../../widgets/tts_controls_overlay.dart';

/// HTML novel chapter reader — vertical scroll, manga progress, ebook-like tools.
class NovelReaderScreen extends ConsumerStatefulWidget {
  final int? mangaId;
  final String sourceId;
  final String mangaUrl;
  final String mangaName;
  final String chapterUrl;
  final String chapterName;
  final int? seekStartOffset;
  final int? seekEndOffset;

  const NovelReaderScreen({
    super.key,
    this.mangaId,
    required this.sourceId,
    required this.mangaUrl,
    required this.mangaName,
    required this.chapterUrl,
    required this.chapterName,
    this.seekStartOffset,
    this.seekEndOffset,
  });

  @override
  ConsumerState<NovelReaderScreen> createState() => _NovelReaderScreenState();
}

class _NovelReaderScreenState extends ConsumerState<NovelReaderScreen>
    with SingleTickerProviderStateMixin {
  static const _tapSlop = 18.0;
  static const _autoHideDelay = Duration(seconds: 3);

  String? _html;
  String? _plainText;
  String? _error;
  bool _loading = true;
  bool _chromeVisible = true;
  final _scroll = ScrollController();
  int? _chapterDbId;
  double _pendingScroll = 0;
  int? _pendingCharOffset;
  bool _didRestore = false;
  Timer? _scrollSaveTimer;
  Timer? _uiHideTimer;
  double _liveProgress = 0;
  int _activityTick = 0;
  int _lastActivityMs = 0;
  double _lastScrollOffset = 0;
  Offset? _pointerDown;
  List<MangaChapter> _chapters = const [];
  List<Highlight> _highlights = const [];
  String? _selectedText;
  int? _selStart;
  late final TtsProvider _tts = TtsProvider();
  bool _finishEligible = false;
  bool _finishShowing = false;
  String? _finishKey;

  /// Snippet-arrival flash range into the chapter plain text.
  int _flashStart = 0;
  int _flashEnd = 0;
  late final AnimationController _flashCtrl;

  @override
  void initState() {
    super.initState();
    final openedMangaId = widget.mangaId;
    if (openedMangaId != null) {
      ref.read(libraryProvider.notifier).noteOpened('m:$openedMangaId');
    }
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _flashCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1500),
    );
    _flashCtrl.addStatusListener((status) {
      if (status == AnimationStatus.completed && mounted) {
        setState(() {
          _flashStart = 0;
          _flashEnd = 0;
        });
      }
    });
    _scroll.addListener(_onScrollTick);
    _tts.addListener(_onTtsChanged);
    unawaited(_tts.loadPrefs());
    _load();
  }

  void _onTtsChanged() {
    if (mounted) setState(() {});
    if (_tts.isActive) {
      _cancelUiHideTimer();
      _setChromeVisible(true);
    } else {
      _resetUiHideTimer();
    }
  }

  @override
  void dispose() {
    _scrollSaveTimer?.cancel();
    _uiHideTimer?.cancel();
    final finishKey = _finishKey;
    if (finishKey != null) unawaited(ChapterReadingClock.instance.flush(finishKey));
    unawaited(_flushScroll());
    _scroll.removeListener(_onScrollTick);
    _scroll.dispose();
    _flashCtrl.dispose();
    _tts.removeListener(_onTtsChanged);
    _tts.dispose();
    super.dispose();
  }

  void _cancelUiHideTimer() {
    _uiHideTimer?.cancel();
    _uiHideTimer = null;
  }

  void _setChromeVisible(bool visible) {
    if (_chromeVisible == visible) {
      _applySystemUiMode();
      return;
    }
    setState(() => _chromeVisible = visible);
    _applySystemUiMode();
  }

  void _resetUiHideTimer() {
    _cancelUiHideTimer();
    if (!_chromeVisible) {
      _setChromeVisible(true);
    } else {
      _applySystemUiMode();
    }
    final hasSelection =
        _selectedText != null && _selectedText!.trim().isNotEmpty;
    if (ref.read(themeProvider).immersiveAutoHide &&
        !hasSelection &&
        !_tts.isActive) {
      _uiHideTimer = Timer(_autoHideDelay, () {
        if (!mounted || _tts.isActive) return;
        final stillSelecting =
            _selectedText != null && _selectedText!.trim().isNotEmpty;
        if (!stillSelecting) _setChromeVisible(false);
      });
    }
  }

  void _applySystemUiMode() {
    if (!mounted) return;
    final hasSelection =
        _selectedText != null && _selectedText!.trim().isNotEmpty;
    final showSystemUi = _chromeVisible || hasSelection || _tts.isActive;
    SystemChrome.setEnabledSystemUIMode(
      showSystemUi ? SystemUiMode.edgeToEdge : SystemUiMode.immersiveSticky,
    );
  }

  void _onScrollTick() {
    if (!_scroll.hasClients) return;
    final pixels = _scroll.position.pixels;
    final progress = readingProgressFromScroll(_scroll.position);
    final progressChanged = (progress - _liveProgress).abs() > 0.005;
    if (progressChanged) _liveProgress = progress;

    // Progress pill: pulse only on scroll activity.
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastActivityMs > 80) {
      _lastActivityMs = now;
      _activityTick++;
      if (mounted) setState(() {});
    } else if (progressChanged && mounted) {
      setState(() {});
    }

    // Hide chrome while scrolling down (same as ebook).
    final diff = pixels - _lastScrollOffset;
    if (diff > 8 && pixels > 80 && _chromeVisible) {
      _cancelUiHideTimer();
      _setChromeVisible(false);
    }
    _lastScrollOffset = pixels;

    _scheduleScrollSave();
    final max = _scroll.position.maxScrollExtent;
    if (_didRestore && (max <= 8 || pixels >= max - 120)) {
      unawaited(_markReadAndSync());
      unawaited(_maybeCelebrateChapter());
    }
  }

  Future<void> _maybeCelebrateChapter() async {
    final key = _finishKey;
    if (key == null || !_finishEligible || _finishShowing) return;
    _finishEligible = false;
    _finishShowing = true;
    final show = await ChapterFinish.consume(key);
    if (!show || !mounted) {
      _finishShowing = false;
      return;
    }
    if (!ref.read(themeProvider).chapterCelebration) {
      _finishShowing = false;
      return;
    }
    final seconds = await ChapterReadingClock.instance.total(key);
    if (!mounted) {
      _finishShowing = false;
      return;
    }
    final number = _chapterIndex < 0 ? 1 : _chapterIndex + 1;
    await showChapterFinishCelebration(
      context,
      chapterNumber: number,
      readingSeconds: seconds,
    );
    if (mounted) _finishShowing = false;
  }

  void _scheduleScrollSave() {
    _scrollSaveTimer?.cancel();
    _scrollSaveTimer = Timer(const Duration(milliseconds: 1500), () {
      unawaited(_flushScroll());
    });
  }

  Future<void> _flushScroll() async {
    final chapterId = _chapterDbId;
    if (chapterId == null) return;
    if (await SecurityPrefs.isIncognito()) return;
    if (!_scroll.hasClients) return;
    final pixels = _scroll.position.pixels;
    final text = _plainText ?? '';
    int? charOff;
    if (text.isNotEmpty && _scroll.position.maxScrollExtent > 0) {
      final frac = (pixels / _scroll.position.maxScrollExtent).clamp(0.0, 1.0);
      charOff = (frac * text.length).round().clamp(0, text.length);
    }
    await ref.read(repositoriesProvider).manga.updateMangaChapterScrollPosition(
      chapterId,
      pixels,
      readingCharOffset: charOff,
    );
  }

  void _onPointerDown(PointerDownEvent event) {
    _pointerDown = event.position;
  }

  void _onPointerMove(PointerMoveEvent event) {
    final start = _pointerDown;
    if (start != null && (event.position - start).distance > _tapSlop) {
      _pointerDown = null;
    }
  }

  void _onPointerUp(PointerUpEvent event) {
    if (_pointerDown == null) return;
    _pointerDown = null;
    _onReaderTap();
  }

  void _onPointerCancel(PointerCancelEvent event) {
    _pointerDown = null;
  }

  void _onReaderTap() {
    if (!mounted) return;
    final hasSelection =
        _selectedText != null && _selectedText!.trim().isNotEmpty;
    if (hasSelection) {
      setState(() {
        _selectedText = null;
        _selStart = null;
      });
      return;
    }
    final next = !_chromeVisible;
    _setChromeVisible(next);
    if (next) {
      _resetUiHideTimer();
    } else {
      _cancelUiHideTimer();
    }
  }

  Future<void> _copySelection(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    StashToast.show(context, message: 'Copied to clipboard', icon: Icons.check);
  }

  Future<void> _shareSelection(String text) async {
    await SharePlus.instance.share(
      ShareParams(text: formatShareQuote(text, widget.mangaName)),
    );
  }

  /// Peak flash opacity during the snippet-arrival animation (0→peak→0).
  double get _flashAlpha {
    if (_flashEnd <= _flashStart) return 0;
    return _flashAlphaForValue(_flashCtrl.value);
  }

  double _flashAlphaForValue(double t) {
    if (_flashEnd <= _flashStart) return 0;
    if (t < 0.2) return (t / 0.2) * 0.55;
    if (t < 0.5) return 0.55;
    return ((1.0 - (t - 0.5) / 0.5).clamp(0.0, 1.0)) * 0.55;
  }

  /// Flashes the snippet range so the reader sees where the quote sits.
  /// Mirrors the ebook reader's arrival animation.
  void _armSnippetFlash() {
    final start = widget.seekStartOffset;
    final end = widget.seekEndOffset;
    if (start == null || end == null || end <= start) return;
    setState(() {
      _flashStart = start;
      _flashEnd = end;
    });
    _flashCtrl.forward(from: 0);
  }

  double _horizontalPadding(double pageWidth) {
    final screenWidth = MediaQuery.sizeOf(context).width;
    final leftover = (screenWidth - pageWidth) / 2;
    return leftover < 20 ? 20 : leftover;
  }

  EdgeInsets _readingPadding(ThemeState theme) {
    final mq = MediaQuery.of(context);
    final h = _horizontalPadding(theme.pageWidth);
    final top = mq.viewPadding.top + ReaderTopBar.bodyHeight;
    final bottom = mq.viewPadding.bottom + ReaderBottomBar.bodyHeight;
    final v = math.max(top, bottom);
    return EdgeInsets.fromLTRB(h, v, h, v);
  }

  Future<void> _load({bool forceNetwork = false}) async {
    setState(() {
      _loading = true;
      _error = null;
      _didRestore = false;
    });
    try {
      final repos = ref.read(repositoriesProvider);
      final dispatch = ref.read(extensionServiceProvider);
      final mangaId = widget.mangaId ?? 0;
      if (widget.mangaId != null) {
        final existing = await repos.manga.getMangaChapterByUrl(
          widget.mangaId!,
          widget.chapterUrl,
        );
        _chapterDbId = existing?.id;
        _pendingScroll = existing?.scrollPosition ?? 0;
        _pendingCharOffset = existing?.readingCharOffset;
        if (existing != null && !await SecurityPrefs.isIncognito()) {
          await repos.manga.markMangaChapterOpened(existing.id);
          _finishKey = ChapterFinish.novelKey(existing.id);
          await ChapterReadingClock.instance.switchTo(_finishKey!);
          _finishEligible = await ChapterFinish.prepare(
            key: _finishKey!,
            alreadyMarkedRead: existing.isRead,
          );
        }
        _chapters = await repos.manga.getMangaChapters(widget.mangaId!);
        if (_chapterDbId != null) {
          _highlights = await repos.books.getHighlightsForMangaChapter(
            _chapterDbId!,
          );
        }
      }
      final html = await NovelHtmlContentService(
        repos: repos,
        dispatch: dispatch,
      ).load(
        sourceId: widget.sourceId,
        mangaId: mangaId,
        mangaName: widget.mangaName,
        chapterUrl: widget.chapterUrl,
        forceNetwork: forceNetwork,
      );
      if (!mounted) return;
      final chapterKey = _chapterDbId ?? widget.chapterUrl.hashCode;
      final plain = TextExtractor.extractCached(chapterKey, html);
      setState(() {
        _html = html;
        _plainText = plain;
        _loading = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) => _restorePosition());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  void _restorePosition() {
    if (_didRestore || !_scroll.hasClients) return;
    _didRestore = true;
    final seek = widget.seekStartOffset;
    final text = _plainText ?? '';
    double target = _pendingScroll;
    if (seek != null && text.isNotEmpty && seek >= 0) {
      final frac = (seek / text.length).clamp(0.0, 1.0);
      target = frac * _scroll.position.maxScrollExtent;
    } else if (_pendingCharOffset != null &&
        text.isNotEmpty &&
        _scroll.position.maxScrollExtent > 0) {
      final frac = (_pendingCharOffset! / text.length).clamp(0.0, 1.0);
      target = frac * _scroll.position.maxScrollExtent;
    }
    final clamped = target.clamp(0.0, _scroll.position.maxScrollExtent);
    if (clamped > 0) {
      _scroll.jumpTo(clamped);
    }
    _armSnippetFlash();
    setState(() {
      _liveProgress = readingProgressFromScroll(_scroll.position);
    });
    _lastScrollOffset = _scroll.position.pixels;
    _resetUiHideTimer();
    _scheduleChapterEndCheck();
  }

  void _scheduleChapterEndCheck() {
    Future<void>.delayed(const Duration(milliseconds: 700), () {
      if (!mounted || !_scroll.hasClients || !_didRestore) return;
      final max = _scroll.position.maxScrollExtent;
      final pixels = _scroll.position.pixels;
      if (max <= 8 || pixels >= max - 120) {
        unawaited(_maybeCelebrateChapter());
      }
    });
  }

  Future<void> _markReadAndSync() async {
    final mangaId = widget.mangaId;
    final chapterId = _chapterDbId;
    if (mangaId == null || chapterId == null) return;
    if (await SecurityPrefs.isIncognito()) return;
    final repos = ref.read(repositoriesProvider);
    await repos.manga.markMangaChapterRead(chapterId);
    final outcome = await TrackChapterUseCase(repos).invoke(
      mangaId: mangaId,
      chapterName: widget.chapterName,
    );
    if (!mounted) return;
    if (outcome != null && outcome.didAnything) {
      ref.read(latestTrackSyncProvider.notifier).setOutcome(outcome);
      final fail = outcome.failureToast;
      if (fail != null) {
        StashToast.show(context, message: fail, icon: Icons.error_outline);
      }
    }
  }

  /// Extensions return chapters newest-first (lowest index = newest).
  /// Reading order is the reverse: highest index → oldest chapter first.
  List<MangaChapter> get _readingOrderChapters {
    final sorted = List<MangaChapter>.from(_chapters)
      ..sort((a, b) => b.index.compareTo(a.index));
    return sorted;
  }

  int get _chapterIndex {
    if (_chapterDbId == null) return -1;
    return _readingOrderChapters.indexWhere((c) => c.id == _chapterDbId);
  }

  Future<void> _goAdjacent(int delta) async {
    final ordered = _readingOrderChapters;
    final i = _chapterIndex;
    final next = i + delta;
    if (i < 0 || next < 0 || next >= ordered.length) return;
    await _flushScroll();
    final ch = ordered[next];
    if (!mounted) return;
    context.pushReplacementNamed(
      Routes.novelReader,
      extra: (
        mangaId: widget.mangaId,
        sourceId: widget.sourceId,
        mangaUrl: widget.mangaUrl,
        mangaName: widget.mangaName,
        chapterUrl: ch.url,
        chapterName: ch.name,
        seekStartOffset: null,
        seekEndOffset: null,
      ),
    );
  }

  Future<void> _openChapterList() async {
    final ordered = _readingOrderChapters;
    if (ordered.isEmpty) return;
    final selected = await showModalBottomSheet<MangaChapter>(
      context: context,
      isScrollControlled: true,
      backgroundColor: context.colors.surface,
      builder: (ctx) {
        final c = ctx.colors;
        return SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(ctx).height * 0.6,
            child: ListView.builder(
              itemCount: ordered.length,
              itemBuilder: (_, i) {
                final ch = ordered[i];
                final active = ch.id == _chapterDbId;
                return ListTile(
                  selected: active,
                  title: Text(
                    ch.name,
                    style: TextStyle(
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                      color: c.textPrimary,
                    ),
                  ),
                  subtitle: ch.scrollPosition > 0 && !ch.isRead
                      ? Text(
                          'In progress',
                          style: TextStyle(color: c.accent, fontSize: 12),
                        )
                      : null,
                  trailing: ch.isRead
                      ? Icon(Icons.check, size: 18, color: c.accent)
                      : null,
                  onTap: () => Navigator.pop(ctx, ch),
                );
              },
            ),
          ),
        );
      },
    );
    if (selected == null || selected.id == _chapterDbId || !mounted) return;
    await _flushScroll();
    if (!mounted) return;
    context.pushReplacementNamed(
      Routes.novelReader,
      extra: (
        mangaId: widget.mangaId,
        sourceId: widget.sourceId,
        mangaUrl: widget.mangaUrl,
        mangaName: widget.mangaName,
        chapterUrl: selected.url,
        chapterName: selected.name,
        seekStartOffset: null,
        seekEndOffset: null,
      ),
    );
  }

  Future<void> _saveHighlight(String color) async {
    final selected = _selectedText?.trim();
    final mangaId = widget.mangaId;
    final chapterId = _chapterDbId;
    final contentStr = _plainText ?? '';
    if (selected == null ||
        selected.isEmpty ||
        mangaId == null ||
        chapterId == null) {
      return;
    }
    final from = (_selStart != null &&
            _selStart! >= 0 &&
            _selStart! < contentStr.length)
        ? _selStart!
        : 0;
    var startOff = contentStr.indexOf(selected, from);
    if (startOff < 0) startOff = contentStr.indexOf(selected);
    if (startOff < 0) return;
    final end = startOff + selected.length;
    final overlapping = highlightsOverlapping(
      _highlights,
      start: startOff,
      end: end,
    );
    final repos = ref.read(repositoriesProvider);
    for (final h in overlapping) {
      await repos.books.deleteHighlight(h.id);
    }
    final storedId = await repos.books.insertHighlight(
      Highlight(
        id: 0,
        mangaId: mangaId,
        mangaChapterId: chapterId,
        startOffset: startOff,
        endOffset: end,
        color: color,
        text: selected,
      ),
    );
    if (!mounted) return;
    ref.read(themeProvider.notifier).setDefaultHighlight(color);
    setState(() {
      final ids = overlapping.map((h) => h.id).toSet();
      _highlights = [
        ..._highlights.where((h) => !ids.contains(h.id)),
        Highlight(
          id: storedId,
          mangaId: mangaId,
          mangaChapterId: chapterId,
          startOffset: startOff,
          endOffset: end,
          color: color,
          text: selected,
        ),
      ];
      _selectedText = null;
      _selStart = null;
    });
    StashToast.show(context, message: 'Marked', icon: Icons.format_color_fill);
  }

  Future<void> _removeOverlappingHighlights() async {
    final selected = _selectedText?.trim();
    final contentStr = _plainText ?? '';
    if (selected == null || selected.isEmpty) return;
    final from = (_selStart != null &&
            _selStart! >= 0 &&
            _selStart! < contentStr.length)
        ? _selStart!
        : 0;
    var startOff = contentStr.indexOf(selected, from);
    if (startOff < 0) startOff = contentStr.indexOf(selected);
    if (startOff < 0) return;
    final end = startOff + selected.length;
    final overlapping = highlightsOverlapping(
      _highlights,
      start: startOff,
      end: end,
    );
    if (overlapping.isEmpty) return;
    final repos = ref.read(repositoriesProvider);
    for (final h in overlapping) {
      await repos.books.deleteHighlight(h.id);
    }
    if (!mounted) return;
    final ids = overlapping.map((h) => h.id).toSet();
    setState(() {
      _highlights = _highlights.where((h) => !ids.contains(h.id)).toList();
      _selectedText = null;
      _selStart = null;
    });
  }

  bool get _selectionOverlapsHighlight {
    final selected = _selectedText?.trim();
    final contentStr = _plainText ?? '';
    if (selected == null || selected.isEmpty) return false;
    final from = (_selStart != null &&
            _selStart! >= 0 &&
            _selStart! < contentStr.length)
        ? _selStart!
        : 0;
    var startOff = contentStr.indexOf(selected, from);
    if (startOff < 0) startOff = contentStr.indexOf(selected);
    if (startOff < 0) return false;
    return highlightsOverlapping(
      _highlights,
      start: startOff,
      end: startOff + selected.length,
    ).isNotEmpty;
  }

  Future<void> _createSnippet() async {
    final selected = _selectedText?.trim();
    if (selected == null || selected.isEmpty) return;
    final contentStr = _plainText ?? '';
    final from = (_selStart != null &&
            _selStart! >= 0 &&
            _selStart! < contentStr.length)
        ? _selStart!
        : 0;
    var startOff = contentStr.indexOf(selected, from);
    if (startOff < 0) startOff = contentStr.indexOf(selected);
    final scroll = _scroll.hasClients ? _scroll.position.pixels : null;
    await ref.read(snippetsProvider.notifier).createSnippet(
          text: selected,
          sourceTitle: widget.mangaName,
          sourceUrl: widget.chapterUrl,
          mangaId: widget.mangaId,
          mangaChapterId: _chapterDbId,
          startOffset: startOff >= 0 ? startOff : null,
          endOffset: startOff >= 0 ? startOff + selected.length : null,
          scrollPosition: scroll,
        );
    if (!mounted) return;
    setState(() {
      _selectedText = null;
      _selStart = null;
    });
    StashToast.show(context, message: 'Snippet saved', icon: Icons.bookmark);
  }

  Future<void> _toggleTts() async {
    final text = _plainText ?? '';
    if (text.isEmpty) return;
    await _tts.loadPrefs();
    if (!mounted) return;
    if (_tts.isActive) {
      _tts.stop();
      setState(() {});
      return;
    }
    final shouldStart = await TtsSettingsSheet.show(
      context,
      _tts,
      startOnClose: true,
    );
    if (!mounted || !shouldStart) return;
    await _tts.init(text, chapterId: _chapterDbId?.toString());
    if (!mounted) return;
    if (_scroll.hasClients && _scroll.position.maxScrollExtent > 0) {
      final frac =
          (_scroll.offset / _scroll.position.maxScrollExtent).clamp(0.0, 1.0);
      final off = (frac * text.length).round();
      _tts.seekToCharOffset(off);
    } else if (_pendingCharOffset != null && _pendingCharOffset! > 0) {
      _tts.seekToCharOffset(_pendingCharOffset!);
    }
    _tts.playFromCurrent();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final theme = ref.watch(themeProvider);
    final pillPrefs = ref.watch(textProgressPillPrefsProvider);
    final i = _chapterIndex;
    final canPrev = i > 0;
    final canNext = i >= 0 && i < _readingOrderChapters.length - 1;
    final hasSelection =
        _selectedText != null && _selectedText!.trim().isNotEmpty;
    final showBottomBar = _chromeVisible && !hasSelection;
    final readingPad = _readingPadding(theme);

    return Scaffold(
      backgroundColor: c.bg,
      body: Stack(
        children: [
          if (_loading)
            const Center(child: CircularProgressIndicator(strokeWidth: 2))
          else if (_error != null)
            Center(
              child: EmptyState(
                icon: AppIcons.cloudLoading,
                title: 'Couldn’t load chapter',
                subtitle: _error,
                primaryActionLabel: 'Retry',
                onPrimaryAction: () => _load(forceNetwork: true),
                pillPrimary: true,
              ),
            )
          else
            Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: _onPointerDown,
              onPointerMove: _onPointerMove,
              onPointerUp: _onPointerUp,
              onPointerCancel: _onPointerCancel,
              child: SelectionArea(
                // One toolbar only: the reader pill below replaces Flutter's
                // own Copy / Select all menu.
                contextMenuBuilder: (context, state) =>
                    const SizedBox.shrink(),
                onSelectionChanged: (sel) {
                  final text = sel?.plainText;
                  setState(() {
                    _selectedText = text;
                    _selStart = null;
                  });
                  if (text != null && text.trim().isNotEmpty) {
                    _cancelUiHideTimer();
                    _setChromeVisible(true);
                  }
                },
                child: CustomScrollView(
                  controller: _scroll,
                  slivers: [
                    SliverPadding(
                      padding: readingPad,
                      sliver: SliverToBoxAdapter(
                        child: Align(
                          alignment: Alignment.topCenter,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: theme.pageWidth,
                            ),
                            child: AnimatedBuilder(
                              animation: _flashCtrl,
                              builder: (_, _) => _NovelBody(
                                html: _html!,
                                chapterId:
                                    _chapterDbId ?? widget.chapterUrl.hashCode,
                                theme: theme,
                                color: c.textPrimary,
                                highlights: _highlights,
                                flashStart: _flashStart,
                                flashEnd: _flashEnd,
                                flashAlpha: _flashAlpha,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          Positioned.fill(
            child: ReadingProgressPillOverlay(
              progress: _liveProgress,
              enabled: pillPrefs.enabled && !_loading && _error == null,
              placement: pillPrefs.placement,
              activityTick: _activityTick,
            ),
          ),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: ReaderTopBar(
              bookTitle: widget.mangaName,
              chapterTitle: widget.chapterName,
              progress: _liveProgress,
              visible: _chromeVisible,
              onBack: () => Navigator.of(context).maybePop(),
              onSettings: () => ReaderSettingsSheet.show(
                context,
                showPageStyle: false,
              ),
              onTtsToggle: _toggleTts,
              isTtsActive: _tts.isActive,
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: ReaderBottomBar(
              visible: showBottomBar,
              onChapters: _openChapterList,
              onPrevious: () => _goAdjacent(-1),
              onNext: () => _goAdjacent(1),
              canGoPrevious: canPrev,
              canGoNext: canNext,
              currentIndex: i < 0 ? 0 : i,
              totalChapters: _chapters.length,
            ),
          ),
          TtsControlsOverlay(
            provider: _tts,
            chromeVisible: showBottomBar,
          ),
          if (hasSelection)
            Positioned(
              left: 16,
              right: 16,
              bottom: 120,
              child: ReaderSelectionToolbar(
                selectedColor: theme.defaultHighlight,
                onHighlight: (color) => unawaited(_saveHighlight(color)),
                onRemove: _selectionOverlapsHighlight
                    ? () => unawaited(_removeOverlappingHighlights())
                    : null,
                onNote: () => unawaited(_createSnippet()),
                onCopy: () {
                  final text = _selectedText;
                  setState(() {
                    _selectedText = null;
                    _selStart = null;
                  });
                  if (text != null) unawaited(_copySelection(text));
                },
                onShare: () {
                  final text = _selectedText;
                  setState(() {
                    _selectedText = null;
                    _selStart = null;
                  });
                  if (text != null) unawaited(_shareSelection(text));
                },
              ),
            ),
        ],
      ),
    );
  }
}

class _NovelBody extends StatelessWidget {
  const _NovelBody({
    required this.html,
    required this.chapterId,
    required this.theme,
    required this.color,
    required this.highlights,
    this.flashStart = 0,
    this.flashEnd = 0,
    this.flashAlpha = 0,
  });

  final String html;
  final int chapterId;
  final ThemeState theme;
  final Color color;
  final List<Highlight> highlights;

  /// Snippet-arrival wash range and its current opacity (0 = none).
  final int flashStart;
  final int flashEnd;
  final double flashAlpha;

  @override
  Widget build(BuildContext context) {
    final text = TextExtractor.extractCached(chapterId, html);
    final baseStyle = AppType.fontStyle(
      fontFamily: theme.effectiveReadingFontFamily,
      fontSize: theme.fontSize,
      lineHeight: theme.lineHeight,
      color: color,
    ).copyWith(letterSpacing: 0.1);

    if (text.trim().isEmpty) {
      return Text(
        'This chapter has no text.',
        style: baseStyle.copyWith(color: color.withValues(alpha: 0.6)),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text.rich(
          _novelTextSpan(
            text: text,
            highlights: highlights,
            base: baseStyle,
            bionic: theme.bionicReading,
            bionicWeight: theme.bionicBoldWeight,
            bionicFraction: theme.bionicBoldFraction,
            flashStart: flashStart,
            flashEnd: flashEnd,
            flashAlpha: flashAlpha,
          ),
          textAlign: theme.textAlign,
        ),
        const SizedBox(height: 48),
        Text(
          'End of chapter',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: color.withValues(alpha: 0.45),
            fontSize: 13,
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }
}

TextSpan _novelTextSpan({
  required String text,
  required List<Highlight> highlights,
  required TextStyle base,
  required bool bionic,
  required FontWeight bionicWeight,
  required double bionicFraction,
  int flashStart = 0,
  int flashEnd = 0,
  double flashAlpha = 0,
}) {
  if (text.isEmpty) return const TextSpan();
  final hasFlash = flashAlpha > 0 && flashEnd > flashStart;
  if (highlights.isEmpty && !hasFlash) {
    if (!bionic) return TextSpan(text: text, style: base);
    return TextSpan(
      style: base,
      children: BionicText.spans(
        text,
        baseStyle: base,
        bionicWeight: bionicWeight,
        bionicFraction: bionicFraction,
      ),
    );
  }

  final sorted = [...highlights]
    ..sort((a, b) => a.startOffset.compareTo(b.startOffset));

  List<InlineSpan> segment(String slice, {Color? wash}) {
    final style = wash == null
        ? base
        : base.copyWith(backgroundColor: wash);
    if (!bionic) return [TextSpan(text: slice, style: style)];
    return BionicText.spans(
      slice,
      baseStyle: style,
      bionicWeight: bionicWeight,
      bionicFraction: bionicFraction,
    );
  }

  // Split once on every highlight / flash edge, then paint each interval with
  // the wash that covers it. Overlapping ranges blend instead of being cut.
  final cuts = <int>{0, text.length};
  for (final h in sorted) {
    cuts
      ..add(h.startOffset.clamp(0, text.length))
      ..add(h.endOffset.clamp(0, text.length));
  }
  if (hasFlash) {
    cuts
      ..add(flashStart.clamp(0, text.length))
      ..add(flashEnd.clamp(0, text.length));
  }
  final points = cuts.toList()..sort();

  final children = <InlineSpan>[];
  for (var i = 0; i + 1 < points.length; i++) {
    final start = points[i];
    final end = points[i + 1];
    if (end <= start) continue;
    Color? wash;
    for (final h in sorted) {
      if (h.startOffset <= start && h.endOffset >= end) {
        wash = AppColors.highlight(h.color, Brightness.light)
            .withValues(alpha: 0.35);
        break;
      }
    }
    if (hasFlash && flashStart <= start && flashEnd >= end) {
      final flash = AppColors.highlight(
        'yellow',
        Brightness.light,
      ).withValues(alpha: flashAlpha);
      wash = Color.alphaBlend(flash, wash ?? Colors.transparent);
    }
    children.addAll(segment(text.substring(start, end), wash: wash));
  }
  return TextSpan(style: base, children: children);
}
