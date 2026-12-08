import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/ui/page_bottom_inset.dart';
import 'package:pomelo/shared/ui/tokens.dart';

/// 底部留白必须随导航胶囊高度变化，且只在真正显示浮层时留空间。
///
/// 之前各页面各写各的：多数写死 150，日志页用 16，导致有的页面底部一大片
/// 空白、有的最后一行滚不出来。这里钉住统一后的规则。
void main() {
  test('留白随导航胶囊高度递增', () {
    const defaultNav = 48.0;
    const tallNav = 96.0;
    expect(
      bottomInsetFor(
        navHeight: tallNav,
        hasNavigation: true,
        hasMiniPlayer: true,
        safeBottom: 0,
      ),
      greaterThan(
        bottomInsetFor(
          navHeight: defaultNav,
          hasNavigation: true,
          hasMiniPlayer: true,
          safeBottom: 0,
        ),
      ),
    );
  });

  test('一级页面留白 = 播放条 + 间距 + 导航胶囊 + 余量', () {
    const nav = 60.0;
    expect(
      bottomInsetFor(
        navHeight: nav,
        hasNavigation: true,
        hasMiniPlayer: true,
        safeBottom: 0,
      ),
      AppSpacing.miniPlayerHeight +
          AppSpacing.floatingStackGap +
          nav +
          AppSpacing.floatingStackGap +
          AppSpacing.md,
    );
  });

  test('安全区叠加在留白之上', () {
    const nav = 60.0;
    const safe = 34.0;
    final withSafe = bottomInsetFor(
      navHeight: nav,
      hasNavigation: true,
      hasMiniPlayer: true,
      safeBottom: safe,
    );
    final withoutSafe = bottomInsetFor(
      navHeight: nav,
      hasNavigation: true,
      hasMiniPlayer: true,
      safeBottom: 0,
    );
    expect(withSafe - withoutSafe, safe);
  });

  test('二级页面不为导航胶囊留空间', () {
    final secondary = bottomInsetFor(
      navHeight: 48,
      hasNavigation: false,
      hasMiniPlayer: true,
      safeBottom: 0,
    );
    final primary = bottomInsetFor(
      navHeight: 48,
      hasNavigation: true,
      hasMiniPlayer: true,
      safeBottom: 0,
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
      bottomInsetFor(
        navHeight: 48,
        hasNavigation: false,
        hasMiniPlayer: false,
        safeBottom: 0,
      ),
      AppSpacing.md,
    );
  });
}
