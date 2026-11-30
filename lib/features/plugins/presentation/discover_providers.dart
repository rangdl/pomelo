import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../playback/application/player_actions.dart';
import '../domain/plugin_record.dart';
import '../domain/track_origin.dart';
import 'plugin_providers.dart';

/// 当前可浏览「推荐歌单」的插件。
///
/// 与榜单一致：严格跟随首页选中的插件，切插件后推荐内容随之改变；选中的
/// 插件不支持推荐歌单时返回 null，而不是偷偷换成别的插件（否则用户会看到
/// 切了插件内容却一模一样的错觉）。
final sheetPluginProvider = Provider<PluginRecord?>((ref) {
  final list = (ref.watch(pluginListProvider).value ?? const [])
      .where(
        (p) =>
            p.enabled && p.supportedMethods.contains('getRecommendSheetsByTag'),
      )
      .toList();
  if (list.isEmpty) return null;
  final selectedId = ref.watch(selectedSearchPluginProvider);
  if (selectedId == null) return list.first;
  return list.where((p) => p.id == selectedId).firstOrNull;
});

/// 当前可展示「为你推荐」的插件。
///
/// 与榜单/推荐歌单一致：严格跟随首页选中的插件。
final recommendPluginProvider = Provider<PluginRecord?>((ref) {
  final list = (ref.watch(pluginListProvider).value ?? const [])
      .where((p) => p.enabled && p.supportedMethods.contains('getRecommend'))
      .toList();
  if (list.isEmpty) return null;
  final selectedId = ref.watch(selectedSearchPluginProvider);
  if (selectedId == null) return list.first;
  return list.where((p) => p.id == selectedId).firstOrNull;
});

/// 首页「为你推荐」预览：插件返回的推荐位（每日推荐 / 最近收听 / 我的歌单）。
final recommendPreviewProvider =
    FutureProvider.family<List<Map<String, dynamic>>, String>((
      ref,
      pluginId,
    ) async {
      final list = ref.watch(pluginListProvider).value ?? const [];
      final plugin = list.where((p) => p.id == pluginId).firstOrNull;
      if (plugin == null) return const [];
      final rt = await ref.watch(pluginRuntimeProvider(plugin.id).future);
      final sheets = await rt.getRecommend();
      return [for (final sheet in sheets) tagItemOrigin(sheet, plugin)];
    });

/// 首页推荐歌单预览：取第一个标签的第一页歌单（首页只展示少量）。
final recommendSheetsPreviewProvider =
    FutureProvider.family<List<Map<String, dynamic>>, String>((
      ref,
      pluginId,
    ) async {
      final list = ref.watch(pluginListProvider).value ?? const [];
      final plugin = list.where((p) => p.id == pluginId).firstOrNull;
      if (plugin == null) return const [];
      final actions = ref.read(playerActionsProvider);
      final tags = await actions.fetchRecommendSheetTags(plugin);
      if (tags.isEmpty) return const [];
      final res = await actions.fetchRecommendSheets(
        plugin,
        tags.first,
        page: 1,
      );
      return res.data;
    });
