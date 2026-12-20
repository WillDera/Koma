import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:collection/collection.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'app_storage.dart';

import '../models/extension_index_entry.dart';
import '../models/extension_repo.dart';
import '../models/extension_source.dart';
import '../repositories/repositories.dart';
import '../utils/language.dart';
import '../utils/source_base_url.dart';
import '../../eval/javascript/js_source_meta.dart';
import 'apk_signature_service.dart';
import 'extension_icon_cache.dart';
import 'extension_index_codec.dart';
import 'keiyoushi_service.dart';
import 'trust_extension.dart';

export '../models/extension_index_entry.dart' show ExtensionIndexEntry;
export '../models/extension_source.dart' show SourceCodeLanguage;
export 'trust_extension.dart' show UntrustedExtensionException;
export 'apk_signature_service.dart' show ApkSigningInfo;

/// Resolve a catalog [sourceCodeUrl] against the repo index URL.
///
/// Relative paths (`novelbuddy.js`) resolve next to the index
/// (`…/extensions/index.json` → `…/extensions/novelbuddy.js`).
String resolveExtensionSourceCodeUrl(String sourceCodeUrl, String repoUrl) {
  final src = Uri.tryParse(sourceCodeUrl.trim());
  if (src != null && src.hasScheme) return src.toString();
  final base = Uri.tryParse(repoUrl.trim());
  if (base == null || !base.hasScheme) {
    return sourceCodeUrl.trim();
  }
  return base.resolve(sourceCodeUrl.trim()).toString();
}

/// Thrown when catalog entry language is unsupported (e.g. LNReader).
class UnsupportedExtensionLanguageException implements Exception {
  final String language;
  final String? name;

  const UnsupportedExtensionLanguageException(this.language, {this.name});

  @override
  String toString() {
    final label = name == null || name!.isEmpty ? '' : ' ($name)';
    return 'Unsupported extension language "$language"$label — '
        'Koma installs Mihon APKs, JavaScript, and Dart (d4rt) sources '
        '(LNReader and unknown languages are out of scope).';
  }
}

class ExtensionManager {
  final Repositories _repos;
  final KeiyoushiService _keiyoushi;
  final http.Client _http;
  final TrustExtension _trust = TrustExtension();
  final ApkSignatureService _apkSignatures = ApkSignatureService();

  Future<void>? _reloadAllInFlight;
  Future<int>? _autoInstallInFlight;

  ExtensionManager(this._repos, this._keiyoushi, {http.Client? httpClient})
    : _http = httpClient ?? http.Client();

  TrustExtension get trust => _trust;

  Future<List<ExtensionRepo>> listRepos() =>
      _repos.extensions.getExtensionRepos();

  Future<void> addRepo({
    required String name,
    required String url,
    String? kind,
  }) async {
    final normalizedUrl = normalizeExtensionIndexUrl(url);
    var resolvedKind = kind;
    if (resolvedKind == null || !ExtensionRepoKind.isKnown(resolvedKind)) {
      resolvedKind = await _detectRepoKind(normalizedUrl);
    }

    String? signingKey;
    if (resolvedKind == ExtensionRepoKind.javascript) {
      // Mangayomi JS indexes have no Mihon repo.json signing key — try/ignore.
      try {
        signingKey = await _fetchSigningKeyForIndex(normalizedUrl);
      } catch (_) {
        signingKey = null;
      }
    } else {
      signingKey = await _fetchSigningKeyForIndex(normalizedUrl);
    }

    final repo = ExtensionRepo(
      name: name,
      url: normalizedUrl,
      signingKey: signingKey,
      kind: resolvedKind,
    );
    await _repos.extensions.insertExtensionRepo(repo);
    await _refreshTrustFingerprints();
  }

  /// Inspect the first index entries to classify mihon vs javascript.
  Future<String> _detectRepoKind(String indexUrl) async {
    try {
      final url = normalizeExtensionIndexUrl(indexUrl);
      final entries = await _fetchIndexEntries(url);
      if (entries.isEmpty) return ExtensionRepoKind.mihon;
      // Sample a few rows in case the first is an outlier.
      final sample = entries.take(5);
      var jsish = 0;
      var mihonish = 0;
      for (final e in sample) {
        if (e.isMihon && e.apkUrl.isNotEmpty) {
          mihonish++;
        } else if (e.sourceCodeUrl != null && e.sourceCodeUrl!.isNotEmpty) {
          jsish++;
        } else if (e.isJs || e.isDart) {
          jsish++;
        } else if (e.isMihon) {
          mihonish++;
        }
      }
      if (jsish > mihonish) return ExtensionRepoKind.javascript;
      return ExtensionRepoKind.mihon;
    } catch (_) {
      return ExtensionRepoKind.mihon;
    }
  }

  /// Refresh `signingKey` on all repos from sibling `repo.json` (Mihon store meta).
  ///
  /// Returns false when at least one repo's key could not be fetched (usually
  /// offline). A failed fetch must not erase a stored key: that would make
  /// every repo-signed extension look untrusted on the next trust check.
  Future<bool> refreshRepoSigningKeys() async {
    final repos = await listRepos();
    var allFetched = true;
    for (final repo in repos) {
      if (repo.isJavascript) continue;
      final key = await _fetchSigningKeyForIndex(repo.url);
      if (key == null || key.trim().isEmpty) {
        allFetched = false;
        continue;
      }
      if (key == repo.signingKey) continue;
      await _repos.extensions.insertExtensionRepo(
        repo.copyWith(signingKey: () => key),
      );
    }
    await _refreshTrustFingerprints();
    return allFetched;
  }

  Future<void> _refreshTrustFingerprints() async {
    _trust.updateRepoFingerprints(await listRepos());
  }

  /// Derive Mihon `repo.json` URL from an index / `.pb` URL.
  static String repoJsonUrlForIndex(String indexUrl) {
    var u = indexUrl.trim();
    while (u.endsWith('/')) {
      u = u.substring(0, u.length - 1);
    }
    if (u.endsWith('/repo.json')) return u;
    if (u.endsWith('/index.min.json')) {
      return '${u.substring(0, u.length - '/index.min.json'.length)}/repo.json';
    }
    if (u.endsWith('/index.json')) {
      return '${u.substring(0, u.length - '/index.json'.length)}/repo.json';
    }
    if (u.endsWith('/index.pb')) {
      return '${u.substring(0, u.length - '/index.pb'.length)}/repo.json';
    }
    return '$u/repo.json';
  }

