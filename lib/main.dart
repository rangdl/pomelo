import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:window_manager/window_manager.dart';

import 'app/app.dart';
import 'features/backup/data/backup_config.dart';
import 'features/dlna/application/dlna_renderer_target.dart';
import 'features/dlna/application/dlna_discovery_controller.dart';
import 'features/dlna/presentation/dlna_device_sheet.dart';
import 'features/dlna/application/dlna_cast_controller.dart';
import 'features/playback/application/source_plan.dart';
import 'features/playback/application/source_resolver.dart';
import 'features/playback/data/audio_player_service.dart';
import 'features/playback/presentation/desktop_lyric_window.dart';
import 'features/playback/data/media_kit_hot_restart_guard.dart';
import 'features/playback/data/media_proxy_server.dart';
import 'features/playback/data/playback_store.dart';
import 'features/playback/presentation/playback_providers.dart';
import 'features/plugins/data/plugin_bootstrap.dart';
import 'features/plugins/data/plugin_repository.dart';
import 'features/plugins/domain/fallback_chain.dart';
import 'features/plugins/presentation/plugin_providers.dart';
import 'features/plugins/runtime/pomelo_plugin_runtime.dart';
import 'features/library/data/database.dart';
import 'features/filesource/data/file_source_repository.dart';
import 'features/filesource/data/network_file_sources.dart';
import 'features/library/data/local_archive_service.dart';
import 'features/library/data/track_library_repository.dart';
import 'features/plugins/presentation/library_providers.dart';
import 'shared/logging/app_logger.dart';
import 'shared/media/media_contract.dart';
import 'shared/ui/error_placeholder.dart';
import 'shared/ui/page_bottom_inset.dart';
import 'shared/settings/app_font.dart';
import 'shared/settings/cache_limit.dart';
import 'shared/settings/equalizer.dart';
import 'shared/settings/nav_animation.dart';
import 'shared/settings/nav_bar_style.dart';
import 'shared/settings/offline_library.dart';
import 'shared/settings/playback_resilience.dart';
import 'shared/settings/settings_store.dart';
import 'shared/settings/theme_color.dart';
import 'shared/settings/theme_mode.dart';
import 'shared/settings/tls_policy.dart';

const _defaultWindowSize = Size(1080, 720);
// 最小窗口不再高于 expanded 断点（840），保证小窗口下也能走到紧凑布局。
const _minimumWindowSize = Size(720, 480);
const _windowStateFileName = 'window_state.json';

/// 单实例锁文件句柄：持有到进程退出，由系统释放。
RandomAccessFile? _instanceLock;

