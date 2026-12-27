import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../features/home/presentation/home_screen.dart';
import '../features/home/presentation/recommend_browse_screen.dart';
import '../features/library/presentation/library_task_result_screen.dart';
import '../features/library/presentation/local_collection_screen.dart';
import '../features/library/presentation/playlist_detail_screen.dart';
import '../features/library/presentation/playlists_screen.dart';
import '../features/library/presentation/smart_playlist_editor_screen.dart';
import '../features/plugins/presentation/collection_screens.dart';
import '../features/plugins/presentation/library_screen.dart';
import '../features/plugins/presentation/fallback_chain_screen.dart';
import '../features/plugins/presentation/plugin_abilities_screen.dart';
import '../features/plugins/presentation/plugin_detail_screen.dart';
import '../features/plugins/presentation/plugin_settings_screen.dart';
import '../features/plugins/presentation/plugin_variables_screen.dart';
import '../features/plugins/presentation/plugin_manager_screen.dart';
import '../features/plugins/presentation/sheets_browse_screen.dart';
import '../features/plugins/presentation/toplists_screen.dart';
import '../features/plugins/presentation/toplist_detail_screen.dart';
import '../features/backup/presentation/backup_settings_screen.dart';
import '../features/download/presentation/downloads_screen.dart';
import '../features/dlna/presentation/dlna_screen.dart';
import '../features/filesource/presentation/file_sources_screen.dart';
import '../features/library/data/database.dart';
import '../features/library/domain/library_task_result.dart';
import '../features/search/presentation/search_screen.dart';
import '../features/settings/presentation/appearance_settings_screen.dart';
import '../features/settings/presentation/license_screen.dart';
import '../features/settings/presentation/logs_screen.dart';
import '../features/settings/presentation/nav_bar_settings_screen.dart';
import '../features/playback/presentation/equalizer_screen.dart';
import '../features/settings/presentation/playback_settings_screen.dart';
import '../features/settings/presentation/settings_screen.dart';
import '../features/settings/presentation/listening_stats_screen.dart';
import '../features/settings/presentation/storage_settings_screen.dart';
import '../features/playback/presentation/now_playing_bar.dart';
import '../features/plugins/presentation/plugin_picker_button.dart';
import '../shared/app_keys.dart';
import '../shared/layout/adaptive_app_shell.dart';
import 'detail_scaffold.dart';
import '../shared/models/media_item.dart';

