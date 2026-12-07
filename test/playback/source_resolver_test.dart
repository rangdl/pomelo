import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/application/source_resolver.dart';
import 'package:pomelo/features/plugins/runtime/plugin_worker.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/settings/audio_quality.dart';

/// 取链服务的纯逻辑部分。
///
/// 真正「插件 → 地址」的那一段依赖 QuickJS 运行时，属于集成测试范畴；
/// 这里锁住不依赖网络与引擎的规则：缓存键的稳定性、日志字段、
/// 以及哪些错误不应该再换插件重试。
void main() {
  final container = ProviderContainer();
  late SourceResolver resolver;

  setUpAll(() {
    // 借一个只读 provider 拿到真正的 Ref。
    resolver = container.read(Provider((ref) => SourceResolver(ref)));
  });

  tearDownAll(() => container.dispose());

  Track track({
    String id = 't1',
    String title = '歌名',
    String artist = '歌手',
    String? pluginId = 'p1',
    String sourceKey = 'kw',
  }) => Track(
    id: id,
    title: title,
    artists: [artist],
    pluginId: pluginId,
    sourceKey: sourceKey,
  );

  group('mediaKey', () {
    test('同一首歌在同一档位下键稳定', () {
      expect(
        resolver.mediaKey(track(), AudioQuality.high),
        resolver.mediaKey(track(), AudioQuality.high),
      );
    });

    test('换音质会得到不同的键（不同缓存文件）', () {
      expect(
        resolver.mediaKey(track(), AudioQuality.high),
        isNot(resolver.mediaKey(track(), AudioQuality.low)),
      );
    });

    test('不同插件下的同名曲目不会撞键', () {
      expect(
        resolver.mediaKey(track(pluginId: 'p1'), AudioQuality.high),
        isNot(resolver.mediaKey(track(pluginId: 'p2'), AudioQuality.high)),
      );
    });

    test('没有 id 时退化为歌名，仍可区分', () {
      final key = resolver.mediaKey(
        track(id: '', title: '只有歌名'),
        AudioQuality.high,
      );
      expect(key, contains('只有歌名'));
    });
  });

  group('trackFields', () {
    test('固定字段顺序：source → track → artist → id', () {
      final fields = resolver.trackFields(
        Track(id: 't1', title: '歌名', artists: ['歌手'], sourceKey: 'kw'),
      );
      expect(fields.keys.toList(), ['source', 'track', 'artist', 'id']);
    });

    test('空字段不写入，避免日志出现空键', () {
      final fields = resolver.trackFields(Track(id: '', title: ''));
      expect(fields.containsKey('artist'), isFalse);
      expect(fields.containsKey('id'), isFalse);
      expect(fields['track'], '未知曲目');
    });

    test('null 曲目返回空表', () {
      expect(resolver.trackFields(null), isEmpty);
    });
  });

  group('skipFallback', () {
    test('认证类错误不再跨插件重试', () {
      expect(
        SourceResolver.skipFallback(
          PluginCallException('未登录', code: 'AUTH_REQUIRED'),
        ),
        isTrue,
      );
    });

    test('设置缺失与不支持同样不重试', () {
      expect(
        SourceResolver.skipFallback(
          PluginCallException('缺设置', code: 'INVALID_SETTINGS'),
        ),
        isTrue,
      );
      expect(
        SourceResolver.skipFallback(
          PluginCallException('不支持', code: 'UNSUPPORTED'),
        ),
        isTrue,
      );
    });

    test('普通网络错误仍值得换插件再试', () {
      expect(
        SourceResolver.skipFallback(PluginCallException('超时', code: 'TIMEOUT')),
        isFalse,
      );
      expect(SourceResolver.skipFallback(StateError('任意错误')), isFalse);
    });
  });
}