Future<void> main(List<String> args) async {
  // 桌面歌词独立窗口：同一份 bundle 的第二个 Flutter 引擎由原生以该参数启动，
  // 不初始化数据库/音频/插件，只渲染原生转发的歌词。
  if (args.contains('--desktop-lyric')) {
    runDesktopLyricWindow();
    return;
  }
  // 全局兜底：未捕获的异步异常也写入日志，桌面端不至于无痕退出。
  runZonedGuarded(
    () async {
      // 启动分段计时：卡住时能从日志看出停在哪一步。
      final bootWatch = Stopwatch()..start();
      void mark(String stage) => AppLogger.instance.info(
        LogModule.app,
        '启动阶段',
        fields: {
          'stage': stage,
          'elapsedMs': '${bootWatch.elapsedMilliseconds}',
        },
      );

      WidgetsFlutterBinding.ensureInitialized();
      // 日志最先初始化：之后所有模块的 AppLogger 调用都能落盘。
      await AppLogger.instance.init();
      // release 下 widget 报错不能只显示灰块：换成可读占位并记日志。
      // debug 下保留 Flutter 自带红屏，方便看堆栈。
      installErrorWidgetBuilder();
      mark('日志初始化');
      // 同一时间只允许一个播放器实例，避免两个进程抢音频设备与缓存文件。
      if (!await _acquireSingleInstance()) {
        AppLogger.instance.warn(LogModule.app, '已有一个实例在运行，退出本次启动');
        exit(0);
      }
      mark('单实例锁');
      // 热重启时 media_kit 会 quit 上一轮遗留的 mpv 句柄，但那些句柄上的唤醒
      // 回调已随旧 Isolate 失效，直接 quit 会让进程跳到已释放内存而崩溃。
      clearStaleMediaKitHandles();
      MediaKit.ensureInitialized();
      // 插件 env.appVersion 需要真实版本号；提前取好，首次加载插件就不为空。
      await PomeloPluginRuntime.primeAppVersion();
      mark('读取版本号');
      if (_supportsWindowManager) {
        await _setUpWindow();
        mark('窗口初始化');
      }
      // 预加载 shader 字节码，避免首帧卡顿（移动端底部导航栏仍用玻璃）。
      //
      // 必须带超时：iOS 走 Metal 多趟 shader 预加载，某些设备/系统状态下
      // 这个 Future 可能一直不完成（表现为「白屏但进程还活着」）。超时后
      // 跳过预热继续启动——玻璃组件会在首次渲染时按需加载 shader，
      // 最坏情况只是首帧略慢，不会挡住整个应用。
      await LiquidGlassWidgets.initialize()
          .timeout(const Duration(seconds: 8))
          .catchError((Object e, StackTrace s) {
            AppLogger.instance.warn(
              LogModule.app,
              '玻璃效果初始化失败或超时，已跳过预热',
              fields: {'kind': describeError(e)},
              exception: e,
              stack: s,
            );
          });
      mark('玻璃效果预热');
      final settingsStore = await SettingsStore.open();
      final initialThemeMode = await loadThemeModeOption(settingsStore);
      final initialThemeColor = await loadThemeColor(settingsStore);
      final initialAudioQuality = await loadAudioQuality(settingsStore);
      final initialCacheLimit = cacheLimitFromStore(settingsStore);
      final initialBackupConfig = BackupConfig.fromStore(settingsStore);
      final initialTlsPolicy = tlsPolicyFromStore(settingsStore);
      final initialNavAnimation = navAnimationFromStore(settingsStore);
      final initialNavMetrics = NavBarMetrics.fromStore(settingsStore);
      final initialBreaker = CircuitBreakerConfig.fromStore(settingsStore);
      final initialFailureLimit = ConsecutiveFailureLimit.fromStore(
        settingsStore,
      );
      final initialChains = FallbackChains.fromStore(settingsStore);
      final initialEqualizer = EqualizerConfig.fromStore(settingsStore);
      // 自定义字体在这里完成注册，首帧就用用户选中的字体。
      final initialFont = await loadAppFontSelection(settingsStore);
      mark('读取设置');

      // 本地媒体库：打开 SQLite。旧 JSON 格式不再兼容，不在这里做迁移。
      final libraryDb = await LibraryDatabase.open();
      final libraryRepo = TrackLibraryRepository(libraryDb);
      // 插件仓库也走同一个库实例：若各自 open 会开第二条连接，SQLite 下
      // 两个连接写同一文件会互相等锁。
      PluginRepository.attachDatabase(libraryDb);
      mark('本地媒体库就绪');

      // 播放快照现在也在库里，必须等库打开、迁移跑完再读。
      final playbackSnapshot = await loadPlaybackSnapshot(database: libraryDb);

      // 插件初始化搬到首帧之后：插件源码可能数 MB（含全部脚本），
      // 串行 await 会拉长白屏。pluginRepositoryProvider 已是 FutureProvider，
      // 谁先 await 谁触发（单例保证只加载一次），这里先预热即可。
      unawaited(_bootstrapPlugins());

      // 本地媒体服务：播放器与封面统一走 127.0.0.1，由服务端取流/取图并落盘缓存。
      final linkCache = await MediaLinkCache.open();
      MediaLinkCache.instance = linkCache;
      MediaProxyServer.instance = await MediaProxyServer.start();
      MediaProxyServer.instance?.linkCache = linkCache;
      MediaProxyServer.instance?.maxCacheBytes = initialCacheLimit.bytes;
      // 用户选择放宽证书校验时，启动即按该策略新建连接。
      MediaProxyServer.instance?.allowInvalidCertificate =
          initialTlsPolicy.allowInvalidCertificate;
      // 「边听边存」：完整缓存归档进本地音乐库（写标签 → 复制到用户目录 →
      // 入库本地来源 → 延迟删除缓存）。开关关闭时不认领，缓存保持原行为。
      final archiveService = LocalArchiveService(
        repo: libraryRepo,
        proxy: MediaProxyServer.instance!,
        isEnabled: () =>
            settingsStore.read<bool>(kOfflineLibraryEnabledKey) ?? false,
        // 每次归档时按当前设置解析目录，设置页改了存储位置立即生效。
        resolveDirectory: () => resolveLocalLibraryDirectory(
          customPath: settingsStore.read<String>(kLocalLibraryPathKey),
        ),
      );
      MediaProxyServer.instance?.onAudioCached = archiveService.claim;
      // 界面侧（app/ 装配层）订阅归档结果，汇总到任务结果页。
      LocalArchiveService.instance = archiveService;
      // 注册网络文件源（WebDAV / SFTP / SMB / NFS）的构建工厂；
      // 文件源读取器在请求时按配置行构建实例，未注册会抛 UnsupportedError。
      registerNetworkFileSources();
      // 文件源读取器：代理不依赖 Riverpod，由这里注入「按文件源 id + 相对
      // 路径取缓存实例并按 Range 读取」的实现。实例由仓库缓存复用，配置行
      // 每次请求现查，设置页改了根路径/凭据后自动驱逐旧连接。
      final fileSourceRepo = FileSourceRepository(libraryDb);
      MediaProxyServer.instance?.fileSourceStat = (fileSourceId, path) async {
        final source = await fileSourceRepo.openSourceById(fileSourceId);
        if (source == null) return null;
        return source.stat(path);
      };
      MediaProxyServer.instance?.fileSourceReader =
          (fileSourceId, path, {range}) async {
            final source = await fileSourceRepo.openSourceById(fileSourceId);
            if (source == null) return null;
            return source.openRead(path, range: range);
          };
      // 把具体实现注入 shared 层的约定钩子：shared 不认识代理类，
      // 但设置项变更要能立刻作用到代理上。
      artworkUrlRewriter = (url) => MediaProxyServer.instance?.coverUrl(url);
      mediaRuntimeHooks = MediaRuntimeHooks(
        applyCacheLimit: (bytes) {
          final server = MediaProxyServer.instance;
          if (server == null) return;
          server.maxCacheBytes = bytes;
          unawaited(server.enforceLimit());
        },
        applyTlsPolicy: ({required allowInvalidCertificate}) {
          MediaProxyServer.instance?.allowInvalidCertificate =
              allowInvalidCertificate;
        },
        readUsage: () async =>
            await MediaProxyServer.instance?.usage() ?? MediaCacheUsage.empty,
        clearAudioCache: () async =>
            await MediaProxyServer.instance?.clearAudioCache(),
        clearCoverCache: () async =>
            await MediaProxyServer.instance?.clearCoverCache(),
        clearLinkCache: () async => await MediaLinkCache.instance?.clear(),
      );
      mark('媒体服务启动');
      // 环境快照：用户报问题时导出的日志会带上这些，省去一轮来回追问。
      // 放在媒体服务启动之后，才能记录到实际监听的端口。
      unawaited(_recordLogEnvironment());
      // 启动时先按上限清理一次，避免上次遗留的缓存无限增长。
      unawaited(
        MediaProxyServer.instance?.enforceLimit() ?? Future<void>.value(),
      );

      // 播放下沉到前台 Service：切后台 / 锁屏也能继续播放并可被系统控制。
      // 平台侧激活音频会话可能长时间不回，见 [_initAudioService] 的超时降级。
      final audioHandler = await _initAudioService();
      mark('音频服务初始化');

      // 恢复上次的音量与播放速度。
      final savedVolume = settingsStore.read<num>('volume')?.toDouble();
      if (savedVolume != null) {
        await audioHandler.setVolume(savedVolume.clamp(0, 100).toDouble());
      }
      final savedSpeed = settingsStore.read<num>('speed')?.toDouble();
      if (savedSpeed != null && savedSpeed != 1.0) {
        await audioHandler.setSpeed(savedSpeed);
      }

      mark('准备 runApp');
      runApp(
        ProviderScope(
          overrides: [
            settingsStoreProvider.overrideWithValue(settingsStore),
            themeModeInitializerProvider.overrideWithValue(initialThemeMode),
            themeColorInitializerProvider.overrideWithValue(initialThemeColor),
            audioQualityInitializerProvider.overrideWithValue(
              initialAudioQuality,
            ),
            cacheLimitInitializerProvider.overrideWithValue(initialCacheLimit),
            backupConfigInitializerProvider.overrideWithValue(
              initialBackupConfig,
            ),
            tlsPolicyInitializerProvider.overrideWithValue(initialTlsPolicy),
            navAnimationInitializerProvider.overrideWithValue(
              initialNavAnimation,
            ),
            navBarMetricsInitializerProvider.overrideWithValue(
              initialNavMetrics,
            ),
            circuitBreakerInitializerProvider.overrideWithValue(initialBreaker),
            consecutiveFailureLimitInitializerProvider.overrideWithValue(
              initialFailureLimit,
            ),
            fallbackChainsInitializerProvider.overrideWithValue(initialChains),
            equalizerConfigInitializerProvider.overrideWithValue(
              initialEqualizer,
            ),
            appFontInitializerProvider.overrideWithValue(initialFont),
            selectedSearchPluginInitializerProvider.overrideWithValue(
              settingsStore.read<String>('selectedSearchPluginId'),
            ),
            playbackSnapshotInitializerProvider.overrideWithValue(
              playbackSnapshot,
            ),
            trackLibraryRepositoryProvider.overrideWith((ref) => libraryRepo),
            libraryDatabaseProvider.overrideWithValue(libraryDb),
            audioPlayerProvider.overrideWithValue(audioHandler),
            // 媒体服务与链接缓存端口：业务代码通过 provider 获取，不再直接读全局单例。
            mediaProxyServerProvider.overrideWithValue(
              MediaProxyServer.instance,
            ),
            mediaLinkStoreProvider.overrideWithValue(linkCache),
            // 远端投送（DLNA）目标工厂与局域网媒体规划器：由装配层注入，
            // 避免 features/playback 反向依赖 features/dlna。
            remoteTargetFactoryProvider.overrideWith((ref) {
              return (targetKey) async {
                final devices = ref.read(dlnaDiscoveryProvider).devices;
                for (final device in devices) {
                  if (device.udn != targetKey) continue;
                  if (!device.available) return null;
                  return DlnaRendererTarget(device: device);
                }
                return null;
              };
            }),
            remoteMediaPlannerProvider.overrideWith(
              (ref) => (item, proxy) async {
                if (proxy == null) return null;
                final planner = SourcePlanner(
                  SourceResolver(
                    ref,
                    linkCache: ref.read(mediaLinkStoreProvider),
                  ),
                );
                return planner.buildLanMedia(
                  item,
                  proxy: proxy,
                  quality: ref.read(audioQualityProvider).musicFreeValue,
                );
              },
            ),
            remoteCastPickerProvider.overrideWith(
              (ref) => (context) async {
                final device = await showDlnaDevicePicker(context);
                if (device == null) return;
                final item = ref.read(nowPlayingProvider);
                if (item == null) return;
                await ref.read(dlnaCastProvider.notifier).cast(item, device);
              },
            ),
            // 页面底部留白要知道迷你胶囊是否显示（没有在播的曲目时不留空）。
            // shared/ 不能 import features/playback/，所以在这里接。
            miniPlayerVisibleProvider.overrideWith(
              (ref) => ref.watch(nowPlayingProvider) != null,
            ),
          ],
          child: LiquidGlassWidgets.wrap(
            // 让玻璃组件的亮暗跟随应用主题，而不是系统
            brightnessResolver: Theme.maybeBrightnessOf,
            child: const PomeloApp(),
          ),
        ),
      );
    },
    (error, stack) {
      // 兜底记录（zone 内未捕获的异步异常）。
      AppLogger.instance.error(
        LogModule.app,
        '未捕获异常',
        fields: {'kind': describeError(error)},
        exception: error,
        stack: stack,
      );
    },
  );
}