/// 应用路由器。必须在 `ProviderScope` 内部创建：
/// 全局顶层构造的话，页面里的 ConsumerWidget 会找不到 scope。
final appRouterProvider = Provider<GoRouter>((ref) {
  return GoRouter(
    // 启动期提示（如检查更新）从非页面上下文弹弹层时需要拿到根 Navigator。
    navigatorKey: globalNavigatorKey,
    initialLocation: '/',
    routes: [
      // 一级页面收进 IndexedStack 壳:切分支/换断点不丢状态。
      StatefulShellRoute.indexedStack(
        builder: (context, state, navigationShell) => AdaptiveAppShell(
          navigationShell: navigationShell,
          // 壳层不 import feature：首屏与播放胶囊在这里装配。
          miniPlayer: ({aboveNavigation = false}) =>
              FloatingNowPlaying(aboveNavigation: aboveNavigation),
          homeTitleLeading: const PluginPickerButton(),
        ),
        branches: [
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/',
                builder: (context, state) => const HomeScreen(),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/library',
                builder: (context, state) => const LibraryScreen(),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/settings',
                builder: (context, state) => const SettingsScreen(),
              ),
            ],
          ),
        ],
      ),
      // 搜索页:从首页标题栏右侧按钮进入,宽屏仍保留左侧导航。
      GoRoute(
        path: '/search',
        builder: (context, state) =>
            const ShellDetailScaffold(child: SearchScreen()),
      ),
      // 设置页内的二级页：宽屏沿用左侧导航，详情内容显示在右栏（不再整页覆盖）。
      GoRoute(
        path: '/settings/appearance',
        builder: (context, state) =>
            const ShellDetailScaffold(child: AppearanceSettingsScreen()),
      ),
      GoRoute(
        path: '/settings/navbar',
        builder: (context, state) =>
            const ShellDetailScaffold(child: NavBarSettingsScreen()),
      ),
      GoRoute(
        path: '/settings/playback',
        builder: (context, state) =>
            const ShellDetailScaffold(child: PlaybackSettingsScreen()),
      ),
      GoRoute(
        path: '/settings/playback/equalizer',
        builder: (context, state) =>
            const ShellDetailScaffold(child: EqualizerScreen()),
      ),
      GoRoute(
        path: '/settings/storage',
        builder: (context, state) =>
            const ShellDetailScaffold(child: StorageSettingsScreen()),
      ),
      GoRoute(
        path: '/settings/file-sources',
        builder: (context, state) =>
            const ShellDetailScaffold(child: FileSourcesScreen()),
      ),
      GoRoute(
        path: '/settings/file-sources/edit',
        builder: (context, state) => ShellDetailScaffold(
          child: FileSourceEditScreen(
            existing: state.extra is FileSourceRow
                ? state.extra as FileSourceRow
                : null,
          ),
        ),
      ),
      GoRoute(
        path: '/settings/backup',
        builder: (context, state) =>
            const ShellDetailScaffold(child: BackupSettingsScreen()),
      ),
      GoRoute(
        path: '/settings/stats',
        builder: (context, state) =>
            const ShellDetailScaffold(child: ListeningStatsScreen()),
      ),
      GoRoute(
        path: '/downloads',
        builder: (context, state) =>
            const ShellDetailScaffold(child: DownloadsScreen()),
      ),
      GoRoute(
        path: '/settings/dlna',
        builder: (context, state) =>
            const ShellDetailScaffold(child: DlnaScreen()),
      ),
      GoRoute(
        path: '/plugins',
        builder: (context, state) =>
            const ShellDetailScaffold(child: PluginManagerScreen()),
      ),
      // 运行日志：查看/复制/导出/清空，方便反馈问题时附上现场。
      GoRoute(
        path: '/plugin-detail',
        builder: (context, state) => ShellDetailScaffold(
          child: PluginDetailScreen(pluginId: '${state.extra ?? ''}'),
        ),
      ),
      GoRoute(
        path: '/plugin-abilities',
        builder: (context, state) => ShellDetailScaffold(
          child: PluginAbilitiesScreen(pluginId: '${state.extra ?? ''}'),
        ),
      ),
      // 插件变量：输入框数量由插件声明决定，用子页面而非弹层。
      GoRoute(
        path: '/plugin-variables',
        builder: (context, state) => ShellDetailScaffold(
          child: PluginVariablesScreen(pluginId: '${state.extra ?? ''}'),
        ),
      ),
      // 插件设置：字段个数由 settingsSchema 决定，同样用子页面。
      GoRoute(
        path: '/plugin-settings',
        builder: (context, state) => ShellDetailScaffold(
          child: PluginSettingsScreen(pluginId: '${state.extra ?? ''}'),
        ),
      ),
      GoRoute(
        path: '/fallback-chain',
        builder: (context, state) =>
            const ShellDetailScaffold(child: FallbackChainScreen()),
      ),
      GoRoute(
        path: '/logs',
        builder: (context, state) =>
            const ShellDetailScaffold(child: LogsScreen()),
      ),
      // 开源许可：自己实现页面，避免 showLicensePage 的全屏路由盖住胶囊、
      // 以及它自带的 AppBar 与壳层标题栏叠成两层。
      GoRoute(
        path: '/licenses',
        builder: (context, state) =>
            const ShellDetailScaffold(child: LicenseScreen()),
      ),
      // extra 可传榜单 item,直接进入该榜单的歌曲列表(搜索发现区跳入用)。
      GoRoute(
        path: '/toplists',
        builder: (context, state) => ShellDetailScaffold(
          child: TopListsScreen(
            initialItem: state.extra is MediaItem
                ? state.extra as MediaItem
                : null,
          ),
        ),
      ),
      // 单个榜单的歌曲页：extra = {pluginId, item}。
      // 独立路由（不再在页面内部切换目录/歌曲），从首页进来返回即回首页。
      GoRoute(
        path: '/toplist-detail',
        builder: (context, state) {
          final extra = state.extra;
          final map = extra is Map ? extra : const {};
          final item = map['item'];
          return ShellDetailScaffold(
            child: TopListDetailScreen(
              pluginId: '${map['pluginId'] ?? ''}',
              item: item is MediaItem ? item : null,
            ),
          );
        },
      ),
      // 推荐歌单浏览(按标签分页)。
      GoRoute(
        path: '/sheets',
        builder: (context, state) =>
            const ShellDetailScaffold(child: SheetsBrowseScreen()),
      ),
      // 首页推荐分组「更多」：extra = {index, title}，按原始下标定位分组
      // （分组可能重名，不能按标题找）。
      GoRoute(
        path: '/recommend',
        builder: (context, state) {
          final extra = state.extra;
          final map = extra is Map ? extra : const {};
          final index = map['index'];
          return ShellDetailScaffold(
            child: RecommendBrowseScreen(
              index: index is int ? index : 0,
              title: '${map['title'] ?? ''}',
            ),
          );
        },
      ),
      // 歌单/专辑/歌手详情:extra 必须带宿主 MediaItem 本身(含 pluginId/sourceKey),否则按不可用处理。
      GoRoute(
        path: '/sheet',
        builder: (context, state) => ShellDetailScaffold(
          child: SheetScreen(
            item: state.extra is MediaItem ? state.extra as MediaItem : null,
          ),
        ),
      ),
      GoRoute(
        path: '/album',
        builder: (context, state) => ShellDetailScaffold(
          child: AlbumScreen(
            item: state.extra is MediaItem ? state.extra as MediaItem : null,
          ),
        ),
      ),
      GoRoute(
        path: '/artist',
        builder: (context, state) => ShellDetailScaffold(
          child: ArtistScreen(
            item: state.extra is MediaItem ? state.extra as MediaItem : null,
          ),
        ),
      ),
      // 本地歌单：列表页与详情页（extra 传歌单 id）。
      GoRoute(
        path: '/playlists',
        builder: (context, state) =>
            const ShellDetailScaffold(child: PlaylistsScreen()),
      ),
      GoRoute(
        path: '/playlist-detail',
        builder: (context, state) => ShellDetailScaffold(
          child: PlaylistDetailScreen(
            playlistId: state.extra is int ? state.extra as int : null,
          ),
        ),
      ),
      // 智能歌单规则编辑：字段多于弹层承载量，用独立子页（extra 传入参）。
      GoRoute(
        path: '/smart-playlist-edit',
        builder: (context, state) => ShellDetailScaffold(
          child: SmartPlaylistEditorScreen(
            args: state.extra is SmartPlaylistEditorArgs
                ? state.extra as SmartPlaylistEditorArgs
                : null,
          ),
        ),
      ),
      // 本地音乐库：专辑 / 歌手 / 流派详情（extra 传 LocalCollectionArgs）。
      GoRoute(
        path: '/local-album',
        builder: (context, state) => ShellDetailScaffold(
          child: LocalCollectionScreen(
            args: state.extra is LocalCollectionArgs
                ? state.extra as LocalCollectionArgs
                : null,
          ),
        ),
      ),
      GoRoute(
        path: '/local-artist',
        builder: (context, state) => ShellDetailScaffold(
          child: LocalCollectionScreen(
            args: state.extra is LocalCollectionArgs
                ? state.extra as LocalCollectionArgs
                : null,
          ),
        ),
      ),
      GoRoute(
        path: '/local-genre',
        builder: (context, state) => ShellDetailScaffold(
          child: LocalCollectionScreen(
            args: state.extra is LocalCollectionArgs
                ? state.extra as LocalCollectionArgs
                : null,
          ),
        ),
      ),
      // 扫描 / 归档结果页：extra 传单条结果；不传时展示本次会话的全部结果。
      GoRoute(
        path: '/library-task-result',
        builder: (context, state) => ShellDetailScaffold(
          child: LibraryTaskResultScreen(
            result: state.extra is LibraryTaskResult
                ? state.extra as LibraryTaskResult
                : null,
          ),
        ),
      ),
    ],
  );
});
