import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import '../../core/models/book.dart';
import '../../core/models/chapter.dart';
import '../../core/providers.dart';
import '../../core/services/hidden_titles_prefs.dart';
import '../../router/book_navigation.dart';
import '../../router/router.dart';
import '../../theme/app_theme.dart';
import '../../theme/tokens/app_spacing.dart';
import '../../theme/tokens/app_type.dart';
import '../../widgets/animated_press.dart';
import '../../widgets/dialog_sheet.dart';
import '../../widgets/icon_button_round.dart';
import '../../widgets/premium_button.dart';
import '../../widgets/progress_ring.dart';
import '../../widgets/recommendations_rail.dart';
import '../../widgets/toast.dart';
import '../../core/recommendations/recommendation_providers.dart';
import 'package:recommendation_engine/recommendation_engine.dart'
    show RecommendationContentKind;
import 'book_detail_providers.dart';
import 'ebook_export_flow.dart';

class BookDetailScreen extends ConsumerWidget {
  const BookDetailScreen({super.key, required this.bookId});

  final int bookId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final book = ref.watch(bookDetailStreamProvider(bookId));
    final chapters = ref.watch(bookChaptersStreamProvider(bookId));
    final loadedBook = book.asData?.value;
    final loadedChapters = chapters.asData?.value ?? const <Chapter>[];

    // The header art runs under the status bar; keep the icons light there.
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light.copyWith(
        statusBarColor: Colors.transparent,
      ),
      child: Scaffold(
        backgroundColor: context.colors.bg,
        body: book.when(
          loading: () => const _LoadingPage(),
          error: (error, _) => _MessagePage(
            icon: Icons.error_outline_rounded,
            title: 'Couldn\u2019t load this book',
            message: '$error',
          ),
          data: (value) {
            if (value == null) {
              return const _MessagePage(
                icon: Icons.menu_book_outlined,
                title: 'Book unavailable',
                message: 'This book is no longer in your library.',
              );
            }
            return chapters.when(
              loading: () => _DetailBody(
                book: value,
                chapters: const [],
                chaptersLoading: true,
              ),
              error: (error, _) => _DetailBody(
                book: value,
                chapters: const [],
                chapterError: '$error',
              ),
              data: (rows) => _DetailBody(book: value, chapters: rows),
            );
          },
        ),
        bottomNavigationBar: loadedBook == null
            ? null
            : _StickyReadBar(
                label: 'Continue',
                onPressed: () => openBookReader(
                  context,
                  bookId: loadedBook.id,
                  chapterId: savedChapterId(
                    loadedChapters,
                    loadedBook.currentChapterIndex,
                  ),
                  fileExtension: loadedBook.fileExtension,
                  initialPage: loadedBook.fileExtension.toLowerCase() == 'pdf'
                      ? loadedBook.currentChapterIndex
                      : null,
                ),
              ),
      ),
    );
  }
}

/// Back to wherever the book was opened from, else the Library tab. Used when
/// the route is the first entry (deep link) and there is nothing to pop.
void _backToLibrary(BuildContext context) {
  if (context.canPop()) {
    context.pop();
    return;
  }
  context.goNamed(Routes.library);
}

/// Error / empty state with its own back bar, because the page has no AppBar.
class _MessagePage extends StatelessWidget {
  const _MessagePage({
    required this.icon,
    required this.title,
    required this.message,
  });

  final IconData icon;
  final String title;
  final String message;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        children: [
          const _BackBar(),
          Expanded(
            child: _MessageState(icon: icon, title: title, message: message),
          ),
        ],
      ),
    );
  }
}

/// Back bar shared by the loading and message states (the page has no AppBar).
class _BackBar extends StatelessWidget {
  const _BackBar();

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: IconButtonRound(
          icon: Icons.arrow_back_ios_new_rounded,
          size: 40,
          variant: IconButtonVariant.tonal,
          tooltip: 'Back',
          onPressed: () => _backToLibrary(context),
        ),
      ),
    );
  }
}

