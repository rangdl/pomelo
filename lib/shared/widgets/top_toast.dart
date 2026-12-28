import 'package:flutter/material.dart';
import 'package:toastification/toastification.dart';

import '../ui/tokens.dart';

/// 顶部提示浮层。
///
/// 页面底部常驻播放胶囊，SnackBar 无论 floating 还是 fixed 都会被它挡住或
/// 顶得很难看；这里统一改用屏幕**右上角**的轻量浮层：不挤占布局、不遮播放器。
///
/// 渲染交给 `toastification`：动画、自动消失、悬停暂停、点击关闭这些
/// 交互细节不必自己再写一遍。宿主只做三件事：
///
/// 1. 把包的位置与宽度约束成「右上角、内容自适应」——包本身按固定宽度
///    铺满浮层盒子，不在这里收窄，短提示会变成一条横贯屏幕的长条；
/// 2. 把配色换成项目的 `colorScheme`，不跟随包自带的蓝/绿/红；
/// 3. 同一时刻只保留一条提示（新提示替换旧提示），避免连点后堆叠。
///
/// 级别方法见 [TopToast]：`info` / `success` / `warning` / `error`。
class TopToastHost extends StatelessWidget {
  const TopToastHost({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ToastificationWrapper(
      config: const ToastificationConfig(
        // 右上角：桌面端不压住左侧导航栏，移动端不压住标题。
        alignment: Alignment.topRight,
        // 浮层盒子的宽度上限。窄屏时由布局约束自动收窄（见类注释），
        // 宽屏时到上限为止，提示不会再横贯整个窗口。
        itemWidth: AppToast.maxWidth,
        // 「同一时刻只有一条」由 [TopToast._show] 先 dismissAll 保证，
        // 不依赖 maxToastLimit：见那里的说明。
        animationDuration: AppToast.animationDuration,
        // 左右留出与页面一致的边距；顶部安全区由包内部叠加 viewPadding 处理。
        marginBuilder: _marginBuilder,
      ),
      child: child,
    );
  }
}

EdgeInsetsGeometry _marginBuilder(
  BuildContext context,
  AlignmentGeometry alignment,
) => const EdgeInsets.only(
  top: AppSpacing.sm,
  left: AppSpacing.md,
  right: AppSpacing.md,
);

/// 提示级别。级别只影响图标、配色与停留时长，调用方式完全一致。
enum TopToastLevel { info, success, warning, error }

extension on TopToastLevel {
  IconData get icon => switch (this) {
    TopToastLevel.info => Icons.info_outline_rounded,
    TopToastLevel.success => Icons.check_circle_outline_rounded,
    TopToastLevel.warning => Icons.warning_amber_rounded,
    TopToastLevel.error => Icons.error_outline_rounded,
  };

  Duration get duration => switch (this) {
    TopToastLevel.info || TopToastLevel.success => AppToast.infoDuration,
    TopToastLevel.warning => AppToast.warningDuration,
    TopToastLevel.error => AppToast.errorDuration,
  };
}

/// 顶部提示入口。
///
/// ```dart
/// TopToast.success('已保存');
/// TopToast.error('保存失败：$e');
/// ```
///
/// 四个级别都显式提供，不要在调用点用字符串或布尔值拼级别。
///
/// [onTap] 可选：传入后提示变为可点击（尾部多一个「查看」），点一下先收起
/// 提示再执行回调——用于「toast 展开为结果页」这类入口。
abstract final class TopToast {
  const TopToast._();

  static void info(String message, {VoidCallback? onTap}) =>
      _show(message, TopToastLevel.info, onTap: onTap);

  static void success(String message, {VoidCallback? onTap}) =>
      _show(message, TopToastLevel.success, onTap: onTap);

  static void warning(String message, {VoidCallback? onTap}) =>
      _show(message, TopToastLevel.warning, onTap: onTap);

  static void error(String message, {VoidCallback? onTap}) =>
      _show(message, TopToastLevel.error, onTap: onTap);

  /// 立即收起当前提示（切页、退出登录等场景用）。
  static void dismiss() => toastification.dismissAll(delayForAnimation: false);

  static void _show(
    String message,
    TopToastLevel level, {
    VoidCallback? onTap,
  }) {
    // 先收起上一条，再显示新的：`maxToastLimit: 1` 不够用——包的
    // `_addItemToList` 在插入后按 `notifications.length > limit` 移除
    // `notifications.last`，而新条插在头部，两者只差一帧时会出现
    // 「旧的还在播退出动画、新的还没进场」的空窗。显式收起更可控。
    toastification.dismissAll(delayForAnimation: false);
    toastification.showCustom(
      alignment: Alignment.topRight,
      animationDuration: AppToast.animationDuration,
      autoCloseDuration: level.duration,
      builder: (context, item) => _TopToastCard(
        item: item,
        message: message,
        level: level,
        onTap: onTap,
      ),
    );
  }
}

/// 单条提示的卡片。
///
/// 外层 [Align] 让卡片靠右并**按内容收缩**：提示短时是一枚小胶囊，
/// 长时到宽度上限后换行，而不是铺满整个浮层盒子。
class _TopToastCard extends StatelessWidget {
  const _TopToastCard({
    required this.item,
    required this.message,
    required this.level,
    this.onTap,
  });

  final ToastificationItem item;
  final String message;
  final TopToastLevel level;

  /// 非空时尾部显示「查看」，点一下收起提示并执行回调。
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isError = level == TopToastLevel.error;
    // 中性级别用反色表面（与 Material SnackBar 同一套语义，深浅主题都有足够
    // 对比度）；错误用 errorContainer 强化。不引入表外颜色（UI_DESIGN §2）。
    final background = isError ? scheme.errorContainer : scheme.inverseSurface;
    final foreground = isError
        ? scheme.onErrorContainer
        : scheme.onInverseSurface;
    final iconColor = isError ? scheme.onErrorContainer : scheme.inversePrimary;

    return Align(
      alignment: AlignmentDirectional.centerEnd,
      child: MouseRegion(
        // 鼠标停在提示上时暂停计时，读完再走。
        onEnter: (_) {
          if (item.isStarted) item.pause();
        },
        onExit: (_) {
          if (item.timeStatus == ToastTimeStatus.paused) item.start();
        },
        child: Semantics(
          liveRegion: true,
          container: true,
          label: message,
          child: Material(
            color: background,
            borderRadius: AppRadius.cardBorder,
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              mouseCursor: AppInteraction.clickCursor,
              // 点一下立即收起，不用等计时结束；带回调时接着执行回调。
              onTap: () {
                toastification.dismiss(item);
                onTap?.call();
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.lg,
                  vertical: AppSpacing.md,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(level.icon, size: AppToast.iconSize, color: iconColor),
                    const SizedBox(width: AppSpacing.sm),
                    Flexible(
                      child: Text(
                        message,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppText.rowTitle,
                          color: foreground,
                        ),
                      ),
                    ),
                    if (onTap != null) ...[
                      const SizedBox(width: AppSpacing.sm),
                      Text(
                        '查看',
                        style: TextStyle(
                          fontSize: AppText.compact,
                          fontWeight: FontWeight.w600,
                          color: foreground,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
