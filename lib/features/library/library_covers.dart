import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart';

import '../../core/models/book.dart';
import '../../core/models/library_group.dart';
import '../../core/models/manga.dart';
import '../../core/services/app_storage.dart';
import '../../core/utils/image_cache.dart';
import '../../widgets/library_group_stack_card.dart';
import 'library_provider.dart';

/// Local thumbnail paths for the library manga covers.
///
/// The file name comes from the cover URL. Only files that exist are
/// returned: a null path lets [mangaCoverProvider] skip its own `existsSync`
/// check on every card build, and a missing thumb falls back to the network
/// cover. The checks run async, off the UI thread.
Future<Map<int, String?>> loadMangaThumbnails(Iterable<Manga> mangas) async {
  final appDir = await AppStorage.documents();
  final thumbDir = Directory('${appDir.path}/thumbnails');
  if (!await thumbDir.exists()) return const {};
  final entries = await Future.wait(
    mangas.map((manga) async {
      final url = manga.imageUrl;
      if (url == null || url.isEmpty) {
        return MapEntry<int, String?>(manga.id, null);
      }
      final hash = sha256.convert(utf8.encode(url)).toString();
      final path = '${thumbDir.path}/$hash.jpg';
      return MapEntry<int, String?>(
        manga.id,
        await File(path).exists() ? path : null,
      );
    }),
  );
  return {for (final entry in entries) entry.key: entry.value};
}

/// Cover slots for a group collage.
///
/// One implementation for the home rails, the section shelves and the
/// view-all screen so the three copies cannot drift apart.
List<GroupCoverSlot> groupCoverSlots(
  LibraryGroupInfo group, {
  required LibraryState provider,
  Map<int, String?> mangaThumbnails = const {},
  ImageProvider? Function(Book book)? bookCover,
  ImageProvider? Function(Manga manga)? mangaCover,
  int? maxSlots,
}) {
  final booksById = {for (final b in provider.books) b.id: b};
  final mangasById = {for (final m in provider.mangas) m.id: m};
  final members = maxSlots == null
      ? group.orderedMembers
      : group.orderedMembers.take(maxSlots);
  final slots = <GroupCoverSlot>[];
  for (final m in members) {
    if (m.isBook) {
      final book = booksById[m.itemId];
      if (book == null) continue;
      final ext = book.fileExtension.trim();
      slots.add(
        GroupCoverSlot(
          title: book.title,
          memberKey: m.memberKey,
          readingOrder: m.readingOrder,
          image: bookCover != null ? bookCover(book) : bookFileCover(book),
          badge: ext.isNotEmpty ? ext.toUpperCase() : null,
        ),
      );
    } else {
      final manga = mangasById[m.itemId];
      if (manga == null) continue;
      slots.add(
        GroupCoverSlot(
          title: manga.name,
          memberKey: m.memberKey,
          readingOrder: m.readingOrder,
          image: mangaCover != null
              ? mangaCover(manga)
              : mangaCoverProvider(
                  manga,
                  localThumbPath: mangaThumbnails[manga.id],
                ),
          badge: provider.isNovelManga(manga)
              ? 'Novel'
              : (provider.extensionNames[manga.sourceId] ?? manga.sourceId),
        ),
      );
    }
  }
  return slots;
}

/// Cover image for a stored ebook file, or null when it has no cover path.
ImageProvider? bookFileCover(Book book) {
  final path = book.coverPath;
  if (path == null || path.isEmpty) return null;
  // No existsSync here: a stale path is rare and the sync stat ran on every
  // card build. [FileImage] reports the miss to the card's error builder.
  return ResizeImage(FileImage(File(path)), width: kMangaCoverDecodeWidth);
}
