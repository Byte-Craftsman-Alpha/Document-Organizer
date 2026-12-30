import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';
import '../../../app/bootstrap.dart';
import '../../../core/widgets/app_widgets.dart';
import '../../../core/widgets/document_tile.dart';
import '../../../core/utils/format.dart';
import '../../../data/cache/preview_cache.dart';
import '../../../data/drive/live_repositories.dart';
import '../../../domain/models/document.dart';
import '../../../domain/repositories/document_repository.dart';
import '../../documents/providers/document_providers.dart';
import '../../documents/widgets/live_file_preview.dart';
import '../providers/upload_queue.dart';
import '../widgets/source_sheet.dart';
import '../../../domain/repositories/live_capabilities.dart';

class DocumentFormScreen extends ConsumerWidget {
  const DocumentFormScreen({super.key, this.id, this.file});
  final String? id;
  final SelectedFile? file;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (id == null) return _DocumentForm(file: file);
    return Scaffold(
      appBar: AppBar(title: const AppText('Edit document')),
      body: AsyncPanel(
        value: ref.watch(documentProvider(id!)),
        onRetry: () => ref.invalidate(documentsProvider),
        builder: (d) => d == null || d.isDeleted
            ? const EmptyState(
                title: 'Document unavailable',
                message: 'It may have moved to Trash.',
              )
            : _DocumentForm(original: d),
      ),
    );
  }
}

class _DocumentForm extends ConsumerStatefulWidget {
  const _DocumentForm({this.original, this.file});
  final Document? original;
  final SelectedFile? file;
  @override
  ConsumerState<_DocumentForm> createState() => _DocumentFormState();
}

class _DocumentFormState extends ConsumerState<_DocumentForm> {
  final form = GlobalKey<FormState>();
  late final newDocumentId = 'doc-${const Uuid().v4()}';
  late final title = TextEditingController(
    text:
        widget.original?.title ??
        widget.file?.name.replaceFirst(RegExp(r'\.[^.]+$'), '') ??
        '',
  );
  late final owner = TextEditingController(
    text: widget.original?.belongsTo ?? '',
  );
  late final expiryText = TextEditingController(
    text: widget.original?.expiry == null
        ? ''
        : dateLabel(widget.original!.expiry!),
  );
  late final uploaded = widget.original?.uploadedAt ?? DateTime.now();
  late final tags = TextEditingController(
    text: widget.original?.tags.join(', ') ?? '',
  );
  late bool renewal = widget.original?.renewalRequired ?? false;
  late DateTime? expiry = widget.original?.expiry;
  bool busy = false, committed = false, initializedOwner = false;
  String? error;
  UploadQueueNotifier? _uploadQueue;

