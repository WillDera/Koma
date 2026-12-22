import 'package:flutter/material.dart';
import 'package:positioned_sliver_list/positioned_list.dart';

import '../reader_settings_sheet.dart';
import '../widgets/transition_view_vertical.dart';
import 'reader_page_image.dart';
import 'reader_view_props.dart';

/// Continuous vertical reader (webtoon / long-strip / long-strip-with-gaps).
///
/// Mirrors Mihon's RecyclerView webtoon viewer: a single vertical list where
/// each strip sizes itself from the decoded image, and the list keeps the
/// visible strip in place when a strip above it changes height. That
/// correction happens during layout, so an active fling keeps its momentum.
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
    final initialIndex = props.initialScrollIndex ?? 0;

    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification is ScrollStartNotification &&
            notification.dragDetails != null) {
          props.onUserScroll?.call();
        }
        return false;
      },
      child: ScrollablePositionedList.builder(
        // Open directly on the saved page, so the first layout never sits at
        // the top and reports index 0 over the restored position.
        initialScrollIndex: initialIndex,
        itemScrollController: itemScrollController,
        itemPositionsListener: itemPositionsListener,
        scrollDirection: Axis.vertical,
        itemCount: pages.length + 1, // +1 for bottom spacer
        // Build eight screens beyond the viewport (the package defaults to
        // two). Mangayomi uses pagePreloadAmount * 2, which is twelve screens
        // by default; eight keeps a long chapter warm without holding every
        // strip decoded. Strips in that window decode and get their real
        // height before they reach the screen, so a fast scroll never meets a
        // strip that is still a placeholder. Decoding is at display width, so
        // the memory stays modest.
        minCacheExtent: MediaQuery.sizeOf(context).height * 8,
        // Same physics as mangayomi's webtoon list, so a fling stops at the
        // end of the content instead of bouncing and shifting the scroll
        // offset.
        physics: const ClampingScrollPhysics(),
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
          // Key by chapter and page number, not by flat index, so a page
          // keeps its strip state across rebuilds and only a retried strip
          // remounts.
          Widget image = KeyedSubtree(
            key: ValueKey(
              'page-${page.chapter?.id ?? 0}-${page.index}'
              '-r${props.pageRetryTokens[index] ?? 0}',
            ),
            child: GestureDetector(
              onTap: props.onToggleToolbar,
              onLongPress: () => props.onLongPressAt(index),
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
      ),
    );
  }
}
