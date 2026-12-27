import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/application/player_fullscreen.dart';

class _FakeBackend implements PlayerFullscreenBackend {
  _FakeBackend({this.isDesktop = true, this.fail = false});

  @override
  bool isDesktop;

  bool fail;
  final List<bool> windowCalls = [];
  final List<bool> immersiveCalls = [];

  @override
  Future<void> setWindowFullScreen(bool value) async {
    windowCalls.add(value);
    if (fail) throw StateError('window failed');
  }

  @override
  Future<void> setImmersive(bool value) async {
    immersiveCalls.add(value);
    if (fail) throw StateError('immersive failed');
  }
}

void main() {
  ProviderContainer makeContainer(_FakeBackend backend) {
    final c = ProviderContainer(
      overrides: [playerFullscreenBackendProvider.overrideWithValue(backend)],
    );
    addTearDown(c.dispose);
    return c;
  }

  test('桌面端切换窗口全屏', () async {
    final backend = _FakeBackend();
    final c = makeContainer(backend);
    final ctrl = c.read(playerFullscreenProvider.notifier);
    expect(c.read(playerFullscreenProvider), isFalse);

    await ctrl.toggle();
    expect(c.read(playerFullscreenProvider), isTrue);
    expect(backend.windowCalls, [true]);
    expect(backend.immersiveCalls, isEmpty);

    await ctrl.toggle();
    expect(c.read(playerFullscreenProvider), isFalse);
    expect(backend.windowCalls, [true, false]);
  });

  test('移动端切换沉浸式状态栏，不动窗口', () async {
    final backend = _FakeBackend(isDesktop: false);
    final c = makeContainer(backend);
    final ctrl = c.read(playerFullscreenProvider.notifier);
    await ctrl.set(true);
    expect(c.read(playerFullscreenProvider), isTrue);
    expect(backend.immersiveCalls, [true]);
    expect(backend.windowCalls, isEmpty);
  });

  test('底层失败时回滚状态', () async {
    final backend = _FakeBackend(fail: true);
    final c = makeContainer(backend);
    final ctrl = c.read(playerFullscreenProvider.notifier);
    await ctrl.set(true);
    expect(c.read(playerFullscreenProvider), isFalse);
    expect(backend.windowCalls, [true]);
  });

  test('重复设置同一状态不重复调用底层', () async {
    final backend = _FakeBackend();
    final c = makeContainer(backend);
    final ctrl = c.read(playerFullscreenProvider.notifier);
    await ctrl.set(false);
    expect(backend.windowCalls, isEmpty);
    await ctrl.set(true);
    await ctrl.set(true);
    expect(backend.windowCalls, [true]);
  });

  test('exit 在非全屏时不做任何事', () async {
    final backend = _FakeBackend();
    final c = makeContainer(backend);
    final ctrl = c.read(playerFullscreenProvider.notifier);
    await ctrl.exit();
    expect(backend.windowCalls, isEmpty);
    expect(c.read(playerFullscreenProvider), isFalse);
  });
}