  Future<String?> _fetchSigningKeyForIndex(String indexUrl) async {
    final repoJson = repoJsonUrlForIndex(indexUrl);
    try {
      final res = await _http.get(Uri.parse(repoJson));
      if (res.statusCode == 200) {
        final decoded = await Isolate.run(
          () => decodeExtensionIndexBytes(res.bodyBytes, sourceUrl: repoJson),
        );
        if (decoded.signingKey != null && decoded.signingKey!.isNotEmpty) {
          return decoded.signingKey;
        }
        // Legacy repo.json that only has meta — also try nested meta parse.
        try {
          final raw = jsonDecode(res.body);
          if (raw is Map) {
            final meta = raw['meta'];
            if (meta is Map && meta['signingKeyFingerprint'] is String) {
              return (meta['signingKeyFingerprint'] as String)
                  .trim()
                  .toLowerCase();
            }
            if (raw['signingKey'] is String) {
              return (raw['signingKey'] as String).trim().toLowerCase();
            }
          }
        } catch (_) {}
      }
    } catch (_) {}

    // Direct Index (.pb / index.json) may embed signingKey.
    try {
      final url = normalizeExtensionIndexUrl(indexUrl);
      if (url.endsWith('/repo.json')) return null;
      final res = await _http.get(Uri.parse(url));
      if (res.statusCode != 200) return null;
      final decoded = await Isolate.run(
        () => decodeExtensionIndexBytes(res.bodyBytes, sourceUrl: url),
      );
      return decoded.signingKey;
    } catch (_) {}
    return null;
  }

  Future<void> removeRepo(int id) => _repos.extensions.deleteExtensionRepo(id);

  /// Best icon URL for persisting on install — index authoritative, then cache,
  /// then CDN derivation. Also writes index URLs into [ExtensionIconCache].
  Future<String> _iconUrlForEntry(ExtensionIndexEntry entry) async {
    final fromIndex = entry.iconUrl?.trim();
    if (fromIndex != null && fromIndex.isNotEmpty) {
      await ExtensionIconCache.instance.put(entry.pkg, fromIndex);
      return fromIndex;
    }
    final cached = await ExtensionIconCache.instance.cachedIconUrl(entry.pkg);
    if (cached != null && cached.isNotEmpty) return cached;
    return ExtensionIconCache.iconUrlForPkg(entry.pkg) ?? '';
  }

  /// One-time fetch of the full Keiyoushi `index.json` (~1.3 MB) to populate
  /// the persistent `pkg → iconUrl` cache ([ExtensionIconCache]). Subsequent
  /// calls are no-ops once the cache is populated. Safe to call on app start
  /// or on the extensions screen — failures are swallowed and reported via
  /// [onError] so icon resolution degrades to the CDN derivation fallback.
  ///
  /// See Q5: the legacy `.../repo/icon/${pkg}.png` URLs always 404'd against
  /// Keiyoushi; the authoritative icon URLs live in the full index's
  /// `resources.iconUrl` field.
  Future<void> refreshIconCache({void Function(Object error)? onError}) {
    return ExtensionIconCache.instance.ensurePopulated(onError: onError);
  }

  Future<List<ExtensionIndexEntry>> fetchIndex(ExtensionRepo repo) async {
    final url = normalizeExtensionIndexUrl(repo.url);
    if (url != repo.url) {
      // Persist the corrected raw URL so future fetches don't hit HTML pages.
      await _repos.extensions.insertExtensionRepo(repo.copyWith(url: url));
    }
    return _fetchIndexEntries(url);
  }

  /// Fetch + decode an extension catalog, following Mihon's `index_v2` /
  /// `extensionListUrl` redirects. Accepts `.pb` (gzipped protobuf), v2 JSON,
  /// legacy `index.min.json`, and `repo.json`.
  Future<List<ExtensionIndexEntry>> _fetchIndexEntries(
    String url, {
    int depth = 0,
  }) async {
    if (depth > 4) {
      throw const FormatException(
        'Extension index redirected too many times (index_v2 / extensionListUrl)',
      );
    }
    final normalized = normalizeExtensionIndexUrl(url);

    // Prefer sibling repo.json → index_v2 (.pb) when the user still has a
    // legacy JSON URL (same migration path as Mihon).
    if (depth == 0 &&
        (normalized.endsWith('/index.min.json') ||
            normalized.endsWith('/index.json'))) {
      try {
        final repoJson = repoJsonUrlForIndex(normalized);
        final metaRes = await _http.get(Uri.parse(repoJson));
        if (metaRes.statusCode == 200) {
          final meta = await Isolate.run(
            () => decodeExtensionIndexBytes(
              metaRes.bodyBytes,
              sourceUrl: repoJson,
            ),
          );
          final v2 = meta.indexV2Url?.trim();
          if (v2 != null && v2.isNotEmpty) {
            return _fetchIndexEntries(v2, depth: depth + 1);
          }
        }
      } catch (_) {
        // Fall through to the original JSON URL.
      }
    }

    final res = await _http.get(Uri.parse(normalized));
    if (res.statusCode != 200) {
      throw HttpException('Repo returned ${res.statusCode}: $normalized');
    }

    final decoded = await Isolate.run(
      () => decodeExtensionIndexBytes(res.bodyBytes, sourceUrl: normalized),
    );

    // Legacy repo.json → prefer index_v2 (.pb), else sibling index.min.json.
    if (decoded.isLegacyRepoMeta) {
      final v2 = decoded.indexV2Url?.trim();
      if (v2 != null && v2.isNotEmpty) {
        return _fetchIndexEntries(v2, depth: depth + 1);
      }
      final base = normalized.replaceFirst(RegExp(r'/repo\.json$'), '');
      return _fetchIndexEntries('$base/index.min.json', depth: depth + 1);
    }

    // Index points at a separate ExtensionList body.
    final listUrl = decoded.extensionListUrl?.trim();
    if ((decoded.entries.isEmpty) && listUrl != null && listUrl.isNotEmpty) {
      return _fetchIndexEntries(listUrl, depth: depth + 1);
    }

    return decoded.entries;
  }

  Future<ExtensionSource> install(
    ExtensionIndexEntry entry, {
    required String repoUrl,
  }) async {
    if (entry.sourceCodeLanguage == SourceCodeLanguage.unsupported) {
      throw UnsupportedExtensionLanguageException(
        entry.sourceCodeLanguage,
        name: entry.name,
      );
    }
    if (entry.isJs) {
      return installJs(entry, repoUrl: repoUrl);
    }
    if (entry.isDart) {
      return installDart(entry, repoUrl: repoUrl);
    }

    final dir = await _extensionsDir();
    final apkPath = p.join(dir.path, '${entry.pkg}.apk');
    final baseUrl = repoUrl.replaceFirst(RegExp(r'/[^/]*$'), '');
    final resolved = _resolveApkUrl(baseUrl, entry.apkUrl);

    final apkFile = File(apkPath);
    if (apkFile.existsSync()) {
      try {
        await Process.run('chmod', ['+w', apkPath]);
      } catch (_) {}
      try {
        apkFile.deleteSync();
      } catch (_) {}
    }
    await _downloadApk(resolved, apkPath);

    await _refreshTrustFingerprints();
    final signing = await _apkSignatures.inspect(apkPath);
    if (!await _trust.isTrusted(signing)) {
      throw UntrustedExtensionException(signing);
    }

    return _finishInstall(
      entry: entry,
      repoUrl: repoUrl,
      apkPath: apkPath,
      resolved: resolved,
      signing: signing,
    );
  }

