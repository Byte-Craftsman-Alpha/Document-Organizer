import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../app/bootstrap.dart';
import '../../../core/widgets/app_widgets.dart';
import '../../../core/widgets/document_tile.dart';
import '../../../core/utils/format.dart';
import '../providers/document_providers.dart';
import '../widgets/document_actions.dart';
import '../../home/screens/home_screen.dart';
import '../widgets/quick_share_button.dart';
import '../../upload/widgets/source_sheet.dart';
import '../../../domain/repositories/live_capabilities.dart';
import '../widgets/live_file_preview.dart';

class DocumentDetailScreen extends ConsumerStatefulWidget {
  const DocumentDetailScreen({super.key, required this.id});
  final String id;
  @override
  ConsumerState<DocumentDetailScreen> createState() =>
      _DocumentDetailScreenState();
}

class _DocumentDetailScreenState extends ConsumerState<DocumentDetailScreen> {
  bool busy = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final repo = ref.read(documentRepositoryProvider);
      if (repo is CachedDocumentRepository) {
        try {
          await repo.markBrowsed(widget.id);
          if (mounted) ref.invalidate(browsedProvider);
        } catch (_) {
          /* Reading a document is not blocked by recents. */
        }
      }
    });
  }

  Future<void> openFile(String id) async {
    setState(() => busy = true);
    try {
      await (ref.read(documentRepositoryProvider) as LiveDocumentRepository)
          .open(id);
      ref.read(documentsProvider.notifier).refreshRelated();
    } catch (e) {
      if (mounted) {
        notice(
          context,
          e is VaultFailure ? e.message : 'Couldn’t open the file.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> replaceFile() async {
    final file = await pickSource(context);
    if (file == null || !mounted) return;
    if (!await AppDialog.confirm(
      context,
      title: 'Replace this file?',
      message:
          'Metadata will stay the same. The previous file will be replaced.',
      confirmLabel: 'Replace file',
    )) {
      return;
    }
    if (!mounted) return;
    setState(() => busy = true);
    try {
      await ref.read(documentRepositoryProvider).replace(widget.id, file);
      ref.invalidate(documentsProvider);
      ref.invalidate(documentBytesProvider(widget.id));
      ref.read(documentsProvider.notifier).refreshRelated();
      if (mounted) {
        notice(
          context,
          ref.read(liveModeProvider)
              ? 'File replaced in Drive'
              : 'File replaced (demo)',
        );
      }
    } catch (_) {
      if (mounted) {
        notice(context, 'Couldn’t replace the file. Please try again.');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> moveToTrash(String id) async {
    if (await trashDocuments(context, ref, {id}) && mounted) {
      if (context.canPop()) {
        context.pop();
      } else {
        context.go('/documents');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final docAsync = ref.watch(documentProvider(widget.id));
    final doc = docAsync.valueOrNull;
    final live = ref.watch(liveModeProvider);
    return Scaffold(
      appBar: AppBar(
        title: const AppText('Document'),
        leading: IconButton(
          icon: const Icon(AppIcons.back),
          onPressed: () {
            HapticFeedback.lightImpact();
            if (context.canPop()) {
              context.pop();
            } else {
              context.go('/documents');
            }
          },
        ),
        actions: [
          if (doc != null && !doc.isDeleted) ...[
            AppIconButton(
              label: 'Edit details',
              icon: AppIcons.edit,
              onPressed: busy
                  ? null
                  : () => context.push('/document/${doc.id}/edit'),
            ),
            PopupMenuButton<String>(
              tooltip: context.tr('More actions'),
              enabled: !busy,
              icon: const Icon(Icons.more_vert_rounded),
              onSelected: (action) {
                if (action == 'open') {
                  openFile(doc.id);
                } else if (action == 'replace') {
                  replaceFile();
                } else if (action == 'trash') {
                  moveToTrash(doc.id);
                }
              },
              itemBuilder: (context) => [
                if (live)
                  const PopupMenuItem(
                    value: 'open',
                    child: ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: Icon(AppIcons.openInNew),
                      title: AppText('Open / download'),
                    ),
                  ),
                const PopupMenuItem(
                  value: 'replace',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    leading: Icon(AppIcons.refresh),
                    title: AppText('Replace file'),
                  ),
                ),
                const PopupMenuDivider(),
                PopupMenuItem(
                  value: 'trash',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    leading: Icon(
                      AppIcons.trash,
                      color: context.colors.error,
                    ),
                    title: AppText(
                      'Move to Trash',
                      style: context.dangerLabel,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.lg),
        child: AsyncPanel(
          value: docAsync,
          onRetry: () => ref.invalidate(documentsProvider),
          builder: (d) {
            if (d == null || d.isDeleted) {
              return EmptyState(
                title: 'Document unavailable',
                message: 'Look in Trash for recently deleted documents.',
                action: AppButton(
                  label: 'Open Trash',
                  secondary: true,
                  onPressed: () => context.push('/trash'),
                ),
              );
            }
            return ListView(
              physics: const BouncingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
              children: [
                if (live)
                  LiveFilePreview(document: d)
                else
                  DocumentThumbnail(document: d, large: true),
                const SizedBox(height: Space.md),
                Text(d.title, style: context.type.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                )),
                const SizedBox(height: Space.xs),
                Row(
                  children: [
                    ExpiryPill(document: d),
                    const SizedBox(width: Space.sm),
                    Expanded(
                      child: Text(
                        d.belongsTo,
                        style: context.mutedCaption,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: Space.md),
                // Primary CTA (Share with live progress) + clean secondary icon button for Open.
                Row(
                  children: [
                    Expanded(child: QuickShareButton(id: d.id, full: true)),
                    if (live) ...[
                      const SizedBox(width: Space.sm),
                      AppPress(
                        child: IconButton.outlined(
                          tooltip: context.tr('Open / download file'),
                          style: IconButton.styleFrom(
                            minimumSize: const Size(
                              Metrics.touch,
                              Metrics.touch,
                            ),
                            shape: const RoundedRectangleBorder(
                              borderRadius: Corners.card,
                            ),
                            side: BorderSide(
                              color: context.colors.outlineVariant,
                            ),
                          ),
                          icon: const Icon(AppIcons.openInNew),
                          onPressed: busy ? null : () => openFile(d.id),
                        ),
                      ),
                    ],
                  ],
                ),
                if (busy) ...[
                  const SizedBox(height: Space.sm),
                  const LinearProgressIndicator(),
                ],
                const SizedBox(height: Space.lg),
                AppCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SectionHeader('Details'),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: _Metadata(
                              'File type',
                              d.kind.name.toUpperCase(),
                            ),
                          ),
                          const SizedBox(width: Space.md),
                          Expanded(
                            child: _Metadata(
                              'Size',
                              bytesLabel(d.sizeBytes),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: Space.md),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: _Metadata(
                              'Uploaded',
                              dateLabel(d.uploadedAt),
                            ),
                          ),
                          const SizedBox(width: Space.md),
                          Expanded(
                            child: _Metadata(
                              'Renewal',
                              d.renewalRequired ? 'Required' : 'Not required',
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: Space.md),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: _Metadata('Belongs to', d.belongsTo),
                          ),
                          const SizedBox(width: Space.md),
                          Expanded(
                            child: _Metadata(
                              'Renewal date',
                              d.expiry != null
                                  ? dateLabel(d.expiry!)
                                  : '—',
                            ),
                          ),
                        ],
                      ),
                      if (d.tags.isNotEmpty) ...[
                        const SizedBox(height: Space.md),
                        AppText('Tags', style: context.mutedCaption),
                        const SizedBox(height: Space.xs),
                        Wrap(
                          spacing: Space.xs,
                          runSpacing: Space.xs,
                          children: d.tags
                              .map((t) => AppChip(label: t))
                              .toList(),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: Space.xl),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _Metadata extends StatelessWidget {
  const _Metadata(this.label, this.value);
  final String label, value;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      AppText(label, style: context.mutedCaption),
      const SizedBox(height: 2),
      AppText(
        value,
        style: context.type.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
      ),
    ],
  );
}
