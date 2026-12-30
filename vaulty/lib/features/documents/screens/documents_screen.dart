import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/app_widgets.dart';
import '../../../core/widgets/document_tile.dart';
import '../../../domain/models/document.dart';
import '../../../domain/models/search_filter.dart';
import '../../settings/providers/ui_preferences.dart';
import '../../upload/widgets/source_sheet.dart';
import '../providers/collection_providers.dart';
import '../providers/document_providers.dart';
import '../widgets/document_actions.dart';
import '../widgets/quick_share_button.dart';

class DocumentsScreen extends ConsumerStatefulWidget {
  const DocumentsScreen({super.key});
  @override
  ConsumerState<DocumentsScreen> createState() => _DocumentsScreenState();
}

class _DocumentsScreenState extends ConsumerState<DocumentsScreen>
    with SingleTickerProviderStateMixin {
  late final filterMotion = AnimationController(
    vsync: this,
    duration: Motion.normal,
    value: 1,
  );
  void animateChange() {
    filterMotion.duration = Motion.of(context, Motion.normal);
    filterMotion.forward(from: 0);
  }

  @override
  void dispose() {
    filterMotion.dispose();
    super.dispose();
  }

  bool refreshing = false;
  final selected = <String>{};
  final seen = <String>{};
  void toggle(String id) => setState(() {
    if (!selected.add(id)) selected.remove(id);
  });

  IconData _viewIcon(DocumentViewMode mode) => switch (mode) {
    DocumentViewMode.list => Icons.view_list_rounded,
    DocumentViewMode.tiles => Icons.view_agenda_outlined,
    DocumentViewMode.grid => AppIcons.grid,
    DocumentViewMode.compact => Icons.view_headline_rounded,
  };

  String _viewLabel(DocumentViewMode mode) => switch (mode) {
    DocumentViewMode.list => 'List',
    DocumentViewMode.tiles => 'Tiles',
    DocumentViewMode.grid => 'Grid',
    DocumentViewMode.compact => 'Compact',
  };

  @override
  Widget build(BuildContext context) {
    ref.listen(quickTypeProvider, (_, _) => animateChange());
    ref.listen(quickSortProvider, (_, _) => animateChange());
    final value = ref.watch(visibleDocumentsProvider);
    final kind = ref.watch(quickTypeProvider);
    final viewMode = ref.watch(uiPreferencesProvider).documentView;
    final query = ref.watch(quickQueryProvider);
    return Scaffold(
      appBar: AppBar(
        title: AppText(
          selected.isEmpty ? 'vaulty' : '${selected.length} selected',
        ),
        actions: [
          if (selected.isNotEmpty) ...[
            AppIconButton(
              label: 'Cancel selection',
              icon: AppIcons.close,
              onPressed: () => setState(selected.clear),
            ),
            AppIconButton(
              label: 'Move selected to Trash',
              icon: AppIcons.trash,
              onPressed: () async {
                await trashDocuments(context, ref, Set.of(selected));
                if (mounted) setState(selected.clear);
              },
            ),
          ] else
            AppIconButton(
              label: 'Advanced search',
              icon: AppIcons.search,
              onPressed: () => context.push('/search'),
            ),
        ],
      ),
      body: FadeTransition(
        opacity: filterMotion,
        child: SafeArea(
          top: false,
          child: RefreshIndicator.noSpinner(
            onRefresh: () async {
              setState(() => refreshing = true);
              try {
                await ref.read(documentsProvider.notifier).refresh();
              } finally {
                if (mounted) setState(() => refreshing = false);
              }
            },
            child: CustomScrollView(
              physics: const BouncingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(
                    Space.lg,
                    Space.md,
                    Space.lg,
                    Space.sm,
                  ),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        AppText(
                          'Your documents',
                          style: context.type.displaySmall,
                        ),
                        const SizedBox(height: Space.xxs),
                        AppText(
                          'The important things, all together.',
                          style: context.mutedBody,
                        ),
                        const SizedBox(height: Space.md),
                        AppTextField(
                          label: 'Find a document',
                          hint: 'Filter by title, owner, or tag…',
                          showLabel: false,
                          icon: AppIcons.search,
                          onChanged: (v) =>
                              ref.read(quickQueryProvider.notifier).state = v,
                        ),
                        const SizedBox(height: Space.sm),
                        SingleChildScrollView(
                          physics: const BouncingScrollPhysics(),
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              AppChip(
                                label: 'All files',
                                selected: kind == null,
                                onTap: () =>
                                    ref.read(quickTypeProvider.notifier).state =
                                        null,
                              ),
                              for (final k in FileKind.values)
                                Padding(
                                  padding: const EdgeInsets.only(
                                    left: Space.xs,
                                  ),
                                  child: AppChip(
                                    label: k.name.toUpperCase(),
                                    selected: kind == k,
                                    onTap: () =>
                                        ref
                                                .read(
                                                  quickTypeProvider.notifier,
                                                )
                                                .state =
                                            k,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(height: Space.xs),
                        Row(
                          children: [
                            Expanded(
                              child: AppText(
                                '${value.valueOrNull?.length ?? '—'} ${(value.valueOrNull?.length ?? 0) == 1 ? 'document' : 'documents'}',
                                style: context.mutedCaption,
                              ),
                            ),
                            AppPress(
                              child: PopupMenuButton<DocumentSort>(
                                tooltip: context.tr('Sort documents'),
                                icon: const Icon(AppIcons.sort),
                                onSelected: (s) =>
                                    ref.read(quickSortProvider.notifier).state =
                                        s,
                                itemBuilder: (_) => DocumentSort.values
                                    .map(
                                      (s) => PopupMenuItem(
                                        value: s,
                                        child: AppText('By ${s.name}'),
                                      ),
                                    )
                                    .toList(),
                              ),
                            ),
                            AppPress(
                              child: PopupMenuButton<DocumentViewMode>(
                                tooltip: context.tr('Change layout'),
                                icon: Icon(_viewIcon(viewMode)),
                                onSelected: (mode) {
                                  HapticFeedback.selectionClick();
                                  animateChange();
                                  ref
                                      .read(uiPreferencesProvider.notifier)
                                      .save(documentView: mode);
                                },
                                itemBuilder: (_) => DocumentViewMode.values
                                    .map(
                                      (mode) => PopupMenuItem(
                                        value: mode,
                                        child: Row(
                                          children: [
                                            Icon(
                                              _viewIcon(mode),
                                              size: 18,
                                              color: mode == viewMode
                                                  ? context.colors.primary
                                                  : context.tokens.muted,
                                            ),
                                            const SizedBox(width: Space.sm),
                                            AppText(_viewLabel(mode)),
                                          ],
                                        ),
                                      ),
                                    )
                                    .toList(),
                              ),
                            ),
                          ],
                        ),
                        if (refreshing) const SkeletonBox(height: Metrics.bar),
                      ],
                    ),
                  ),
                ),
                value.when(
                  skipLoadingOnRefresh: false,
                  loading: () => const SliverPadding(
                    padding: Space.page,
                    sliver: SliverToBoxAdapter(child: LoadingList()),
                  ),
                  error: (_, _) => SliverPadding(
                    padding: Space.page,
                    sliver: SliverToBoxAdapter(
                      child: EmptyState(
                        title: 'Couldn’t open your collection',
                        message: 'Try again. Your documents haven’t changed.',
                        action: AppButton(
                          label: 'Try again',
                          onPressed: () => ref.invalidate(documentsProvider),
                        ),
                      ),
                    ),
                  ),
                  data: (docs) {
                    if (docs.isEmpty) {
                      return SliverPadding(
                        padding: Space.page,
                        sliver: SliverToBoxAdapter(
                          child: EmptyState(
                            title: 'A little room for something important',
                            message: 'Add a document, or adjust your filters.',
                            action: AppButton(
                              label: 'Add document',
                              icon: AppIcons.add,
                              onPressed: () => showSourceSheet(context),
                            ),
                          ),
                        ),
                      );
                    }

                    Widget wrapSwipe(Document d, Widget child) => Dismissible(
                      key: ValueKey('swipe-${d.id}'),
                      dismissThresholds: const {
                        DismissDirection.startToEnd: 0.28,
                        DismissDirection.endToStart: 0.28,
                      },
                      movementDuration: Motion.normal,
                      background: const _SwipeBackground(share: true),
                      secondaryBackground: const _SwipeBackground(share: false),
                      confirmDismiss: (direction) async {
                        HapticFeedback.mediumImpact();
                        if (direction == DismissDirection.startToEnd) {
                          await quickShare(context, ref, d.id);
                        } else {
                          await trashDocuments(context, ref, {d.id});
                        }
                        return false;
                      },
                      child: child,
                    );

                    Widget buildItem(BuildContext context, int i) {
                      final d = docs[i];
                      final firstAppearance = seen.add(d.id);
                      final isSelected = selected.contains(d.id);
                      void onTap() => selected.isEmpty
                          ? context.push('/document/${d.id}')
                          : toggle(d.id);

                      final Widget tile = switch (viewMode) {
                        DocumentViewMode.grid => _GridCard(
                          document: d,
                          selected: isSelected,
                          onTap: onTap,
                          onLongPress: () => toggle(d.id),
                          trailing: selected.isEmpty
                              ? QuickShareButton(id: d.id)
                              : Icon(
                                  AppIcons.check,
                                  color: context.colors.primary,
                                ),
                        ),
                        DocumentViewMode.tiles => wrapSwipe(
                          d,
                          _FeatureTileCard(
                            document: d,
                            selected: isSelected,
                            query: query,
                            onTap: onTap,
                            onLongPress: () => toggle(d.id),
                            trailing: selected.isEmpty
                                ? QuickShareButton(id: d.id)
                                : null,
                          ),
                        ),
                        DocumentViewMode.compact => wrapSwipe(
                          d,
                          DocumentTile(
                            document: d,
                            compact: true,
                            trailing: selected.isEmpty
                                ? QuickShareButton(id: d.id)
                                : null,
                            selected: isSelected,
                            query: query,
                            onTap: onTap,
                            onLongPress: () => toggle(d.id),
                          ),
                        ),
                        DocumentViewMode.list => wrapSwipe(
                          d,
                          DocumentTile(
                            document: d,
                            trailing: selected.isEmpty
                                ? QuickShareButton(id: d.id)
                                : null,
                            selected: isSelected,
                            query: query,
                            onTap: onTap,
                            onLongPress: () => toggle(d.id),
                          ),
                        ),
                      };

                      return Padding(
                        padding: EdgeInsets.only(
                          bottom: viewMode == DocumentViewMode.compact
                              ? Space.xs
                              : Space.sm,
                        ),
                        child: Reveal(
                          key: ValueKey('reveal-${d.id}'),
                          index: firstAppearance ? i : 0,
                          animate: firstAppearance,
                          child: tile,
                        ),
                      );
                    }

                    return SliverPadding(
                      padding: const EdgeInsets.symmetric(horizontal: Space.lg),
                      sliver: SliverLayoutBuilder(
                        builder: (context, constraints) =>
                            viewMode == DocumentViewMode.grid &&
                                constraints.crossAxisExtent >=
                                    Metrics.gridBreakpoint
                            ? SliverGrid.builder(
                                itemCount: docs.length,
                                gridDelegate:
                                    SliverGridDelegateWithFixedCrossAxisCount(
                                      crossAxisCount: 2,
                                      mainAxisExtent:
                                          Metrics.gridExtent *
                                          MediaQuery.textScalerOf(
                                            context,
                                          ).scale(1),
                                      crossAxisSpacing: Space.sm,
                                    ),
                                itemBuilder: buildItem,
                              )
                            : SliverList.builder(
                                itemCount: docs.length,
                                itemBuilder: buildItem,
                              ),
                      ),
                    );
                  },
                ),
                const SliverToBoxAdapter(child: SizedBox(height: Space.xl * 2)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _GridCard extends StatelessWidget {
  const _GridCard({
    required this.document,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    required this.trailing,
  });
  final Document document;
  final bool selected;
  final VoidCallback onTap, onLongPress;
  final Widget trailing;
  @override
  Widget build(BuildContext context) => AppPress(
    child: Card(
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: Corners.card,
        side: selected
            ? BorderSide(color: context.colors.primary, width: 1.5)
            : BorderSide(
                color: context.colors.outlineVariant.withValues(alpha: 0.55),
              ),
      ),
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  DocumentThumbnail(
                    document: document,
                    hero: true,
                    width: double.infinity,
                    height: double.infinity,
                  ),
                  Positioned(
                    top: Space.xs,
                    right: Space.xs,
                    child: Material(
                      color: context.colors.surface.withValues(alpha: 0.85),
                      borderRadius: Corners.pill,
                      child: trailing,
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(Space.sm),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    document.title,
                    style: context.type.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${document.belongsTo} · ${bytesLabel(document.sizeBytes)}',
                    style: context.mutedCaption,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: Space.xs - 2),
                  ExpiryPill(document: document),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _FeatureTileCard extends StatelessWidget {
  const _FeatureTileCard({
    required this.document,
    required this.selected,
    required this.query,
    required this.onTap,
    required this.onLongPress,
    this.trailing,
  });
  final Document document;
  final bool selected;
  final String query;
  final VoidCallback onTap, onLongPress;
  final Widget? trailing;
  @override
  Widget build(BuildContext context) => AppPress(
    child: Card(
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: Corners.card,
        side: selected
            ? BorderSide(color: context.colors.primary, width: 1.5)
            : BorderSide(
                color: context.colors.outlineVariant.withValues(alpha: 0.55),
              ),
      ),
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DocumentThumbnail(
              document: document,
              hero: true,
              width: double.infinity,
              height: 124,
            ),
            Padding(
              padding: const EdgeInsets.all(Space.sm + 2),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        HighlightedText(
                          document.title,
                          query: query,
                          maxLines: 2,
                          style: context.type.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${document.belongsTo} · ${document.kind.name.toUpperCase()} · ${bytesLabel(document.sizeBytes)}',
                          style: context.mutedCaption,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: Space.xs),
                        ExpiryPill(document: document),
                      ],
                    ),
                  ),
                  ?trailing,
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _SwipeBackground extends StatelessWidget {
  const _SwipeBackground({required this.share});
  final bool share;
  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = share
        ? (isDark ? const Color(0xFF284637) : const Color(0xFFD9F0E3))
        : (isDark ? const Color(0xFF5A2A27) : const Color(0xFFF9D7D4));
    final fg = share
        ? (isDark ? const Color(0xFF9DE0BE) : const Color(0xFF1D5C3C))
        : (isDark ? const Color(0xFFFFB4AC) : const Color(0xFF8C2620));
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 1),
      padding: const EdgeInsets.symmetric(horizontal: Space.lg),
      alignment: share ? Alignment.centerLeft : Alignment.centerRight,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: Corners.card,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!share) ...[
            Text(
              'Trash',
              style: context.type.labelLarge?.copyWith(color: fg),
            ),
            const SizedBox(width: Space.xs),
          ],
          Icon(
            share ? AppIcons.share : AppIcons.trash,
            semanticLabel: share ? 'Share' : 'Move to Trash',
            color: fg,
          ),
          if (share) ...[
            const SizedBox(width: Space.xs),
            Text(
              'Share',
              style: context.type.labelLarge?.copyWith(color: fg),
            ),
          ],
        ],
      ),
    );
  }
}
