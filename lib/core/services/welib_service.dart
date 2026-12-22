import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:html/dom.dart' show Element;
import 'package:html/parser.dart' as html_parser;

import '../models/source.dart';
import 'http/m_client.dart';

const kWelibDefaultBaseUrl = 'https://welib.gl';

/// Matches the fallback WebView UA so a session verified in the built-in
/// WebView stays valid for plain HTTP requests.
const _kWelibUserAgent =
    'Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/141.0.0.0 Mobile Safari/537.36';

const _welibLanguageCodes = {
  'english': 'en',
  'french': 'fr',
  'german': 'de',
  'spanish': 'es',
  'italian': 'it',
  'portuguese': 'pt',
  'russian': 'ru',
  'chinese': 'zh',
  'japanese': 'ja',
  'korean': 'ko',
  'dutch': 'nl',
  'polish': 'pl',
  'arabic': 'ar',
  'hindi': 'hi',
};

final _md5InHrefRe = RegExp(r'/md5/([a-fA-F0-9]{32})');
final _md5OnlyRe = RegExp(r'^[a-f0-9]{32}$');
final _formatRe = RegExp(
  r'^(epub|pdf|mobi|azw3|azw|fb2|djvu|cbz|cbr|txt|rtf|docx?|html|zip|rar|mp3|m4b)$',
  caseSensitive: false,
);
final _yearRe = RegExp(r'^(19|20)\d{2}$');
final _sizeRe = RegExp(r'^\d+(?:\.\d+)?\s*[KMG]B$', caseSensitive: false);
final _whitespaceRe = RegExp(r'\s+');

String normalizeWelibBaseUrl(String? raw) {
  var base = (raw ?? '').trim();
  if (base.isEmpty) return kWelibDefaultBaseUrl;
  if (!base.startsWith('http://') && !base.startsWith('https://')) {
    base = 'https://$base';
  }
  while (base.endsWith('/')) {
    base = base.substring(0, base.length - 1);
  }
  return base;
}

/// True when [html] is WeLib's human-check page instead of real content.
bool isWelibVerificationPage(String html) {
  if (html.trim().isEmpty) return false;
  final lower = html.toLowerCase();
  if (lower.contains('verify_captcha')) return true;
  if (lower.contains('id="captcha-form"') ||
      lower.contains("id='captcha-form'")) {
    return true;
  }
  if (lower.contains('h-captcha') && lower.contains('hcaptcha')) return true;
  return lower.contains('verify you are human');
}

class WelibHit {
  final String title;
  final String? author;
  final String? year;
  final String? size;
  final String? format;
  final String? language;
  final String? poster;
  final String md5;
  final String baseUrl;

  const WelibHit({
    required this.title,
    this.author,
    this.year,
    this.size,
    this.format,
    this.language,
    this.poster,
    required this.md5,
    this.baseUrl = kWelibDefaultBaseUrl,
  });

  String get detailPageUrl => '$baseUrl/md5/$md5';

  String get autoDownloadUrl => '$baseUrl/auto_download/$md5/0/0';
}

class WelibSearchResult {
  final List<WelibHit> hits;
  final bool needsVerification;

  const WelibSearchResult({
    this.hits = const [],
    this.needsVerification = false,
  });
}

String? _md5FromHref(String? href) {
  if (href == null) return null;
  return _md5InHrefRe.firstMatch(href)?.group(1)?.toLowerCase();
}

/// Parses WeLib search results (also used by the home page's popular list).
List<WelibHit> parseWelibSearchHtml(
  String html, {
  String baseUrl = kWelibDefaultBaseUrl,
}) {
  final base = normalizeWelibBaseUrl(baseUrl);
  final doc = html_parser.parse(html);
  final hits = <WelibHit>[];
  final seen = <String>{};

  for (final card in doc.querySelectorAll('div.book-card')) {
    final hit = _hitFromCard(card, base);
    if (hit == null || !seen.add(hit.md5)) continue;
    hits.add(hit);
  }
  if (hits.isNotEmpty) return hits;

  // Fallback for result lists without the `book-card` wrapper.
  for (final link in doc.querySelectorAll('a[href*="/md5/"]')) {
    final md5 = _md5FromHref(link.attributes['href']);
    if (md5 == null || !seen.add(md5)) continue;
    final heading = link.querySelector('h2, h3, h4');
    var title = (heading?.text ?? link.text).trim();
    if (title.isEmpty) {
      title =
          (link.querySelector('img[data-title]')?.attributes['data-title'] ??
                  '')
              .trim();
    }
    if (title.isEmpty) continue;
    hits.add(WelibHit(title: title, md5: md5, baseUrl: base));
  }
  return hits;
}

