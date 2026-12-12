import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/services/app_lock_service.dart';
import 'core/services/security_prefs.dart';
import 'core/services/session_memory.dart';
import 'router/router.dart';
import 'theme/theme_provider.dart';
import 'widgets/app_lock_overlay.dart';
import 'widgets/screen_chrome.dart';

/// Route observer for cache/refresh hooks. Also drops the staggered entrance
/// memory on each push so that set cannot grow for the whole app session.
class _AppRouteObserver extends RouteObserver<ModalRoute<void>> {
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    StaggeredFadeScale.reset();
  }
}

final RouteObserver<ModalRoute<void>> routeObserver = _AppRouteObserver();

class KomaApp extends ConsumerStatefulWidget {
  const KomaApp({super.key});

  @override
  ConsumerState<KomaApp> createState() => _KomaAppState();
}

class _KomaAppState extends ConsumerState<KomaApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncSecureScreen());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didHaveMemoryPressure() {
    SessionMemory.purgeImageCache();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Do not lock on [inactive]: biometric / credential sheets put the app
    // inactive and would immediately re-lock (or fight the enable toggle).
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      // Release live bitmaps while backgrounded so IndexedStack tabs don't
      // pin decoded covers for the whole session.
      SessionMemory.trimAfterFrame();
      if (AppLockService.authInProgress) return;
      if (ref.read(appLockEnabledProvider)) {
        ref.read(appUnlockedProvider.notifier).lock();
      }
    }
    if (state == AppLifecycleState.resumed) {
      _syncSecureScreen();
    }
  }

  Future<void> _syncSecureScreen() async {
    await AppLockService.applySecureScreen(
      mode: ref.read(secureScreenProvider),
      incognito: ref.read(incognitoProvider),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = ref.watch(themeProvider);
    final notifier = ref.read(themeProvider.notifier);
    final unlocked = ref.watch(appUnlockedProvider);
    final lockOn = ref.watch(appLockEnabledProvider);
    ref.listen(incognitoProvider, (_, _) => _syncSecureScreen());
    ref.listen(secureScreenProvider, (_, _) => _syncSecureScreen());

    return DynamicColorBuilder(
      builder: (lightDynamic, darkDynamic) {
        final lp = lightDynamic?.primary;
        final dp = darkDynamic?.primary;
        if (lp != theme.lightDynamicPrimary || dp != theme.darkDynamicPrimary) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            notifier.setDynamicColorSchemes(lightDynamic, darkDynamic);
          });
        }

        return MaterialApp.router(
          title: 'Koma',
          debugShowCheckedModeBanner: false,
          theme: theme.isSepia ? notifier.sepiaTheme : notifier.lightTheme,
          darkTheme: notifier.darkTheme,
          themeMode: theme.isSepia ? ThemeMode.light : theme.themeMode,
          routerConfig: appRouter,
          builder: (context, child) {
            // MaterialApp's fallback DefaultTextStyle is the intentional
            // "error" style (red + yellow double underline) shown when a
            // Text sits outside Material/Scaffold. Overlays and ColoredBox
            // loading states hit that path. Force a clean default once here
            // so no screen can regress into the debug underline.
            final base =
                Theme.of(context).textTheme.bodyMedium ?? const TextStyle();
            return DefaultTextStyle(
              style: base.copyWith(decoration: TextDecoration.none),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ?child,
                  if (lockOn && !unlocked) const AppLockOverlay(),
                ],
              ),
            );
          },
        );
      },
    );
  }
}
