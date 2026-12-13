/// Formats selected reading text for sharing: `"text" - Book title`.
///
/// Newlines and repeated spaces collapse to one space so the message stays
/// readable in chat apps. When the title is empty only the quoted text is
/// returned.
String formatShareQuote(String text, String? title) {
  final body = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  final quoted = '"$body"';
  final t = (title ?? '').trim();
  if (t.isEmpty) return quoted;
  return '$quoted - $t';
}
