import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/widgets/app_widgets.dart';
import '../providers/upload_queue.dart';

/// Compact floating toast-styled upload status banner docked above the bottom bar.
/// Tapping opens a sheet showing every queued, active, failed, and completed upload.
class UploadToastOverlay extends ConsumerWidget {
  const UploadToastOverlay({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items = ref.watch(uploadQueueProvider);
    final visible = items.isNotEmpty;
    return AnimatedSwitcher(
      duration: Motion.of(context, Motion.normal),
      switchInCurve: Motion.spring,
      switchOutCurve: Motion.exit,
      transitionBuilder: (child, anim) => SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(0, 0.35),
          end: Offset.zero,
        ).animate(anim),
        child: FadeTransition(opacity: anim, child: child),
      ),
      child: !visible
          ? const SizedBox.shrink()
          : _ToastCard(items: items),
    );
  }
}

class _ToastCard extends ConsumerWidget {
  const _ToastCard({required this.items});
  final List<UploadItem> items;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final active = items.where((e) => e.isActive).toList();
    final failed = items.where((e) => e.isFailed).toList();
    final done = items.where((e) => e.isDone).toList();

    final primaryItem = active.isNotEmpty
        ? active.first
        : failed.isNotEmpty
        ? failed.first
        : done.first;

    final isFailed = active.isEmpty && failed.isNotEmpty;
    final isDone = active.isEmpty && failed.isEmpty && done.isNotEmpty;
    final avgProgress = active.isEmpty
        ? (isDone ? 1.0 : 0.0)
        : active.fold<double>(0, (s, i) => s + i.progress) / active.length;

    final bg = isFailed
        ? context.colors.errorContainer
        : isDone
        ? context.tokens.mint.withValues(alpha: 0.22)
        : context.colors.surface;
    final borderColor = isFailed
        ? context.colors.error.withValues(alpha: 0.45)
        : isDone
        ? context.tokens.mint.withValues(alpha: 0.6)
        : context.colors.outlineVariant;

    final headline = isFailed
        ? '${failed.length} upload${failed.length == 1 ? '' : 's'} failed'
        : isDone
        ? 'Uploaded ${primaryItem.document.title}'
        : active.length == 1
        ? 'Uploading ${primaryItem.document.title}'
        : 'Uploading ${active.length} documents';

    final subtitle = isFailed
        ? (primaryItem.error ?? 'Tap to retry or inspect')
        : isDone
        ? 'Safely stored in your vault'
        : '${(avgProgress * 100).round()}% · Running in background';

    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.md, 0, Space.md, Space.sm),
      child: AppPress(
        child: Material(
          color: bg,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: Corners.card,
            side: BorderSide(color: borderColor),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => showUploadQueueSheet(context),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Space.sm + 2,
                    vertical: Space.sm,
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 24,
                        height: 24,
                        child: isFailed
                            ? Icon(
                                AppIcons.warning,
                                color: context.colors.error,
                                size: 22,
                              )
                            : isDone
                            ? Icon(
                                AppIcons.check,
                                color: context.tokens.mint,
                                size: 22,
                              )
                            : CircularProgressIndicator(
                                value: avgProgress > 0.05 ? avgProgress : null,
                                strokeWidth: 2.5,
                              ),
                      ),
                      const SizedBox(width: Space.sm),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              headline,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.type.labelLarge,
                            ),
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.mutedCaption,
                            ),
                          ],
                        ),
                      ),
                      if (isFailed)
                        IconButton(
                          tooltip: 'Retry',
                          icon: Icon(
                            AppIcons.refresh,
                            color: context.colors.error,
                          ),
                          onPressed: () {
                            for (final f in failed) {
                              ref.read(uploadQueueProvider.notifier).retry(f.id);
                            }
                          },
                        )
                      else if (isDone)
                        IconButton(
                          tooltip: 'Dismiss',
                          icon: const Icon(AppIcons.close),
                          onPressed: () => ref
                              .read(uploadQueueProvider.notifier)
                              .clearCompleted(),
                        ),
                    ],
                  ),
                ),
                if (!isDone && !isFailed)
                  LinearProgressIndicator(
                    value: avgProgress > 0.05 ? avgProgress : null,
                    minHeight: 3,
                    borderRadius: BorderRadius.zero,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

void showUploadQueueSheet(BuildContext context) {
  AppBottomSheet.show<void>(context, const _UploadQueueSheet());
}

class _UploadQueueSheet extends ConsumerWidget {
  const _UploadQueueSheet();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items = ref.watch(uploadQueueProvider);
    return Padding(
      padding: Space.page,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: AppText('Uploads', style: context.type.titleLarge),
              ),
              if (items.any((e) => e.isDone))
                AppTextButton(
                  onPressed: () =>
                      ref.read(uploadQueueProvider.notifier).clearCompleted(),
                  child: const AppText('Clear done'),
                ),
            ],
          ),
          const SizedBox(height: Space.xs),
          AppText(
            'Background queue · you can keep browsing safely.',
            style: context.mutedCaption,
          ),
          const SizedBox(height: Space.md),
          Expanded(
            child: items.isEmpty
                ? const EmptyState(
                    title: 'All clear',
                    message: 'No active or recent uploads.',
                    icon: AppIcons.check,
                  )
                : ListView.separated(
                    itemCount: items.length,
                    separatorBuilder: (_, _) =>
                        const SizedBox(height: Space.sm),
                    itemBuilder: (context, index) {
                      final item = items[index];
                      return AppCard(
                        padding: const EdgeInsets.all(Space.sm + 2),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  item.isFailed
                                      ? AppIcons.warning
                                      : item.isDone
                                      ? AppIcons.check
                                      : AppIcons.upload,
                                  color: item.isFailed
                                      ? context.colors.error
                                      : item.isDone
                                      ? context.tokens.mint
                                      : context.colors.primary,
                                  size: 20,
                                ),
                                const SizedBox(width: Space.sm),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        item.document.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: context.type.bodyLarge?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      Text(
                                        item.isFailed
                                            ? (item.error ?? 'Failed')
                                            : item.isDone
                                            ? 'Uploaded'
                                            : item.status == UploadStatus.queued
                                            ? 'Queued…'
                                            : 'Uploading ${(item.progress * 100).round()}%',
                                        style: item.isFailed
                                            ? context.dangerLabel?.copyWith(
                                                fontSize: 12,
                                              )
                                            : context.mutedCaption,
                                      ),
                                    ],
                                  ),
                                ),
                                if (item.isFailed)
                                  IconButton(
                                    tooltip: 'Retry',
                                    icon: const Icon(AppIcons.refresh),
                                    onPressed: () => ref
                                        .read(uploadQueueProvider.notifier)
                                        .retry(item.id),
                                  ),
                                IconButton(
                                  tooltip: item.isActive ? 'Cancel' : 'Dismiss',
                                  icon: const Icon(AppIcons.close),
                                  onPressed: () => item.isActive
                                      ? ref
                                            .read(uploadQueueProvider.notifier)
                                            .cancel(item.id)
                                      : ref
                                            .read(uploadQueueProvider.notifier)
                                            .dismiss(item.id),
                                ),
                              ],
                            ),
                            if (item.isActive) ...[
                              const SizedBox(height: Space.xs),
                              LinearProgressIndicator(
                                value: item.progress > 0.05
                                    ? item.progress
                                    : null,
                                minHeight: 4,
                              ),
                            ],
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
