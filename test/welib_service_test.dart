import 'package:flutter_test/flutter_test.dart';
import 'package:koma/core/services/welib_service.dart';

const _md5 = 'b915e7c337fe32e5ea2cfdbf8bfb27b0';

void main() {
  test('parses WeLib book cards from search HTML', () {
    const html = '''
<div class="book-card">
  <a href="/md5/$_md5" target="_top">
    <img src="https://img.example/cover.jpg" data-title="Dune" />
  </a>
  <a href="/md5/$_md5" target="_top"><h2>Dune</h2></a>
  <p><a href="/search?q=Frank%20Herbert">Frank Herbert</a></p>
  <div class="mb-1 overflow-x-auto whitespace-nowrap">
    <span>epub</span>
    <span>· English</span>
    <span>· 1965</span>
    <span>· 2.0 MB</span>
  </div>
  <a href="/auto_download/$_md5/0/0">Download</a>
</div>
''';
    final hits = parseWelibSearchHtml(html, baseUrl: 'https://welib.gl/');
    expect(hits, hasLength(1));
    final hit = hits.single;
    expect(hit.title, 'Dune');
    expect(hit.author, 'Frank Herbert');
    expect(hit.md5, _md5);
    expect(hit.format, 'epub');
    expect(hit.language, 'English');
    expect(hit.year, '1965');
    expect(hit.size, '2.0 MB');
    expect(hit.poster, 'https://img.example/cover.jpg');
    expect(hit.detailPageUrl, 'https://welib.gl/md5/$_md5');
  });

  test('detects the WeLib human-check page', () {
    const html = '''
<title>Verify you are human</title>
<form method="POST" id="captcha-form">
  <div class="h-captcha" data-sitekey="x"></div>
</form>
<script src="https://js.hcaptcha.com/1/api.js"></script>
''';
    expect(isWelibVerificationPage(html), isTrue);
    expect(isWelibVerificationPage('<div class="book-card"></div>'), isFalse);
  });

  test('extracts the partner download link and skips WeLib pages', () {
    const html = '''
<a href="/auto_download/$_md5/0/0" class="ml-2">Download</a>
<a class="js-partner-download-link" href="https://cdn.example/files/$_md5.epub">
  Download now
</a>
''';
    final url = extractWelibDirectDownloadUrl(
      html,
      pageUrl: 'https://welib.gl/slow_download/$_md5/0/0',
    );
    expect(url, 'https://cdn.example/files/$_md5.epub');
  });

  test('returns null while the download page only shows a countdown', () {
    const html = '''
<a href="/slow_download/$_md5/0/0">Download</a>
<span class="js-partner-countdown">30</span>
''';
    expect(
      extractWelibDirectDownloadUrl(
        html,
        pageUrl: 'https://welib.gl/slow_download/$_md5/0/0',
      ),
      isNull,
    );
  });

  test('normalizes base URLs', () {
    expect(normalizeWelibBaseUrl(null), 'https://welib.gl');
    expect(normalizeWelibBaseUrl('welib.gl/'), 'https://welib.gl');
    expect(normalizeWelibBaseUrl('https://welib.st///'), 'https://welib.st');
  });
}
