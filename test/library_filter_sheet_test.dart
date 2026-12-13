import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koma/core/providers.dart';
import 'package:koma/features/library/library_provider.dart';
import 'package:koma/features/library/library_query.dart';
import 'package:koma/features/library/library_filter_sheet.dart';
import 'package:koma/features/library/library_section.dart';

void main() {
  testWidgets('sort and type order options update app state', (tester) async {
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

    expect(container.read(libraryQueryProvider).sort, LibrarySortType.alphabetical);

    await tester.tap(find.text('Sort'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Author'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Author'));
    await tester.pumpAndSettle();
    expect(
      container.read(libraryQueryProvider).sort,
      LibrarySortType.author,
      reason: 'tapping Author should change the sort',
    );
    expect(
      tester
          .widget<SortOption>(find.widgetWithText(SortOption, 'Author'))
          .selected,
      isTrue,
      reason: 'the sheet should show Author as the selected sort',
    );

    await tester.tap(find.text('Ebooks first'));
    await tester.pumpAndSettle();
    expect(
      container.read(libraryProvider).typePriority,
      LibraryTypePriority.ebooks,
      reason: 'tapping Ebooks first should change the type order',
    );
  });
}
