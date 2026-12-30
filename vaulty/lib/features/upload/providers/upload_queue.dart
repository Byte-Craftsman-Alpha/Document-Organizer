import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../app/bootstrap.dart';
import '../../../data/cache/preview_cache.dart';
import '../../../data/drive/live_repositories.dart';
import '../../../domain/models/document.dart';
import '../../../domain/repositories/document_repository.dart';
import '../../../domain/repositories/live_capabilities.dart';
import '../../documents/providers/document_providers.dart';

enum UploadStatus { staging, queued, uploading, completed, failed, cancelled }

class UploadItem {
  const UploadItem({
    required this.id,
    required this.document,
    required this.file,
    required this.status,
    this.progress = 0,
    this.error,
    required this.updatedAt,
  });
  final String id;
  final Document document;
  final SelectedFile file;
  final UploadStatus status;
  final double progress;
  final String? error;
  final DateTime updatedAt;

  bool get isActive =>
      status == UploadStatus.queued || status == UploadStatus.uploading;
  bool get isFailed => status == UploadStatus.failed;
  bool get isDone => status == UploadStatus.completed;

  UploadItem copyWith({
    Document? document,
    UploadStatus? status,
    double? progress,
    String? error,
    bool clearError = false,
  }) => UploadItem(
    id: id,
    document: document ?? this.document,
    file: file,
    status: status ?? this.status,
    progress: progress ?? this.progress,
    error: clearError ? null : (error ?? this.error),
    updatedAt: DateTime.now(),
  );
}

final uploadQueueProvider =
    StateNotifierProvider<UploadQueueNotifier, List<UploadItem>>(
      (ref) => UploadQueueNotifier(ref),
    );

class UploadQueueNotifier extends StateNotifier<List<UploadItem>> {
  UploadQueueNotifier(this.ref) : super(const []);
  final Ref ref;
  final _subscriptions = <String, StreamSubscription<double>>{};
  final _dismissTimers = <String, Timer>{};
  final _stagedIds = <String>{};

  void _update(String id, UploadItem Function(UploadItem) fn) {
    state = [
      for (final item in state)
        if (item.id == id) fn(item) else item,
    ];
  }

  /// Caches selected image bytes immediately so previews show instantaneously everywhere.
  void _cachePreview(Document doc, SelectedFile file) {
    if (file is PickedDocument && doc.kind.isImage) {
      PreviewCache.instance.put(
        '${doc.id}::${doc.modifiedAt?.millisecondsSinceEpoch ?? 0}',
        file.bytes,
      );
    }
  }

  /// Prepares a speculative staging entry while the user fills out the form.
  /// If the user cancels or navigates back, call [cancelStaging] to drop it cleanly.
  void stage(String docId, SelectedFile file) {
    _stagedIds.add(docId);
    if (file is PickedDocument && file.kind.isImage) {
      PreviewCache.instance.put('$docId::0', file.bytes);
    }
  }

  /// Drops any staged preview/upload if the user backs out before clicking "Add to vault".
  Future<void> cancelStaging(String docId) async {
    _stagedIds.remove(docId);
    PreviewCache.instance.remove('$docId::0');
    await _subscriptions.remove(docId)?.cancel();
    _dismissTimers.remove(docId)?.cancel();
    // If it was somehow added to state while staging, remove silently.
    state = [
      for (final item in state)
        if (item.id != docId) item,
    ];
  }

  /// Queues a document for background upload and immediately returns so the UI can navigate back.
  void enqueue(Document doc, SelectedFile file) {
    _stagedIds.remove(doc.id);
    _dismissTimers.remove(doc.id)?.cancel();
    _cachePreview(doc, file);

    final existing = state.any((e) => e.id == doc.id);
    if (existing) {
      _update(
        doc.id,
        (i) => i.copyWith(
          document: doc,
          status: UploadStatus.queued,
          progress: 0,
          clearError: true,
        ),
      );
    } else {
      state = [
        UploadItem(
          id: doc.id,
          document: doc,
          file: file,
          status: UploadStatus.queued,
          updatedAt: DateTime.now(),
        ),
        ...state,
      ];
    }
    _startNext();
  }

