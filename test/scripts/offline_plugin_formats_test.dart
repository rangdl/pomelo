import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/runtime/pomelo_plugin_runtime.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

import '../fixtures/fixtures.dart';

/// 端到端跑通三种插件格式的自写测试脚本（全部离线）：
///   1. musicfree-fixture.js —— MusicFree 兼容层
///   2. lx-fixture.js        —— LX UserApi 兼容层
///   3. pm-fixture.js        —— Pomelo 自有格式（PM v1）
///
/// 只验证「加载 → 声明解析 → 调方法 → 参数传递回显」，不做任何网络请求。
/// 真实音源的可用性属于外部依赖，不适合作为回归门槛。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MusicFree 兼容层', () {
    late PomeloPluginRuntime rt;
    late PluginLoadResult loaded;

    setUpAll(() async {
      rt = await PomeloPluginRuntime.create();
      loaded = await rt.loadPlugin(
        readFixture('musicfree-fixture.js'),
        name: 'musicfree-fixture.js',
      );
    });

    tearDownAll(() => rt.dispose());

    test('加载并暴露元信息', () {
      expect(loaded.isLxCompat, isFalse);
      expect(loaded.platform, 'pomelo-fixture');
      expect(loaded.supportedMethods, contains('search'));
      expect(loaded.supportedMethods, contains('getMediaSource'));
    });

    test('搜索返回固定曲目', () async {
      final res = await rt.search('测试', type: 'music');
      final list = res.data;
      expect(list, hasLength(2));
      final first = list.first as Track;
      expect(first.title, '测试曲目 A');
      expect(first.artist, 'pomelo');
    });

    test('空查询返回空结果', () async {
      final res = await rt.search('');
      expect(res.data, isEmpty);
    });

    test('取链把 id 与音质回显到 url', () async {
      final res = await rt.search('测试');
      final first = res.data.first as Track;
      final src = await rt.getMediaSource(first, '320k');
      expect(src, isNotNull);
      expect(src!.url, startsWith('fixture://track/fixture-a'));
      expect(src.url, contains('quality=320k'));
      expect(src.headers, containsPair('X-Fixture', 'yes'));
    });

    test('插件抛错向上传递，不被吞成超时', () async {
      final res = await rt.search('测试');
      final first = res.data.first as Track;
      await expectLater(rt.getLyric(first), throwsA(anything));
    });
  });

  group('LX 兼容层', () {
    late PomeloPluginRuntime rt;

    setUpAll(() async {
      rt = await PomeloPluginRuntime.create();
      await rt.loadPlugin(readFixture('lx-fixture.js'), name: 'lx-fixture.js');
    });

    tearDownAll(() => rt.dispose());

    test('初始化并声明全部音源', () {
      expect(rt.initialized, isTrue, reason: rt.initError ?? '');
      expect(rt.sources.keys, containsAll(['kw', 'tx', 'wy']));
    });

    test('只暴露取链，不声明歌词等其它能力', () {
      // LX 脚本只负责取链：即使脚本声明了 lyric action，也不导出 getLyric。
      // 否则歌词兜底链会选中 LX 插件，而它返回的结构各源不统一。
      expect(rt.supportedMethods, ['getMediaSource']);
    });

    test('取链按音源与音质回显', () async {
      final src = await rt.getMediaSource(
        Track(
          id: 'lx-a',
          title: '测试曲',
          trackSources: [
            TrackSource(id: 'lx-a', raw: {'songmid': 'lx-a', 'name': '测试曲'}),
          ],
        ),
        '320k',
        sourceKey: 'tx',
      );
      expect(src, isNotNull);
      expect(src!.url, startsWith('fixture://lx/tx'));
      expect(src.url, contains('quality=320k'));
      // md5 签名应稳定出现，证明加密桥可用。
      expect(src.url, contains('sign='));
    });

    test('未声明的音源取链失败', () async {
      await expectLater(
        rt.getMediaSource(
          Track(
            id: 'lx-a',
            title: '测试曲',
            trackSources: [
              TrackSource(id: 'lx-a', raw: {'songmid': 'lx-a'}),
            ],
          ),
          '320k',
          sourceKey: 'nope',
        ),
        throwsA(anything),
      );
    });
  });

  group('PM 格式', () {
    late PomeloPluginRuntime rt;
    late PluginLoadResult loaded;

    setUpAll(() async {
      rt = await PomeloPluginRuntime.create();
      loaded = await rt.loadPlugin(
        readFixture('pm-fixture.js'),
        name: 'pm-fixture.js',
      );
    });

    tearDownAll(() => rt.dispose());

    test('加载并解析声明', () {
      expect(loaded.platform, '离线测试音源');
      expect(
        loaded.supportedMethods,
        containsAll(['search', 'getMediaSource', 'getLyric', 'getTopLists']),
      );
    });

    test('搜索按 Page 契约返回，第二页为空', () async {
      final page1 = await rt.search('测试');
      expect(page1.data, hasLength(2));
      final page2 = await rt.search('测试', page: 2);
      expect(page2.data, isEmpty);
    });

    test('取链回显 id 与音质', () async {
      final res = await rt.search('测试');
      final first = res.data.first as Track;
      final src = await rt.getMediaSource(first, 'flac');
      expect(src!.url, startsWith('fixture://pm/pm-fixture-a'));
      expect(src.url, contains('quality=flac'));
    });

    test('getTopLists 返回榜单', () async {
      // PM 直接返回 TopList[] 时宿主把它归入单个默认分组（title 为空）。
      final tops = await rt.getTopLists();
      expect(tops, hasLength(1));
      expect(tops.first.items, isNotEmpty);
      expect(tops.first.items.first.title, '测试榜单');
    });
  });
}
