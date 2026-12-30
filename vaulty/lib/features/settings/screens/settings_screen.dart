import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../app/bootstrap.dart';
import '../../../core/widgets/app_widgets.dart';
import '../../../data/cache/preview_cache.dart';
import '../../../domain/repositories/auth_repository.dart';
import '../../../domain/repositories/live_capabilities.dart';
import '../../auth/providers/auth_providers.dart';
import '../../documents/providers/document_providers.dart';
import '../../insights/providers/insights_providers.dart';
import '../../insights/widgets/storage_card.dart';
import '../../search/providers/search_providers.dart';
import '../providers/settings_providers.dart';
import '../providers/ui_preferences.dart';
import '../widgets/appearance_panel.dart';
import '../widgets/reminder_panel.dart';

class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});
  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  bool busy = false;
  Future<void> save(VaultPreferences p) async {
    try {
      await ref.read(settingsProvider.notifier).save(p);
    } catch (_) {
      if (mounted) {
        notice(context, 'Couldn’t save that preference. Please retry.');
      }
    }
  }

  Future<void> export() async {
    setState(() => busy = true);
    try {
      await ref.read(documentRepositoryProvider).exportBackup();
      if (mounted) {
        notice(
          context,
          ref.read(liveModeProvider)
              ? 'Backup prepared. Save it using your device’s download or file picker.'
              : 'Backup export preview complete. No archive is created in this demo.',
        );
      }
    } catch (_) {
      if (mounted) {
        notice(context, 'Couldn’t preview the export. Please try again.');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> signOut() async {
    if (!await AppDialog.confirm(
      context,
      title: 'Sign out?',
      message:
          'Your Drive documents stay safe. Encrypted offline files, pending imports and local recent browsing history are cleared on this device.',
      confirmLabel: 'Sign out',
      destructive: false,
    )) {
      return;
    }
    try {
      PreviewCache.instance.clear();
      await ref.read(sessionProvider.notifier).signOut();
      if (mounted) context.go('/login');
    } catch (_) {
      if (mounted) notice(context, 'Couldn’t sign out. Please try again.');
    }
  }

  Future<void> deleteData() async {
    if (!await AppDialog.confirm(
      context,
      title: 'Delete all your data?',
      message: ref.read(liveModeProvider)
          ? 'This permanently deletes all Vaulty documents, settings and legacy app records in your connected Google Drive app folder. It cannot be undone. Other Drive files are not touched. Copies already exported are not deleted.'
          : 'This permanently deletes every document, share and audit record in this demo. It cannot be undone. This does not touch Google Drive.',
      confirmLabel: 'Delete my data',
    )) {
      return;
    }
    if (!mounted) return;
    setState(() => busy = true);
    try {
      PreviewCache.instance.clear();
      await ref.read(authRepositoryProvider).deleteMyData();
      ref.invalidate(documentsProvider);
      ref.read(documentsProvider.notifier).refreshRelated();
      ref.invalidate(settingsProvider);
      ref.invalidate(recentSearchesProvider);
      ref.invalidate(savedSearchesProvider);
      ref.invalidate(sessionProvider);
      if (mounted) context.go('/login');
    } catch (_) {
      if (mounted) notice(context, 'Couldn’t delete your data. Please retry.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget _categoryHeader(BuildContext context, String label) => Padding(
    padding: const EdgeInsets.only(left: 2, bottom: Space.xs),
    child: AppText(
      label.toUpperCase(),
      style: context.type.labelSmall?.copyWith(
        color: context.colors.primary,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.8,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final live = ref.watch(liveModeProvider);
    final ui = ref.watch(uiPreferencesProvider);
    final isCachedRepo =
        ref.watch(documentRepositoryProvider) is CachedDocumentRepository;

    return AppPage(
      title: 'Make yourself at home.',
      subtitle: 'A vault that feels like yours.',
      children: [
        // Category 1: Appearance & Language
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _categoryHeader(context, 'Appearance & language'),
            const AppCard(child: AppearancePanel(compact: true)),
          ],
        ),

        // Category 2: Account & Drive Storage
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _categoryHeader(context, 'Account & Drive'),
            if (live) ...[
              AppCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SectionHeader('Connected Google account'),
                    Text(
                      ref.watch(accountConnectionProvider).valueOrNull?.email ??
                          'Google account',
                    ),
                    const SizedBox(height: Space.md),
                    AppButton(
                      label: 'Reconnect Drive',
                      secondary: true,
                      onPressed: () async {
                        await ref.read(sessionProvider.notifier).signIn();
                        ref.invalidate(documentsProvider);
                        ref.invalidate(settingsProvider);
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: Space.sm),
            ],
            AsyncPanel(
              value: ref.watch(storageProvider),
              onRetry: () => ref.invalidate(storageProvider),
              builder: (s) => StorageCard(storage: s),
            ),
          ],
        ),

        // Category 3: Security & Reminders
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _categoryHeader(context, 'Security & reminders'),
            AsyncPanel(
              value: ref.watch(settingsProvider),
              onRetry: () => ref.invalidate(settingsProvider),
              builder: (prefs) => AppCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    AppPress(
                      child: SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const AppText('Biometric lock'),
                        subtitle: AppText(
                          live
                              ? 'Lock access to this app on this device'
                              : 'UI only · no device authentication',
                        ),
                        value: prefs.biometric,
                        onChanged: (v) async {
                          if (v) {
                            final repository = ref.read(
                              documentRepositoryProvider,
                            );
                            if (repository is LiveDocumentRepository) {
                              try {
                                await repository.lockChallenge();
                              } catch (e) {
                                if (context.mounted) {
                                  notice(
                                    context,
                                    e is VaultFailure
                                        ? e.message
                                        : 'Device authentication unavailable.',
                                  );
                                }
                                return;
                              }
                            }
                          }
                          await save(prefs.copyWith(biometric: v));
                        },
                      ),
                    ),
                    const Divider(),
                    AppDropdownField<int>(
                      value: prefs.reminderDays,
                      label: 'Remind me before expiry',
                      items: [7, 14, 30]
                          .map(
                            (n) => DropdownMenuItem(
                              value: n,
                              child: AppText('$n days before'),
                            ),
                          )
                          .toList(),
                      onChanged: (v) {
                        if (v != null) save(prefs.copyWith(reminderDays: v));
                      },
                    ),
                    if (live) ...[
                      const SizedBox(height: Space.md),
                      SizedBox(
                        width: double.infinity,
                        child: AppButton(
                          label: prefs.remindersEnabled
                              ? 'Disable renewal reminders'
                              : 'Allow renewal reminders',
                          secondary: true,
                          onPressed: () async {
                            final repo =
                                ref.read(documentRepositoryProvider)
                                    as LiveDocumentRepository;
                            try {
                              final allowed = prefs.remindersEnabled
                                  ? false
                                  : await repo.enableReminders();
                              if (!allowed &&
                                  !prefs.remindersEnabled &&
                                  context.mounted) {
                                notice(
                                  context,
                                  'Notifications were not allowed. You can enable them in Android settings.',
                                );
                              }
                              await save(
                                prefs.copyWith(remindersEnabled: allowed),
                              );
                            } catch (e) {
                              if (context.mounted) {
                                notice(
                                  context,
                                  e is VaultFailure
                                      ? e.message
                                      : 'Couldn’t update device reminders.',
                                );
                              }
                            }
                          },
                        ),
                      ),
                      const SizedBox(height: Space.md),
                      const ReminderPanel(),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),

        // Category 4: Caching & Offline Files
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _categoryHeader(context, 'Cache & offline storage'),
            AppCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AppDropdownField<int>(
                    value: ui.maxCacheMb,
                    label: 'Maximum cache storage',
                    items: const [64, 128, 256, 512, 1024]
                        .map(
                          (mb) => DropdownMenuItem(
                            value: mb,
                            child: AppText(
                              mb >= 1024 ? '1 GB' : '$mb MB',
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (mb) {
                      if (mb == null) return;
                      ref
                          .read(uiPreferencesProvider.notifier)
                          .save(maxCacheMb: mb);
                      notice(
                        context,
                        'Cache limit updated to ${mb >= 1024 ? '1 GB' : '$mb MB'}',
                      );
                    },
                  ),
                  const SizedBox(height: Space.sm),
                  AppText(
                    'Previews, thumbnails, and recently opened files are cached for faster loading. Oldest items are automatically evicted when the limit is reached.',
                    style: context.mutedCaption,
                  ),
                  const SizedBox(height: Space.md),
                  AppButton(
                    label: 'Clear cache',
                    secondary: true,
                    onPressed: busy
                        ? null
                        : () async {
                            if (!await AppDialog.confirm(
                              context,
                              title: 'Clear cached files?',
                              message:
                                  'Drive originals stay untouched. Cached previews, offline files, and local recents will be cleared.',
                              confirmLabel: 'Clear cache',
                            )) {
                              return;
                            }
                            try {
                              PreviewCache.instance.clear();
                              if (isCachedRepo) {
                                await (ref.read(documentRepositoryProvider)
                                        as CachedDocumentRepository)
                                    .clearCache();
                              }
                              ref
                                  .read(documentsProvider.notifier)
                                  .refreshRelated();
                              if (context.mounted) {
                                notice(context, 'Cache cleared');
                              }
                            } catch (_) {
                              if (context.mounted) {
                                notice(
                                  context,
                                  'Could not clear the cache. Try again.',
                                );
                              }
                            }
                          },
                  ),
                ],
              ),
            ),
          ],
        ),

        // Category 5: Data & Vault
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _categoryHeader(context, 'Data & vault'),
            AppCard(
              padding: EdgeInsets.zero,
              child: Column(
                children: [
                  AppListTile(
                    leading: const Icon(AppIcons.trash),
                    title: const AppText('Trash'),
                    subtitle: const AppText(
                      'Restore recently deleted documents',
                    ),
                    trailing: const Icon(AppIcons.chevronRight),
                    onTap: () => context.push('/trash'),
                  ),
                  const Divider(height: 1),
                  AppListTile(
                    leading: const Icon(AppIcons.download),
                    title: const AppText('Export backup'),
                    subtitle: AppText(
                      live
                          ? 'ZIP of files and metadata · keep the backup private'
                          : 'Preview only',
                    ),
                    onTap: busy ? null : export,
                  ),
                  if (busy) const SkeletonBox(height: Metrics.touch),
                  const Divider(height: 1),
                  AppListTile(
                    leading: const Icon(AppIcons.share),
                    title: const AppText('Direct Multi-Path Share'),
                    subtitle: const AppText(
                      'Experimental · Wi-Fi + USB chunked transfer',
                    ),
                    trailing: const Icon(AppIcons.chevronRight),
                    onTap: () => context.push('/transfer'),
                  ),
                  if (kDebugMode) ...[
                    const Divider(height: 1),
                    AppListTile(
                      leading: const Icon(AppIcons.palette),
                      title: const AppText('Design gallery'),
                      subtitle: const AppText('Debug · tokens & components'),
                      onTap: () => context.push('/gallery'),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),

        // Category 6: Privacy Note & Account Actions
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _categoryHeader(context, 'About your vault'),
            AppCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  AppText(
                    'Clearing Vaulty’s hidden app data in Google Drive deletes all documents. Vaulty uses your own Drive appData folder, not a separate storage account.',
                    style: context.mutedBody,
                  ),
                  const SizedBox(height: Space.sm),
                  AppText(
                    live
                        ? 'Drive holds your originals. Android caches recently opened files encrypted on this device up to your configured limit (${ui.maxCacheMb >= 1024 ? '1 GB' : '${ui.maxCacheMb} MB'}). Opening or sharing creates temporary copies for other apps.'
                        : 'In this demo, all data is temporary and resets when the app restarts.',
                    style: context.mutedCaption,
                  ),
                ],
              ),
            ),
            const SizedBox(height: Space.md),
            AppButton(
              label: 'Sign out',
              secondary: true,
              onPressed: busy ? null : signOut,
            ),
            const SizedBox(height: Space.sm),
            AppButton(
              label: 'Delete my data',
              danger: true,
              onPressed: busy ? null : deleteData,
            ),
          ],
        ),
      ],
    );
  }
}
