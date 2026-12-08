import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pomelo/features/plugins/runtime/pomelo_plugin_runtime.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 真机集成测试：在 Android/iOS 设备上用**真实 JS 运行时**（APK 内打包的
/// quickjs 原生库）加载 `test/fixtures/` 里的自写插件脚本。
///
/// 只验证「原生库在真机上能跑通 JS + 宿主桥接」，脚本全部离线合成数据，
/// 不做任何网络请求——设备网络状况不应影响这个用例的成败。
///
/// 脚本随 pubspec assets 打包，设备上通过 rootBundle 读取（设备无源码目录）。
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const longTimeout = Timeout(Duration(minutes: 3));

  Future<String> loadAsset(String path) => rootBundle.loadString(path);

  group('真机 · MusicFree 兼容层', () {
    late PomeloPluginRuntime rt;
    late PluginLoadResult loaded;

    setUpAll(() async {
      rt = await PomeloPluginRuntime.create();
      loaded = await rt.loadPlugin(
        await loadAsset('test/fixtures/musicfree-fixture.js'),
        name: 'musicfree-fixture.js',
      );
    });

    tearDownAll(() => rt.dispose());

    test('加载并搜索、取链', () async {
      expect(loaded.platform, 'pomelo-fixture');
      final res = await rt.search('测试', type: 'music');
      expect(res.data, isNotEmpty);
      final first = res.data.first as Track;
      final src = await rt.getMediaSource(first, '320k');
      expect(src, isNotNull);
      expect(src!.url, startsWith('fixture://'));
    }, timeout: longTimeout);
  });

  group('真机 · LX 兼容层', () {
    late PomeloPluginRuntime rt;

    setUpAll(() async {
      rt = await PomeloPluginRuntime.create();
      await rt.loadPlugin(
        await loadAsset('test/fixtures/lx-fixture.js'),
        name: 'lx-fixture.js',
      );
    });

    tearDownAll(() => rt.dispose());

    test('初始化声明音源并取链', () async {
      expect(rt.initialized, isTrue, reason: rt.initError ?? '');
      expect(rt.sources.keys, containsAll(['kw', 'tx', 'wy']));
      final src = await rt.getMediaSource(
        Track(id: 'lx-a', title: '测试曲', trackSources: [TrackSource(id: 'lx-a', raw: {'songmid': 'lx-a'})]),
        '320k',
        sourceKey: 'tx',
      );
      expect(src?.url, startsWith('fixture://lx/tx'));
    }, timeout: longTimeout);
  });

  group('真机 · PM 格式', () {
    late PomeloPluginRuntime rt;

    setUpAll(() async {
      rt = await PomeloPluginRuntime.create();
      await rt.loadPlugin(
        await loadAsset('test/fixtures/pm-fixture.js'),
        name: 'pm-fixture.js',
      );
    });

    tearDownAll(() => rt.dispose());

    test('加载声明并取链', () async {
      final res = await rt.search('测试');
      expect(res.data, isNotEmpty);
      final src = await rt.getMediaSource(res.data.first as Track, 'flac');
      expect(src?.url, startsWith('fixture://pm/'));
    }, timeout: longTimeout);
  });
}
