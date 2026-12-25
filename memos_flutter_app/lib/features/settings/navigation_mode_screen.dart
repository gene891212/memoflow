import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/home_navigation_preferences.dart';
import '../../i18n/strings.g.dart';
import '../../platform/platform_route.dart';
import '../../state/settings/workspace_preferences_provider.dart';
import 'bottom_navigation_mode_settings_screen.dart';
import 'settings_ui.dart';

class NavigationModeScreen extends ConsumerWidget {
  const NavigationModeScreen({super.key});

  static const classicOptionKey = ValueKey<String>(
    'navigation-mode-classic-option',
  );
  static const bottomSelectKey = ValueKey<String>(
    'navigation-mode-bottom-select',
  );
  static const bottomSettingsKey = ValueKey<String>(
    'navigation-mode-bottom-settings',
  );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final navigationPrefs = ref.watch(
      currentWorkspacePreferencesProvider.select(
        (prefs) => prefs.homeNavigationPreferences,
      ),
    );
    final bottomBarSelected =
        navigationPrefs.mode == HomeNavigationMode.bottomBar;

    void selectMode(HomeNavigationMode mode) {
      if (mode == navigationPrefs.mode) return;
      ref
          .read(currentWorkspacePreferencesProvider.notifier)
          .setHomeNavigationMode(mode);
    }

    Future<void> openBottomSettings() async {
      if (!bottomBarSelected) return;
      await Navigator.of(context).push(
        buildPlatformPageRoute<void>(
          context: context,
          builder: (context) => const BottomNavigationModeSettingsScreen(),
        ),
      );
    }

    return SettingsPage(
      title: Text(context.t.strings.legacy.msg_navigation_mode),
      children: [
        SettingsSection(
          footer: Text(
            context.t.strings.navigationMode.thisChangesTheHomeScreen,
          ),
          children: [
            SettingsSelectableItemRow(
              key: classicOptionKey,
              selected: navigationPrefs.mode == HomeNavigationMode.classic,
              title: context.t.strings.legacy.msg_navigation_mode_classic,
              subtitle: context.t.strings.navigationMode.useTheClassicHomeNavigation,
              onTap: () => selectMode(HomeNavigationMode.classic),
            ),
            SettingsSelectableItemRow(
              key: bottomSelectKey,
              selected: bottomBarSelected,
              title: context.t.strings.legacy.msg_navigation_mode_bottom_bar,
              subtitle: context.t.strings.navigationMode.useTheBottomNavigationBar,
              onTap: () => selectMode(HomeNavigationMode.bottomBar),
            ),
            SettingsNavigationRow(
              key: bottomSettingsKey,
              label: context.t.strings.legacy.msg_settings,
              description: context.t.strings.navigationMode.selectBottomBarModeBefore,
              enabled: bottomBarSelected,
              leading: const Icon(Icons.tune_rounded),
              onTap: openBottomSettings,
            ),
          ],
        ),
      ],
    );
  }
}
