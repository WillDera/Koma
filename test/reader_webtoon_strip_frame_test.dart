import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koma/features/reader/views/reader_page_image.dart';

/// Regression: a webtoon strip must not be laid out at a guess height. It
/// reserves space until the image is decoded, then takes the height that
/// matches the image, so the list never grows a strip that is already on
/// screen (that growth is what made a fast scroll skip pages).
void main() {
  testWidgets('strip reserves a screen, then takes the image height',
      (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final image = await _makeImage(tester, width: 100, height: 300);
    final provider = _FakeImageProvider();

    await tester.pumpWidget(
      MaterialApp(
        // Unbounded height, like the strip list in the reader.
        home: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 400,
              child: WebtoonStripFrame(provider: provider),
            ),
          ),
        ),
      ),
    );

    // Before the decode lands: one screen of reserved space, not 16:9.
    expect(
      tester.getSize(find.byType(WebtoonStripFrame)).height,
      closeTo(800, 0.5),
    );

    provider.complete(image);
    await tester.pump();
    await tester.pump();

    // 400 wide, 100x300 source: 1200 tall, exactly the image aspect.
    expect(
      tester.getSize(find.byType(WebtoonStripFrame)).height,
      closeTo(1200, 1),
    );
  });

  testWidgets('a strip that fails to load offers the reload action',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 400,
              child: WebtoonStripFrame(
                provider: _FailingImageProvider(),
                onRetry: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('Reload image'), findsOneWidget);
  });
}

Future<ui.Image> _makeImage(
  WidgetTester tester, {
  required int width,
  required int height,
}) async {
  final image = await tester.runAsync(() {
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      Uint8List.fromList(List.filled(width * height * 4, 200)),
      width,
      height,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    return completer.future;
  });
  return image!;
}

class _FailingImageProvider extends ImageProvider<_FailingImageProvider> {
  @override
  Future<_FailingImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<_FailingImageProvider>(this);

  @override
  ImageStreamCompleter loadImage(
    _FailingImageProvider key,
    ImageDecoderCallback decode,
  ) {
    return OneFrameImageStreamCompleter(
      Future<ImageInfo>.error(Exception('no image')),
    );
  }
}

class _FakeImageProvider extends ImageProvider<_FakeImageProvider> {
  final Completer<ImageInfo> _completer = Completer<ImageInfo>();

  void complete(ui.Image image) =>
      _completer.complete(ImageInfo(image: image.clone()));

  @override
  Future<_FakeImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<_FakeImageProvider>(this);

  @override
  ImageStreamCompleter loadImage(
    _FakeImageProvider key,
    ImageDecoderCallback decode,
  ) {
    return OneFrameImageStreamCompleter(_completer.future);
  }
}
