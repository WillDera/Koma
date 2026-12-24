import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import 'chapter_download.dart';

/// Persists the active download queue across restarts (Mihon DownloadStore).
///
/// Prefs key stores a JSON list ordered by [ChapterDownload.order].
class DownloadStore {
  DownloadStore();

  static const _prefsKey = 'active_chapter_downloads';
  static const _pausedKey = 'chapter_downloads_paused';
  static const _runnerKey = 'chapter_download_runner'; // none | ui | wm
  static const _runnerHeartbeatKey = 'chapter_download_runner_heartbeat';
  static const _runnerStopKey = 'chapter_download_runner_stop';

  File get _runnerLockFile =>
      File('${Directory.systemTemp.path}/koma_download_runner.lock');

  Future<SharedPreferences> get _prefs async {
    final prefs = await SharedPreferences.getInstance();
    // Kotlin / the other isolate may have written runner/queue after this
    // isolate cached SharedPreferences.
    await prefs.reload();
    return prefs;
  }

  Future<List<ChapterDownload>> restore() async {
    final prefs = await _prefs;
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return [];
      final out = <ChapterDownload>[];
      for (final item in list) {
        if (item is Map) {
          out.add(ChapterDownload.fromJson(Map<String, dynamic>.from(item)));
        }
      }
      out.sort((a, b) => a.order.compareTo(b.order));
      return out;
    } catch (_) {
      return [];
    }
  }

  Future<void> save(List<ChapterDownload> downloads) async {
    final prefs = await _prefs;
    final encoded = jsonEncode(downloads.map((d) => d.toJson()).toList());
    await prefs.setString(_prefsKey, encoded);
  }

  Future<void> clear() async {
    final prefs = await _prefs;
    await prefs.remove(_prefsKey);
  }

  Future<bool> isPaused() async {
    final prefs = await _prefs;
    return prefs.getBool(_pausedKey) ?? false;
  }

  Future<void> setPaused(bool paused) async {
    final prefs = await _prefs;
    await prefs.setBool(_pausedKey, paused);
  }

  Future<String> runner() async {
    final prefs = await _prefs;
    return prefs.getString(_runnerKey) ?? 'none';
  }

  Future<void> setRunner(String runner) async {
    final prefs = await _prefs;
    await prefs.setString(_runnerKey, runner);
  }

  /// Asks the runner that owns [token] to stop before the next check.
  Future<void> requestRunnerStop(String token) async {
    final prefs = await _prefs;
    await prefs.setString(_runnerStopKey, token);
  }

  /// Marks the current runner as alive (called periodically while draining).
  Future<void> touchRunner() async {
    final prefs = await _prefs;
    await prefs.setInt(
      _runnerHeartbeatKey,
      DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// True when a runner wrote a heartbeat within [staleAfter].
  Future<bool> isRunnerAlive(Duration staleAfter) async {
    final prefs = await _prefs;
    final beat = prefs.getInt(_runnerHeartbeatKey) ?? 0;
    if (beat <= 0) return false;
    final age = DateTime.now().millisecondsSinceEpoch - beat;
    return age >= 0 && age < staleAfter.inMilliseconds;
  }

  /// Current lock file token, or null when no lock file exists.
  Future<String?> runnerLockToken() async {
    try {
      final file = _runnerLockFile;
      if (!await file.exists()) return null;
      final token = (await file.readAsString()).trim();
      return token.isEmpty ? null : token;
    } catch (_) {
      return null;
    }
  }

  /// Returns the runner name that owns the lock file, or null when no lock
  /// file exists.
  Future<String?> runnerLockOwner() async {
    final token = await runnerLockToken();
    if (token == null) return null;
    final idx = token.indexOf(':');
    return idx <= 0 ? null : token.substring(0, idx);
  }

  /// True while [token] still owns the lock file and was not asked to stop.
  Future<bool> canRunnerContinue(String token) async {
    if (token.endsWith(':fallback')) return true;
    final current = await runnerLockToken();
    if (current != token) return false;
    final prefs = await _prefs;
    if (prefs.getBool(_pausedKey) ?? false) return false;
    return prefs.getString(_runnerStopKey) != token;
  }

  /// Atomically claims the single runner slot across isolates. Returns a
  /// release token, or null when another live runner already holds the lock.
  Future<String?> claimRunner(String runnerName, Duration staleAfter) async {
    final file = _runnerLockFile;
    final token =
        '$runnerName:${DateTime.now().microsecondsSinceEpoch}:${identityHashCode(this)}';
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        await file.parent.create(recursive: true);
        await file.create(exclusive: true);
        await file.writeAsString(token, flush: true);
        final prefs = await _prefs;
        await prefs.remove(_runnerStopKey);
        await prefs.setString(_runnerKey, runnerName);
        await prefs.setInt(
          _runnerHeartbeatKey,
          DateTime.now().millisecondsSinceEpoch,
        );
        return token;
      } on FileSystemException {
        var current = '';
        var recentlyCreated = false;
        try {
          current = await file.readAsString();
          final stat = await file.stat();
          final ageMs = DateTime.now().millisecondsSinceEpoch -
              stat.modified.millisecondsSinceEpoch;
          recentlyCreated = ageMs >= 0 && ageMs < 3000;
        } catch (_) {}
        // The creator may still be writing its token / heartbeat.
        if (recentlyCreated) return null;
        if (current.isNotEmpty && await isRunnerAlive(staleAfter)) return null;
        // Move the stale lock aside atomically without touching a fresh lock
        // another isolate may create in its place.
        final aside =
            '${file.path}.stale.${DateTime.now().microsecondsSinceEpoch}';
        try {
          await file.rename(aside);
          try {
            await File(aside).delete();
          } catch (_) {}
        } on FileSystemException {
          // Another isolate already handled it; retry the claim.
        }
      } catch (_) {
        // Filesystem lock unavailable: fall back to the prefs check.
        final current = await runner();
        if ((current == 'ui' || current == 'wm') &&
            await isRunnerAlive(staleAfter)) {
          return null;
        }
        await setRunner(runnerName);
        await touchRunner();
        return '$token:fallback';
      }
    }
    return null;
  }

  Future<void> releaseRunner(String? token) async {
    if (token == null) return;
    try {
      final file = _runnerLockFile;
      if (!await file.exists()) return;
      final current = await file.readAsString();
      if (current == token) await file.delete();
    } catch (_) {}
  }

  /// Removes a dead runner's lock file. Only deletes a lock owned by [runner]
  /// (or an unfinished empty lock), so a new owner from another isolate is not
  /// displaced.
  Future<void> clearRunnerLock(String runner) async {
    try {
      final file = _runnerLockFile;
      if (!await file.exists()) return;
      final current = await file.readAsString();
      if (current.isEmpty || current.startsWith('$runner:')) {
        await file.delete();
      }
    } catch (_) {}
  }
}
