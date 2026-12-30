import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../app/bootstrap.dart';
import '../../../core/widgets/app_widgets.dart';
import '../../../domain/repositories/live_capabilities.dart';

final sharingProvider = StateProvider<Set<String>>((ref) {
  ref.watch(vaultIdentityProvider);
  return {};
});

final shareProgressProvider = StateProvider<Map<String, double>>((ref) {
  ref.watch(vaultIdentityProvider);
  return {};
});

Future<void> quickShare(BuildContext context, WidgetRef ref, String id) async {
  if (ref.read(sharingProvider).contains(id)) return;
  final repo = ref.read(documentRepositoryProvider);
  if (repo is! LiveDocumentRepository) {
    notice(
      context,
      'System sharing is available in the connected app, not the demo.',
    );
    return;
  }
  final controller = ref.read(sharingProvider.notifier);
  final progressCtrl = ref.read(shareProgressProvider.notifier);
  controller.state = {...ref.read(sharingProvider), id};
  progressCtrl.state = {...ref.read(shareProgressProvider), id: 0.12};

  // Smoothly advance perceived progress while fetching/preparing the file.
  final timer = Timer.periodic(const Duration(milliseconds: 220), (_) {
    if (!progressCtrl.mounted) return;
    final current = progressCtrl.state[id] ?? 0.12;
    if (current < 0.88) {
      final step = current < 0.5 ? 0.12 : current < 0.75 ? 0.06 : 0.025;
      progressCtrl.state = {
        ...progressCtrl.state,
        id: (current + step).clamp(0.0, 0.88),
      };
    }
  });

  try {
    await repo.shareCopy(id);
    if (progressCtrl.mounted) {
      progressCtrl.state = {...progressCtrl.state, id: 1.0};
    }
  } catch (e) {
    if (context.mounted) {
      notice(
        context,
        e is VaultFailure
            ? e.message
            : 'Could not prepare the file for sharing. Please retry.',
      );
    }
  } finally {
    timer.cancel();
    if (controller.mounted) {
      controller.state = {...controller.state}..remove(id);
    }
    if (progressCtrl.mounted) {
      progressCtrl.state = {...progressCtrl.state}..remove(id);
    }
  }
}

class QuickShareButton extends ConsumerWidget {
  const QuickShareButton({super.key, required this.id, this.full = false});
  final String id;
  final bool full;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final busy = ref.watch(sharingProvider).contains(id);
    final progress = ref.watch(shareProgressProvider)[id] ?? 0.0;
    final pct = (progress * 100).round();
    final stage = progress < 0.4
        ? 'Fetching…'
        : progress < 0.8
        ? 'Preparing…'
        : 'Opening…';

    if (full) {
      return AppPress(
        child: FilledButton(
          onPressed: busy ? null : () => quickShare(context, ref, id),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (busy)
                    SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        value: progress > 0.1 ? progress : null,
                        strokeWidth: 2.2,
                      ),
                    )
                  else
                    const Icon(AppIcons.share),
                  const SizedBox(width: Space.xs),
                  AppText(busy ? '$stage $pct%' : 'Share'),
                ],
              ),
              if (busy) ...[
                const SizedBox(height: 6),
                ClipRRect(
                  borderRadius: Corners.pill,
                  child: LinearProgressIndicator(
                    value: progress > 0.1 ? progress : null,
                    minHeight: 3,
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    if (busy) {
      return SizedBox(
        width: Metrics.touch,
        height: Metrics.touch,
        child: Center(
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(
              value: progress > 0.1 ? progress : null,
              strokeWidth: 2.2,
            ),
          ),
        ),
      );
    }

    return AppIconButton(
      label: 'Share document',
      icon: AppIcons.share,
      onPressed: () => quickShare(context, ref, id),
    );
  }
}
