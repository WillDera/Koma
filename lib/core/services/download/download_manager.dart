import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../app_storage.dart';
import 'package:workmanager/workmanager.dart';

import '../../../eval/dispatch_service.dart';
import '../../../eval/models/m_chapter.dart';
import '../../../eval/models/m_pages.dart';
import '../../repositories/repositories.dart';
import '../extension_source_resolve.dart';
import '../download_prefs.dart';
import '../keiyoushi_service.dart';
import '../notification_service.dart';
import '../novel_html_content_service.dart';
import '../../utils/chapter_memo.dart';
import 'chapter_download.dart';
import 'download_foreground_service.dart';
import 'download_store.dart';

/// Closes active HTTP clients so Dalvik NDJSON streaming and page requests
/// abort immediately.
class DownloadAbortController {
  final Set<http.Client> _clients = {};
  bool _aborted = false;

  bool get isAborted => _aborted;

  void attach(http.Client client) {
    if (_aborted) {
      try {
        client.close();
      } catch (_) {}
      return;
    }
    _clients.add(client);
  }

  void detach(http.Client client) {
    _clients.remove(client);
  }

  void abort() {
    _aborted = true;
    final clients = _clients.toList();
    _clients.clear();
    for (final client in clients) {
      try {
        client.close();
      } catch (_) {}
    }
  }
}

String _urlKey(String url) =>
    sha256.convert(utf8.encode(url)).toString().substring(0, 16);

/// Mihon-faithful chapter download queue (DownloadManager + Downloader).
///
/// Concurrent downloads across distinct [sourceId] groups (max 3). WorkManager
/// one-off drains the same [DownloadStore] when the UI runner is idle.
///
/// Mihon APKs stream through [KeiyoushiService.downloadChapters]; JS sources
/// resolve page lists via [ExtensionDispatchService] and save JPGs locally.
class DownloadManager extends ChangeNotifier {
  DownloadManager({
    required KeiyoushiService keiyoushi,
    ExtensionDispatchService? extensionService,
    Repositories? repositories,
    DownloadStore? store,
  })  : _keiyoushi = keiyoushi,
        _dispatch = extensionService ??
            ExtensionDispatchService(keiyoushiService: keiyoushi),
        _repos = repositories,
        _store = store ?? DownloadStore();

  final KeiyoushiService _keiyoushi;
  final ExtensionDispatchService _dispatch;
  final Repositories? _repos;
  final DownloadStore _store;

  static const downloadTaskName = 'com.koma.download_chapters';

  /// Concurrent chapters (Mihon parity). All chapters of one manga share a
  /// source, so the limit must not be per source or the queue runs serially.
  static const _maxConcurrent = 3;

  /// Concurrent page fetches inside one chapter.
  static const _pageConcurrency = 4;

  /// How many times a transient failure (timeout, dropped socket) is retried
  /// before the chapter is marked as an error.
  static const _maxAttempts = 3;

  /// A runner whose heartbeat is older than this is treated as dead.
  static const runnerStaleAfter = Duration(seconds: 45);

  final List<ChapterDownload> _queue = [];
  bool _running = false;
  bool _paused = false;
  int _orderCounter = 0;
  final Map<String, DownloadAbortController> _activeAborts = {};
  final Map<String, Future<void>> _inFlight = {};
  Future<void> _persistChain = Future<void>.value();
  Future<void> _notificationChain = Future<void>.value();
  int _notificationEpoch = 0;
  Timer? _heartbeatTimer;
  Timer? _leaseTimer;
  Timer? _ensureRetryTimer;
  Future<void>? _ensureFuture;
  String? _runnerToken;
  bool _preempted = false;

  bool get _stopped => _paused || _preempted;
  final Map<String, Future<String>> _sourceLoads = {};
  final Map<String, Future<List<MChapter>>> _chapterListFetches = {};
  final Map<String, _PageGate> _pageGates = {};

  List<ChapterDownload> get queue => List.unmodifiable(_queue);
  bool get isRunning => _running;
  bool get isPaused => _paused;
  int get pendingCount =>
      _queue.where((d) => d.status != DownloadState.downloaded).length;

  ChapterDownload? getQueuedOrNull(String chapterKey) {
    for (final d in _queue) {
      if (d.chapterKey == chapterKey) return d;
    }
    return null;
  }

  ChapterDownload? getQueuedByChapterUrl(String sourceId, String chapterUrl) {
    return getQueuedOrNull('$sourceId|$chapterUrl');
  }