class _LoadingPage extends StatelessWidget {
  const _LoadingPage();

  @override
  Widget build(BuildContext context) {
    return const SafeArea(
      child: Column(
        children: [
          _BackBar(),
          Expanded(child: Center(child: CircularProgressIndicator())),
        ],
      ),
    );
  }
}

class _DetailBody extends ConsumerWidget {
  const _DetailBody({
    required this.book,
    required this.chapters,
    this.chaptersLoading = false,
    this.chapterError,
  });

  final Book book;
  final List<Chapter> chapters;
  final bool chaptersLoading;
  final String? chapterError;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final progress = book.progress.clamp(0.0, 1.0);
    final currentPosition = chapters.isEmpty
        ? 'No saved chapter'
        : 'Chapter ${book.currentChapterIndex.clamp(0, chapters.length - 1) + 1} of ${chapters.length}';
    final bookRecs = ref.watch(
      recommendationsForSeedProvider(
        RecommendationSeedKey(
          title: book.title,
          author: book.author,
          kind: RecommendationContentKind.ebook,
          id: 'book:${book.id}',
          progress: book.progress,
          finished: book.progress >= 0.98,
        ),
      ),
    );
    final bookRecItems = bookRecs.asData?.value.items ?? const [];

    return CustomScrollView(
      slivers: [
        // Same cover-forward header as manga detail: full-bleed art, gradient,
        // back, overflow and the title over the image.
        SliverToBoxAdapter(
          child: _BookHeroHeader(
            book: book,
            onBack: () => _backToLibrary(context),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.xl,
            AppSpacing.lg,
            AppSpacing.xl,
            0,
          ),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  currentPosition,
                  style: AppType.labelCaps(color: c.textTertiary),
                ),
                const SizedBox(height: AppSpacing.sm),
                Row(
                  children: [
                    Expanded(
                      child: ThinProgressBar(
                        progress: progress,
                        height: 5,
                        color: c.accent,
                        trackColor: c.border,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Text(
                      '${(progress * 100).round()}%',
                      style: AppType.mono(fontSize: 11, color: c.accent),
                    ),
                  ],
                ),
                if (book.description.trim().isNotEmpty) ...[
                  const SizedBox(height: AppSpacing.xxl),
                  Text(
                    'DESCRIPTION',
                    style: AppType.labelCaps(color: c.textTertiary),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Text(
                    book.description.trim(),
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: c.textSecondary,
                      height: 1.45,
                    ),
                  ),
                ],
                const SizedBox(height: AppSpacing.xxl),
                _MetadataPanel(book: book),
                const SizedBox(height: AppSpacing.xxxl),
                Row(
                  children: [
                    Text(
                      'CHAPTERS',
                      style: AppType.labelCaps(color: c.textTertiary),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.sm,
                        vertical: AppSpacing.xs,
                      ),
                      decoration: BoxDecoration(
                        color: c.surfaceMuted,
                        borderRadius: AppSpacing.brPill,
                      ),
                      child: Text(
                        '${chapters.length}',
                        style: AppType.mono(
                          fontSize: 11,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.md),
              ],
            ),
          ),
        ),
        if (chaptersLoading)
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.all(AppSpacing.xxl),
              child: Center(child: CircularProgressIndicator()),
            ),
          )
        else if (chapterError != null)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
              child: Text(
                'Chapter list unavailable: $chapterError',
                style: TextStyle(color: c.textSecondary),
              ),
            ),
          )
        else if (chapters.isEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
              child: Container(
                padding: AppSpacing.cardLg,
                decoration: BoxDecoration(
                  color: c.surface,
                  borderRadius: AppSpacing.brLg,
                  border: Border.all(color: c.border, width: 0.5),
                ),
                child: Column(
                  children: [
                    Icon(
                      Icons.library_books_outlined,
                      color: c.textTertiary,
                      size: 28,
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    Text(
                      'No saved chapters',
                      style: Theme.of(
                        context,
                      ).textTheme.titleSmall?.copyWith(color: c.textPrimary),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      'You can still open the reader for this book.',
                      textAlign: TextAlign.center,
                      style: Theme.of(
                        context,
                      ).textTheme.bodySmall?.copyWith(color: c.textSecondary),
                    ),
                  ],
                ),
              ),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
            sliver: SliverList.builder(
              addAutomaticKeepAlives: false,
              itemCount: chapters.length,
              itemBuilder: (context, index) {
                final chapter = chapters[index];
                return Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                  child: _ChapterRow(
                    chapter: chapter,
                    displayIndex: chapter.index >= 0
                        ? chapter.index + 1
                        : index + 1,
                    current:
                        index ==
                        book.currentChapterIndex.clamp(0, chapters.length - 1),
                    onTap: () => openBookReader(
                      context,
                      bookId: book.id,
                      chapterId: chapter.id,
                      fileExtension: book.fileExtension,
                    ),
                  ),
                );
              },
            ),
          ),
        if (bookRecItems.isNotEmpty)
          SliverToBoxAdapter(
            child: RecommendationsRail(
              items: bookRecItems,
              title: 'More like this',
            ),
          ),
        const SliverToBoxAdapter(child: SizedBox(height: AppSpacing.xxxxl)),
      ],
    );
  }
}

