import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/ui/tokens.dart';
import 'package:pomelo/shared/widgets/top_toast.dart';
import 'package:toastification/toastification.dart';

/// 提示浮层的行为契约。
///
/// 这里守的是四条容易在改样式时悄悄退化的约束：
/// 1. 位置在**右上角**，不能回到顶部居中或铺满整行；
/// 2. 宽度**按内容自适应**——短消息是一枚小胶囊，不是横贯屏幕的长条；
/// 3. 同一时刻只留一条提示，新提示替换旧提示；
/// 4. 级别配色跟随 `colorScheme`，不引入包自带的蓝/绿/红。
///
/// 树结构必须和 `app.dart` 一致：[TopToastHost] 放在 `MaterialApp.builder`
/// 里，即 **Navigator 之上**。`ToastificationWrapper` 靠向下遍历子元素找
/// Navigator，放到 Navigator 之下会直接断言失败——这条约束由本测试守住。
Widget _app() {
  return MaterialApp(
    builder: (context, child) =>
        TopToastHost(child: child ?? const SizedBox.shrink()),
    home: const Scaffold(body: SizedBox.expand()),
  );
}

/// 找到提示卡片：文本最近的 [Material] 祖先。
Material _toastMaterial(WidgetTester tester, String message) {
  final finder = find
      .ancestor(of: find.text(message), matching: find.byType(Material))
      .first;
  return tester.widget<Material>(finder);
}

Rect _toastRect(WidgetTester tester, String message) {
  final finder = find
      .ancestor(of: find.text(message), matching: find.byType(Material))
      .first;
  return tester.getRect(finder);
}

void main() {
  setUp(() {
    // `toastification` 是全局单例，`managers` 里缓存着指向**上一个测试用例
    // widget 树**的 overlayEntry。不清掉的话，新用例的提示会插进已销毁的
    // overlay，界面上永远看不到——表现为「第二条提示找不到」。
    // 生产环境只有一个 app 树，不会遇到这个问题。
    toastification.managers.clear();
  });

  /// 提示带 autoClose 计时器，用例结束时必须让它走完，
  /// 否则 FakeAsync 会以「Timer is still pending」失败。
  Future<void> settle(WidgetTester tester) async {
    await tester.pumpAndSettle();
    TopToast.dismiss();
    await tester.pumpAndSettle();
  }

  group('提示浮层', () {
    testWidgets('短提示贴在右上角，宽度按内容收缩', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_app());
      TopToast.success('已保存');
      await tester.pumpAndSettle();

      final rect = _toastRect(tester, '已保存');

      // 贴右边缘：留出设计边距，但不越界。
      expect(rect.right, lessThanOrEqualTo(1200));
      expect(rect.right, greaterThan(1200 - 80));
      // 靠上：不能掉到屏幕中部以下。
      expect(rect.top, lessThan(120));

      // 自适应宽度：短文案远窄于上限，而不是撑满整行。
      expect(rect.width, lessThan(AppToast.maxWidth * 0.6));
      await settle(tester);
    });

    testWidgets('长提示到达宽度上限后换行，不再继续变宽', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_app());
      const long =
          '连接失败：证书校验未通过，请检查服务器地址与时间设置是否正确，'
          '或者联系服务器管理员确认证书链完整';
      TopToast.error(long);
      await tester.pumpAndSettle();

      final rect = _toastRect(tester, long);
      expect(rect.width, lessThanOrEqualTo(AppToast.maxWidth + 1));
      // 长文案确实换行了：高度明显高于单行。
      expect(rect.height, greaterThan(48));
      await settle(tester);
    });

    testWidgets('新提示替换旧提示，不会同时堆两条', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_app());
      TopToast.info('第一条');
      await tester.pumpAndSettle();
      TopToast.info('第二条');
      await tester.pumpAndSettle();

      expect(find.text('第二条'), findsOneWidget);
      expect(find.text('第一条'), findsNothing);
      await settle(tester);
    });

    testWidgets('错误级别用 errorContainer，普通级别用反色表面', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_app());
      final scheme = Theme.of(tester.element(find.byType(Scaffold)))
          .colorScheme;

      TopToast.error('出错了');
      await tester.pumpAndSettle();
      expect(_toastMaterial(tester, '出错了').color, scheme.errorContainer);

      TopToast.info('提示一下');
      await tester.pumpAndSettle();
      expect(_toastMaterial(tester, '提示一下').color, scheme.inverseSurface);
      await settle(tester);
    });

    testWidgets('点击提示立即收起', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_app());
      TopToast.error('点我关掉');
      await tester.pumpAndSettle();
      expect(find.text('点我关掉'), findsOneWidget);

      await tester.tap(find.text('点我关掉'));
      await tester.pumpAndSettle();
      expect(find.text('点我关掉'), findsNothing);
      await settle(tester);
    });

    testWidgets('带 onTap 的提示尾部显示「查看」，点一下收起并执行回调', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_app());
      var tapped = 0;
      TopToast.success('扫描完成', onTap: () => tapped++);
      await tester.pumpAndSettle();
      expect(find.text('查看'), findsOneWidget);

      await tester.tap(find.text('查看'));
      await tester.pumpAndSettle();
      expect(tapped, 1);
      expect(find.text('扫描完成'), findsNothing);
      await settle(tester);

      // 不带 onTap 的提示不显示「查看」。
      TopToast.info('普通提示');
      await tester.pumpAndSettle();
      expect(find.text('查看'), findsNothing);
      await settle(tester);
    });
  });
}
