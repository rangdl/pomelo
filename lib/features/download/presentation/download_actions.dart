import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../../shared/settings/audio_quality.dart';
import '../../../shared/settings/theme_mode.dart';
import '../../../shared/widgets/selection_sheet.dart';
import '../../../shared/widgets/top_toast.dart';
import '../application/download_controller.dart';
import '../domain/download_task.dart';

/// 弹出音质选择并把曲目加入下载队列（单曲 / 批量共用）。
Future<void> showDownloadQualitySheet(
  BuildContext context,
  WidgetRef ref,
  List<Track> tracks,
) async {
  if (tracks.isEmpty) return;
  final downloadable = tracks.where(hasDownloadableSource).toList();
  if (downloadable.isEmpty) {
    TopToast.info('所选曲目已是本地文件，无需下载');
    return;
  }
  final notifier = ref.read(downloadControllerProvider.notifier);
  final current = ref.read(audioQualityProvider);
  final picked = await showSelectionSheet<AudioQuality>(
    context: context,
    title: downloadable.length == 1 ? '下载音质' : '下载 ${downloadable.length} 首',
    description: '选择本次下载使用的音质档位（当前偏好：${current.label}）',
    // 不预选当前档位：RadioGroup 点击已选中项不会回调，用户点默认档位
    // 会像「点了没反应」一样留在弹层里。
    current: null,
    options: [
      for (final q in AudioQuality.values)
        SelectionOption(value: q, label: q.label),
    ],
  );
  if (picked == null) return;
  try {
    final added = await notifier.enqueue(downloadable, quality: picked);
    if (added <= 0) {
      TopToast.info('所选曲目已在下载队列或已下载');
    } else {
      TopToast.success('已加入下载队列 $added 首（${picked.label}）');
    }
  } catch (e) {
    TopToast.error('加入下载队列失败：$e');
  }
}