/// Full-bleed book cover header used by the detail page.
class _BookHeroHeader extends ConsumerWidget {
  const _BookHeroHeader({required this.book, required this.onBack});

  final Book book;
  final VoidCallback onBack;

  static const double _headerHeight = 250;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final topInset = MediaQuery.paddingOf(context).top;
    final coverPath = book.coverPath;
    final cacheWidth =
        (MediaQuery.sizeOf(context).width *
                MediaQuery.devicePixelRatioOf(context))
            .round()
            .clamp(320, 1440);
    final author = book.author?.trim() ?? '';
    final format = book.fileExtension.replaceFirst('.', '').trim();
    final progress = (book.progress.clamp(0.0, 1.0) * 100).round();
    return SizedBox(
      height: topInset + _headerHeight,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (coverPath != null && coverPath.isNotEmpty)
            Image.file(
              File(coverPath),
              fit: BoxFit.cover,
              alignment: Alignment.topCenter,
              cacheWidth: cacheWidth,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => ColoredBox(color: c.surfaceMuted),
            )
          else
            ColoredBox(color: c.surfaceMuted),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Colors.black.withValues(alpha: 0.55),
                  Colors.black.withValues(alpha: 0.15),
                  Colors.black.withValues(alpha: 0.78),
                  c.bg,
                ],
                stops: const [0.0, 0.35, 0.75, 1.0],
              ),
            ),
          ),
          Positioned(
            top: topInset + 4,
            left: 8,
            right: 8,
            child: Row(
              children: [
                IconButtonRound(
                  icon: Icons.arrow_back_ios_new_rounded,
                  size: 40,
                  variant: IconButtonVariant.filled,
                  backgroundColor: Colors.black.withValues(alpha: 0.35),
                  iconColor: Colors.white,
                  tooltip: 'Back',
                  onPressed: onBack,
                ),
                const Spacer(),
                _BookOverflowButton(book: book),
              ],
            ),
          ),
          Positioned(
            left: 24,
            right: 24,
            bottom: 18,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  book.title,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 26,
                    fontWeight: FontWeight.w600,
                    height: 1.15,
                  ),
                ),
                if (author.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    author,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                ],
                const SizedBox(height: 10),
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    if (format.isNotEmpty)
                      _HeroChip(label: format.toUpperCase()),
                    _HeroChip(label: '$progress% read'),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _HeroChip extends StatelessWidget {
  const _HeroChip({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.12),
        borderRadius: AppSpacing.brXs,
      ),
      child: Text(
        label,
        style: const TextStyle(color: Colors.white70, fontSize: 11),
      ),
    );
  }
}