  /// Fetch JS `sourceCodeUrl` text and persist — no Dalvik, no APK trust gate.
  Future<ExtensionSource> installJs(
    ExtensionIndexEntry entry, {
    required String repoUrl,
  }) async {
    final rawUrl = entry.sourceCodeUrl;
    if (rawUrl == null || rawUrl.isEmpty) {
      throw StateError(
        'JavaScript extension missing sourceCodeUrl: ${entry.name}',
      );
    }
    final url = resolveExtensionSourceCodeUrl(rawUrl, repoUrl);
    final id = entry.pkg;
    if (id.isEmpty) {
      throw StateError('JavaScript extension missing id: ${entry.name}');
    }

    final res = await _http.get(Uri.parse(url));
    if (res.statusCode != 200) {
      throw HttpException(
        'JS source download failed: ${res.statusCode} at $url',
      );
    }
    final body = res.body;
    if (body.trim().isEmpty) {
      throw StateError('JS source body empty at $url');
    }

    final header = parseMangayomiSourcesHeader(body);
    final apiUrl = (entry.apiUrl != null && entry.apiUrl!.isNotEmpty)
        ? entry.apiUrl
        : (header['apiUrl']?.isNotEmpty == true ? header['apiUrl'] : null);
    final hasCloudflare =
        entry.hasCloudflare || header['hasCloudflare'] == 'true';
    final headerItem = header['itemType'];
    final itemType = (entry.itemType != null && entry.itemType!.isNotEmpty)
        ? entry.itemType!
        : (headerItem != null && headerItem.isNotEmpty ? headerItem : 'manga');

    final src = ExtensionSource(
      id: id,
      sourceId: id,
      name: entry.name,
      version: entry.version,
      lang: entry.lang,
      apkPath: '',
      className: '',
      iconUrl: entry.iconUrl,
      baseUrl: entry.baseUrl,
      sourceCodeUrl: url,
      repoUrl: repoUrl,
      apiUrl: apiUrl,
      hasCloudflare: hasCloudflare,
      itemType: itemType,
      sourceCode: body,
      sourceCodeLanguage: SourceCodeLanguage.js,
      isInstalled: true,
      isActive: true,
      isNsfw: entry.isNsfw,
    );
    await _repos.extensions.insertExtensionSource(src);
    return src;
  }

  /// Install a JS extension from inlined [sourceCode] (Plugin SDK samples).
  Future<ExtensionSource> installJsFromSourceCode({
    required String sourceCode,
    required String pkg,
    String repoUrl = 'asset://koma-plugin-sdk',
    String? name,
    String? version,
    String? lang,
    String? baseUrl,
    String? iconUrl,
    bool isNsfw = false,
  }) async {
    final body = sourceCode.trim();
    if (body.isEmpty) {
      throw StateError('JS source body empty');
    }
    if (pkg.isEmpty) {
      throw StateError('JS extension missing pkg id');
    }
    final header = parseMangayomiSourcesHeader(body);
    final apiUrl =
        header['apiUrl']?.isNotEmpty == true ? header['apiUrl'] : null;
    final hasCloudflare = header['hasCloudflare'] == 'true';
    final itemType = (header['itemType'] != null && header['itemType']!.isNotEmpty)
        ? header['itemType']!
        : 'manga';
    final resolvedName = name ??
        (header['name']?.isNotEmpty == true ? header['name'] : null) ??
        RegExp(r'"?name"?\s*:\s*"([^"]*)"').firstMatch(body)?.group(1) ??
        pkg;
    final src = ExtensionSource(
      id: pkg,
      sourceId: pkg,
      name: resolvedName,
      version: version ??
          (header['version']?.isNotEmpty == true ? header['version'] : null) ??
          RegExp(r'"?version"?\s*:\s*"([^"]*)"').firstMatch(body)?.group(1) ??
          '1.0.0',
      lang: lang ??
          (header['lang']?.isNotEmpty == true ? header['lang'] : null) ??
          RegExp(r'"?lang"?\s*:\s*"([^"]*)"').firstMatch(body)?.group(1) ??
          'en',
      apkPath: '',
      className: '',
      iconUrl: iconUrl ??
          (header['iconUrl']?.isNotEmpty == true ? header['iconUrl'] : null) ??
          RegExp(r'"?iconUrl"?\s*:\s*"([^"]*)"').firstMatch(body)?.group(1),
      baseUrl: baseUrl ??
          (header['baseUrl']?.isNotEmpty == true ? header['baseUrl'] : null) ??
          RegExp(r'"?baseUrl"?\s*:\s*"([^"]*)"').firstMatch(body)?.group(1) ??
          '',
      sourceCodeUrl: 'asset://$pkg',
      repoUrl: repoUrl,
      apiUrl: apiUrl ??
          RegExp(r'"?apiUrl"?\s*:\s*"([^"]*)"').firstMatch(body)?.group(1),
      hasCloudflare: hasCloudflare,
      itemType: itemType,
      sourceCode: body,
      sourceCodeLanguage: SourceCodeLanguage.js,
      isInstalled: true,
      isActive: true,
      isNsfw: isNsfw,
    );
    await _repos.extensions.insertExtensionSource(src);
    return src;
  }

  /// Fetch Dart `sourceCodeUrl` text and persist — same shape as [installJs].
  Future<ExtensionSource> installDart(
    ExtensionIndexEntry entry, {
    required String repoUrl,
  }) async {
    final rawUrl = entry.sourceCodeUrl;
    if (rawUrl == null || rawUrl.isEmpty) {
      throw StateError(
        'Dart extension missing sourceCodeUrl: ${entry.name}',
      );
    }
    final url = resolveExtensionSourceCodeUrl(rawUrl, repoUrl);
    final id = entry.pkg;
    if (id.isEmpty) {
      throw StateError('Dart extension missing id: ${entry.name}');
    }

    final res = await _http.get(Uri.parse(url));
    if (res.statusCode != 200) {
      throw HttpException(
        'Dart source download failed: ${res.statusCode} at $url',
      );
    }
    final body = res.body;
    if (body.trim().isEmpty) {
      throw StateError('Dart source body empty at $url');
    }

    final header = parseMangayomiSourcesHeader(body);
    final apiUrl = (entry.apiUrl != null && entry.apiUrl!.isNotEmpty)
        ? entry.apiUrl
        : (header['apiUrl']?.isNotEmpty == true ? header['apiUrl'] : null);
    final hasCloudflare =
        entry.hasCloudflare || header['hasCloudflare'] == 'true';
    final headerItem = header['itemType'];
    final itemType = (entry.itemType != null && entry.itemType!.isNotEmpty)
        ? entry.itemType!
        : (headerItem != null && headerItem.isNotEmpty ? headerItem : 'manga');

    final src = ExtensionSource(
      id: id,
      sourceId: id,
      name: entry.name,
      version: entry.version,
      lang: entry.lang,
      apkPath: '',
      className: '',
      iconUrl: entry.iconUrl,
      baseUrl: entry.baseUrl,
      sourceCodeUrl: url,
      repoUrl: repoUrl,
      apiUrl: apiUrl,
      hasCloudflare: hasCloudflare,
      itemType: itemType,
      sourceCode: body,
      sourceCodeLanguage: SourceCodeLanguage.dart,
      isInstalled: true,
      isActive: true,
      isNsfw: entry.isNsfw,
    );
    await _repos.extensions.insertExtensionSource(src);
    return src;
  }

