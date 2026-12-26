import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/domain/playback_output.dart';
import 'package:pomelo/features/playback/presentation/playback_providers.dart';
import 'package:pomelo/features/playback/presentation/player_widgets.dart';
import 'package:pomelo/shared/ui/tokens.dart';

class _NullIntent extends PlaybackIntentNotifier {
  @override
  bool? build() => null;
}

class _FakeOutput implements PlaybackOutput {
  _FakeOutput({this.buffering = false, this.playing = false});

  @override
  bool buffering;
  @override
  bool playing;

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
  Duration get position => Duration.zero;
  @override
  Duration get duration => Duration.zero;
  @override
  Duration get effectiveDuration => Duration.zero;
  @override
  double get volume => 100;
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
  Future<void> pump(WidgetTester tester, _FakeOutput output) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [playbackIntentProvider.overrideWith(_NullIntent.new)],
        child: MaterialApp(
          home: Scaffold(
            body: Center(child: PlayPauseButton(player: output)),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('加载态保留实心圆底，外轮廓与图标一致（60×60）', (tester) async {
    final output = _FakeOutput(buffering: true);
    await pump(tester, output);

    final loadingBoxes = tester
        .widgetList<SizedBox>(
          find.descendant(
            of: find.byType(PlayPauseButton),
            matching: find.byType(SizedBox),
          ),
        )
        .where((b) => b.width == 60 && b.height == 60)
        .toList();
    expect(loadingBoxes, isNotEmpty, reason: '加载态外轮廓必须保持 60×60');

    final circles = tester
        .widgetList<Container>(
          find.descendant(
            of: find.byType(PlayPauseButton),
            matching: find.byType(Container),
          ),
        )
        .where((c) {
          final d = c.decoration;
          return d is BoxDecoration &&
              d.shape == BoxShape.circle &&
              d.color == AppOverlay.onMediaHigh;
        })
        .toList();
    expect(circles, hasLength(1), reason: '加载态必须有实心圆底');
    expect(tester.getSize(find.byWidget(circles.single)).width, 50);
    expect(
      find.descendant(
        of: find.byType(PlayPauseButton),
        matching: find.byType(CircularProgressIndicator),
      ),
      findsOneWidget,
    );
  });

  testWidgets('非加载态显示播放/暂停圆图标', (tester) async {
    final output = _FakeOutput(buffering: false, playing: false);
    await pump(tester, output);
    expect(find.byIcon(Icons.play_circle_fill_rounded), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });
}