/// Overflow menu for the detail header. Moved out of the old AppBar so the
/// page has the same chrome as manga detail.
class _BookOverflowButton extends ConsumerWidget {
  const _BookOverflowButton({required this.book});

  final Book book;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = book.id;
    final isHidden = ref.watch(hiddenTitlesProvider).isBookHidden(id);
    return PopupMenuButton<String>(
      icon: const Icon(Icons.more_vert_rounded, color: Colors.white),
      color: context.colors.surface,
      onSelected: (v) async {
        switch (v) {
          case 'edit':
            editBookInfo(context, ref, book);
          case 'share':
            shareBookFile(context, book);
          case 'export':
            exportEbooksToPickedFolder(context, books: [book]);
          case 'hide':
            await ref
                .read(hiddenTitlesProvider.notifier)
                .setBookHidden(id, !isHidden);
            ref.read(libraryProvider.notifier).loadBooks();
            ref.read(historyRevisionProvider.notifier).bump();
            if (!context.mounted) return;
            StashToast.show(
              context,
              message: isHidden
                  ? 'Title visible in library again'
                  : 'Hidden — long-press your Library title and unlock to open',
              icon: isHidden
                  ? Icons.visibility_outlined
                  : Icons.visibility_off_outlined,
            );
            if (!isHidden && context.canPop()) context.pop();
        }
      },
      itemBuilder: (ctx) => [
        const PopupMenuItem(value: 'edit', child: Text('Edit info')),
        if (book.filePath?.trim().isNotEmpty == true)
          const PopupMenuItem(value: 'share', child: Text('Share')),
        if (book.filePath?.trim().isNotEmpty == true)
          const PopupMenuItem(value: 'export', child: Text('Export to folder')),
        PopupMenuItem(value: 'hide', child: Text(isHidden ? 'Unhide' : 'Hide')),
      ],
    );
  }
}

