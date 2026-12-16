import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/models/chapter.dart';
import '../../core/models/highlight.dart';
import '../../core/utils/share_quote.dart';
import '../../core/providers.dart';
import '../../core/utils/text_extractor.dart';
import '../../theme/app_icons.dart';
import '../../theme/app_theme.dart';
import '../../theme/theme_provider.dart';
import '../../theme/tokens/app_motion.dart';
import '../../theme/tokens/app_spacing.dart';
import '../../theme/tokens/app_type.dart';
import '../../widgets/chapter_sheet.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/reader_bottom_bar.dart';
import '../../widgets/reader_settings_sheet.dart';
import '../../widgets/reader_top_bar.dart';
import '../../widgets/reading_progress_pill.dart';
import '../../widgets/text_selection_toolbar.dart';
import '../../widgets/toast.dart';
import '../../widgets/tts_controls.dart';
import '../../widgets/tts_controls_overlay.dart';
import 'chapter_finish.dart';
import 'pagination/highlight_range.dart';
import 'pagination/paginated_reader_body.dart';
import 'pagination/reading_position.dart';
import 'pagination/reading_spans.dart';
import 'pagination/rich_chapter_body.dart';
import 'text_progress_pill_prefs.dart';
import 'reader_provider.dart';
import 'scene/scene_chrome.dart';
import 'scene/scene_chrome_layer.dart';
import 'sheet/sheet_switcher.dart';
import 'tts/tts_engine.dart';
import 'tts_provider.dart';

class ReaderScreen extends ConsumerStatefulWidget {
  final int bookId;

  /// Optional target chapter and position for jump-to-snippet navigation.
  ///
  /// [snippetStartOffset]/[snippetEndOffset] are character offsets into the
  /// chapter's extracted text and are the authoritative target: they survive
  /// font, width and reading-mode changes, and are the only form paginated mode
  /// can resolve. [snippetScrollOffset] is a pixel position kept as a fallback
  /// for snippets saved before offsets were recorded.
  final int? snippetChapterId;
  final double? snippetScrollOffset;
  final int? snippetStartOffset;
  final int? snippetEndOffset;

  const ReaderScreen({
    super.key,
    required this.bookId,
    this.snippetChapterId,
    this.snippetScrollOffset,
    this.snippetStartOffset,
    this.snippetEndOffset,
  });

  @override
  ConsumerState<ReaderScreen> createState() => _ReaderScreenState();
}

enum _SwipeDirection { none, next, previous }

/// Equal top/bottom inset that clears whichever chrome bar is taller.
///
/// Uses [MediaQuery.viewPadding] so showing or hiding system bars does not
/// resize the page box.
double readerVerticalChromeInset(EdgeInsets viewPadding) {
  final top = viewPadding.top + ReaderTopBar.bodyHeight;
  final bottom = viewPadding.bottom + ReaderBottomBar.bodyHeight;
  return math.max(top, bottom);
}

