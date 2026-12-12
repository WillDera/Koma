import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../core/providers.dart';
import 'router.dart';

export 'book_navigation_policy.dart';

/// Opens the book detail page from any surface: library, history, search,
/// recommendations, the continue widget.
///
/// Pass [ref] so the title is remembered as recently opened. Callers without
/// a provider scope (background services) can omit it.
void openBookDetail(BuildContext context, int bookId, {WidgetRef? ref}) {
  ref?.read(libraryProvider.notifier).noteOpened('b:$bookId');
  context.pushNamed(
    Routes.bookDetail,
    pathParameters: {'id': '$bookId'},
    extra: (bookId: bookId),
  );
}

/// Opens the existing reader with an optional real persisted chapter target.
void openBookReader(
  BuildContext context, {
  required int bookId,
  int? chapterId,
  String? fileExtension,
  int? initialPage,
}) {
  if (fileExtension?.toLowerCase() == 'pdf') {
    context.pushNamed(
      Routes.pdfReader,
      extra: (bookId: bookId, initialPage: initialPage),
    );
    return;
  }
  context.pushNamed(
    Routes.reader,
    extra:
        (
              bookId: bookId,
              snippetChapterId: chapterId,
              snippetScrollOffset: null,
              snippetStartOffset: null,
              snippetEndOffset: null,
            )
            as ReaderArgs,
  );
}
