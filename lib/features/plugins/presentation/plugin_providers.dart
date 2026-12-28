import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/settings/settings_store.dart';
import '../compat/track_adapter.dart';
import '../data/plugin_repository.dart';
import '../domain/plugin_record.dart';
import '../runtime/pomelo_plugin_runtime.dart';

// ---------------------------------------------------------------------------
// 仓库与列表
// ---------------------------------------------------------------------------

/// 插件仓库（异步初始化，整个应用共享一份）。
final pluginRepositoryProvider = FutureProvider<PluginRepository>((ref) async {
  return PluginRepository.open();
});

/// 已安装插件列表。仓库发生变更后由调用方 `ref.invalidate` 刷新。
final pluginListProvider = FutureProvider<List<PluginRecord>>((ref) async {
  final repo = await ref.watch(pluginRepositoryProvider.future);
  return repo.plugins;
});

/// 可搜索的插件。
final searchablePluginsProvider = Provider<List<PluginRecord>>((ref) {
  final list = ref.watch(pluginListProvider).value ?? const [];
  return list
      .where((p) => p.enabled && p.supportedMethods.contains('search'))
      .toList();
});

// ---------------------------------------------------------------------------
// 选择状态
// ---------------------------------------------------------------------------

/// 「全部音源」聚合搜索在 [selectedSearchPluginProvider] 中的选中值。
///
/// 用哨兵值而不是 null：null 表示「用户还没选过，默认第一个插件」，
/// 与「显式选择全部音源」是两种语义。
const String kAllSearchSourcesId = '__all__';

/// 当前选择是否为「全部音源」。
bool isAllSearchSourcesSelected(String? id) => id == kAllSearchSourcesId;

/// 把选中值归一成单个插件 id：「全部音源」视为未指定单个插件。
///
/// 首页推荐 / 榜单这类只能跟随单个插件的区域用它回退到第一个插件。
String? singleSelectedSearchPluginId(String? id) =>
    isAllSearchSourcesSelected(id) ? null : id;

/// 启动时由 main() 注入上次选中的搜索插件 id。
final selectedSearchPluginInitializerProvider = Provider<String?>(
  (ref) => null,
);

class SelectedSearchPlugin extends Notifier<String?> {
  @override
  String? build() => ref.watch(selectedSearchPluginInitializerProvider);

  void select(String? id) {
    state = id;
    // 持久化：下次启动仍停留在上次选择的插件（测试未注入 store 时忽略）。
    try {
      unawaited(
        ref.read(settingsStoreProvider).patch({'selectedSearchPluginId': id}),
      );
    } catch (_) {
      // 未注入设置存储（如单测）时仅保留内存状态。
    }
  }
}

final selectedSearchPluginProvider =
    NotifierProvider<SelectedSearchPlugin, String?>(SelectedSearchPlugin.new);

// ---------------------------------------------------------------------------
// 运行时
// ---------------------------------------------------------------------------

/// 插件实例闲置多久后回收（每个插件独立 Isolate，不宜长驻）。
///
/// **当前选中的插件不受此限制**：它是用户正在用的那一个，回收后下次搜索
/// 要重新加载脚本（数百毫秒到数秒），且会丢掉脚本内的运行状态。
const Duration _idleTimeout = Duration(minutes: 10);

/// 某插件是否应当常驻（不参与闲置回收）。
///
/// 抽成纯函数便于单测：回收策略出错的表现很隐蔽——只是「下次搜索变慢」，
/// 不会报错，很难在真机上定位。
bool shouldKeepAlive({
  required String pluginId,
  required String? selectedPluginId,
}) => selectedPluginId != null && selectedPluginId == pluginId;

