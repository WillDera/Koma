import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Android foreground service that keeps the process alive while the chapter
/// queue downloads in the background (Mihon DownloadService parity).
class DownloadForegroundService {
  DownloadForegroundService._();

  static const _channel = MethodChannel('com.koma.koma/download_service');
  static bool _running = false;
  static int _generation = 0;

  static bool get isRunning => _running;

  static Future<void> start({
    String title = 'Downloading chapters',
    String body = 'Preparing queue',
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final generation = ++_generation;
    _running = true;
    try {
      await _channel.invokeMethod('startDownloadService', {
        'title': title,
        'body': body,
        'done': 0,
        'total': 0,
      });
      // stop() ran while the start call was in flight.
      if (generation != _generation && !_running) {
        await _channel.invokeMethod('stopDownloadService');
      }
    } catch (e) {
      debugPrint('DownloadForegroundService.start failed: $e');
      if (generation == _generation) _running = false;
    }
  }

  static Future<void> update({
    required String title,
    required String body,
    required int done,
    required int total,
  }) async {
    if (!_running) return;
    try {
      await _channel.invokeMethod('updateDownloadService', {
        'title': title,
        'body': body,
        'done': done,
        'total': total,
      });
    } catch (_) {}
  }

  static Future<void> stop() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    _generation++;
    _running = false;
    try {
      await _channel.invokeMethod('stopDownloadService');
    } catch (_) {}
  }
}
