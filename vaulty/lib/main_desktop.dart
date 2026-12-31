import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'core/theme/app_theme.dart';
import 'core/widgets/app_widgets.dart';
import 'features/settings/providers/settings_providers.dart';
import 'features/settings/providers/ui_preferences.dart';
import 'features/transfer/data/capability_cache.dart';
import 'features/transfer/data/transfer_history.dart';
import 'features/transfer/providers/transfer_providers.dart';
import 'features/transfer/screens/transfer_screen.dart';

/// Standalone Desktop GUI entrypoint (Linux AppImage / Windows single-file EXE).
/// Runs completely offline using the exact same Direct Share Receive / Send flow,
/// scannable QR pairing, compact telemetry strip, and transfer history.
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
    final width = MediaQuery.sizeOf(context).width;
    final wide = width >= 720;
    final extended = width >= 1024;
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
              extended: extended,
              onDestinationSelected: (i) => setState(() => _tab = i),
              leading: Padding(
                padding: const EdgeInsets.symmetric(vertical: Space.md),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      AppIcons.documentsActive,
                      color: context.colors.primary,
                      size: 26,
                    ),
                    if (extended) ...[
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
    final caps = ref.watch(localCapabilitiesProvider).valueOrNull;

    return AppPage(
      title: 'Settings',
      subtitle: 'Vaulty Desktop Direct Share for Linux & Windows.',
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
        AppCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionHeader(
                'Transfer data',
                subtitle: 'Manage cached hardware info and transfer history.',
              ),
              if (caps != null) ...[
                Wrap(
                  spacing: Space.xs,
                  runSpacing: Space.xxs,
                  children: [
                    StatusPill('${caps.cpuCores} cores'),
                    StatusPill(
                      caps.hasUsb3 ? 'USB 3.0' : 'USB 2.0',
                      tone: caps.hasUsb3
                          ? StatusTone.healthy
                          : StatusTone.neutral,
                    ),
                    StatusPill('~${caps.estimatedMaxMbps.round()} MB/s est.'),
                  ],
                ),
                const SizedBox(height: Space.md),
              ],
              Wrap(
                spacing: Space.sm,
                runSpacing: Space.xs,
                children: [
                  AppButton(
                    label: 'Refresh capabilities',
                    icon: AppIcons.refresh,
                    secondary: true,
                    onPressed: () async {
                      await CapabilityCache.clear();
                      ref.invalidate(localCapabilitiesProvider);
                      if (context.mounted) {
                        notice(context, 'Hardware capabilities refreshed');
                      }
                    },
                  ),
                  AppButton(
                    label: 'Delete history',
                    icon: AppIcons.trash,
                    danger: true,
                    onPressed: () async {
                      final ok = await AppDialog.confirm(
                        context,
                        title: 'Delete transfer history?',
                        message:
                            'Removes all recent Direct Share records from this computer.',
                        confirmLabel: 'Delete',
                        destructive: true,
                      );
                      if (!ok) return;
                      await TransferHistory.clear();
                      if (context.mounted) {
                        notice(context, 'Transfer history deleted');
                      }
                    },
                  ),
                ],
              ),
            ],
          ),
        ),
        const AppCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SectionHeader('Maximum speed tips'),
              AppText(
                '• Connect over 5 GHz / 6 GHz Wi-Fi, Ethernet, or USB 3.0 (adb reverse tcp:45789 tcp:45789).\n'
                '• Keep Turbo & Compress enabled for peak hardware wire speed.\n'
                '• On desktop, Receive uses your active LAN/Ethernet/hotspot connection instead of Android LocalOnlyHotspot.',
              ),
            ],
          ),
        ),
      ],
    );
  }
}
