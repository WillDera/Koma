import 'dart:io';

import 'package:flutter/material.dart';

import '../../../core/utils/custom_extended_image_provider.dart';
import '../../../widgets/page_download_meter.dart';
import '../models/page_data.dart';

/// Shared image renderer for a single manga page. Used by both the paged
/// and webtoon views so image loading, local-file vs network handling,
/// and the loading/error placeholders stay identical across modes.
///
/// [webtoon] mode uses `BoxFit.contain` at full width with a 16:9
/// placeholder box (matching mangayomi's ImageViewWebtoon); paged mode
/// fills the viewport and honors [cropBorders].
class ReaderPageImage extends StatelessWidget {
  final PageData page;
  final bool webtoon;
  final bool cropBorders;
  final VoidCallback? onRetry;

  const ReaderPageImage({
    super.key,
    required this.page,
    this.webtoon = false,
    this.cropBorders = false,
    this.onRetry,
  });

  Widget _loadingMeter(ImageChunkEvent? progress, {required bool webtoonBox}) {
    final meter = PageDownloadMeter(
      cumulativeBytes: progress?.cumulativeBytesLoaded ?? 0,
      expectedTotalBytes: progress?.expectedTotalBytes,
    );
    if (!webtoonBox) return meter;
    return AspectRatio(aspectRatio: 16 / 9, child: meter);
  }

  @override
  Widget build(BuildContext context) {
    final imgUrl = page.imageUrl;
    final localPath = page.localPath;

    if (webtoon) {
      // Decode at display width, not source width. Long-strip sources often
      // ship retina/wide bitmaps; pinning full-res frames in the 64 MiB
      // ImageCache makes scrolling a chapter progressively hitchier. Height
      // scales with aspect ratio (no upscaling — ResizeImage default).
      final decodeWidth =
          (MediaQuery.sizeOf(context).width *
                  MediaQuery.devicePixelRatioOf(context))
              .round();

      // Prefer on-disk pages (downloaded chapters) — must check before the
      // empty-URL guard so offline reading does not render as broken.
      if (localPath != null && localPath.isNotEmpty) {
        return Image(
          image: ResizeImage(FileImage(File(localPath)), width: decodeWidth),
          key: ValueKey('p${page.chapter?.id ?? 0}-${page.index}-local'),
          fit: BoxFit.contain,
          width: double.infinity,
          errorBuilder: (_, _, _) => _brokenBox(),
        );
      }
      if (imgUrl.isEmpty) return _brokenBox();
      return Image(
        image: ResizeImage(
          CustomExtendedNetworkImageProvider(
            imgUrl,
            headers: page.headers,
            cacheMaxAge: const Duration(days: 7),
            imageCacheFolderName: 'cacheimagemanga',
            showCloudFlareError: true,
          ),
          width: decodeWidth,
        ),
        key: ValueKey('p${page.chapter?.id ?? 0}-${page.index}'),
        fit: BoxFit.contain,
        width: double.infinity,
        loadingBuilder: (_, child, progress) => progress != null
            ? _loadingMeter(progress, webtoonBox: true)
            : child,
        errorBuilder: (_, _, _) => _retryColumn(),
      );
    }

    // Paged mode
    final fit = cropBorders ? BoxFit.cover : BoxFit.contain;
    if (page.localPath != null) {
      return Image.file(
        File(page.localPath!),
        fit: fit,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (_, _, _) => _retryColumn(),
      );
    }
    return Image(
      image: CustomExtendedNetworkImageProvider(
        page.imageUrl,
        headers: page.headers,
        cacheMaxAge: const Duration(days: 7),
        imageCacheFolderName: 'cacheimagemanga',
        showCloudFlareError: true,
      ),
      fit: fit,
      width: double.infinity,
      height: double.infinity,
      loadingBuilder: (_, child, progress) => progress != null
          ? _loadingMeter(progress, webtoonBox: false)
          : child,
      errorBuilder: (_, _, _) => _retryColumn(),
    );
  }

  Widget _brokenBox() => _retryColumn();

  Widget _retryColumn() => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.broken_image, color: Colors.white38, size: 48),
        const SizedBox(height: 8),
        TextButton.icon(
          onPressed: onRetry,
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          icon: const Icon(Icons.refresh, color: Colors.white54),
          label: const Text(
            'Reload image',
            style: TextStyle(color: Colors.white54),
          ),
        ),
      ],
    ),
  );
}
