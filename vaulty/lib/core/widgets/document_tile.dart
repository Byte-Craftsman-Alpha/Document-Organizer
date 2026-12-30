import 'package:flutter/material.dart';
import '../../data/cache/preview_cache.dart';
import '../../domain/models/document.dart';
import '../utils/format.dart';
import 'app_widgets.dart';

class DocumentThumbnail extends StatefulWidget {
  const DocumentThumbnail({
    super.key,
    required this.document,
    this.hero = true,
    this.large = false,
    this.width,
    this.height,
  });
  final Document document;
  final bool hero, large;
  final double? width, height;
  @override
  State<DocumentThumbnail> createState() => _DocumentThumbnailState();
}

class _DocumentThumbnailState extends State<DocumentThumbnail> {
  String get _key => widget.document.kind == FileKind.pdf
      ? 'pdf::${widget.document.id}::${widget.document.modifiedAt?.millisecondsSinceEpoch ?? 0}'
      : '${widget.document.id}::${widget.document.modifiedAt?.millisecondsSinceEpoch ?? 0}';

  @override
  void initState() {
    super.initState();
    _warmFromDisk();
  }

  @override
  void didUpdateWidget(covariant DocumentThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.document.id != widget.document.id ||
        oldWidget.document.modifiedAt != widget.document.modifiedAt) {
      _warmFromDisk();
    }
  }

  void _warmFromDisk() {
    if (widget.document.kind.isImage || widget.document.kind == FileKind.pdf) {
      if (PreviewCache.instance.get(_key) == null) {
        PreviewCache.instance.load(_key);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final w =
        widget.width ?? (widget.large ? double.infinity : Metrics.thumbnail);
    final h =
        widget.height ?? (widget.large ? Metrics.preview : Metrics.thumbnail);
    final radius = widget.large ? Corners.card : Corners.thumb;
    final cacheW = PreviewCache.cacheWidthFor(
      context,
      w.isFinite ? w : MediaQuery.sizeOf(context).width,
    );
    final tile = ValueListenableBuilder<int>(
      valueListenable: PreviewCache.instance.revision,
      builder: (context, _, _) {
        final cachedBytes =
            (widget.document.kind.isImage ||
                    widget.document.kind == FileKind.pdf)
                ? PreviewCache.instance.get(_key)
                : null;
        return Material(
          color: context.colors.surfaceContainer,
          borderRadius: radius,
          clipBehavior: Clip.antiAlias,
          child: SizedBox(
            width: w,
            height: h,
            child: cachedBytes != null
                ? Image.memory(
                    cachedBytes,
                    cacheWidth: cacheW,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                    semanticLabel: widget.document.title,
                    frameBuilder: (context, child, frame, wasSyncLoaded) {
                      if (wasSyncLoaded) return child;
                      return Stack(
                        fit: StackFit.expand,
                        children: [
                          SkeletonBox(height: h.isFinite ? h : Metrics.thumbnail),
                          AnimatedOpacity(
                            opacity: frame == null ? 0.0 : 1.0,
                            duration: Motion.of(context, Motion.normal),
                            curve: Motion.enter,
                            child: child,
                          ),
                        ],
                      );
                    },
                    errorBuilder: (_, _, _) => _FallbackGlyph(
                      document: widget.document,
                      large: widget.large,
                    ),
                  )
                : _FallbackGlyph(
                    document: widget.document,
                    large: widget.large,
                  ),
          ),
        );
      },
    );
    return widget.hero
        ? HeroMode(
            enabled: !MediaQuery.disableAnimationsOf(context),
            child: Hero(tag: 'document-${widget.document.id}', child: tile),
          )
        : tile;
  }
}

class _FallbackGlyph extends StatelessWidget {
  const _FallbackGlyph({required this.document, required this.large});
  final Document document;
  final bool large;
  @override
  Widget build(BuildContext context) => Column(
    mainAxisAlignment: MainAxisAlignment.center,
    children: [
      Icon(
        document.kind.isImage ? AppIcons.image : AppIcons.document,
        size: large ? Metrics.logo : Metrics.icon,
        color: context.colors.primary,
      ),
      const SizedBox(height: 2),
      Text(
        document.kind.name.toUpperCase(),
        style: context.type.labelSmall?.copyWith(
          fontSize: large ? 12 : 10,
          fontWeight: FontWeight.w600,
          color: context.tokens.muted,
        ),
      ),
      if (large) ...[
        const SizedBox(height: Space.sm),
        AppText('File preview', style: context.mutedCaption),
      ],
    ],
  );
}

class ExpiryPill extends StatelessWidget {
  const ExpiryPill({super.key, required this.document});
  final Document document;
  @override
  Widget build(BuildContext context) {
    final days = document.daysUntil(DateTime.now());
    return StatusPill(
      days == null
          ? 'No renewal'
          : days < 0
          ? 'Overdue'
          : days == 0
          ? 'Due today'
          : days <= 30
          ? 'Due in $days days'
          : 'Up to date',
      tone: days == null
          ? StatusTone.neutral
          : days < 0
          ? StatusTone.danger
          : days <= 30
          ? StatusTone.warning
          : StatusTone.healthy,
    );
  }
}

class DocumentTile extends StatelessWidget {
  const DocumentTile({
    super.key,
    required this.document,
    required this.onTap,
    this.onLongPress,
    this.selected = false,
    this.hero = true,
    this.trailing,
    this.query = '',
    this.compact = false,
  });
  final Document document;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final bool selected, hero, compact;
  final Widget? trailing;
  final String query;
  @override
  Widget build(BuildContext context) {
    final thumbSize = compact ? 44.0 : Metrics.thumbnail;
    return RepaintBoundary(
      child: AppPress(
        child: Card(
        clipBehavior: Clip.antiAlias,
        color: selected
            ? context.colors.primaryContainer.withValues(alpha: 0.18)
            : null,
        shape: RoundedRectangleBorder(
          borderRadius: Corners.card,
          side: selected
              ? BorderSide(color: context.colors.primary, width: 1.5)
              : BorderSide(color: context.colors.outlineVariant.withValues(alpha: 0.55)),
        ),
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(
            padding: EdgeInsets.all(compact ? Space.sm : Space.sm + 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (selected)
                  Container(
                    width: thumbSize,
                    height: thumbSize,
                    decoration: BoxDecoration(
                      color: context.colors.primaryContainer,
                      borderRadius: Corners.thumb,
                    ),
                    child: Icon(
                      AppIcons.check,
                      color: context.colors.primary,
                    ),
                  )
                else
                  DocumentThumbnail(
                    document: document,
                    hero: hero,
                    width: thumbSize,
                    height: thumbSize,
                  ),
                const SizedBox(width: Space.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      HighlightedText(
                        document.title,
                        query: query,
                        maxLines: compact ? 1 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: (compact
                                ? context.type.bodyMedium
                                : context.type.bodyLarge)
                            ?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              document.belongsTo,
                              style: context.mutedCaption,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Text(
                            ' · ${bytesLabel(document.sizeBytes)}',
                            style: context.mutedCaption,
                          ),
                        ],
                      ),
                      if (!compact) ...[
                        const SizedBox(height: Space.xs - 2),
                        ExpiryPill(document: document),
                      ],
                    ],
                  ),
                ),
                ?trailing,
              ],
            ),
          ),
        ),
      ),
    ),
    );
  }
}

class HighlightedText extends StatelessWidget {
  const HighlightedText(
    this.text, {
    super.key,
    required this.query,
    this.maxLines = 2,
    this.overflow = TextOverflow.ellipsis,
    this.style,
  });
  final String text, query;
  final int? maxLines;
  final TextOverflow overflow;
  final TextStyle? style;
  @override
  Widget build(BuildContext context) {
    final effectiveStyle = style ?? context.type.bodyLarge;
    final index = query.isEmpty
        ? -1
        : text.toLowerCase().indexOf(query.toLowerCase());
    if (index < 0) {
      return Text(
        text,
        style: effectiveStyle,
        maxLines: maxLines,
        overflow: overflow,
      );
    }
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: text.substring(0, index)),
          TextSpan(
            text: text.substring(index, index + query.length),
            style: context.searchMatch,
          ),
          TextSpan(text: text.substring(index + query.length)),
        ],
      ),
      style: effectiveStyle,
      maxLines: maxLines,
      overflow: overflow,
    );
  }
}
