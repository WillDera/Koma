import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/manga.dart';
import '../../core/providers.dart';
import '../../core/services/migrate_manga_use_case.dart';
import '../../theme/app_theme.dart';
import '../../widgets/dialog_sheet.dart';
import '../../widgets/screen_chrome.dart';
import 'global_search_provider.dart';
import 'global_search_widgets.dart';

/// Mihon-style migrate search: Global Search over other sources, then confirm.
class MigrateSearchScreen extends ConsumerStatefulWidget {
  const MigrateSearchScreen({
    super.key,
    required this.currentMangaId,
    required this.currentTitle,
    required this.excludeSourceId,
  });

  final int currentMangaId;
  final String currentTitle;
  final String excludeSourceId;

  @override
  ConsumerState<MigrateSearchScreen> createState() =>
      _MigrateSearchScreenState();
}

class _MigrateSearchScreenState extends ConsumerState<MigrateSearchScreen> {
  late final TextEditingController _ctrl;
  final _focus = FocusNode();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.currentTitle);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final notifier = ref.read(globalSearchProvider.notifier);
      notifier.setExcludeSourceId(widget.excludeSourceId);
      notifier.search(widget.currentTitle);
    });
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _submit() {
    ref.read(globalSearchProvider.notifier).search(_ctrl.text.trim());
  }

  Future<void> _onMangaTap(
    GlobalSearchSourceItem item,
    Map<String, dynamic> manga,
  ) async {
    if (_busy) return;
    final url = (manga['url'] as String? ?? '').trim();
    if (url.isEmpty) return;
    final title = manga['title'] as String? ?? widget.currentTitle;
    final memo = manga['memo'] as String?;

    try {
      final target = await confirmAndMigrate(
        context: context,
        ref: ref,
        currentMangaId: widget.currentMangaId,
        currentTitle: widget.currentTitle,
        targetSourceId: item.source.sourceId,
        targetSourceName: item.source.name,
        targetUrl: url,
        targetTitle: title,
        targetMemo: memo,
        onConfirmed: () {
          if (mounted) setState(() => _busy = true);
        },
      );
      if (target == null || !mounted) return;
      ref.read(globalSearchProvider.notifier).setExcludeSourceId(null);
      Navigator.of(context).pop(target);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Migrate failed: $e')),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final state = ref.watch(globalSearchProvider);
    final notifier = ref.read(globalSearchProvider.notifier);

    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          ref.read(globalSearchProvider.notifier).setExcludeSourceId(null);
        }
      },
      child: Stack(
        children: [
          ScreenBackdrop(
            child: Scaffold(
              backgroundColor: Colors.transparent,
              appBar: AppBar(
                backgroundColor: c.bg,
                surfaceTintColor: Colors.transparent,
                elevation: 0,
                foregroundColor: c.textPrimary,
                iconTheme: IconThemeData(color: c.textPrimary),
                title: TextField(
                  controller: _ctrl,
                  focusNode: _focus,
                  textInputAction: TextInputAction.search,
                  onChanged: notifier.setQuery,
                  onSubmitted: (_) => _submit(),
                  style: TextStyle(color: c.textPrimary),
                  decoration: InputDecoration(
                    hintText: 'Migrate search',
                    hintStyle: TextStyle(color: c.textSecondary),
                    border: InputBorder.none,
                    suffixIcon: IconButton(
                      icon: Icon(Icons.search, color: c.textSecondary),
                      onPressed: _submit,
                    ),
                  ),
                ),
                bottom: PreferredSize(
                  preferredSize: Size.fromHeight(state.searching ? 52 : 48),
                  child: const GlobalSearchFilterBar(
                    showCompactRailsToggle: true,
                  ),
                ),
              ),
              body: Column(
                children: [
                  Expanded(
                    child: GlobalSearchResultsList(
                      onMangaTap: _onMangaTap,
                      enableMultiSelect: false,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (_busy)
            const ColoredBox(
              color: Color(0x99000000),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(),
                    SizedBox(height: 16),
                    Text(
                      'Migrating…',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        decoration: TextDecoration.none,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class MigrateChoice {
  const MigrateChoice({
    required this.replace,
    required this.chapters,
    required this.removeDownloads,
    required this.categories,
    required this.notes,
    required this.customCover,
    required this.tracks,
  });

  final bool replace;
  final bool chapters;
  final bool removeDownloads;
  final bool categories;
  final bool notes;
  final bool customCover;
  final bool tracks;
}

/// Shows the migrate confirm sheet, then runs [MigrateMangaUseCase].
/// Returns the target library row, or null if the user cancelled.
///
/// [onConfirmed] fires after the user accepts (Copy/Migrate) and before the
/// network/DB work — use it to show a busy overlay.
Future<Manga?> confirmAndMigrate({
  required BuildContext context,
  required WidgetRef ref,
  required int currentMangaId,
  required String currentTitle,
  required String targetSourceId,
  required String targetSourceName,
  required String targetUrl,
  required String targetTitle,
  String? targetMemo,
  void Function()? onConfirmed,
}) async {
  final choice = await showDialog<MigrateChoice>(
    context: context,
    useRootNavigator: false,
    barrierColor: Colors.black.withValues(alpha: 0.4),
    builder: (ctx) => _MigrateConfirmDialog(
      currentTitle: currentTitle,
      targetTitle: targetTitle,
      targetSourceName: targetSourceName,
    ),
  );
  if (choice == null || !context.mounted) return null;
  onConfirmed?.call();

  final repos = ref.read(repositoriesProvider);
  final current = await repos.manga.getMangaById(currentMangaId);
  if (current == null) {
    throw StateError('Current manga not found');
  }
  final useCase = MigrateMangaUseCase(
    repositories: repos,
    dispatch: ref.read(extensionServiceProvider),
    keiyoushi: ref.read(keiyoushiServiceProvider),
  );
  final target = await useCase.invoke(
    current: current,
    targetSourceId: targetSourceId,
    targetUrl: targetUrl,
    targetTitle: targetTitle,
    targetMemo: targetMemo,
    replace: choice.replace,
    flags: MigrationFlags(
      chapters: choice.chapters,
      removeDownloads: choice.removeDownloads,
      categories: choice.categories,
      notes: choice.notes,
      customCover: choice.customCover,
      tracks: choice.tracks,
    ),
  );
  ref.read(libraryProvider.notifier).loadBooks();
  return target;
}

class _MigrateConfirmDialog extends StatefulWidget {
  const _MigrateConfirmDialog({
    required this.currentTitle,
    required this.targetTitle,
    required this.targetSourceName,
  });

  final String currentTitle;
  final String targetTitle;
  final String targetSourceName;

  @override
  State<_MigrateConfirmDialog> createState() => _MigrateConfirmDialogState();
}

class _MigrateConfirmDialogState extends State<_MigrateConfirmDialog> {
  bool _chapters = true;
  bool _removeDownloads = true;
  bool _categories = true;
  bool _notes = true;
  bool _customCover = true;
  bool _tracks = true;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return StashDialog(
      title: 'Migrate',
      contentWidget: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'From “${widget.currentTitle}” → “${widget.targetTitle}” '
              '(${widget.targetSourceName})',
              style: TextStyle(color: c.textSecondary, height: 1.4),
            ),
            const SizedBox(height: 12),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('Chapters', style: TextStyle(color: c.textPrimary)),
              subtitle: Text(
                'Transfer read progress by chapter number',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
              value: _chapters,
              onChanged: (v) => setState(() => _chapters = v ?? true),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                'Remove downloads',
                style: TextStyle(color: c.textPrimary),
              ),
              subtitle: Text(
                'Delete downloads on the old source entry',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
              value: _removeDownloads,
              onChanged: (v) => setState(() => _removeDownloads = v ?? true),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('Categories', style: TextStyle(color: c.textPrimary)),
              subtitle: Text(
                'Copy library category membership',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
              value: _categories,
              onChanged: (v) => setState(() => _categories = v ?? true),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('Notes', style: TextStyle(color: c.textPrimary)),
              subtitle: Text(
                'Copy user notes',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
              value: _notes,
              onChanged: (v) => setState(() => _notes = v ?? true),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                'Custom cover',
                style: TextStyle(color: c.textPrimary),
              ),
              subtitle: Text(
                'Copy local cover override if set',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
              value: _customCover,
              onChanged: (v) => setState(() => _customCover = v ?? true),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('Tracking', style: TextStyle(color: c.textPrimary)),
              subtitle: Text(
                'Move MAL / AniList / MangaUpdates links to the new title',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
              value: _tracks,
              onChanged: (v) => setState(() => _tracks = v ?? true),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text('Cancel', style: TextStyle(color: c.textSecondary)),
        ),
        TextButton(
          onPressed: () => Navigator.pop(
            context,
            MigrateChoice(
              replace: false,
              chapters: _chapters,
              removeDownloads: _removeDownloads,
              categories: _categories,
              notes: _notes,
              customCover: _customCover,
              tracks: _tracks,
            ),
          ),
          child: Text('Copy', style: TextStyle(color: c.accent)),
        ),
        TextButton(
          onPressed: () => Navigator.pop(
            context,
            MigrateChoice(
              replace: true,
              chapters: _chapters,
              removeDownloads: _removeDownloads,
              categories: _categories,
              notes: _notes,
              customCover: _customCover,
              tracks: _tracks,
            ),
          ),
          child: Text('Migrate', style: TextStyle(color: c.accent)),
        ),
      ],
    );
  }
}