/// Kenji sticky stadium Read / Continue bar.
class _StickyReadBar extends StatelessWidget {
  const _StickyReadBar({required this.label, required this.onPressed});

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final bottom = MediaQuery.of(context).padding.bottom;
    return Material(
      color: c.bg,
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 10, 16, 10 + bottom),
        child: SizedBox(
          height: 56,
          width: double.infinity,
          child: AnimatedPress(
            onTap: onPressed,
            child: Container(
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: c.accent,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.menu_book_rounded, size: 18, color: c.onAccent),
                  const SizedBox(width: 8),
                  Text(
                    label,
                    style: TextStyle(
                      color: c.onAccent,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> shareBookFile(BuildContext context, Book book) async {
  final path = book.filePath?.trim();
  if (path == null || path.isEmpty) {
    StashToast.show(context, message: 'No ebook file to share');
    return;
  }
  final file = File(path);
  if (!await file.exists()) {
    if (context.mounted) {
      StashToast.show(context, message: 'Ebook file is missing from disk');
    }
    return;
  }
  final ext = book.fileExtension.replaceFirst('.', '').toLowerCase();
  final mime = switch (ext) {
    'epub' => 'application/epub+zip',
    'pdf' => 'application/pdf',
    'txt' => 'text/plain',
    'fb2' => 'application/xml',
    'mobi' || 'azw' || 'azw3' || 'kf8' => 'application/x-mobipocket-ebook',
    _ => 'application/octet-stream',
  };
  await SharePlus.instance.share(
    ShareParams(
      files: [XFile(path, mimeType: mime, name: p.basename(path))],
      subject: book.title,
    ),
  );
}

Future<void> editBookInfo(BuildContext context, WidgetRef ref, Book book) {
  return StashSheet.show<void>(
    context,
    title: 'Edit book info',
    initialChildSize: 0.72,
    child: _EditBookInfoForm(book: book),
  );
}

class _EditBookInfoForm extends ConsumerStatefulWidget {
  const _EditBookInfoForm({required this.book});

  final Book book;

  @override
  ConsumerState<_EditBookInfoForm> createState() => _EditBookInfoFormState();
}

class _EditBookInfoFormState extends ConsumerState<_EditBookInfoForm> {
  late final TextEditingController _title;
  late final TextEditingController _author;
  late final TextEditingController _genres;
  late final TextEditingController _description;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _title = TextEditingController(text: widget.book.title);
    _author = TextEditingController(text: widget.book.author ?? '');
    _genres = TextEditingController(text: widget.book.genre);
    _description = TextEditingController(text: widget.book.description);
  }

  @override
  void dispose() {
    _title.dispose();
    _author.dispose();
    _genres.dispose();
    _description.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final title = _title.text.trim();
    if (title.isEmpty) {
      StashToast.show(context, message: 'Title can’t be empty');
      return;
    }
    setState(() => _saving = true);
    try {
      final author = _author.text.trim();
      await ref
          .read(repositoriesProvider)
          .books
          .updateBookInfo(
            id: widget.book.id,
            title: title,
            author: author.isEmpty ? null : author,
            genre: _genres.text.trim(),
            description: _description.text.trim(),
          );
      await ref.read(libraryProvider.notifier).loadBooks();
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        StashToast.show(context, message: 'Couldn’t save: $e');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    InputDecoration deco(String label) => InputDecoration(
      labelText: label,
      labelStyle: TextStyle(color: c.textSecondary),
      border: const OutlineInputBorder(),
      isDense: true,
    );
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl,
        AppSpacing.sm,
        AppSpacing.xl,
        AppSpacing.xxxxl,
      ),
      children: [
        TextField(
          controller: _title,
          textCapitalization: TextCapitalization.words,
          decoration: deco('Title'),
        ),
        const SizedBox(height: AppSpacing.lg),
        TextField(
          controller: _author,
          textCapitalization: TextCapitalization.words,
          decoration: deco('Author'),
        ),
        const SizedBox(height: AppSpacing.lg),
        TextField(
          controller: _genres,
          textCapitalization: TextCapitalization.words,
          decoration: deco('Genres').copyWith(hintText: 'Comma-separated'),
        ),
        const SizedBox(height: AppSpacing.lg),
        TextField(
          controller: _description,
          minLines: 4,
          maxLines: 8,
          textCapitalization: TextCapitalization.sentences,
          decoration: deco('Description'),
        ),
        const SizedBox(height: AppSpacing.xxl),
        PremiumButton(
          label: 'Save',
          expand: true,
          loading: _saving,
          onPressed: _saving ? null : _save,
        ),
      ],
    );
  }
}

class _MetadataPanel extends StatelessWidget {
  const _MetadataPanel({required this.book});

  final Book book;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final rows = <(IconData, String, String)>[
      if (book.genre.trim().isNotEmpty)
        (Icons.sell_outlined, 'Genre', book.genre.trim()),
      if (book.releaseDate != null)
        (
          Icons.calendar_today_outlined,
          'Released',
          DateFormat.yMMMd().format(book.releaseDate!),
        ),
      if (book.source.trim().isNotEmpty)
        (Icons.source_outlined, 'Source', _sourceLabel(book)),
      if (book.fileExtension.trim().isNotEmpty)
        (
          Icons.description_outlined,
          'Format',
          book.fileExtension.replaceFirst('.', '').toUpperCase(),
        ),
      if (book.filePath?.trim().isNotEmpty == true)
        (Icons.folder_outlined, 'File', p.basename(book.filePath!.trim())),
    ];
    if (rows.isEmpty) return const SizedBox.shrink();

    return Container(
      padding: AppSpacing.cardLg,
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: AppSpacing.brLg,
        border: Border.all(color: c.border, width: 0.5),
      ),
      child: Column(
        children: [
          for (var i = 0; i < rows.length; i++) ...[
            _MetadataRow(
              icon: rows[i].$1,
              label: rows[i].$2,
              value: rows[i].$3,
            ),
            if (i != rows.length - 1)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
                child: Divider(height: 1, color: c.border),
              ),
          ],
        ],
      ),
    );
  }

