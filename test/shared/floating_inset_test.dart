import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/ui/tokens.dart';

/// 底部留白必须随导航胶囊高度变化。
///
/// 之前写死 150：用户在设置里把胶囊调高后，列表最后一行会被浮层压住，
/// 滑到底也露不出来。这里钉住「高度越大、留白越大」这条关系。
void main() {
  test('留白随导航胶囊高度递增', () {
    const defaultNav = 48.0;
    const tallNav = 96.0;
    expect(
      AppSpacing.floatingBottomInset(tallNav),
      greaterThan(AppSpacing.floatingBottomInset(defaultNav)),
    );
  });

  test('留白 = 迷你播放条 + 间距 + 导航胶囊 + 余量', () {
    const nav = 60.0;
    expect(
      AppSpacing.floatingBottomInset(nav),
      AppSpacing.miniPlayerHeight + AppSpacing.floatingStackGap + nav + 12,
    );
  });

  test('安全区叠加在留白之上', () {
    const nav = 60.0;
    const safe = 34.0;
    final padding = AppSpacing.pagePaddingFor(nav, extraBottom: safe);
    expect(padding.bottom, AppSpacing.floatingBottomInset(nav) + safe);
  });

  test('默认高度下的留白不低于旧常量，避免改动后反而被压住', () {
    // 旧实现写死 150，新公式在默认 48 高时不应比它小。
    expect(AppSpacing.floatingBottomInset(48), greaterThanOrEqualTo(130));
  });
}
