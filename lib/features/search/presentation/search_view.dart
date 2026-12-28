import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/models/local_source.dart';
import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../playback/application/player_actions.dart';
import '../../playback/presentation/playback_providers.dart';
import '../../plugins/domain/plugin_record.dart';
import '../../plugins/presentation/plugin_providers.dart';
import '../../plugins/presentation/track_more.dart';
import 'search_providers.dart';

/// 搜索页主体:搜索框 + 类型筛选 + 结果列表。
///
/// 音源切换已上移到标题栏左侧(见 `PluginPickerButton`)。选中「全部音源」时
/// 并行请求所有可搜索插件并合并去重；选中单个插件时保持原有行为。
class SearchView extends ConsumerStatefulWidget {
  const SearchView({super.key});

  @override
  ConsumerState<SearchView> createState() => _SearchViewState();
}

class _SearchViewState extends ConsumerState<SearchView> {
  final _controller = TextEditingController();
  String _query = '';
  String _type = 'music';

  /// 上一次应用过默认类型的音源范围（插件 id 或「全部音源」哨兵值）。
  ///
  /// 用于区分「换了音源范围」（要按新范围重置类型）与「用户手动切类型」
  /// （不要被 build 里的纠正逻辑覆盖）。
  String? _typePluginId;
  int _page = 1;
  bool _loadingMore = false;

  /// 输入防抖：停止输入 450ms 后再真正发起搜索。
  Timer? _debounce;

  /// 搜索页的类型标签。
  ///
  /// **不含 `lyric`**：歌词搜索的结果是 [LyricCandidate]，不是曲目，
  /// 无法在「单曲列表」里展示；歌词版本选择走播放页的歌词来源按钮
  /// （见 `lyric_controls.dart` 的 `LyricSourceButton`），那里能按候选
  /// 逐条试听并选定版本。放在这里只会得到一个永远为空的标签页。
  static const _allTypes = <(String, String)>[
    ('music', '单曲'),
    ('sheet', '歌单'),
    ('artist', '歌手'),
    ('album', '专辑'),
  ];

  /// 当前选中插件支持的搜索类型标签（未声明 supportedSearchType 时展示常规类型）。
  List<(String, String)> _typesFor(PluginRecord plugin) {
    final allowed = plugin.supportedSearchTypes;
    if (allowed.isEmpty) return _allTypes;
    return _allTypes.where((t) => allowed.contains(t.$1)).toList();
  }

  /// 聚合模式下可用的搜索类型：取所有插件支持类型的并集；
  /// 任一插件未声明限制（空列表 = 全部支持）时直接展示全部类型。
  List<(String, String)> _typesForAll(List<PluginRecord> plugins) {
    final allowed = <String>{};
    for (final plugin in plugins) {
      final declared = plugin.supportedSearchTypes;
      if (declared.isEmpty) return _allTypes;
      allowed.addAll(declared);
    }
    final types = _allTypes.where((t) => allowed.contains(t.$1)).toList();
    return types.isEmpty ? _allTypes : types;
  }

  /// 换音源范围后，把当前类型纠正为支持的类型。
  ///
  /// 单插件模式优先用插件声明的 `defaultSearchType`（对齐 MusicFree），
  /// 聚合模式取第一个可用类型。只在**切换音源范围**时应用，用户在同一范围内
  /// 手动选过的类型不会被重置。
  void _ensureTypeSupported({
    required String scopeId,
    required List<(String, String)> types,
    String? preferred,
  }) {
    if (types.isEmpty) return;
    final switched = _typePluginId != scopeId;
    if (!switched && types.any((t) => t.$1 == _type)) return;
    final declared = preferred ?? '';
    final chosen = types.any((t) => t.$1 == declared)
        ? declared
        : types.first.$1;
    _typePluginId = scopeId;
    if (_type == chosen) return;
    _type = chosen;
    ref
        .read(searchResultsProvider.notifier)
        .set(const AsyncValue.data(<Object>[]));
    ref.read(searchSourceIssuesProvider.notifier).clear();
  }

  String get _typeLabel => _allTypes
      .firstWhere((t) => t.$1 == _type, orElse: () => _allTypes.first)
      .$2;

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  /// 输入变化：防抖后自动搜索；清空时立即清空结果。
  void _onChanged(String text) {
    setState(() {});
    _debounce?.cancel();
    final q = text.trim();
    if (q.isEmpty) return;
    _debounce = Timer(const Duration(milliseconds: 450), () {
      if (!mounted || _controller.text.trim() != q) return;
      _search(unfocus: false);
    });
  }