  /// Queues multiple documents in a single batch.
  void enqueueAll(List<(Document, SelectedFile)> items) {
    for (final (doc, file) in items) {
      enqueue(doc, file);
    }
  }

  void _startNext() {
    // Allow up to 2 concurrent uploads for snappy multi-file throughput.
    final activeCount =
        state.where((e) => e.status == UploadStatus.uploading).length;
    if (activeCount >= 2) return;
    final next = state
        .where((e) => e.status == UploadStatus.queued)
        .cast<UploadItem?>()
        .firstWhere((_) => true, orElse: () => null);
    if (next == null) return;
    _runUpload(next);
  }

  void _runUpload(UploadItem item) {
    _update(
      item.id,
      (i) => i.copyWith(
        status: UploadStatus.uploading,
        progress: 0.05,
        clearError: true,
      ),
    );
    final repo = ref.read(documentRepositoryProvider);
    final auth = ref.read(authRepositoryProvider);
    final startOwner =
        auth is LiveAuthRepository ? auth.connection.vaultIdentity : null;

    _subscriptions[item.id]?.cancel();
    _subscriptions[item.id] = repo
        .upload(item.document, item.file)
        .listen(
          (progress) {
            if (!mounted) return;
            _update(
              item.id,
              (i) => i.copyWith(
                status: UploadStatus.uploading,
                progress: progress.clamp(0.05, 0.99),
              ),
            );
          },
          onError: (Object error) {
            _subscriptions.remove(item.id);
            if (!mounted) return;
            final message = error is VaultFailure
                ? error.message
                : 'Upload failed. Tap retry to try again.';
            _update(
              item.id,
              (i) => i.copyWith(status: UploadStatus.failed, error: message),
            );
            _startNext();
          },
          onDone: () {
            _subscriptions.remove(item.id);
            if (!mounted) return;
            if (auth is LiveAuthRepository &&
                auth.connection.vaultIdentity != startOwner) {
              dismiss(item.id);
              return;
            }
            _update(
              item.id,
              (i) => i.copyWith(
                status: UploadStatus.completed,
                progress: 1.0,
                clearError: true,
              ),
            );
            ref.invalidate(documentsProvider);
            ref.read(documentsProvider.notifier).refreshRelated();
            _dismissTimers[item.id] = Timer(const Duration(seconds: 4), () {
              if (mounted) dismiss(item.id);
            });
            _startNext();
          },
          cancelOnError: true,
        );
  }

  void retry(String id) {
    final item = state
        .where((e) => e.id == id)
        .cast<UploadItem?>()
        .firstWhere((_) => true, orElse: () => null);
    if (item == null) return;
    _dismissTimers.remove(id)?.cancel();
    _update(
      id,
      (i) => i.copyWith(
        status: UploadStatus.queued,
        progress: 0,
        clearError: true,
      ),
    );
    _startNext();
  }

  void cancel(String id) {
    _subscriptions.remove(id)?.cancel();
    _dismissTimers.remove(id)?.cancel();
    _update(id, (i) => i.copyWith(status: UploadStatus.cancelled));
    state = [
      for (final item in state)
        if (item.id != id) item,
    ];
    _startNext();
  }

  void dismiss(String id) {
    _dismissTimers.remove(id)?.cancel();
    state = [
      for (final item in state)
        if (item.id != id) item,
    ];
  }

  void clearCompleted() {
    for (final item in state.where((e) => e.isDone)) {
      _dismissTimers.remove(item.id)?.cancel();
    }
    state = [
      for (final item in state)
        if (!item.isDone) item,
    ];
  }

  @override
  void dispose() {
    for (final sub in _subscriptions.values) {
      sub.cancel();
    }
    for (final t in _dismissTimers.values) {
      t.cancel();
    }
    super.dispose();
  }
}
