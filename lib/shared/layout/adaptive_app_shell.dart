import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'nav_bar_capsule.dart';
import '../ui/motion.dart';
import '../ui/page_bottom_inset.dart';
import '../ui/tokens.dart';
import '../responsive/app_responsive.dart';

/// 导航目标（首页 / 曲库 / 设置）。详情页复用时保持同一份定义。
const List<(IconData, String)> appNavDestinations = [
  (Icons.home_rounded, '首页'),
  (Icons.favorite_rounded, '曲库'),
  (Icons.settings_rounded, '设置'),
];

const List<String> _appNavTitles = ['柚子音乐', '曲库', '设置'];

/// 当前选中的导航分支。
///
/// 详情页（榜单/歌单/插件管理等）不在外壳的 IndexedStack 里，需要靠这个
/// 状态让它们左侧导航栏的高亮与进入前保持一致。
class ActiveBranchNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void set(int index) => state = index;
}

final activeBranchProvider = NotifierProvider<ActiveBranchNotifier, int>(
  ActiveBranchNotifier.new,
);

/// 应用外壳:标题栏与导航集中在这唯一一层,页面组件只提供内容。
///
/// - tablet/desktop:左侧导航(图标在左、文字在右,贯穿整个窗口高度),
///   折叠/展开按 `WidthBand`（sm 折叠 76，md/lg 展开 208）；
/// - mobile:底部玻璃导航栏。
///
/// 导航形态按 `DeviceTier` 决定，宽度折叠按 `WidthBand` 决定（规范 §3）。
/// 断点切换只换导航形态,[StatefulNavigationShell] 的 IndexedStack
/// 不重建,各分支的滚动位置与表单状态在拖动窗口大小时保留。
///
/// 壳层本身属于 `shared/`，不能 import 任何 feature。首屏与播放胶囊这类
/// 业务组件由装配层（`app/router.dart`）通过 [miniPlayer] /
/// [homeTitleLeading] 注入：壳层只决定“放在哪”，不决定“放什么”。
class AdaptiveAppShell extends ConsumerWidget {
  const AdaptiveAppShell({
    super.key,
    required this.navigationShell,
    required this.miniPlayer,
    required this.homeTitleLeading,
  });

  final StatefulNavigationShell navigationShell;

  /// 迷你播放条工厂（各分支与详情页共用同一个 widget 实现）。
  ///
  /// [aboveNavigation] 为 true 时返回“叠在底部导航栏上方”的变体；
  /// 移动端与桌面端需要的边距不同，交给实现方自己处理。
  final Widget Function({bool aboveNavigation}) miniPlayer;

  /// 首页标题栏左侧入口（当前是插件切换）。
  final Widget homeTitleLeading;

