import 'package:flutter/material.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import '../reader_settings_sheet.dart';
import '../widgets/transition_view_vertical.dart';
import 'reader_page_image.dart';
import 'reader_view_props.dart';

/// Continuous vertical reader (webtoon / long-strip / long-strip-with-gaps).
///
/// Mirrors mangayomi's `image_view_webtoon.dart`: a
/// [ScrollablePositionedList] with a large `minCacheExtent` for seamless
/// prefetch, rendering [TransitionViewVertical] for chapter separators and
/// [ReaderPageImage] for real pages. Scroll position + chapter-boundary
/// detection stay in the parent state via the shared [ItemPositionsListener].
class MangaImageViewWebtoon extends StatelessWidget {
  final ReaderViewProps props;
  final ItemScrollController itemScrollController;
  final ItemPositionsListener itemPositionsListener;

  const MangaImageViewWebtoon({
    super.key,
    required this.props,
    required this.itemScrollController,
    required this.itemPositionsListener,
  });

  @override
  Widget build(BuildContext context) {
    final pages = props.pages;
    final mode = props.settings.readingMode;
    final isWebtoonLayout =
        mode == ReadingMode.webtoon ||
        mode == ReadingMode.longStrip ||
        mode == ReadingMode.longStripWithGaps;
    final gap = mode == ReadingMode.longStripWithGaps ? 6.0 : 0.0;

    return ScrollablePositionedList.builder(
      itemScrollController: itemScrollController,
      itemPositionsListener: itemPositionsListener,
      scrollDirection: Axis.vertical,
      itemCount: pages.length + 1, // +1 for bottom spacer
      // Bound how many off-screen strips stay mounted. Each live page pins a
      // decoded bitmap in ImageCache (live images resist LRU eviction), so a
      // deep cache extent lets a long chapter accumulate memory as you scroll.
      // 600 ≈ 1–2 screen heights of prefetch — enough for seamless flings
      // without holding a dozen strips alive.
      minCacheExtent: 600,
      itemBuilder: (context, index) {
        if (index >= pages.length) {
          return const SizedBox(height: 200); // bottom spacer
        }
        final page = pages[index];
        if (page.isTransitionPage) {
          return TransitionViewVertical(
            data: page,
            readerMode: props.settings.readingMode,
          );
        }
        Widget image = KeyedSubtree(
          key: ValueKey(
            'webtoon-$index-r${props.pageRetryTokens[index] ?? 0}',
          ),
          child: GestureDetector(
            onTap: props.onToggleToolbar,
            onLongPress: props.onLongPress,
            behavior: HitTestBehavior.opaque,
            child: ReaderPageImage(
              page: page,
              webtoon: isWebtoonLayout,
              onRetry: () => props.onRetryPage(index),
            ),
          ),
        );
        if (gap > 0) {
          image = Padding(
            padding: EdgeInsets.only(bottom: gap),
            child: image,
          );
        }
        return image;
      },
    );
  }
}
