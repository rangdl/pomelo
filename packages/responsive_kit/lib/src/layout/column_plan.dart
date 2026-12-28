import 'dart:math' as math;

import '../band.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

/// 列规划默认量（逻辑像素），对应 Pomelo `AppLayout` 的量级。
///
/// 框架内只保留常量与可配置参数，不依赖应用层令牌。
abstract final class ColumnPlanMetrics {
  /// 侧栏展开宽度（默认 208）。
  static const double sidebarExpandedWidth = 208;

  /// 侧栏折叠宽度（默认 76）。
  static const double sidebarCollapsedWidth = 76;

  /// 右侧面板最小可用宽度。
  static const double panelMinWidth = 320;

  /// 右侧面板最大宽度。
  static const double panelMaxWidth = 420;

  /// 右侧面板理想宽度占比。
  static const double panelWidthFraction = 0.3;

  /// 面板宽度吸附的网格步长（4dp）。
  static const double panelGridStep = 4;

  /// 内容区最小宽度。
  static const double contentMinWidth = 400;

  /// 右侧面板理想宽度：`round(window.width * 0.3 / 4) * 4`，夹在 320..420。
  static double panelIdealWidth(double windowWidth) {
    final raw =
        (windowWidth * panelWidthFraction / panelGridStep).roundToDouble() *
        panelGridStep;
    return raw.clamp(panelMinWidth, panelMaxWidth);
  }
}

/// 单个窗口的列规划结果（不可变、纯函数求解）。
///
/// 只描述「左侧栏 + 内容 + 右侧面板」三列的显示与宽度，不接壳层；
/// 规则参考 dsh-Go 的 `AdaptiveLayout`：
/// - 非宽布局（`xs` / `sm`，含高度降级后的横屏手机）不出侧栏与面板；
/// - 宽布局（`md` / `lg`）下，面板先让位：内容区至少保留 [contentMinWidth]，
///   放不下最小面板宽度时面板不可用；
/// - 侧栏展开判定使用面板宽度的连续下界（`panelLowerBound`）而非 4dp
///   取整后的值，避免窗口连续拖宽经过 4dp 边界时侧栏反复折叠。
@immutable
class ColumnPlan {
  const ColumnPlan({
    required this.window,
    required this.padding,
    required this.band,
    required this.sidebarShown,
    required this.sidebarWidth,
    required this.panelAvailable,
    required this.panelShown,
    required this.panelWidth,
    required this.contentLeft,
    required this.contentWidth,
    required this.compactHeight,
    required this.wideLayout,
  });

  /// 非宽布局（单栏）的规划结果。
  factory ColumnPlan.singleColumn({
    required Size window,
    EdgeInsets padding = EdgeInsets.zero,
    WidthBand band = WidthBand.xs,
    ResponsiveBreakpoints breakpoints = const ResponsiveBreakpoints(),
  }) {
    return ColumnPlan(
      window: window,
      padding: padding,
      band: band,
      sidebarShown: false,
      sidebarWidth: 0,
      panelAvailable: false,
      panelShown: false,
      panelWidth: 0,
      contentLeft: 0,
      contentWidth: window.width,
      compactHeight: window.height < breakpoints.compactHeight,
      wideLayout: false,
    );
  }

