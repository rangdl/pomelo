import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/application/active_playback_output.dart';
import 'package:pomelo/features/playback/domain/playback_completed.dart';
import 'package:pomelo/features/playback/domain/playback_output.dart';
import 'package:pomelo/features/playback/domain/playback_target.dart';

/// 假本地输出：可手动推送流事件。
class _FakeLocalOutput implements PlaybackOutput {
  final positionCtrl = StreamController<Duration>.broadcast();
  final durationCtrl = StreamController<Duration>.broadcast();
  final playingCtrl = StreamController<bool>.broadcast();
  final bufferingCtrl = StreamController<bool>.broadcast();
  final volumeCtrl = StreamController<double>.broadcast();
  final speedCtrl = StreamController<double>.broadcast();

  final List<String> calls = [];

  @override
  Stream<Duration> get positionStream => positionCtrl.stream;
  @override
  Stream<Duration> get durationStream => durationCtrl.stream;
  @override
  Stream<Duration> get effectiveDurationStream => durationCtrl.stream;
  @override
  Stream<bool> get playingStream => playingCtrl.stream;
  @override
  Stream<bool> get bufferingStream => bufferingCtrl.stream;
  @override
  Stream<double> get volumeStream => volumeCtrl.stream;
  @override
  Stream<double> get speedStream => speedCtrl.stream;

  @override
  bool playing = false;
  @override
  bool buffering = false;
  @override
  Duration position = Duration.zero;
  @override
  Duration duration = Duration.zero;
  @override
  Duration get effectiveDuration => duration;
  @override
  double volume = 80;
  @override
  bool get muted => volume <= 0;
  @override
  double speed = 1;
  @override
  bool get isRemote => false;
  @override
  String? get remoteName => null;

  @override
  Future<void> pause() async => calls.add('pause');
  @override
  Future<void> stop() async => calls.add('stop');
  @override
  Future<void> seek(Duration position) async {
    calls.add('seek');
    this.position = position;
  }

  @override
  Future<void> setVolume(double volume) async {
    calls.add('setVolume');
    this.volume = volume;
  }

  @override
  Future<void> toggleMute() async => calls.add('toggleMute');
  @override
  Future<void> setSpeed(double speed) async {
    calls.add('setSpeed');
    this.speed = speed;
  }

  @override
  void updateQueueIndex(int index) => calls.add('updateQueueIndex:$index');

  Future<void> close() async {
    await positionCtrl.close();
    await durationCtrl.close();
    await playingCtrl.close();
    await bufferingCtrl.close();
    await volumeCtrl.close();
    await speedCtrl.close();
  }
}

/// 假远端目标：实现远端音量能力。
class _FakeRemoteTarget implements PlaybackTarget, RemoteVolumeControl {
  final positionCtrl = StreamController<Duration>.broadcast();
  final durationCtrl = StreamController<Duration>.broadcast();
  final playingCtrl = StreamController<bool>.broadcast();
  final bufferingCtrl = StreamController<bool>.broadcast();
  final completedCtrl = StreamController<PlaybackCompleted>.broadcast();
  final advancedCtrl = StreamController<void>.broadcast();

  final List<String> calls = [];
  bool disposed = false;

  @override
  String get targetId => 'remote-1';
  @override
  String get displayName => '客厅音箱';
  @override
  bool get isRemote => true;
  @override
  Stream<Duration> get positionStream => positionCtrl.stream;
  @override
  Stream<Duration> get durationStream => durationCtrl.stream;
  @override
  Stream<bool> get playingStream => playingCtrl.stream;
  @override
  Stream<bool> get bufferingStream => bufferingCtrl.stream;
  @override
  Stream<PlaybackCompleted> get completedStream => completedCtrl.stream;
  @override
  Stream<void> get advancedStream => advancedCtrl.stream;

  @override
  bool playing = true;
  @override
  bool buffering = false;
  @override
  Duration position = const Duration(seconds: 12);
  @override
  Duration duration = const Duration(minutes: 3);

  int? remoteVolume = 40;
  bool muteSupported = true;

  @override
  Future<void> open(PlaybackMedia media) async => calls.add('open');
  @override
  Future<void> play() async => calls.add('play');
  @override
  Future<void> pause() async => calls.add('pause');
  @override
  Future<void> stop() async => calls.add('stop');
  @override
  Future<void> seek(Duration position) async {
    calls.add('seek');
    this.position = position;
  }

