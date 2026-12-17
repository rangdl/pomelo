import 'package:flutter/material.dart';

import '../responsive/app_responsive.dart';
import '../ui/tokens.dart';
import 'cover_image.dart';
import 'focus_highlight.dart';

/// 媒体网格列数：按宽度档（`WidthBand`）取，禁止写死列数。
///
/// 迁移期保留旧签名，供尚未迁移的调用点使用；新代码直接用
/// `AdaptiveGrid.columns(context)` / `AdaptiveGrid.delegate(context)`。
int mediaGridColumns(WidthBand band) => switch (band) {
  WidthBand.xs => 3,
  WidthBand.sm => 4,
  WidthBand.md => 5,
  WidthBand.lg => 6,
};

/// 配合 `BandBuilder` 使用：
/// `GridView(gridDelegate: mediaGridDelegate(context.band))`。
SliverGridDelegate mediaGridDelegate(
  WidthBand band, {
  double childAspectRatio = 0.72,
}) {
  return SliverGridDelegateWithFixedCrossAxisCount(
    crossAxisCount: mediaGridColumns(band),
    mainAxisSpacing: AppSpacing.gridGap,
    crossAxisSpacing: AppSpacing.gridGap,
    childAspectRatio: childAspectRatio,
  );
}

/// 媒体封面卡:封面(圆角 12)+ 下方 13sp 标题 / 11sp 副信息;
/// [badge] 以深色半透明胶囊压在封面左下角(评分/品质类信息)。
class PosterCard extends StatelessWidget {
  const PosterCard({
    super.key,
    required this.title,
    this.subtitle,
    this.coverUrl,
    this.aspectRatio = 1,
    this.badge,
    this.onTap,
    this.onLongPress,
    this.onSecondaryTap,
  });

  final String title;
  final String? subtitle;
  final String? coverUrl;

  /// 音乐 1:1,影视 2:3。
  final double aspectRatio;
  final String? badge;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final GestureTapDownCallback? onSecondaryTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final subtitleText = subtitle;
    final semanticLabel = subtitleText == null || subtitleText.isEmpty
        ? title
        : '$title，$subtitleText';
    final card = InkWell(
      mouseCursor: AppInteraction.clickCursor,
      onTap: onTap,
      onLongPress: onLongPress,
      onSecondaryTapDown: onSecondaryTap,
      borderRadius: AppRadius.cardBorder,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: aspectRatio,
            child: ClipRRect(
              borderRadius: AppRadius.cardBorder,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (coverUrl != null)
                    CoverImage(
                      url: coverUrl!,
                      decodeWidth: 320,
                      icon: Icons.music_note_rounded,
                      iconSize: 32,
                    )
                  else
                    _placeholder(scheme),
                  if (badge != null)
                    Positioned(left: 6, bottom: 6, child: _Badge(badge!)),
                ],
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.xs + 2),
          Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: AppText.cardTitle,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (subtitle != null)
            Text(
              subtitle!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppText.compact,
                color: scheme.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
    return Semantics(
      button: onTap != null,
      label: semanticLabel,
      child: AppFocusHighlight(borderRadius: AppRadius.card, child: card),
    );
  }

  Widget _placeholder(ColorScheme scheme) {
    return Container(
      color: scheme.surfaceContainerHigh,
      alignment: Alignment.center,
      child: Icon(
        Icons.music_note_rounded,
        size: 32,
        color: scheme.onSurfaceVariant,
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.xs / 2,
      ),
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: AppRadius.badgeBorder,
      ),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: AppText.compact,
          color: AppOverlay.onMediaHigh,
        ),
      ),
    );
  }
}
