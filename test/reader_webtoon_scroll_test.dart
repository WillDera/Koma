import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:positioned_sliver_list/positioned_list.dart';

/// Regression: an upward fling in the webtoon list must keep its momentum
/// when a strip above the viewport changes height while it loads. The list
/// anchors the visible strip during layout, so no scroll jump is needed and
/// the fling activity is not canceled.
void main() {
  testWidgets('upward fling keeps going when a strip above grows',
      (tester) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final growAbove = ValueNotifier<bool>(false);
    addTearDown(growAbove.dispose);
    const itemHeight = 200.0;
    final positionsListener = ItemPositionsListener.create();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ScrollablePositionedList.builder(
            itemPositionsListener: positionsListener,
            initialScrollIndex: 10,
            minCacheExtent: 1200,
            physics: const ClampingScrollPhysics(),
            itemCount: 30,
            itemBuilder: (context, index) {
              // Item 8 sits just above the viewport when item 10 is at the top.
              if (index == 8) {
                return ValueListenableBuilder<bool>(
                  valueListenable: growAbove,
                  builder: (context, grown, _) => SizedBox(
                    height: grown ? 600 : itemHeight,
                    child: Text('Item $index'),
                  ),
                );
              }
              return SizedBox(
                height: itemHeight,
                child: Text('Item $index'),
              );
            },
          ),
        ),
      ),
    );
    await tester.pump();

    final scrollable = tester.state<ScrollableState>(
      find.byType(Scrollable).first,
    );
    final position = scrollable.position;
    expect(position.pixels, closeTo(2000, 1));

    // Fling toward earlier strips (drag finger down).
    await tester.fling(
      find.byType(ScrollablePositionedList),
      const Offset(0, 150),
      1500,
    );
    await tester.pump(const Duration(milliseconds: 16));

    final before = positionsListener.itemPositions.value.toList()
      ..sort((a, b) => a.itemLeadingEdge.compareTo(b.itemLeadingEdge));
    final topBefore = before.first;

    // A strip above the visible one finishes loading and grows.
    growAbove.value = true;
    await tester.pump(const Duration(milliseconds: 16));

    // The visible strip stays at the top. Its edge moves only by the ongoing
    // fling, not by the 400 px growth of the strip above it.
    final after = positionsListener.itemPositions.value.toList()
      ..sort((a, b) => a.itemLeadingEdge.compareTo(b.itemLeadingEdge));
    final topAfter = after.first;
    expect(topAfter.index, topBefore.index);
    expect(
      (topAfter.itemLeadingEdge - topBefore.itemLeadingEdge).abs(),
      lessThan(0.1),
    );

    // The fling is still moving the list.
    final pixelsAtGrowth = position.pixels;
    expect(position.activity is BallisticScrollActivity, isTrue);
    await tester.pump(const Duration(milliseconds: 50));
    expect(position.pixels, lessThan(pixelsAtGrowth));
  });
}