/// 初始化音频前台服务，并对平台侧应答加超时。
///
/// [AudioService.init] 里真正可能长时间不返回的是 `_platform.configure`
/// （iOS 上即 AVAudioSession 激活）。这类挂起在真机上并不罕见，而它恰好
/// 发生在 `runApp` 之前——没有超时就是永久白屏。
///
/// 超时后降级为直接构造的 [AudioPlayerService]：播放、歌词、队列全部照常，
/// 只是不再经过音频服务桥接——即没有锁屏/通知栏媒体控制、切后台可能被
/// 系统回收。这比卡在白屏上要好得多，用户至少能进应用并导出日志。
Future<AudioPlayerService> _initAudioService() async {
  try {
    return await AudioService.init<AudioPlayerService>(
      builder: () => AudioPlayerService(),
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'com.pomelo.pomelo.audio',
        androidNotificationChannelName: 'Pomelo 播放',
        androidNotificationOngoing: true,
        androidStopForegroundOnPause: true,
      ),
    ).timeout(const Duration(seconds: 10));
  } on TimeoutException {
    AppLogger.instance.warn(
      LogModule.app,
      '音频服务初始化超时，降级为无媒体控制的播放器',
      fields: {'seconds': '10'},
    );
    return AudioPlayerService();
  } catch (e, s) {
    AppLogger.instance.error(
      LogModule.app,
      '音频服务初始化失败，降级为无媒体控制的播放器',
      fields: {'kind': describeError(e)},
      exception: e,
      stack: s,
    );
    return AudioPlayerService();
  }
}

