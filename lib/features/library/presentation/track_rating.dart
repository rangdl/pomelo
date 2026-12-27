import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/adaptive_dialog.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../plugins/presentation/library_providers.dart';
import 'library_data_providers.dart';
import 'track_rating_actions.dart';

/// 曲目评分弹层：5 星选择 + 清除评分。
///
/// 统一走 [showAppModal]：移动端底部弹层、桌面端居中对话框。
Future<void> showTrackRatingSheet(BuildContext context, Track item) {
  return showAppModal<void>(
    context: context,
    title: '评分',
    body: (ctx) => _TrackRatingSheet(item: item),
  );
}

class _TrackRatingSheet extends ConsumerStatefulWidget {
  const _TrackRatingSheet({required this.item});

  final Track item;

  @override
  ConsumerState<_TrackRatingSheet> createState() => _TrackRatingSheetState();
}

class _TrackRatingSheetState extends ConsumerState<_TrackRatingSheet> {
  int? _rating;
  bool _loading = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      int? trackId = widget.item.id;
      if (trackId == null) {
        final source = widget.item.primarySource;
        if (source != null) {
          final library = await ref.read(trackLibraryRepositoryProvider.future);
          trackId = await library.findTrackIdBySource(source);
        }
      }
      if (trackId == null) {
        if (!mounted) return;
        setState(() => _loading = false);
        return;
      }
      final row = await ref.read(userStateRepositoryProvider).get(trackId);
      if (!mounted) return;
      setState(() {
        _rating = row?.rating;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<void> _select(int? rating) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await ref.read(trackRatingActionsProvider).setRating(widget.item, rating);
      if (!mounted) return;
      setState(() {
        _rating = rating;
        _saving = false;
      });
      TopToast.success(rating == null ? '已清除评分' : '已评 $rating 星');
      Navigator.of(context).maybePop();
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      TopToast.error('保存评分失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final title = widget.item.title.trim();
    final rating = _rating;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.lg,
          AppSpacing.sm,
          AppSpacing.lg,
          AppSpacing.lg,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              title.isEmpty ? '未知曲目' : title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: AppText.heading,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: AppSpacing.xl),
                child: SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              )
            else ...[
              Text(
                rating == null ? '未评分' : '$rating 星',
                style: TextStyle(
                  fontSize: AppText.rowSubtitle,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (var star = 1; star <= 5; star++)
                    IconButton(
                      key: ValueKey('rating-star-$star'),
                      tooltip: '$star 星',
                      onPressed: _saving ? null : () => _select(star),
                      icon: Icon(
                        star <= (rating ?? 0)
                            ? Icons.star_rounded
                            : Icons.star_border_rounded,
                        size: 32,
                        color: star <= (rating ?? 0)
                            ? scheme.primary
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              if (rating != null)
                TextButton.icon(
                  key: const ValueKey('rating-clear'),
                  onPressed: _saving ? null : () => _select(null),
                  icon: const Icon(Icons.star_outline_rounded, size: 18),
                  label: const Text('清除评分'),
                ),
            ],
          ],
        ),
      ),
    );
  }
}
