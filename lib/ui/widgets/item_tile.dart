import 'package:flutter/material.dart';

import '../../data/models.dart';

String readingStatusLabel(String status) => switch (status) {
      'unread' => '未读',
      'reading' => '在读',
      'read' => '已读',
      _ => status,
    };

String metadataStatusLabel(String status) => switch (status) {
      'complete' => '元数据完整',
      'partial' => '待补全',
      'none' => '未识别',
      _ => status,
    };

class StatusChip extends StatelessWidget {
  const StatusChip({super.key, required this.status, this.compact = false});

  final String status;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (bg, fg) = switch (status) {
      'reading' => (scheme.primaryContainer, scheme.onPrimaryContainer),
      'read' => (scheme.tertiaryContainer, scheme.onTertiaryContainer),
      _ => (scheme.surfaceContainerHighest, scheme.onSurfaceVariant),
    };
    return Container(
      padding: EdgeInsets.symmetric(horizontal: compact ? 6 : 8, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        readingStatusLabel(status),
        style: Theme.of(context)
            .textTheme
            .labelSmall
            ?.copyWith(color: fg, letterSpacing: 0),
      ),
    );
  }
}

class ItemTile extends StatelessWidget {
  const ItemTile({
    super.key,
    required this.item,
    required this.onTap,
    this.onLongPress,
  });

  final ItemSummary item;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final subtitleParts = <String>[
      if (item.authorsText != null && item.authorsText!.isNotEmpty) item.authorsText!,
    ];
    final metaParts = <String>[
      if (item.year != null) '${item.year}',
      if (item.venue != null && item.venue!.isNotEmpty) item.venue!,
    ];

    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    item.title,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w500,
                      height: 1.35,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                StatusChip(status: item.readingStatus),
              ],
            ),
            if (subtitleParts.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                subtitleParts.first,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
            const SizedBox(height: 6),
            Row(
              children: [
                if (metaParts.isNotEmpty)
                  Expanded(
                    child: Text(
                      metaParts.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall
                          ?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  )
                else
                  const Spacer(),
                if (item.metadataStatus != 'complete')
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Text(
                      metadataStatusLabel(item.metadataStatus),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.error,
                      ),
                    ),
                  ),
                if (item.hasPdf)
                  Icon(Icons.picture_as_pdf_outlined,
                      size: 14, color: scheme.onSurfaceVariant),
              ],
            ),
            if (item.hasPdf && item.totalPages > 0) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(2),
                      child: LinearProgressIndicator(
                        value: item.progress,
                        minHeight: 3,
                        backgroundColor: scheme.surfaceContainerHighest,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${item.lastPage}/${item.totalPages}',
                    style: theme.textTheme.labelSmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ],
            if (item.tagsText != null && item.tagsText!.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: item.tagsText!
                    .split(', ')
                    .take(4)
                    .map((t) => Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 1),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(
                                color: scheme.outlineVariant, width: 0.6),
                          ),
                          child: Text(
                            t,
                            style: theme.textTheme.labelSmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ))
                    .toList(),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