  void _goBranch(WidgetRef ref, int index) {
    ref.read(activeBranchProvider.notifier).set(index);
    navigationShell.goBranch(index);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final index = navigationShell.currentIndex;
    final isHome = index == 0;
    final title = Text(_appNavTitles[index.clamp(0, _appNavTitles.length - 1)]);

    // 路由跳转（如深链到 /settings）时同步高亮，详情页才能继承正确分支。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (ref.read(activeBranchProvider) != index) {
        ref.read(activeBranchProvider.notifier).set(index);
      }
    });

    return ResponsiveBuilder(
      builder: (context, tier, band) {
        final wide = tier != DeviceTier.mobile;
        final collapsed = band == WidthBand.sm;

        // 首页标题栏:左侧插件切换,右侧搜索入口。
        // 首页标题栏自管三段布局（含右侧搜索入口），因此 title 占满整条
        // AppBar、不再留 actions 槽位，中间标题才是屏幕正中。
        final appBar = AppBar(
          centerTitle: !isHome,
          titleSpacing: isHome ? 0 : AppSpacing.sm,
          title: isHome
              ? _HomeTitleBar(
                  onSearch: () => context.push('/search'),
                  leading: homeTitleLeading,
                )
              : title,
        );

        if (wide) {
          // 宽屏没有底部导航胶囊：把实测高度清零，避免切回窄屏前残留旧值。
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!context.mounted) return;
            if (ref.read(floatingInsetsProvider).navHeight != 0) {
              ref.read(floatingInsetsProvider.notifier).setNavHeight(0);
            }
          });
          // 桌面/平板：左侧导航贯穿整个窗口高度，右侧是标题栏 + 内容区。
          return Scaffold(
            body: Row(
              children: [
                AppSideNavigation(
                  currentIndex: index.clamp(0, appNavDestinations.length - 1),
                  width: collapsed
                      ? AppLayout.sideNavCollapsed
                      : AppLayout.sideNavExpanded,
                  collapsed: collapsed,
                  onTap: (i) => _goBranch(ref, i),
                ),
                const VerticalDivider(width: 1),
                Expanded(
                  child: Scaffold(
                    appBar: appBar,
                    body: _ShellBody(
                      miniPlayer: miniPlayer(),
                      child: navigationShell,
                    ),
                  ),
                ),
              ],
            ),
          );
        }
        // 移动端：底部导航与迷你播放胶囊一起作为浮层叠在内容之上，
        // 内容可延伸到它们下方（沉浸感），而不是被导航条顶开。
        return Scaffold(
          appBar: appBar,
          body: Stack(
            children: [
              Positioned.fill(child: navigationShell),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    miniPlayer(aboveNavigation: true),
                    _GlassBottomNavigation(
                      destinations: appNavDestinations,
                      currentIndex: index,
                      onTap: (i) => _goBranch(ref, i),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 首页标题栏：左侧插件切换，右侧搜索入口。
///
/// 首页不开居中标题，标题栏只用满宽的三段式：左侧插件、右侧搜索，
/// 中间留空，不显示「柚子音乐」文字。
class _HomeTitleBar extends StatelessWidget {
  const _HomeTitleBar({required this.onSearch, required this.leading});

  final VoidCallback onSearch;
  final Widget leading;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        // 左侧：插件切换；宽屏时品牌在侧栏，这里依然保留切换入口。
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(left: AppSpacing.sm),
              child: leading,
            ),
          ),
        ),
        // 右侧放搜索入口，与左段等宽，中段才能真正居中。
        Expanded(
          child: Align(
            alignment: Alignment.centerRight,
            child: IconButton(
              tooltip: '搜索',
              icon: const Icon(Icons.search_rounded),
              onPressed: onSearch,
            ),
          ),
        ),
      ],
    );
  }
}

/// 内容区 + 浮在内容之上的迷你播放胶囊。
class _ShellBody extends StatelessWidget {
  const _ShellBody({required this.child, required this.miniPlayer});

  final Widget child;
  final Widget miniPlayer;

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        Positioned.fill(child: child),
        Positioned(left: 0, right: 0, bottom: 0, child: miniPlayer),
      ],
    );
  }
}

/// 桌面端左侧导航：图标在左、文字在右的横排。
///
/// 与移动端的「图标在上文字在下」明确区分；选中态用整块圆角高亮覆盖
/// 图标 + 文字，宽度/底色/字重/字色一起过渡。
class AppSideNavigation extends StatelessWidget {
  const AppSideNavigation({
    super.key,
    required this.currentIndex,
    required this.width,
    required this.onTap,
    this.collapsed = false,
    this.destinations = appNavDestinations,
  });

  final List<(IconData, String)> destinations;
  final int currentIndex;
  final double width;

  /// 折叠为纯图标栏(medium 断点),用 Tooltip 补足文字。
  final bool collapsed;
  final ValueChanged<int> onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: width,
      color: scheme.surfaceContainerLowest,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                collapsed ? 0 : AppSpacing.lg,
                AppSpacing.lg,
                collapsed ? 0 : AppSpacing.lg,
                AppSpacing.xl,
              ),
              child: collapsed
                  ? Center(
                      child: Icon(
                        Icons.graphic_eq_rounded,
                        color: scheme.primary,
                        size: 22,
                      ),
                    )
                  : Row(
                      children: [
                        Icon(
                          Icons.graphic_eq_rounded,
                          color: scheme.primary,
                          size: 22,
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Text(
                          '柚子音乐',
                          style: TextStyle(
                            fontSize: AppText.detailTitle,
                            fontWeight: FontWeight.w700,
                            color: scheme.onSurface,
                          ),
                        ),
                      ],
                    ),
            ),
            for (final (i, (icon, label)) in destinations.indexed)
              _SideNavItem(
                icon: icon,
                label: label,
                selected: i == currentIndex,
                collapsed: collapsed,
                onTap: () => onTap(i),
              ),
          ],
        ),
      ),
    );
  }
}

