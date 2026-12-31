import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'core/theme/app_theme.dart';
import 'core/widgets/app_widgets.dart';
import 'features/settings/providers/settings_providers.dart';
import 'features/settings/providers/ui_preferences.dart';
import 'features/transfer/screens/transfer_screen.dart';

/// Standalone Desktop GUI entrypoint (Linux AppImage / Windows single-file EXE).
/// Runs completely offline with zero Android-only plugins or Google Sign-In required.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache
    ..maximumSize = 60
    ..maximumSizeBytes = 24 * 1024 * 1024;
  final ui = await UiPreferencesController.load();
  runApp(
    ProviderScope(
      overrides: [
        uiPreferencesProvider.overrideWith((ref) => ui),
      ],
      child: const VaultyDesktopApp(),
    ),
  );
}

class VaultyDesktopApp extends ConsumerWidget {
  const VaultyDesktopApp({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(uiPreferencesProvider).theme;
    final themeMode = switch (mode) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    return MaterialApp(
      title: 'Vaulty Desktop — Direct Share',
      debugShowCheckedModeBanner: false,
      locale: ref.watch(localeProvider),
      supportedLocales: const [Locale('en'), Locale('hi')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      themeMode: themeMode,
      home: const _DesktopShell(),
    );
  }
}

class _DesktopShell extends ConsumerStatefulWidget {
  const _DesktopShell();
  @override
  ConsumerState<_DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends ConsumerState<_DesktopShell> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 720;
    final body = IndexedStack(
      index: _tab,
      children: const [
        TransferScreen(),
        _DesktopSettingsTab(),
      ],
    );

    if (wide) {
      return Scaffold(
        body: Row(
          children: [
            NavigationRail(
              selectedIndex: _tab,
              extended: MediaQuery.sizeOf(context).width >= 1024,
              onDestinationSelected: (i) => setState(() => _tab = i),
              leading: Padding(
                padding: const EdgeInsets.symmetric(vertical: Space.md),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      AppIcons.documentsActive,
                      color: context.colors.primary,
                      size: 28,
                    ),
                    if (MediaQuery.sizeOf(context).width >= 1024) ...[
                      const SizedBox(width: Space.xs),
                      Text(
                        'vaulty',
                        style: context.type.titleLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              destinations: const [
                NavigationRailDestination(
                  icon: Icon(AppIcons.share),
                  label: Text('Direct Share'),
                ),
                NavigationRailDestination(
                  icon: Icon(AppIcons.settings),
                  selectedIcon: Icon(AppIcons.settingsActive),
                  label: Text('Settings'),
                ),
              ],
            ),
            const VerticalDivider(width: 1),
            Expanded(child: body),
          ],
        ),
      );
    }

    return Scaffold(
      body: body,
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(AppIcons.share),
            label: 'Direct Share',
          ),
          NavigationDestination(
            icon: Icon(AppIcons.settings),
            selectedIcon: Icon(AppIcons.settingsActive),
            label: 'Settings',
          ),
        ],
      ),
    );
  }
}

class _DesktopSettingsTab extends ConsumerWidget {
  const _DesktopSettingsTab();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ui = ref.watch(uiPreferencesProvider);
    final currentTheme = ref.watch(themeModeProvider);
    return AppPage(
      title: 'Desktop Settings',
      subtitle: 'Standalone Vaulty Direct Share for Linux & Windows.',
      children: [
        AppCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionHeader('Appearance'),
              Wrap(
                spacing: Space.xs,
                runSpacing: Space.xs,
                children: [
                  for (final m in ThemeMode.values)
                    AppChip(
                      label: switch (m) {
                        ThemeMode.system => 'System',
                        ThemeMode.light => 'Light',
                        ThemeMode.dark => 'Dark',
                      },
                      selected: currentTheme == m,
                      onTap: () => ref
                          .read(uiPreferencesProvider.notifier)
                          .save(theme: m.name),
                    ),
                ],
              ),
              const SizedBox(height: Space.md),
              AppDropdownField<String>(
                key: ValueKey(ui.language),
                value: ui.language,
                label: 'Language',
                items: const [
                  DropdownMenuItem(
                    value: 'system',
                    child: AppText('System language'),
                  ),
                  DropdownMenuItem(value: 'en', child: AppText('English')),
                  DropdownMenuItem(value: 'hi', child: AppText('हिन्दी')),
                ],
                onChanged: (code) {
                  if (code == null) return;
                  AppStrings.language = code == 'system' ? 'en' : code;
                  ref.read(uiPreferencesProvider.notifier).save(language: code);
                },
              ),
            ],
          ),
        ),
        const AppCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SectionHeader('About Vaulty Desktop'),
              AppText(
                'Standalone single-file GUI for high-speed multi-path Direct Share across Android, Linux, and Windows. '
                'No IDE, compiler, or external runtime installation required.',
              ),
              SizedBox(height: Space.sm),
              AppText(
                'Tip: Keep both devices on the same 5 GHz / 6 GHz Wi-Fi (or use USB adb reverse tcp:45789 tcp:45789) for maximum bonded speed.',
              ),
            ],
          ),
        ),
      ],
    );
  }
}
