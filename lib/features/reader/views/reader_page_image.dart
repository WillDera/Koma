import 'dart:io';

import 'package:flutter/material.dart';

import '../../../core/utils/custom_extended_image_provider.dart';
import '../../../widgets/page_download_meter.dart';
import '../models/page_data.dart';

/// Shared image renderer for a single manga page. Used by both the paged
/// and webtoon views so image loading, local-file vs network handling,
/// and the loading/error placeholders stay identical across modes.
///
/// Strip mode sizes each page from the decoded image itself (see
/// [WebtoonStripFrame]) so a strip does not change height after it is on screen.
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

  Widget _loadingMeter(ImageChunkEvent? progress) {
    return PageDownloadMeter(
      cumulativeBytes: progress?.cumulativeBytesLoaded ?? 0,
      expectedTotalBytes: progress?.expectedTotalBytes,
    );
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
        return WebtoonStripFrame(
          provider: ResizeImage(FileImage(File(localPath)), width: decodeWidth),
          onRetry: onRetry,
        );
      }
      if (imgUrl.isEmpty) return _brokenBox();
      return WebtoonStripFrame(
        provider: ResizeImage(
          CustomExtendedNetworkImageProvider(
            imgUrl,
            headers: page.headers,
            cacheMaxAge: const Duration(days: 7),
            imageCacheFolderName: 'cacheimagemanga',
            showCloudFlareError: true,
          ),
          width: decodeWidth,
        ),
        onRetry: onRetry,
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
      loadingBuilder: (_, child, progress) =>
          progress != null ? _loadingMeter(progress) : child,
      errorBuilder: (_, _, _) => _retryColumn(),
    );
  }

  Widget _brokenBox() => _retryColumn();

  Widget _retryColumn() => _ReloadColumn(onRetry: onRetry);
}

/// Broken-image placeholder with a reload action, shared by paged renders and
/// strip frames so a failed page always offers the same way out.
class _ReloadColumn extends StatelessWidget {
  final VoidCallback? onRetry;

  const _ReloadColumn({this.onRetry});

  @override
  Widget build(BuildContext context) {
    return Center(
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
}

/// One strip of a continuous chapter, sized from the decoded image.
///
/// A plain `Image` has no height until its first frame arrives, so a strip
/// was laid out at a guess height, then grew to thousands of pixels while the
/// reader was already on it. That resize is what makes a fast scroll skip
/// pages: everything below the strip is pushed down and the scroll offset no
/// longer points where it did. Mangayomi avoids this by decoding the image
/// dimensions before it shows the strip; here the same is done by listening to
/// the image stream, which normally completes inside the prefetch window
/// before the strip ever reaches the screen.
///
/// Public so a widget test can pump it with a fake [ImageProvider].
class WebtoonStripFrame extends StatefulWidget {
  final ImageProvider provider;
  final VoidCallback? onRetry;

  const WebtoonStripFrame({required this.provider, this.onRetry});

  @override
  State<WebtoonStripFrame> createState() => WebtoonStripFrameState();
}

class WebtoonStripFrameState extends State<WebtoonStripFrame> {
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ImageChunkEvent? _progress;

  /// width / height of the decoded frame. Null until the image is decoded.
  double? _aspect;

  /// Set when the image provider reports an error, so the strip shows the
  /// Reload button instead of an endless placeholder.
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(WebtoonStripFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.provider != widget.provider) {
      _detach();
      _aspect = null;
      _progress = null;
      _failed = false;
      _resolve();
    }
  }

  void _resolve() {
    final stream = widget.provider.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (info, _) {
        if (!mounted) return;
        final height = info.image.height;
        if (height <= 0) return;
        final aspect = info.image.width / height;
        if (_aspect != aspect) setState(() => _aspect = aspect);
      },
      onChunk: (event) {
        if (!mounted) return;
        setState(() => _progress = event);
      },
      onError: (_, _) {
        if (!mounted) return;
        setState(() => _failed = true);
      },
    );
    stream.addListener(listener);
    _stream = stream;
    _listener = listener;
  }

  void _detach() {
    if (_stream != null && _listener != null) {
      _stream!.removeListener(_listener!);
    }
    _stream = null;
    _listener = null;
  }

  @override
  void dispose() {
    _detach();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) return _ReloadColumn(onRetry: widget.onRetry);
    final aspect = _aspect;
    if (aspect == null || aspect <= 0) {
      // Reserve about one screen while the strip downloads. A 16:9 box is far
      // shorter than a real panel, so every arrival grew the list by
      // thousands of pixels.
      return SizedBox(
        height: MediaQuery.sizeOf(context).height,
        child: PageDownloadMeter(
          cumulativeBytes: _progress?.cumulativeBytesLoaded ?? 0,
          expectedTotalBytes: _progress?.expectedTotalBytes,
        ),
      );
    }
    return AspectRatio(
      aspectRatio: aspect,
      child: Image(
        image: widget.provider,
        fit: BoxFit.contain,
        width: double.infinity,
        errorBuilder: (_, _, _) => _ReloadColumn(onRetry: widget.onRetry),
      ),
    );
  }
}
