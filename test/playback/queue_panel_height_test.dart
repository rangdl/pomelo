import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/domain/play_queue.dart';
import 'package:pomelo/features/playback/presentation/playback_providers.dart';
import 'package:pomelo/features/playback/presentation/queue_panel.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/ui/tokens.dart';

class _FakeQueue extends PlayQueue {
  @override
  List<Track> build() => [for (var i = 0; i < 30; i++) Track(title: '歌曲 $i')];
}

void main() {
  testWidgets('移动端播放队列弹层高度封顶（≤ 72% 屏高）且内部可滚动', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [playQueueProvider.overrideWith(_FakeQueue.new)],
        child: MaterialApp(
          builder: (context, child) => AppResponsiveScope(
            tierOverride: DeviceTier.mobile,
            child: child ?? const SizedBox.shrink(),
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: ElevatedButton(
                  onPressed: () => showPlayQueue(context),
                  child: const Text('打开队列'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开队列'));
    await tester.pumpAndSettle();

    expect(find.byType(BottomSheet), findsOneWidget);
    final panelSize = tester.getSize(find.byType(QueuePanel));
    expect(
      panelSize.height,
      lessThanOrEqualTo(844 * AppLayout.mobileListSheetHeightFactor + 1),
      reason: '队列面板不应撑满整屏',
    );
    expect(find.byType(ReorderableListView), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