class _ReaderScreenState extends ConsumerState<ReaderScreen>
    with TickerProviderStateMixin {
  final ScrollController _scrollController = ScrollController();

  /// True when exactly one scroll view owns [_scrollController].
  ///
  /// [ScrollController.hasClients] is also true during a chapter sheet
  /// transition (outgoing + incoming both attached). Reading [position] or
  /// [offset] in that state asserts `_positions.length == 1`.
  bool get _scrollReady => _scrollController.positions.length == 1;
  ReaderNotifier? _provider;

  /// Highlights loaded for the current chapter, used to decorate the
  /// reading text with colored backgrounds.
  List<Highlight> _highlights = [];

  String? _selectedText;

  /// Chapter-relative start offset of the current selection, when the layout
  /// can report it. Paginated mode always can; scroll mode leaves this null and
  /// the save paths fall back to searching from the start of the chapter. The
  /// end is derived from the selected text, so only the start is tracked.
  int? _selStart;

  final ValueNotifier<bool> _showUI = ValueNotifier<bool>(true);
  bool _toolbarVisible = false;

  /// Pending dismissal of the quick toolbar after its selection went away.
  /// Held so a new selection can cancel it — see [_showToolbar].
  Timer? _selectionLostTimer;
  double _lastScrollOffset = 0;

  /// True while we jump the incoming chapter to its saved offset. The new
  /// scroll view mounts at 0 and would otherwise persist that 0 (and a
  /// matching character offset) over the resume position we are about to
  /// restore.
  bool _restoringScroll = false;
  _SwipeDirection _lastSwipeDirection = _SwipeDirection.none;
  double? _dragStartX;
  Offset? _pointerDown;

  TtsProvider? _ttsProvider;
  bool _ttsListening = false;
  int _highlightVersion = 0;
  double _textProgress = 0;

  /// Bumped on scroll / page activity for the edge progress pill. Kept out of
  /// [setState] so a scroll frame never rebuilds the chapter body.
  final ValueNotifier<int> _progressTick = ValueNotifier<int>(0);
  int _lastProgressActivityMs = 0;

  /// Last mark/remove so the toast Undo can restore the previous marks.
  ({List<Highlight> removed, Highlight? added})? _highlightUndo;

  /// Index of the chapter we're currently showing. Used to detect a
  /// chapter change after navigation so we can jump the scroll back
  /// to the saved (or 0) position.
  int _lastSeenChapterIndex = -1;

  late final AnimationController _toolbarCtrl;
  late final AnimationController _focusCtrl;

  Timer? _uiHideTimer;
  static const _autoHideDelay = Duration(seconds: 3);

  /// Transient snippet-arrival flash range into chapter plain text.
  int _focusStart = 0;
  int _focusEnd = 0;
  bool _snippetFocusArmed = false;
  bool _snippetScrollSeekDone = false;
  bool _snippetCharConsumed = false;

  /// False until this screen's [loadBook] finishes. Prevents painting the
  /// leftover [readerProvider] chapter (often scrolled to the end) before
  /// the snippet target is applied.
  bool _sessionReady = false;
  bool _finishEligible = false;
  bool _finishShowing = false;
  bool _chapterEndReached = false;
  int? _finishChapterId;

  /// Successful layout-settle frames at the snippet scroll target.
  int _snippetSeekSettleCount = 0;

  /// Total post-frame attempts (including waiting for the scroll view).
  int _snippetSeekAttempts = 0;
  static const _snippetSeekSettleFrames = 6;
  static const _snippetSeekMaxAttempts = 40;

  @override
  void initState() {
    super.initState();
    ref.read(libraryProvider.notifier).noteOpened('b:${widget.bookId}');
    _toolbarCtrl = AnimationController(vsync: this, duration: AppMotion.sheet);
    _focusCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1500),
    );
    _focusCtrl.addStatusListener((status) {
      if (status == AnimationStatus.completed && mounted) {
        setState(() {
          _focusStart = 0;
          _focusEnd = 0;
          _highlightVersion++;
        });
      }
    });
    _ttsProvider = TtsProvider()..addListener(_onTtsChanged);
    ref.listenManual<int>(
      readerProvider.select((state) => state.currentIndex),
      (_, next) => _onChapterChanged(next),
    );
    ref.listenManual<PageStyle>(
      themeProvider.select((state) => state.pageStyle),
      (prev, next) {
        if (!_sessionReady || prev == next) return;
        if (next == PageStyle.page || next == PageStyle.curl) {
          _syncCharOffsetFromScroll();
          return;
        }
        _snippetSeekAttempts = 0;
        _snippetSeekSettleCount = 0;
        _restoringScroll = true;
        _seekScrollForSnippetOrResume(
          ignoreSnippet:
              widget.snippetStartOffset == null ||
              _snippetScrollSeekDone ||
              _snippetCharConsumed,
        );
      },
    );
    unawaited(_ttsProvider!.loadPrefs());
    Future.microtask(() => _loadAndRestore());
  }

  void _scheduleDirectionReset() {
    Future.delayed(AppMotion.pageTurn, () {
      if (mounted) setState(() => _lastSwipeDirection = _SwipeDirection.none);
    });
  }

  void _cancelUiHideTimer() {
    _uiHideTimer?.cancel();
    _uiHideTimer = null;
  }

  void _resetUiHideTimer() {
    _cancelUiHideTimer();
    if (!_showUI.value) {
      _showUI.value = true;
    }
    _applySystemUiMode();
    if (ref.read(themeProvider).immersiveAutoHide &&
        !_toolbarVisible &&
        !(_ttsProvider?.isActive ?? false)) {
      _uiHideTimer = Timer(_autoHideDelay, () {
        if (mounted && !_toolbarVisible && !(_ttsProvider?.isActive ?? false)) {
          _showUI.value = false;
          _applySystemUiMode();
        }
      });
    }
  }

  void _applySystemUiMode() {
    if (!mounted) return;
    final showSystemUi =
        _showUI.value || _toolbarVisible || (_ttsProvider?.isActive ?? false);
    SystemChrome.setEnabledSystemUIMode(
      showSystemUi ? SystemUiMode.edgeToEdge : SystemUiMode.immersiveSticky,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _provider ??= ref.read(readerProvider.notifier);
  }

  Future<void> _loadAndRestore() async {
    // Char offsets are authoritative for snippet jumps; skip pixel scroll so
    // we don't briefly land at the wrong place before the char seek runs.
    await _provider!.loadBook(
      widget.bookId,
      targetChapterId: widget.snippetChapterId,
      targetScrollOffset: widget.snippetStartOffset != null
          ? null
          : widget.snippetScrollOffset,
    );
    if (!mounted) return;
    // Reset so a seek that ran against stale pre-load content cannot win.
    _snippetScrollSeekDone = false;
    _snippetSeekSettleCount = 0;
    _snippetSeekAttempts = 0;
    _lastSeenChapterIndex = -1;
    setState(() => _sessionReady = true);
    _onChapterChanged(_provider!.currentIndex);
    _restoreScrollPosition();
  }

  /// Peak flash opacity during snippet-arrival animation (0→peak→0).
  double get _focusAlpha {
    if (_focusEnd <= _focusStart) return 0;
    return _focusAlphaForValue(_focusCtrl.value);
  }

  double _focusAlphaForValue(double t) {
    if (_focusEnd <= _focusStart) return 0;
    if (t < 0.2) return (t / 0.2) * 0.55;
    if (t < 0.5) return 0.55;
    return ((1.0 - (t - 0.5) / 0.5).clamp(0.0, 1.0)) * 0.55;
  }

  void _armSnippetFocusIfNeeded() {
    if (_snippetFocusArmed) return;
    final start = widget.snippetStartOffset;
    final end = widget.snippetEndOffset;
    if (start == null || end == null || end <= start) return;
    final ch = _provider?.currentChapter;
    if (widget.snippetChapterId != null && ch?.id != widget.snippetChapterId) {
      return;
    }
    _snippetFocusArmed = true;
    setState(() {
      _focusStart = start;
      _focusEnd = end;
      _highlightVersion++;
    });
    _focusCtrl.forward(from: 0);
    // Remounting the body (highlightVersion) can collapse maxScrollExtent
    // briefly and clamp the offset — re-assert the snippet jump next frames.
    if (widget.snippetStartOffset != null) {
      _snippetScrollSeekDone = false;
      _snippetSeekSettleCount = 0;
      _snippetSeekAttempts = 0;
      _seekScrollForSnippetOrResume();
    }
  }

  bool get _usingScrollStyle =>
      ref.read(themeProvider).pageStyle == PageStyle.scroll;

  void _finishScrollRestore() {
    _restoringScroll = false;
    if (_scrollReady) {
      _lastScrollOffset = _scrollController.offset;
    }
  }

  /// Scroll mode: jump to [snippetStartOffset] via char/length ratio, then the
  /// stored character offset, then legacy pixel scroll.
  void _seekScrollForSnippetOrResume({bool ignoreSnippet = false}) {
    _restoringScroll = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_sessionReady) {
        _finishScrollRestore();
        return;
      }
      if (!_usingScrollStyle) {
        _finishScrollRestore();
        return;
      }

      final start = ignoreSnippet ? null : widget.snippetStartOffset;

      bool retry() {
        _snippetSeekAttempts++;
        if (_snippetSeekAttempts < _snippetSeekMaxAttempts) {
          _seekScrollForSnippetOrResume(ignoreSnippet: ignoreSnippet);
          return true;
        }
        _finishScrollRestore();
        return false;
      }

      if (!_scrollReady) {
        // Not attached yet, or two sheets share the controller mid-turn.
        retry();
        return;
      }

      // Snippet jump wins over saved reading progress (often the chapter end
      // after the user finished scrolling the chapter).
      if (start != null && !_snippetScrollSeekDone) {
        final text = _currentText;
        final extent = _scrollController.position.maxScrollExtent;
        if (text.isEmpty || extent <= 0) {
          retry();
          return;
        }
        final target = scrollPixelsFromChar(
          charOffset: start,
          textLength: text.length,
          maxExtent: extent,
        );
        if ((_scrollController.offset - target).abs() > 1.0) {
          _scrollController.jumpTo(target);
          _snippetSeekSettleCount = 0; // extent moved us; resettle
        } else {
          _snippetSeekSettleCount++;
        }
        // Keep correcting across layout settles / focus remount frames.
        if (_snippetSeekSettleCount < _snippetSeekSettleFrames) {
          retry();
          return;
        }
        _snippetScrollSeekDone = true;
        _provider?.updateReadingOffset(start.clamp(0, text.length));
        _armSnippetFocusIfNeeded();
        _finishScrollRestore();
        return;
      }

      final charOff = _provider?.readingOffsetFor(_provider!.currentIndex);
      if (charOff != null) {
        final text = _currentText;
        final extent = _scrollController.position.maxScrollExtent;
        if (text.isEmpty || extent <= 0) {
          retry();
          return;
        }
        final target = scrollPixelsFromChar(
          charOffset: charOff,
          textLength: text.length,
          maxExtent: extent,
        );
        if ((_scrollController.offset - target).abs() > 1.0) {
          _scrollController.jumpTo(target);
          _snippetSeekSettleCount = 0;
        } else {
          _snippetSeekSettleCount++;
        }
        if (_snippetSeekSettleCount < _snippetSeekSettleFrames) {
          retry();
          return;
        }
        _finishScrollRestore();
        return;
      }

      final pos = _provider?.scrollPosition ?? 0;
      _scrollController.jumpTo(
        pos.clamp(0.0, _scrollController.position.maxScrollExtent),
      );
      _finishScrollRestore();
    });
  }

  void _restoreScrollPosition() {
    if (!_usingScrollStyle) return;
    _seekScrollForSnippetOrResume();
  }

  void _syncCharOffsetFromScroll() {
    final text = _currentText;
    if (text.isEmpty) return;
    final pixels = _scrollReady ? _scrollController.offset : _lastScrollOffset;
    final extent = _scrollReady
        ? _scrollController.position.maxScrollExtent
        : 0.0;
    if (extent <= 0) return;
    _provider?.updateReadingOffset(
      charOffsetFromScroll(
        textLength: text.length,
        pixels: pixels,
        maxExtent: extent,
      ),
    );
  }

  /// Called from the Consumer builder when the current chapter index
  /// changes (e.g. next/prev). Drops the scroll to the position saved
  /// for that chapter — or 0 if it has never been visited.
  void _onChapterChanged(int newIndex) {
    if (!_sessionReady) return;
    if (newIndex == _lastSeenChapterIndex) return;
    _lastSeenChapterIndex = newIndex;
    _lastScrollOffset = 0;
    if (_usingScrollStyle) _restoringScroll = true;
    // Load highlights for this chapter.
    final ch = _provider?.chapters;
    if (ch != null && newIndex >= 0 && newIndex < ch.length) {
      final repos = ref.read(repositoriesProvider);
      final targetChapterId = ch[newIndex].id;
      repos.books.getHighlightsForChapter(targetChapterId).then((hl) {
        // Stale response: user may have navigated again while this loaded.
        if (!mounted || _provider?.currentChapter?.id != targetChapterId) {
          return;
        }
        // The repository returns a fixed-length list (growable: false), and
        // _saveHighlight appends to it. Rebuild into a growable copy so a new
        // mark can't hit "cannot add to a fixed-length list".
        setState(() => _highlights = List<Highlight>.of(hl));
      });
    } else {
      _highlights = [];
    }
    // Re-init TTS for the new chapter if TTS was active.
    if (_ttsProvider != null && _ttsListening && ch != null) {
      final tts = _ttsProvider!;
      final chapter = ch[newIndex];
      final text = TextExtractor.extractCached(
        chapter.id,
        chapter.content,
        kir: _provider?.currentKir,
      );
      tts.stop();
      unawaited(() async {
        await tts.init(text, chapterId: chapter.id.toString());
        if (!_ttsListening) return;
        tts.playFromCurrent();
        _prefetchNextChapterAudio();
      }());
    }
    // Jump to the saved scroll position for this chapter — or the snippet
    // character offset when opening from a snippet link.
    if (_usingScrollStyle) {
      _snippetSeekAttempts = 0;
      _snippetSeekSettleCount = 0;
      _seekScrollForSnippetOrResume();
    }
    final chapters = _provider?.chapters;
    if (chapters != null && newIndex >= 0 && newIndex < chapters.length) {
      unawaited(_armChapterFinish(chapters[newIndex]));
    }
  }

  Future<void> _armChapterFinish(Chapter chapter) async {
    _finishChapterId = chapter.id;
    _finishEligible = false;
    _finishShowing = false;
    _chapterEndReached = false;
    final key = ChapterFinish.bookKey(chapter.id);
    await ChapterReadingClock.instance.switchTo(key);
    final eligible = await ChapterFinish.prepare(
      key: key,
      alreadyMarkedRead: chapter.readAt != null,
    );
    if (!mounted || _finishChapterId != chapter.id) return;
    _finishEligible = eligible;
    if (_chapterEndReached) {
      unawaited(_maybeCelebrateChapter());
    }
    _scheduleChapterEndCheck();
  }

  void _scheduleChapterEndCheck() {
    Future<void>.delayed(const Duration(milliseconds: 700), () {
      if (!mounted || !_usingScrollStyle || !_scrollController.hasClients) {
        return;
      }
      final max = _scrollController.position.maxScrollExtent;
      final pixels = _scrollController.position.pixels;
      if (max <= 8 || pixels >= max - 80) {
        unawaited(_maybeCelebrateChapter());
      }
    });
  }

  Future<void> _maybeCelebrateChapter() async {
    final id = _finishChapterId;
    final current = _provider?.currentChapter?.id;
    if (id == null || current != id || _finishShowing) return;
    _chapterEndReached = true;
    if (!_finishEligible) return;
    _finishEligible = false;
    _finishShowing = true;
    final key = ChapterFinish.bookKey(id);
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
    final number = (_provider?.currentIndex ?? 0) + 1;
    await showChapterFinishCelebration(
      context,
      chapterNumber: number,
      readingSeconds: seconds,
    );
    if (mounted) _finishShowing = false;
  }

  bool _didHandleBack = false;

  void _onTtsChanged() {
    if (!mounted) return;
    final tts = _ttsProvider;
    if (tts != null && (tts.isActive || tts.userStopped)) {
      // Persist spoken position so ending TTS and restarting resumes here
      // (paginated mode does not rely on scroll ratio).
      if (tts.progressOffset > 0) {
        _provider?.updateReadingOffset(tts.progressOffset);
      }
    }
    // Highlight rebuilds via ListenableBuilder around the text only —
    // avoid a full-screen setState on every sentence tick.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _applySystemUiMode();
      _scrollToTtsSentence();
      _autoAdvanceChapterOnTtsEnd();
    });
  }

  void _scrollToTtsSentence() {
    final tts = _ttsProvider;
    if (tts == null || !_scrollReady) return;
    if (!tts.isPlaying && !tts.isPaused) return;
    final text = _currentText;
    if (text.isEmpty) return;
    final offset = tts.currentSentenceOffset;
    if (offset <= 0) return;
    final target = scrollPixelsFromChar(
      charOffset: offset,
      textLength: text.length,
      maxExtent: _scrollController.position.maxScrollExtent,
    );
    if ((target - _scrollController.offset).abs() > 60) {
      _scrollController.animateTo(
        target.clamp(0, _scrollController.position.maxScrollExtent),
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    }
  }

  void _autoAdvanceChapterOnTtsEnd() {
    final tts = _ttsProvider;
    if (tts == null || tts.isPlaying || tts.isPaused || tts.isBuffering) {
      return;
    }
    if (tts.userStopped) return;
    // Natural end-of-chapter: advance when the last sentence finishes.
    if (tts.currentIndex >= tts.totalSentences - 1 && tts.totalSentences > 0) {
      final p = _provider;
      if (p != null && p.currentIndex < p.chapters.length - 1) {
        p.goToNextChapter();
      }
    }
  }

  void _prefetchNextChapterAudio() {
    final tts = _ttsProvider;
    final p = _provider;
    if (tts == null || p == null) return;
    if (!tts.optimistic || tts.engineType != TtsEngineType.edge) return;
    final next = p.currentIndex + 1;
    if (next >= p.chapters.length) return;
    final chapter = p.chapters[next];
    final text = TextExtractor.extractCached(chapter.id, chapter.content);
    tts.prefetchChapter(chapter.id.toString(), text);
  }

  String get _currentText {
    final ch = _provider?.currentChapter;
    return ch != null
        ? TextExtractor.extractCached(
            ch.id,
            ch.content,
            kir: _provider?.currentKir,
          )
        : '';
  }

  @override
  void dispose() {
    _cancelUiHideTimer();
    _selectionLostTimer?.cancel();
    final finishId = _finishChapterId;
    if (finishId != null) {
      unawaited(
        ChapterReadingClock.instance.flush(ChapterFinish.bookKey(finishId)),
      );
    }
    if (!_didHandleBack) _provider?.stopReadingTimer();
    _ttsProvider?.removeListener(_onTtsChanged);
    _ttsProvider?.dispose();
    _scrollController.dispose();
    _toolbarCtrl.dispose();
    _showUI.dispose();
    _progressTick.dispose();
    _focusCtrl.dispose();
    super.dispose();
  }

  void _onHorizontalDragStart(DragStartDetails details) {
    _dragStartX = details.globalPosition.dx;
  }

  void _onHorizontalDragEnd(DragEndDetails details) {
    if (_dragStartX == null) return;
    final velocity = details.velocity.pixelsPerSecond.dx;

    if (velocity < -500) {
      _goAdjacentChapter(next: true);
      HapticFeedback.lightImpact();
    } else if (velocity > 500) {
      _goAdjacentChapter(next: false);
      HapticFeedback.lightImpact();
    }

    _dragStartX = null;
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification is ScrollUpdateNotification) {
      // Incoming chapter mounts at 0; two sheets share the controller mid
      // turn. Either case would stamp 0 over the saved resume position.
      if (_restoringScroll || !_scrollReady) return false;
      final currentOffset = _scrollController.offset;
      _provider?.updateScrollPosition(currentOffset);
      _syncCharOffsetFromScroll();
      _noteTextProgress(
        readingProgressFromScroll(_scrollController.position),
      );

      // Hide UI chrome while scrolling down. Tap toggles it back; do not
      // show again on scroll-up (that fought tap-to-toggle).
      final diff = currentOffset - _lastScrollOffset;
      if (diff > 8 && currentOffset > 80) {
        if (_showUI.value) {
          _showUI.value = false;
          if (_toolbarVisible) {
            _hideToolbar();
          } else {
            _applySystemUiMode();
          }
        }
      }
      _lastScrollOffset = currentOffset;
      if (_scrollController.hasClients) {
        final max = _scrollController.position.maxScrollExtent;
        if (max <= 8 || currentOffset >= max - 80) {
          unawaited(_maybeCelebrateChapter());
        }
      }
    }
    return false;
  }

  void _noteTextProgress(double progress) {
    final clamped = progress.clamp(0.0, 1.0);
    final now = DateTime.now().millisecondsSinceEpoch;
    final progressChanged = (clamped - _textProgress).abs() > 0.005;
    if (progressChanged) _textProgress = clamped;
    // Only the progress pill listens. Rebuilding this screen on every scroll
    // frame re-laid out the whole chapter of selectable text blocks.
    if (now - _lastProgressActivityMs > 80) {
      _lastProgressActivityMs = now;
      _progressTick.value++;
    } else if (progressChanged) {
      _progressTick.value++;
    }
  }

  static const _tapSlop = 18.0;

  void _onReaderPointerDown(PointerDownEvent event) {
    _pointerDown = event.position;
  }

  void _onReaderPointerMove(PointerMoveEvent event) {
    final start = _pointerDown;
    if (start != null && (event.position - start).distance > _tapSlop) {
      _pointerDown = null;
    }
  }

  void _onReaderPointerUp(PointerUpEvent event) {
    if (_pointerDown == null) return;
    _pointerDown = null;
    _onReaderTap();
  }

  void _onReaderPointerCancel(PointerCancelEvent event) {
    _pointerDown = null;
  }

  void _onReaderTap() {
    if (!mounted) return;
    if (_toolbarVisible) {
      _hideToolbar();
      return;
    }
    _showUI.value = !_showUI.value;
    if (_showUI.value) {
      _resetUiHideTimer();
    } else {
      _cancelUiHideTimer();
      _applySystemUiMode();
    }
  }

  SheetTurnDirection get _chapterSheetDirection {
    switch (_lastSwipeDirection) {
      case _SwipeDirection.next:
        return SheetTurnDirection.forward;
      case _SwipeDirection.previous:
        return SheetTurnDirection.back;
      case _SwipeDirection.none:
        return SheetTurnDirection.none;
    }
  }

  void _goAdjacentChapter({required bool next}) {
    _lastSwipeDirection = next
        ? _SwipeDirection.next
        : _SwipeDirection.previous;
    if (next) {
      _provider?.goToNextChapter();
    } else {
      _provider?.goToPreviousChapter();
    }
    if (mounted) {
      setState(() {
        _lastScrollOffset = 0;
        _showUI.value = true;
      });
    }
    _scheduleDirectionReset();
    _resetUiHideTimer();
  }

  void _showToolbar() {
    // A new selection supersedes any pending dismissal — otherwise the timer
    // armed by the tap that *started* this selection fires a moment later and
    // hides a toolbar the user just summoned.
    _selectionLostTimer?.cancel();
    _selectionLostTimer = null;
    _cancelUiHideTimer();
    setState(() {
      _toolbarVisible = true;
    });
    _applySystemUiMode();
    _toolbarCtrl.forward(from: 0);
  }

  /// Dismisses the toolbar once the selection backing it is gone.
  ///
  /// Briefly deferred: dragging a handle or re-selecting emits a transient
  /// cleared/collapsed event immediately before the new selection, and hiding
  /// synchronously would make the toolbar flicker on every adjustment.
  void _hideToolbarOnSelectionLost() {
    if (!_toolbarVisible) return;
    _selectionLostTimer?.cancel();
    _selectionLostTimer = Timer(const Duration(milliseconds: 200), () {
      if (!mounted) return;
      _selectionLostTimer = null;
      if (_toolbarVisible) _hideToolbar();
    });
  }

  Future<void> _copySelection(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    StashToast.show(context, message: 'Copied to clipboard', icon: Icons.check);
  }

  Future<void> _shareSelection(String text) async {
    final bookTitle = ref.read(readerProvider).book?.title;
    await SharePlus.instance.share(
      ShareParams(text: formatShareQuote(text, bookTitle)),
    );
  }

  void _hideToolbar() {
    if (!_toolbarVisible) return;
    _selectionLostTimer?.cancel();
    _selectionLostTimer = null;
    _toolbarCtrl.reverse();
    setState(() {
      _toolbarVisible = false;
    });
    // _selectedText/_selStart are deliberately left alone: the save paths call
    // this before reading them, and they clear their own state when done.
    _applySystemUiMode();
    _resetUiHideTimer();
  }

  /// The paginated (page-style) reading surface.
  ///
  /// Deliberately does not wire the horizontal-drag chapter jump used by scroll
  /// mode: the sheet pager owns horizontal drags, and both competing in the
  /// gesture arena would make page turns unreliable.
  Widget _buildPageBody(
    ThemeState themeProv,
    ReaderState provider,
    Chapter chapter, {
    required Color sheetColor,
  }) {
    final pad = _readingPadding(themeProv);
    return Padding(
      padding: pad,
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: themeProv.pageWidth),
          child: PaginatedReaderBody(
            chapters: provider.chapters,
            chapterIndex: provider.currentIndex,
            themeProv: themeProv,
            kirForChapter: (i) =>
                i == provider.currentIndex ? provider.currentKir : null,
            bookId: _provider?.kirEnabled == true ? provider.book?.id : null,
            highlights: _highlights,
            highlightVersion: _highlightVersion,
            ttsActive: _ttsProvider?.isActive ?? false,
            ttsStart: _ttsProvider?.currentSentenceOffset ?? 0,
            ttsEnd: _ttsProvider?.currentSentenceEnd ?? 0,
            contentListenable: _ttsProvider,
            ttsActiveForBuild: () => _ttsProvider?.isActive ?? false,
            ttsStartForBuild: () => _ttsProvider?.currentSentenceOffset ?? 0,
            ttsEndForBuild: () => _ttsProvider?.currentSentenceEnd ?? 0,
            focusStart: _focusStart,
            focusEnd: _focusEnd,
            focusAlpha: _focusAlpha,
            focusAnimation: _focusCtrl,
            focusAlphaForValue: _focusAlphaForValue,
            // Snippet jump beats stored reading progress (which is often past
            // the clipped passage). Consumed after the first successful seed.
            overrideCharOffset: _snippetCharConsumed
                ? null
                : widget.snippetStartOffset,
            onOverrideApplied: () {
              _snippetCharConsumed = true;
            },
            charOffsetFor: (i) => _provider?.readingOffsetFor(i),
            pixelOffsetFor: (i) => i < provider.chapters.length
                ? provider.chapters[i].scrollPosition
                : 0,
            sheetColor: sheetColor,
            disableAnimations: MediaQuery.disableAnimationsOf(context),
            pageStyle: themeProv.pageStyle,
            onSelected: (start, end) {
              final text = TextExtractor.extractCached(
                chapter.id,
                chapter.content,
                kir: provider.currentKir,
              );
              if (end <= text.length) {
                _selStart = start;
                _selectedText = text.substring(start, end);
                _showToolbar();
              }
            },
            onSelectionCleared: _hideToolbarOnSelectionLost,
            // A collapsed selection means the handles are gone: the toolbar
            // acts on a selection that no longer exists, so it must go too.
            // Previously this only reset the hide timer, stranding the toolbar
            // until the user tapped it or guessed at empty space.
            onSelectionCollapsed: _hideToolbarOnSelectionLost,
            onChapterChanged: (index) {
              if (index != provider.currentIndex) {
                _provider?.navigateToChapter(index);
              }
            },
            onPositionChanged: (pos, charOffset, {required exact, pageEnd}) {
              _provider?.updateReadingOffset(charOffset);
              _armSnippetFocusIfNeeded();
              // Approximate chapter progress from character offset vs chapter length.
              final text = TextExtractor.extractCached(
                chapter.id,
                chapter.content,
                kir: provider.currentKir,
              );
              if (text.isNotEmpty) {
                _noteTextProgress(
                  (charOffset / text.length).clamp(0.0, 1.0),
                );
                if (pageEnd != null && pageEnd >= text.length - 1) {
                  unawaited(_maybeCelebrateChapter());
                }
              }
            },
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final themeProv = ref.watch(themeProvider);
    final provider = ref.watch(readerProvider);
    if (provider.loading || !_sessionReady) {
      return Scaffold(
        backgroundColor: themeProv.bgColor,
        body: const Center(child: CircularProgressIndicator()),
      );
    }
    if (provider.error != null || provider.currentChapter == null) {
      return Scaffold(
        backgroundColor: themeProv.bgColor,
        body: EmptyState(
          icon: AppIcons.alert,
          emoji: '⚠️',
          title: 'Content not available',
          subtitle: provider.error ?? 'This chapter could not be loaded.',
          primaryActionLabel: 'Back to library',
          onPrimaryAction: () => Navigator.pop(context),
        ),
      );
    }

    final book = provider.book!;
    final chapter = provider.currentChapter!;
    final progress = (provider.currentIndex + 1) / provider.chapters.length;
    final readingTime = _estimateReadingTime(chapter.content);
    final chrome = provider.currentKir == null ? null : provider.currentScene;
    // Prefer the active theme extension so the page sheet matches scaffold /
    // margins in every mode (light, dark, sepia, AMOLED).
    final pageBg = SceneChrome.pageBackground(
      chrome,
      context.colors.bg,
      userDark: themeProv.isDarkMode,
    );
    final pageDark =
        ThemeData.estimateBrightnessForColor(pageBg) == Brightness.dark;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: pageDark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
      child: Scaffold(
        backgroundColor: pageBg,
        body: Stack(
          children: [
            if (chrome != null &&
                (chrome.frostOverlayAlpha > 0 ||
                    chrome.ambientOverlayAlpha > 0))
              Positioned.fill(child: SceneChromeLayer(chrome: chrome)),
            Positioned.fill(
              child: Listener(
                behavior: HitTestBehavior.translucent,
                onPointerDown: _onReaderPointerDown,
                onPointerMove: _onReaderPointerMove,
                onPointerUp: _onReaderPointerUp,
                onPointerCancel: _onReaderPointerCancel,
                child: themeProv.pageStyle == PageStyle.page ||
                        themeProv.pageStyle == PageStyle.curl
                    ? _buildPageBody(
                        themeProv,
                        provider,
                        chapter,
                        sheetColor: pageBg,
                      )
                    : GestureDetector(
                        onHorizontalDragStart: _onHorizontalDragStart,
                        onHorizontalDragEnd: _onHorizontalDragEnd,
                        behavior: HitTestBehavior.opaque,
                        child: SheetSwitcher(
                          index: provider.currentIndex,
                          direction: _chapterSheetDirection,
                          sheetColor: pageBg,
                          disableAnimations: reduceMotion,
                          child: KeyedSubtree(
                            key: ValueKey('chapter-${chapter.id}'),
                            child: NotificationListener<ScrollStartNotification>(
                              onNotification: (notification) {
                                if (_toolbarVisible) {
                                  _hideToolbar();
                                  return true;
                                }
                                return false;
                              },
                              child: NotificationListener<ScrollUpdateNotification>(
                                onNotification: _onScrollNotification,
                                child: SingleChildScrollView(
                                  controller: _scrollController,
                                  primary: false,
                                  padding: _readingPadding(themeProv),
                                  child: Center(
                                    child: ConstrainedBox(
                                      constraints: BoxConstraints(
                                        maxWidth: themeProv.pageWidth,
                                      ),
                                      child: RepaintBoundary(
                                        child: ColoredBox(
                                          color: pageBg,
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                            Text(
                                              chapter.title,
                                              style:
                                                  AppType.reading(
                                                    fontSize:
                                                        themeProv.fontSize,
                                                    lineHeight:
                                                        themeProv.lineHeight,
                                                    color: context
                                                        .colors
                                                        .textTertiary,
                                                  ).copyWith(
                                                    fontStyle: FontStyle.italic,
                                                    fontWeight: FontWeight.w500,
                                                    letterSpacing: 0.1,
                                                  ),
                                            ),
                                            const SizedBox(height: 28),
                                            ListenableBuilder(
                                              listenable: Listenable.merge([
                                                _ttsProvider!,
                                                _focusCtrl,
                                              ]),
                                              builder: (_, _) {
                                                final doc =
                                                    TextExtractor.documentCached(
                                                      chapter.id,
                                                      chapter.content,
                                                      kir: provider.currentKir,
                                                    );
                                                return RichChapterBody(
                                                  document: doc,
                                                  themeProv: themeProv,
                                                  baseStyle: _readingStyle(
                                                    themeProv,
                                                  ),
                                                  brightness: Theme.of(
                                                    context,
                                                  ).brightness,
                                                  highlights: _highlights,
                                                  ttsActive:
                                                      _ttsProvider?.isActive ??
                                                      false,
                                                  ttsStart:
                                                      _ttsProvider
                                                          ?.currentSentenceOffset ??
                                                      0,
                                                  ttsEnd:
                                                      _ttsProvider
                                                          ?.currentSentenceEnd ??
                                                      0,
                                                  focusStart: _focusStart,
                                                  focusEnd: _focusEnd,
                                                  focusAlpha: _focusAlpha,
                                                  contentKey:
                                                      'content-$_highlightVersion-${chapter.id}',
                                                  textAlign:
                                                      themeProv.textAlign,
                                                  onSelectionChanged:
                                                      (selection) {
                                                        final content =
                                                            doc.plainText;
                                                        if (selection.end <=
                                                            content.length) {
                                                          _selStart =
                                                              selection.start;
                                                          _selectedText =
                                                              content.substring(
                                                                selection.start,
                                                                selection.end,
                                                              );
                                                          _showToolbar();
                                                        }
                                                      },
                                                  onSelectionCleared:
                                                      _hideToolbarOnSelectionLost,
                                                );
                                              },
                                            ),
                                          ],
                                        ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
              ),
            ),
            // Edge reading progress pill (ebook scroll + page modes).
            ValueListenableBuilder<int>(
              valueListenable: _progressTick,
              builder: (_, tick, _) => ReadingProgressPillOverlay(
                progress: _textProgress,
                enabled: ref.watch(textProgressPillPrefsProvider).enabled,
                placement: ref.watch(textProgressPillPrefsProvider).placement,
                activityTick: tick,
              ),
            ),
            // Top bar
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: ValueListenableBuilder<bool>(
                valueListenable: _showUI,
                builder: (_, showUI, _) => ListenableBuilder(
                  listenable: _ttsProvider!,
                  builder: (_, _) => ReaderTopBar(
                    bookTitle: book.title,
                    bookAuthor: book.author,
                    chapterTitle: chapter.title,
                    progress: progress,
                    visible: showUI,
                    onBack: () async {
                      _ttsProvider?.stop();
                      if (_provider != null) {
                        await _provider!.stopReadingTimer();
                      }
                      _didHandleBack = true;
                      if (context.mounted) Navigator.pop(context);
                    },
                    onSettings: () => ReaderSettingsSheet.show(context),
                    onTtsToggle: _toggleTts,
                    isTtsActive: _ttsProvider?.isActive ?? false,
                  ),
                ),
              ),
            ),

            // Bottom chapter bar. TTS is a separate overlay so bottom-mode
            // media can drop into this slot when chrome hides.
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: ValueListenableBuilder<bool>(
                valueListenable: _showUI,
                builder: (_, showUI, _) {
                  final showBar = showUI && !_toolbarVisible;
                  return ReaderBottomBar(
                    visible: showBar,
                    onChapters: () => _openChapters(
                      context,
                      ref.read(readerProvider.notifier),
                    ),
                    onPrevious: () => _goAdjacentChapter(next: false),
                    onNext: () => _goAdjacentChapter(next: true),
                    canGoNext:
                        provider.currentIndex < provider.chapters.length - 1,
                    canGoPrevious: provider.currentIndex > 0,
                    currentIndex: provider.currentIndex,
                    totalChapters: provider.chapters.length,
                    readingTimeRemaining: readingTime,
                  );
                },
              ),
            ),
            if (_ttsProvider != null)
              ValueListenableBuilder<bool>(
                valueListenable: _showUI,
                builder: (_, showUI, _) => TtsControlsOverlay(
                  provider: _ttsProvider!,
                  chromeVisible: showUI && !_toolbarVisible,
                ),
              ),

            // Selection toolbar overlay. Positioned must be a direct Stack
            // child — the pill used to wrap itself in Positioned, which broke
            // once the colour-picker Stack around it went away.
            if (_toolbarVisible)
              Positioned(
                left: 16,
                right: 16,
                bottom: 120,
                child: FadeTransition(
                  opacity: _toolbarCtrl,
                  child: SlideTransition(
                    position:
                        Tween<Offset>(
                          begin: const Offset(0, 0.3),
                          end: Offset.zero,
                        ).animate(
                          CurvedAnimation(
                            parent: _toolbarCtrl,
                            curve: AppMotion.standard,
                          ),
                        ),
                    child: ReaderSelectionToolbar(
                      selectedColor: themeProv.defaultHighlight,
                      onHighlight: (color) {
                        ref
                            .read(themeProvider.notifier)
                            .setDefaultHighlight(color);
                        _saveHighlight(color);
                      },
                      onRemove: _selectionOverlapsHighlight
                          ? _removeOverlappingHighlights
                          : null,
                      onNote: () {
                        _createSnippetFromSelection();
                      },
                      onCopy: () {
                        final text = _selectedText;
                        _hideToolbar();
                        if (text != null) unawaited(_copySelection(text));
                      },
                      onShare: () {
                        final text = _selectedText;
                        _hideToolbar();
                        if (text != null) unawaited(_shareSelection(text));
                      },
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _toggleTts() async {
    final tts = _ttsProvider;
    if (tts == null) return;
    await tts.loadPrefs();
    if (!mounted) return;

    if (tts.isActive) {
      if (tts.progressOffset > 0) {
        _provider?.updateReadingOffset(tts.progressOffset);
      }
      tts.stop();
      _ttsListening = false;
      return;
    }

    final shouldStart = await TtsSettingsSheet.show(
      context,
      tts,
      startOnClose: true,
    );
    if (!mounted || !shouldStart) return;
    await _startTtsFromScroll();
  }

  Future<void> _startTtsFromScroll() async {
    final tts = _ttsProvider;
    if (tts == null) return;
    final text = _currentText;
    if (text.isEmpty) return;
    final chapterId = _provider?.currentChapter?.id.toString();

    await tts.init(text, chapterId: chapterId);
    if (!mounted) return;

    // Prefer the reader's saved character offset (page + scroll modes).
    final stored = _provider?.readingOffsetFor(_provider!.currentIndex);
    if (stored != null && stored > 0 && tts.totalSentences > 0) {
      tts.seekToCharOffset(stored);
    } else if (_scrollReady &&
        tts.totalSentences > 0 &&
        _scrollController.position.maxScrollExtent > 0) {
      final ratio =
          (_scrollController.offset /
                  _scrollController.position.maxScrollExtent)
              .clamp(0.0, 1.0);
      final idx = (ratio * tts.totalSentences).round().clamp(
        0,
        tts.totalSentences - 1,
      );
      if (idx > 0) {
        tts.seekToSentence(idx);
      }
    }

    tts.playFromCurrent();
    _ttsListening = true;
    _prefetchNextChapterAudio();
  }

  TextStyle _readingStyle(ThemeState themeProv) {
    return ReadingSpans.style(themeProv, context.colors.textPrimary);
  }

  double _horizontalPadding(double maxWidth) {
    final screenWidth = MediaQuery.of(context).size.width;
    final leftover = (screenWidth - maxWidth) / 2;
    return leftover < 20 ? 20 : leftover;
  }

  /// Insets for the reading surface.
  ///
  /// Top and bottom are equal and large enough for either chrome bar, using
  /// [MediaQuery.viewPadding] (stable when system bars show/hide) so the page
  /// box does not resize on a chrome tap. Text fills everything between.
  EdgeInsets _readingPadding(ThemeState themeProv) {
    final mq = MediaQuery.of(context);
    final h = _horizontalPadding(themeProv.pageWidth);
    final v = readerVerticalChromeInset(mq.viewPadding);
    return EdgeInsets.fromLTRB(h, v, h, v);
  }

  String? _estimateReadingTime(String content) {
    final words = content.split(RegExp(r'\s+')).length;
    final mins = (words / 230).round();
    if (mins < 1) return null;
    return '$mins min left';
  }

  bool get _selectionOverlapsHighlight {
    final start = _selStart;
    final text = _selectedText;
    if (start == null || text == null || text.isEmpty) return false;
    return highlightsOverlapping(
      _highlights,
      start: start,
      end: start + text.length,
    ).isNotEmpty;
  }

  void _dismissSelectionUi() {
    _hideToolbar();
    _selectedText = null;
    _selStart = null;
    setState(() => _highlightVersion++);
    FocusScope.of(context).unfocus();
  }

  Future<void> _undoLastHighlightEdit() async {
    final edit = _highlightUndo;
    if (edit == null) return;
    _highlightUndo = null;
    final repos = ref.read(repositoriesProvider);
    final chapterId = _provider?.currentChapter?.id;
    try {
      if (edit.added != null) {
        await repos.books.deleteHighlight(edit.added!.id);
      }
      final restored = <Highlight>[];
      for (final h in edit.removed) {
        final id = await repos.books.insertHighlight(h);
        restored.add(
          Highlight(
            id: id,
            snippetId: h.snippetId,
            bookId: h.bookId,
            chapterId: h.chapterId,
            startOffset: h.startOffset,
            endOffset: h.endOffset,
            color: h.color,
            text: h.text,
            createdAt: h.createdAt,
            updatedAt: h.updatedAt,
          ),
        );
      }
      if (!mounted) return;
      final touchesCurrent =
          chapterId != null &&
          (edit.added?.chapterId == chapterId ||
              edit.removed.any((h) => h.chapterId == chapterId));
      if (!touchesCurrent) return;
      setState(() {
        if (edit.added != null) {
          _highlights.removeWhere((h) => h.id == edit.added!.id);
        }
        for (final h in restored) {
          if (_highlights.any((x) => x.id == h.id)) continue;
          _highlights.add(h);
        }
        _highlightVersion++;
      });
    } catch (e) {
      if (mounted) {
        StashToast.show(
          context,
          message: 'Failed: $e',
          icon: Icons.error_outline,
        );
      }
    }
  }

  Future<void> _removeOverlappingHighlights() async {
    final start = _selStart;
    final text = _selectedText;
    if (start == null || text == null || text.isEmpty) return;
    final overlapping = highlightsOverlapping(
      _highlights,
      start: start,
      end: start + text.length,
    );
    if (overlapping.isEmpty) return;
    final repos = ref.read(repositoriesProvider);
    try {
      for (final h in overlapping) {
        await repos.books.deleteHighlight(h.id);
      }
      _highlightUndo = (removed: List<Highlight>.of(overlapping), added: null);
      if (mounted) {
        setState(() {
          final ids = overlapping.map((h) => h.id).toSet();
          _highlights.removeWhere((h) => ids.contains(h.id));
        });
        StashToast.show(
          context,
          message: overlapping.length == 1
              ? 'Highlight removed'
              : 'Highlights removed',
          icon: Icons.format_color_reset,
          actionLabel: 'Undo',
          onAction: _undoLastHighlightEdit,
          duration: const Duration(seconds: 4),
        );
      }
    } catch (e) {
      if (mounted) {
        StashToast.show(
          context,
          message: 'Failed: $e',
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) _dismissSelectionUi();
    }
  }

  Future<void> _saveHighlight(String color) async {
    final p = _provider!;
    if (_selectedText == null || _selectedText!.trim().isEmpty) return;
    try {
      final repos = ref.read(repositoriesProvider);
      final ch = p.currentChapter;
      final contentStr = ch != null
          ? TextExtractor.extractCached(ch.id, ch.content, kir: p.currentKir)
          : '';
      final selected = _selectedText!.trim();
      int? startOff;
      if (ch != null && selected.isNotEmpty) {
        // Prefer the offsets the layout reported: a bare indexOf finds the
        // *first* occurrence, which is the wrong one whenever the selected
        // phrase repeats in the chapter. Searching forward from the reported
        // start also absorbs the leading whitespace that trim() removed.
        final exact = _selStart;
        final from = (exact != null && exact >= 0 && exact < contentStr.length)
            ? exact
            : 0;
        startOff = contentStr.indexOf(selected, from);
        if (startOff < 0) startOff = contentStr.indexOf(selected);
      }
      // Save ONLY to the highlights table, NOT to snippets.
      // Only "Snippet" creates a snippet row.
      if (p.book != null && ch != null && startOff != null && startOff >= 0) {
        final start = startOff;
        final bookId = p.book!.id;
        final chapterId = ch.id;
        final end = start + selected.length;
        final overlapping = highlightsOverlapping(
          _highlights,
          start: start,
          end: end,
        );
        for (final h in overlapping) {
          await repos.books.deleteHighlight(h.id);
        }
        final storedId = await repos.books.insertHighlight(
          Highlight(
            id: 0,
            bookId: bookId,
            chapterId: chapterId,
            startOffset: start,
            endOffset: end,
            color: color,
            text: selected,
          ),
        );
        final added = Highlight(
          id: storedId,
          bookId: bookId,
          chapterId: chapterId,
          startOffset: start,
          endOffset: end,
          color: color,
          text: selected,
        );
        _highlightUndo = (
          removed: List<Highlight>.of(overlapping),
          added: added,
        );
        if (mounted && _provider?.currentChapter?.id == chapterId) {
          setState(() {
            final ids = overlapping.map((h) => h.id).toSet();
            _highlights.removeWhere((h) => ids.contains(h.id));
            if (!_highlights.any((h) => h.id == storedId)) {
              _highlights.add(added);
            }
          });
        }
      }
      if (mounted) {
        StashToast.show(
          context,
          message: 'Marked',
          icon: Icons.format_color_fill,
          actionLabel: 'Undo',
          onAction: _undoLastHighlightEdit,
          duration: const Duration(seconds: 4),
        );
      }
    } catch (e) {
      if (mounted) {
        StashToast.show(
          context,
          message: 'Failed: $e',
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) _dismissSelectionUi();
    }
  }

  Future<void> _createSnippetFromSelection() async {
    if (_selectedText == null || _selectedText!.trim().isEmpty) return;
    final p = _provider!;
    final noteCtrl = TextEditingController();
    final themeProv = ref.read(themeProvider);
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: context.colors.bgElevated,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: AppSpacing.brXl,
          side: BorderSide(color: context.colors.border, width: 0.5),
        ),
        title: const Text('Save snippet'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: context.colors.accentMuted,
                borderRadius: AppSpacing.brMd,
              ),
              child: Text(
                _selectedText!,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: AppType.readingItalic(
                  fontSize: 14,
                  color: context.colors.textPrimary,
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: noteCtrl,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: 'Note (optional)',
                hintText: 'Add your thoughts…',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(
              'Cancel',
              style: TextStyle(color: context.colors.textSecondary),
            ),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(
              backgroundColor: context.colors.accent,
            ),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    _hideToolbar();
    if (saved != true) return;
    try {
      final snippetsProv = ref.read(snippetsProvider.notifier);
      final ch = p.currentChapter;
      final contentStr = ch != null
          ? TextExtractor.extractCached(ch.id, ch.content, kir: p.currentKir)
          : '';
      final selected = _selectedText?.trim() ?? '';
      int? startOff;
      if (ch != null && selected.isNotEmpty) {
        // Same reasoning as _saveHighlight: search forward from the offset the
        // layout reported so a repeated phrase resolves to the copy the reader
        // actually selected.
        final exact = _selStart;
        final from = (exact != null && exact >= 0 && exact < contentStr.length)
            ? exact
            : 0;
        startOff = contentStr.indexOf(selected, from);
        if (startOff < 0) startOff = contentStr.indexOf(selected);
      }
      final currPos = _scrollReady ? _scrollController.offset : null;
      await snippetsProv.createSnippet(
        text: selected,
        note: noteCtrl.text.trim().isNotEmpty ? noteCtrl.text.trim() : null,
        color: themeProv.defaultHighlight,
        sourceTitle: p.book?.title,
        sourceUrl: p.book?.sourceUrl,
        bookId: p.book?.id,
        chapterId: p.currentChapter?.id,
        scrollPosition: currPos,
        startOffset: startOff != null && startOff >= 0 ? startOff : null,
        endOffset: startOff != null && startOff >= 0
            ? startOff + selected.length
            : null,
      );
      if (mounted) {
        StashToast.show(
          context,
          message: 'Snippet saved',
          icon: Icons.bookmark_add,
        );
      }
    } catch (e) {
      if (mounted) {
        StashToast.show(
          context,
          message: 'Failed: $e',
          icon: Icons.error_outline,
        );
      }
    } finally {
      _selectedText = null;
      _selStart = null;
    }
  }

  void _openChapters(BuildContext context, ReaderNotifier provider) {
    if (provider.chapters.length <= 1) return;
    final book = provider.book;
    ChapterSheet.show(
      context,
      bookTitle: book?.title ?? 'Chapters',
      chapters: provider.chapters,
      currentIndex: provider.currentIndex,
      onSelect: (i) {
        provider.navigateToChapter(i);
        setState(() {
          _lastScrollOffset = 0;
          _showUI.value = true;
        });
      },
    );
  }
}
