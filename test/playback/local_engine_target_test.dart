import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/engine/local_engine_target.dart';
import 'package:pomelo/features/playback/domain/playback_completed.dart';
import 'package:pomelo/features/playback/domain/playback_target.dart';

/// 假本地引擎：记录调用，返回预设状态与流。
class _FakeEngine implements LocalPlaybackEngine {
  final List<String> calls = [];
  final positionCtrl = StreamController<Duration>.broadcast();
  final durationCtrl = StreamController<Duration>.broadcast();
  final playingCtrl = StreamController<bool>.broadcast();
  final bufferingCtrl = StreamController<bool>.broadcast();
  final completedCtrl = StreamController<PlaybackCompleted>.broadcast();
  final advancedCtrl = StreamController<void>.broadcast();

  String? lastUrl;
  Map<String, String>? lastHeaders;
  MediaMeta? lastMeta;
  Duration? lastStart;
  Duration? lastEnd;
  Duration? lastSeek;
  double? lastVolume;

  @override
  Stream<Duration> get positionStream => positionCtrl.stream;
  @override
  Stream<Duration> get durationStream => durationCtrl.stream;
  @override
  Stream<bool> get playingStream => playingCtrl.stream;
  @override
  Stream<bool> get bufferingStream => bufferingCtrl.stream;
  @override
  Stream<PlaybackCompleted> get playbackCompletedStream => completedCtrl.stream;
  @override
  Stream<void> get advancedStream => advancedCtrl.stream;

  @override
  bool playing = false;
  @override
  bool buffering = false;
  @override
  Duration position = Duration.zero;
  @override
  Duration duration = Duration.zero;

  @override
  Future<void> open(
    String url, {
    Map<String, String>? headers,
    MediaMeta? meta,
    Duration? start,
    Duration? end,
  }) async {
    calls.add('open');
    lastUrl = url;
    lastHeaders = headers;
    lastMeta = meta;
    lastStart = start;
    lastEnd = end;
  }

  @override
  Future<void> play() async => calls.add('play');
  @override
  Future<void> pause() async => calls.add('pause');
  @override
  Future<void> stop() async => calls.add('stop');
  @override
  Future<void> seek(Duration position) async {
    calls.add('seek');
    lastSeek = position;
  }

  @override
  Future<void> setVolume(double volume) async {
    calls.add('setVolume');
    lastVolume = volume;
  }
}

void main() {
  late _FakeEngine engine;
  late LocalEngineTarget target;

  setUp(() {
    engine = _FakeEngine();
    target = LocalEngineTarget(engine);
  });

  tearDown(() async {
    await engine.positionCtrl.close();
    await engine.durationCtrl.close();
    await engine.playingCtrl.close();
    await engine.bufferingCtrl.close();
    await engine.completedCtrl.close();
    await engine.advancedCtrl.close();
  });

  test('标识为本地目标', () {
    expect(target.targetId, 'local');
    expect(target.displayName, '本机');
    expect(target.isRemote, isFalse);
  });

  test('open 把 PlaybackMedia 映射到引擎参数', () async {
    await target.open(
      PlaybackMedia(
        id: 'track-1',
        url: 'http://127.0.0.1:1234/stream/x',
        title: '晴天',
        artist: '周杰伦',
        album: '叶惠美',
        artUri: Uri.parse('http://127.0.0.1:1234/cover/y'),
        duration: const Duration(minutes: 4, seconds: 29),
        headers: const {'Referer': 'https://example.com'},
        start: const Duration(seconds: 10),
        end: const Duration(minutes: 1),
      ),
    );
    expect(engine.lastUrl, 'http://127.0.0.1:1234/stream/x');
    expect(engine.lastHeaders, {'Referer': 'https://example.com'});
    expect(engine.lastStart, const Duration(seconds: 10));
    expect(engine.lastEnd, const Duration(minutes: 1));
    expect(engine.lastMeta?.id, 'track-1');
    expect(engine.lastMeta?.title, '晴天');
    expect(engine.lastMeta?.artist, '周杰伦');
    expect(engine.lastMeta?.album, '叶惠美');
    expect(engine.lastMeta?.artUri, Uri.parse('http://127.0.0.1:1234/cover/y'));
    expect(engine.lastMeta?.duration, const Duration(minutes: 4, seconds: 29));
  });

  test('控制方法全部委托给引擎', () async {
    await target.play();
    await target.pause();
    await target.stop();
    await target.seek(const Duration(seconds: 30));
    await target.setVolume(55);
    await target.dispose();
    expect(engine.calls, ['play', 'pause', 'stop', 'seek', 'setVolume']);
    expect(engine.lastSeek, const Duration(seconds: 30));
    expect(engine.lastVolume, 55);
  });

  test('状态与流透传引擎', () async {
    engine.playing = true;
    engine.buffering = false;
    engine.position = const Duration(seconds: 12);
    engine.duration = const Duration(minutes: 3);
    expect(target.playing, isTrue);
    expect(target.buffering, isFalse);
    expect(target.position, const Duration(seconds: 12));
    expect(target.duration, const Duration(minutes: 3));

    final completed = <PlaybackCompleted>[];
    final sub = target.completedStream.listen(completed.add);
    addTearDown(sub.cancel);
    engine.completedCtrl.add(
      const PlaybackCompleted(
        position: Duration(minutes: 3),
        duration: Duration(minutes: 3),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(completed, hasLength(1));
    expect(completed.single.looksTruncated, isFalse);
  });
}
