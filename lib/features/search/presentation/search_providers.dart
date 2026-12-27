import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import '../../../shared/settings/settings_store.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../plugins/domain/plugin_record.dart';
import '../../plugins/presentation/plugin_providers.dart';
import '../domain/aggregate_search.dart';
import '../domain/search_merger.dart';

/// 单插件搜索的执行器。
///
/// 抽成 provider 是为了让聚合搜索的状态层在不启动 QuickJS 的情况下
/// 也能被 widget 测试注入假实现。
typedef PluginSearchInvoker =
    Future<({List<Object> data, bool isEnd})> Function(
      PluginRecord plugin, {
      required String query,
      required int page,
      required String type,
    });

final pluginSearchInvokerProvider = Provider<PluginSearchInvoker>((ref) {
  return (plugin, {required query, required page, required type}) async {
    final rt = await ref.read(pluginRuntimeProvider(plugin.id).future);
    return rt.search(query, page: page, type: type);
  };
});

/// 聚合搜索里不可用的音源（超时 / 报错）。
class SearchSourceIssue {
  const SearchSourceIssue({
    required this.pluginId,
    required this.pluginName,
    required this.message,
  });

  final String pluginId;
  final String pluginName;
  final String message;
}

class SearchSourceIssues extends Notifier<List<SearchSourceIssue>> {
  @override
  List<SearchSourceIssue> build() => const [];

  void set(List<SearchSourceIssue> issues) => state = issues;

  void clear() {
    if (state.isEmpty) return;
    state = const [];
  }
}

final searchSourceIssuesProvider =
    NotifierProvider<SearchSourceIssues, List<SearchSourceIssue>>(
      SearchSourceIssues.new,
    );

class SearchResults extends Notifier<AsyncValue<List<Object>>> {
  /// 搜索代次：只接受最后一次搜索的结果，避免旧请求晚到覆盖新结果。
  int _generation = 0;

  /// 上一次搜索是否还有更多结果（控制「加载更多」按钮显隐）。
  bool _hasMore = false;

  /// 聚合模式：每个音源下一页的页码，以及已经没更多的音源。
  final Map<String, int> _nextPageBySource = {};
  final Set<String> _exhaustedSources = {};

  bool get hasMore => _hasMore;

  @override
  AsyncValue<List<Object>> build() => const AsyncValue.data([]);

  void set(AsyncValue<List<Object>> value) => state = value;

  /// 清空结果并作废所有在途搜索。
  void reset() {
    _generation++;
    _hasMore = false;
    _nextPageBySource.clear();
    _exhaustedSources.clear();
    state = const AsyncValue.data([]);
    _clearIssues();
  }

  Future<void> search(
    PluginRecord plugin,
    String query, {
    int page = 1,
    String type = 'music',
  }) async {
    final generation = ++_generation;
    _nextPageBySource.clear();
    _exhaustedSources.clear();
    _clearIssues();
    // 第一页显示 loading，加载更多时保留旧结果、追加展示。
    if (page <= 1) {
      state = const AsyncValue.loading();
    }
    try {
      final result = await ref.read(pluginSearchInvokerProvider)(
        plugin,
        query: query,
        page: page,
        type: type,
      );
      // 期间又发起了新的搜索，或已离开搜索页（autoDispose 已释放本
      // Notifier），丢弃这次结果。
      if (!ref.mounted || generation != _generation) return;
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
      if (!ref.mounted || generation != _generation) return;
      if (page <= 1) {
        state = AsyncValue.error(e, st);
      } else {
        _hasMore = false;
        TopToast.error('加载更多失败: $e');
      }
    }
  }

