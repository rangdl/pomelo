import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/ui/page_bottom_inset.dart';
import 'package:pomelo/shared/ui/tokens.dart';

/// 页面底部留白的单测。
///
/// 留白算错的后果是「最后一行被胶囊压住、滚不上来」或「底部一大片空白」，
/// 两种都不会报错，只能在真机上肉眼发现，所以把规则钉死。
void main() {
  group('bottomInsetFor', () {
    test('一级页面：播放胶囊 + 导航胶囊 + 安全区', () {
      final v = bottomInsetFor(
        navHeight: 48,
        hasNavigation: true,
        hasMiniPlayer: true,
        safeBottom: 34,
      );
      expect(
        v,
        safeBottomOf(34) +
            AppSpacing.miniPlayerHeight +
            AppSpacing.floatingStackGap +
            48 +
            AppSpacing.floatingStackGap +
            AppSpacing.md,
      );
    });

    test('二级页面：只有播放胶囊，不含导航高度', () {
      final v = bottomInsetFor(
        navHeight: 48,
        hasNavigation: false,
        hasMiniPlayer: true,
        safeBottom: 0,
      );
      expect(
        v,
        AppSpacing.miniPlayerHeight +
            AppSpacing.floatingStackGap +
            AppSpacing.md,
      );
      // 关键：二级页面不该为导航胶囊留空间。
      expect(v, lessThan(100));
    });

    test('没有正在播放的曲目时不留胶囊空间', () {
      final withPlayer = bottomInsetFor(
        navHeight: 48,
        hasNavigation: false,
        hasMiniPlayer: true,
        safeBottom: 0,
      );
      final without = bottomInsetFor(
        navHeight: 48,
        hasNavigation: false,
        hasMiniPlayer: false,
        safeBottom: 0,
      );
      expect(without, lessThan(withPlayer));
      expect(without, AppSpacing.md);
    });

    test('安全区始终计入（iPhone 的 Home Indicator）', () {
      final v = bottomInsetFor(
        navHeight: 0,
        hasNavigation: false,
        hasMiniPlayer: false,
        safeBottom: 34,
      );
      expect(v, 34 + AppSpacing.md);
    });

    test('导航胶囊高度跟随设置变化', () {
      final short = bottomInsetFor(
        navHeight: 40,
        hasNavigation: true,
        hasMiniPlayer: true,
        safeBottom: 0,
      );
      final tall = bottomInsetFor(
        navHeight: 64,
        hasNavigation: true,
        hasMiniPlayer: true,
        safeBottom: 0,
      );
      expect(tall - short, 24);
    });
  });
}

/// 读起来更直观的辅助函数：安全区原样返回。
double safeBottomOf(double v) => v;
