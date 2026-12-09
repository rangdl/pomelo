import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/presentation/playback_providers.dart';

/// 播放阶段状态机的分工回归。
///
/// 约定（踩过坑后的定论）：
///   - 「引擎正在加载」不在这里，它是 mpv 的 `buffering`，由播放按钮直接读；
///   - 这里的阶段全部来自本地代理的进度回调；
///   - `preparing` 只是「进度通道已打开」的占位，不显示任何文案。
void main() {
  late ProviderContainer container;

  setUp(() {
    container = ProviderContainer();
    addTearDown(container.dispose);
  });

  PlaybackStageNotifier notifier() =>
      container.read(playbackStageProvider.notifier);
  PlaybackStage stage() => container.read(playbackStageProvider);

  test('初始状态是 idle', () {
    expect(stage(), PlaybackStage.idle);
    expect(stage().label, isEmpty);
  });

  test('preparing 是忙碌态但不显示文案', () {
    notifier().set(PlaybackStage.preparing);
    expect(stage(), PlaybackStage.preparing);
    expect(stage().label, isEmpty, reason: 'preparing 只是占位，不该有文案');
    expect(stage().isBusy, isTrue, reason: '忙碌态：取链空窗期播放按钮要显示加载圈');
  });

  test('preparing 打开进度通道：代理第一条进度能被采纳', () {
    // 没有 preparing 时，空闲态会丢弃代理的进度（当作迟到通知）。
    expect(notifier().acceptProgress(), isFalse);
    notifier().set(PlaybackStage.preparing);
    expect(
      notifier().acceptProgress(),
      isTrue,
      reason: '不打开通道，第一条「命中缓存 / 开始取链」会被丢掉',
    );
  });

  test('代理的各条进度都有对应文案', () {
    notifier().set(PlaybackStage.cacheFile);
    expect(stage().label, '正在加载缓存…');

    notifier().set(PlaybackStage.cacheLink);
    expect(stage().label, '正在请求音频…');

    notifier().set(PlaybackStage.resolving);
    expect(stage().label, '获取播放链接…');

    notifier().set(PlaybackStage.linkExpired);
    expect(stage().label, '播放链接过期，正在重新获取…');

    notifier().set(const FallbackStage(pluginName: '酷狗', index: 2, total: 3));
    expect(stage().label, '换源：酷狗');
  });

  test('failed 不是忙碌态：取链已结束，按钮不该再转圈', () {
    notifier().set(PlaybackStage.failed);
    expect(stage().label, '获取播放链接失败');
    expect(stage().isBusy, isFalse);
    expect(notifier().acceptProgress(), isFalse);
  });

  test('reset 回到 idle，之后不再接受进度', () {
    notifier().set(PlaybackStage.resolving);
    notifier().reset();
    expect(stage(), PlaybackStage.idle);
    expect(notifier().acceptProgress(), isFalse);
  });

  // 两条自动复位规则（失败 4 秒 / 忙碌 75 秒）用 testWidgets 的假时钟验证：
  // 直接在纯 test 里等真实时间要等 75 秒，不现实。
  testWidgets('失败文案 4 秒后自动复位，忙碌文案 75 秒后复位', (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final n = c.read(playbackStageProvider.notifier);

    n.set(PlaybackStage.failed);
    await tester.pump(const Duration(seconds: 3));
    expect(c.read(playbackStageProvider), PlaybackStage.failed);
    await tester.pump(const Duration(seconds: 2));
    expect(c.read(playbackStageProvider), PlaybackStage.idle);

    n.set(PlaybackStage.resolving);
    await tester.pump(const Duration(seconds: 74));
    expect(c.read(playbackStageProvider), PlaybackStage.resolving);
    await tester.pump(const Duration(seconds: 2));
    expect(c.read(playbackStageProvider), PlaybackStage.idle);
  });
}
