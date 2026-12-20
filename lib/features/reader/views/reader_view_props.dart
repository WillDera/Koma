import 'package:flutter/material.dart';

import '../models/page_data.dart';
import '../reader_settings_sheet.dart';

/// Immutable bundle of everything the extracted reader view widgets need
/// from the parent [MangaReaderScreen] state: the page list, the active
/// [ReaderSettings], the shared controllers, and the callback surface.
///
/// This is the seam that let the 1200-LOC reader split into per-mode view
/// widgets (mangayomi's image_view_paged / image_view_webtoon shape)
/// without the views reaching back into private State fields.
class ReaderViewProps {
  final List<PageData> pages;
  final ReaderSettings settings;

  /// Notifier holding the current flat page index (drives page indicator).
  final ValueNotifier<int> currentPage;

  // ── Callbacks into the parent state ──────────────────────────────
  final ValueChanged<int> onPageChanged;
  final ValueChanged<int> onGoToPage;
  final VoidCallback onToggleToolbar;
  /// Long press on page [index]. The press must act on that page, not on
  /// whichever page the indicator says is current (in strip modes the top
  /// visible page is often one or two above the pressed strip).
  final ValueChanged<int> onLongPressAt;
  final ValueChanged<int> onRetryPage;

  /// Bumped per-page when the user taps Reload so image widgets remount.
  final Map<int, int> pageRetryTokens;

  /// Reports a webtoon item's layout height *delta* after it changes (e.g.
  /// the 16:9 loading placeholder swapping for a full-height strip). Used to
  /// compensate scroll offset when content *above* the viewport resizes.
  final void Function(int index, double heightDelta)? onItemHeightChanged;

  /// Flat index the continuous list should open on when a chapter resumes
  /// (null starts at the top). Mirrors mangayomi's
  /// `ImageViewWebtoon.initialScrollIndex`.
  final int? initialScrollIndex;

  /// Called when the user starts dragging the continuous list, so the reader
  /// knows the restored position is no longer held.
  final VoidCallback? onUserScroll;

  /// Called with the flat index of a strip once its image is decoded. The
  /// reader re-anchors a pending resume there, because strips above the
  /// target settle from placeholder height and can shift the offsets.
  final ValueChanged<int>? onPageImageLoaded;

  const ReaderViewProps({
    required this.pages,
    required this.settings,
    required this.currentPage,
    required this.onPageChanged,
    required this.onGoToPage,
    required this.onToggleToolbar,
    required this.onLongPressAt,
    required this.onRetryPage,
    this.pageRetryTokens = const {},
    this.onItemHeightChanged,
    this.initialScrollIndex,
    this.onUserScroll,
    this.onPageImageLoaded,
  });
}