/// 后台预热插件仓库：加载 plugins.json 做老数据的类型归一化。
///
/// 放在首帧之后执行（unawaited），避免数 MB 的插件源码读取阻塞启动。
Future<void> _bootstrapPlugins() async {
  try {
    final pluginRepo = await PluginRepository.open();
    await preparePluginRepository(pluginRepo);
  } catch (e, s) {
    AppLogger.instance.error(
      LogModule.plugin,
      '插件初始化异常',
      fields: {'kind': describeError(e)},
      exception: e,
      stack: s,
    );
  }
}

/// 采集日志用的环境快照（版本、系统、插件列表、媒体服务地址）。
/// 用户报「播放不了 / 封面不显示」时，这几项往往比日志正文更能说明问题：
/// 先确认版本对不对、插件是不是那一个、代理有没有起来。
Future<void> _recordLogEnvironment() async {
  try {
    final info = await PackageInfo.fromPlatform();
    final repo = await PluginRepository.open();
    AppLogger.instance.setEnvironment({
      '版本': '${info.version} (${info.buildNumber})',
      '系统': '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
      '媒体服务': MediaProxyServer.instance?.baseUrl ?? '未启动',
      '插件数': '${repo.plugins.length}',
      '启用插件': repo.enabledPlugins
          .map((p) => '${p.platform}(${p.version})')
          .join(', '),
    });
    AppLogger.instance.debug(LogModule.app, '日志环境快照已采集');
  } catch (e) {
    // 环境采集失败不影响启动。
    AppLogger.instance.warn(
      LogModule.app,
      '采集日志环境失败',
      fields: {'kind': describeError(e)},
      exception: e,
    );
  }
}