  /// 聚合搜索：并行向多个已启用音源发起请求，合并去重后返回。
  ///
  /// 单个音源超时或报错只会记入 [searchSourceIssuesProvider]，不拖垮整体；
  /// 分页按音源各自推进：某个音源没更多了就不再请求它。
  Future<void> searchAll(
    List<PluginRecord> plugins,
    String query, {
    int page = 1,
    String type = 'music',
  }) async {
    final generation = ++_generation;
    final firstPage = page <= 1;
    _clearIssues();
    if (firstPage) {
      _nextPageBySource
        ..clear()
        ..addEntries([for (final plugin in plugins) MapEntry(plugin.id, 1)]);
      _exhaustedSources.clear();
      state = const AsyncValue.loading();
    } else if (_nextPageBySource.isEmpty) {
      // 结果来自单插件模式或状态被重置过：按当前请求页继续，不整批重来。
      for (final plugin in plugins) {
        _nextPageBySource[plugin.id] = page;
      }
    }

    final targets = <PluginRecord>[];
    final pageBySource = <String, int>{};
    for (final plugin in plugins) {
      if (_exhaustedSources.contains(plugin.id)) continue;
      // 插件明确声明不支持当前类型：不必为它拉起引擎，直接视为没更多。
      final declared = plugin.supportedSearchTypes;
      if (declared.isNotEmpty && !declared.contains(type)) {
        _exhaustedSources.add(plugin.id);
        continue;
      }
      targets.add(plugin);
      pageBySource[plugin.id] = _nextPageBySource[plugin.id] ?? page;
    }
    if (targets.isEmpty) {
      _hasMore = false;
      if (firstPage) state = const AsyncValue.data(<Object>[]);
      return;
    }

    final invoker = ref.read(pluginSearchInvokerProvider);
    final outcomes = await runAggregateSearch([
      for (final plugin in targets)
        SourceSearchTask(
          sourceId: plugin.id,
          sourceName: plugin.displayName,
          search: () async {
            final res = await invoker(
              plugin,
              query: query,
              page: pageBySource[plugin.id]!,
              type: type,
            );
            return SourceSearchPage(items: res.data, isEnd: res.isEnd);
          },
        ),
    ]);
    if (!ref.mounted || generation != _generation) return;

    final issues = <SearchSourceIssue>[];
    final incoming = <Object>[];
    var anyOk = false;
    for (final outcome in outcomes) {
      if (!outcome.ok) {
        issues.add(
          SearchSourceIssue(
            pluginId: outcome.sourceId,
            pluginName: outcome.sourceName,
            message: outcome.timedOut ? '请求超时' : _issueMessage(outcome.error),
          ),
        );
        // 本轮查询内不再反复请求失败音源，避免每次加载更多都再等一次超时。
        _exhaustedSources.add(outcome.sourceId);
        continue;
      }
      anyOk = true;
      final pageResult = outcome.page!;
      final mapped = _dedupeItems(pageResult.items);
      incoming.addAll(mapped);
      final hasMorePage = !pageResult.isEnd && mapped.isNotEmpty;
      if (hasMorePage) {
        _nextPageBySource[outcome.sourceId] =
            (pageBySource[outcome.sourceId] ?? 1) + 1;
      } else {
        _exhaustedSources.add(outcome.sourceId);
      }
    }
    ref.read(searchSourceIssuesProvider.notifier).set(issues);

    if (!anyOk && firstPage) {
      // 所有音源都失败：沿用原有的「错误态 + 重试」体验。
      final first = outcomes.firstWhere((o) => !o.ok);
      state = AsyncValue.error(
        first.timedOut ? TimeoutException('请求超时') : (first.error ?? '搜索失败'),
        StackTrace.current,
      );
      _hasMore = false;
      return;
    }

    final existing = firstPage ? const <Object>[] : (state.value ?? const []);
    final merged = _mergeIncoming(existing, incoming, type: type);
    _hasMore = plugins.any((p) => !_exhaustedSources.contains(p.id));
    state = AsyncValue.data(merged);
  }

  void _clearIssues() {
    ref.read(searchSourceIssuesProvider.notifier).clear();
  }

  List<Object> _mergeIncoming(
    List<Object> existing,
    List<Object> incoming, {
    required String type,
  }) {
    if (type == 'music' || incoming.any((item) => item is Track)) {
      final mergedTracks = mergeTrackResults(
        existing.whereType<Track>().toList(),
        incoming.whereType<Track>(),
      );
      final others = existing.where((item) => item is! Track).toList();
      return [...others, ...mergedTracks];
    }
    // 歌单 / 专辑 / 歌手：跨插件不做合并，只按「插件 + id」去重。
    final out = List<Object>.of(existing);
    final seen = <String>{for (final item in out) _collectionKey(item)};
    for (final item in incoming) {
      final key = _collectionKey(item);
      if (key.isNotEmpty && !seen.add(key)) continue;
      out.add(item);
    }
    return out;
  }

  /// 同一次返回内去重：曲目按宿主 identity，集合条目按「插件 + id」。
  static List<Object> _dedupeItems(List<Object> items) {
    final seen = <String>{};
    final out = <Object>[];
    for (final item in items) {
      final key = _collectionKey(item);
      if (key.isNotEmpty && key != ':' && !seen.add(key)) continue;
      out.add(item);
    }
    return out;
  }

  static String _collectionKey(Object item) {
    if (item is Track) {
      return item.identity.isNotEmpty
          ? item.identity
          : '${item.pluginId ?? ''}:${item.id ?? item.title}';
    }
    if (item is MediaItem) return '${item.pluginId ?? ''}:${item.id}';
    return '';
  }

  static String _issueMessage(Object? error) {
    if (error == null) return '不可用';
    final text = '$error'.trim();
    if (text.isEmpty) return '不可用';
    final message = text
        .replaceFirst(
          RegExp(r'^(Bad state|Exception|StateError|TimeoutException):\s*'),
          '',
        )
        .split('\n')
        .first
        .trim();
    if (message.isEmpty) return '不可用';
    return message.length <= 60 ? message : '${message.substring(0, 60)}…';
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