/// 单个侧栏导航项：整行（图标 + 文字）一起做选中动画。
class _SideNavItem extends StatelessWidget {
  const _SideNavItem({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.collapsed = false,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool collapsed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final duration = AppMotion.of(context, AppMotion.quick);
    final iconColor = selected ? scheme.primary : scheme.onSurfaceVariant;
    // AnimatedDefaultTextStyle 会替换整棵子树的默认样式，不继承主题字体，
    // 必须从 bodyMedium 派生，否则中文回退到系统字体。
    final baseTextStyle =
        Theme.of(context).textTheme.bodyMedium ?? const TextStyle();

    final content = Material(
      color: Colors.transparent,
      child: InkWell(
        mouseCursor: AppInteraction.clickCursor,
        borderRadius: AppRadius.cardBorder,
        onTap: onTap,
        child: AnimatedContainer(
          duration: duration,
          curve: AppMotion.standardCurve,
          padding: EdgeInsets.symmetric(
            horizontal: collapsed ? 0 : AppSpacing.md,
            vertical: collapsed ? 12 : 10,
          ),
          decoration: BoxDecoration(
            color: selected
                ? scheme.primary.withValues(alpha: 0.14)
                : Colors.transparent,
            borderRadius: AppRadius.cardBorder,
          ),
          child: collapsed
              // 折叠态图标必须居中：AnimatedContainer 在 stretch 下默认靠左。
              ? Center(child: Icon(icon, size: 22, color: iconColor))
              : Row(
                  children: [
                    TweenAnimationBuilder<double>(
                      tween: Tween(begin: 0, end: selected ? 1.0 : 0.0),
                      duration: duration,
                      curve: AppMotion.standardCurve,
                      builder: (context, t, child) => Icon(
                        icon,
                        size: 20,
                        color: Color.lerp(
                          scheme.onSurfaceVariant,
                          scheme.primary,
                          t,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.md),
                    Expanded(
                      child: AnimatedDefaultTextStyle(
                        duration: duration,
                        curve: AppMotion.standardCurve,
                        style: baseTextStyle.copyWith(
                          fontSize: AppText.rowTitle,
                          fontWeight: selected
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: selected
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                        ),
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );

    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: collapsed ? AppSpacing.md : AppSpacing.sm,
        vertical: 2,
      ),
      child: collapsed ? Tooltip(message: label, child: content) : content,
    );
  }
}

/// 移动端底部玻璃导航栏。
///
/// 具体实现见 [NavBarCapsule]（设置页预览复用同一个组件）。
class _GlassBottomNavigation extends ConsumerWidget {
  const _GlassBottomNavigation({
    required this.destinations,
    required this.currentIndex,
    required this.onTap,
  });

  final List<(IconData, String)> destinations;
  final int currentIndex;
  final ValueChanged<int> onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // SafeArea:全面屏手势机型上玻璃条不能压到手势区。
    // 宽度与迷你播放胶囊共用 floatingMaxWidth,两侧留白也一致。
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.floatingSideInset,
          0,
          AppSpacing.floatingSideInset,
          6,
        ),
        child: Align(
          alignment: Alignment.bottomCenter,
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: AppSpacing.floatingMaxWidth,
            ),
            child: FloatingHeightReporter(
              onHeightChanged: (height) {
                ref.read(floatingInsetsProvider.notifier).setNavHeight(height);
              },
              child: NavBarCapsule(
                destinations: destinations,
                currentIndex: currentIndex,
                onTap: onTap,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
