import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../plugins/application/plugin_content_service.dart';
import '../../plugins/domain/plugin_record.dart';
import '../../plugins/presentation/discover_providers.dart';
import 'cover_grid.dart';

/// 首页「为你推荐」某个分组的完整列表页。
///
/// 首页每个推荐分组最多铺两行，放不下的进这里。分组按**下标**定位：插件
/// 可能返回多个空标题分组，靠标题匹配会串到别的分组上。
class RecommendBrowseScreen extends ConsumerWidget {
  const RecommendBrowseScreen({
    super.key,
    required this.index,
    required this.title,
  });

  /// 进入时的分组下标（与 [recommendPreviewProvider] 返回顺序一致）。
  final int index;

  /// 进入时的分组标题，仅用于 AppBar 展示。
  final String title;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final plugin = ref.watch(recommendPluginProvider);
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: plugin == null
          ? const Center(child: Text('没有可用的音源插件'))
          : _Body(plugin: plugin, index: index),
    );
  }
}

class _Body extends ConsumerWidget {
  const _Body({required this.plugin, required this.index});

  final PluginRecord plugin;
  final int index;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final groups = ref.watch(recommendPreviewProvider(plugin.id));
    return groups.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => Center(
        child: Text(
          '加载失败：$e',
          style: const TextStyle(fontSize: AppText.rowSubtitle),
        ),
      ),
      data: (list) {
        if (index < 0 || index >= list.length || list[index].items.isEmpty) {
          return const Center(child: Text('暂无内容'));
        }
        return SingleChildScrollView(
          // 底部留出迷你播放胶囊 + 导航胶囊的高度，否则最后一行会被
          // 浮层压住、滚不上来。
          padding: EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            pageBottomPadding(context, ref),
          ),
          child: CoverGrid(
            items: list[index].items,
            // 完整页：全部铺开，不再截断到两行。
            maxRows: null,
            onOpen: (sheet) => context.push('/sheet', extra: sheet),
            trackLoader: (sheet) => _loadTracks(ref, sheet),
          ),
        );
      },
    );
  }

  Future<List<Track>> _loadTracks(WidgetRef ref, MediaItem sheet) async {
    final res = await ref
        .read(pluginContentServiceProvider)
        .fetchSheetSongs(plugin, sheet, page: 1);
    return res.data;
  }
}

/// 打开某个推荐分组的完整列表。
Future<void> openRecommendGroup(
  BuildContext context, {
  required int index,
  required String title,
}) {
  return context.push<void>(
    '/recommend',
    extra: {'index': index, 'title': title},
  );
}