  /// After the user confirms Trust on an [UntrustedExtensionException], call
  /// this to persist trust and complete the pending install.
  Future<ExtensionSource> trustAndInstall(
    ApkSigningInfo signing,
    ExtensionIndexEntry entry, {
    required String repoUrl,
  }) async {
    final dir = await _extensionsDir();
    final apkPath = p.join(dir.path, '${entry.pkg}.apk');
    if (!File(apkPath).existsSync()) {
      throw StateError('APK missing for trust install: $apkPath');
    }
    await _trust.trust(signing);
    final baseUrl = repoUrl.replaceFirst(RegExp(r'/[^/]*$'), '');
    final resolved = _resolveApkUrl(baseUrl, entry.apkUrl);
    return _finishInstall(
      entry: entry,
      repoUrl: repoUrl,
      apkPath: apkPath,
      resolved: resolved,
      signing: signing,
    );
  }

  Future<ExtensionSource> _finishInstall({
    required ExtensionIndexEntry entry,
    required String repoUrl,
    required String apkPath,
    required String resolved,
    required ApkSigningInfo signing,
  }) async {
    final iconUrl = await _iconUrlForEntry(entry);
    final sourceCodeUrl = resolved;

    final desc = await _keiyoushi.loadExtension(
      apkPath: apkPath,
      className: entry.className,
      preferredSourceId: entry.sources.isNotEmpty
          ? '${entry.sources.first['id'] ?? ''}'.trim().isEmpty
              ? null
              : '${entry.sources.first['id']}'
          : null,
    );
    final nativeId = (desc['id'] as String?) ?? '';
    final sourceId = (desc['sourceId'] as String?) ?? '';
    if (nativeId.isEmpty) {
      throw Exception('Native bridge returned no ID for ${entry.name}');
    }

    // Prefer the baseUrl the loaded extension reports itself (authoritative
    // `source.baseUrl` from the APK) over the index entry — keiyoushi's v2
    // index format only exposes `sources[].homeUrl`, and not every repo entry
    // carries a `baseUrl`, so the installed source's Referer would otherwise
    // be missing and hotlink-protected image CDNs (fmcdn, etc.) return 403.
    final nativeBaseUrl = (desc['baseUrl'] as String?) ?? '';
    final firstSource = entry.sources.isNotEmpty ? entry.sources.first : null;
    final src = ExtensionSource(
      id: nativeId,
      sourceId: sourceId,
      name: (desc['name'] as String?) ?? entry.name,
      version: entry.version,
      lang: (desc['lang'] as String?) ?? entry.lang,
      apkPath: apkPath,
      className: entry.className ?? '',
      iconUrl: iconUrl,
      baseUrl: nativeBaseUrl.isNotEmpty
          ? nativeBaseUrl
          : entry.baseUrl ?? firstSource?['baseUrl'] as String?,
      sourceCodeUrl: sourceCodeUrl,
      repoUrl: repoUrl,
      sourceCode: '',
      sourceCodeLanguage: SourceCodeLanguage.mihon,
      pkgName: signing.packageName,
      versionCode: signing.versionCode,
      signatureHash: signing.primarySignature ?? '',
      isActive: true,
      isNsfw: entry.isNsfw,
    );
    await _repos.extensions.insertExtensionSource(src);
    return src;
  }

