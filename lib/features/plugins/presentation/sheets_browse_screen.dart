import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/models/media_item.dart';
import '../../../shared/paging/paged_controller.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../application/plugin_content_service.dart';
import '../domain/plugin_record.dart';
import 'discover_providers.dart';

/// 推荐歌单：按插件提供的标签分页浏览歌单。
class SheetsBrowseScreen extends ConsumerStatefulWidget {
  const SheetsBrowseScreen({super.key});

  @override
  ConsumerState<SheetsBrowseScreen> createState() => _SheetsBrowseScreenState();
}

class _SheetsBrowseScreenState extends ConsumerState<SheetsBrowseScreen> {
  /// 初始化（找插件 / 拉标签）的状态。分页状态由 [_paged] 单独承载，两者都
  /// 是 AsyncValue；渲染上的 loading / 失败重试 / 空态统一交给 PagedView。
  ///
  /// 初始化不是分页流程，这里用 `AsyncValue<List<MediaItem>>` 直接表示
  /// 「拉标签」的进行中 / 失败 / 成功，避免为了复用组件而伪造分页。
  late final ValueNotifier<AsyncValue<List<MediaItem>>> _boot;
  late final PagedController<MediaItem> _paged;

  PluginRecord? _plugin;
  List<MediaItem> _tags = const [];
  MediaItem? _tag;

  /// 当前选中的标签分组（兼容层把 `_group` 放进了 description）。
  String? _group;

  int _bootGeneration = 0;

  @override
  void initState() {
    super.initState();
    _boot = ValueNotifier(const AsyncLoading());
    _paged = PagedController<MediaItem>(_loadPage);
    _bootstrap();
  }

  @override
  void dispose() {
    _bootGeneration += 1;
    _boot.dispose();
    _paged.dispose();
    super.dispose();
  }

  Future<({List<MediaItem> data, bool isEnd})> _loadPage(int page) {
    final plugin = _plugin!;
    final tag = _tag!;
    return ref
        .read(pluginContentServiceProvider)
        .fetchRecommendSheets(plugin, tag, page: page);
  }

  Future<void> _bootstrap() async {
    final generation = ++_bootGeneration;
    _boot.value = const AsyncLoading();
    try {
      // 跟随首页选中的插件：以前固定取「第一个支持推荐歌单的插件」，
      // 切换插件后内容完全不变，看起来像没生效。
      final target = ref.read(sheetPluginProvider);
      final tags = target == null
          ? const <MediaItem>[]
          : await ref
                .read(pluginContentServiceProvider)
                .fetchRecommendSheetTags(target);
      if (!mounted || generation != _bootGeneration) return;
      setState(() {
        _plugin = target;
        _tags = tags;
        _tag = tags.isNotEmpty ? tags.first : null;
        _group = tags.isNotEmpty ? tags.first.description : null;
      });
      _boot.value = AsyncData(tags);
      if (_tag != null) {
        await _paged.start();
      } else {
        _paged.reset();
      }
    } catch (error, stackTrace) {
      if (!mounted || generation != _bootGeneration) return;
      _boot.value = AsyncError(error, stackTrace);
    }
  }

  /// 首页切换插件后重新初始化（清空已加载的歌单，避免混着两个插件的内容）。
  void _rebind(PluginRecord plugin) {
    if (_plugin?.id == plugin.id) return;
    setState(() {
      _plugin = plugin;
      _tags = const [];
      _tag = null;
      _group = null;
    });
    _paged.reset();
    _bootstrap();
  }

  void _selectTag(MediaItem tag) {
    if (_tag?.id == tag.id) return;
    setState(() {
      _tag = tag;
      _group = tag.description;
    });
    _paged.start();
  }

  /// 标签栏：按插件的分组展示。
  ///
  /// MusicFree 的标签是「分组 → 标签」两层结构，平铺成一长条会难找。
  /// 只有一组时保持单行（大多数插件都是这种），多组时先选分组再看组内标签。
  List<Widget> _buildTagBar() {
    if (_tags.isEmpty) return const [];
    final groups = <String>[];
    for (final tag in _tags) {
      final g = tag.description;
      if (!groups.contains(g)) groups.add(g);
    }
    final grouped = groups.length > 1;
    final visible = grouped
        ? _tags.where((t) => t.description == _group).toList()
        : _tags;

    Widget chips(Iterable<MediaItem> items) => SizedBox(
      height: 44,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: items.length,
        separatorBuilder: (_, _) => const SizedBox(width: AppSpacing.sm),
        itemBuilder: (context, i) {
          final tag = items.elementAt(i);
          return TextFilterButton(
            label: tag.title.isEmpty ? '标签' : tag.title,
            selected: _tag?.id == tag.id,
            onTap: () => _selectTag(tag),
          );
        },
      ),
    );

