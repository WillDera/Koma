import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:share_plus/share_plus.dart';

import '../../../core/utils/share_quote.dart';
import '../../../theme/app_theme.dart';
import '../../../theme/tokens/app_spacing.dart';
import '../../../widgets/animated_press.dart';
import '../../../widgets/toast.dart';

/// Single selection toolbar for the PDF reader.
///
/// Replaces pdfrx's built-in Copy / Select all menu, so the PDF screen shows
/// one toolbar instead of the platform one. Copy writes to the clipboard;
/// Share opens the OS share sheet.
class PdfSelectionToolbar extends StatelessWidget {
  const PdfSelectionToolbar({
    super.key,
    required this.params,
    this.bookTitle,
  });

  final PdfViewerContextMenuBuilderParams params;

  /// Book name appended to shared quotes.
  final String? bookTitle;

  static const _estimatedWidth = 168.0;
  static const _height = 44.0;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final delegate = params.textSelectionDelegate;
    if (!delegate.hasSelectedText) return const SizedBox.shrink();

    final anchor = params.anchorA;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final left = (anchor.dx - _estimatedWidth / 2).clamp(
      8.0,
      (screenWidth - _estimatedWidth - 8).clamp(8.0, double.infinity),
    );
    final top = (anchor.dy - _height - 12).clamp(8.0, double.infinity);

    return Positioned(
      left: left,
      top: top,
      child: Material(
        color: Colors.transparent,
        child: Container(
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            color: c.textPrimary.withValues(alpha: 0.92),
            borderRadius: AppSpacing.brPill,
            boxShadow: AppSpacing.shadow2(
              isDark: c.bg.computeLuminance() < 0.5,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _PdfToolAction(
                icon: Icons.copy_rounded,
                label: 'Copy',
                onTap: () async {
                  await delegate.copyTextSelection();
                  params.dismissContextMenu();
                  if (!context.mounted) return;
                  StashToast.show(
                    context,
                    message: 'Copied to clipboard',
                    icon: Icons.check,
                  );
                },
              ),
              Container(
                width: 0.5,
                height: 18,
                color: c.bg.withValues(alpha: 0.2),
              ),
              _PdfToolAction(
                icon: Icons.ios_share,
                label: 'Share',
                onTap: () async {
                  final text = await delegate.getSelectedText();
                  params.dismissContextMenu();
                  if (text.trim().isEmpty) return;
                  await SharePlus.instance.share(
                    ShareParams(text: formatShareQuote(text, bookTitle)),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PdfToolAction extends StatelessWidget {
  const _PdfToolAction({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AnimatedPress(
      onTap: onTap,
      scaleDown: 0.92,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: c.bg, size: 16),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color: c.bg,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
