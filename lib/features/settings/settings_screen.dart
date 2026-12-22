import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/app_version.dart';
import '../../core/models/source.dart';
import '../../core/providers.dart';
import '../../core/services/app_storage.dart';
import '../../core/services/android_storage_access.dart';
import '../../core/services/storage_path_rewrite.dart';
import '../../core/isar/isar.dart' show openIsar;
import '../../core/services/app_update/app_update_checker.dart';
import '../../core/services/app_update/app_update_manager.dart';
import '../../core/services/app_update/get_application_release.dart';
import '../../core/services/export_service.dart';
import '../../core/services/discover_metadata_cache.dart';
import '../../core/services/download_prefs.dart';
import '../../core/services/http/http_prefs.dart';
import '../../core/services/http/m_client.dart';
import '../../core/services/library_update_prefs.dart';
import '../../core/services/group_download_rules.dart';
import '../../core/services/local_cbz_prefs.dart';
import '../../core/services/local_cbz_scanner.dart';
import '../../core/services/annas_archive_prefs.dart';
import '../../core/services/source_webview_bridge.dart';
import '../../core/services/welib_service.dart';
import '../../core/services/metadata_enrichment_service.dart';
import '../../core/services/security_prefs.dart';
import '../../core/services/user_profile.dart';
import '../../router/router.dart';
import '../discover/explore_view_prefs.dart';
import '../library/library_provider.dart';
import '../reader/reader_settings_provider.dart';
import '../reader/reader_settings_sheet.dart' show ReadingMode;
import '../snippets/snippets_screen.dart';
import 'custom_font_ui.dart';
import 'open_source_licenses_sheet.dart';
import 'security_settings_page.dart';
import 'theme_pack_picker.dart';
import 'tracking_settings_page.dart';
import '../extensions/extensions_catalog_provider.dart';
import '../../theme/app_theme.dart';
import '../../theme/theme_provider.dart';
import '../../theme/tokens/app_colors.dart';
import '../../theme/tokens/app_motion.dart';
import '../../theme/tokens/app_spacing.dart';
import '../../widgets/animated_press.dart';
import '../../widgets/dialog_sheet.dart';
import '../../widgets/library_header.dart';
import '../../widgets/library_stats_panel.dart';
import '../../widgets/new_update_sheet.dart';
import '../../widgets/one_hand_spacer.dart';
import '../../widgets/page_transitions.dart';
import '../../widgets/screen_chrome.dart';
import '../../widgets/segmented_control.dart';
import '../../widgets/settings_section.dart';
import '../../widgets/toast.dart';
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final px = (72 * dpr).round();
    precacheImage(
      ResizeImage(
        const AssetImage('assets/branding/hon.png'),
        width: px,
        height: px,
      ),
      context,
    );
    return ScreenBackdrop(
      child: SafeArea(
        bottom: false,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.only(bottom: 100),
          children: [
            const OneHandSpacer(),
            const StaggeredFadeScale(index: 0, child: _ProfileHero()),
            const SizedBox(height: 16),
            const _SettingsHub(),
          ],
        ),
      ),
    );
  }
}