  @override
  Future<void> setVolume(double volume) async {
    calls.add('setVolume');
    remoteVolume = volume.round();
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await positionCtrl.close();
    await durationCtrl.close();
    await playingCtrl.close();
    await bufferingCtrl.close();
    await completedCtrl.close();
    await advancedCtrl.close();
  }

  @override
  Future<int?> readVolume() async => remoteVolume;
  @override
  Future<bool> setMute(bool mute) async {
    if (!muteSupported) return false;
    calls.add('setMute:$mute');
    return true;
  }
}

void main() {
  late _FakeLocalOutput local;
  late ActivePlaybackOutput output;

  setUp(() {
    local = _FakeLocalOutput();
    output = ActivePlaybackOutput(local);
  });

  tearDown(() async {
    output.dispose();
    await local.close();
  });

  test('本地模式：状态与控制委托给本地输出', () async {
    expect(output.isRemote, isFalse);
    expect(output.remoteName, isNull);
    local.volume = 60;
    await output.setVolume(70);
    expect(local.calls, contains('setVolume'));
    expect(local.volume, 70);
    await output.toggleMute();
    expect(local.calls, contains('toggleMute'));
    await output.setSpeed(1.5);
    expect(local.calls, contains('setSpeed'));
    output.updateQueueIndex(2);
    expect(local.calls, contains('updateQueueIndex:2'));
  });

  test('绑定远端后：状态与读取切到远端，并读取远端音量', () async {
    final remote = _FakeRemoteTarget();
    output.bindRemote(remote);
    await Future<void>.delayed(Duration.zero);

    expect(output.isRemote, isTrue);
    expect(output.remoteName, '客厅音箱');
    expect(output.position, const Duration(seconds: 12));
    expect(output.duration, const Duration(minutes: 3));
    expect(output.volume, 40, reason: '应读取渲染器当前音量');
  });

  test('远端控制：暂停/seek/音量/静音都作用到远端，倍速与队列索引忽略', () async {
    final remote = _FakeRemoteTarget();
    output.bindRemote(remote);
    await Future<void>.delayed(Duration.zero);

    await output.pause();
    expect(remote.calls, contains('pause'));

    await output.seek(const Duration(seconds: 30));
    expect(remote.calls, contains('seek'));
    expect(output.position, const Duration(seconds: 30));

    await output.setVolume(55);
    expect(remote.calls, contains('setVolume'));
    expect(output.volume, 55);

    await output.toggleMute();
    expect(remote.calls, contains('setMute:true'));
    expect(output.volume, 0);

    await output.setSpeed(2);
    output.updateQueueIndex(3);
    expect(local.calls, isEmpty);
  });

  test('远端不支持静音时退化为设置音量', () async {
    final remote = _FakeRemoteTarget()..muteSupported = false;
    output.bindRemote(remote);
    await Future<void>.delayed(Duration.zero);

    await output.toggleMute();
    expect(remote.calls, contains('setVolume'));
    expect(output.volume, 0);
  });

  test('停止远端优先走 onRemoteStop 回调', () async {
    final remote = _FakeRemoteTarget();
    output.bindRemote(remote);
    var stopped = 0;
    output.onRemoteStop = () async {
      stopped++;
      output.bindRemote(null);
    };

    await output.stop();
    expect(stopped, 1);
    expect(output.isRemote, isFalse);
  });

  test('解绑远端后切回本地状态与控制', () async {
    final remote = _FakeRemoteTarget();
    output.bindRemote(remote);
    await Future<void>.delayed(Duration.zero);
    output.bindRemote(null);

    expect(output.isRemote, isFalse);
    await output.pause();
    expect(local.calls, contains('pause'));
  });

  test('位置流在绑定远端后仍持续输出远端位置', () async {
    final remote = _FakeRemoteTarget();
    final events = <Duration>[];
    final sub = output.positionStream.listen(events.add);
    addTearDown(sub.cancel);
    output.bindRemote(remote);
    remote.positionCtrl.add(const Duration(seconds: 20));
    await Future<void>.delayed(Duration.zero);

    expect(events, contains(const Duration(seconds: 12)));
    expect(events, contains(const Duration(seconds: 20)));
  });
}
