import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:responsive_kit/responsive_kit.dart';

void main() {
  group('非宽布局', () {
    test('915×412 高度降级为 xs → 单栏', () {
      final plan = ColumnPlan.resolve(window: const Size(915, 412));
      expect(plan.band, WidthBand.xs);
      expect(plan.compactHeight, isTrue);
      expect(plan.wideLayout, isFalse);
      expect(plan.isSingleColumn, isTrue);
      expect(plan.sidebarShown, isFalse);
      expect(plan.sidebarWidth, 0);
      expect(plan.panelAvailable, isFalse);
      expect(plan.panelShown, isFalse);
      expect(plan.panelWidth, 0);
      expect(plan.contentWidth, 915);
      expect(plan.contentLeft, 0);
    });

    test('600×900 → sm 单栏', () {
      final plan = ColumnPlan.resolve(window: const Size(600, 900));
      expect(plan.band, WidthBand.sm);
      expect(plan.compactHeight, isFalse);
      expect(plan.isSingleColumn, isTrue);
      expect(plan.sidebarShown, isFalse);
      expect(plan.sidebarWidth, 0);
      expect(plan.panelShown, isFalse);
      expect(plan.contentWidth, 600);
    });

    test('单栏时内容宽度扣除安全区', () {
      final plan = ColumnPlan.resolve(
        window: const Size(390, 844),
        padding: const EdgeInsets.only(left: 10, right: 10),
      );
      expect(plan.contentLeft, 10);
      expect(plan.contentWidth, 370);
    });
  });

  group('宽布局', () {
    test('840×700 → md，侧栏折叠，面板可用', () {
      final plan = ColumnPlan.resolve(window: const Size(840, 700));
      expect(plan.band, WidthBand.md);
      expect(plan.wideLayout, isTrue);
      expect(plan.compactHeight, isFalse);
      expect(plan.panelAvailable, isTrue);
      expect(plan.panelShown, isTrue);
      expect(plan.panelWidth, 320);
      expect(plan.sidebarShown, isFalse);
      expect(plan.sidebarWidth, ColumnPlanMetrics.sidebarCollapsedWidth);
      expect(plan.contentLeft, 76);
      expect(plan.contentWidth, 840 - 76 - 320);
      expect(plan.contentWidth, greaterThanOrEqualTo(400));
    });

    test('880×600 → md，面板 320，侧栏折叠', () {
      final plan = ColumnPlan.resolve(window: const Size(880, 600));
      expect(plan.band, WidthBand.md);
      expect(plan.panelAvailable, isTrue);
      expect(plan.panelShown, isTrue);
      expect(plan.panelWidth, 320);
      expect(plan.sidebarShown, isFalse);
      expect(plan.sidebarWidth, 76);
      expect(plan.contentLeft, 76);
      expect(plan.contentWidth, 880 - 76 - 320);
    });

    test('1280×800 → lg，侧栏展开 208，面板理想宽度 384', () {
      final plan = ColumnPlan.resolve(window: const Size(1280, 800));
      expect(plan.band, WidthBand.lg);
      expect(plan.panelAvailable, isTrue);
      expect(plan.panelShown, isTrue);
      expect(plan.panelWidth, 384);
      expect(plan.sidebarShown, isTrue);
      expect(plan.sidebarWidth, 208);
      expect(plan.contentLeft, 208);
      expect(plan.contentWidth, 1280 - 208 - 384);
    });

    test('面板宽度夹在 320..420 并对齐 4dp', () {
      expect(ColumnPlanMetrics.panelIdealWidth(800), 320);
      expect(ColumnPlanMetrics.panelIdealWidth(1200), 360);
      expect(ColumnPlanMetrics.panelIdealWidth(1280), 384);
      expect(ColumnPlanMetrics.panelIdealWidth(2000), 420);
    });

    test('面板关闭时内容区变宽', () {
      final open = ColumnPlan.resolve(window: const Size(1280, 800));
      final closed = ColumnPlan.resolve(
        window: const Size(1280, 800),
        panelOpen: false,
      );
      expect(closed.panelAvailable, isTrue);
      expect(closed.panelShown, isFalse);
      // 面板关闭时仍保留可用宽度供再次打开；只有不可用时才为 0。
      expect(closed.panelWidth, 384);
      expect(closed.contentWidth, greaterThan(open.contentWidth));
    });

    test('侧栏关闭时折叠为 76', () {
      final plan = ColumnPlan.resolve(
        window: const Size(1280, 800),
        sidebarOpen: false,
      );
      expect(plan.sidebarShown, isFalse);
      expect(plan.sidebarWidth, 76);
      expect(plan.panelWidth, 384);
    });

    test('自定义侧栏/内容最小宽度', () {
      final plan = ColumnPlan.resolve(
        window: const Size(1280, 800),
        sidebarExpandedWidth: 240,
        sidebarCollapsedWidth: 64,
        contentMinWidth: 500,
      );
      expect(plan.sidebarWidth, anyOf(240, 64));
      expect(plan.contentWidth, greaterThanOrEqualTo(500));
    });

    test('room 不够时面板不可用', () {
      final plan = ColumnPlan.resolve(
        window: const Size(840, 700),
        sidebarCollapsedWidth: 76,
        contentMinWidth: 600,
      );
      // room = 840 - 76 - 600 = 164 < 320
      expect(plan.panelAvailable, isFalse);
      expect(plan.panelShown, isFalse);
      expect(plan.panelWidth, 0);
    });

    test('padding 计入可用宽度', () {
      final plan = ColumnPlan.resolve(
        window: const Size(1280, 800),
        padding: const EdgeInsets.only(left: 48, right: 48),
      );
      expect(plan.contentLeft, 48 + 208);
      expect(plan.panelAvailable, isTrue);
      expect(plan.contentLeft + plan.contentWidth + plan.panelWidth + 48, 1280);
    });

    test('显式 band 覆盖按高度降级的结果', () {
      final plan = ColumnPlan.resolve(
        window: const Size(915, 412),
        band: WidthBand.md,
      );
      expect(plan.band, WidthBand.md);
      expect(plan.compactHeight, isTrue);
      expect(plan.wideLayout, isTrue);
    });
  });

  group('连续宽度防抖', () {
    test('跨 4dp 边界时侧栏状态不抖动', () {
      // 在侧栏展开判定附近逐 1dp 扫描，侧栏状态只应从折叠变为展开一次。
      bool? previous;
      var transitions = 0;
      for (var width = 840.0; width <= 1000; width += 1) {
        final plan = ColumnPlan.resolve(window: Size(width, 700));
        if (previous != null && plan.sidebarShown != previous) {
          transitions++;
        }
        previous = plan.sidebarShown;
      }
      expect(transitions, lessThanOrEqualTo(1));
    });

    test('以 4dp 步进与逐 1dp 的侧栏判定一致', () {
      for (var width = 840.0; width <= 1400; width += 4) {
        final plan = ColumnPlan.resolve(window: Size(width, 700));
        // 侧栏展开时，面板宽度吸附到 4dp 网格且不低于面板最小宽度。
        if (plan.sidebarShown) {
          expect(plan.panelWidth % 4, 0);
          expect(plan.panelWidth, greaterThanOrEqualTo(320));
        }
        expect(plan.contentWidth, greaterThanOrEqualTo(400));
      }
    });
  });

  group('singleColumn', () {
    test('915×412 → compactHeight 为 true', () {
      final plan = ColumnPlan.singleColumn(window: const Size(915, 412));
      expect(plan.compactHeight, isTrue);
      expect(plan.isSingleColumn, isTrue);
    });

    test('390×844 → compactHeight 为 false', () {
      final plan = ColumnPlan.singleColumn(window: const Size(390, 844));
      expect(plan.compactHeight, isFalse);
    });
  });
}
