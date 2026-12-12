import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/manga.dart';
import '../../core/utils/image_cache.dart';
import '../../core/utils/image_headers.dart';
import '../../theme/app_theme.dart';
import '../../theme/tokens/app_spacing.dart';
import '../../widgets/animated_press.dart';
import '../../widgets/library_book_card.dart';
import '../../widgets/new_chapter_badge.dart';

// ── Manga library cards ────────────────────────────────────────────────

class MangaLibraryCard extends ConsumerWidget {
  final Manga manga;
  final VoidCallback onTap;
  final String? localImagePath;
  final bool selected;
  final bool selectionMode;
  final VoidCallback? onLongPress;
  final String? extensionName;
  final bool showSourcePills;
  final LibraryCardVariant variant;
  final int newChapterCount;
  final bool showUnreadBadge;
  final bool showContinueButton;
  final VoidCallback? onContinue;
  final String? formatBadge;

  const MangaLibraryCard({
    super.key,
    required this.manga,
    required this.onTap,
    this.localImagePath,
    this.selected = false,
    this.selectionMode = false,
    this.onLongPress,
    this.extensionName,
    this.showSourcePills = true,
    this.variant = LibraryCardVariant.grid,
    this.newChapterCount = 0,
    this.showUnreadBadge = true,
    this.showContinueButton = false,
    this.onContinue,
    this.formatBadge,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final headers = ref.watch(sourceImageHeadersProvider(manga.sourceId)).value;
    final coverOnly = variant == LibraryCardVariant.coverOnly;
    if (variant == LibraryCardVariant.overlay || coverOnly) {
      return AnimatedPress(
        onTap: onTap,
        onLongPress: onLongPress,
        scaleDown: 0.99,
        child: RepaintBoundary(
          child: ClipRRect(
            borderRadius: AppSpacing.brMd,
            child: AspectRatio(
              aspectRatio: 0.65,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Positioned.fill(
                    child: localImagePath != null
                        ? Image.file(
                            File(localImagePath!),
                            width: double.infinity,
                            fit: BoxFit.cover,
                            cacheWidth: kMangaCoverDecodeWidth,
                            gaplessPlayback: true,
                            filterQuality: FilterQuality.low,
                            errorBuilder: (_, _, _) => _placeholder(c),
                          )
                        : manga.imageUrl != null && manga.imageUrl!.isNotEmpty
                        ? Image(
                            image: cachedCover(
                              manga.imageUrl!,
                              headers: headers,
                            ),
                            width: double.infinity,
                            fit: BoxFit.cover,
                            gaplessPlayback: true,
                            filterQuality: FilterQuality.low,
                            errorBuilder: (_, _, _) => _placeholder(c),
                          )
                        : _placeholder(c),
                  ),
                  if (!coverOnly)
                    Positioned.fill(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.bottomCenter,
                            end: Alignment.topCenter,
                            colors: [
                              Colors.black.withValues(alpha: 0.75),
                              Colors.black.withValues(alpha: 0.35),
                              Colors.transparent,
                            ],
                            stops: const [0.0, 0.35, 1.0],
                          ),
                        ),
                      ),
                    ),
                  if (showSourcePills)
                    Positioned(
                      top: 6,
                      left: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.7),
                          borderRadius: AppSpacing.brPill,
                        ),
                        child: Text(
                          extensionName ?? manga.sourceId,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  if (formatBadge != null && formatBadge!.isNotEmpty)
                    Positioned(
                      left: 6,
                      bottom: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.7),
                          borderRadius: AppSpacing.brPill,
                        ),
                        child: Text(
                          formatBadge!,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  if (showUnreadBadge && newChapterCount > 0)
                    Positioned(
                      top: 6,
                      right: 6,
                      child: NewChapterCountBadge(count: newChapterCount),
                    ),
                  if (showContinueButton &&
                      newChapterCount > 0 &&
                      onContinue != null &&
                      !selectionMode)
                    Positioned(
                      right: 8,
                      bottom: 8,
                      child: ContinueFab(onTap: onContinue!),
                    ),
                  if (selectionMode)
                    Positioned(
                      top: 8,
                      right: 8,
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 180),
                        width: 24,
                        height: 24,
                        decoration: BoxDecoration(
                          color: selected
                              ? c.accent
                              : Colors.black.withValues(alpha: 0.4),
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 1.5),
                        ),
                        child: selected
                            ? Icon(Icons.check, size: 14, color: c.onAccent)
                            : null,
                      ),
                    ),
                  if (!coverOnly)
                    Positioned(
                      left: 8,
                      right: showContinueButton && newChapterCount > 0 ? 48 : 8,
                      bottom: 8,
                      child: Text(
                        manga.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          height: 1.3,
                          shadows: const [
                            Shadow(
                              blurRadius: 4,
                              color: Colors.black54,
                              offset: Offset(0, 1),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    return AnimatedPress(
      onTap: onTap,
      onLongPress: onLongPress,
      scaleDown: 0.97,
      child: RepaintBoundary(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: AppSpacing.brMd,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    localImagePath != null
                        ? Image.file(
                            File(localImagePath!),
                            fit: BoxFit.cover,
                            cacheWidth: kMangaCoverDecodeWidth,
                            gaplessPlayback: true,
                            filterQuality: FilterQuality.low,
                            errorBuilder: (_, _, _) => _placeholder(c),
                          )
                        : manga.imageUrl != null && manga.imageUrl!.isNotEmpty
                        ? Image(
                            image: cachedCover(
                              manga.imageUrl!,
                              headers: headers,
                            ),
                            fit: BoxFit.cover,
                            gaplessPlayback: true,
                            filterQuality: FilterQuality.low,
                            errorBuilder: (_, _, _) => _placeholder(c),
                          )
                        : _placeholder(c),
                    if (showSourcePills)
                      Positioned(
                        top: 6,
                        left: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.65),
                            borderRadius: AppSpacing.brPill,
                          ),
                          child: Text(
                            extensionName ?? manga.sourceId,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 9,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    if (showUnreadBadge && newChapterCount > 0)
                      Positioned(
                        top: 6,
                        right: 6,
                        child: NewChapterCountBadge(count: newChapterCount),
                      ),
                    if (showContinueButton &&
                        newChapterCount > 0 &&
                        onContinue != null &&
                        !selectionMode)
                      Positioned(
                        right: 8,
                        bottom: 8,
                        child: ContinueFab(onTap: onContinue!),
                      ),
                    if (selectionMode)
                      Positioned(
                        top: 8,
                        right: 8,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 180),
                          width: 24,
                          height: 24,
                          decoration: BoxDecoration(
                            color: selected
                                ? c.accent
                                : Colors.black.withValues(alpha: 0.4),
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white, width: 1.5),
                          ),
                          child: selected
                              ? Icon(Icons.check, size: 14, color: c.onAccent)
                              : null,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              manga.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: c.textSecondary,
                fontSize: 12,
                fontWeight: FontWeight.w500,
                height: 16 / 12,
              ),
            ),
            if (!showSourcePills &&
                extensionName != null &&
                extensionName!.isNotEmpty)
              Text(
                extensionName!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: c.textSecondary, fontSize: 11),
              )
            else if (manga.author != null && manga.author!.isNotEmpty)
              Text(
                manga.author!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: c.textSecondary, fontSize: 11),
              ),
          ],
        ),
      ),
    );
  }

  Widget _placeholder(KomaColors c) => ColoredBox(
    color: c.iconWell,
    child: Center(
      child: Icon(Icons.image_outlined, size: 28, color: c.textTertiary),
    ),
  );
}