/// Soft Kenji-style avatar + greeting (photo when set, else initials).
class _ProfileHero extends ConsumerWidget {
  const _ProfileHero();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final profile = ref.watch(userProfileProvider);
    final name = profile.displayName.trim().isEmpty
        ? 'Reader'
        : profile.displayName.trim();
    final letter = name.isEmpty ? '?' : name[0].toUpperCase();
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
      child: Row(
        children: [
          Container(
            width: 52,
            height: 52,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: c.accent.withValues(alpha: 0.18),
              border: Border.all(color: c.accent.withValues(alpha: 0.45)),
              image: profile.hasAvatar
                  ? DecorationImage(
                      image: FileImage(File(profile.avatarPath!)),
                      fit: BoxFit.cover,
                    )
                  : null,
            ),
            child: profile.hasAvatar
                ? null
                : Text(
                    letter,
                    style: TextStyle(
                      color: c.accent,
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  profile.greeting(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Profile and preferences',
                  style: TextStyle(
                    color: c.textSecondary,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SettingsHub extends StatelessWidget {
  const _SettingsHub();

  @override
  Widget build(BuildContext context) {
    Widget row(int index, Widget child) =>
        StaggeredFadeScale(index: index, child: child);

    return SettingsSection(
      title: 'Settings',
      showHeader: false,
      children: [
        row(
          0,
          SettingsRow(
            icon: Icons.person_outline_rounded,
            title: 'Profile',
            subtitle: 'Name, photo, genres, stats',
            onTap: () => _open(context, 'Profile', const _ProfileSection()),
          ),
        ),
        row(
          1,
          SettingsRow(
            icon: Icons.bookmark_outline_rounded,
            title: 'Snippets',
            subtitle: 'Highlights and bookmarks',
            onTap: () => Navigator.of(context, rootNavigator: true).push(
              smoothSlideRoute(const SnippetsScreen()),
            ),
          ),
        ),
        row(
          2,
          SettingsRow(
            icon: Icons.palette_outlined,
            title: 'Appearance',
            subtitle: 'Theme, accent, single hand mode',
            onTap: () =>
                _open(context, 'Appearance', const _AppearanceSection()),
          ),
        ),
        row(
          3,
          SettingsRow(
            icon: Icons.text_fields_rounded,
            title: 'Typography',
            subtitle: 'Font, size, line height, bionic reading',
            onTap: () =>
                _open(context, 'Typography', const _TypographySection()),
          ),
        ),
        row(
          4,
          SettingsRow(
            icon: Icons.storage_outlined,
            title: 'Data',
            subtitle: 'Backup, downloads, library updates',
            onTap: () => _open(context, 'Data', const _DataPage()),
          ),
        ),
        row(
          5,
          SettingsRow(
            icon: Icons.shield_outlined,
            title: 'Security',
            subtitle: 'Incognito, app lock, secure screen',
            onTap: () =>
                _open(context, 'Security', const SecuritySettingsPage()),
          ),
        ),
        row(
          6,
          SettingsRow(
            icon: Icons.layers_outlined,
            title: 'Sources',
            subtitle: 'Ebook sources and manga plugins',
            onTap: () =>
                _open(context, 'Sources', const _SourcesAndPluginsPage()),
          ),
        ),
        row(
          7,
          SettingsRow(
            icon: Icons.track_changes_rounded,
            title: 'Tracking',
            subtitle: 'MAL, AniList',
            onTap: () =>
                _open(context, 'Tracking', const TrackingSettingsPage()),
          ),
        ),
        row(
          8,
          SettingsRow(
            icon: Icons.tune_rounded,
            iconColor: const Color(0xFF8888A0),
            title: 'Advanced',
            subtitle: 'Storage path, network, OAuth clients',
            onTap: () =>
                _open(context, 'Advanced', const _AdvancedSettingsPage()),
          ),
        ),
        row(
          9,
          SettingsRow(
            icon: Icons.info_outline_rounded,
            iconColor: const Color(0xFF8888A0),
            title: 'About',
            subtitle: 'App info, version, credits',
            onTap: () => _open(context, 'About', const _AboutSection()),
          ),
        ),
      ],
    );
  }

  void _open(BuildContext context, String title, Widget child) {
    // rootNavigator: true so the settings sub-page covers the bottom nav,
    // matching pre-go_router full-screen behavior (the Settings tab now
    // has its own nested Navigator under the StatefulShellRoute).
    Navigator.of(context, rootNavigator: true).push(
      PageRouteBuilder<void>(
        transitionDuration: AppMotion.base,
        reverseTransitionDuration: AppMotion.fast,
        pageBuilder: (_, animation, secondaryAnimation) =>
            _SettingsDestinationScreen(title: title, child: child),
        transitionsBuilder: (context, animation, secondaryAnimation, child) =>
            smoothSlidePageTransition(
              animation: animation,
              secondaryAnimation: secondaryAnimation,
              child: child,
            ),
      ),
    );
  }
}

class _SettingsDestinationScreen extends StatelessWidget {
  final String title;
  final Widget child;

  const _SettingsDestinationScreen({required this.title, required this.child});

  @override
  Widget build(BuildContext context) {
    // Own ScaffoldMessenger so SnackBars from this sub-page (Tracking,
    // Security, etc.) paint here — not on the Settings list underneath.
    // Pushed with rootNavigator:true, so MaterialApp's messenger is the shell.
    //
    // Body is in the tree for the whole slide (same as Profile / Typography).
    // RepaintBoundary keeps the expensive first layout as one layer so later
    // transition frames only composite. Do not wrap in StaggeredFadeScale —
    // that second animation fought the route slide and felt like hitch.
    return ScaffoldMessenger(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Material(
          type: MaterialType.transparency,
          child: ScreenBackdrop(
            child: SafeArea(
              bottom: false,
              child: ListView(
                padding: const EdgeInsets.only(bottom: 32),
                children: [
                  const OneHandSpacer(),
                  LibraryHeader(
                    title: title,
                    showBackButton: true,
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                  ),
                  RepaintBoundary(child: child),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DataPage extends StatelessWidget {
  const _DataPage();

  @override
  Widget build(BuildContext context) {
    return const Column(
      children: [
        _DataSection(),
        SizedBox(height: 20),
        _DownloadQueueSection(),
        SizedBox(height: 20),
        _LibraryUpdateSection(),
      ],
    );
  }
}

class _SourcesAndPluginsPage extends StatelessWidget {
  const _SourcesAndPluginsPage();

  @override
  Widget build(BuildContext context) {
    return const Column(
      children: [
        _SourcesSection(),
        SizedBox(height: 20),
        _WelibSection(),
        SizedBox(height: 20),
        _PluginsSection(),
      ],
    );
  }
}

class _AdvancedSettingsPage extends StatelessWidget {
  const _AdvancedSettingsPage();

  @override
  Widget build(BuildContext context) {
    return const Column(
      children: [
        _StorageSection(),
        SizedBox(height: 20),
        _BookMetadataSection(),
        SizedBox(height: 20),
        _AnnasArchiveKeysSection(),
        SizedBox(height: 20),
        _HttpNetworkSection(),
        SizedBox(height: 20),
        TrackingOAuthClientsSection(),
      ],
    );
  }
}

// ─── Appearance ──────────────────────────────────────────────────────────
class _AppearanceSection extends ConsumerWidget {
  const _AppearanceSection();

  static const _pad = EdgeInsets.symmetric(horizontal: 16);
  static const _gap = SizedBox(height: 20);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final theme = ref.watch(themeProvider);
    final tn = ref.read(themeProvider.notifier);
    final library = ref.watch(libraryProvider);
    final ln = ref.read(libraryProvider.notifier);

    return Column(
      children: [
        SettingsSection(
          title: 'Theme',
          padding: _pad,
          children: [
            _ThemeModePicker(
              value: theme.themeMode,
              onChanged: tn.setThemeMode,
            ),
            const ThemePackPicker(),
            SettingsRow(
              title: 'Sepia mode',
              subtitle: theme.usesCommunityPack
                  ? 'Turns off the color theme while active'
                  : 'Warm paper-like background',
              trailing: Switch(
                value: theme.sepiaMode,
                activeThumbColor: c.accent,
                onChanged: tn.setSepiaMode,
              ),
            ),
            SettingsRow(
              title: 'AMOLED dark mode',
              subtitle: theme.usesCommunityPack
                  ? 'Only applies with the Koma theme'
                  : 'True black for OLED screens',
              trailing: Switch(
                value: theme.amoledMode,
                activeThumbColor: c.accent,
                onChanged: theme.usesCommunityPack ? null : tn.setAmoledMode,
              ),
            ),
            SettingsRow(
              title: 'App font',
              subtitle: theme.uiFontLabel,
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () => CustomFontUi.showAppFontPicker(context, ref),
            ),
            SettingsRow(
              title: 'Imported fonts',
              subtitle: theme.customFonts.isEmpty
                  ? 'Add TTF/OTF files for UI and reading'
                  : '${theme.customFonts.length} font(s) on device',
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () => CustomFontUi.showManageFonts(context, ref),
            ),
          ],
        ),
        _gap,
        SettingsSection(
          title: 'Accent color',
          padding: _pad,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Used for highlights, selections, and the active state. '
                    'Device follows wallpaper Material You colors.',
                    style: TextStyle(color: c.textSecondary, fontSize: 11),
                  ),
                  const SizedBox(height: 14),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _AccentSwatch(
                          light: theme.lightDynamicPrimary ??
                              AppColors.accentIndigo,
                          dark: theme.darkDynamicPrimary ??
                              AppColors.accentIndigoDark,
                          label: 'Device',
                          selected: theme.followSystemAccent &&
                              theme.customAccentHex == null,
                          onTap: () => tn.setFollowSystemAccent(true),
                        ),
                        const SizedBox(width: 10),
                        for (final entry in const [
                          (
                            AccentPreset.indigo,
                            AppColors.accentIndigo,
                            AppColors.accentIndigoDark,
                            'Indigo',
                          ),
                          (
                            AccentPreset.amber,
                            AppColors.accentAmber,
                            AppColors.accentAmberDark,
                            'Amber',
                          ),
                          (
                            AccentPreset.forest,
                            AppColors.accentForest,
                            AppColors.accentForestDark,
                            'Forest',
                          ),
                          (
                            AccentPreset.aethelgard,
                            AppColors.aethelgardPrimary,
                            AppColors.aethelgardPrimaryDark,
                            'Neo-Noir',
                          ),
                        ]) ...[
                          _AccentSwatch(
                            light: entry.$2,
                            dark: entry.$3,
                            label: entry.$4,
                            selected:
                                !theme.followSystemAccent &&
                                theme.customAccentHex == null &&
                                theme.accent == entry.$1,
                            onTap: () => tn.setAccent(entry.$1),
                          ),
                          const SizedBox(width: 10),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Custom color',
                    style: TextStyle(
                      color: c.textPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 6),
                  _CustomAccentPicker(
                    current: theme.customAccentHex,
                    fallback: theme.accentColor,
                    onSubmit: tn.setCustomAccentHex,
                  ),
                ],
              ),
            ),
          ],
        ),
        _gap,
        SettingsSection(
          title: 'Library',
          padding: _pad,
          footer:
              'Simple lists every title in one vertical page. Recently opened titles pin to the top.',
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Display mode',
                    style: TextStyle(
                      color: c.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 10),
                  SegmentedControl<LibraryDisplayMode>(
                    segments: const {
                      LibraryDisplayMode.rich: 'Rich',
                      LibraryDisplayMode.simple: 'Simple',
                    },
                    value: library.displayMode,
                    onChanged: ln.setDisplayMode,
                  ),
                ],
              ),
            ),
          ],
        ),
        _gap,
        SettingsSection(
          title: 'Ergonomics',
          padding: _pad,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Dominant hand',
                    style: TextStyle(
                      color: c.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'Floating buttons on your preferred side for one-thumb reach.',
                    style: TextStyle(color: c.textSecondary, fontSize: 11),
                  ),
                  const SizedBox(height: 10),
                  SegmentedControl<HandMode>(
                    segments: const {
                      HandMode.right: 'Right',
                      HandMode.left: 'Left',
                    },
                    value: theme.handMode,
                    onChanged: tn.setHandMode,
                  ),
                ],
              ),
            ),
            const _OneHandToggle(),
          ],
        ),
      ],
    );
  }
}

/// Figma-style 3-column Light / Dark / System theme cards.
class _ThemeModePicker extends StatelessWidget {
  final ThemeMode value;
  final ValueChanged<ThemeMode> onChanged;

  const _ThemeModePicker({required this.value, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    const options = <(ThemeMode, String, IconData)>[
      (ThemeMode.light, 'Light', Icons.wb_sunny_outlined),
      (ThemeMode.dark, 'Dark', Icons.dark_mode_outlined),
      (ThemeMode.system, 'System', Icons.desktop_windows_outlined),
    ];
    // Match SettingsSection card corners (brLg) on the end cells.
    final endRadius = Radius.circular(AppSpacing.radiusLg);
    // Fixed height — IntrinsicHeight forces an extra layout pass on open.
    // Icon (20) + label (~16) + vertical padding (14×2) ≈ 64; leave headroom
    // for text scale so the Column does not overflow.
    return SizedBox(
      height: 84,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < options.length; i++) ...[
            Expanded(
              child: AnimatedPress(
                onTap: () => onChanged(options[i].$1),
                child: AnimatedContainer(
                  duration: AppMotion.base,
                  curve: AppMotion.standard,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  decoration: BoxDecoration(                    color: value == options[i].$1
                        ? c.accent.withValues(alpha: 0.16)
                        : Colors.transparent,
                    borderRadius: BorderRadius.only(
                      topLeft: i == 0 ? endRadius : Radius.zero,
                      topRight: i == options.length - 1
                          ? endRadius
                          : Radius.zero,
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        options[i].$3,
                        size: 20,
                        color: value == options[i].$1
                            ? c.accent
                            : c.textSecondary,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        options[i].$2,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: value == options[i].$1
                              ? FontWeight.w600
                              : FontWeight.w400,
                          color: value == options[i].$1
                              ? c.accent
                              : c.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (i < options.length - 1)
              VerticalDivider(
                width: 0.5,
                thickness: 0.5,
                color: c.border,
              ),
          ],
        ],
      ),
    );
  }
}

class _AccentSwatch extends StatelessWidget {
  final Color light;
  final Color dark;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _AccentSwatch({
    required this.light,
    required this.dark,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final color = isDark ? dark : light;
    return AnimatedPress(
      onTap: onTap,
      child: Column(
        children: [
          AnimatedContainer(
            duration: AppMotion.base,
            curve: AppMotion.standard,
            padding: selected ? const EdgeInsets.all(3) : EdgeInsets.zero,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(selected ? 14 : 10),
              border: selected
                  ? Border.all(color: color, width: 2)
                  : Border.all(color: Colors.transparent, width: 0),
            ),
            child: AnimatedContainer(
              duration: AppMotion.base,
              curve: AppMotion.standard,
              width: selected ? 40 : 44,
              height: selected ? 40 : 44,
              decoration: BoxDecoration(
                color: color,
                borderRadius: AppSpacing.brMd,
                border: Border.all(
                  color: selected ? Colors.transparent : c.border,
                  width: selected ? 0 : 1,
                ),
              ),
              child: selected
                  ? Icon(
                      Icons.check,
                      size: 18,
                      color: color.computeLuminance() > 0.5
                          ? const Color(0xFF1A1815)
                          : Colors.white,
                    )
                  : null,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            label,
            style: TextStyle(
              color: selected ? color : c.textSecondary,
              fontSize: 10,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ],
      ),
    );
  }
}

class _CustomAccentPicker extends StatefulWidget {
  final String? current;
  final Color fallback;
  final ValueChanged<String?> onSubmit;

  const _CustomAccentPicker({
    required this.current,
    required this.fallback,
    required this.onSubmit,
  });

  @override
  State<_CustomAccentPicker> createState() => _CustomAccentPickerState();
}

class _CustomAccentPickerState extends State<_CustomAccentPicker> {
  Color? _draft;

  @override
  void initState() {
    super.initState();
    _draft = ThemeState.resolveHex(widget.current ?? '');
  }

  @override
  void didUpdateWidget(covariant _CustomAccentPicker old) {
    super.didUpdateWidget(old);
    if (old.current != widget.current) {
      _draft = ThemeState.resolveHex(widget.current ?? '');
    }
  }

  String _toHex(Color color) {
    final r = ((color.r * 255.0).round() & 0xff).toRadixString(16).padLeft(2, '0');
    final g = ((color.g * 255.0).round() & 0xff).toRadixString(16).padLeft(2, '0');
    final b = ((color.b * 255.0).round() & 0xff).toRadixString(16).padLeft(2, '0');
    return '#${r.toUpperCase()}${g.toUpperCase()}${b.toUpperCase()}';
  }

  Future<void> _openPicker() async {
    final initial = _draft ??
        ThemeState.resolveHex(widget.current ?? '') ??
        widget.fallback;
    final picked = await showDialog<Color>(
      context: context,
      builder: (ctx) => _AccentColorPickerDialog(initial: initial),
    );
    if (picked == null || !mounted) return;
    setState(() => _draft = picked);
  }

  void _apply() {
    final draft = _draft;
    if (draft == null) return;
    widget.onSubmit(_toHex(draft));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final preview = _draft ??
        ThemeState.resolveHex(widget.current ?? '') ??
        widget.fallback;
    final hex = _draft != null
        ? _toHex(_draft!)
        : (widget.current?.trim().isNotEmpty == true
            ? widget.current!.trim()
            : null);
    final canApply = _draft != null;

    return Row(
      children: [
        AnimatedPress(
          onTap: _openPicker,
          child: Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: preview,
              borderRadius: AppSpacing.brSm,
              border: Border.all(color: c.border, width: 0.5),
            ),
            child: Icon(
              Icons.colorize_rounded,
              size: 18,
              color: preview.computeLuminance() > 0.5
                  ? const Color(0xFF1A1815)
                  : Colors.white,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: AnimatedPress(
            onTap: _openPicker,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              decoration: BoxDecoration(
                color: c.surfaceMuted,
                borderRadius: AppSpacing.brSm,
                border: Border.all(color: c.border, width: 0.5),
              ),
              child: Text(
                hex ?? 'Tap to pick a color',
                style: TextStyle(
                  color: hex != null ? c.textPrimary : c.textTertiary,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  fontFamily: 'monospace',
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        AnimatedPress(
          onTap: canApply ? _apply : null,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: canApply ? c.accent : c.surfaceMuted,
              borderRadius: AppSpacing.brPill,
            ),
            child: Text(
              'Apply',
              style: TextStyle(
                color: canApply ? c.onAccent : c.textTertiary,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _AccentColorPickerDialog extends StatefulWidget {
  final Color initial;
  const _AccentColorPickerDialog({required this.initial});

  @override
  State<_AccentColorPickerDialog> createState() =>
      _AccentColorPickerDialogState();
}

class _AccentColorPickerDialogState extends State<_AccentColorPickerDialog> {
  late HSVColor _hsv;

  @override
  void initState() {
    super.initState();
    _hsv = HSVColor.fromColor(widget.initial);
  }

  String _toHex(Color color) {
    final r = ((color.r * 255.0).round() & 0xff).toRadixString(16).padLeft(2, '0');
    final g = ((color.g * 255.0).round() & 0xff).toRadixString(16).padLeft(2, '0');
    final b = ((color.b * 255.0).round() & 0xff).toRadixString(16).padLeft(2, '0');
    return '#${r.toUpperCase()}${g.toUpperCase()}${b.toUpperCase()}';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final color = _hsv.toColor();
    return AlertDialog(
      backgroundColor: c.surface,
      title: Text('Pick accent color', style: TextStyle(color: c.textPrimary)),
      content: SizedBox(
        width: 280,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AspectRatio(
              aspectRatio: 1.2,
              child: _SvPicker(
                hsv: _hsv,
                onChanged: (v) => setState(() => _hsv = v),
              ),
            ),
            const SizedBox(height: 14),
            _HueSlider(
              hue: _hsv.hue,
              onChanged: (h) => setState(() => _hsv = _hsv.withHue(h)),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: color,
                    borderRadius: AppSpacing.brSm,
                    border: Border.all(color: c.border, width: 0.5),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _toHex(color),
                    style: TextStyle(
                      color: c.textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
              ],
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
          onPressed: () => Navigator.pop(context, color),
          child: Text('Select', style: TextStyle(color: c.accent)),
        ),
      ],
    );
  }
}

class _HueSlider extends StatelessWidget {
  final double hue;
  final ValueChanged<double> onChanged;
  const _HueSlider({required this.hue, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 28,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final w = constraints.maxWidth;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragUpdate: (d) {
              final local = (d.localPosition.dx).clamp(0.0, w);
              onChanged((local / w) * 360.0);
            },
            onTapDown: (d) {
              final local = d.localPosition.dx.clamp(0.0, w);
              onChanged((local / w) * 360.0);
            },
            child: CustomPaint(
              size: Size(w, 28),
              painter: _HueTrackPainter(hue: hue),
            ),
          );
        },
      ),
    );
  }
}

class _HueTrackPainter extends CustomPainter {
  final double hue;
  const _HueTrackPainter({required this.hue});

  @override
  void paint(Canvas canvas, Size size) {
    final r = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, 8, size.width, 12),
      const Radius.circular(6),
    );
    final paint = Paint()
      ..shader = const LinearGradient(
        colors: [
          Color(0xFFFF0000),
          Color(0xFFFFFF00),
          Color(0xFF00FF00),
          Color(0xFF00FFFF),
          Color(0xFF0000FF),
          Color(0xFFFF00FF),
          Color(0xFFFF0000),
        ],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));
    canvas.drawRRect(r, paint);
    final x = (hue / 360.0).clamp(0.0, 1.0) * size.width;
    canvas.drawCircle(
      Offset(x, size.height / 2),
      10,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.fill,
    );
    canvas.drawCircle(
      Offset(x, size.height / 2),
      10,
      Paint()
        ..color = Colors.black26
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
  }

  @override
  bool shouldRepaint(covariant _HueTrackPainter old) => old.hue != hue;
}

class _SvPicker extends StatelessWidget {
  final HSVColor hsv;
  final ValueChanged<HSVColor> onChanged;
  const _SvPicker({required this.hsv, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        void update(Offset local) {
          final s = (local.dx / size.width).clamp(0.0, 1.0);
          final v = 1.0 - (local.dy / size.height).clamp(0.0, 1.0);
          onChanged(hsv.withSaturation(s).withValue(v));
        }

        return GestureDetector(
          onPanDown: (d) => update(d.localPosition),
          onPanUpdate: (d) => update(d.localPosition),
          child: CustomPaint(
            size: size,
            painter: _SvPainter(hsv: hsv),
          ),
        );
      },
    );
  }
}

class _SvPainter extends CustomPainter {
  final HSVColor hsv;
  const _SvPainter({required this.hsv});

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(10));
    canvas.save();
    canvas.clipRRect(rrect);

    final hueColor = HSVColor.fromAHSV(1, hsv.hue, 1, 1).toColor();
    canvas.drawRect(rect, Paint()..color = hueColor);
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          colors: [Colors.white, Colors.white.withValues(alpha: 0)],
        ).createShader(rect),
    );
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.transparent, Colors.black],
        ).createShader(rect),
    );

    final cx = hsv.saturation * size.width;
    final cy = (1.0 - hsv.value) * size.height;
    canvas.drawCircle(
      Offset(cx, cy),
      9,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5,
    );
    canvas.drawCircle(
      Offset(cx, cy),
      9,
      Paint()
        ..color = Colors.black38
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _SvPainter old) =>
      old.hsv.hue != hsv.hue ||
      old.hsv.saturation != hsv.saturation ||
      old.hsv.value != hsv.value;
}

class _OneHandToggle extends ConsumerWidget {
  const _OneHandToggle();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = ref.watch(themeProvider);
    final tn = ref.read(themeProvider.notifier);
    final c = context.colors;
    return SettingsRow(
      title: 'Single hand mode',
      subtitle:
          'Pushes content toward the bottom half of the screen for easier thumb reach.',
      trailing: Switch(
        value: theme.oneHandMode,
        activeThumbColor: c.accent,
        onChanged: tn.setOneHandMode,
      ),
    );
  }
}

// ─── Typography ──────────────────────────────────────────────────────────
class _TypographySection extends ConsumerWidget {
  const _TypographySection();

  static const _pad = EdgeInsets.symmetric(horizontal: 16);
  static const _gap = SizedBox(height: 20);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = ref.watch(themeProvider);
    final tn = ref.read(themeProvider.notifier);
    return Column(
      children: [
        SettingsSection(
          title: 'Reading font',
          padding: _pad,
          children: [
            SettingsRow(
              icon: Icons.text_fields,
              title: 'Reading font',
              subtitle: p.readingFontLabel,
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () => CustomFontUi.showReadingFontPicker(context, ref),
            ),
          ],
        ),
        _gap,
        SettingsSection(
          title: 'Layout',
          padding: _pad,
          children: [
            SettingsRow(
              icon: Icons.format_size,
              title: 'Font size',
              subtitle: '${p.fontSize.toInt()}px',
              trailing: SizedBox(
                width: 110,
                child: Slider(
                  value: p.fontSize,
                  min: 13,
                  max: 26,
                  divisions: 13,
                  activeColor: context.colors.accent,
                  onChanged: tn.setFontSize,
                ),
              ),
            ),
            SettingsRow(
              icon: Icons.format_line_spacing,
              title: 'Line height',
              subtitle: '${p.lineHeight.toStringAsFixed(2)}×',
              trailing: SizedBox(
                width: 110,
                child: Slider(
                  value: p.lineHeight,
                  min: 1.2,
                  max: 2.2,
                  divisions: 10,
                  activeColor: context.colors.accent,
                  onChanged: tn.setLineHeight,
                ),
              ),
            ),
            SettingsRow(
              icon: Icons.width_normal,
              title: 'Page width',
              subtitle: '${p.pageWidth.toInt()}px',
              trailing: SizedBox(
                width: 110,
                child: Slider(
                  value: p.pageWidth,
                  min: 520,
                  max: 760,
                  divisions: 12,
                  activeColor: context.colors.accent,
                  onChanged: tn.setPageWidth,
                ),
              ),
            ),
          ],
        ),
        _gap,
        SettingsSection(
          title: 'Reading mode',
          padding: _pad,
          children: [
            SettingsRow(
              icon: Icons.auto_stories_outlined,
              title: 'Default manga reading mode',
              subtitle:
                  '${_mangaReadingModeLabel(ref.watch(readerSettingsProvider).readingMode)} · unread titles',
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () => _showMangaReadingModePicker(context, ref),
            ),
            SettingsRow(
              icon: Icons.bolt,
              title: 'Bionic reading',
              subtitle: 'Bold the first 40% of every word',
              trailing: Switch(
                value: p.bionicReading,
                activeThumbColor: context.colors.accent,
                onChanged: tn.setBionicReading,
              ),
            ),
            SettingsRow(
              icon: Icons.format_align_left,
              title: 'Text alignment',
              subtitle: _alignName(p.textAlign),
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () => _showAlignPicker(context, ref, p),
            ),
          ],
        ),
      ],
    );
  }

  String _mangaReadingModeLabel(ReadingMode mode) => switch (mode) {
        ReadingMode.defaultL2R => 'Left to right',
        ReadingMode.rightToLeft => 'Right to left',
        ReadingMode.webtoon => 'Webtoon',
        ReadingMode.longStrip => 'Long strip',
        ReadingMode.longStripWithGaps => 'Strip + gaps',
      };

  void _showMangaReadingModePicker(BuildContext context, WidgetRef ref) {
    final current = ref.read(readerSettingsProvider).readingMode;
    final c = context.colors;
    final options = const [
      (ReadingMode.defaultL2R, 'Left to right', Icons.swipe_right_outlined),
      (ReadingMode.rightToLeft, 'Right to left', Icons.swipe_left_outlined),
      (ReadingMode.webtoon, 'Webtoon', Icons.view_day_outlined),
      (ReadingMode.longStrip, 'Long strip', Icons.view_agenda_outlined),
      (
        ReadingMode.longStripWithGaps,
        'Strip + gaps',
        Icons.view_stream_outlined,
      ),
    ];
    StashSheet.show<void>(
      context,
      title: 'Default manga reading mode',
      subtitle: 'Used when a series has no per-title override.',
      initialChildSize: 0.55,
      maxChildSize: 0.75,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: [
          for (final o in options) ...[
            AnimatedPress(
              onTap: () {
                ref.read(readerSettingsProvider.notifier).setReadingMode(o.$1);
                Navigator.pop(context);
              },
              child: Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: current == o.$1 ? c.accentMuted : c.surface,
                  borderRadius: AppSpacing.brLg,
                  border: Border.all(
                    color: current == o.$1 ? c.accent : c.border,
                    width: current == o.$1 ? 1.2 : 0.5,
                  ),
                ),
                child: Row(
                  children: [
                    Icon(o.$3, color: c.textPrimary),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        o.$2,
                        style: TextStyle(
                          color: c.textPrimary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (current == o.$1)
                      Icon(Icons.check_rounded, color: c.accent),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  String _alignName(TextAlign a) {
    switch (a) {
      case TextAlign.left:
        return 'Left';
      case TextAlign.justify:
        return 'Justify';
      case TextAlign.center:
        return 'Center';
      case TextAlign.right:
        return 'Right';
      case TextAlign.start:
        return 'Start';
      case TextAlign.end:
        return 'End';
    }
  }

  void _showAlignPicker(BuildContext context, WidgetRef ref, ThemeState p) {
    final tn = ref.read(themeProvider.notifier);
    final c = context.colors;
    final options = const [
      (TextAlign.left, 'Left', Icons.format_align_left),
      (TextAlign.justify, 'Justify', Icons.format_align_justify),
      (TextAlign.center, 'Center', Icons.format_align_center),
    ];
    StashSheet.show<void>(
      context,
      title: 'Text alignment',
      subtitle: 'How chapter text is aligned.',
      initialChildSize: 0.5,
      maxChildSize: 0.7,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: [
          for (final o in options) ...[
            AnimatedPress(
              onTap: () {
                tn.setTextAlign(o.$1);
                Navigator.pop(context);
              },
              child: Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: p.textAlign == o.$1 ? c.accentMuted : c.surface,
                  borderRadius: AppSpacing.brLg,
                  border: Border.all(
                    color: p.textAlign == o.$1 ? c.accent : c.border,
                    width: p.textAlign == o.$1 ? 1.2 : 0.5,
                  ),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: c.surfaceMuted,
                        borderRadius: AppSpacing.brSm,
                      ),
                      child: Icon(o.$3, size: 20, color: c.textPrimary),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            o.$2,
                            style: TextStyle(
                              color: c.textPrimary,
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Sample preview paragraph for ${o.$2.toLowerCase()} alignment.',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: c.textSecondary,
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (p.textAlign == o.$1)
                      Icon(Icons.check, color: c.accent, size: 20),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ─── Book metadata (Open Library / Google Books via Rust engine) ───────
class _BookMetadataSection extends ConsumerStatefulWidget {
  const _BookMetadataSection();

  @override
  ConsumerState<_BookMetadataSection> createState() =>
      _BookMetadataSectionState();
}

class _BookMetadataSectionState extends ConsumerState<_BookMetadataSection> {
  late final TextEditingController _apiKeyCtrl;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _apiKeyCtrl = TextEditingController();
    SharedPreferences.getInstance().then((prefs) {
      if (!mounted) return;
      _apiKeyCtrl.text = prefs.getString(kGoogleBooksApiKeyPref) ?? '';
      setState(() => _loaded = true);
    });
  }

  @override
  void dispose() {
    _apiKeyCtrl.dispose();
    super.dispose();
  }

  Future<void> _saveKey(String value) async {
    final prefs = await SharedPreferences.getInstance();
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await prefs.remove(kGoogleBooksApiKeyPref);
    } else {
      await prefs.setString(kGoogleBooksApiKeyPref, trimmed);
    }
  }

  Future<void> _fetchAll() async {
    final books = ref.read(libraryProvider).books;
    if (books.isEmpty) {
      if (!mounted) return;
      StashToast.show(
        context,
        message: 'No books in library',
        icon: Icons.info_outline,
      );
      return;
    }
    final enrichment = ref.read(metadataEnrichmentProvider.notifier);
    await enrichment.enrichAll(books);
    await ref.read(libraryProvider.notifier).loadBooks();
    if (!mounted) return;
    final progress = ref.read(metadataEnrichmentProvider);
    StashToast.show(
      context,
      message: progress.lastMessage ?? 'Done',
      icon: progress.errors.isEmpty ? Icons.auto_awesome : Icons.error_outline,
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final progress = ref.watch(metadataEnrichmentProvider);
    final discoverEnrich =
        ref.watch(discoverMetadataEnabledProvider).value ??
        kDiscoverMetadataEnabledDefault;
    final compactMangaRails = ref.watch(exploreCompactMangaRailsProvider);
    return SettingsSection(
      title: 'Book metadata',
      padding: const EdgeInsets.symmetric(horizontal: 16),
      footer:
          'Looks up author, cover, genres, and release date via Open Library (primary) and Google Books (fallback). An API key improves Google Books rate limits but is optional.',
      children: [
        SettingsRow(
          icon: Icons.view_week_outlined,
          title: 'Compact Explore manga results',
          subtitle: compactMangaRails
              ? 'Each source shows up to 5 covers in a horizontal row'
              : 'Each source lists every hit in a vertical grid',
          trailing: Switch(
            value: compactMangaRails,
            activeThumbColor: c.accent,
            onChanged: (v) => ref
                .read(exploreCompactMangaRailsProvider.notifier)
                .setEnabled(v),
          ),
        ),
        SettingsRow(
          icon: Icons.travel_explore_outlined,
          title: 'Enrich Discover book covers',
          subtitle: discoverEnrich
              ? 'Open Library lookups run after each book search'
              : 'Off — Discover shows source posters only (faster)',
          trailing: Switch(
            value: discoverEnrich,
            activeThumbColor: c.accent,
            onChanged: (v) =>
                ref.read(discoverMetadataEnabledProvider.notifier).setEnabled(v),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: TextField(
            controller: _apiKeyCtrl,
            enabled: _loaded && !progress.running,
            obscureText: true,
            decoration: InputDecoration(
              labelText: 'Google Books API key (optional)',
              labelStyle: TextStyle(color: c.textSecondary),
              border: const OutlineInputBorder(),
              isDense: true,
            ),
            onChanged: _saveKey,
          ),
        ),
        SettingsRow(
          icon: Icons.auto_awesome,
          title: 'Fetch metadata for all books',
          subtitle: progress.running
              ? 'Fetching ${progress.current}/${progress.total}…'
              : (progress.lastMessage ?? 'Enrich library books from the web'),
          trailing: progress.running
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : null,
          onTap: progress.running ? null : _fetchAll,
        ),
      ],
    );
  }
}

// ─── Library update category filters ───────────────────────────────────
/// Per-group auto-download overrides (near library update prefs).
class _GroupDownloadRulesSection extends ConsumerStatefulWidget {
  const _GroupDownloadRulesSection();

  @override
  ConsumerState<_GroupDownloadRulesSection> createState() =>
      _GroupDownloadRulesSectionState();
}

class _GroupDownloadRulesSectionState
    extends ConsumerState<_GroupDownloadRulesSection> {
  Map<int, GroupDownloadRule> _rules = const {};
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    GroupDownloadRules.load().then((r) {
      if (mounted) {
        setState(() {
          _rules = r;
          _loaded = true;
        });
      }
    });
  }

  Future<void> _setRule(int groupId, GroupDownloadRule rule) async {
    final next = Map<int, GroupDownloadRule>.from(_rules);
    if (rule == GroupDownloadRule.inherit) {
      next.remove(groupId);
    } else {
      next[groupId] = rule;
    }
    await GroupDownloadRules.save(next);
    if (mounted) setState(() => _rules = next);
  }

  String _label(GroupDownloadRule rule) => switch (rule) {
        GroupDownloadRule.inherit => 'Inherit',
        GroupDownloadRule.always => 'Always',
        GroupDownloadRule.never => 'Never',
        GroupDownloadRule.unreadOnly => 'Unread only',
      };

  @override
  Widget build(BuildContext context) {
    final groups = ref.watch(libraryProvider).groups;
    if (!_loaded || groups.isEmpty) return const SizedBox.shrink();
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Text(
            'GROUP DOWNLOAD RULES',
            style: TextStyle(
              color: c.textTertiary,
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.8,
            ),
          ),
        ),
        for (final group in groups)
          SettingsRow(
            icon: Icons.layers_outlined,
            title: group.name,
            subtitle: 'Auto-download when library finds new chapters',
            trailing: PopupMenuButton<GroupDownloadRule>(
              initialValue: _rules[group.id] ?? GroupDownloadRule.inherit,
              onSelected: (v) => _setRule(group.id, v),
              itemBuilder: (_) => [
                for (final r in GroupDownloadRule.values)
                  PopupMenuItem(value: r, child: Text(_label(r))),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _label(_rules[group.id] ?? GroupDownloadRule.inherit),
                      style: TextStyle(color: c.textSecondary, fontSize: 13),
                    ),
                    Icon(Icons.keyboard_arrow_down, color: c.textSecondary),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _LibraryCategoryFilterRow extends ConsumerStatefulWidget {
  const _LibraryCategoryFilterRow();

  @override
  ConsumerState<_LibraryCategoryFilterRow> createState() =>
      _LibraryCategoryFilterRowState();
}

class _LibraryCategoryFilterRowState
    extends ConsumerState<_LibraryCategoryFilterRow> {
  LibraryUpdateCategoryFilters? _filters;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final f = await LibraryUpdatePrefs.loadCategoryFilters();
    if (mounted) setState(() => _filters = f);
  }

  Future<void> _edit() async {
    final cats = ref.read(libraryProvider).categories;
    if (cats.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No library categories yet')),
      );
      return;
    }
    final current = _filters ?? const LibraryUpdateCategoryFilters();
    final include = Set<int>.from(current.includeCategoryIds);
    final exclude = Set<int>.from(current.excludeCategoryIds);

    final result = await showDialog<LibraryUpdateCategoryFilters>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('Update poll categories'),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Include only (empty = all):'),
                  ...cats.map(
                    (c) => CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(c.name),
                      value: include.contains(c.id),
                      onChanged: (v) => setDlg(() {
                        if (v == true) {
                          include.add(c.id);
                        } else {
                          include.remove(c.id);
                        }
                      }),
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text('Exclude:'),
                  ...cats.map(
                    (c) => CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(c.name),
                      value: exclude.contains(c.id),
                      onChanged: (v) => setDlg(() {
                        if (v == true) {
                          exclude.add(c.id);
                        } else {
                          exclude.remove(c.id);
                        }
                      }),
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(
                ctx,
                LibraryUpdateCategoryFilters(
                  includeCategoryIds: include.toList(),
                  excludeCategoryIds: exclude.toList(),
                ),
              ),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (result == null) return;
    await LibraryUpdatePrefs.saveCategoryFilters(result);
    if (mounted) setState(() => _filters = result);
  }

  @override
  Widget build(BuildContext context) {
    final f = _filters;
    final subtitle = f == null
        ? 'Loading…'
        : (f.includeCategoryIds.isEmpty && f.excludeCategoryIds.isEmpty)
        ? 'All categories (no filters)'
        : 'Include ${f.includeCategoryIds.length} · exclude ${f.excludeCategoryIds.length}';
    return SettingsRow(
      icon: Icons.category_outlined,
      title: 'Category filters',
      subtitle: subtitle,
      trailing: const Icon(Icons.chevron_right, size: 18),
      onTap: _edit,
    );
  }
}

// ─── Download queue ────────────────────────────────────────────────────
class _DownloadQueueSection extends ConsumerWidget {
  const _DownloadQueueSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pending = ref.watch(downloadManagerProvider).pendingCount;
    return SettingsSection(
      title: 'Downloads',
      padding: const EdgeInsets.symmetric(horizontal: 16),
      footer:
          'Chapter downloads run in a shared queue across titles. Wi‑Fi and charging gates apply to the download queue (not manual library checks).',
      children: [
        SettingsRow(
          icon: Icons.download_outlined,
          title: 'Download queue',
          subtitle: pending > 0
              ? '$pending chapter${pending == 1 ? '' : 's'} pending'
              : 'Pause, cancel, or retry chapter downloads',
          trailing: const Icon(Icons.chevron_right, size: 18),
          onTap: () => context.pushNamed(Routes.downloadQueue),
        ),
        _PrefSwitchRow(
          key: const Key('download_wifi_only'),
          icon: Icons.wifi,
          title: 'Download over Wi‑Fi only',
          subtitle: 'Queue waits for an unmetered network',
          prefKey: DownloadPrefs.keyWifiOnly,
          defaultValue: DownloadPrefs.defaultWifiOnly,
        ),
        _PrefSwitchRow(
          key: const Key('download_charging_only'),
          icon: Icons.battery_charging_full,
          title: 'Download only while charging',
          subtitle: 'Queue waits until the device is charging',
          prefKey: DownloadPrefs.keyChargingOnly,
          defaultValue: DownloadPrefs.defaultChargingOnly,
        ),
        _PrefSwitchRow(
          key: const Key('download_delete_after_read'),
          icon: Icons.auto_delete_outlined,
          title: 'Delete downloads after read',
          subtitle: 'Remove local chapter files when marked read',
          prefKey: DownloadPrefs.keyDeleteAfterRead,
          defaultValue: DownloadPrefs.defaultDeleteAfterRead,
        ),
      ],
    );
  }
}

// ─── Library updates (chapter polling) ─────────────────────────────────
class _LibraryUpdateSection extends ConsumerWidget {
  const _LibraryUpdateSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final update = ref.watch(libraryUpdateProvider);
    final lastReport = ref.watch(libraryUpdateResultProvider);
    final lastChecked = update.lastCheckedAt;
    return SettingsSection(
      title: 'Library updates',
      padding: const EdgeInsets.symmetric(horizontal: 16),
      footer:
          'Check now always fetches every library title. Skip filters below '
          'apply only to auto/background checks. Background checks can also '
          'wait for Wi‑Fi or charging. Turning on auto-download queues newly '
          'discovered chapters after each successful check.',
      children: [
        SettingsRow(
          icon: Icons.autorenew,
          title: 'Auto-check for new chapters',
          subtitle: update.enabled ? 'On' : 'Off',
          trailing: Switch(
            value: update.enabled,
            activeThumbColor: c.accent,
            onChanged: (v) =>
                ref.read(libraryUpdateProvider.notifier).setEnabled(v),
          ),
        ),
        _PrefSwitchRow(
          key: const Key('notify_new_chapters'),
          icon: Icons.notifications_outlined,
          title: 'Notify on new chapters',
          subtitle:
              'Send a system notification when a check finds new chapters',
          prefKey: 'notify_new_chapters',
          defaultValue: true,
        ),
        SettingsRow(
          icon: Icons.schedule_outlined,
          title: 'Check every',
          subtitle: LibraryUpdatePrefs.formatInterval(update.interval),
          trailing: PopupMenuButton<int>(
            icon: Icon(Icons.keyboard_arrow_down, color: c.textSecondary),
            tooltip: 'Interval',
            onSelected: (minutes) => ref
                .read(libraryUpdateProvider.notifier)
                .setInterval(Duration(minutes: minutes)),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 5, child: Text('5 minutes')),
              PopupMenuItem(value: 15, child: Text('15 minutes')),
              PopupMenuItem(value: 30, child: Text('30 minutes')),
              PopupMenuItem(value: 60, child: Text('1 hour')),
              PopupMenuItem(value: 6 * 60, child: Text('6 hours')),
              PopupMenuItem(value: 12 * 60, child: Text('12 hours')),
              PopupMenuItem(value: 24 * 60, child: Text('24 hours')),
            ],
          ),
        ),
        SettingsRow(
          icon: Icons.wifi,
          title: 'Only on Wi‑Fi',
          subtitle: 'Background checks wait for an unmetered network',
          trailing: Switch(
            value: update.wifiOnly,
            activeThumbColor: c.accent,
            onChanged: update.enabled
                ? (v) =>
                      ref.read(libraryUpdateProvider.notifier).setWifiOnly(v)
                : null,
          ),
        ),
        SettingsRow(
          icon: Icons.battery_charging_full,
          title: 'Only while charging',
          subtitle: 'Background checks wait until the device is charging',
          trailing: Switch(
            value: update.chargingOnly,
            activeThumbColor: c.accent,
            onChanged: update.enabled
                ? (v) => ref
                      .read(libraryUpdateProvider.notifier)
                      .setChargingOnly(v)
                : null,
          ),
        ),
        _PrefSwitchRow(
          key: const Key('library_update_skip_completed'),
          icon: Icons.check_circle_outline,
          title: 'Skip completed titles',
          subtitle: 'Auto-check: skip manga marked completed by the source',
          prefKey: LibraryUpdatePrefs.keySkipCompleted,
          defaultValue: LibraryUpdatePrefs.defaultSkipCompleted,
        ),
        _PrefSwitchRow(
          key: const Key('library_update_skip_with_unread'),
          icon: Icons.mark_email_unread_outlined,
          title: 'Skip titles with unread chapters',
          subtitle: 'Auto-check: only titles you are fully caught up on',
          prefKey: LibraryUpdatePrefs.keySkipWithUnread,
          defaultValue: LibraryUpdatePrefs.defaultSkipWithUnread,
        ),
        _PrefSwitchRow(
          key: const Key('library_update_skip_not_started'),
          icon: Icons.play_circle_outline,
          title: 'Skip not-started titles',
          subtitle: 'Auto-check: only titles you have started reading',
          prefKey: LibraryUpdatePrefs.keySkipNotStarted,
          defaultValue: LibraryUpdatePrefs.defaultSkipNotStarted,
        ),
        _PrefSwitchRow(
          key: const Key('download_new'),
          icon: Icons.download_outlined,
          title: 'Download new chapters',
          subtitle: 'Auto-queue chapters discovered by a library check',
          prefKey: LibraryUpdatePrefs.keyDownloadNew,
          defaultValue: LibraryUpdatePrefs.defaultDownloadNew,
        ),
        const _GroupDownloadRulesSection(),
        _LibraryCategoryFilterRow(),
        SettingsRow(
          icon: Icons.refresh,
          title: 'Check now',
          subtitle: update.checking
              ? 'Checking all library titles…'
              : update.error != null
              ? 'Failed — tap to retry'
              : lastChecked != null
              ? 'Last checked ${_timeAgo(lastChecked)} · ${lastReport?.totalNew ?? update.lastNewChapterCount} new'
              : 'Fetches every library title from sources',
          trailing: update.checking
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : null,
          onTap: update.checking
              ? null
              : () => ref
                    .read(libraryUpdateProvider.notifier)
                    .checkForNewChapters(applyRestrictions: false),
        ),
      ],
    );
  }
}

/// A SettingsRow whose Switch persists to a SharedPreferences boolean.
class _PrefSwitchRow extends StatefulWidget {
  const _PrefSwitchRow({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.prefKey,
    this.defaultValue = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String prefKey;
  final bool defaultValue;

  @override
  State<_PrefSwitchRow> createState() => _PrefSwitchRowState();
}

class _PrefSwitchRowState extends State<_PrefSwitchRow> {
  bool _value = false;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((prefs) {
      if (!mounted) return;
      setState(() {
        _value = prefs.getBool(widget.prefKey) ?? widget.defaultValue;
        _loaded = true;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SettingsRow(
      icon: widget.icon,
      title: widget.title,
      subtitle: widget.subtitle,
      trailing: Switch(
        value: _loaded ? _value : widget.defaultValue,
        activeThumbColor: c.accent,
        onChanged: (v) async {
          setState(() {
            _value = v;
            _loaded = true;
          });
          final prefs = await SharedPreferences.getInstance();
          await prefs.setBool(widget.prefKey, v);
        },
      ),
    );
  }
}

String _timeAgo(DateTime t) {
  final diff = DateTime.now().difference(t);
  if (diff.inMinutes < 1) return 'just now';
  if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
  if (diff.inHours < 24) return '${diff.inHours}h ago';
  return '${diff.inDays}d ago';
}

/// Soft tinted pill used as Export / Import trailing affordance.
class _TintedActionChip extends StatelessWidget {
  final String label;
  final IconData icon;
  final Color color;

  const _TintedActionChip({
    required this.label,
    required this.icon,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.13),
        borderRadius: AppSpacing.brMd,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

// ─── Storage ─────────────────────────────────────────────────────────────
class _StorageSection extends ConsumerStatefulWidget {
  const _StorageSection();

  @override
  ConsumerState<_StorageSection> createState() => _StorageSectionState();
}

class _StorageSectionState extends ConsumerState<_StorageSection> {
  bool _picking = false;
  bool _pickingCbz = false;
  String? _cbzFolder;

  @override
  void initState() {
    super.initState();
    LocalCbzPrefs.folderPath().then((path) {
      if (mounted) setState(() => _cbzFolder = path);
    });
  }

  @override
  Widget build(BuildContext context) {
    final path = AppStorage.rootPath;
    return SettingsSection(
      title: 'Storage',
      padding: const EdgeInsets.symmetric(horizontal: 16),
      footer:
          'Downloaded ebooks, manga chapters, covers, fonts, '
          'and the library database are stored here. Changing the folder '
          'moves Koma’s library files. On Android 11+, shared folders '
          '(like /storage/emulated/0/koma) need All files access.\n\n'
          'Local manga uses a folder of CBZ files (one series folder → one '
          'title with many chapters), not a single zip. Point this at the '
          'parent of series folders, or at a series folder itself. When a '
          'folder is set, Koma auto-watches it and rescans quietly on changes.',
      children: [
        SettingsRow(
          icon: Icons.folder_outlined,
          title: 'Data folder',
          subtitle: path ?? 'App default (internal storage)',
          trailing: _picking
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.chevron_right),
          onTap: _picking ? null : _pickFolder,
        ),
        if (path != null)
          SettingsRow(
            icon: Icons.restart_alt,
            title: 'Use app default',
            subtitle: 'Move data back to internal storage',
            onTap: _clearFolder,
          ),
        SettingsRow(
          icon: Icons.folder_zip_outlined,
          title: 'Local manga folder',
          subtitle: _cbzFolder == null
              ? 'Not set — import CBZ/CBR series'
              : '$_cbzFolder · auto-watch on',
          trailing: _pickingCbz
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.chevron_right),
          onTap: _pickingCbz ? null : _pickCbzFolder,
        ),
        if (_cbzFolder != null) ...[
          SettingsRow(
            icon: Icons.refresh,
            title: 'Rescan local manga',
            subtitle: 'Add new CBZ chapters from the folder',
            onTap: _rescanCbzFolder,
          ),
          SettingsRow(
            icon: Icons.link_off,
            title: 'Clear local manga folder',
            subtitle: 'Stop scanning (library entries stay)',
            onTap: _clearCbzFolder,
          ),
        ],
      ],
    );
  }

  Future<void> _pickCbzFolder() async {
    setState(() => _pickingCbz = true);
    try {
      if (!await _ensureSharedStorageAccess()) return;
      final picked = await FilePicker.getDirectoryPath(
        dialogTitle: 'Choose local manga folder',
      );
      if (picked == null || !mounted) return;
      if (AndroidStorageAccess.needsAllFilesAccess(picked) &&
          !await AndroidStorageAccess.hasAllFilesAccess()) {
        if (mounted) {
          StashToast.show(
            context,
            message:
                'Android blocked this folder. Grant All files access, then try again.',
            icon: Icons.error_outline,
          );
        }
        return;
      }
      await LocalCbzPrefs.setFolderPath(picked);
      final result = await LocalCbzScanner(
        ref.read(repositoriesProvider),
      ).scanFolder(picked);
      if (!mounted) return;
      setState(() => _cbzFolder = picked);
      StashToast.show(
        context,
        message: result.ok
            ? (result.seriesUpserted == 0
                ? 'Folder set — no CBZ series found'
                : 'Folder set — ${result.seriesUpserted} series')
            : (result.error ?? 'Scan failed'),
        icon: result.ok ? Icons.check_circle_outline : Icons.error_outline,
      );
    } catch (e) {
      if (mounted) {
        StashToast.show(
          context,
          message: _folderError(e),
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) setState(() => _pickingCbz = false);
    }
  }

  Future<void> _rescanCbzFolder() async {
    final path = _cbzFolder;
    if (path == null) return;
    try {
      final result = await LocalCbzScanner(
        ref.read(repositoriesProvider),
      ).scanFolder(path);
      if (!mounted) return;
      StashToast.show(
        context,
        message: result.ok
            ? (result.chaptersAdded == 0
                ? 'No new chapters'
                : 'Added ${result.chaptersAdded} chapters')
            : (result.error ?? 'Scan failed'),
        icon: result.ok ? Icons.check_circle_outline : Icons.error_outline,
      );
    } catch (e) {
      if (mounted) {
        StashToast.show(
          context,
          message: '$e',
          icon: Icons.error_outline,
        );
      }
    }
  }

  Future<void> _clearCbzFolder() async {
    await LocalCbzPrefs.setFolderPath(null);
    if (mounted) setState(() => _cbzFolder = null);
  }

  Future<void> _pickFolder() async {
    setState(() => _picking = true);
    try {
      if (!await _ensureSharedStorageAccess()) return;
      final picked = await FilePicker.getDirectoryPath(
        dialogTitle: 'Choose Koma data folder',
      );
      if (picked == null || !mounted) return;
      if (AndroidStorageAccess.needsAllFilesAccess(picked) &&
          !await AndroidStorageAccess.hasAllFilesAccess()) {
        if (mounted) {
          StashToast.show(
            context,
            message:
                'Android blocked this folder. Grant All files access, then try again.',
            icon: Icons.error_outline,
          );
        }
        return;
      }
      await _relocateTo(picked);
    } catch (e) {
      if (mounted) {
        StashToast.show(
          context,
          message: _folderError(e),
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<bool> _ensureSharedStorageAccess() async {
    if (!AndroidStorageAccess.needsAllFilesAccess('/storage/emulated/0')) {
      return true;
    }
    if (await AndroidStorageAccess.hasAllFilesAccess()) return true;
    if (!mounted) return false;
    final go = await StashDialog.show<bool>(
      context,
      title: 'All files access',
      content:
          'Android does not let apps write the library database into a '
          'shared folder (for example /storage/emulated/0/koma) unless you '
          'grant All files access. This is a system restriction, not a '
          'Koma bug.\n\n'
          'Open the next screen, enable access for Koma, then come back '
          'and choose the folder again.',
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
          child: Text(
            'Grant access',
            style: TextStyle(color: context.colors.accent),
          ),
        ),
      ],
    );
    if (go != true) return false;
    await AndroidStorageAccess.requestAllFilesAccess();
    return false;
  }

  String _folderError(Object e) {
    final text = e.toString();
    if (text.contains('Operation not permitted') ||
        text.contains('PathAccessException') ||
        text.contains('errno = 1')) {
      return 'Android blocked writing to that folder. Grant All files '
          'access in system settings, then try again.';
    }
    return 'Could not set folder: $e';
  }

  Future<void> _clearFolder() async {
    try {
      await _relocateTo(null);
    } catch (e) {
      if (mounted) {
        StashToast.show(
          context,
          message: 'Could not restore default folder: $e',
          icon: Icons.error_outline,
        );
      }
    }
  }

  Future<void> _relocateTo(String? path) async {
    if (!mounted) return;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => const AlertDialog(
        title: Text('Moving data'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text(
              'Koma is moving your library to the new folder. '
              'Keep the app open until this finishes.',
            ),
          ],
        ),
      ),
    );
    try {
      try {
        await ref.read(downloadManagerProvider.notifier).manager.pauseDownloads();
      } catch (_) {}
      try {
        await ref.read(isarProvider).close();
      } catch (_) {}
      final moved = await AppStorage.migrateAndSetRoot(path);
      if (moved != null) {
        try {
          final isar = await openIsar();
          try {
            await StoragePathRewrite.afterMigrate(
              isar: isar,
              oldDocuments: moved.oldDocuments,
              oldSupport: moved.oldSupport,
              newDocuments: moved.newDocuments,
              newSupport: moved.newSupport,
            );
          } finally {
            await isar.close();
          }
        } catch (_) {}
      }
    } finally {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
    }
    if (!mounted) return;
    setState(() {});
    await _promptRestart();
  }

  Future<void> _promptRestart() async {
    if (!mounted) return;
    await StashDialog.show<void>(
      context,
      title: 'Restart required',
      content:
          'Your files are in the new folder. Close and reopen Koma so it '
          'can open the library from there.',
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(
            'OK',
            style: TextStyle(color: context.colors.accent),
          ),
        ),
      ],
    );
  }
}

// ─── Data ────────────────────────────────────────────────────────────────
class _DataSection extends ConsumerStatefulWidget {
  const _DataSection();

  @override
  ConsumerState<_DataSection> createState() => _DataSectionState();
}

class _DataSectionState extends ConsumerState<_DataSection> {
  bool _importing = false;
  bool _exporting = false;
  bool _exportingList = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SettingsSection(
      title: 'Backup & restore',
      padding: const EdgeInsets.symmetric(horizontal: 16),
      footer:
          'Koma backups are JSON: library, progress, snippets, themes, settings, repos, and installed sources. JS/Dart sources restore in place; Mihon APKs are reinstalled from the same repo when possible. Chapter image downloads and ebook files are not inside the file.',
      children: [
        SettingsRow(
          icon: Icons.file_upload_outlined,
          title: 'Export',
          subtitle: 'Library, settings, sources, and progress as JSON',
          trailing: _exporting
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : _TintedActionChip(
                  label: 'Export',
                  icon: Icons.download_outlined,
                  color: c.accent,
                ),
          onTap: _exporting ? null : _export,
        ),
        SettingsRow(
          icon: Icons.list_alt_outlined,
          title: 'Export manga list',
          subtitle: 'CSV of titles, progress, genres, and sources',
          trailing: _exportingList
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : _TintedActionChip(
                  label: 'CSV',
                  icon: Icons.ios_share_outlined,
                  color: c.accent,
                ),
          onTap: _exportingList ? null : _exportMangaList,
        ),
        SettingsRow(
          icon: Icons.file_download_outlined,
          title: 'Import',
          subtitle: 'Koma JSON, Mihon .tachibk/.tachibak, or Mangayomi .backup',
          trailing: _importing
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : _TintedActionChip(
                  label: 'Import',
                  icon: Icons.upload_outlined,
                  color: c.accent,
                ),
          onTap: _importing ? null : _import,
        ),
      ],
    );
  }

  Future<void> _exportMangaList() async {
    setState(() => _exportingList = true);
    try {
      final repos = ref.read(repositoriesProvider);
      final svc = ExportService(repos);
      final csv = await svc.exportMangaListCsv();
      final stamp = DateTime.now()
          .toIso8601String()
          .replaceAll(':', '-')
          .split('.')
          .first;
      final fileName = 'koma_manga_list_$stamp.csv';
      final dir = Directory('${(await AppStorage.documents()).path}/exports');
      if (!await dir.exists()) await dir.create(recursive: true);
      final file = File('${dir.path}/$fileName');
      await file.writeAsString(csv);
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path, mimeType: 'text/csv')],
          subject: 'Koma manga list',
        ),
      );
      if (mounted) {
        StashToast.show(
          context,
          message: 'Manga list ready to share',
          icon: Icons.check,
        );
      }
    } catch (e) {
      if (mounted) {
        StashToast.show(
          context,
          message: 'List export failed: $e',
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) setState(() => _exportingList = false);
    }
  }

  Future<void> _export() async {
    setState(() => _exporting = true);
    try {
      final repos = ref.read(repositoriesProvider);
      final svc = ExportService(repos);
      final jsonStr = await svc.exportToJson();
      final stamp = DateTime.now()
          .toIso8601String()
          .replaceAll(':', '-')
          .split('.')
          .first;
      final fileName = 'koma_$stamp.json';
      if (AppStorage.usesCustomRoot) {
        final dir = Directory('${(await AppStorage.documents()).path}/exports');
        if (!await dir.exists()) await dir.create(recursive: true);
        await File('${dir.path}/$fileName').writeAsString(jsonStr);
        if (mounted) {
          StashToast.show(
            context,
            message: 'Backup saved to exports/$fileName',
            icon: Icons.check,
          );
        }
      } else {
        final saved = await FilePicker.saveFile(
          dialogTitle: 'Save Koma backup',
          fileName: fileName,
          type: FileType.custom,
          allowedExtensions: const ['json'],
          bytes: Uint8List.fromList(utf8.encode(jsonStr)),
        );
        if (mounted && saved != null) {
          StashToast.show(
            context,
            message: 'Backup saved',
            icon: Icons.check,
          );
        }
      }
    } catch (e) {
      if (mounted) {
        StashToast.show(
          context,
          message: 'Export failed: $e',
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _import() async {
    setState(() => _importing = true);
    try {
      final repos = ref.read(repositoriesProvider);
      final svc = ExportService(
        repos,
        extensionManager: ref.read(extensionManagerProvider),
      );
      final result = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['json', 'tachibk', 'tachibak', 'backup'],
      );
      if (result == null || result.files.isEmpty) {
        if (mounted) setState(() => _importing = false);
        return;
      }
      final file = result.files.single;
      final bytes = file.bytes ??
          (file.path != null ? File(file.path!).readAsBytesSync() : null);
      if (bytes == null) {
        throw const FormatException('Could not read backup file');
      }
      final imported = await svc.importBytes(bytes, filename: file.name);
      if (mounted) {
        await SecurityPrefs.load();
        try {
          await ref.read(themeProvider.notifier).init();
        } catch (_) {}
        try {
          await ref.read(userProfileProvider.notifier).load();
        } catch (_) {}
        ref.read(libraryProvider.notifier).loadBooks();
        StashToast.show(
          context,
          message: imported.toString(),
          icon: Icons.check,
        );
      }
    } catch (e) {
      if (mounted) {
        StashToast.show(
          context,
          message: 'Import failed: $e',
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }
}

// ─── Anna's Archive API keys ───────────────────────────────────────────
class _AnnasArchiveKeysSection extends StatefulWidget {
  const _AnnasArchiveKeysSection();

  @override
  State<_AnnasArchiveKeysSection> createState() =>
      _AnnasArchiveKeysSectionState();
}

class _AnnasArchiveKeysSectionState extends State<_AnnasArchiveKeysSection> {
  late final TextEditingController _rapidApiCtrl;
  late final TextEditingController _secretKeyCtrl;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _rapidApiCtrl = TextEditingController();
    _secretKeyCtrl = TextEditingController();
    SharedPreferences.getInstance().then((prefs) {
      if (!mounted) return;
      _rapidApiCtrl.text = prefs.getString(kAnnasArchiveRapidApiKeyPref) ?? '';
      _secretKeyCtrl.text = prefs.getString(kAnnasArchiveSecretKeyPref) ?? '';
      setState(() => _loaded = true);
    });
  }

  @override
  void dispose() {
    _rapidApiCtrl.dispose();
    _secretKeyCtrl.dispose();
    super.dispose();
  }

  Future<void> _savePref(String key, String value) async {
    final prefs = await SharedPreferences.getInstance();
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await prefs.remove(key);
    } else {
      await prefs.setString(key, trimmed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SettingsSection(
      title: "Anna's Archive",
      padding: const EdgeInsets.symmetric(horizontal: 16),
      footer:
          "Optional RapidAPI key enables hosted search and mirror lookup (100 free requests/month). "
          "Without it, Discover uses on-device HTML search via annas_archive_api. "
          "An Anna's Archive membership secret key unlocks fast downloads; Libgen, Z-Library, and IPFS mirrors work without it.",
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: TextField(
            controller: _rapidApiCtrl,
            enabled: _loaded,
            obscureText: true,
            decoration: InputDecoration(
              labelText: 'RapidAPI key (optional)',
              labelStyle: TextStyle(color: c.textSecondary),
              border: const OutlineInputBorder(),
              isDense: true,
            ),
            onChanged: (v) => _savePref(kAnnasArchiveRapidApiKeyPref, v),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: TextField(
            controller: _secretKeyCtrl,
            enabled: _loaded,
            obscureText: true,
            decoration: InputDecoration(
              labelText: "Anna's Archive secret key (optional)",
              labelStyle: TextStyle(color: c.textSecondary),
              border: const OutlineInputBorder(),
              isDense: true,
            ),
            onChanged: (v) => _savePref(kAnnasArchiveSecretKeyPref, v),
          ),
        ),
      ],
    );
  }
}

// ─── WeLib human check ─────────────────────────────────────────────────
class _WelibSection extends StatelessWidget {
  const _WelibSection();

  @override
  Widget build(BuildContext context) {
    return SettingsSection(
      title: 'WeLib',
      padding: const EdgeInsets.symmetric(horizontal: 16),
      footer:
          'WeLib asks for a one-time human check before search and downloads. '
          'Open WeLib below, complete the check, then search again. '
          'The app keeps the verified session cookies.',
      children: [
        SettingsRow(
          icon: Icons.verified_user_outlined,
          title: 'Verify WeLib',
          subtitle: 'Open WeLib in WebView and complete the check',
          onTap: () async {
            try {
              await SourceWebViewBridge.open(
                url: '$kWelibDefaultBaseUrl/search?q=books',
                sourceId: '',
                title: 'Verify WeLib',
              );
            } catch (e) {
              if (!context.mounted) return;
              StashToast.show(
                context,
                message: 'WebView failed: $e',
                icon: Icons.error_outline,
              );
            }
          },
        ),
      ],
    );
  }
}

// ─── Sources ─────────────────────────────────────────────────────────
class _SourcesSection extends ConsumerStatefulWidget {
  const _SourcesSection();
  @override
  ConsumerState<_SourcesSection> createState() => _SourcesSectionState();
}

class _SourcesSectionState extends ConsumerState<_SourcesSection> {
  List<Source> _sources = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    try {
      final repos = ref.read(repositoriesProvider);
      final sources = await repos.stats.getSources();
      if (!mounted) return;
      setState(() {
        _sources = List<Source>.from(sources);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return SettingsSection(
        title: 'Ebook sources',
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          SettingsRow(
            icon: Icons.cloud_outlined,
            title: 'Loading sources…',
            trailing: SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: context.colors.accent,
              ),
            ),
          ),
        ],
      );
    }
    if (_error != null) {
      return SettingsSection(
        title: 'Ebook sources',
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              'Failed to load sources: $_error',
              style: TextStyle(color: context.colors.accentMuted),
            ),
          ),
        ],
      );
    }
    return SettingsSection(
      title: 'Ebook sources',
      padding: const EdgeInsets.symmetric(horizontal: 16),
      footer:
          'Discover searches all enabled sources. You can add multiple entries with the same tag (e.g. several LibGen mirrors, WeLib or Anna\'s Archive rows with different language filters).',
      children: [
        ..._sources.map(
          (s) => _SourceRow(
            source: s,
            onToggle: (v) => _toggle(s.id, v),
            onDelete: () => _delete(s.id),
            onEdit: () => _edit(s),
          ),
        ),
        SettingsRow(icon: Icons.add, title: 'Add source', onTap: _add),
      ],
    );
  }

  Future<void> _toggle(int id, bool enabled) async {
    final repos = ref.read(repositoriesProvider);
    final idx = _sources.indexWhere((s) => s.id == id);
    if (idx < 0) return;
    _sources[idx] = _sources[idx].copyWith(enabled: enabled);
    await repos.stats.updateSource(_sources[idx]);
    setState(() {});
  }

  Future<void> _delete(int id) async {
    final repos = ref.read(repositoriesProvider);
    await repos.stats.deleteSource(id);
    setState(() {
      _sources = _sources.where((s) => s.id != id).toList(growable: true);
    });
  }

  Future<void> _add() async {
    final result = await _sourceDialog(context, null);
    if (result == null) return;
    final repos = ref.read(repositoriesProvider);
    final id = await repos.stats.insertSource(result);
    setState(() {
      _sources = [..._sources, result.copyWith(id: id)];
    });
  }

  Future<void> _edit(Source source) async {
    final result = await _sourceDialog(context, source);
    if (result == null) return;
    final repos = ref.read(repositoriesProvider);
    await repos.stats.updateSource(result);
    final idx = _sources.indexWhere((s) => s.id == result.id);
    if (idx >= 0) _sources[idx] = result;
    setState(() {});
  }
}

Future<Source?> _sourceDialog(BuildContext context, Source? existing) async {
  final nameCtrl = TextEditingController(text: existing?.name ?? '');
  final urlCtrl = TextEditingController(text: existing?.baseUrl ?? '');
  final langCtrl = TextEditingController(text: existing?.language ?? '');
  final extCtrl = TextEditingController(
    text: existing?.fileExtensions.join(', ') ?? 'epub',
  );
  var tag = existing?.tag ?? 'libgen';
  final c = context.colors;

  try {
    return await StashDialog.show<Source>(
    context,
    title: existing == null ? 'Add source' : 'Edit source',
    contentWidget: StatefulBuilder(
      builder: (ctx, setDlgState) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Tag',
            style: TextStyle(color: c.textTertiary, fontSize: 12),
          ),
          const SizedBox(height: 4),
          DropdownButton<String>(
            value: tag,
            isExpanded: true,
            underline: const SizedBox(),
            items: const [
              DropdownMenuItem(
                value: 'libgen',
                child: Text('Library Genesis'),
              ),
              DropdownMenuItem(
                value: 'annas-archive',
                child: Text("Anna's Archive"),
              ),
              DropdownMenuItem(
                value: 'welib',
                child: Text('WeLib'),
              ),
            ],
            onChanged: (v) {
              if (v != null) setDlgState(() => tag = v);
            },
          ),
          const SizedBox(height: 12),
          TextField(
            controller: nameCtrl,
            decoration: const InputDecoration(hintText: 'Name'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: urlCtrl,
            decoration: InputDecoration(
              hintText: switch (tag) {
                'annas-archive' => 'Base URL (e.g. https://annas-archive.gl)',
                'welib' => 'Base URL (e.g. https://welib.gl)',
                _ => 'Base URL (e.g. https://libgen.li/index.php)',
              },
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: langCtrl,
            decoration: const InputDecoration(
              hintText: 'Language filter (e.g. English, French)',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: extCtrl,
            decoration: const InputDecoration(
              hintText: 'File types (comma-separated, e.g. epub, pdf, mobi)',
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: Text('Cancel', style: TextStyle(color: c.textTertiary)),
      ),
      TextButton(
        onPressed: () {
          if (nameCtrl.text.trim().isEmpty || urlCtrl.text.trim().isEmpty) {
            return;
          }
          final exts = extCtrl.text
              .split(',')
              .map((e) => e.trim().toLowerCase().replaceAll('.', ''))
              .where((e) => e.isNotEmpty)
              .toList();
          Navigator.of(context).pop(
            Source(
              id: existing?.id ?? 0,
              name: nameCtrl.text.trim(),
              tag: tag,
              baseUrl: urlCtrl.text.trim(),
              enabled: existing?.enabled ?? true,
              language: langCtrl.text.trim().isEmpty
                  ? null
                  : langCtrl.text.trim(),
              fileExtensions: exts,
            ),
          );
        },
        child: Text('Save', style: TextStyle(color: c.accent)),
      ),
    ],
  );
  } finally {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      nameCtrl.dispose();
      urlCtrl.dispose();
      langCtrl.dispose();
      extCtrl.dispose();
    });
  }
}

class _SourceRow extends StatelessWidget {
  final Source source;
  final ValueChanged<bool> onToggle;
  final VoidCallback onDelete;
  final VoidCallback onEdit;
  const _SourceRow({
    required this.source,
    required this.onToggle,
    required this.onDelete,
    required this.onEdit,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: c.accent.withValues(alpha: 0.13),
              borderRadius: AppSpacing.brMd,
            ),
            child: Icon(Icons.language, size: 18, color: c.accent),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: GestureDetector(
              onTap: onEdit,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    source.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: c.textPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    source.baseUrl,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.textTertiary, fontSize: 11),
                  ),
                  if (source.tag.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: c.accent.withValues(alpha: 0.13),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        source.tag.toUpperCase(),
                        style: TextStyle(
                          color: c.accent,
                          fontSize: 9,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          Switch(value: source.enabled, onChanged: onToggle),
          IconButton(
            icon: Icon(Icons.delete_outline, size: 18, color: c.textTertiary),
            onPressed: onDelete,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
          ),
        ],
      ),
    );
  }
}

// ─── Plugins ───────────────────────────────────────────────────────────
class _PluginsSection extends ConsumerWidget {
  const _PluginsSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final updateCount = ref.watch(extensionUpdateCountProvider);
    return SettingsSection(
      title: 'Plugins',
      padding: const EdgeInsets.symmetric(horizontal: 16),
      footer:
          'Plugins extend Koma with new sources via Keiyoushi/Mihon extension APKs. Add a repo, fetch its index, and install the ones you want.',
      children: [
        SettingsRow(
          icon: Icons.extension_outlined,
          title: 'Manage plugins',
          subtitle: updateCount > 0
              ? 'Browse, install, and remove extensions · $updateCount update${updateCount == 1 ? '' : 's'} available'
              : 'Browse, install, and remove extensions',
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (updateCount > 0)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: c.accent,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '$updateCount',
                    style: TextStyle(
                      color: c.bg,
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              const SizedBox(width: 4),
              const Icon(Icons.chevron_right, size: 18),
            ],
          ),
          onTap: () {
            context.pushNamed(Routes.extensions);
          },
        ),
        SettingsRow(
          icon: Icons.code,
          title: 'Plugin SDK',
          subtitle: 'Write sources for any site — starters & samples',
          trailing: const Icon(Icons.chevron_right, size: 18),
          onTap: () => context.pushNamed(Routes.pluginSdk),
        ),
        _PrefSwitchRow(
          key: const Key('notify_extension_updates'),
          icon: Icons.notifications_outlined,
          title: 'Notify on plugin updates',
          subtitle:
              'Send a system notification when updates are found on launch',
          prefKey: 'notify_extension_updates',
          defaultValue: true,
        ),
        _PrefSwitchRow(
          key: const Key('extension_auto_update_enabled'),
          icon: Icons.system_update_alt_outlined,
          title: 'Auto-install plugin updates',
          subtitle:
              'Download and reload newer extension APKs on launch when available',
          prefKey: 'extension_auto_update_enabled',
          defaultValue: false,
        ),
        SettingsRow(
          icon: Icons.security_outlined,
          iconColor: const Color(0xFFEF4444),
          title: 'Revoke all trusted extensions',
          subtitle:
              'Clear user-trusted sideloads. Repo-signed packages stay trusted.',
          destructive: true,
          onTap: () => _revokeTrustedExtensions(context, ref),
        ),
      ],
    );
  }

  Future<void> _revokeTrustedExtensions(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final c = context.colors;
    final ok = await StashDialog.show<bool>(
      context,
      title: 'Revoke trusted extensions?',
      content:
          'Clears fingerprints you explicitly trusted for sideloaded APKs. '
          'Extensions signed by a known repository stay trusted automatically '
          '(same as Mihon) — revoke will not demote those.',
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text('Cancel', style: TextStyle(color: c.textSecondary)),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text('Revoke', style: TextStyle(color: c.accent)),
        ),
      ],
    );
    if (ok != true || !context.mounted) return;
    final mgr = ref.read(extensionManagerProvider);
    final changed = await mgr.revokeAllTrusted();
    // Extensions hub keeps a session cache — refresh so Untrusted/Loaded update.
    await ref.read(extensionsCatalogProvider.notifier).refreshInstalled();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          changed > 0
              ? 'Revoked trust · $changed source${changed == 1 ? '' : 's'} demoted'
              : 'No user-trusted sideloads to revoke '
                  '(repo-signed extensions stay trusted)',
        ),
      ),
    );
  }
}

// ─── HTTP / network (extension requests) ────────────────────────────────
class _HttpNetworkSection extends StatefulWidget {
  const _HttpNetworkSection();

  @override
  State<_HttpNetworkSection> createState() => _HttpNetworkSectionState();
}

class _HttpNetworkSectionState extends State<_HttpNetworkSection> {
  bool _loading = true;
  bool _dohEnabled = false;
  late final TextEditingController _dohCtrl;
  late final TextEditingController _cfCtrl;

  @override
  void initState() {
    super.initState();
    _dohCtrl = TextEditingController();
    _cfCtrl = TextEditingController();
    _load();
  }

  Future<void> _load() async {
    final dohOn = await HttpPrefs.dohEnabled();
    final dohUrl = await HttpPrefs.dohUrl();
    final cfUrl = await HttpPrefs.cfProxyUrl();
    if (!mounted) return;
    setState(() {
      _dohEnabled = dohOn;
      _dohCtrl.text = dohUrl;
      _cfCtrl.text = cfUrl;
      _loading = false;
    });
  }

  Future<void> _applyNetworkPrefs() async {
    await HttpPrefs.setDohEnabled(_dohEnabled);
    await HttpPrefs.setDohUrl(_dohCtrl.text);
    await HttpPrefs.setCfProxyUrl(_cfCtrl.text);
    await MClient.refreshTransport();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Network settings saved')),
    );
  }

  @override
  void dispose() {
    _dohCtrl.dispose();
    _cfCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (_loading) {
      return const SizedBox(
        height: 48,
        child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }
    return SettingsSection(
      title: 'HTTP',
      padding: const EdgeInsets.symmetric(horizontal: 16),
      footer:
          'DoH resolves hostnames via DNS-over-HTTPS. CF proxy URL is tried before the in-app WebView solver (FlareSolverr / Byparr: http://host:8191). Per-source User-Agent overrides apply to all extension HTTP.',
      children: [
        SettingsRow(
          icon: Icons.dns_outlined,
          title: 'DNS-over-HTTPS',
          subtitle: 'Resolve hostnames via DoH instead of system DNS',
          trailing: Switch.adaptive(
            value: _dohEnabled,
            onChanged: (v) => setState(() => _dohEnabled = v),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: TextField(
            controller: _dohCtrl,
            enabled: _dohEnabled,
            style: TextStyle(color: c.textPrimary, fontSize: 14),
            decoration: InputDecoration(
              labelText: 'DoH endpoint',
              hintText: HttpPrefs.defaultDohUrl,
              labelStyle: TextStyle(color: c.textSecondary),
              hintStyle: TextStyle(color: c.textTertiary),
              enabledBorder: OutlineInputBorder(
                borderSide: BorderSide(color: c.border),
              ),
              focusedBorder: OutlineInputBorder(
                borderSide: BorderSide(color: c.accent),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: TextField(
            controller: _cfCtrl,
            style: TextStyle(color: c.textPrimary, fontSize: 14),
            decoration: InputDecoration(
              labelText: 'Cloudflare proxy base URL',
              hintText: 'http://127.0.0.1:8191',
              labelStyle: TextStyle(color: c.textSecondary),
              hintStyle: TextStyle(color: c.textTertiary),
              enabledBorder: OutlineInputBorder(
                borderSide: BorderSide(color: c.border),
              ),
              focusedBorder: OutlineInputBorder(
                borderSide: BorderSide(color: c.accent),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _applyNetworkPrefs,
              child: const Text('Save network settings'),
            ),
          ),
        ),
      ],
    );
  }
}

// ─── Profile ────────────────────────────────────────────────────────────
class _ProfileSection extends ConsumerStatefulWidget {
  const _ProfileSection();

  @override
  ConsumerState<_ProfileSection> createState() => _ProfileSectionState();
}

class _ProfileSectionState extends ConsumerState<_ProfileSection> {
  static const _genrePreviewLimit = 5;

  late final TextEditingController _nameCtrl;
  bool _pickingAvatar = false;
  bool _genresExpanded = false;
  bool _savingName = false;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(
      text: ref.read(userProfileProvider).displayName,
    );
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickAvatar() async {
    if (_pickingAvatar) return;
    setState(() => _pickingAvatar = true);
    try {
      try {
        await FilePicker.clearTemporaryFiles();
      } catch (_) {}
      final result = await FilePicker.pickFiles(
        type: FileType.image,
        allowMultiple: false,
        withData: false,
      );
      final path = result?.files.isNotEmpty == true
          ? result!.files.first.path
          : null;
      if (path == null || path.isEmpty) return;
      await ref.read(userProfileProvider.notifier).setAvatarFromFile(path);
    } on PlatformException catch (e) {
      if (e.code == 'already_active') return;
      rethrow;
    } finally {
      if (mounted) setState(() => _pickingAvatar = false);
    }
  }

  Future<void> _saveName() async {
    setState(() => _savingName = true);
    await ref.read(userProfileProvider.notifier).setDisplayName(_nameCtrl.text);
    if (mounted) setState(() => _savingName = false);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final profile = ref.watch(userProfileProvider);
    final letter = profile.displayName.trim().isEmpty
        ? '?'
        : profile.displayName.trim()[0].toUpperCase();
    final nameLabel = profile.displayName.trim().isEmpty
        ? 'Add your name'
        : profile.displayName.trim();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
          // ── Identity hero ──────────────────────────────────────────
          Center(
            child: Column(
              children: [
                GestureDetector(
                  onTap: _pickAvatar,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Container(
                        width: 104,
                        height: 104,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: c.iconWell,
                          border: Border.all(
                            color: c.accent.withValues(alpha: 0.35),
                            width: 2.5,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: c.accent.withValues(alpha: 0.12),
                              blurRadius: 24,
                              offset: const Offset(0, 8),
                            ),
                          ],
                          image: profile.hasAvatar
                              ? DecorationImage(
                                  image: FileImage(File(profile.avatarPath!)),
                                  fit: BoxFit.cover,
                                )
                              : null,
                        ),
                        child: profile.hasAvatar
                            ? null
                            : Text(
                                letter,
                                style: TextStyle(
                                  color: c.accent,
                                  fontSize: 40,
                                  fontWeight: FontWeight.w700,
                                  height: 1,
                                ),
                              ),
                      ),
                      Positioned(
                        right: 2,
                        bottom: 2,
                        child: Container(
                          width: 32,
                          height: 32,
                          decoration: BoxDecoration(
                            color: c.accent,
                            shape: BoxShape.circle,
                            border: Border.all(color: c.bg, width: 2),
                          ),
                          child: _pickingAvatar
                              ? const Padding(
                                  padding: EdgeInsets.all(7),
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(
                                  Icons.photo_camera_rounded,
                                  size: 16,
                                  color: Colors.white,
                                ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 18),
                Text(
                  profile.greeting(),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: c.textTertiary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.2,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  nameLabel,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 26,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.5,
                    height: 1.2,
                  ),
                ),
                if (profile.hasAvatar) ...[
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: () =>
                        ref.read(userProfileProvider.notifier).clearAvatar(),
                    child: Text(
                      'Remove photo',
                      style: TextStyle(
                        color: c.textSecondary,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 28),

          // ── Name card ──────────────────────────────────────────────
          _ProfileCard(
            label: 'Display name',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _nameCtrl,
                  textCapitalization: TextCapitalization.words,
                  textInputAction: TextInputAction.done,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w500,
                  ),
                  decoration: InputDecoration(
                    hintText: 'What should we call you?',
                    hintStyle: TextStyle(color: c.textTertiary),
                    filled: true,
                    fillColor: c.bg,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 14,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide.none,
                    ),
                  ),
                  onSubmitted: (_) => _saveName(),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  height: 44,
                  child: FilledButton(
                    onPressed: _savingName ? null : _saveName,
                    style: FilledButton.styleFrom(
                      backgroundColor: c.accent,
                      foregroundColor: c.onAccent,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    child: _savingName
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text(
                            'Save name',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // ── Genres card ────────────────────────────────────────────
          _ProfileCard(
            label: 'Your tastes',
            trailing: TextButton(
              onPressed: () => _showAddGenresSheet(context, profile),
              style: TextButton.styleFrom(
                foregroundColor: c.accent,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                profile.preferredGenres.isEmpty ? 'Add' : 'Edit',
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                ),
              ),
            ),
            child: _PreferredGenresBlock(
              selected: profile.preferredGenres,
              expanded: _genresExpanded,
              previewLimit: _genrePreviewLimit,
              onExpandToggle: () =>
                  setState(() => _genresExpanded = !_genresExpanded),
              onRemove: (label) {
                final next = profile.preferredGenres
                    .where((g) => g != label)
                    .toList();
                ref
                    .read(userProfileProvider.notifier)
                    .setPreferredGenres(next);
              },
              onAddMore: () => _showAddGenresSheet(context, profile),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'We’ll remember these for later. Suggestions aren’t available yet.',
            style: TextStyle(
              color: c.textTertiary,
              fontSize: 12,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 28),
          Center(
            child: TextButton(
              onPressed: () async {
                await ref.read(userProfileProvider.notifier).resetOnboarding();
                if (context.mounted) {
                  context.goNamed(Routes.onboarding);
                }
              },
              child: Text(
                'Replay onboarding',
                style: TextStyle(
                  color: c.textSecondary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        const LibraryStatsPanel(),
        const SizedBox(height: 24),
      ],
    );
  }

  Future<void> _showAddGenresSheet(
    BuildContext context,
    UserProfile profile,
  ) async {
    final selected = profile.preferredGenres.toSet();
    await StashSheet.show<void>(
      context,
      title: 'Add genres',
      subtitle: 'Pick tastes to remember for later.',
      initialChildSize: 0.72,
      maxChildSize: 0.95,
      child: _AddGenresSheetBody(
        initialSelected: selected,
        onChanged: (next) {
          ref.read(userProfileProvider.notifier).setPreferredGenres(next);
        },
      ),
    );
  }
}

class _ProfileCard extends StatelessWidget {
  const _ProfileCard({
    required this.label,
    required this.child,
    this.trailing,
  });

  final String label;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.border, width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label.toUpperCase(),
                  style: TextStyle(
                    color: c.textTertiary,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.7,
                  ),
                ),
              ),
              if (trailing != null) trailing!,
            ],
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }
}

/// Selected genres only — collapse past [previewLimit], plus Add genres.
class _PreferredGenresBlock extends StatelessWidget {
  const _PreferredGenresBlock({
    required this.selected,
    required this.expanded,
    required this.previewLimit,
    required this.onExpandToggle,
    required this.onRemove,
    required this.onAddMore,
  });

  final List<String> selected;
  final bool expanded;
  final int previewLimit;
  final VoidCallback onExpandToggle;
  final ValueChanged<String> onRemove;
  final VoidCallback onAddMore;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final overflow = selected.length > previewLimit;
    final visible = (!overflow || expanded)
        ? selected
        : selected.take(previewLimit).toList();
    final hiddenCount = selected.length - previewLimit;

    if (selected.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'No genres yet.',
            style: TextStyle(color: c.textSecondary, fontSize: 14),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: onAddMore,
            icon: const Icon(Icons.add_rounded, size: 18),
            label: const Text('Add genres'),
            style: OutlinedButton.styleFrom(
              foregroundColor: c.textPrimary,
              side: BorderSide(color: c.borderStrong),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              padding: const EdgeInsets.symmetric(vertical: 12),
            ),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final label in visible)
              InputChip(
                label: Text(
                  '${OnboardingGenres.emojiFor(label) ?? '📚'} $label',
                ),
                onDeleted: () => onRemove(label),
                deleteIconColor: c.textSecondary,
                backgroundColor: c.bg,
                side: BorderSide(color: c.border),
              ),
          ],
        ),
        if (overflow)
          TextButton(
            onPressed: onExpandToggle,
            style: TextButton.styleFrom(
              foregroundColor: c.accent,
              padding: EdgeInsets.zero,
              minimumSize: const Size(0, 36),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(
              expanded ? 'Show less' : 'View all ($hiddenCount more)',
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
            ),
          ),
        const SizedBox(height: 8),
        TextButton.icon(
          onPressed: onAddMore,
          icon: Icon(Icons.add_rounded, size: 18, color: c.accent),
          label: Text(
            'Add more',
            style: TextStyle(
              color: c.accent,
              fontWeight: FontWeight.w600,
              fontSize: 13,
            ),
          ),
          style: TextButton.styleFrom(
            padding: EdgeInsets.zero,
            minimumSize: const Size(0, 36),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
        ),
      ],
    );
  }
}

class _AddGenresSheetBody extends StatefulWidget {
  const _AddGenresSheetBody({
    required this.initialSelected,
    required this.onChanged,
  });

  final Set<String> initialSelected;
  final ValueChanged<List<String>> onChanged;

  @override
  State<_AddGenresSheetBody> createState() => _AddGenresSheetBodyState();
}

class _AddGenresSheetBodyState extends State<_AddGenresSheetBody> {
  late final Set<String> _selected;

  @override
  void initState() {
    super.initState();
    _selected = {...widget.initialSelected};
  }

  void _toggle(String label) {
    setState(() {
      if (!_selected.add(label)) _selected.remove(label);
    });
    final ordered = [
      for (final opt in OnboardingGenres.options)
        if (_selected.contains(opt.label)) opt.label,
      for (final g in _selected)
        if (!OnboardingGenres.options.any((o) => o.label == g)) g,
    ];
    widget.onChanged(ordered);
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final opt in OnboardingGenres.options)
            FilterChip(
              label: Text('${opt.emoji} ${opt.label}'),
              selected: _selected.contains(opt.label),
              onSelected: (_) => _toggle(opt.label),
            ),
        ],
      ),
    );
  }
}

// ─── About ──────────────────────────────────────────────────────────────
class _AboutSection extends ConsumerWidget {
  const _AboutSection();

  static const _muted = Color(0xFF8888A0);
  static const _pad = EdgeInsets.symmetric(horizontal: 16);

  Future<void> _checkForAppUpdate(BuildContext context) async {
    StashToast.show(
      context,
      message: 'Checking for updates…',
      icon: Icons.system_update_alt_outlined,
    );
    try {
      final notifier = ProviderScope.containerOf(context)
          .read(appUpdateProvider.notifier);
      final update = ProviderScope.containerOf(context).read(appUpdateProvider);
      if (update.stage == AppUpdateStage.downloading &&
          update.release != null) {
        await NewUpdateSheet.show(context, update.release!);
        return;
      }
      final result = await notifier.checkForUpdate(forceCheck: true);
      if (!context.mounted) return;
      switch (result) {
        case NewAppUpdate(:final release):
          notifier.offerUpdate(release);
          await NewUpdateSheet.show(context, release);
        case NoNewAppUpdate():
          notifier.clear();
          StashToast.show(
            context,
            message: 'You\'re on the latest version',
            icon: Icons.check,
          );
      }
    } catch (e) {
      if (!context.mounted) return;
      StashToast.show(
        context,
        message: 'Update check failed',
        icon: Icons.error_outline,
      );
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final versionLabel = ref.watch(packageInfoProvider).when(
          data: appVersionLabel,
          loading: () => 'Version …',
          error: (_, _) => 'Version',
        );
    final features = <(IconData, String, Color)>[
      (Icons.menu_book_outlined, 'EPUB reading', c.accent),
      (Icons.extension_outlined, 'Manga plugins', c.accent),
      (Icons.bolt, 'Bionic reading', c.accent),
      (Icons.shield_outlined, 'Local-first / offline', c.accent),
    ];
    return Column(
      children: [
        Padding(
          padding: _pad,
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(24, 28, 24, 24),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: AppSpacing.brLg,
              border: Border.all(color: c.border, width: 0.5),
            ),
            child: Column(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(22),
                  child: Image.asset(
                    'assets/branding/hon.png',
                    width: 72,
                    height: 72,
                    fit: BoxFit.cover,
                    // Asset is 1024²; decode near the 72 logical display box.
                    cacheWidth:
                        (72 * MediaQuery.devicePixelRatioOf(context)).round(),
                    cacheHeight:
                        (72 * MediaQuery.devicePixelRatioOf(context)).round(),
                    errorBuilder: (_, error, stackTrace) => Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [c.accent, c.accentMuted],
                        ),
                      ),
                      child: const Icon(
                        Icons.menu_book_rounded,
                        size: 34,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  'Koma',
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.4,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  versionLabel,
                  style: TextStyle(color: c.textSecondary, fontSize: 13),
                ),
                const SizedBox(height: 10),
                Text(
                  'A reader and a thinking tool. Local-first. No accounts. No tracking.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: c.textSecondary,
                    fontSize: 13,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Free software under the MIT License.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: c.textTertiary,
                    fontSize: 12,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),
        Padding(
          padding: _pad,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(4, 8, 4, 8),
                child: Text(
                  'FEATURES',
                  style: TextStyle(
                    color: _muted,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.8,
                  ),
                ),
              ),
              ...[
                for (var i = 0; i < features.length; i += 2)
                  Padding(
                    padding: EdgeInsets.only(top: i == 0 ? 0 : 8),
                    child: Row(
                      children: [
                        Expanded(child: _AboutFeatureTile(feature: features[i])),
                        const SizedBox(width: 8),
                        Expanded(
                          child: i + 1 < features.length
                              ? _AboutFeatureTile(feature: features[i + 1])
                              : const SizedBox.shrink(),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 20),
        SettingsSection(
          title: 'About',
          headerColor: _muted,
          padding: _pad,
          children: [
            SettingsRow(
              icon: Icons.info_outline,
              iconColor: _muted,
              title: 'Koma',
              subtitle: versionLabel,
            ),
            if (AppUpdateChecker.updaterEnabled)
              SettingsRow(
                icon: Icons.system_update_alt_outlined,
                iconColor: _muted,
                title: 'Check for updates',
                subtitle: 'Download and install the latest APK',
                trailing: const Icon(Icons.chevron_right, size: 18),
                onTap: () => _checkForAppUpdate(context),
              ),
            SettingsRow(
              icon: Icons.favorite_outline,
              iconColor: const Color(0xFFEF4444),
              title: 'A reader and a thinking tool',
              subtitle: 'Local-first. No accounts. No tracking.',
            ),
            SettingsRow(
              icon: Icons.book_outlined,
              iconColor: _muted,
              title: 'Open source licenses',
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () => OpenSourceLicensesSheet.show(context),
            ),
          ],
        ),
        const SizedBox(height: 20),
        Padding(
          padding: _pad,
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: AppSpacing.brLg,
              border: Border.all(color: c.border, width: 0.5),
            ),
            child: Column(
              children: [
                Text(
                  'Made for readers who take their collections seriously.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: c.textSecondary, fontSize: 12),
                ),
                const SizedBox(height: 6),
                Text(
                  'Inspired by Mihon & Mangayomi',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: isDark
                        ? const Color(0xFF3A3A55)
                        : const Color(0xFFC0C0D8),
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _AboutFeatureTile extends StatelessWidget {
  const _AboutFeatureTile({required this.feature});

  final (IconData, String, Color) feature;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: AppSpacing.brMd,
        border: Border.all(color: c.border, width: 0.5),
      ),
      child: Row(
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: feature.$3.withValues(alpha: 0.13),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(feature.$1, size: 14, color: feature.$3),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              feature.$2,
              style: TextStyle(
                color: c.textPrimary,
                fontSize: 12,
                fontWeight: FontWeight.w500,
                height: 1.25,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
