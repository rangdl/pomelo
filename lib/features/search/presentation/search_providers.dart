import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import '../../../shared/settings/settings_store.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../plugins/domain/plugin_record.dart';
import '../../plugins/presentation/plugin_providers.dart';

class SearchResults extends Notifier<AsyncValue<List<Object>>> {
  /// 搜索代次：只接受最后一次搜索的结果，避免旧请求晚到覆盖新结果。
  int _generation = 0;

  /// 上一次搜索是否还有更多结果（控制「加载更多」按钮显隐）。
  bool _hasMore = false;

  bool get hasMore => _hasMore;

  @override
  AsyncValue<List<Object>> build() => const AsyncValue.data([]);

  void set(AsyncValue<List<Object>> value) => state = value;

  /// 清空结果并作废所有在途搜索。
  void reset() {
    _generation++;
    _hasMore = false;
    state = const AsyncValue.data([]);
  }

  Future<void> search(
    PluginRecord plugin,
    String query, {
    int page = 1,
    String type = 'music',
  }) async {
    final generation = ++_generation;
    // 第一页显示 loading，加载更多时保留旧结果、追加展示。
    if (page <= 1) {
      state = const AsyncValue.loading();
    }
    try {
      final rt = await ref.read(pluginRuntimeProvider(plugin.id).future);
      final result = await rt.search(query, page: page, type: type);
      // 期间又发起了新的搜索，丢弃这次结果。
      if (generation != _generation) return;
      final mapped = _dedupeItems(result.data);
      // 记录是否还有下一页，供「加载更多」判断。
      _hasMore = !result.isEnd && mapped.isNotEmpty;
      if (page <= 1) {
        state = AsyncValue.data(mapped);
      } else {
        final prev = state.value ?? const [];
        state = AsyncValue.data([...prev, ...mapped]);
      }
    } catch (e, st) {
      if (generation != _generation) return;
      if (page <= 1) {
        state = AsyncValue.error(e, st);
      } else {
        _hasMore = false;
        TopToast.error('加载更多失败: $e');
      }
    }
  }

  /// 同一次返回内去重：曲目按宿主 identity，集合条目按「插件 + id」。
  static List<Object> _dedupeItems(List<Object> items) {
    final seen = <String>{};
    final out = <Object>[];
    for (final item in items) {
      final String key;
      if (item is Track) {
        key = item.identity.isNotEmpty
            ? item.identity
            : '${item.pluginId ?? ''}:${item.id ?? item.title}';
      } else if (item is MediaItem) {
        key = '${item.pluginId ?? ''}:${item.id}';
      } else {
        key = '';
      }
      if (key.isNotEmpty && key != ':' && !seen.add(key)) continue;
      out.add(item);
    }
    return out;
  }
}

final searchResultsProvider =
    NotifierProvider.autoDispose<SearchResults, AsyncValue<List<Object>>>(
      SearchResults.new,
    );

/// 搜索历史（最多 10 条，落盘到 settings.json，重启后保留）。
class SearchHistory extends Notifier<List<String>> {
  static const String _key = 'searchHistory';
  static const int _max = 10;

  @override
  List<String> build() {
    try {
      final stored = ref.read(settingsStoreProvider).read<List<dynamic>>(_key);
      return [
        for (final v in stored ?? const <dynamic>[])
          if (v is String && v.isNotEmpty) v,
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<void> add(String query) async {
    final q = query.trim();
    if (q.isEmpty) return;
    final list = [q, ...state.where((e) => e != q)].take(_max).toList();
    state = list;
    await ref.read(settingsStoreProvider).patch({_key: list});
  }

  Future<void> remove(String query) async {
    final list = state.where((e) => e != query).toList();
    state = list;
    await ref.read(settingsStoreProvider).patch({_key: list});
  }

  Future<void> clear() async {
    state = const [];
    await ref.read(settingsStoreProvider).patch({_key: const <String>[]});
  }
}

final searchHistoryProvider = NotifierProvider<SearchHistory, List<String>>(
  SearchHistory.new,
);