  /// Discard a downloaded APK after the user declines to trust it.
  Future<void> discardUntrustedApk(ExtensionIndexEntry entry) async {
    final dir = await _extensionsDir();
    final apkPath = p.join(dir.path, '${entry.pkg}.apk');
    try {
      final f = File(apkPath);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  Future<void> uninstall(ExtensionSource src) async {
    if (src.isJs || src.isDart) {
      await _repos.extensions.deleteExtensionSource(src.sourceId);
      return;
    }

    final installed = await listInstalled();
    for (final s in installed) {
      if (s.apkPath == src.apkPath) {
        // Must use sourceId (bridge/hex key). Model.id is often Mihon nativeId.
        await _repos.extensions.deleteExtensionSource(s.sourceId);
      }
    }
    try {
      await _keiyoushi.unloadExtension(src.sourceId);
    } catch (_) {}
    try {
      final f = File(src.apkPath);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// Save Source URL to Isar and apply it to a live Mihon [HttpSource].
  ///
  /// JS/Dart pick up [ExtensionSource.baseUrl] on the next eval bind. Mihon
  /// needs an explicit Dalvik override — the APK's `baseUrl` field is otherwise
  /// immutable from Flutter.
  Future<ExtensionSource> applySourceBaseUrl(
    ExtensionSource src,
    String? rawUrl,
  ) async {
    final normalized = normalizeSourceBaseUrl(rawUrl);
    final updated = ExtensionSource(
      id: src.id,
      sourceId: src.sourceId,
      name: src.name,
      version: src.version,
      versionLast: src.versionLast,
      lang: src.lang,
      apkPath: src.apkPath,
      className: src.className,
      iconUrl: src.iconUrl,
      baseUrl: normalized,
      sourceCodeUrl: src.sourceCodeUrl,
      repoUrl: src.repoUrl,
      apiUrl: src.apiUrl,
      hasCloudflare: src.hasCloudflare,
      itemType: src.itemType,
      sourceCode: src.sourceCode,
      sourceCodeLanguage: src.sourceCodeLanguage,
      pkgName: src.pkgName,
      versionCode: src.versionCode,
      signatureHash: src.signatureHash,
      isInstalled: src.isInstalled,
      isActive: src.isActive,
      isNsfw: src.isNsfw,
      isPinned: src.isPinned,
      isObsolete: src.isObsolete,
      createdAt: src.createdAt,
      updatedAt: DateTime.now(),
    );
    await _repos.extensions.insertExtensionSource(updated);

    if (src.isJs || src.isDart || src.apkPath.isEmpty) {
      return updated;
    }

    final sid = src.sourceId.isNotEmpty ? src.sourceId : src.id;
    if (normalized == null) {
      // Cleared — reload APK without override to restore the packaged domain.
      try {
        await _keiyoushi.unloadExtension(sid);
      } catch (_) {}
      try {
        final desc = await _keiyoushi.loadExtension(
          apkPath: src.apkPath,
          className: src.className.isEmpty ? null : src.className,
          preferredSourceId: src.id.isNotEmpty ? src.id : null,
        );
        final native = (desc['nativeBaseUrl'] as String?) ??
            (desc['baseUrl'] as String?);
        if (native != null && native.trim().isNotEmpty) {
          final restored = ExtensionSource(
            id: updated.id,
            sourceId: updated.sourceId,
            name: updated.name,
            version: updated.version,
            versionLast: updated.versionLast,
            lang: updated.lang,
            apkPath: updated.apkPath,
            className: updated.className,
            iconUrl: updated.iconUrl,
            baseUrl: native.trim(),
            sourceCodeUrl: updated.sourceCodeUrl,
            repoUrl: updated.repoUrl,
            apiUrl: updated.apiUrl,
            hasCloudflare: updated.hasCloudflare,
            itemType: updated.itemType,
            sourceCode: updated.sourceCode,
            sourceCodeLanguage: updated.sourceCodeLanguage,
            pkgName: updated.pkgName,
            versionCode: updated.versionCode,
            signatureHash: updated.signatureHash,
            isInstalled: updated.isInstalled,
            isActive: updated.isActive,
            isNsfw: updated.isNsfw,
            isPinned: updated.isPinned,
            isObsolete: updated.isObsolete,
            createdAt: updated.createdAt,
            updatedAt: DateTime.now(),
          );
          await _repos.extensions.insertExtensionSource(restored);
          return restored;
        }
      } catch (_) {}
      return updated;
    }

    // Always unload+reload with override so Dalvik captures the APK's packaged
    // host (for OkHttp rewrite) before applying the new URL. Live field mutation
    // alone misses extensions that hardcode the old domain in request builders.
    try {
      await _keiyoushi.unloadExtension(sid);
    } catch (_) {}
    try {
      await _keiyoushi.loadExtension(
        apkPath: src.apkPath,
        className: src.className.isEmpty ? null : src.className,
        preferredSourceId: src.id.isNotEmpty ? src.id : null,
        baseUrlOverride: normalized,
      );
    } catch (_) {
      // Fall back to live override if reload fails (source may still be loaded).
      try {
        await _keiyoushi.setBaseUrlOverride(
          sourceId: sid,
          baseUrl: normalized,
        );
      } catch (_) {}
    }
    return updated;
  }

  Future<void> updateSource(
    ExtensionSource src,
    ExtensionIndexEntry entry,
    String repoUrl,
  ) async {
    if (entry.sourceCodeLanguage == SourceCodeLanguage.unsupported) {
      throw UnsupportedExtensionLanguageException(
        entry.sourceCodeLanguage,
        name: entry.name,
      );
    }
    if (entry.isJs || src.isJs || entry.isDart || src.isDart) {
      await _updateScriptSource(
        src,
        entry,
        repoUrl,
        language: entry.isDart || src.isDart
            ? SourceCodeLanguage.dart
            : SourceCodeLanguage.js,
      );
      return;
    }

    await _keiyoushi.unloadExtension(src.sourceId);

    final dir = await _extensionsDir();
    final newApkPath = p.join(dir.path, '${entry.pkg}.apk');
    final baseUrl = repoUrl.replaceFirst(RegExp(r'/[^/]*$'), '');
    final resolved = _resolveApkUrl(baseUrl, entry.apkUrl);

    final apkFile = File(newApkPath);
    if (apkFile.existsSync()) {
      try {
        await Process.run('chmod', ['+w', newApkPath]);
      } catch (_) {}
      try {
        apkFile.deleteSync();
      } catch (_) {}
    }

    await _downloadApk(resolved, newApkPath);

    await _refreshTrustFingerprints();
    final signing = await _apkSignatures.inspect(newApkPath);
    if (!await _trust.isTrusted(signing)) {
      throw UntrustedExtensionException(signing);
    }

    await _finishUpdate(
      src: src,
      entry: entry,
      newApkPath: newApkPath,
      signing: signing,
    );
  }

  Future<void> _updateScriptSource(
    ExtensionSource src,
    ExtensionIndexEntry entry,
    String repoUrl, {
    required String language,
  }) async {
    final url = entry.sourceCodeUrl;
    if (url == null || url.isEmpty) {
      throw StateError(
        '${language == SourceCodeLanguage.dart ? 'Dart' : 'JavaScript'} '
        'extension missing sourceCodeUrl: ${entry.name}',
      );
    }
    final res = await _http.get(Uri.parse(url));
    if (res.statusCode != 200) {
      throw HttpException(
        'Source download failed: ${res.statusCode} at $url',
      );
    }
    final body = res.body;
    if (body.trim().isEmpty) {
      throw StateError('Source body empty at $url');
    }

    final id = entry.pkg.isNotEmpty ? entry.pkg : src.sourceId;
    if (src.sourceId.isNotEmpty && src.sourceId != id) {
      await _repos.extensions.deleteExtensionSource(src.sourceId);
    }

    await _repos.extensions.insertExtensionSource(
      src.copyWith(
        id: id,
        sourceId: id,
        name: entry.name,
        version: entry.version,
        versionLast: entry.version,
        lang: entry.lang,
        apkPath: '',
        className: '',
        iconUrl: entry.iconUrl ?? src.iconUrl,
        baseUrl: entry.baseUrl ?? src.baseUrl,
        sourceCodeUrl: url,
        repoUrl: repoUrl,
        sourceCode: body,
        sourceCodeLanguage: language,
        isInstalled: true,
        isObsolete: false,
        isActive: true,
        isNsfw: entry.isNsfw,
        updatedAt: DateTime.now(),
      ),
    );
  }

  /// After Trust on an update [UntrustedExtensionException], persist trust and
  /// finish loading the already-downloaded APK.
  Future<void> trustAndUpdate(
    ApkSigningInfo signing,
    ExtensionSource src,
    ExtensionIndexEntry entry,
  ) async {
    final dir = await _extensionsDir();
    final newApkPath = p.join(dir.path, '${entry.pkg}.apk');
    if (!File(newApkPath).existsSync()) {
      throw StateError('APK missing for trust update: $newApkPath');
    }
    await _trust.trust(signing);
    await _finishUpdate(
      src: src,
      entry: entry,
      newApkPath: newApkPath,
      signing: signing,
    );
  }

  Future<void> _finishUpdate({
    required ExtensionSource src,
    required ExtensionIndexEntry entry,
    required String newApkPath,
    required ApkSigningInfo signing,
  }) async {
    final desc = await _keiyoushi.loadExtension(
      apkPath: newApkPath,
      className: entry.className,
      preferredSourceId: src.id.isNotEmpty ? src.id : null,
      // Keep the user's Source URL override across APK updates.
      baseUrlOverride: (src.baseUrl != null && src.baseUrl!.trim().isNotEmpty)
          ? src.baseUrl!.trim()
          : null,
    );
    final newSourceId = (desc['sourceId'] as String?) ?? '';
    final nativeId = (desc['id'] as String?) ?? '';
    final nativeBaseUrl = (desc['nativeBaseUrl'] as String?) ??
        (desc['baseUrl'] as String?) ??
        '';

    // The new APK can report a different sourceId (keiyoushi rotates IDs on
    // release). delete-then-insert rather than relying on Isar's
    // `@Index(unique, replace)` — that only collapses rows sharing the SAME
    // sourceId, so a rotated ID would otherwise leave a stale duplicate row.
    if (src.sourceId.isNotEmpty) {
      await _repos.extensions.deleteExtensionSource(src.sourceId);
    }
    final preservedBase = (src.baseUrl != null && src.baseUrl!.trim().isNotEmpty)
        ? src.baseUrl!.trim()
        : (nativeBaseUrl.isNotEmpty ? nativeBaseUrl : src.baseUrl);
    await _repos.extensions.insertExtensionSource(
      src.copyWith(
        id: nativeId.isNotEmpty ? nativeId : newSourceId,
        sourceId: newSourceId,
        apkPath: newApkPath,
        version: entry.version,
        versionLast: entry.version,
        isObsolete: false,
        pkgName: signing.packageName,
        versionCode: signing.versionCode,
        signatureHash: signing.primarySignature ?? '',
        isActive: true,
        iconUrl: await _iconUrlForEntry(entry),
        baseUrl: preservedBase,
      ),
    );
  }

  Future<void> checkForUpdates(
    List<ExtensionIndexEntry> freshEntries,
    String repoUrl,
  ) async {
    if (freshEntries.isEmpty) return;

    final installed = await listInstalled();
    // Only compare against sources installed from this repo — JS catalogs often
    // share pkg ids across forks (e.g. MangaFire 0.2.20 on entityJY vs 0.1.25
    // on kodjodevf). Cross-repo matches must not downgrade versionLast.
    final scoped = installed
        .where((s) => s.repoUrl == null || s.repoUrl!.isEmpty || s.repoUrl == repoUrl)
        .toList();
    if (scoped.isEmpty) return;

    // Per installed source: highest version in this index that matches it.
    final bestBySourceId = <String, String>{};

    void consider(ExtensionSource match, String entryVersion) {
      if (match.sourceId.isEmpty) return;
      final current = bestBySourceId[match.sourceId];
      if (current == null || compareVersions(current, entryVersion) < 0) {
        bestBySourceId[match.sourceId] = entryVersion;
      }
    }

    for (final entry in freshEntries) {
      if (entry.isJs || entry.isDart) {
        for (final isrc in scoped) {
          if (!isrc.isJs && !isrc.isDart) continue;
          final hit = isrc.sourceId == entry.pkg ||
              isrc.id == entry.pkg ||
              (isrc.sourceCodeUrl != null &&
                  isrc.sourceCodeUrl!.isNotEmpty &&
                  isrc.sourceCodeUrl == entry.sourceCodeUrl);
          if (hit) consider(isrc, entry.version);
        }
        continue;
      }

      for (final s in entry.sources) {
        final className = s['className'] as String? ?? '';
        if (className.isEmpty) continue;
        for (final isrc in scoped) {
          if (isrc.className == className) consider(isrc, entry.version);
        }
      }
    }

    for (final src in scoped) {
      final best = bestBySourceId[src.sourceId];
      if (best == null) continue;

      if (compareVersions(src.version, best) < 0) {
        // Index has a strictly newer version.
        if (src.versionLast == best) continue;
        await _repos.extensions.insertExtensionSource(
          src.copyWith(versionLast: best),
        );
      } else if (src.versionLast != null &&
          src.versionLast!.isNotEmpty &&
          src.versionLast != src.version &&
          compareVersions(src.version, src.versionLast!) >= 0) {
        // Clear stale badges (e.g. older fork version previously written).
        await _repos.extensions.insertExtensionSource(
          src.copyWith(versionLast: src.version),
        );
      }
    }
  }

  /// When [autoInstall] is enabled (Mangayomi `autoUpdateExtensions` parity),
  /// download and reload every installed source whose `versionLast` differs
  /// from `version`. Skipped sources (missing index entry) are left as-is.
  Future<int> autoInstallAvailableUpdates() {
    final inFlight = _autoInstallInFlight;
    if (inFlight != null) return inFlight;
    final future = _autoInstallAvailableUpdatesBody();
    _autoInstallInFlight = future;
    return future.whenComplete(() {
      if (identical(_autoInstallInFlight, future)) {
        _autoInstallInFlight = null;
      }
    });
  }

  Future<int> _autoInstallAvailableUpdatesBody() async {
    final installed = await listInstalled();
    final outdated = installed.where((s) => s.isUpdateAvailable).toList();
    if (outdated.isEmpty) return 0;

    final repos = await listRepos();
    final enabledRepos = repos.where((r) => r.enabled).toList();
    final indexByRepoUrl = <String, List<ExtensionIndexEntry>>{};
    var updated = 0;

    for (final src in outdated) {
      try {
        ExtensionRepo? repo;
        if (src.repoUrl != null && src.repoUrl!.isNotEmpty) {
          for (final r in enabledRepos) {
            if (r.url == src.repoUrl) {
              repo = r;
              break;
            }
          }
        }
        repo ??= enabledRepos.isEmpty ? null : enabledRepos.first;
        if (repo == null) continue;

        final entries = indexByRepoUrl[repo.url] ??= await fetchIndex(repo);
        final matches = <ExtensionIndexEntry>[];
        for (final e in entries) {
          if (src.isJs || src.isDart) {
            if ((e.isJs || e.isDart) &&
                (e.pkg == src.sourceId ||
                    e.pkg == src.id ||
                    (src.sourceCodeUrl != null &&
                        e.sourceCodeUrl == src.sourceCodeUrl))) {
              matches.add(e);
            }
            continue;
          }
          if (src.className.isNotEmpty && e.className == src.className) {
            matches.add(e);
          }
        }
        if (matches.isEmpty) continue;
        // [entries] are already from [repo]; skip if this isn't the install repo
        // when the source has one (avoid installing an older fork).
        if (src.repoUrl != null &&
            src.repoUrl!.isNotEmpty &&
            repo.url != src.repoUrl) {
          continue;
        }
        final target = src.versionLast;
        ExtensionIndexEntry? match;
        if (target != null &&
            target.isNotEmpty &&
            compareVersions(src.version, target) < 0) {
          match = matches.where((e) => e.version == target).firstOrNull;
        }
        match ??= () {
          matches.sort((a, b) => compareVersions(b.version, a.version));
          for (final e in matches) {
            if (compareVersions(src.version, e.version) < 0) return e;
          }
          return null;
        }();
        if (match == null) continue;
        await updateSource(src, match, repo.url);
        updated++;
      } catch (_) {
        // One bad APK must not block the rest (same pattern as library poll).
      }
    }
    return updated;
  }

  Future<void> checkForObsoleteSources(
    List<ExtensionIndexEntry> freshEntries,
    String repoUrl,
  ) async {
    if (freshEntries.isEmpty) return;

    final knownClassNames = <String>{};
    final knownScriptIds = <String>{};
    for (final entry in freshEntries) {
      if ((entry.isJs || entry.isDart) && entry.pkg.isNotEmpty) {
        knownScriptIds.add(entry.pkg);
      }
      for (final s in entry.sources) {
        final className = s['className'] as String? ?? '';
        if (className.isNotEmpty) knownClassNames.add(className);
      }
    }
    if (knownClassNames.isEmpty && knownScriptIds.isEmpty) return;

    final installed = await listInstalled();
    final toUpdate = <ExtensionSource>[];
    for (final src in installed) {
      if (src.repoUrl != repoUrl) continue;
      final bool isNowObsolete;
      if (src.isJs || src.isDart) {
        if (knownScriptIds.isEmpty) continue;
        isNowObsolete = !knownScriptIds.contains(src.sourceId) &&
            !knownScriptIds.contains(src.id);
      } else {
        if (knownClassNames.isEmpty) continue;
        isNowObsolete = !knownClassNames.contains(src.className);
      }
      if (src.isObsolete != isNowObsolete) {
        toUpdate.add(
          src.copyWith(isObsolete: isNowObsolete),
        );
      }
    }
    for (final s in toUpdate) {
      await _repos.extensions.insertExtensionSource(s);
    }
  }

  Future<List<ExtensionSource>> listInstalled() =>
      _repos.extensions.getInstalledExtensions();

  /// Probe every installed APK: auto-trust if fingerprint ∈ repo keys or
  /// user trust set; otherwise unload + mark inactive (Untrusted).
  Future<int> reconcileTrust() async {
    // When a repo key fetch fails (offline start), repo-signed sources cannot
    // be verified. Do not demote them: an offline launch would otherwise
    // unload every extension and leave reading broken after reconnecting.
    final keysFresh = await refreshRepoSigningKeys();
    final installed = await listInstalled();
    final byApk = <String, List<ExtensionSource>>{};
    for (final s in installed) {
      if (s.apkPath.isEmpty) continue;
      byApk.putIfAbsent(s.apkPath, () => []).add(s);
    }

    var changed = 0;
    for (final MapEntry(:key, :value) in byApk.entries) {
      final apkPath = key;
      final sources = value;
      if (!File(apkPath).existsSync()) continue;
      try {
        final info = await _apkSignatures.inspect(apkPath);
        final trusted = await _trust.isTrusted(info);
        for (final src in sources) {
          var next = src.copyWith(
            pkgName: info.packageName,
            versionCode: info.versionCode,
            signatureHash: info.primarySignature ?? '',
          );
          if (trusted) {
            if (!src.isActive) {
              try {
                await _keiyoushi.loadExtension(
                  apkPath: apkPath,
                  className: src.className.isEmpty ? null : src.className,
                  preferredSourceId: src.id.isNotEmpty ? src.id : null,
                  baseUrlOverride:
                      (src.baseUrl != null && src.baseUrl!.trim().isNotEmpty)
                          ? src.baseUrl!.trim()
                          : null,
                );
              } catch (_) {}
              next = next.copyWith(isActive: true);
              changed++;
            } else if (src.pkgName != next.pkgName ||
                src.signatureHash != next.signatureHash ||
                src.versionCode != next.versionCode) {
              changed++;
            } else {
              continue;
            }
          } else {
            if (!keysFresh) {
              // Repo keys are missing because the fetch failed, not because
              // the signature is untrusted. Keep the source as it is.
              continue;
            }
            if (src.isActive) {
              try {
                await _keiyoushi.unloadExtension(src.sourceId);
              } catch (_) {}
              next = next.copyWith(isActive: false);
              changed++;
            } else if (src.pkgName != next.pkgName ||
                src.signatureHash != next.signatureHash) {
              changed++;
            } else {
              continue;
            }
          }
          await _repos.extensions.insertExtensionSource(next);
        }
      } catch (_) {
        // Keep existing rows if APK can't be parsed.
      }
    }
    return changed;
  }

  /// Trust an already-sideloaded Untrusted package and reactivate its sources.
  ///
  /// Only sources that share [sample]'s APK path are activated. Other untrusted
  /// APKs stay inactive until trusted individually.
  Future<void> trustExistingPackage(ExtensionSource sample) async {
    if (sample.apkPath.isEmpty) return;
    final info = await _apkSignatures.inspect(sample.apkPath);
    await _trust.trust(info);
    final installed = await listInstalled();
    final peers = installed
        .where((s) => s.apkPath == sample.apkPath && s.apkPath.isNotEmpty)
        .toList(growable: false);
    for (final src in peers) {
      try {
        await _keiyoushi.loadExtension(
          apkPath: src.apkPath,
          className: src.className.isEmpty ? null : src.className,
          preferredSourceId: src.id.isNotEmpty ? src.id : null,
          baseUrlOverride:
              (src.baseUrl != null && src.baseUrl!.trim().isNotEmpty)
                  ? src.baseUrl!.trim()
                  : null,
        );
      } catch (_) {}
      await _repos.extensions.insertExtensionSource(
        src.copyWith(
          isActive: true,
          pkgName: info.packageName,
          versionCode: info.versionCode,
          signatureHash: info.primarySignature ?? '',
        ),
      );
    }
  }

  /// Settings → revoke all user-trusted fingerprints, then re-evaluate APKs.
  Future<int> revokeAllTrusted() async {
    await _trust.revokeAll();
    return reconcileTrust();
  }

  /// Translate any source identifier (old Mihon numeric ID or hex sourceId)
  /// to the hex sourceId used by the DalvikServer cache. Falls back to
  /// [sourceId] if no match is found in installed extensions.
  Future<String> resolveSourceId(String sourceId) async {
    final installed = await listInstalled();
    // Direct hex match — already correct
    if (installed.any((e) => e.sourceId == sourceId)) return sourceId;
    // Look up by old Mihon numeric ID (stored in ext.id)
    for (final ext in installed) {
      if (ext.id == sourceId) return ext.sourceId;
    }
    return sourceId;
  }

  /// Make sure a Mihon APK source is loaded in Dalvik before reading.
  ///
  /// Dalvik keeps loaded extensions in memory only. If that cache is lost
  /// (or loading failed while offline), calls fail with "Source not loaded…".
  /// Load the installed APK again so the next call succeeds.
  /// Returns false for script sources, missing APKs, or a failed load.
  Future<bool> ensureDalvikSourceLoaded(String sourceId) async {
    final installed = await listInstalled();
    ExtensionSource? ext;
    for (final s in installed) {
      if (s.sourceId == sourceId || s.id == sourceId) {
        ext = s;
        break;
      }
    }
    if (ext == null || ext.isJs || ext.isDart) return false;
    if (ext.apkPath.isEmpty || !File(ext.apkPath).existsSync()) return false;
    try {
      final desc = await _keiyoushi.loadExtension(
        apkPath: ext.apkPath,
        className: ext.className.isEmpty ? null : ext.className,
        preferredSourceId: ext.id.isNotEmpty ? ext.id : null,
        baseUrlOverride:
            (ext.baseUrl != null && ext.baseUrl!.trim().isNotEmpty)
                ? ext.baseUrl!.trim()
                : null,
      );
      final loadedId = (desc['sourceId'] as String?)?.trim() ?? '';
      return loadedId.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<void> reloadAll() {
    final inFlight = _reloadAllInFlight;
    if (inFlight != null) return inFlight;
    final future = _reloadAllBody();
    _reloadAllInFlight = future;
    return future.whenComplete(() {
      if (identical(_reloadAllInFlight, future)) {
        _reloadAllInFlight = null;
      }
    });
  }

  Future<void> _reloadAllBody() async {
    // Refresh repo signing keys + demote Untrusted before touching Dalvik.
    await reconcileTrust();
    final installed = await listInstalled();
    for (final src in installed) {
      if (!src.isActive) continue;
      // JS/Dart sources have no APK — skip Dalvik loadExtension.
      if (src.isJs || src.isDart || src.apkPath.isEmpty) continue;
      if (!File(src.apkPath).existsSync()) {
        await _repos.extensions.deleteExtensionSource(src.sourceId);
        continue;
      }
      try {
        final desc = await _keiyoushi.loadExtension(
          apkPath: src.apkPath,
          className: src.className.isEmpty ? null : src.className,
          preferredSourceId: src.id.isNotEmpty ? src.id : null,
          baseUrlOverride:
              (src.baseUrl != null && src.baseUrl!.trim().isNotEmpty)
                  ? src.baseUrl!.trim()
                  : null,
        );
        final nativeId = (desc['id'] as String?) ?? '';
        final newSourceId = (desc['sourceId'] as String?) ?? '';
        if (nativeId.isEmpty) continue;

        if (src.id != nativeId || src.sourceId != newSourceId) {
          await _repos.extensions.deleteExtensionSource(src.sourceId);
          await _repos.extensions.insertExtensionSource(
            src.copyWith(id: nativeId, sourceId: newSourceId),
          );
        }

        // Backfill baseUrl from the loaded extension's own `source.baseUrl`
        // when it's missing — sources installed before keiyoushi's v2 index
        // (which exposes `sources[].homeUrl`, not `baseUrl`) have an empty
        // baseUrl, so their image requests carried no Referer and hotlink-
        // protected CDNs (fmcdn.mfcdn.net for mangafox) returned 403.
        final nativeBaseUrl = (desc['baseUrl'] as String?) ?? '';
        if (src.baseUrl == null || src.baseUrl!.isEmpty) {
          if (nativeBaseUrl.isNotEmpty) {
            await _repos.extensions.insertExtensionSource(
              src.copyWith(baseUrl: nativeBaseUrl),
            );
          }
        }
      } catch (_) {}
    }
  }

  Future<Directory> _extensionsDir() async {
    final base = await AppStorage.support();
    final dir = Directory(p.join(base.path, 'extensions'));
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    try {
      await Process.run('chmod', ['-R', '+w', dir.path]);
    } catch (_) {}
    return dir;
  }

  String _resolveApkUrl(String baseUrl, String apkUrl) {
    if (apkUrl.isEmpty) return '';
    if (apkUrl.startsWith('http://') || apkUrl.startsWith('https://')) {
      return apkUrl;
    }
    if (apkUrl.contains('/')) {
      return '$baseUrl/$apkUrl';
    }
    return '$baseUrl/apk/$apkUrl';
  }

  Future<void> _downloadApk(String url, String destPath) async {
    final res = await _http.get(Uri.parse(url));
    if (res.statusCode != 200) {
      throw HttpException('APK download failed: ${res.statusCode} at $url');
    }
    await File(destPath).writeAsBytes(res.bodyBytes);
  }
}

/// Rewrite common GitHub *web* URLs to raw content URLs so fetches return
/// JSON/protobuf instead of an HTML page (`<!DOCTYPE html>` → FormatException).
String normalizeExtensionIndexUrl(String url) {
  var u = url.trim();
  while (u.endsWith('/') && u.length > 1) {
    u = u.substring(0, u.length - 1);
  }

  // github.com/org/repo/blob/branch/path → raw.githubusercontent.com/...
  final blob = RegExp(
    r'^https?://(?:www\.)?github\.com/([^/]+)/([^/]+)/blob/([^/]+)/(.*)$',
    caseSensitive: false,
  ).firstMatch(u);
  if (blob != null) {
    return 'https://raw.githubusercontent.com/'
        '${blob[1]}/${blob[2]}/${blob[3]}/${blob[4]}';
  }

  // github.com/org/repo/raw/branch/path → raw.githubusercontent.com/...
  final rawPath = RegExp(
    r'^https?://(?:www\.)?github\.com/([^/]+)/([^/]+)/raw/([^/]+)/(.*)$',
    caseSensitive: false,
  ).firstMatch(u);
  if (rawPath != null) {
    return 'https://raw.githubusercontent.com/'
        '${rawPath[1]}/${rawPath[2]}/${rawPath[3]}/${rawPath[4]}';
  }

  // github.com/org/repo/repo/index.(min.)json|pb (missing "raw") — Keiyoushi.
  final repoDir = RegExp(
    r'^https?://(?:www\.)?github\.com/([^/]+)/([^/]+)/repo/'
    r'(index(?:\.min)?\.(?:json|pb)|repo\.json)$',
    caseSensitive: false,
  ).firstMatch(u);
  if (repoDir != null) {
    return 'https://raw.githubusercontent.com/'
        '${repoDir[1]}/${repoDir[2]}/repo/${repoDir[3]}';
  }

  return u;
}