WelibHit? _hitFromCard(Element card, String baseUrl) {
  String? md5;
  for (final a in card.querySelectorAll('a[href*="/md5/"]')) {
    md5 = _md5FromHref(a.attributes['href']);
    if (md5 != null) break;
  }
  if (md5 == null) {
    for (final el in card.querySelectorAll('[data-md5]')) {
      final raw = (el.attributes['data-md5'] ?? '').trim().toLowerCase();
      if (_md5OnlyRe.hasMatch(raw)) {
        md5 = raw;
        break;
      }
    }
  }
  if (md5 == null) return null;

  var title = (card.querySelector('h2')?.text ?? '').trim();
  if (title.isEmpty) {
    title =
        (card.querySelector('img[data-title]')?.attributes['data-title'] ?? '')
            .trim();
  }
  if (title.isEmpty) return null;

  String? author;
  for (final a in card.querySelectorAll('a[href*="/search?q="]')) {
    final text = a.text.trim();
    if (text.isNotEmpty) {
      author = text;
      break;
    }
  }
  author ??=
      (card.querySelector('img[data-author]')?.attributes['data-author'] ?? '')
          .trim()
          .ifEmptyNull;

  String? format;
  String? language;
  String? year;
  String? size;

  void acceptToken(String raw) {
    final token = raw.replaceAll('·', ' ').trim();
    if (token.isEmpty) return;
    final lower = token.toLowerCase();
    if (format == null && _formatRe.hasMatch(lower)) {
      format = lower;
      return;
    }
    if (year == null && _yearRe.hasMatch(token)) {
      year = token;
      return;
    }
    if (size == null && _sizeRe.hasMatch(token)) {
      size = token.replaceAll(_whitespaceRe, ' ');
      return;
    }
    if (language == null && _welibLanguageCodes.containsKey(lower)) {
      language = token;
      return;
    }
  }

  final metadata =
      card.querySelector('div.mb-1.overflow-x-auto') ??
      card.querySelector('div.overflow-x-auto');
  if (metadata != null) {
    for (final span in metadata.querySelectorAll('span')) {
      for (final part in span.text.split('·')) {
        acceptToken(part);
      }
    }
  }
  if (format == null || language == null || year == null || size == null) {
    for (final span in card.querySelectorAll('span')) {
      for (final part in span.text.split('·')) {
        acceptToken(part);
      }
    }
  }

  var poster = (card.querySelector('img')?.attributes['src'] ?? '').trim();
  if (poster.isEmpty || poster.startsWith('data:')) poster = '';

  return WelibHit(
    title: title,
    author: author,
    year: year,
    size: size,
    format: format,
    language: language,
    poster: poster.isEmpty ? null : poster,
    md5: md5,
    baseUrl: baseUrl,
  );
}

extension on String {
  String? get ifEmptyNull => isEmpty ? null : this;
}

String? _resolveHttpUrl(String pageUrl, String href) {
  final trimmed = href.trim();
  if (trimmed.isEmpty) return null;
  final lower = trimmed.toLowerCase();
  if (lower.startsWith('#') || lower.startsWith('javascript:')) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  final resolved = uri.hasScheme
      ? uri
      : Uri.tryParse(pageUrl)?.resolveUri(uri);
  if (resolved == null) return null;
  if (resolved.scheme != 'http' && resolved.scheme != 'https') return null;
  return resolved.toString();
}

/// Finds the partner file link on a WeLib download page.
///
/// WeLib marks the ready link with `js-partner-download-link` and
/// "📚 Download now". A page with only `/slow_download/` or a countdown is
/// not resolved yet, so this returns null.
String? extractWelibDirectDownloadUrl(
  String html, {
  required String pageUrl,
}) {
  if (html.trim().isEmpty) return null;
  final baseHost = Uri.tryParse(pageUrl)?.host.toLowerCase() ?? '';
  final doc = html_parser.parse(html);
  for (final a in doc.querySelectorAll('a[href]')) {
    final cls = (a.attributes['class'] ?? '').toLowerCase();
    final text = a.text.toLowerCase();
    final isPartner = cls.contains('js-partner-download-link');
    final isDownloadNow =
        text.contains('download now') || text.contains('📚 download');
    if (!isPartner && !isDownloadNow) continue;
    final resolved = _resolveHttpUrl(pageUrl, a.attributes['href'] ?? '');
    if (resolved == null) continue;
    final uri = Uri.tryParse(resolved);
    if (uri == null) continue;
    final path = uri.path.toLowerCase();
    final sameHost = uri.host.toLowerCase() == baseHost;
    if (sameHost &&
        (path.contains('/slow_download/') ||
            path.contains('/fast_download/') ||
            path.contains('/auto_download/') ||
            path.contains('verify_captcha'))) {
      continue;
    }
    return resolved;
  }
  return null;
}