bool get _supportsWindowManager =>
    Platform.isWindows || Platform.isLinux || Platform.isMacOS;

/// 获取单实例文件锁；已被其它实例占用时返回 false。
///
/// 只有「锁确实被另一个实例持有」才返回 false 让调用方退出；打不开锁文件、
/// 平台不支持文件锁等环境异常一律返回 true 继续启动——否则用户会看到
/// 「双击图标、无窗口、无日志」的假死（注释与实现必须一致）。
Future<bool> _acquireSingleInstance() async {
  if (_instanceLock != null) return true;
  final RandomAccessFile handle;
  try {
    final dir = await getApplicationSupportDirectory();
    final file = File('${dir.path}${Platform.pathSeparator}pomelo.lock');
    handle = await file.open(mode: FileMode.write);
  } catch (e) {
    // 连锁文件都打不开（目录不可写/权限被拒/平台不支持）：不该阻止启动。
    AppLogger.instance.warn(
      LogModule.app,
      '单实例锁不可用，继续启动',
      fields: {'kind': describeError(e)},
    );
    return true;
  }
  try {
    await handle.lock(FileLock.exclusive);
  } on FileSystemException {
    // 文件能打开却拿不到锁：确实是另一个实例在占用。
    try {
      await handle.close();
    } catch (_) {}
    return false;
  } catch (_) {
    // 平台不支持文件锁等：视为「单实例保护不可用」，继续启动。
    try {
      await handle.close();
    } catch (_) {}
    return true;
  }
  // 不关闭句柄：锁随进程存活，退出时由操作系统释放。
  _instanceLock = handle;
  return true;
}

