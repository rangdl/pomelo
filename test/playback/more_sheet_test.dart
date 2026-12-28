import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/domain/playback_output.dart';
import 'package:pomelo/features/playback/presentation/playback_providers.dart';
import 'package:pomelo/features/playback/presentation/player_widgets.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';

class _FakeOutput implements PlaybackOutput {
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<Duration> get durationStream => const Stream.empty();
  @override
  Stream<Duration> get effectiveDurationStream => const Stream.empty();
  @override
  Stream<bool> get playingStream => const Stream.empty();
  @override
  Stream<bool> get bufferingStream => const Stream.empty();
  @override
  Stream<double> get volumeStream => const Stream.empty();
  @override
  Stream<double> get speedStream => const Stream.empty();
  @override
  bool get playing => false;
  @override
  bool get buffering => false;
  @override
  Duration get position => Duration.zero;
  @override
  Duration get duration => Duration.zero;
  @override
  Duration get effectiveDuration => Duration.zero;
  @override
  double get volume => 60;
  @override
  bool get muted => false;
  @override
  double get speed => 1;
  @override
  bool get isRemote => false;
  @override
  String? get remoteName => null;
  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> seek(Duration position) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> toggleMute() async {}
  @override
  Future<void> setSpeed(double speed) async {}
  @override
  void updateQueueIndex(int index) {}
}

void main() {
  testWidgets('矮屏（640×360 横屏）下「更多」面板可滚动、音量卡片不溢出', (tester) async {
    tester.view.physicalSize = const Size(640, 360);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final fake = _FakeOutput();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          builder: (context, child) => AppResponsiveScope(
            tierOverride: DeviceTier.mobile,
            child: child ?? const SizedBox.shrink(),
          ),
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => Center(
                child: ElevatedButton(
                  onPressed: () => showMoreSheet(
                    context,
                    ref,
                    player: fake,
                    stage: PlaybackStage.idle,
                  ),
                  child: const Text('更多'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('更多'));
    await tester.pumpAndSettle();

    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.byType(Slider), findsOneWidget);
    expect(find.text('音量'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
