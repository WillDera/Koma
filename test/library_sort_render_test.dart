import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koma/core/models/book.dart';
import 'package:koma/core/models/manga.dart';
import 'package:koma/core/providers.dart';
import 'package:koma/features/library/library_filter_sheet.dart';
import 'package:koma/features/library/library_provider.dart';
import 'package:koma/features/library/library_query.dart';
import 'package:koma/features/library/library_section.dart';

LibraryState _sampleState() {
  final now = DateTime.now();
  return LibraryState(
    loading: false,
    displayMode: LibraryDisplayMode.simple,
    books: [
      Book(
        id: 1,
        title: 'Alpha',
        author: 'Zed',
        source: 'local',
        filePath: '/a.epub',
        fileExtension: 'epub',
        createdAt: now,
      ),
      Book(
        id: 2,
        title: 'Zulu',
        author: 'Amy',
        source: 'local',
        filePath: '/z.epub',
        fileExtension: 'epub',
        createdAt: now,
      ),
    ],
    mangas: [
      Manga(
        id: 3,
        name: 'Bravo',
        url: 'https://example.com/bravo',
        sourceId: 'src',
        createdAt: now,
        updatedAt: now,
      ),
      Manga(
        id: 4,
        name: 'Yankee',
        url: 'https://example.com/yankee',
        sourceId: 'src',
        createdAt: now,
        updatedAt: now,
      ),
    ],
  );
}

class _FakeLibrary extends LibraryNotifier {
  _FakeLibrary(this._initial);
  final LibraryState _initial;

  @override
  LibraryState build() => _initial;
}

void main() {
  testWidgets('the rendered library list follows the type order choice',
      (tester) async {
    final container = ProviderContainer(
      overrides: [
        libraryProvider.overrideWith(() => _FakeLibrary(_sampleState())),
      ],
    );
    addTearDown(container.dispose);
    late WidgetRef widgetRef;

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Consumer(
            builder: (context, ref, _) {
              widgetRef = ref;
              final items = ref.watch(libraryVisibleProvider).simpleItems;
              return Scaffold(
                body: ListView(
                  children: [
                    for (final item in items)
                      Text(item.isBook ? item.book!.title : item.manga!.name),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );

    List<String> rendered() => [
          for (final text in tester.widgetList<Text>(find.byType(Text)))
            text.data ?? '',
        ]..removeWhere((t) => t.isEmpty);

    expect(rendered(), ['Alpha', 'Bravo', 'Yankee', 'Zulu']);

    final context = tester.element(find.byType(Scaffold));
    showLibraryFilterSheet(
      context,
      widgetRef,
      section: LibrarySection.books,
      simple: true,
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Sort'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Ebooks first'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ebooks first'));
    await tester.pumpAndSettle();

    // Close the sheet so the list is back on screen.
    Navigator.of(context).pop();
    await tester.pumpAndSettle();

    expect(
      container.read(libraryProvider).typePriority,
      LibraryTypePriority.ebooks,
    );
    expect(rendered(), ['Alpha', 'Zulu', 'Bravo', 'Yankee']);
  });
}
