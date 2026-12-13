import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koma/core/providers.dart';
import 'package:koma/features/library/library_filter_sheet.dart';
import 'package:koma/features/library/library_provider.dart';
import 'package:koma/features/library/library_query.dart';
import 'package:koma/features/library/library_section.dart';

/// Regression: with a 62% sheet the sort rows sat in the system gesture bar
/// and the type order rows sat below the screen, so taps did nothing. Sort
/// and type order now live on their own page of the sheet.
void main() {
  testWidgets('sort and type order are tappable on a half-height sheet',
      (tester) async {
    tester.view.physicalSize = const Size(360 * 3, 640 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    late WidgetRef widgetRef;

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Consumer(
            builder: (context, ref, _) {
              widgetRef = ref;
              return const Scaffold(body: SizedBox.expand());
            },
          ),
        ),
      ),
    );

    final context = tester.element(find.byType(Scaffold));
    unawaited(
      showLibraryFilterSheet(
        context,
        widgetRef,
        section: LibrarySection.books,
        simple: true,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Sort'));
    await tester.pumpAndSettle();

    // The first sort row must be tappable without any scrolling.
    await tester.tap(find.text('Author'));
    await tester.pumpAndSettle();
    expect(container.read(libraryQueryProvider).sort, LibrarySortType.author);

    await tester.drag(find.byType(LibraryFilterSheet), const Offset(0, -120));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ebooks first'));
    await tester.pumpAndSettle();
    expect(
      container.read(libraryProvider).typePriority,
      LibraryTypePriority.ebooks,
    );
  });
}