  @override
  void initState() {
    super.initState();
    _uploadQueue = ref.read(uploadQueueProvider.notifier);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // Default "Belongs to" to user's name or "Self" for new documents.
      if (widget.original == null && !initializedOwner) {
        initializedOwner = true;
        final conn = ref.read(accountConnectionProvider).valueOrNull;
        final defaultName = (conn?.name?.trim().isNotEmpty ?? false)
            ? conn!.name!.trim()
            : 'Self';
        if (owner.text.trim().isEmpty) {
          setState(() => owner.text = defaultName);
        }
      }
      // Stage preview/upload in background while user fills out details.
      if (widget.original == null && widget.file != null) {
        ref
            .read(uploadQueueProvider.notifier)
            .stage(newDocumentId, widget.file!);
      }
    });
  }

  @override
  void dispose() {
    if (widget.original == null && !committed && widget.file != null) {
      // Drop any staged preview/upload silently if the user backed out.
      _uploadQueue?.cancelStaging(newDocumentId);
    }
    title.dispose();
    owner.dispose();
    expiryText.dispose();
    tags.dispose();
    super.dispose();
  }

  Future<void> pickExpiry() async {
    final now = DateTime.now();
    final value = await showDatePicker(
      context: context,
      initialDate: expiry ?? now.add(const Duration(days: 365)),
      firstDate: DateTime(now.year - 20),
      lastDate: DateTime(now.year + 50),
    );
    if (value != null && mounted) {
      setState(() {
        expiry = value;
        expiryText.text = dateLabel(value);
      });
    }
  }

  Future<void> submit() async {
    if (!form.currentState!.validate()) return;
    final tagValues = tags.text
        .split(',')
        .map((v) => v.trim().toLowerCase())
        .where((v) => v.isNotEmpty)
        .toSet()
        .toList();
    final old = widget.original;
    final file = widget.file;
    final doc =
        old?.copyWith(
          title: title.text.trim(),
          belongsTo: owner.text.trim(),
          expiry: renewal ? expiry : null,
          renewalRequired: renewal,
          tags: tagValues,
        ) ??
        Document(
          id: newDocumentId,
          title: title.text.trim(),
          belongsTo: owner.text.trim(),
          kind: file!.kind,
          uploadedAt: uploaded,
          sizeBytes: file.sizeBytes,
          renewalRequired: renewal,
          tags: tagValues,
          expiry: renewal ? expiry : null,
        );

    if (old == null) {
      committed = true;
      ref.read(uploadQueueProvider.notifier).enqueue(doc, file!);
      if (mounted) {
        context.go('/documents');
      }
      return;
    }

    setState(() {
      busy = true;
      error = null;
    });
    final controller = ref.read(documentsProvider.notifier);
    final auth = ref.read(authRepositoryProvider);
    final operationOwner = auth is LiveAuthRepository
        ? auth.connection.vaultIdentity
        : null;
    try {
      await controller.save(doc);
      if (!mounted) return;
      notice(
        context,
        'Changes saved',
        undo: () async {
          if (auth is LiveAuthRepository &&
              auth.connection.vaultIdentity != operationOwner) {
            return;
          }
          try {
            await controller.save(old);
          } catch (_) {
            if (mounted) notice(context, 'Couldn’t undo. Please retry.');
          }
        },
      );
      if (mounted) context.pop();
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is VaultFailure
              ? e.message
              : 'Couldn’t save this document. Your form is still here; please try again.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget _selectedFileCard(BuildContext context, SelectedFile file) {
    final canPreview = file is PickedDocument && file.kind.isImage;
    final thumbW = Metrics.thumbnail;
    final cacheW = PreviewCache.cacheWidthFor(context, thumbW);
    return AppCard(
      padding: const EdgeInsets.all(Space.sm + 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Material(
            color: context.colors.surfaceContainer,
            borderRadius: Corners.thumb,
            clipBehavior: Clip.antiAlias,
            child: SizedBox(
              width: thumbW,
              height: thumbW,
              child: canPreview
                  ? Image.memory(
                      file.bytes,
                      cacheWidth: cacheW,
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                      errorBuilder: (_, _, _) =>
                          const Icon(AppIcons.image),
                    )
                  : Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          file.kind.isImage
                              ? AppIcons.image
                              : AppIcons.document,
                          color: context.colors.primary,
                        ),
                        Text(
                          file.kind.name.toUpperCase(),
                          style: context.type.labelSmall?.copyWith(
                            fontSize: 10,
                            color: context.tokens.muted,
                          ),
                        ),
                      ],
                    ),
            ),
          ),
          const SizedBox(width: Space.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  file.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.type.bodyLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                AppText(
                  '${bytesLabel(file.sizeBytes)} · ${file.kind.name.toUpperCase()} · Added ${dateLabel(uploaded)}',
                  style: context.mutedCaption,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.original == null && widget.file == null) {
      return AppPage(
        title: 'Add a document',
        children: [
          EmptyState(
            title: 'Choose a file first',
            message: 'A home for your important paperwork.',
            action: AppButton(
              label: 'Choose a source',
              onPressed: () => showSourceSheet(context),
            ),
          ),
        ],
      );
    }
    final suggestions =
        ref
            .watch(documentsProvider)
            .valueOrNull
            ?.map((d) => d.belongsTo)
            .toSet()
            .toList() ??
        <String>[];
    final body = Form(
      key: form,
      child: ListView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        padding: Space.page,
        children: [
          if (widget.original == null) ...[
            AppText(
              'A home for the important things.',
              style: context.type.displaySmall,
            ),
            const SizedBox(height: Space.md),
          ],
          if (widget.original != null) ...[
            if (ref.watch(liveModeProvider))
              LiveFilePreview(document: widget.original!, height: 170)
            else
              DocumentThumbnail(
                document: widget.original!,
                hero: false,
                large: true,
                height: 150,
              ),
            const SizedBox(height: Space.xs),
            AppText(
              '${widget.original!.kind.name.toUpperCase()} · ${bytesLabel(widget.original!.sizeBytes)} · Uploaded ${dateLabel(uploaded)}',
              style: context.mutedCaption,
            ),
          ] else
            _selectedFileCard(context, widget.file!),
          const SizedBox(height: Space.lg),
          AbsorbPointer(
            absorbing: busy,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AppTextField(
                  label: 'Document title *',
                  hint: 'Enter document title',
                  controller: title,
                  validator: (v) => (v?.trim().isEmpty ?? true)
                      ? 'A title is required.'
                      : null,
                ),
                const SizedBox(height: Space.md),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(
                        left: 2,
                        bottom: Space.xxs + 2,
                      ),
                      child: AppText(
                        'Belongs to *',
                        style: context.type.labelMedium?.copyWith(
                          color: context.tokens.muted,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    Autocomplete<String>(
                      key: ValueKey('owner-$initializedOwner'),
                      initialValue: TextEditingValue(text: owner.text),
                      optionsBuilder: (value) => suggestions.where(
                        (s) => s.toLowerCase().contains(
                          value.text.toLowerCase(),
                        ),
                      ),
                      onSelected: (v) => owner.text = v,
                      fieldViewBuilder:
                          (context, controller, focus, onSubmitted) =>
                              TextFormField(
                                controller: controller,
                                focusNode: focus,
                                onChanged: (v) => owner.text = v,
                                onFieldSubmitted: (_) => onSubmitted(),
                                decoration: InputDecoration(
                                  hintText: context.tr(
                                    'Person, vehicle or property',
                                  ),
                                ),
                                validator: (v) => (v?.trim().isEmpty ?? true)
                                    ? 'Tell us who or what this belongs to.'
                                    : null,
                              ),
                    ),
                  ],
                ),
                const SizedBox(height: Space.md),
                AppCard(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Space.xs,
                    vertical: Space.xxs,
                  ),
                  child: SwitchListTile(
                    title: const AppText('Renewal required?'),
                    subtitle: const AppText('Keep the expiry date in sight.'),
                    value: renewal,
                    onChanged: (v) => setState(() => renewal = v),
                  ),
                ),
                AnimatedSize(
                  duration: Motion.of(context, Motion.normal),
                  curve: Motion.enter,
                  child: renewal
                      ? Padding(
                          padding: const EdgeInsets.only(top: Space.md),
                          child: AppTextField(
                            label: 'Expiry date *',
                            hint: 'Choose expiry date',
                            controller: expiryText,
                            readOnly: true,
                            icon: AppIcons.calendar,
                            onTap: pickExpiry,
                            validator: (_) => renewal && expiry == null
                                ? 'Choose an expiry date.'
                                : null,
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
                const SizedBox(height: Space.md),
                AppTextField(
                  label: 'Tags (optional)',
                  hint: 'personal, renewal',
                  controller: tags,
                ),
              ],
            ),
          ),
          const SizedBox(height: Space.lg),
          if (error != null) ...[
            Text(error!, style: context.dangerLabel),
            const SizedBox(height: Space.md),
          ],
          if (busy) ...[
            const LinearProgressIndicator(),
            const SizedBox(height: Space.sm),
            AppText('Saving changes…', style: context.mutedCaption),
            const SizedBox(height: Space.md),
          ],
          AppButton(
            label: widget.original == null ? 'Add to vault' : 'Save changes',
            icon: AppIcons.check,
            onPressed: busy ? null : submit,
          ),
          const SizedBox(height: Space.md),
          AppText(
            ref.watch(liveModeProvider)
                ? 'Uploads queue in the background and go to your private Google Drive app folder.'
                : 'UI demo · Uploads queue locally in the background.',
            style: context.mutedCaption,
          ),
        ],
      ),
    );
    return PopScope(
      canPop: !busy,
      child: widget.original != null
          ? body
          : Scaffold(
              appBar: AppBar(title: const AppText('Add document')),
              body: SafeArea(child: body),
            ),
    );
  }
}
