import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/book.dart';
import '../../core/models/library_group.dart';
import '../../core/models/manga.dart';
import '../../core/providers.dart';
import '../../core/recommendations/library_hub_providers.dart';
import '../../core/services/continue_widget_service.dart';
import '../../core/services/metadata_enrichment_service.dart';
import '../../core/services/merge_manga_use_case.dart';
import '../../theme/app_theme.dart';
import '../../widgets/dialog_sheet.dart';
import '../../widgets/toast.dart';
import 'ebook_export_flow.dart';
import 'library_filter_sheet.dart';
import 'library_provider.dart';
import 'library_selection.dart';

/// Refresh the Continue shelf and the recommendation rails after a library
/// change. Best-effort: a hub failure must not break the caller.
Future<void> refreshLibraryContinue(WidgetRef ref) async {
  try {
    final repos = ref.read(repositoriesProvider);
    await ContinueWidgetService.updateFromRepos(repos);
    ref.invalidate(libraryHubContinueProvider);
    ref.invalidate(libraryHubRankedProvider);
  } catch (_) {
    // Continue / hub refresh is best-effort.
  }
}

/// Dialogs and mutations for the current library selection.
///
/// Shared by the library home and the section view-all screen so both act
/// the same.
class LibrarySelectionActions {
  LibrarySelectionActions({required this.ref, required this.context});

  final WidgetRef ref;
  final BuildContext context;

  LibrarySelection get _selection => ref.read(librarySelectionProvider);
  LibraryNotifier get _library => ref.read(libraryProvider.notifier);
  LibrarySelectionNotifier get _notifier =>
      ref.read(librarySelectionProvider.notifier);

  void toggle(String key) => _notifier.toggle(key);

  void selectAll({
    required bool books,
    required bool mangas,
    required bool novels,
  }) {
    _notifier.selectAll(books: books, mangas: mangas, novels: novels);
  }

