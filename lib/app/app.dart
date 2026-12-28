import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../features/library/data/local_archive_service.dart';
import '../features/library/domain/library_task_result.dart';
import '../features/library/presentation/library_task_providers.dart';
import '../features/library/presentation/local_library_providers.dart';
import '../shared/app_keys.dart';
import '../shared/responsive/app_responsive.dart';
import '../shared/widgets/top_toast.dart';
import 'player_shortcuts.dart';
import 'router.dart';
import 'scroll_behavior.dart';
import '../shared/settings/app_font.dart';
import '../shared/settings/theme_color.dart';
import '../shared/settings/theme_mode.dart';
import '../features/playback/presentation/playback_providers.dart';
import '../features/playback/presentation/desktop_lyric_sync_provider.dart';
import '../features/playback/application/listening_stats_tracker.dart';
import '../features/settings/presentation/startup_update_checker.dart';
import 'theme.dart';

class PomeloApp extends ConsumerWidget {
  const PomeloApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 挂上播放状态持久化监听（队列/索引/当前曲/播放模式变化即写盘）。
    ref.watch(playbackPersistenceProvider);
    // iOS 控制中心 / 锁屏歌词联动。
    ref.watch(lockScreenLyricSyncProvider);
    // Windows 桌面歌词独立窗口：同步歌词、播放位置、样式与窗口开关。
    ref.watch(desktopLyricSyncProvider);
    // 冷启动后把已保存的均衡器设置重新下发到新的播放器实例。
    ref.watch(equalizerBootstrapProvider);
    // 听歌统计：累计播放时长并节流落库。
    ref.watch(listeningStatsTrackerProvider);
    // 主题色变化时整体重建 ThemeData,全应用即时生效。
    final seedColor = ref.watch(themeColorProvider).color;
    // 字体切换同样重建 ThemeData,所有文字立即换用新字体。
    final fontFamily = ref.watch(appFontProvider).fontFamily;
    return MaterialApp.router(
      title: '柚子音乐',
      scaffoldMessengerKey: globalScaffoldMessengerKey,
      theme: pomeloTheme(Brightness.light, seedColor, fontFamily: fontFamily),
      darkTheme: pomeloTheme(
        Brightness.dark,
        seedColor,
        fontFamily: fontFamily,
      ),
      themeMode: ref.watch(themeModeOptionProvider.select((m) => m.themeMode)),
      routerConfig: ref.watch(appRouterProvider),
      // 桌面端也能用鼠标按住拖动滚动、并在到底后回弹，与移动端手感一致
      // （见 scroll_behavior.dart）。
      scrollBehavior: const PomeloScrollBehavior(),
      // 桌面端全局快捷键（空格播放/暂停、方向键快进快退等）。
      // 字号缩放限制在 1.0–1.3：桌面系统放大字体时不至于把列表行撑破。
      builder: (context, child) => MediaQuery.withClampedTextScaling(
        minScaleFactor: 1.0,
        maxScaleFactor: 1.3,
        child: MirroredSideInsets(
          child: AppResponsiveScope(
            child: TopToastHost(
              child: StartupUpdateChecker(
                child: ArchiveOutcomeListener(
                  child: PlayerShortcuts(
                    child: child ?? const SizedBox.shrink(),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 订阅「边听边存」归档结果：汇入任务结果列表，失败时弹可展开的提示。
///
/// 归档发生在播放代理的后台回调里（`LocalArchiveService`，不经过 Riverpod），
/// 装配层在这里把它的结果流接到 provider 与 Toast 上。
class ArchiveOutcomeListener extends ConsumerStatefulWidget {
  const ArchiveOutcomeListener({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<ArchiveOutcomeListener> createState() =>
      _ArchiveOutcomeListenerState();
}

class _ArchiveOutcomeListenerState
    extends ConsumerState<ArchiveOutcomeListener> {
  StreamSubscription<ArchiveTaskEvent>? _subscription;

  @override
  void initState() {
    super.initState();
    _subscription = LocalArchiveService.instance?.events.listen(_onEvent);
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  void _onEvent(ArchiveTaskEvent event) {
    if (!mounted) return;
    ref.read(libraryTaskResultsProvider.notifier).recordArchive(event);
    refreshLocalLibrary(ref);
    // 成功静默（边听边存开着时每首歌都会归档，逐条弹提示会吵）；
    // 失败才提示，且点一下可展开结果页看失败文件列表。
    if (event.succeeded) return;
    final result = ref
        .read(libraryTaskResultsProvider)
        .where((r) => r.key == kArchiveTaskKey)
        .firstOrNull;
    final router = ref.read(appRouterProvider);
    TopToast.error(
      '归档失败：${event.title.isEmpty ? event.path : event.title}',
      onTap: result == null
          ? null
          : () => router.push('/library-task-result', extra: result),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
