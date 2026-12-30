import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../app/bootstrap.dart';
import '../../../core/widgets/app_widgets.dart';
import '../../../data/cache/preview_cache.dart';
import '../../../data/device/incoming_share.dart';
import '../../../domain/models/document.dart';
import '../../../domain/repositories/live_capabilities.dart';
import '../providers/document_providers.dart';

String _cacheKey(String id, DateTime? modified) =>
    '$id::${modified?.millisecondsSinceEpoch ?? 0}';

final documentBytesProvider = FutureProvider.autoDispose
    .family<DocumentBytes, String>((ref, id) async {
      ref.watch(vaultIdentityProvider);
      final modified = ref.watch(
        documentProvider(id).select((value) => value.valueOrNull?.modifiedAt),
      );
      final repo = ref.watch(documentRepositoryProvider) as LiveDocumentRepository;
      final file = await repo.read(id);
      PreviewCache.instance.put(_cacheKey(id, modified), file.bytes);
      return file;
    });

final pdfPreviewProvider = FutureProvider.autoDispose.family<Uint8List, String>(
  (ref, id) async {
    final modified = ref.watch(
      documentProvider(id).select((value) => value.valueOrNull?.modifiedAt),
    );
    final pdfKey = 'pdf::${_cacheKey(id, modified)}';
    final cached = await PreviewCache.instance.load(pdfKey);
    if (cached != null) return cached;
    final file = await ref.watch(documentBytesProvider(id).future);
    if (kIsWeb) {
      throw const VaultFailure(
        'Use Open / download to view the PDF in your browser.',
      );
    }
    final rendered = (await IncomingShare.channel.invokeMethod<Uint8List>(
      'renderPdf',
      {'bytes': file.bytes},
    ))!;
    PreviewCache.instance.put(pdfKey, rendered);
    return rendered;
  },
);

class LiveFilePreview extends ConsumerWidget {
  const LiveFilePreview({super.key, required this.document, this.height});
  final Document document;
  final double? height;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final targetHeight = height ?? Metrics.preview;
    final value = ref.watch(documentBytesProvider(document.id));
    final screenW = MediaQuery.sizeOf(context).width - (Space.lg * 2);
    final cacheW = PreviewCache.cacheWidthFor(context, screenW.clamp(120, 900));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        HeroMode(
          enabled: !MediaQuery.disableAnimationsOf(context),
          child: Hero(
            tag: 'document-${document.id}',
            child: Material(
              color: context.colors.surfaceContainer,
              borderRadius: Corners.card,
              clipBehavior: Clip.antiAlias,
              child: SizedBox(
                height: targetHeight,
                child: value.when(
                  loading: () {
                    final mem = PreviewCache.instance.get(
                      document.kind == FileKind.pdf
                          ? 'pdf::${_cacheKey(document.id, document.modifiedAt)}'
                          : _cacheKey(document.id, document.modifiedAt),
                    );
                    if (mem != null &&
                        (document.kind.isImage || document.kind == FileKind.pdf)) {
                      return Image.memory(
                        mem,
                        cacheWidth: cacheW,
                        fit: BoxFit.contain,
                        gaplessPlayback: true,
                        semanticLabel: document.title,
                      );
                    }
                    return SkeletonBox(height: targetHeight);
                  },
                  error: (e, _) => Padding(
                    padding: Space.card,
                    child: Center(
                      child: Text(
                        e is VaultFailure
                            ? e.message
                            : 'Preview unavailable. Try Open / download.',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),
                  data: (file) {
                    Widget image(Uint8List bytes) => Image.memory(
                      bytes,
                      cacheWidth: cacheW,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                      semanticLabel: document.title,
                      frameBuilder: (context, child, frame, wasSyncLoaded) {
                        if (wasSyncLoaded) return child;
                        return Stack(
                          fit: StackFit.expand,
                          children: [
                            SkeletonBox(height: targetHeight),
                            AnimatedOpacity(
                              opacity: frame == null ? 0.0 : 1.0,
                              duration: Motion.of(context, Motion.normal),
                              curve: Motion.enter,
                              child: child,
                            ),
                          ],
                        );
                      },
                      errorBuilder: (_, _, _) => const Center(
                        child: AppText(
                          'Use Open / download for this image format.',
                        ),
                      ),
                    );
                    if (document.kind == FileKind.pdf) {
                      return ref
                          .watch(pdfPreviewProvider(document.id))
                          .when(
                            data: image,
                            loading: () => SkeletonBox(height: targetHeight),
                            error: (_, _) => const Padding(
                              padding: Space.card,
                              child: Center(
                                child: AppText(
                                  'Use Open / download to view this PDF.',
                                  textAlign: TextAlign.center,
                                ),
                              ),
                            ),
                          );
                    }
                    if (document.kind == FileKind.docx) {
                      return const Center(
                        child: Padding(
                          padding: Space.card,
                          child: AppText(
                            'DOCX ready. Use Open / download to view it in a compatible app.',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      );
                    }
                    return image(file.bytes);
                  },
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: Space.sm),
        if (value.valueOrNull != null)
          AppText(
            '${document.kind == FileKind.pdf ? '${context.tr('Page 1 preview')} · ' : ''}${context.tr(value.valueOrNull!.offline
                ? 'Offline cached copy — changes elsewhere are not checked'
                : value.valueOrNull!.fromCache
                ? 'Cached file · checked against Drive'
                : 'Downloaded and cached for next time')}',
            style: context.mutedCaption,
          ),
      ],
    );
  }
}
