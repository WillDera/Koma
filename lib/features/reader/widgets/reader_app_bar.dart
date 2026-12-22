import 'package:flutter/material.dart';

import '../../../theme/app_theme.dart';
import '../../../widgets/animated_press.dart';

/// Kenji manga reader chrome sits on dark pills regardless of app theme.
/// Always paint bright glyphs so light/sepia themes don't go dark-on-dark.
const Color _readerChromeBg = Color(0xFF1A1A1A);
const Color _readerChromeFg = Color(0xFFEFEFF0);

/// Kenji-style manga top chrome: circular back + title pill + bookmark action
/// (matches [ReaderBottomBar]).
///
/// The title pill shows the chapter name. Tap it to flip to the manga name.
class ReaderAppBar extends StatefulWidget {
  final String? mangaName;
  final String chapterName;
  final bool isBookmarked;
  final bool isVisible;
  final VoidCallback onClose;
  final VoidCallback onBookmarkToggle;

  const ReaderAppBar({
    super.key,
    this.mangaName,
    required this.chapterName,
    required this.isBookmarked,
    required this.isVisible,
    required this.onClose,
    required this.onBookmarkToggle,
  });

  @override
  State<ReaderAppBar> createState() => _ReaderAppBarState();
}

class _ReaderAppBarState extends State<ReaderAppBar> {
  bool _showMangaName = false;

  void _flipTitle() {
    final mangaName = widget.mangaName?.trim() ?? '';
    if (mangaName.isEmpty) return;
    setState(() => _showMangaName = !_showMangaName);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final mangaName = widget.mangaName?.trim() ?? '';
    final showManga = _showMangaName && mangaName.isNotEmpty;
    final label = showManga ? mangaName : widget.chapterName;
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeInOut,
      top: widget.isVisible ? 0 : -120,
      left: 0,
      right: 0,
      child: Padding(
        padding: EdgeInsets.only(
          top: MediaQuery.of(context).padding.top + 8,
          left: 12,
          right: 12,
        ),
        child: Row(
          children: [
            _CircleBtn(
              icon: Icons.arrow_back_ios_new,
              onTap: widget.onClose,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: AnimatedPress(
                onTap: _flipTitle,
                child: Container(
                  height: 52,
                  decoration: BoxDecoration(
                    color: _readerChromeBg,
                    borderRadius: BorderRadius.circular(26),
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  alignment: Alignment.centerLeft,
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 180),
                    layoutBuilder: (currentChild, previousChildren) => Stack(
                      alignment: Alignment.centerLeft,
                      children: [
                        ...previousChildren,
                        ?currentChild,
                      ],
                    ),
                    child: Text(
                      label,
                      key: ValueKey<bool>(showManga),
                      style: const TextStyle(
                        color: _readerChromeFg,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            _CircleBtn(
              icon: widget.isBookmarked
                  ? Icons.bookmark
                  : Icons.bookmark_border_outlined,
              onTap: widget.onBookmarkToggle,
              accent: widget.isBookmarked,
              accentColor: c.accent,
              onAccentColor: c.onAccent,
            ),
          ],
        ),
      ),
    );
  }
}

class _CircleBtn extends StatelessWidget {
  final IconData icon;
  final VoidCallback onTap;
  final bool accent;
  final Color? accentColor;
  final Color? onAccentColor;

  const _CircleBtn({
    required this.icon,
    required this.onTap,
    this.accent = false,
    this.accentColor,
    this.onAccentColor,
  });

  @override
  Widget build(BuildContext context) {
    return AnimatedPress(
      onTap: onTap,
      child: Container(
        width: 48,
        height: 48,
        decoration: BoxDecoration(
          color: accent ? (accentColor ?? _readerChromeBg) : _readerChromeBg,
          shape: BoxShape.circle,
        ),
        child: Icon(
          icon,
          color: accent
              ? (onAccentColor ?? _readerChromeFg)
              : _readerChromeFg,
          size: 22,
        ),
      ),
    );
  }
}