/// 恢复上次的窗口位置/大小；没有记录时居中显示，并在后续移动、缩放时保存窗口状态。
Future<void> _setUpWindow() async {
  await windowManager.ensureInitialized();
  final savedBounds = await _loadWindowBounds();

  final options = WindowOptions(
    size: savedBounds?.size ?? _defaultWindowSize,
    minimumSize: _minimumWindowSize,
    center: savedBounds == null,
    title: '柚子音乐',
  );

  await windowManager.waitUntilReadyToShow(options, () async {
    if (savedBounds != null) {
      await windowManager.setBounds(savedBounds);
    }
    await windowManager.show();
    await windowManager.focus();
  });

  windowManager.addListener(_WindowBoundsSaver());
}

Future<File> _windowStateFile() async {
  final directory = await getApplicationSupportDirectory();
  return File(
    '${directory.path}${Platform.pathSeparator}$_windowStateFileName',
  );
}

Future<Rect?> _loadWindowBounds() async {
  try {
    final file = await _windowStateFile();
    if (!await file.exists()) return null;
    final data = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    final bounds = Rect.fromLTWH(
      (data['left'] as num).toDouble(),
      (data['top'] as num).toDouble(),
      (data['width'] as num).toDouble(),
      (data['height'] as num).toDouble(),
    );
    if (bounds.width < _minimumWindowSize.width ||
        bounds.height < _minimumWindowSize.height) {
      return null;
    }
    // 上次可能在已拔掉的副屏上：位置完全落在可见范围外就丢弃，改为居中。
    if (!_isBoundsReachable(bounds)) return null;
    return bounds;
  } catch (_) {
    return null;
  }
}

/// 粗略判断窗口是否还「够得着」。
///
/// Flutter 不提供显示器坐标，只能拿到各屏尺寸；这里用「所有屏宽度之和」
/// 作为虚拟桌面宽度、最大高度作为高度，避免把副屏上的正常位置误判为越界，
/// 同时能拦掉「拔掉副屏后窗口跑到 4000px 之外」的情况。
bool _isBoundsReachable(Rect bounds) {
  try {
    final displays = WidgetsBinding.instance.platformDispatcher.displays;
    if (displays.isEmpty) return true;
    var totalWidth = 0.0;
    var maxHeight = 0.0;
    for (final d in displays) {
      final ratio = d.devicePixelRatio <= 0 ? 1.0 : d.devicePixelRatio;
      totalWidth += d.size.width / ratio;
      final h = d.size.height / ratio;
      if (h > maxHeight) maxHeight = h;
    }
    // 标题栏至少留一点在桌面范围内，用户才拖得回来。
    final titleBarX = bounds.left + bounds.width / 2;
    return titleBarX > 0 &&
        titleBarX < totalWidth &&
        bounds.top > -10 &&
        bounds.top < maxHeight - 40;
  } catch (_) {
    return true;
  }
}

Future<void> _saveWindowBounds(Rect bounds) async {
  try {
    final file = await _windowStateFile();
    await file.writeAsString(
      jsonEncode({
        'left': bounds.left,
        'top': bounds.top,
        'width': bounds.width,
        'height': bounds.height,
      }),
    );
  } catch (_) {
    // 窗口状态保存失败不影响正常使用
  }
}

class _WindowBoundsSaver extends WindowListener {
  Timer? _timer;

  void _scheduleSave() {
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 300), _save);
  }

  Future<void> _save() async {
    // 最大化/最小化/全屏时记录的是临时尺寸，恢复普通状态后才保存
    if (await windowManager.isMaximized() ||
        await windowManager.isMinimized() ||
        await windowManager.isFullScreen()) {
      return;
    }
    await _saveWindowBounds(await windowManager.getBounds());
  }

  @override
  void onWindowResize() => _scheduleSave();

  @override
  void onWindowResized() => _scheduleSave();

  @override
  void onWindowMove() => _scheduleSave();

  @override
  void onWindowMoved() => _scheduleSave();

  @override
  void onWindowBlur() => _scheduleSave();

  @override
  void onWindowUnmaximize() => _scheduleSave();

  @override
  void onWindowRestore() => _scheduleSave();
}