/// 插件运行时，按插件 **id** 缓存。
///
/// 不能用 autoDispose：`playItem` 里会先 `ref.read(...future)` 拿实例，
/// 若无其他监听者，provider 会在读取间隙被回收，导致引擎里已加载的
/// `__pluginModule` 丢失（实测报 "not defined"）。
///
/// 用 id 而不是 PluginRecord 对象做 key：插件更新/重装会产生新对象，
/// 旧对象做 key 会让旧引擎永久驻留。安装/更新/删除后调用方只需
/// `ref.invalidate(pluginRuntimeProvider(id))`，旧实例即随 provider 销毁。
final pluginRuntimeProvider =
    FutureProvider.family<PomeloPluginRuntime, String>((ref, pluginId) async {
      final repo = await ref.watch(pluginRepositoryProvider.future);
      final plugin = repo.plugins.where((p) => p.id == pluginId).firstOrNull;
      if (plugin == null) {
        throw StateError('插件不存在或已被移除: $pluginId');
      }
      // 当前选中的搜索插件常驻：用户随时可能搜，不该在两次操作之间被回收。
      //
      // 用 read + listen 而不是 watch：watch 会让**所有**已加载的插件实例
      // 在切换选中项时重建，正在播放的插件会被销毁（表现为切一下搜索插件
      // 就断播）。这里只在「本插件被选中/被取消选中」时调整回收策略。
      final rt = await PomeloPluginRuntime.create(
        // 稳定 id 用于插件存储与缓存命名空间（卸载清理也按它找文件）。
        storageOwnerId: plugin.id,
        // 插件脚本里的 console/lx.log 统一落盘，排查音源问题时能看到上下文。
        onLog: (tag, message, {String level = 'info'}) {
          final fields = {'plugin': tag};
          switch (level) {
            case 'error':
              AppLogger.instance.error(
                LogModule.plugin,
                message,
                fields: fields,
              );
            case 'warn':
              AppLogger.instance.warn(
                LogModule.plugin,
                message,
                fields: fields,
              );
            default:
              AppLogger.instance.info(
                LogModule.plugin,
                message,
                fields: fields,
              );
          }
        },
      );
      try {
        await rt.loadPlugin(
          plugin.source,
          name: plugin.platform,
          // PM 用类型化 settings；其它格式沿用字符串变量注入。
          userVariables: plugin.isPm ? plugin.settings : plugin.userVariables,
          // PM 登录凭证由宿主托管，注入插件 `ctx.auth`。
          auth: plugin.isPm ? plugin.authCredentials : null,
        );
      } catch (_) {
        await rt.dispose();
        rethrow;
      }

      // 注入归属信息：运行时据此把插件条目转成宿主模型（含 identity 规则）。
      rt.origin = TrackOrigin.of(plugin);

      // 闲置回收：每个插件独占一个 Isolate，长期驻留会累积内存。
      // 每次调用都重置计时，10 分钟无活动即销毁实例（下次使用会重新加载）。
      //
      // 选中的插件不挂计时器：它随时可能被搜索/首页用到，回收只会让下一次
      // 操作重新加载脚本。其余插件仍按闲置回收。
      Timer? idleTimer;
      void touch() {
        idleTimer?.cancel();
        // 选中状态每次现读：用户切换选中项后，本插件在下一次活动时就
        // 自动回到正确的回收策略，不需要重建实例。
        if (shouldKeepAlive(
          pluginId: pluginId,
          selectedPluginId: ref.read(selectedSearchPluginProvider),
        )) {
          idleTimer = null;
          return;
        }
        idleTimer = Timer(_idleTimeout, () {
          if (!ref.mounted) return;
          ref.invalidateSelf();
        });
      }

      rt.onActivity = touch;
      // 选中状态变化时立即调整：被选中就取消计时器，被取消选中就重新开始计时。
      // 不重建实例，只调整回收策略。
      ref.listen(selectedSearchPluginProvider, (_, next) {
        if (next == pluginId) {
          idleTimer?.cancel();
          idleTimer = null;
        } else {
          touch();
        }
      });
      // worker 超时被杀/异常退出：立即重建实例，别停在「假死」态。
      rt.onFatalClose = () {
        if (ref.mounted) ref.invalidateSelf();
      };
      // 自动续期成功后持久化新凭证（资料缺失时沿用旧资料）。
      rt.onAuthRefreshed = (credentials, profile) => repo.setAuth(
        plugin.id,
        credentials: credentials,
        profile: profile ?? plugin.authProfile,
      );
      touch();
      ref.onDispose(() {
        idleTimer?.cancel();
        unawaited(rt.dispose());
      });
      return rt;
    });