  /// Restore persisted queue on app start.
  Future<void> restore({bool autoStart = true}) async {
    final restored = await _store.restore();
    _paused = await _store.isPaused();
    _queue
      ..clear()
      ..addAll(restored);
    for (final d in _queue) {
      if (d.status == DownloadState.downloading) {
        d.status = DownloadState.queue;
      }
      if (d.order >= _orderCounter) _orderCounter = d.order + 1;
    }
    final currentRunner = await _store.runner();
    final heartbeatFresh = await _store.isRunnerAlive(runnerStaleAfter);
    // A fresh heartbeat means another runner may still own the queue. On the
    // UI start path a saved 'ui' runner belongs to a dead process, so only WM
    // (or a background caller seeing a live UI) keeps the flag.
    final keepRunner = heartbeatFresh &&
        (currentRunner == 'wm' || (currentRunner == 'ui' && !autoStart));
    if (!keepRunner) {
      await _store.setRunner('none');
      if (currentRunner == 'ui' || currentRunner == 'wm') {
        // Drop the old owner's lock file even if its heartbeat is still fresh
        // (a process killed and reopened within [runnerStaleAfter]).
        await _store.clearRunnerLock(currentRunner);
      }
    }
    notifyListeners();
    if (autoStart &&
        !_paused &&
        _queue.any((d) => d.status == DownloadState.queue)) {
      // In the foreground the UI runner takes over from WorkManager so
      // progress is visible and Resume always controls the queue.
      await startDownloads(retryErrors: false);
    }
  }

  /// Called when the app returns to the foreground: reload state written by a
  /// background runner, then take over the queue if it still has work.
  Future<void> resumeInForeground() async {
    if (_running) return;
    final restored = await _store.restore();
    _queue
      ..clear()
      ..addAll(restored);
    for (final d in _queue) {
      if (d.status == DownloadState.downloading) {
        d.status = DownloadState.queue;
      }
      if (d.order >= _orderCounter) _orderCounter = d.order + 1;
    }
    _paused = await _store.isPaused();
    notifyListeners();
    if (!_paused && _queue.any((d) => d.status == DownloadState.queue)) {
      await _ensureRunning();
    }
  }

  /// Enqueue chapters (Mihon `downloadChapters`).
  Future<void> downloadChapters({
    required String sourceId,
    required String mangaUrl,
    required String mangaTitle,
    required List<Map<String, dynamic>> chapters,
    int? mangaId,
    String? mangaMemo,
    bool autoStart = true,
  }) async {
    final existingKeys = _queue.map((d) => d.chapterKey).toSet();
    final added = <ChapterDownload>[];
    final mangaMemoJson = coerceMemoJson(mangaMemo) ?? '';
    for (final ch in chapters) {
      final url = ch['url'] as String? ?? '';
      if (url.isEmpty) continue;
      final key = '$sourceId|$url';
      if (existingKeys.contains(key)) continue;
      final name = ch['name'] as String? ?? url;
      var chapterMemo = coerceMemoJson(ch['memo']) ?? '';
      final chapterNumber = ch['chapter_number'] as num?;
      int? chapterId = (ch['id'] as num?)?.toInt();
      if (mangaId != null && _repos != null) {
        final existing =
            await _repos.manga.getMangaChapterByUrl(mangaId, url);
        chapterId ??= existing?.id;
        if (chapterMemo.isEmpty) {
          chapterMemo = coerceMemoJson(existing?.memo) ?? '';
        }
      }
      chapterMemo = enrichChapterMemo(
            chapterMemo: chapterMemo,
            mangaUrl: mangaUrl,
            mangaMemo: mangaMemoJson,
            chapterUrl: url,
          ) ??
          chapterMemo;
      added.add(
        ChapterDownload(
          sourceId: sourceId,
          mangaUrl: mangaUrl,
          mangaTitle: mangaTitle,
          chapterUrl: url,
          chapterName: name,
          chapterMemo: chapterMemo,
          mangaMemo: mangaMemoJson,
          mangaId: mangaId,
          chapterId: chapterId,
          chapterNumber: chapterNumber,
          order: _orderCounter++,
        ),
      );
      existingKeys.add(key);
    }
    if (added.isEmpty) return;
    _queue.addAll(added);
    await _persist();
    notifyListeners();
    if (autoStart) {
      await startDownloads(retryErrors: false);
    }
  }

  Future<void> startDownloads({bool retryErrors = true}) async {
    _paused = false;
    await _store.setPaused(false);
    if (!_running) {
      // Only stale downloading flags are reset. Active downloads keep going.
      for (final d in _queue) {
        if (d.status == DownloadState.downloading) {
          d.status = DownloadState.queue;
        }
      }
    }
    if (retryErrors) {
      for (final d in _queue) {
        if (d.status == DownloadState.error) {
          d.status = DownloadState.queue;
          // Manual retry gives the chapter its retries back.
          d.attempts = 0;
        }
      }
    }
    await _persist();
    notifyListeners();
    await _ensureRunning();
  }

  /// Starts the UI runner only when it is idle and queued work exists.
  Future<void> _ensureRunning() {
    final existing = _ensureFuture;
    if (existing != null) return existing;
    late final Future<void> future;
    future = _ensureRunningImpl().whenComplete(() {
      if (identical(_ensureFuture, future)) _ensureFuture = null;
    });
    _ensureFuture = future;
    return future;
  }

