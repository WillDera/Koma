import 'dart:io';

import 'package:flutter/material.dart';

import '../models/manga.dart';
import 'cached_network.dart';
import 'custom_extended_image_provider.dart';

/// Decode width (physical px) for manga covers shown in library grids,
/// rails, and group stacks. One shared width → one [ImageCache] key per
/// cover no matter which surface displays it, so scrolling between rails
/// and the grid never re-decodes.
const int kMangaCoverDecodeWidth = 240;

/// Returns an [ImageProvider] for a cover URL decoded at thumbnail size.
///
/// - Local / `file://` paths → [FileImage] (CBZ covers).
/// - Network URLs → [CustomExtendedNetworkImageProvider] (+ optional resize).
///
/// Usage: `Image(image: cachedCover(url), fit: BoxFit.cover)`
ImageProvider cachedCover(
  String url, {
  Map<String, String>? headers,
  int? width,
  int? height,
}) {
  // Local CBZ / file covers: never send these through the network provider.
  if (isLocalCoverPath(url)) {
    final fileImage = FileImage(File(localCoverFsPath(url)));
    if (width != null || height != null) {
      return ResizeImage(fileImage, width: width, height: height);
    }
    return ResizeImage(fileImage, width: kMangaCoverDecodeWidth);
  }

  // Network: keep the previous sized-thumbnail path (ResizeImage + custom
  // network provider). Wrapping [ExtendedResizeImage] in [ResizeImage] broke
  // remote manga covers in history / lists.
  if (width != null || height != null) {
    return ResizeImage(
      CustomExtendedNetworkImageProvider(
        url,
        headers: headers,
        showCloudFlareError: true,
      ),
      width: width,
      height: height,
    );
  }
  // Default: same decode width as manga cards so grid/rails/list share
  // one cache entry instead of thrashing between full-res and thumbs.
  return ResizeImage(
    CustomExtendedNetworkImageProvider(
      url,
      headers: headers,
      showCloudFlareError: true,
    ),
    width: kMangaCoverDecodeWidth,
  );
}

/// Prefer custom cover → cached thumbnail → [Manga.imageUrl] (local or remote).
///
/// All paths decode at [kMangaCoverDecodeWidth] so every surface shares a
/// single [ImageCache] entry per cover.
ImageProvider? mangaCoverProvider(
  Manga manga, {
  String? localThumbPath,
  Map<String, String>? headers,
}) {
  // No existsSync here: the sync stat ran on every card build. A missing
  // file is reported to the Image error builder instead.
  final custom = manga.customCoverPath?.trim();
  if (custom != null && custom.isNotEmpty) {
    return ResizeImage(FileImage(File(custom)), width: kMangaCoverDecodeWidth);
  }
  final thumb = localThumbPath?.trim();
  if (thumb != null && thumb.isNotEmpty) {
    return ResizeImage(FileImage(File(thumb)), width: kMangaCoverDecodeWidth);
  }
  final url = manga.imageUrl?.trim();
  if (url == null || url.isEmpty) return null;
  return cachedCover(url, headers: headers);
}
