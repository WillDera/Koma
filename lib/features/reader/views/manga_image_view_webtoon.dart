import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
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
  final ScrollOffsetController scrollOffsetController;

  const MangaImageViewWebtoon({
    super.key,
    required this.props,
    required this.itemScrollController,
    required this.itemPositionsListener,
    required this.scrollOffsetController,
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
    final onHeight = props.onItemHeightChanged;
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
      scrollOffsetController: scrollOffsetController,
      scrollDirection: Axis.vertical,
      itemCount: pages.length + 1, // +1 for bottom spacer
      // Build eight screens beyond the viewport (the package defaults to
      // two). Mangayomi uses pagePreloadAmount * 2, which is twelve screens by
      // default; eight keeps a long chapter warm without holding every strip
      // decoded. Strips in that window decode and get their real height
      // before they reach the screen, so a fast scroll never meets a strip
      // that is still a placeholder. Decoding is at display width, so the
      // memory stays modest.
      minCacheExtent: MediaQuery.sizeOf(context).height * 8,
      // Same physics as mangayomi's webtoon list, so a fling stops at the
      // end of the content instead of bouncing and shifting the scroll offset.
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
        // Key by chapter and page number, not by flat index: a chapter
        // prepended above shifts every flat index, and index keys remount the
        // whole visible list (lost scroll anchor, reloaded strips).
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
              onImageLoaded: () => props.onPageImageLoaded?.call(index),
            ),
          ),
        );
        if (gap > 0) {
          image = Padding(
            padding: EdgeInsets.only(bottom: gap),
            child: image,
          );
        }
        // Surface layout-height changes (placeholder → decoded strip) so the
        // reader can re-anchor scroll when content above the viewport changes
        // size. Notification fires mid-layout; the report itself is deferred
        // to the next frame so we never jumpTo during layout.
        if (onHeight != null) {
          image = _HeightReporter(
            index: index,
            onHeightChanged: onHeight,
            child: image,
          );
        }
        return image;
      },
      ),
    );
  }
}

/// Invokes [onHeightChanged] (post-frame) with the height *delta* whenever
/// its child's layout height changes. Never reports the initial layout.
class _HeightReporter extends SingleChildRenderObjectWidget {
  final int index;
  final void Function(int index, double heightDelta) onHeightChanged;

  const _HeightReporter({
    required this.index,
    required this.onHeightChanged,
    required Widget child,
  }) : super(child: child);

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderHeightReporter(index: index, onHeightChanged: onHeightChanged);
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderHeightReporter renderObject,
  ) {
    renderObject
      ..index = index
      ..onHeightChanged = onHeightChanged;
  }
}

class _RenderHeightReporter extends RenderProxyBox {
  int index;
  void Function(int index, double heightDelta) onHeightChanged;
  double? _lastHeight;

  _RenderHeightReporter({required this.index, required this.onHeightChanged});

  @override
  void performLayout() {
    super.performLayout();
    final h = size.height;
    final prev = _lastHeight;
    if (prev != null && h != prev) {
      final i = index;
      final delta = h - prev;
      final cb = onHeightChanged;
      // Defer past the layout phase — mutating scroll during layout is illegal.
      SchedulerBinding.instance.addPostFrameCallback((_) => cb(i, delta));
    }
    _lastHeight = h;
  }
}