  Future<void> _search({bool unfocus = true}) async {
    // 手动搜索会取消还没触发的防抖，避免同一查询在 450ms 后再发一遍。
    _debounce?.cancel();
    final q = _controller.text.trim();
    if (q.isEmpty) return;
    final plugins = ref.read(searchablePluginsProvider);
    if (plugins.isEmpty) return;
    final selectedId = ref.read(selectedSearchPluginProvider);
    final allMode =
        isAllSearchSourcesSelected(selectedId) && plugins.length > 1;
    if (unfocus) FocusScope.of(context).unfocus();
    setState(() {
      _query = q;
      _page = 1;
    });
    unawaited(ref.read(searchHistoryProvider.notifier).add(q));
    final notifier = ref.read(searchResultsProvider.notifier);
    if (allMode) {
      await notifier.searchAll(plugins, q, page: 1, type: _type);
    } else {
      final plugin = plugins.firstWhere(
        (p) => p.id == selectedId,
        orElse: () => plugins.first,
      );
      await notifier.search(plugin, q, page: 1, type: _type);
    }
  }

  /// 切换搜索类型：清空旧结果；已有词则立即按新类型重搜。
  void _switchType(String type) {
    if (_type == type) return;
    setState(() {
      _type = type;
      _query = '';
      _page = 1;
    });
    ref.read(searchResultsProvider.notifier).reset();
    if (_controller.text.trim().isNotEmpty) _search();
  }

  Future<void> _loadMore() async {
    if (_loadingMore || _query.isEmpty) return;
    final plugins = ref.read(searchablePluginsProvider);
    if (plugins.isEmpty) return;
    final selectedId = ref.read(selectedSearchPluginProvider);
    final allMode =
        isAllSearchSourcesSelected(selectedId) && plugins.length > 1;
    setState(() => _loadingMore = true);
    final next = _page + 1;
    final notifier = ref.read(searchResultsProvider.notifier);
    try {
      if (allMode) {
        await notifier.searchAll(plugins, _query, page: next, type: _type);
      } else {
        final plugin = plugins.firstWhere(
          (p) => p.id == selectedId,
          orElse: () => plugins.first,
        );
        await notifier.search(plugin, _query, page: next, type: _type);
      }
    } finally {
      if (mounted) {
        setState(() {
          _page = next;
          _loadingMore = false;
        });
      }
    }
  }

  void _clearQuery() {
    _controller.clear();
    ref.read(searchResultsProvider.notifier).reset();
    setState(() {
      _query = '';
      _page = 1;
    });
  }

