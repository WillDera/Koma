import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Probes a tiny always-on endpoint to decide if the device has internet.
///
/// Reachability of a captive portal is not enough, so this asks a known
/// `generate_204` URL and accepts only a fast 2xx/3xx answer.
class InternetProbe {
  InternetProbe._();

  static const _url = 'https://clients3.google.com/generate_204';
  static const _timeout = Duration(seconds: 5);

  static Future<bool> check() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4)
      ..userAgent = null;
    try {
      final request = await client.getUrl(Uri.parse(_url)).timeout(_timeout);
      final response = await request.close().timeout(_timeout);
      await response.drain<void>().timeout(_timeout);
      return response.statusCode >= 200 && response.statusCode < 400;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }
}

/// Live online/offline state shared by readers and detail screens.
///
/// Starts on first read, probes every [_pollInterval], and probes again when
/// the app returns to the foreground. Only notifies when the value changes.
class ConnectivityNotifier extends Notifier<bool> with WidgetsBindingObserver {
  static const _pollInterval = Duration(seconds: 15);

  Timer? _timer;
  bool _probing = false;

  @override
  bool build() {
    WidgetsBinding.instance.addObserver(this);
    _timer = Timer.periodic(_pollInterval, (_) => unawaited(_probe()));
    ref.onDispose(() {
      _timer?.cancel();
      WidgetsBinding.instance.removeObserver(this);
    });
    unawaited(_probe());
    // Assume online until the first probe answers, so nothing flickers on open.
    return true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_probe());
  }

  /// Force an immediate check (for example after a failed fetch).
  Future<void> checkNow() => _probe();

  Future<void> _probe() async {
    if (_probing) return;
    _probing = true;
    try {
      final online = await InternetProbe.check();
      if (online != state) state = online;
    } finally {
      _probing = false;
    }
  }
}

final isOnlineProvider = NotifierProvider<ConnectivityNotifier, bool>(
  ConnectivityNotifier.new,
);