  String _sourceLabel(Book book) {
    final url = book.sourceUrl?.trim();
    if (url != null && url.isNotEmpty) {
      final host = Uri.tryParse(url)?.host;
      if (host != null && host.isNotEmpty) return host;
    }
    return switch (book.source.toLowerCase()) {
      'web' => 'Web',
      'manual' => 'Note',
      'local' => 'Local file',
      _ => book.source,
    };
  }
}

class _MetadataRow extends StatelessWidget {
  const _MetadataRow({
    required this.icon,
    required this.label,
    required this.value,
  });

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 18, color: c.textTertiary),
        const SizedBox(width: AppSpacing.md),
        SizedBox(
          width: 68,
          child: Text(
            label,
            style: AppType.labelCaps(fontSize: 10, color: c.textTertiary),
          ),
        ),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: AppType.mono(fontSize: 11, color: c.textSecondary),
          ),
        ),
      ],
    );
  }
}

class _ChapterRow extends StatelessWidget {
  const _ChapterRow({
    required this.chapter,
    required this.displayIndex,
    required this.current,
    required this.onTap,
  });

  final Chapter chapter;
  final int displayIndex;
  final bool current;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final hasPosition =
        (chapter.readingCharOffset ?? 0) > 0 || chapter.scrollPosition > 0;
    final status = [
      if (current) 'Current',
      if (chapter.readAt != null) 'Read',
      if (hasPosition && chapter.readAt == null) 'In progress',
      if ((chapter.readingCharOffset ?? 0) > 0)
        'Position ${chapter.readingCharOffset}',
      if (chapter.readingCharOffset == null && chapter.scrollPosition > 0)
        'Saved position',
    ].join(' · ');

    return Semantics(
      button: true,
      label: 'Open chapter $displayIndex, ${chapter.title}',
      child: AnimatedPress(
        onTap: onTap,
        scaleDown: 0.985,
        child: Container(
          padding: const EdgeInsets.all(AppSpacing.lg),
          decoration: BoxDecoration(
            color: current ? c.accentMuted : c.surface,
            borderRadius: AppSpacing.brMd,
            border: Border.all(
              color: current ? c.accent.withValues(alpha: 0.5) : c.border,
              width: 0.5,
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: current ? c.accent : c.surfaceMuted,
                  borderRadius: AppSpacing.brSm,
                ),
                child: Text(
                  '$displayIndex',
                  style: AppType.mono(
                    fontSize: 11,
                    color: current ? c.onAccent : c.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      chapter.title.trim().isEmpty
                          ? 'Chapter $displayIndex'
                          : chapter.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(
                        context,
                      ).textTheme.titleSmall?.copyWith(color: c.textPrimary),
                    ),
                    if (status.isNotEmpty) ...[
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        status,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: current ? c.accent : c.textTertiary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Icon(
                chapter.readAt != null
                    ? Icons.check_circle_rounded
                    : Icons.chevron_right_rounded,
                size: 20,
                color: chapter.readAt != null ? c.accent : c.textTertiary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MessageState extends StatelessWidget {
  const _MessageState({
    required this.icon,
    required this.title,
    required this.message,
  });

  final IconData icon;
  final String title;
  final String message;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Padding(
        padding: AppSpacing.cardLg,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: c.textTertiary),
            const SizedBox(height: AppSpacing.md),
            Text(
              title,
              style: Theme.of(
                context,
              ).textTheme.titleLarge?.copyWith(color: c.textPrimary),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              message,
              textAlign: TextAlign.center,
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(color: c.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}
