import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../logging/app_logger.dart';
import 'tokens.dart';

/// 安装 release 下的 widget 错误占位。
///
/// Flutter 默认的 `ErrorWidget` 在 release 里是**一整块灰色**：用户只会看到
/// 界面塌了一块，既不知道出了什么问题，也没法反馈。debug 下 Flutter 自带的
/// 红屏 + 堆栈更适合开发，所以这里只在 release/profile 覆盖。
///
/// 设计约束（踩过的坑）：
/// 1. **不依赖 Theme / MediaQuery**。`ErrorWidget` 可能在 `MaterialApp`
///    之上（甚至根节点）被构建，那时没有 `Theme`、`Directionality`，
///    一用就抛第二个异常，把真正的错误盖掉。这里全部用显式样式与
///    `Directionality` 包裹。
/// 2. **不显示堆栈**。堆栈对用户没有意义，且可能包含文件路径。
///    摘要 + 「详情见日志」足够定位方向。
/// 3. **不吞异常**。错误本身已由 `FlutterError.onError` 写入日志；
///    这里只负责渲染占位，不重复上报。
void installErrorWidgetBuilder() {
  if (kDebugMode) return;
  ErrorWidget.builder = (details) {
    // 错误摘要写进日志：release 下用户看不到控制台，只能靠导出日志排查。
    // 与 FlutterError.onError 的记录不重复——那条带完整堆栈，这条带
    // 出错位置（context / library），两处互补。
    AppLogger.instance.error(
      LogModule.ui,
      '界面渲染失败，已用占位替代',
      fields: {
        'kind': describeError(details.exception),
        'where': elide('${details.context ?? details.library ?? ''}'),
      },
    );
    return _ErrorPlaceholder(
      summary: describeError(details.exception),
      location: _shortLocation(details),
    );
  };
}

/// 出错位置的一句话描述：优先 context，其次 library。
String _shortLocation(FlutterErrorDetails details) {
  final raw = '${details.context ?? details.library ?? ''}'.trim();
  return raw.isEmpty ? '' : elide(raw, max: 80);
}

/// 纯样式占位：不读 Theme、不读 MediaQuery、不做布局查询。
///
/// 用 [ColoredBox] + 显式 `TextStyle`，在 `MaterialApp` 之外也能安全构建。
class _ErrorPlaceholder extends StatelessWidget {
  const _ErrorPlaceholder({required this.summary, required this.location});

  final String summary;
  final String location;

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: ColoredBox(
        color: AppErrorPlaceholder.background,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.error_outline,
                  size: 32,
                  color: AppErrorPlaceholder.icon,
                ),
                const SizedBox(height: 8),
                const Text(
                  '这块内容渲染失败了',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: AppErrorPlaceholder.title,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  location.isEmpty ? summary : '$summary · $location',
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: AppErrorPlaceholder.message,
                    fontSize: 12,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  '详细原因见「设置 → 运行日志」',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: AppErrorPlaceholder.detail,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