  Future<void> createGroup() async {
    final c = context.colors;
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => CreateGroupNameDialog(colors: c),
    );
    if (name == null || name.isEmpty || !context.mounted) return;
    try {
      await _library.createGroupFromSelection(name);
      if (!context.mounted) return;
      StashToast.show(
        context,
        message: 'Group “$name” created',
        icon: Icons.layers_outlined,
      );
    } catch (e) {
      if (!context.mounted) return;
      StashToast.show(context, message: '$e', icon: Icons.error_outline);
    }
  }

  Future<void> addToGroup(LibraryState provider) async {
    final groups = provider.groups;
    if (groups.isEmpty) return;
    final c = context.colors;
    final chosen = await showModalBottomSheet<LibraryGroupInfo>(
      context: context,
      backgroundColor: c.bgElevated,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                child: Text(
                  'Add to group',
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(ctx).height * 0.5,
                ),
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: groups.length,
                  itemBuilder: (ctx, i) {
                    final g = groups[i];
                    return ListTile(
                      leading: Icon(Icons.layers_outlined, color: c.accent),
                      title: Text(
                        g.name,
                        style: TextStyle(color: c.textPrimary),
                      ),
                      subtitle: Text(
                        '${g.members.length} titles',
                        style: TextStyle(color: c.textTertiary, fontSize: 12),
                      ),
                      onTap: () => Navigator.pop(ctx, g),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
    if (chosen == null || !context.mounted) return;
    try {
      await _library.addSelectionToGroup(chosen.id);
      if (!context.mounted) return;
      StashToast.show(
        context,
        message: 'Added to “${chosen.name}”',
        icon: Icons.layers_outlined,
      );
    } catch (e) {
      if (!context.mounted) return;
      StashToast.show(context, message: '$e', icon: Icons.error_outline);
    }
  }

  /// Returns exactly two selected library manga, else null.
  (Manga, Manga)? selectedMangaPair() {
    final ids = <int>[];
    for (final key in _selection.keys) {
      if (!key.startsWith('m:')) continue;
      final id = int.tryParse(key.substring(2));
      if (id != null) ids.add(id);
    }
    if (ids.length != 2) return null;
    Manga? a;
    Manga? b;
    for (final m in ref.read(libraryProvider).mangas) {
      if (m.id == ids[0]) a = m;
      if (m.id == ids[1]) b = m;
    }
    if (a == null || b == null) return null;
    return (a, b);
  }

  Future<void> mergeManga() async {
    final pair = selectedMangaPair();
    if (pair == null) return;
    final keep = pair.$1;
    final absorb = pair.$2;
    final repos = ref.read(repositoriesProvider);
    final merge = MergeMangaUseCase(repos);
    final keepLabel = await merge.sourceLabel(keep);
    final absorbLabel = await merge.sourceLabel(absorb);
    if (!context.mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Merge duplicates?'),
        content: Text(
          'Keep "${keep.name}" and absorb "${absorb.name}" '
          '($absorbLabel). The duplicate leaves the library.\n\n'
          'Keeping source: $keepLabel',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Merge'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    try {
      await merge.invoke(keep: keep, absorb: absorb);
      if (!context.mounted) return;
      _notifier.clear();
      await _library.loadBooks();
      if (!context.mounted) return;
      StashToast.show(
        context,
        message: 'Merged into "${keep.name}"',
        icon: Icons.merge_type_rounded,
      );
    } on MergeValidationException catch (e) {
      if (!context.mounted) return;
      StashToast.show(context, message: e.message, icon: Icons.error_outline);
    } catch (e) {
      if (!context.mounted) return;
      StashToast.show(context, message: '$e', icon: Icons.error_outline);
    }
  }

  Future<void> exportEbooks(LibraryState provider) async {
    final books = <Book>[];
    for (final key in _selection.keys) {
      if (!key.startsWith('b:')) continue;
      final id = int.tryParse(key.substring(2));
      if (id == null) continue;
      for (final book in provider.books) {
        if (book.id == id) {
          books.add(book);
          break;
        }
      }
    }
    final result = await exportEbooksToPickedFolder(context, books: books);
    if (result != null && result.exported > 0 && context.mounted) {
      _notifier.clear();
    }
  }

  Future<void> confirmDelete() async {
    final count = _selection.count;
    final confirmed = await StashDialog.show<bool>(
      context,
      title: 'Remove titles?',
      content: 'Delete $count title${count == 1 ? '' : 's'}?',
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(
            'Cancel',
            style: TextStyle(color: context.colors.textSecondary),
          ),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text(
            'Delete',
            style: TextStyle(color: Color(0xFFC44C4C)),
          ),
        ),
      ],
    );
    if (confirmed == true) {
      await _library.deleteSelected();
    }
  }

  Future<void> hideSelected() async {
    final n = _selection.count;
    if (n == 0) return;
    final count = await _library.hideSelected();
    if (!context.mounted) return;
    StashToast.show(
      context,
      message: count == 1
          ? '1 title hidden — long-press Library title to open'
          : '$count titles hidden — long-press Library title to open',
      icon: Icons.visibility_off_outlined,
    );
  }

  void showBookActions(Book book) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final c = ctx.colors;
        return Material(
          color: c.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          clipBehavior: Clip.antiAlias,
          child: SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(height: 8),
                Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: c.border,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                ListTile(
                  leading: Icon(Icons.auto_awesome, color: c.accent),
                  title: const Text('Fetch metadata'),
                  subtitle: Text(
                    'Author, cover, genres, release date',
                    style: TextStyle(color: c.textSecondary, fontSize: 13),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    fetchMetadata(book);
                  },
                ),
                ListTile(
                  leading: Icon(
                    Icons.check_circle_outline,
                    color: c.textPrimary,
                  ),
                  title: const Text('Select'),
                  onTap: () {
                    Navigator.pop(ctx);
                    toggle('b:${book.id}');
                  },
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> fetchMetadata(Book book) async {
    final enrichment = ref.read(metadataEnrichmentProvider.notifier);
    await enrichment.enrichOne(book);
    await _library.loadBooks();
    if (!context.mounted) return;
    final progress = ref.read(metadataEnrichmentProvider);
    StashToast.show(
      context,
      message: progress.lastMessage ?? 'Done',
      icon: progress.errors.isEmpty ? Icons.auto_awesome : Icons.error_outline,
    );
  }
}