    return [
      if (grouped) ...[
        SizedBox(
          height: 40,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: groups.length,
            separatorBuilder: (_, _) => const SizedBox(width: AppSpacing.sm),
            itemBuilder: (context, i) {
              final g = groups[i];
              final selected = g == _group;
              return TextFilterButton(
                label: g.isEmpty ? '全部' : g,
                selected: selected,
                // 切分组时默认选中该组第一个标签，避免停在空列表。
                onTap: () {
                  if (selected) return;
                  final first = _tags.firstWhere((t) => t.description == g);
                  _selectTag(first);
                },
              );
            },
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
      ],
      chips(visible),
    ];
  }

  @override
  Widget build(BuildContext context) {
    // 首页切换插件后，本页内容要跟着换（否则会被当成「切换没生效」）。
    ref.listen(sheetPluginProvider, (previous, next) {
      if (next != null && next.id != _plugin?.id) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _rebind(next);
        });
      }
    });
    return Scaffold(
      appBar: AppBar(title: const Text('推荐歌单')),
      body: _buildBody(),
    );
  }

  /// 把标签栏与内容装进同一个可滚动区，供 loading / empty 态复用：
  /// 切换标签时标签栏不应跟着整页转圈消失。
  Widget _withTagBar(Widget content) => ListView(
    padding: EdgeInsets.fromLTRB(
      AppSpacing.page,
      AppSpacing.sm,
      AppSpacing.page,
      pageBottomPadding(context, ref),
    ),
    children: [
      ..._buildTagBar(),
      const SizedBox(height: AppSpacing.sm),
      content,
    ],
  );

  Widget _buildBody() {
    return ValueListenableBuilder<AsyncValue<List<MediaItem>>>(
      valueListenable: _boot,
      builder: (context, boot, _) {
        if (boot.isLoading) {
          return const Center(child: CircularProgressIndicator());
        }
        if (boot.hasError) {
          return EmptyState(
            icon: Icons.error_outline_rounded,
            title: '加载推荐歌单失败',
            message: '${boot.error}',
            actions: [
              FilledButton.tonalIcon(
                onPressed: _bootstrap,
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('重试'),
              ),
            ],
          );
        }
        // 初始化成功但没有插件：给出明确引导，而不是空网格。
        if (_plugin == null) {
          return const EmptyState(
            icon: Icons.queue_music_rounded,
            title: '没有可用的推荐歌单',
            message: '当前插件没有实现 getRecommendSheetTags。',
          );
        }
        return PagedView<MediaItem>(
          controller: _paged,
          errorTitle: '加载歌单失败',
          // 切标签后首屏重新加载：标签栏保留，只有内容区转圈。
          loading: _withTagBar(
            const Padding(
              padding: EdgeInsets.all(AppSpacing.xl),
              child: Center(child: CircularProgressIndicator()),
            ),
          ),
          empty: _withTagBar(
            const EmptyState(
              icon: Icons.queue_music_rounded,
              title: '暂无歌单',
              message: '换个标签试试。',
            ),
          ),
          builder: (context, state) => ListView(
            padding: EdgeInsets.fromLTRB(
              AppSpacing.page,
              AppSpacing.sm,
              AppSpacing.page,
              pageBottomPadding(context, ref),
            ),
            children: [
              ..._buildTagBar(),
              const SizedBox(height: AppSpacing.sm),
              GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: AdaptiveGrid.delegate(
                  context,
                  childAspectRatio: 0.72,
                  spacing: AppSpacing.gridGap,
                ),
                itemCount: state.items.length,
                itemBuilder: (context, i) {
                  final sheet = state.items[i];
                  return PosterCard(
                    title: sheet.title.isEmpty ? '歌单' : sheet.title,
                    subtitle: sheet.description,
                    coverUrl: sheet.artwork.isEmpty ? null : sheet.artwork,
                    onTap: () => context.push('/sheet', extra: sheet),
                  );
                },
              ),
              PagedFooter<MediaItem>(controller: _paged, state: state),
            ],
          ),
        );
      },
    );
  }
}