class _WelibPage {
  final String url;
  final int statusCode;
  final String body;
  final bool isBinary;

  const _WelibPage({
    required this.url,
    required this.statusCode,
    required this.body,
    this.isBinary = false,
  });
}

class WelibService {
  /// True when the last request hit WeLib's human-check page.
  bool needsVerification = false;

  void resetVerificationFlag() {
    needsVerification = false;
  }

  Future<WelibSearchResult> search(Source source, String query) async {
    resetVerificationFlag();
    final base = normalizeWelibBaseUrl(source.baseUrl);
    final params = <String>['q=${Uri.encodeQueryComponent(query.trim())}'];
    for (final ext in source.fileExtensions) {
      final clean = ext.trim().toLowerCase().replaceAll('.', '');
      if (clean.isNotEmpty) {
        params.add('ext=${Uri.encodeQueryComponent(clean)}');
      }
    }
    final lang = _languageCode(source.language);
    if (lang != null) params.add('lang=$lang');

    final page = await _get('$base/search?${params.join('&')}');
    if (page == null) return const WelibSearchResult();
    if (isWelibVerificationPage(page.body)) {
      needsVerification = true;
      return const WelibSearchResult(needsVerification: true);
    }
    if (page.statusCode < 200 || page.statusCode >= 300) {
      return const WelibSearchResult();
    }
    final hits = parseWelibSearchHtml(page.body, baseUrl: base);
    return WelibSearchResult(hits: hits);
  }

  Future<Map<String, String>> downloadOptions(
    String baseUrl,
    String md5,
  ) async {
    resetVerificationFlag();
    final base = normalizeWelibBaseUrl(baseUrl);
    final normalized = md5.trim().toLowerCase();
    if (!_md5OnlyRe.hasMatch(normalized)) return {};

    final page = await _get('$base/auto_download/$normalized/0/0');
    if (page == null) return {};
    if (isWelibVerificationPage(page.body)) {
      needsVerification = true;
      return {};
    }
    if (page.isBinary && page.statusCode >= 200 && page.statusCode < 300) {
      return {'WeLib': page.url};
    }
    if (page.statusCode < 200 || page.statusCode >= 300) return {};
        final direct = extractWelibDirectDownloadUrl(
      page.body,
      pageUrl: page.url,
    );
    if (direct == null) return {};
    return {'WeLib': direct};
  }

  Future<_WelibPage?> _get(String url) async {
    final client = HttpClient();
    client.userAgent = _kWelibUserAgent;
    client.autoUncompress = true;
    client.connectionTimeout = const Duration(seconds: 20);
    try {
      var current = Uri.parse(url);
      for (var hop = 0; hop < 8; hop++) {
        final request = await client.getUrl(current);
        request.followRedirects = false;
        final cookies = await MClient.getCookiesPref(current.toString());
        cookies.forEach((k, v) => request.headers.set(k, v));
        request.headers.set(
          HttpHeaders.acceptHeader,
          'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        );
        request.headers.set(HttpHeaders.acceptLanguageHeader, 'en-US,en;q=0.9');

        final response = await request.close().timeout(
          const Duration(seconds: 25),
        );
        final status = response.statusCode;
        if (status >= 300 && status < 400) {
          final location = response.headers.value(HttpHeaders.locationHeader);
          await response.drain<void>();
          if (location == null || location.isEmpty) {
            return _WelibPage(
              url: current.toString(),
              statusCode: status,
              body: '',
            );
          }
          current = current.resolve(location);
          continue;
        }
        final contentType = response.headers.contentType?.mimeType
            .toLowerCase();
        final isText =
            contentType == null ||
            contentType.contains('text') ||
            contentType.contains('html') ||
            contentType.contains('xml') ||
            contentType.contains('json');
        if (!isText) {
          await response.drain<void>();
          return _WelibPage(
            url: current.toString(),
            statusCode: status,
            body: '',
            isBinary: true,
          );
        }
        final body = await const Utf8Decoder(
          allowMalformed: true,
        ).bind(response).join();
        return _WelibPage(
          url: current.toString(),
          statusCode: status,
          body: body,
        );
      }
      return null;
    } catch (e, st) {
      if (kDebugMode) debugPrint('WeLib request failed ($url): $e\n$st');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  String? _languageCode(String? language) {
    if (language == null) return null;
    final lower = language.trim().toLowerCase();
    if (lower.isEmpty) return null;
    if (lower.length == 2) return lower;
    return _welibLanguageCodes[lower];
  }
}
