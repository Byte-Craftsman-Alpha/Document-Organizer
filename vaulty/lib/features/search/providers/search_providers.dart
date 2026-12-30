import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../app/bootstrap.dart';
import '../../../domain/models/document.dart';
import '../../../domain/models/search_filter.dart';
import '../../documents/providers/document_providers.dart';
import '../../share/providers/share_providers.dart';

final searchQueryProvider = StateProvider<String>((ref) => '');
final searchFilterProvider = StateProvider<SearchFilter>(
  (ref) => const SearchFilter(),
);

/// Fast in-memory cached search results when no share-only filter requires a repo call.
final searchResultsProvider = FutureProvider<List<Document>>((ref) async {
  final docsAsync = ref.watch(documentsProvider);
  final query = ref.watch(searchQueryProvider).trim().toLowerCase();
  final filter = ref.watch(searchFilterProvider);

  // Instant path: filter directly against cached in-memory documents.
  if (docsAsync.hasError && filter.shared == null) {
    throw docsAsync.error!;
  }
  final docs = docsAsync.valueOrNull;
  if (docs != null && filter.shared == null) {
    final results = docs.where((d) {
      if (d.isDeleted) return false;
      if (query.isNotEmpty) {
        final match =
            d.title.toLowerCase().contains(query) ||
            d.belongsTo.toLowerCase().contains(query) ||
            d.kind.name.toLowerCase().contains(query) ||
            d.tags.any((t) => t.toLowerCase().contains(query));
        if (!match) return false;
      }
      if (filter.kind != null && d.kind != filter.kind) return false;
      if (filter.belongsTo != null && d.belongsTo != filter.belongsTo) {
        return false;
      }
      if (filter.renewal != null && d.renewalRequired != filter.renewal) {
        return false;
      }
      if (filter.uploadFrom != null && d.uploadedAt.isBefore(filter.uploadFrom!)) {
        return false;
      }
      if (filter.uploadTo != null && d.uploadedAt.isAfter(filter.uploadTo!)) {
        return false;
      }
      if (filter.expiryFrom != null &&
          (d.expiry == null || d.expiry!.isBefore(filter.expiryFrom!))) {
        return false;
      }
      if (filter.expiryTo != null &&
          (d.expiry == null || d.expiry!.isAfter(filter.expiryTo!))) {
        return false;
      }
      if (filter.minBytes != null && d.sizeBytes < filter.minBytes!) {
        return false;
      }
      if (filter.maxBytes != null && d.sizeBytes > filter.maxBytes!) {
        return false;
      }
      if (filter.tags.isNotEmpty &&
          !filter.tags.every((t) => d.tags.contains(t))) {
        return false;
      }
      return true;
    }).toList();

    switch (filter.sort) {
      case DocumentSort.newest:
        results.sort((a, b) => b.uploadedAt.compareTo(a.uploadedAt));
      case DocumentSort.expiry:
        results.sort((a, b) {
          if (a.expiry == null && b.expiry == null) return 0;
          if (a.expiry == null) return 1;
          if (b.expiry == null) return -1;
          return a.expiry!.compareTo(b.expiry!);
        });
      case DocumentSort.title:
        results.sort(
          (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
        );
      case DocumentSort.size:
        results.sort((a, b) => b.sizeBytes.compareTo(a.sizeBytes));
    }
    return results;
  }

  ref.watch(sharesProvider);
  return ref.watch(searchRepositoryProvider).search(query, filter);
});

final recentSearchesProvider = FutureProvider((ref) {
  ref.watch(vaultIdentityProvider);
  return ref.watch(searchRepositoryProvider).recent();
});
final savedSearchesProvider = FutureProvider((ref) {
  ref.watch(vaultIdentityProvider);
  return ref.watch(searchRepositoryProvider).saved();
});
final ownerSuggestionsProvider = Provider(
  (ref) =>
      (ref.watch(documentsProvider).valueOrNull ?? [])
          .where((d) => !d.isDeleted)
          .map((d) => d.belongsTo)
          .toSet()
          .toList()
        ..sort(),
);

/// Dynamic search suggestions synthesized from cached docs + recent searches.
final searchSuggestionsProvider = Provider<List<String>>((ref) {
  final query = ref.watch(searchQueryProvider).trim().toLowerCase();
  final docs = (ref.watch(documentsProvider).valueOrNull ?? [])
      .where((d) => !d.isDeleted);
  final recents = ref.watch(recentSearchesProvider).valueOrNull ?? const [];

  final pool = <String>{
    ...recents,
    for (final d in docs) ...[
      d.belongsTo,
      ...d.tags,
      d.kind.name.toUpperCase(),
    ],
  };

  if (query.isEmpty) {
    return pool.take(8).toList();
  }
  return pool
      .where((s) => s.toLowerCase().contains(query) && s.toLowerCase() != query)
      .take(6)
      .toList();
});
