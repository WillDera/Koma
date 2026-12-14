import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koma/features/reader/widgets/reader_bottom_bar.dart';
import 'package:koma/theme/app_theme.dart';

/// Regression: the crop button used to fall back to "open settings" when there
/// was no crop handler, so it looked broken in strip modes. It also never showed
/// whether crop was on.
void main() {
  testWidgets('crop button shows its state and hides when unsupported',
      (tester) async {
    final page = ValueNotifier<int>(1);
    addTearDown(page.dispose);

    var taps = 0;

    Widget bar({required VoidCallback? onCropToggle, required bool active}) {
      return MaterialApp(
        theme: AppTheme.lightTheme(),
        home: Scaffold(
          body: Stack(
            children: [
              ReaderBottomBar(
                pageListenable: page,
                totalPages: 10,
                showNavigator: false,
                onPageChanged: (_) {},
                onSettings: () {},
                onCropToggle: onCropToggle,
                cropActive: active,
                isVisible: true,
              ),
            ],
          ),
        ),
      );
    }

    await tester.pumpWidget(bar(onCropToggle: () => taps++, active: false));
    await tester.pumpAndSettle();

    final icon = tester.widget<Icon>(find.byIcon(Icons.crop_outlined));
    expect(icon.color, isNot(Colors.white));
    expect(find.byTooltip('Fit page to screen'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.crop_outlined));
    await tester.pumpAndSettle();
    expect(taps, 1);

    // With crop on the button uses the accent color, so the state is visible.
    await tester.pumpWidget(bar(onCropToggle: () => taps++, active: true));
    await tester.pumpAndSettle();
    final activeIcon = tester.widget<Icon>(find.byIcon(Icons.crop_outlined));
    expect(activeIcon.color, isNot(icon.color));

    // Strip modes have no page box to fill, so the button is not shown.
    await tester.pumpWidget(bar(onCropToggle: null, active: false));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.crop_outlined), findsNothing);
  });
}