  Future<void> _ensureRunningImpl() async {
    if (_running || _paused) return;
    if (!_queue.any((d) => d.status == DownloadState.queue)) return;
    final lockOwner = await _store.runnerLockOwner();
    final savedRunner = await _store.runner();
    if (lockOwner == 'wm') {
      final wmToken = await _store.runnerLockToken();
      if (wmToken != null && await _store.isRunnerAlive(runnerStaleAfter)) {
        // Ask WorkManager to stop and wait for its lock release so two
        // runners never write the same chapter at once.
        await _store.requestRunnerStop(wmToken);
        _scheduleEnsureRetry();
        return;
      }
      unawaited(_cancelWorkManager());
    } else if (savedRunner == 'wm') {
      unawaited(_cancelWorkManager());
    }
    final token = await _store.claimRunner('ui', runnerStaleAfter);
    if (token == null) {
      _scheduleEnsureRetry();
      return;
    }
    if (_running || _stopped || !_queue.any((d) => d.status == DownloadState.queue)) {
      await _store.releaseRunner(token);
      if (!_stopped && _queue.any((d) => d.status == DownloadState.queue)) {
        _scheduleEnsureRetry();
      }
      return;
    }
    unawaited(runUntilIdle(runner: 'ui', token: token));
  }

  void _scheduleEnsureRetry() {
    if (_stopped || _running || (_ensureRetryTimer?.isActive ?? false)) return;
    _ensureRetryTimer = Timer(const Duration(seconds: 1), () {
      _ensureRetryTimer = null;
      if (_stopped || _running) return;
      if (!_queue.any((d) => d.status == DownloadState.queue)) return;
      unawaited(_ensureRunning());
    });
  }

  /// Asks a live WorkManager runner to stop (pause, clear, or UI Resume).
  Future<void> _requestBackgroundStop() async {
    final token = await _store.runnerLockToken();
    if (token != null && token.startsWith('wm:')) {
      await _store.requestRunnerStop(token);
    }
  }

  /// Cancels WorkManager only when no live WM runner owns the lock; a live
  /// runner stops itself from the stop request and releases the lock cleanly.
  Future<void> _cancelWorkManagerIfIdle() async {
    final token = await _store.runnerLockToken();
    if (token != null &&
        token.startsWith('wm:') &&
        await _store.isRunnerAlive(runnerStaleAfter)) {
      return;
    }
    await _cancelWorkManager();
  }

  Future<void> runUntilIdle({required String runner, String? token}) =>
      _runLoop(runner: runner, token: token);

  Future<void> scheduleBackgroundIfNeeded() async {
    if (_paused) return;
    final hasWork = _queue.any(
      (d) =>
          d.status == DownloadState.queue ||
          d.status == DownloadState.downloading,
    );
    if (!hasWork) return;
    await _scheduleWorkManager();
  }

  Future<void> pauseDownloads() async {
    _paused = true;
    _ensureRetryTimer?.cancel();
    _ensureRetryTimer = null;
    _notificationEpoch++;
    await _store.setPaused(true);
    for (final abort in _activeAborts.values.toList()) {
      abort.abort();
    }
    for (final d in _queue) {
      if (d.status == DownloadState.downloading) {
        d.status = DownloadState.queue;
      }
    }
    await _persist();
    await _requestBackgroundStop();
    await _cancelWorkManagerIfIdle();
    await _store.setRunner('none');
    await DownloadForegroundService.stop();
    notifyListeners();
    final pending = pendingCount;
    await _enqueueNotification(
      () => NotificationService.instance.notifyDownloadPaused(pending),
    );
  }

  Future<void> clearQueue() async {
    _ensureRetryTimer?.cancel();
    _ensureRetryTimer = null;
    _notificationEpoch++;
    for (final abort in _activeAborts.values.toList()) {
      abort.abort();
    }
    _queue.clear();
    _paused = false;
    await _requestBackgroundStop();
    await _store.clear();
    await _store.setPaused(false);
    await _store.setRunner('none');
    await _cancelWorkManagerIfIdle();
    await DownloadForegroundService.stop();
    notifyListeners();
    await _enqueueNotification(
      NotificationService.instance.dismissDownloadProgress,
    );
  }

  Future<void> cancelQueuedDownloads(List<ChapterDownload> downloads) async {
    final keys = downloads.map((d) => d.chapterKey).toSet();
    // Abort only the chapters being removed. Other active downloads keep
    // running instead of restarting.
    for (final key in keys) {
      _activeAborts[key]?.abort();
    }
    _queue.removeWhere((d) => keys.contains(d.chapterKey));
    await _persist();
    notifyListeners();
    if (_queue.isEmpty) {
      await _requestBackgroundStop();
      await _cancelWorkManagerIfIdle();
      if (!_running) {
        _notificationEpoch++;
        await _store.setRunner('none');
        await DownloadForegroundService.stop();
        await _enqueueNotification(
          NotificationService.instance.dismissDownloadProgress,
        );
      }
      return;
    }
    await _ensureRunning();
  }