class MangaLibraryRow extends ConsumerWidget {
  final Manga manga;
  final VoidCallback onTap;
  final String? localImagePath;
  final bool selected;
  final bool selectionMode;
  final VoidCallback? onLongPress;
  final String? extensionName;
  final bool showSourcePills;
  final int newChapterCount;

  const MangaLibraryRow({
    super.key,
    required this.manga,
    required this.onTap,
    this.localImagePath,
    this.selected = false,
    this.selectionMode = false,
    this.onLongPress,
    this.extensionName,
    this.showSourcePills = true,
    this.newChapterCount = 0,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final headers = ref.watch(sourceImageHeadersProvider(manga.sourceId)).value;
    return Padding(
      padding: EdgeInsets.zero,
      child: AnimatedPress(
        onTap: onTap,
        onLongPress: onLongPress,
        scaleDown: 0.99,
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: selected ? c.accentMuted : c.surface,
            borderRadius: AppSpacing.brMd,
          ),
          child: Row(
            children: [
              if (selectionMode) ...[
                Icon(
                  selected ? Icons.check_circle : Icons.radio_button_unchecked,
                  size: 22,
                  color: selected ? c.accent : c.textTertiary,
                ),
                const SizedBox(width: 12),
              ],
              RepaintBoundary(
                child: Stack(
                  children: [
                    ClipRRect(
                      borderRadius: const BorderRadius.all(Radius.circular(3)),
                      child: localImagePath != null
                          ? Image.file(
                              File(localImagePath!),
                              width: 52,
                              height: 74,
                              fit: BoxFit.cover,
                              cacheWidth: kMangaCoverDecodeWidth,
                              gaplessPlayback: true,
                              filterQuality: FilterQuality.low,
                              errorBuilder: (_, _, _) =>
                                  _placeholder(c, 52, 74),
                            )
                          : manga.imageUrl != null && manga.imageUrl!.isNotEmpty
                          ? Image(
                              image: cachedCover(
                                manga.imageUrl!,
                                headers: headers,
                                width: kMangaCoverDecodeWidth,
                              ),
                              width: 52,
                              height: 74,
                              fit: BoxFit.cover,
                              gaplessPlayback: true,
                              filterQuality: FilterQuality.low,
                              errorBuilder: (_, _, _) =>
                                  _placeholder(c, 52, 74),
                            )
                          : _placeholder(c, 52, 74),
                    ),
                    if (showSourcePills)
                      Positioned(
                        top: 2,
                        left: 2,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.7),
                            borderRadius: AppSpacing.brPill,
                          ),
                          child: Text(
                            extensionName ?? manga.sourceId,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 9,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                    if (newChapterCount > 0)
                      Positioned(
                        top: 2,
                        right: 2,
                        child: NewChapterCountBadge(
                          count: newChapterCount,
                          small: true,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      manga.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: c.textPrimary,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (!showSourcePills) ...[
                      const SizedBox(height: 2),
                      Text(
                        extensionName ?? manga.sourceId,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: c.textSecondary, fontSize: 12),
                      ),
                    ],
                    if (manga.author != null && manga.author!.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        manga.author!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: c.textSecondary, fontSize: 11),
                      ),
                    ],
                  ],
                ),
              ),
              if (newChapterCount > 0)
                NewChapterCountBadge(count: newChapterCount)
              else
                Icon(Icons.chevron_right, size: 16, color: c.textTertiary),
            ],
          ),
        ),
      ),
    );
  }

  Widget _placeholder(KomaColors c, double w, double h) => Container(
    width: w,
    height: h,
    color: c.surfaceMuted,
    child: Center(
      child: Icon(Icons.image_outlined, size: 24, color: c.textTertiary),
    ),
  );
}

/// Continue FAB overlaid on manga covers when new chapters are waiting.
class ContinueFab extends StatelessWidget {
  const ContinueFab({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: c.accent,
      shape: const CircleBorder(),
      elevation: 2,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Icon(Icons.play_arrow_rounded, size: 18, color: c.onAccent),
        ),
      ),
    );
  }
}