  /// 求解一个窗口的列规划。
  ///
  /// [window] 整个窗口尺寸；[padding] 系统安全区；[sidebarOpen] /
  /// [panelOpen] 用户是否希望展开侧栏 / 打开面板；[band] 可显式覆盖
  /// （测试用），默认按 [breakpoints] 与窗口宽高计算。
  factory ColumnPlan.resolve({
    required Size window,
    EdgeInsets padding = EdgeInsets.zero,
    bool sidebarOpen = true,
    bool panelOpen = true,
    double sidebarExpandedWidth = ColumnPlanMetrics.sidebarExpandedWidth,
    double sidebarCollapsedWidth = ColumnPlanMetrics.sidebarCollapsedWidth,
    double contentMinWidth = ColumnPlanMetrics.contentMinWidth,
    ResponsiveBreakpoints breakpoints = const ResponsiveBreakpoints(),
    WidthBand? band,
  }) {
    final resolvedBand =
        band ?? resolveBand(window.width, breakpoints, height: window.height);
    final compactHeight = window.height < breakpoints.compactHeight;
    final wideLayout =
        resolvedBand == WidthBand.md || resolvedBand == WidthBand.lg;
    if (!wideLayout) {
      return ColumnPlan(
        window: window,
        padding: padding,
        band: resolvedBand,
        sidebarShown: false,
        sidebarWidth: 0,
        panelAvailable: false,
        panelShown: false,
        panelWidth: 0,
        contentLeft: padding.left,
        contentWidth: math.max(0, window.width - padding.left - padding.right),
        compactHeight: compactHeight,
        wideLayout: false,
      );
    }

    final inner = math.max(0.0, window.width - padding.left - padding.right);

    // 面板先让位：按折叠侧栏预留，内容至少保留 contentMinWidth。
    final room = inner - sidebarCollapsedWidth - contentMinWidth;
    final panelIdeal = ColumnPlanMetrics.panelIdealWidth(window.width);
    final panelCandidate = math.min(panelIdeal, room);
    final panelAvailable = panelCandidate >= ColumnPlanMetrics.panelMinWidth;
    final panelShown = panelAvailable && panelOpen;
    final panelWidth = panelAvailable ? panelCandidate : 0.0;

    // 侧栏展开：用面板宽度的连续下界做判定，避免 4dp 取整造成抖动。
    final panelLowerBound =
        (window.width * ColumnPlanMetrics.panelWidthFraction -
                ColumnPlanMetrics.panelGridStep / 2)
            .clamp(
              ColumnPlanMetrics.panelMinWidth,
              ColumnPlanMetrics.panelMaxWidth,
            );
    final sidebarRoom = inner - sidebarExpandedWidth - contentMinWidth;
    final sidebarFits = sidebarRoom >= (panelShown ? panelLowerBound : 0.0);
    final sidebarShown = sidebarOpen && sidebarFits;
    final sidebarWidth = sidebarShown
        ? sidebarExpandedWidth
        : sidebarCollapsedWidth;

    // 侧栏展开且面板同时显示时，把面板宽度吸附到内容区预算的 4dp 网格内。
    final fittedPanelWidth = panelShown && sidebarShown
        ? math.min(
            panelWidth,
            (sidebarRoom / ColumnPlanMetrics.panelGridStep).floorToDouble() *
                ColumnPlanMetrics.panelGridStep,
          )
        : panelWidth;

    final contentLeft = padding.left + sidebarWidth;
    final contentWidth = math.max(
      0.0,
      inner - sidebarWidth - (panelShown ? fittedPanelWidth : 0.0),
    );

    return ColumnPlan(
      window: window,
      padding: padding,
      band: resolvedBand,
      sidebarShown: sidebarShown,
      sidebarWidth: sidebarWidth,
      panelAvailable: panelAvailable,
      panelShown: panelShown,
      panelWidth: fittedPanelWidth,
      contentLeft: contentLeft,
      contentWidth: contentWidth,
      compactHeight: compactHeight,
      wideLayout: true,
    );
  }

  final Size window;
  final EdgeInsets padding;

  /// 解析后的宽度档（已包含高度降级）。
  final WidthBand band;

  /// 侧栏是否展开（否则显示折叠宽度）。
  final bool sidebarShown;

  /// 侧栏实际宽度：展开为 `sidebarExpandedWidth`，折叠为
  /// `sidebarCollapsedWidth`；非宽布局为 0。
  final double sidebarWidth;

  /// 窗口是否有足够空间容纳右侧面板。
  final bool panelAvailable;

  /// 右侧面板是否实际显示（可用且用户打开）。
  final bool panelShown;

  /// 右侧面板内容宽度：面板不可用时为 0；面板可用但未打开时保留可用宽度
  /// （`panelShown == false` 时仍可用于布局预算）。
  final double panelWidth;

  /// 内容区左边缘（含左侧安全区与侧栏宽度）。
  final double contentLeft;

  /// 内容区可用宽度。
  final double contentWidth;

  /// 窗口高度低于 `compactHeight`（如手机横屏）。
  final bool compactHeight;

  /// 是否为宽布局（`md` / `lg`）。
  final bool wideLayout;

  /// 是否单栏（非宽布局）。
  bool get isSingleColumn => !wideLayout;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ColumnPlan &&
          other.window == window &&
          other.padding == padding &&
          other.band == band &&
          other.sidebarShown == sidebarShown &&
          other.sidebarWidth == sidebarWidth &&
          other.panelAvailable == panelAvailable &&
          other.panelShown == panelShown &&
          other.panelWidth == panelWidth &&
          other.contentLeft == contentLeft &&
          other.contentWidth == contentWidth &&
          other.compactHeight == compactHeight &&
          other.wideLayout == wideLayout;

  @override
  int get hashCode => Object.hash(
    window,
    padding,
    band,
    sidebarShown,
    sidebarWidth,
    panelAvailable,
    panelShown,
    panelWidth,
    contentLeft,
    contentWidth,
    compactHeight,
    wideLayout,
  );

  @override
  String toString() =>
      'ColumnPlan(${band.name}, ${window.width}×${window.height}, '
      'sidebar: ${sidebarShown ? sidebarWidth : '—'}, '
      'panel: ${panelShown ? panelWidth : '—'}, '
      'content: $contentWidth)';
}
