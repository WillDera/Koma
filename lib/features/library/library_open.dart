import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/models/manga.dart';
import '../../router/book_navigation.dart';
import '../../router/router.dart';

/// Open a stored book from any library surface, and remember it as recently
/// opened so simple mode can pin it.
void openLibraryBook(WidgetRef ref, BuildContext context, int bookId) {
  openBookDetail(context, bookId, ref: ref);
}

/// Open a manga detail page from any library surface. Viewing details does
/// not pin the title; the reader screens do that when reading starts.
void openLibraryManga(WidgetRef ref, BuildContext context, Manga manga) {
  context.pushNamed(
    Routes.mangaDetail,
    extra:
        (
              sourceId: manga.sourceId,
              url: manga.url,
              title: manga.name,
              manga: manga,
              memo: manga.memo,
            )
            as MangaDetailArgs,
  );
}
