import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../app/bootstrap.dart';
import '../../../core/widgets/app_widgets.dart';
import '../../../core/widgets/document_tile.dart';
import '../../../domain/models/search_filter.dart';
import '../../documents/widgets/quick_share_button.dart';
import '../providers/search_providers.dart';
import '../widgets/advanced_search_sheet.dart';

class SearchScreen extends ConsumerStatefulWidget {
  const SearchScreen({super.key});
  @override
  ConsumerState<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends ConsumerState<SearchScreen> {
  late final text = TextEditingController(text: ref.read(searchQueryProvider));
  Timer? debounce;
  @override
  void dispose() {
    debounce?.cancel();
    text.dispose();
    super.dispose();
  }

  void change(String q) {
    debounce?.cancel();
    // Instant local feedback with tiny debounce to avoid unnecessary rebuilds.
    debounce = Timer(const Duration(milliseconds: 90), () {
      ref.read(searchQueryProvider.notifier).state = q;
    });
  }

  void search(String q) {
    debounce?.cancel();
    text.text = q;
    text.selection = TextSelection.collapsed(offset: q.length);
    ref.read(searchQueryProvider.notifier).state = q;
    if (q.trim().isNotEmpty) remember(q.trim());
  }

  Future<void> remember(String q) async {
    if (q.trim().isEmpty) return;
    try {
      await ref.read(searchRepositoryProvider).remember(q.trim());
      if (mounted) ref.invalidate(recentSearchesProvider);
    } catch (_) {
      if (mounted) notice(context, 'Couldn’t remember this search.');
    }
  }

  Future<void> advanced() async {
    final filter = await AppBottomSheet.show<SearchFilter>(
      context,
      AdvancedSearchSheet(initial: ref.read(searchFilterProvider)),
    );
    if (filter != null && mounted) {
      ref.read(searchFilterProvider.notifier).state = filter;
    }
  }

  Future<void> save() async {
    final controller = TextEditingController(
      text: text.text.isEmpty ? 'My search' : text.text,
    );
    final name = await showAppDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const AppText('Save this search'),
        content: AppTextField(label: 'Search name', controller: controller),
        actions: [
          AppTextButton(
            onPressed: () => Navigator.pop(context),
            child: const AppText('Cancel'),
          ),
          AppButton(
            label: 'Save search',
            onPressed: () {
              if (controller.text.trim().isNotEmpty) {
                Navigator.pop(context, controller.text.trim());
              }
            },
          ),
        ],
      ),
    );
    Future<void>.delayed(Motion.page, controller.dispose);
    if (name == null || !mounted) return;
    try {
      await ref
          .read(searchRepositoryProvider)
          .save(SavedSearch(name, text.text, ref.read(searchFilterProvider)));
      ref.invalidate(savedSearchesProvider);
      if (mounted) notice(context, 'Search saved');
    } catch (_) {
      if (mounted) notice(context, 'Couldn’t save the search. Please retry.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final filter = ref.watch(searchFilterProvider);
    final query = ref.watch(searchQueryProvider);
    final result = ref.watch(searchResultsProvider);
    final suggestions = ref.watch(searchSuggestionsProvider);
    final recent = ref.watch(recentSearchesProvider).valueOrNull ?? const [];
    final saved = ref.watch(savedSearchesProvider).valueOrNull ?? const [];

    return Scaffold(
      appBar: AppBar(
        title: const AppText('Search your vault'),
        actions: [
          AppIconButton(
            label: 'Save current search',
            icon: AppIcons.copy,
            onPressed: save,
          ),
          AppIconButton(
            label: 'Advanced filters',
            icon: AppIcons.settings,
            onPressed: advanced,
          ),
        ],
      ),
      body: CustomScrollView(
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(
              Space.lg,
              Space.sm,
              Space.lg,
              Space.md,
            ),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  AppTextField(
                    label: 'Title, person or tag',
                    hint: 'Search title, owner, type or tag…',
                    showLabel: false,
                    controller: text,
                    icon: AppIcons.search,
                    autofocus: false,
                    onChanged: change,
                    onSubmitted: search,
                    suffix: text.text.isNotEmpty
                        ? IconButton(
                            tooltip: 'Clear',
                            icon: const Icon(AppIcons.close, size: 18),
                            onPressed: () {
                              text.clear();
                              search('');
                            },
                          )
                        : null,
                  ),
                  if (filter.labels.isNotEmpty) ...[
                    const SizedBox(height: Space.sm),
                    Wrap(
                      spacing: Space.xs,
                      runSpacing: Space.xs,
                      children: filter.labels.entries
                          .map(
                            (e) => AppChip(
                              label: e.value,
                              onDeleted: () =>
                                  ref
                                      .read(searchFilterProvider.notifier)
                                      .state = filter.without(
                                    e.key,
                                  ),
                            ),
                          )
                          .toList(),
                    ),
                  ],
                  if (suggestions.isNotEmpty) ...[
                    const SizedBox(height: Space.md),
                    AppText(
                      query.isEmpty ? 'Suggestions' : 'Matching suggestions',
                      style: context.mutedCaption,
                    ),
                    const SizedBox(height: Space.xs),
                    SingleChildScrollView(
                      physics: const BouncingScrollPhysics(),
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final s in suggestions)
                            Padding(
                              padding: const EdgeInsets.only(right: Space.xs),
                              child: AppChip(label: s, onTap: () => search(s)),
                            ),
                        ],
                      ),
                    ),
                  ],
                  if (saved.isNotEmpty && query.isEmpty) ...[
                    const SizedBox(height: Space.md),
                    const SectionHeader('Saved searches'),
                    Wrap(
                      spacing: Space.xs,
                      runSpacing: Space.xs,
                      children: saved
                          .map(
                            (s) => AppChip(
                              label: s.name,
                              onTap: () {
                                ref.read(searchFilterProvider.notifier).state =
                                    s.filter;
                                search(s.query);
                              },
                            ),
                          )
                          .toList(),
                    ),
                  ],
                  if (recent.isNotEmpty && query.isEmpty) ...[
                    const SizedBox(height: Space.md),
                    const SectionHeader('Recent searches'),
                    Wrap(
                      spacing: Space.xs,
                      runSpacing: Space.xs,
                      children: recent
                          .map((q) => AppChip(label: q, onTap: () => search(q)))
                          .toList(),
                    ),
                  ],
                  const SizedBox(height: Space.md),
                  AppText(
                    '${result.valueOrNull?.length ?? '…'} ${(result.valueOrNull?.length ?? 0) == 1 ? 'result' : 'results'}',
                    style: context.type.titleSmall?.copyWith(
                      color: context.tokens.muted,
                    ),
                  ),
                ],
              ),
            ),
          ),
          result.when(
            skipLoadingOnRefresh: false,
            loading: () => const SliverPadding(
              padding: Space.page,
              sliver: SliverToBoxAdapter(child: LoadingList()),
            ),
            error: (_, _) => SliverPadding(
              padding: Space.page,
              sliver: SliverToBoxAdapter(
                child: EmptyState(
                  title: 'Search needs another try',
                  message: 'Your query and filters are saved here.',
                  action: AppButton(
                    label: 'Try again',
                    onPressed: () => ref.invalidate(searchResultsProvider),
                  ),
                ),
              ),
            ),
            data: (docs) => docs.isEmpty
                ? const SliverPadding(
                    padding: Space.page,
                    sliver: SliverToBoxAdapter(
                      child: EmptyState(
                        title: 'No matches, yet',
                        message: 'Try a different name or remove a filter.',
                        icon: AppIcons.searchOff,
                      ),
                    ),
                  )
                : SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: Space.lg),
                    sliver: SliverList.builder(
                      itemCount: docs.length,
                      itemBuilder: (context, index) => Padding(
                        padding: const EdgeInsets.only(bottom: Space.sm),
                        child: DocumentTile(
                          document: docs[index],
                          trailing: QuickShareButton(id: docs[index].id),
                          query: query,
                          onTap: () {
                            remember(query);
                            context.push('/document/${docs[index].id}');
                          },
                        ),
                      ),
                    ),
                  ),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: Space.xl)),
        ],
      ),
    );
  }
}
