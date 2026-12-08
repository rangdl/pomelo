import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/settings/home_section_order.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../../plugins/presentation/discover_providers.dart';
import '../../plugins/presentation/plugin_providers.dart';
import '../../plugins/presentation/toplists_providers.dart';
import 'home_sections.dart';

/// 首页内容(外壳 [AdaptiveAppShell] 提供标题栏与自适应导航)。
///
/// 只展示「推荐歌单」与「榜单」两个区块：标题在左、右侧「更多」进入完整
/// 列表页；区块内最多两行封面，分类里只有一个条目时直接列出其中的歌曲。
class HomeScreen extends ConsumerWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final plugins = ref.watch(pluginListProvider);
    return plugins.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => EmptyState(
        icon: Icons.error_outline_rounded,
        title: '加载插件失败',
        message: '$e',
        actions: [
          FilledButton.tonalIcon(
            onPressed: () => ref.invalidate(pluginListProvider),
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
        ],
      ),
      data: (list) => list.isEmpty
          ? EmptyState(
              icon: Icons.extension_off_rounded,
              title: '还没有安装插件',
              message: '到设置页安装插件后即可搜索和播放音乐。',
              actions: [
                FilledButton.tonalIcon(
                  onPressed: () => context.push('/plugins'),
                  icon: const Icon(Icons.extension_rounded),
                  label: const Text('安装插件'),
                ),
              ],
            )
          // 迷你播放胶囊由外壳统一以浮层形式显示，首页只放内容。
          : const _DiscoverView(),
    );
  }
}

/// 发现区：推荐歌单 + 榜单。两者的上下顺序可在外观设置里切换。
class _DiscoverView extends ConsumerWidget {
  const _DiscoverView();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sheetsFirst =
        ref.watch(homeSectionOrderProvider) == HomeSectionOrder.sheetsFirst;
    final sheets = const HomeSheetSection();
    final toplists = const HomeTopListSection();
    return RefreshIndicator(
      onRefresh: () async {
        // 下拉刷新：重新拉推荐位与两个区块的数据。
        ref.invalidate(recommendPreviewProvider);
        ref.invalidate(recommendSheetsPreviewProvider);
        ref.invalidate(topListsProvider);
        await Future<void>.delayed(const Duration(milliseconds: 300));
      },
      child: ListView(
        // 一级页面：底部同时有迷你播放胶囊和导航胶囊。
        padding: EdgeInsets.only(
          bottom: pageBottomPadding(context, ref, hasNavigation: true),
        ),
        children: [
          const HomeRecommendSection(),
          const SizedBox(height: AppSpacing.sm),
          if (sheetsFirst) ...[
            sheets,
            const SizedBox(height: AppSpacing.sm),
            toplists,
          ] else ...[
            toplists,
            const SizedBox(height: AppSpacing.sm),
            sheets,
          ],
        ],
      ),
    );
  }
}