  Future<void> reorderQueue(List<ChapterDownload> ordered) async {
    _queue
      ..clear()
      ..addAll(ordered);
    for (var i = 0; i < _queue.length; i++) {
      _queue[i].order = i;
    }
    _orderCounter = _queue.length;
    await _persist();
    notifyListeners();
  }

  Future<void> startDownloadNow(String chapterKey) async {
    final existing = getQueuedOrNull(chapterKey);
    if (existing == null) return;
    if (existing.status == DownloadState.downloading) return;
    _queue.remove(existing);
    existing.status = DownloadState.queue;
    _queue.insert(0, existing);
    for (var i = 0; i < _queue.length; i++) {
      _queue[i].order = i;
    }
    _orderCounter = _queue.length;
    await _persist();
    notifyListeners();
    if (_paused) {
      await startDownloads();
    } else {
      await _ensureRunning();
    }
  }

  Future<void> _runLoop({required String runner, String? token}) async {
    if (_running) {
      if (token != null) await _store.releaseRunner(token);
      return;
    }
    final lease = token ?? await _store.claimRunner(runner, runnerStaleAfter);
    if (lease == null) return;
    if (_running) {
      await _store.releaseRunner(lease);
      return;
    }
    _running = true;
    _preempted = false;
    _runnerToken = lease;
    _ensureRetryTimer?.cancel();
    _ensureRetryTimer = null;
    notifyListeners();
    try {
      await _store.touchRunner();
      _heartbeatTimer?.cancel();
      _heartbeatTimer = Timer.periodic(const Duration(seconds: 10), (_) {
        unawaited(_store.touchRunner());
      });
      _leaseTimer?.cancel();
      _leaseTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        unawaited(_checkLease(lease));
      });
      if (!_paused && _queue.any((d) => d.status == DownloadState.queue)) {
        // Keep the process alive and unfrozen when the app is minimized or
        // while the WorkManager recovery runner is active.
        await DownloadForegroundService.start();
        // Drop any stale paused notification; the foreground service owns the
        // progress notification while a runner is active.
        unawaited(
          _enqueueNotification(
            NotificationService.instance.dismissDownloadProgress,
          ),
        );
      }
      while (!_stopped) {
        if (!await DownloadPrefs.canDownloadNow()) {
          unawaited(
            DownloadForegroundService.update(
              title: 'Downloading chapters',
              body: 'Waiting for Wi-Fi / charging',
              done: 0,
              total: 0,
            ),
          );
          for (var i = 0; i < 15 && !_stopped; i++) {
            await Future<void>.delayed(const Duration(seconds: 1));
          }
          continue;
        }

        final slots = _maxConcurrent - _inFlight.length;
        if (slots <= 0) {
          await Future.any(_inFlight.values);
          continue;
        }
        var started = 0;
        for (final d in _queue) {
          if (started >= slots) break;
          if (d.status != DownloadState.queue) continue;
          if (_inFlight.containsKey(d.chapterKey)) continue;
          final key = d.chapterKey;
          final future = _downloadOne(d).catchError((_) {}).whenComplete(() {
            _inFlight.remove(key);
          });
          _inFlight[key] = future;
          started++;
        }

        if (_inFlight.isEmpty) {
          final waiting = _queue.any((d) => d.status == DownloadState.queue);
          if (!waiting) break;
          await Future<void>.delayed(const Duration(milliseconds: 400));
          continue;
        }

        await Future.any(_inFlight.values);
      }
      if (_inFlight.isNotEmpty) {
        await Future.wait(_inFlight.values);
      }
    } finally {
      _heartbeatTimer?.cancel();
      _heartbeatTimer = null;
      _leaseTimer?.cancel();
      _leaseTimer = null;
      _notificationEpoch++;
      final wasPreempted = _preempted;
      _activeAborts.clear();
      _inFlight.clear();
      final current = await _store.runner();
      if (current == runner) {
        await _store.setRunner('none');
      }
      await DownloadForegroundService.stop();
      if (!wasPreempted) {
        if (_queue.isEmpty) {
          await _enqueueNotification(
            NotificationService.instance.dismissDownloadProgress,
          );
        }
      }
      // Hold the runner lock until cleanup finishes so no new runner can claim
      // the queue while this loop is still stopping its notification/service.
      if (identical(_runnerToken, lease)) _runnerToken = null;
      await _store.releaseRunner(lease);
      _running = false;
      notifyListeners();
      if (runner == 'ui' && !_paused && !wasPreempted) {
        unawaited(_ensureRunning());
      }
    }
  }

  /// Stops this runner when its lock is lost, paused, or a stop was requested
  /// (Resume in the foreground UI asks WorkManager to stop before taking over).
  Future<void> _checkLease(String lease) async {
    if (_preempted) return;
    if (await _store.canRunnerContinue(lease)) return;
    _preempted = true;
    _notificationEpoch++;
    for (final abort in _activeAborts.values.toList()) {
      abort.abort();
    }
  }

  @override
  void dispose() {
    _heartbeatTimer?.cancel();
    _leaseTimer?.cancel();
    _ensureRetryTimer?.cancel();
    super.dispose();
  }

  /// Serializes download notification writes. Stale updates are dropped before
  /// they reach Android, so a progress callback that arrives after pause or
  /// clear cannot overwrite the paused/dismissed notification.
  Future<void> _enqueueNotification(Future<void> Function() task) {
    final next = _notificationChain.then((_) async {
      try {
        await task();
      } catch (_) {}
    });
    _notificationChain = next;
    return next;
  }

  /// Pushes progress to the UI, notification, and (throttled) disk.
  void _pushProgress(ChapterDownload download, {bool persist = true}) {
    if (!_running || _stopped || !_queue.contains(download)) return;
    notifyListeners();
    final title =
        download.mangaTitle.isEmpty ? 'Downloading' : download.mangaTitle;
    final progressText = download.pagesTotal > 0
        ? '${download.pagesDone}/${download.pagesTotal}'
        : '…';
    final pending = pendingCount;
    final done = download.pagesDone;
    final total = download.pagesTotal;
    final mangaTitle = download.mangaTitle;
    final chapterName = download.chapterName;
    final item = download;
    final epoch = _notificationEpoch;
    unawaited(
      _enqueueNotification(() async {
        if (epoch != _notificationEpoch) return;
        if (!_running || _stopped) return;
        if (!_queue.contains(item)) return;
        if (DownloadForegroundService.isRunning) {
          final body = pending > 1
              ? '$chapterName · $progressText · $pending in queue'
              : '$chapterName · $progressText';
          await DownloadForegroundService.update(
            title: title,
            body: body,
            done: done,
            total: total,
          );
        } else {
          await NotificationService.instance.notifyDownloadProgress(
            mangaTitle: mangaTitle,
            chapterName: chapterName,
            done: done,
            total: total,
            pending: pending,
          );
        }
      }),
    );
    if (persist && _shouldPersistProgress(download)) {
      unawaited(_persist());
    }
  }

  bool _shouldPersistProgress(ChapterDownload d) {
    if (d.pagesTotal <= 0) return false;
    if (d.pagesDone >= d.pagesTotal) return true;
    return d.pagesDone == 1 || d.pagesDone % 5 == 0;
  }

  Future<void> _requeueAborted(ChapterDownload download) async {
    if (_preempted || !_queue.contains(download)) return;
    download.status = DownloadState.queue;
    await _persist();
    notifyListeners();
  }

  Future<void> _downloadOne(ChapterDownload download) async {
    final abort = DownloadAbortController();
    _activeAborts[download.chapterKey] = abort;
    download.status = DownloadState.downloading;
    download.pagesDone = 0;
    try {
      await _persist();
      if (abort.isAborted || _stopped) {
        await _requeueAborted(download);
        return;
      }
      _pushProgress(download, persist: false);

      if (!_chapterMemoLooksReady(download.chapterMemo)) {
        await _ensureChapterMemo(download);
      }
      if (abort.isAborted || _stopped) {
        await _requeueAborted(download);
        return;
      }

      final isJs = await _isJsSource(download.sourceId);
      final isNovel = await _isNovelSource(download.sourceId);
      final bool ok;
      if (isNovel) {
        ok = await _downloadOneNovel(download, abort);
      } else if (isJs) {
        ok = await _downloadOneJs(download, abort);
      } else {
        final sourceId = await _ensureDalvikSourceLoaded(download.sourceId);
        final result = await _keiyoushi.downloadChapters(
          sourceId: sourceId,
          mangaUrl: download.mangaUrl,
          chapters: [
            {
              'url': download.chapterUrl,
              'name': download.chapterName,
              'memo': download.chapterMemo,
            },
          ],
          abort: abort,
          onProgress: (chapterUrl, done, total) {
            if (chapterUrl != download.chapterUrl) return;
            if (abort.isAborted || _stopped) return;
            download.pagesDone = done;
            download.pagesTotal = total;
            _pushProgress(download);
          },
        );
        ok = result.containsKey(download.chapterUrl);
      }

      if (abort.isAborted || _stopped) {
        await _requeueAborted(download);
        return;
      }
      if (ok) {
        download.status = DownloadState.downloaded;
        download.attempts = 0;
        await _markDownloaded(download);
        _queue.remove(download);
        await _persist();
        notifyListeners();
      } else {
        await _failDownload(download);
      }
    } on DownloadAbortedException {
      await _requeueAborted(download);
    } catch (e) {
      if (_preempted) {
        return;
      }
      if (abort.isAborted || _paused) {
        await _requeueAborted(download);
      } else if (_isTransient(e) && download.attempts < _maxAttempts) {
        // A stalled socket or a dropped connection is common while the app is
        // backgrounded. Requeue instead of failing the chapter, so the queue
        // picks it up again on its own.
        download.attempts++;
        download.status = DownloadState.queue;
        download.pagesDone = 0;
        await _persist();
        notifyListeners();
        await _sleepCancellable(abort, const Duration(seconds: 5));
      } else {
        await _failDownload(download, error: e);
      }
    } finally {
      if (identical(_activeAborts[download.chapterKey], abort)) {
        _activeAborts.remove(download.chapterKey);
      }
    }
  }

  /// Marks a chapter as failed and removes it from the active queue.
  Future<void> _failDownload(ChapterDownload download, {Object? error}) async {
    if (_preempted) return;
    download.status = DownloadState.error;
    _queue.remove(download);
    await _persist();
    notifyListeners();
    final label = download.mangaTitle.isEmpty
        ? download.chapterName
        : '${download.mangaTitle}: ${download.chapterName}';
    unawaited(
      NotificationService.instance.notifyDownloadError(
        error == null ? label : '$label — $error',
      ),
    );
  }

  /// Sleeps between retries but wakes up quickly for pause/cancel/preemption.
  Future<void> _sleepCancellable(
    DownloadAbortController abort,
    Duration duration,
  ) async {
    final end = DateTime.now().add(duration);
    while (DateTime.now().isBefore(end)) {
      if (abort.isAborted || _stopped) return;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  /// True for failures worth another try: the network, not the source, broke.
  bool _isTransient(Object error) {
    if (error is TimeoutException) return true;
    final text = error.toString().toLowerCase();
    return text.contains('timeoutexception') ||
        text.contains('download stalled') ||
        text.contains('socketexception') ||
        text.contains('clientexception') ||
        text.contains('connection closed') ||
        text.contains('connection reset');
  }

  Future<bool> _isJsSource(String sourceId) async {
    final repos = _repos;
    if (repos == null) return false;
    final ext = await findInstalledExtension(repos, sourceId);
    return ext?.isJs ?? false;
  }

  Future<bool> _isNovelSource(String sourceId) async {
    final repos = _repos;
    if (repos == null) return false;
    final ext = await findInstalledExtension(repos, sourceId);
    return (ext?.itemType ?? '').toLowerCase() == 'novel';
  }

  /// Novel path: fetch + cache HTML via [NovelHtmlContentService] (no page JPGs).
  Future<bool> _downloadOneNovel(
    ChapterDownload download,
    DownloadAbortController abort,
  ) async {
    final repos = _repos;
    if (repos == null) return false;

    download.pagesTotal = 1;
    download.pagesDone = 0;
    _pushProgress(download, persist: false);

    if (abort.isAborted || _stopped) return false;

    final html = await NovelHtmlContentService(
      repos: repos,
      dispatch: _dispatch,
    ).load(
      sourceId: download.sourceId,
      mangaId: download.mangaId ?? 0,
      mangaName: download.mangaTitle,
      chapterUrl: download.chapterUrl,
      forceNetwork: true,
    );
    if (abort.isAborted || _stopped) return false;
    if (html.trim().isEmpty) return false;

    download.pagesDone = 1;
    _pushProgress(download);
    return true;
  }

  /// Resolve hex/Mihon id and load the APK into Dalvik before download.
  /// Cold downloads (and WorkManager) otherwise hit "Source not loaded".
  Future<String> _ensureDalvikSourceLoaded(String sourceId) {
    final cached = _sourceLoads[sourceId];
    if (cached != null) return cached;
    final future = _loadDalvikSource(sourceId);
    _sourceLoads[sourceId] = future;
    future.catchError((_) {
      if (identical(_sourceLoads[sourceId], future)) {
        _sourceLoads.remove(sourceId);
      }
      return sourceId;
    });
    return future;
  }

  Future<String> _loadDalvikSource(String sourceId) async {
    final repos = _repos;
    if (repos == null) return sourceId;
    final ext = await findInstalledExtension(repos, sourceId);
    if (ext == null) return sourceId;
    if (ext.isJs || ext.isDart) {
      return ext.sourceId.isNotEmpty ? ext.sourceId : sourceId;
    }
    if (ext.apkPath.isEmpty || !File(ext.apkPath).existsSync()) {
      throw Exception('Extension APK missing for ${ext.name}');
    }
    // Prefer Mihon numeric id when picking among SourceFactory siblings.
    final preferred = ext.id.isNotEmpty ? ext.id : sourceId;
    final desc = await _keiyoushi.loadExtension(
      apkPath: ext.apkPath,
      className: ext.className.isEmpty ? null : ext.className,
      preferredSourceId: preferred,
      baseUrlOverride:
          (ext.baseUrl != null && ext.baseUrl!.trim().isNotEmpty)
              ? ext.baseUrl!.trim()
              : null,
    );
    final loadedSid = (desc['sourceId'] as String?)?.trim();
    if (loadedSid != null && loadedSid.isNotEmpty) return loadedSid;
    // Fall back to Mihon id — Dalvik now aliases both keys.
    final mihonId = (desc['id'] as String?)?.trim();
    if (mihonId != null && mihonId.isNotEmpty) return mihonId;
    return ext.sourceId.isNotEmpty ? ext.sourceId : sourceId;
  }

  /// JS path: dispatch getPageList + HTTP-save JPGs under the Mihon layout.
  Future<bool> _downloadOneJs(
    ChapterDownload download,
    DownloadAbortController abort,
  ) async {
    final repos = _repos;
    if (repos == null) return false;

    final source = await resolveExtensionMSource(repos, download.sourceId);
    final pagesWrapped = await _dispatch.getPageList(
      source,
      MChapter(
        url: download.chapterUrl,
        name: download.chapterName,
        memo: enrichChapterMemo(
          chapterMemo:
              download.chapterMemo.isNotEmpty ? download.chapterMemo : null,
          mangaUrl: download.mangaUrl,
          mangaMemo: download.mangaMemo,
          chapterUrl: download.chapterUrl,
        ),
      ),
    );
    final pages = [
      for (final group in pagesWrapped)
        for (final p in group.pages)
          if (p.url.trim().isNotEmpty) p,
    ];
    if (pages.isEmpty) return false;

    download.pagesTotal = pages.length;
    download.pagesDone = 0;
    notifyListeners();

    final supportDir = await AppStorage.support();
    final mangaKey = _urlKey(download.mangaUrl);
    final chKey = _urlKey(download.chapterUrl);
    final chDir = Directory(
      '${supportDir.path}/manga/${download.sourceId}/$mangaKey/$chKey',
    );
    await chDir.create(recursive: true);

    final gate = _pageGates.putIfAbsent(
      download.sourceId,
      () => _PageGate(_pageConcurrency),
    );
    var nextIndex = 0;
    Object? firstError;
    var failed = false;

    Future<void> worker() async {
      while (true) {
        if (abort.isAborted || _stopped || failed) return;
        if (nextIndex >= pages.length) return;
        final page = pages[nextIndex++];
        try {
          final file = File('${chDir.path}/${page.index}.jpg');
          if (!await file.exists() || await file.length() == 0) {
            await _fetchJsPage(
              gate: gate,
              abort: abort,
              page: page,
              file: file,
            );
          }
          if (abort.isAborted || _stopped) return;
          download.pagesDone++;
          _pushProgress(download);
        } catch (e) {
          firstError ??= e;
          failed = true;
          return;
        }
      }
    }

    final workerCount =
        pages.length < _pageConcurrency ? pages.length : _pageConcurrency;
    await Future.wait([
      for (var w = 0; w < workerCount; w++) worker(),
    ]);
    if (failed && firstError != null && !abort.isAborted && !_stopped) {
      throw firstError!;
    }
    return !abort.isAborted && !_stopped;
  }

  /// Fetches one JS page with up to 3 attempts, sharing [gate] with the other
  /// chapters of the same source so the host never sees too many requests.
  Future<void> _fetchJsPage({
    required _PageGate gate,
    required DownloadAbortController abort,
    required MPage page,
    required File file,
  }) async {
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (abort.isAborted || _stopped) return;
      await gate.acquire();
      http.Client? client;
      try {
        if (abort.isAborted || _stopped) return;
        // One client per attempt: closing it aborts a timed-out request before
        // the retry starts, without touching other page workers.
        client = http.Client();
        abort.attach(client);
        final req = http.Request('GET', Uri.parse(page.url));
        if (page.headers != null) {
          req.headers.addAll(page.headers!);
        }
        final streamed = await client.send(req).timeout(
              const Duration(seconds: 60),
              onTimeout: () => throw TimeoutException(
                'Page ${page.index} timed out',
              ),
            );
        if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
          throw Exception('Page ${page.index} HTTP ${streamed.statusCode}');
        }
        final bytes = <int>[];
        await for (final chunk in streamed.stream.timeout(
          const Duration(minutes: 2),
          onTimeout: (sink) {
            sink.addError(TimeoutException('Page ${page.index} stalled'));
            sink.close();
          },
        )) {
          if (abort.isAborted || _stopped) return;
          bytes.addAll(chunk);
        }
        if (bytes.isEmpty) {
          throw Exception('Page ${page.index} returned no data');
        }
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsBytes(bytes, flush: true);
        if (await file.exists()) await file.delete();
        await tmp.rename(file.path);
        return;
      } catch (e) {
        lastError = e;
      } finally {
        final current = client;
        if (current != null) {
          abort.detach(current);
          current.close();
        }
        gate.release();
      }
      if (abort.isAborted || _stopped) return;
      if (attempt < 2) {
        await _sleepCancellable(abort, Duration(seconds: 2 << attempt));
      }
    }
    throw lastError ?? Exception('Page ${page.index} failed');
  }

  Future<void> _markDownloaded(ChapterDownload download) async {
    final repos = _repos;
    if (repos == null) return;
    try {
      final mangaId = download.mangaId;
      if (mangaId != null) {
        final existing = await repos.manga
            .getMangaChapterByUrl(mangaId, download.chapterUrl);
        if (existing != null) {
          await repos.manga.markMangaChapterDownloaded(existing.id, true);
          return;
        }
      }
      if (download.chapterId != null) {
        await repos.manga.markMangaChapterDownloaded(download.chapterId!, true);
      }
    } catch (_) {}
  }

  bool _chapterMemoLooksReady(String memo) {
    final t = memo.trim();
    if (t.isEmpty || t == '{}') return false;
    try {
      final decoded = jsonDecode(t);
      if (decoded is Map) {
        final id = decoded['mangaId'];
        return id != null && '$id'.isNotEmpty;
      }
    } catch (_) {
      return true;
    }
    return true;
  }

  Future<void> _ensureChapterMemo(ChapterDownload download) async {
    await _hydrateChapterMemo(download);
    final enriched = enrichChapterMemo(
      chapterMemo: download.chapterMemo,
      mangaUrl: download.mangaUrl,
      mangaMemo: download.mangaMemo,
      chapterUrl: download.chapterUrl,
    );
    if (enriched != null && enriched != download.chapterMemo) {
      download.chapterMemo = enriched;
      await _persist();
      notifyListeners();
    }
  }

  Future<void> _hydrateChapterMemo(ChapterDownload download) async {
    final repos = _repos;
    try {
      if (repos != null) {
        final source = await resolveExtensionMSource(repos, download.sourceId);
        final key = '${download.sourceId}|${download.mangaUrl}';
        var future = _chapterListFetches[key];
        if (future == null) {
          future = _dispatch.getChapterList(
            source,
            download.mangaUrl,
            memo: download.mangaMemo.isNotEmpty ? download.mangaMemo : null,
          );
          _chapterListFetches[key] = future;
          future.catchError((_) {
            if (identical(_chapterListFetches[key], future)) {
              _chapterListFetches.remove(key);
            }
            return <MChapter>[];
          });
        }
        final list = await future.timeout(
          const Duration(seconds: 20),
          onTimeout: () {
            if (identical(_chapterListFetches[key], future)) {
              _chapterListFetches.remove(key);
            }
            throw TimeoutException('Chapter list timed out');
          },
        );
        for (final ch in list) {
          if (ch.url != download.chapterUrl) continue;
          final memo = coerceMemoJson(ch.memo);
          if (memo != null && memo.isNotEmpty) {
            download.chapterMemo = memo;
            await _persist();
            notifyListeners();
          }
          break;
        }
        return;
      }
      final list = await _keiyoushi.getChapterList(
        sourceId: download.sourceId,
        url: download.mangaUrl,
        memo: download.mangaMemo.isNotEmpty ? download.mangaMemo : null,
      );
      for (final ch in list) {
        final url = ch['url'] as String? ?? '';
        if (url != download.chapterUrl) continue;
        final memo = coerceMemoJson(ch['memo']);
        if (memo != null && memo.isNotEmpty) {
          download.chapterMemo = memo;
          await _persist();
          notifyListeners();
        }
        break;
      }
    } catch (_) {}
  }

  Future<void> _persist() {
    if (_preempted) return Future<void>.value();
    final next = _persistChain.then((_) async {
      if (_preempted) return;
      await _store.save(_queue);
    });
    _persistChain = next.catchError((_) {});
    return next;
  }

  Future<void> _scheduleWorkManager() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      final constraints = DownloadPrefs.workConstraints(
        await DownloadPrefs.loadDeviceConstraints(),
      );
      await Workmanager().registerOneOffTask(
        downloadTaskName,
        downloadTaskName,
        existingWorkPolicy: ExistingWorkPolicy.replace,
        constraints: constraints,
        backoffPolicy: BackoffPolicy.linear,
        backoffPolicyDelay: const Duration(seconds: 30),
      );
    } catch (_) {}
  }

  Future<void> _cancelWorkManager() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await Workmanager().cancelByUniqueName(downloadTaskName);
    } catch (_) {}
  }
}

/// Small async semaphore shared by page fetchers of one source.
class _PageGate {
  _PageGate(this.limit);

  final int limit;
  int _active = 0;
  final List<Completer<void>> _waiters = [];

  Future<void> acquire() {
    if (_active < limit) {
      _active++;
      return Future<void>.value();
    }
    final waiter = Completer<void>();
    _waiters.add(waiter);
    return waiter.future;
  }

  void release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete();
    } else if (_active > 0) {
      _active--;
    }
  }
}

/// Progress helper for manga detail rows — maps queue state → UI strings.
String? downloadProgressLabel(ChapterDownload? d) {
  if (d == null) return null;
  switch (d.status) {
    case DownloadState.queue:
      return 'queued';
    case DownloadState.downloading:
      if (d.pagesTotal > 0) return '${d.pagesDone}/${d.pagesTotal}';
      return 'queued';
    case DownloadState.error:
      return 'error';
    case DownloadState.downloaded:
      return 'done';
    case DownloadState.notDownloaded:
      return null;
  }
}
