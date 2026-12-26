import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/application/plugin_content_service.dart';
import 'package:pomelo/features/plugins/presentation/track_more.dart';
import 'package:pomelo/shared/models/comment.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/ui/tokens.dart';

/// 假的内容服务：只覆盖评论接口，返回固定条数。
class _FakeContent extends PluginContentService {
  _FakeContent(super.ref, this.comments);

  final List<Comment> comments;

  @override
  Future<({List<Comment> data, bool isEnd})> fetchMusicComments(
    Track item, {
    int page = 1,
    String sort = 'hot',
  }) async {
    return (data: page == 1 ? comments : const <Comment>[], isEnd: true);
  }
}

/// 歌曲评论弹层的高度回归：
/// 评论少 / 空态时按内容收缩（不再固定占满 72%），长列表才封顶并在内部滚动。
void main() {
  Future<void> openSheet(
    WidgetTester tester, {
    required List<Comment> comments,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pluginContentServiceProvider.overrideWith(
            (ref) => _FakeContent(ref, comments),
          ),
        ],
        child: MaterialApp(
          builder: (context, child) => AppResponsiveScope(
            tierOverride: DeviceTier.mobile,
            child: child ?? const SizedBox.shrink(),
          ),
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => Center(
                child: ElevatedButton(
                  onPressed: () => showTrackCommentsSheet(
                    context,
                    ref,
                    const Track(title: '歌曲'),
                  ),
                  child: const Text('打开评论'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开评论'));
    await tester.pumpAndSettle();
  }

  testWidgets('空评论时弹层按内容收缩，不占满 72% 屏高', (tester) async {
    await openSheet(tester, comments: const []);

    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text('暂无评论'), findsOneWidget);
    final sheetHeight = tester.getSize(find.byType(BottomSheet)).height;
    expect(
      sheetHeight,
      lessThan(844 * AppLayout.mobileListSheetHeightFactor),
      reason: '空态不该占掉大半屏',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('少量评论时弹层按内容收缩，小于固定满高', (tester) async {
    await openSheet(
      tester,
      comments: const [Comment(author: '甲', body: '好听')],
    );

    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text('好听'), findsOneWidget);
    final sheetHeight = tester.getSize(find.byType(BottomSheet)).height;
    expect(
      sheetHeight,
      lessThan(844 * AppLayout.mobileListSheetHeightFactor),
      reason: '一条评论时不该按固定 72% 撑开',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('桌面右侧面板仍铺满高度（上限只作用于移动端 sheet）', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pluginContentServiceProvider.overrideWith(
            (ref) => _FakeContent(ref, const []),
          ),
        ],
        child: MaterialApp(
          builder: (context, child) => AppResponsiveScope(
            tierOverride: DeviceTier.desktop,
            child: child ?? const SizedBox.shrink(),
          ),
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => Center(
                child: ElevatedButton(
                  onPressed: () => showTrackCommentsSheet(
                    context,
                    ref,
                    const Track(title: '歌曲'),
                  ),
                  child: const Text('打开评论'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开评论'));
    await tester.pumpAndSettle();

    expect(find.byType(BottomSheet), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    final panel = find.ancestor(
      of: find.text('暂无评论'),
      matching: find.byType(SafeArea),
    );
    expect(tester.getSize(panel.first).height, 800);
    expect(tester.takeException(), isNull);
  });

  testWidgets('长评论列表封顶在 72% 屏高内且可滚动', (tester) async {
    await openSheet(
      tester,
      comments: [
        for (var i = 0; i < 40; i++)
          Comment(author: '用户 $i', body: '第 $i 条评论，内容稍微长一点点'),
      ],
    );

    final list = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(ListView),
    );
    expect(list, findsOneWidget);
    final listHeight = tester.getSize(list).height;
    expect(
      listHeight,
      lessThanOrEqualTo(844 * AppLayout.mobileListSheetHeightFactor + 1),
      reason: '长列表应封顶并在内部滚动',
    );
    expect(listHeight, greaterThan(100));
    expect(tester.takeException(), isNull);
  });
}
