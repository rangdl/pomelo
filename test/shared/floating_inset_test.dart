import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/ui/page_bottom_inset.dart';
import 'package:pomelo/shared/ui/tokens.dart';

/// 底部留白必须随导航胶囊高度变化，且只在真正显示浮层时留空间。
///
/// 之前各页面各写各的：多数写死 150，日志页用 16，导致有的页面底部一大片
/// 空白、有的最后一行滚不出来。这里钉住统一后的规则。
///
/// 特别注意：留白**不含安全区**。浮层自己已经用 SafeArea 抬到 Home Indicator
/// 之上，这里再加一次会多出约 34pt，表现为「滚到底还能再往上拉一截」。
void main() {
  test('留白随导航胶囊高度递增', () {
    expect(
      bottomInsetFor(navHeight: 96, hasNavigation: true, hasMiniPlayer: true),
      greaterThan(
        bottomInsetFor(navHeight: 48, hasNavigation: true, hasMiniPlayer: true),
      ),
    );
  });

  test('一级页面留白 = 播放条 + 间距 + 导航胶囊 + 间距 + 余量', () {
    const nav = 60.0;
    expect(
      bottomInsetFor(navHeight: nav, hasNavigation: true, hasMiniPlayer: true),
      AppSpacing.miniPlayerHeight +
          AppSpacing.floatingStackGap +
          nav +
          AppSpacing.floatingStackGap +
          AppSpacing.md,
    );
  });

  test('二级页面不为导航胶囊留空间', () {
    final secondary = bottomInsetFor(
      navHeight: 48,
      hasNavigation: false,
      hasMiniPlayer: true,
    );
    final primary = bottomInsetFor(
      navHeight: 48,
      hasNavigation: true,
      hasMiniPlayer: true,
    );
    expect(secondary, lessThan(primary));
    // 二级页面只留播放胶囊 + 间距 + 余量。
    expect(
      secondary,
      AppSpacing.miniPlayerHeight + AppSpacing.floatingStackGap + AppSpacing.md,
    );
  });

  test('没有正在播放的曲目时不留胶囊空间', () {
    expect(
      bottomInsetFor(navHeight: 48, hasNavigation: false, hasMiniPlayer: false),
      AppSpacing.md,
    );
  });

  test('默认导航高度下，一级页面留白不超过 150', () {
    // 旧实现写死 150 且不含导航高度差异；新公式在默认 48 高时应当更紧凑，
    // 否则「滚到底还能再拉一截」的回弹会更明显。
    expect(
      bottomInsetFor(navHeight: 48, hasNavigation: true, hasMiniPlayer: true),
      lessThanOrEqualTo(150),
    );
  });
}