  @override
  Widget build(BuildContext context) {
    final plugins = ref.watch(searchablePluginsProvider);
    final selectedId = ref.watch(selectedSearchPluginProvider);
    final results = ref.watch(searchResultsProvider);
    final issues = ref.watch(searchSourceIssuesProvider);

    if (plugins.isEmpty) {
      return const EmptyState(
        icon: Icons.extension_off_rounded,
        title: '没有可用的搜索插件',
        message: '先到「插件管理」安装或启用一个支持搜索的插件。',
      );
    }
    final allMode =
        isAllSearchSourcesSelected(selectedId) && plugins.length > 1;
    final current = plugins.firstWhere(
      (p) => p.id == selectedId,
      orElse: () => plugins.first,
    );
    final types = allMode ? _typesForAll(plugins) : _typesFor(current);
    // 音源范围切换后可能不再支持当前类型：在 build 前纠正，避免请求注定为空。
    _ensureTypeSupported(
      scopeId: allMode ? kAllSearchSourcesId : current.id,
      types: types,
      preferred: allMode ? '' : current.defaultSearchType,
    );

    return ContentFrame(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.page,
              AppSpacing.xs,
              AppSpacing.page,
              0,
            ),
            child: TextField(
              controller: _controller,
              decoration: InputDecoration(
                hintText: '搜索$_typeLabel',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: SizedBox(
                  // 固定宽度：加载时是转圈、输入后是两个按钮，不固定会让
                  // 搜索框右侧宽度来回跳动。
                  width: AppLayout.searchSuffixWidth,
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: results.isLoading
                        ? const Padding(
                            padding: EdgeInsets.only(right: AppSpacing.md),
                            child: SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          )
                        : Row(
                            mainAxisSize: MainAxisSize.min,
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              if (_controller.text.isNotEmpty)
                                IconButton(
                                  tooltip: '清除',
                                  icon: const Icon(
                                    Icons.close_rounded,
                                    size: 18,
                                  ),
                                  onPressed: _clearQuery,
                                ),
                              IconButton(
                                tooltip: '搜索',
                                icon: const Icon(Icons.arrow_forward_rounded),
                                onPressed: () => _search(),
                              ),
                            ],
                          ),
                  ),
                ),
              ),
              textInputAction: TextInputAction.search,
              onChanged: _onChanged,
              onSubmitted: (_) => _search(),
            ),
          ),
          // 类型筛选:纯文字横排,选中 primary + w600,无 Chip 容器。
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.page,
              AppSpacing.xs,
              AppSpacing.page,
              AppSpacing.xs,
            ),
            child: Row(
              children: [
                for (final (value, label) in types)
                  Padding(
                    padding: const EdgeInsets.only(right: AppSpacing.lg),
                    child: _TypeTab(
                      label: label,
                      selected: _type == value,
                      onTap: () => _switchType(value),
                    ),
                  ),
                const Spacer(),
                Text(
                  allMode ? '全部音源 · ${plugins.length} 个' : current.displayName,
                  style: TextStyle(
                    fontSize: AppText.compact,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          if (issues.isNotEmpty) _issueBanner(issues),
          if (_query.isEmpty) _historyBar(),
          Expanded(
            child: results.when(
              loading: () => const SizedBox.shrink(),
              error: (e, _) => EmptyState(
                icon: Icons.error_outline_rounded,
                title: '搜索失败',
                message: '$e',
                actions: [
                  FilledButton.tonalIcon(
                    onPressed: () => _search(),
                    icon: const Icon(Icons.refresh_rounded),
                    label: const Text('重试'),
                  ),
                ],
              ),
              data: (items) {
                if (items.isEmpty) {
                  return _query.isEmpty
                      ? const EmptyState(
                          icon: Icons.search_rounded,
                          title: '开始搜索',
                          message: '输入关键词，按单曲 / 歌单 / 歌手 / 专辑查看结果。',
                        )
                      : EmptyState(
                          icon: Icons.search_off_rounded,
                          title: '没有找到相关结果',
                          message: '试试更短的关键词，或切换到「$_typeLabel」以外的类型。',
                          actions: [
                            FilledButton.tonalIcon(
                              onPressed: _clearQuery,
                              icon: const Icon(Icons.close_rounded),
                              label: const Text('清空关键词'),
                            ),
                          ],
                        );
                }
                return switch (_type) {
                  'music' => _trackResults(
                    items,
                    plugins: plugins,
                    allMode: allMode,
                  ),
                  _ => _collectionResults(items),
                };
              },
            ),
          ),
        ],
      ),
    );
  }

  /// 聚合搜索里不可用音源的提示条。
  Widget _issueBanner(List<SearchSourceIssue> issues) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.page,
        0,
        AppSpacing.page,
        AppSpacing.xs,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, size: 16, color: scheme.error),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              '不可用来源：${issues.map((e) => '${e.pluginName}（${e.message}）').join('、')}',
              style: TextStyle(fontSize: AppText.compact, color: scheme.error),
            ),
          ),
        ],
      ),
    );
  }

  /// 最近搜索（点击直接搜；可单条删除或全部清空）。
  Widget _historyBar() {
    final history = ref.watch(searchHistoryProvider);
    if (history.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.page,
        AppSpacing.xs,
        AppSpacing.page,
        0,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(
              top: AppSpacing.xs,
              right: AppSpacing.xs,
            ),
            child: Icon(
              Icons.history_rounded,
              size: 16,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          Expanded(
            child: Wrap(
              spacing: AppSpacing.xs,
              runSpacing: 2,
              children: [
                for (final q in history)
                  InputChip(
                    label: Text(
                      q,
                      style: const TextStyle(fontSize: AppText.compact),
                    ),
                    visualDensity: VisualDensity.compact,
                    onPressed: () {
                      _controller.text = q;
                      _search();
                    },
                    onDeleted: () =>
                        ref.read(searchHistoryProvider.notifier).remove(q),
                  ),
              ],
            ),
          ),
          IconButton(
            tooltip: '清空搜索历史',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.delete_sweep_rounded, size: 18),
            onPressed: () => ref.read(searchHistoryProvider.notifier).clear(),
          ),
        ],
      ),
    );
  }

  /// 滚动接近底部时自动加载下一页（桌面端滚轮也能连续翻）。
  Widget _withAutoLoad(Widget list) {
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification.metrics.extentAfter < 400 &&
            !_loadingMore &&
            ref.read(searchResultsProvider.notifier).hasMore) {
          _loadMore();
        }
        return false;
      },
      child: list,
    );
  }

  /// 单曲结果：分组卡片 + 点击播放。
  Widget _trackResults(
    List<Object> items, {
    required List<PluginRecord> plugins,
    required bool allMode,
  }) {
    final tracks = items.whereType<Track>().toList();
    final playing = ref.watch(nowPlayingProvider);
    return _withAutoLoad(
      ListView(
        padding: EdgeInsets.fromLTRB(
          AppSpacing.page,
          AppSpacing.sm,
          AppSpacing.page,
          pageBottomPadding(context, ref),
        ),
        children: [
          GroupCard(
            dividerIndent: AppSpacing.dividerIndentTrack,
            children: [
              for (final (i, item) in tracks.indexed)
                TrackTile(
                  item: item,
                  isPlaying: _isSameTrack(item, playing),
                  // 聚合模式始终标出来源；单插件模式只有多来源才需要标。
                  sourceLabels: allMode || item.trackSources.length > 1
                      ? _sourceLabels(item, plugins)
                      : const <String>[],
                  trailing: TrackMoreButton(item: item),
                  onTap: () => _play(tracks, i),
                ),
            ],
          ),
          const SizedBox(height: AppSpacing.lg),
          _loadMoreFooter(),
        ],
      ),
    );
  }

  /// 结果行上的来源标记：按曲目实际挂载的来源展示插件名。
  List<String> _sourceLabels(Track track, List<PluginRecord> plugins) {
    final names = <String>[];
    final byId = {for (final plugin in plugins) plugin.id: plugin.displayName};
    for (final source in track.trackSources) {
      if (source.isFileSource) {
        if (!names.contains('文件源')) names.add('文件源');
        continue;
      }
      final pluginId = source.pluginId ?? '';
      if (pluginId == kLocalPluginId) {
        if (!names.contains('本地音乐库')) names.add('本地音乐库');
        continue;
      }
      final key = source.sourceKey;
      final name =
          byId[pluginId] ??
          (key != null && key.isNotEmpty
              ? key
              : (pluginId.isEmpty ? '未知来源' : pluginId));
      if (!names.contains(name)) names.add(name);
    }
    return names;
  }

  /// 判断结果项是否为当前播放曲目（多来源曲目任一来源命中即可）。
  bool _isSameTrack(Track item, Track? playing) {
    if (playing == null) return false;
    final playingIds = {
      for (final source in playing.trackSources)
        if (source.identity.isNotEmpty) source.identity,
    };
    for (final source in item.trackSources) {
      if (source.identity.isNotEmpty && playingIds.contains(source.identity)) {
        return true;
      }
    }
    if ((item.pluginId ?? '') != (playing.pluginId ?? '')) return false;
    final id = item.identity.isNotEmpty ? item.identity : item.title;
    return id.isNotEmpty &&
        id == (playing.identity.isNotEmpty ? playing.identity : playing.title);
  }

  /// 歌单/专辑/歌手结果：带封面的行,点击进入详情页。
  Widget _collectionResults(List<Object> items) {
    final entries = items.whereType<MediaItem>().toList();
    final route = switch (_type) {
      'sheet' => '/sheet',
      'album' => '/album',
      _ => '/artist',
    };
    return ListView(
      padding: EdgeInsets.fromLTRB(
        AppSpacing.page,
        AppSpacing.sm,
        AppSpacing.page,
        pageBottomPadding(context, ref),
      ),
      children: [
        GroupCard(
          dividerIndent: AppSpacing.dividerIndentTrack,
          children: [
            for (final item in entries)
              CollectionRow(
                item: item,
                fallbackTitle: _typeLabel,
                onTap: () => context.push(route, extra: item),
              ),
          ],
        ),
        const SizedBox(height: AppSpacing.lg),
        _loadMoreFooter(),
      ],
    );
  }

  Widget _loadMoreFooter() {
    if (!ref.read(searchResultsProvider.notifier).hasMore) {
      return const SizedBox.shrink();
    }
    return Center(
      child: TextButton.icon(
        onPressed: _loadingMore ? null : _loadMore,
        icon: _loadingMore
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.expand_more_rounded),
        label: Text(_loadingMore ? '加载中…' : '加载更多'),
      ),
    );
  }

  /// 从搜索结果第 [index] 首开始播放，整个结果列表成为播放队列。
  Future<void> _play(List<Track> tracks, int index) async {
    _toast('解析中: ${tracks[index].title}');
    try {
      await ref.read(playerActionsProvider).playFromList(tracks, index);
    } catch (e) {
      if (!mounted) return;
      _toast('播放失败: $e', isError: true);
    }
  }

  void _toast(String message, {bool isError = false, bool isSuccess = false}) {
    if (isError) {
      TopToast.error(message);
    } else if (isSuccess) {
      TopToast.success(message);
    } else {
      TopToast.info(message);
    }
  }
}

/// 纯文字筛选标签。
class _TypeTab extends StatelessWidget {
  const _TypeTab({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      mouseCursor: AppInteraction.clickCursor,
      borderRadius: AppRadius.badgeBorder,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.xs,
          vertical: AppSpacing.xs,
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: AppText.rowTitle,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected ? scheme.primary : scheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}
