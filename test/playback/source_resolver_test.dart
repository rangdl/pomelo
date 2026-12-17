import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/playback/application/source_resolver.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';
import 'package:pomelo/features/plugins/runtime/plugin_worker.dart';
import 'package:pomelo/shared/models/local_source.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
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
    title: title,
    artists: [artist],
    trackSources: [
      TrackSource(id: id, pluginId: pluginId, sourceKey: sourceKey),
    ],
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

    test('shared 源：同 sourceKey 的不同插件共用缓存键（设计如此）', () {
      // 用户已确认「同 sourceKey 视为同一 id」，所以 `kw:t1` 在 p1/p2 下相同。
      expect(
        resolver.mediaKey(track(pluginId: 'p1'), AudioQuality.high),
        resolver.mediaKey(track(pluginId: 'p2'), AudioQuality.high),
      );
    });

    test('无 sourceKey 的来源：不同插件的同名曲目不会撞键', () {
      Track private(String pluginId) => Track(
        title: '歌名',
        artists: const ['歌手'],
        trackSources: [TrackSource(id: 't1', pluginId: pluginId)],
      );
      expect(
        resolver.mediaKey(private('p1'), AudioQuality.high),
        isNot(resolver.mediaKey(private('p2'), AudioQuality.high)),
      );
    });

    test('同一首歌的不同来源使用不同缓存键', () {
      // 这是「一歌多源」的缓存隔离：不同来源音质/文件/失效时间都不同，
      // 共用键会把一个来源的地址当成另一个来源的缓存（见方案 §6.3）。
      final item = Track(
        title: '晴天',
        artists: const ['周杰伦'],
        trackSources: const [
          TrackSource(id: 'abc', pluginId: 'pm.kugou', sourceKey: 'kg'),
          TrackSource(id: 'xyz', pluginId: 'pm.qq', sourceKey: 'tx'),
        ],
      );
      expect(
        resolver.mediaKey(item, AudioQuality.high, item.trackSources[0]),
        isNot(resolver.mediaKey(item, AudioQuality.high, item.trackSources[1])),
      );
    });

    test('没有 id 时退化为歌名，仍可区分', () {
      final key = resolver.mediaKey(
        track(id: '', title: '只有歌名'),
        AudioQuality.high,
      );
      // 来源 id 为空时 identity 为空，退回「插件:歌名」。
      expect(key, contains('只有歌名'));
    });
  });

  group('mediaKey 实际档位与来源', () {
    test('实际返回档位低于请求时进键，不与请求档位混用', () {
      final item = track();
      // 请求 high（flac），但插件回填 320k：两个键必须不同。
      expect(
        resolver.mediaKey(item, AudioQuality.high, null, '320k'),
        isNot(resolver.mediaKey(item, AudioQuality.high)),
      );
      expect(
        resolver.mediaKey(item, AudioQuality.high, null, '320k'),
        resolver.mediaKey(item, AudioQuality.standard),
      );
    });

    test('实际档位为空时仍按请求档位建键', () {
      final item = track();
      expect(
        resolver.mediaKey(item, AudioQuality.high, null, null),
        resolver.mediaKey(item, AudioQuality.high),
      );
      expect(
        resolver.mediaKey(item, AudioQuality.high, null, '未知'),
        resolver.mediaKey(item, AudioQuality.high),
      );
    });

    test('sourceByIdentity 按 identity 找到对应来源', () {
      final item = Track(
        title: '晴天',
        artists: const ['周杰伦'],
        trackSources: const [
          TrackSource(id: 'abc', pluginId: 'pm.kugou', sourceKey: 'kg'),
          TrackSource(id: 'xyz', pluginId: 'pm.qq', sourceKey: 'tx'),
        ],
      );
      expect(resolver.sourceByIdentity(item, 'tx:xyz')?.id, 'xyz');
      expect(resolver.sourceByIdentity(item, 'missing'), isNull);
      expect(resolver.sourceByIdentity(item, null), isNull);
    });
  });

  group('trackFields', () {
    test('固定字段顺序：source → track → artist → id', () {
      final fields = resolver.trackFields(
        Track(
          id: 5,
          title: '歌名',
          artists: ['歌手'],
          trackSources: [
            TrackSource(id: 't1', pluginId: 'p1', sourceKey: 'kw'),
          ],
        ),
      );
      expect(fields.keys.toList(), ['source', 'track', 'artist', 'id']);
    });

    test('空字段不写入，避免日志出现空键', () {
      final fields = resolver.trackFields(const Track(title: ''));
      expect(fields.containsKey('artist'), isFalse);
      expect(fields.containsKey('id'), isFalse);
      expect(fields['track'], '未知曲目');
    });

    test('null 曲目返回空表', () {
      expect(resolver.trackFields(null), isEmpty);
    });
  });

  group('本地音乐库来源', () {
    test('文件存在：直接返回本地路径，不走插件与链接缓存', () async {
      final dir = await Directory.systemTemp.createTemp('pomelo_resolver_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final file = File('${dir.path}/song.mp3');
      await file.writeAsBytes([1, 2, 3]);

      final item = Track(
        title: '本地歌',
        trackSources: [
          const TrackSource(id: 'abc', pluginId: 'pm.kugou', sourceKey: 'kg'),
          TrackSource(id: file.path, pluginId: kLocalPluginId),
        ],
      );
      final resolved = await resolver.resolve(await _emptyRepo(), item);
      expect(resolved.url, file.path);
      expect(resolved.sourceIdentity, '$kLocalIdentityPrefix${file.path}');
    });

    test('文件缺失：跳过本地来源，按其余来源回退', () async {
      final item = Track(
        title: '本地歌',
        trackSources: [
          const TrackSource(id: 'abc', pluginId: 'pm.kugou', sourceKey: 'kg'),
          TrackSource(
            id: '/definitely/not/exists/song.mp3',
            pluginId: kLocalPluginId,
          ),
        ],
      );
      // 无插件仓库时所有远端来源都不可用，最终抛错而不是返回不存在的本地路径。
      await expectLater(
        resolver.resolve(await _emptyRepo(), item),
        throwsA(isA<StateError>()),
      );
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

    test('UnsupportedError 也不跨插件兜底', () {
      expect(SourceResolver.skipFallback(UnsupportedError('未实现')), isTrue);
    });
  });

  group('错误保留', () {
    final auth = PluginCallException('未登录', code: 'AUTH_REQUIRED');
    final transient = PluginCallException('超时', code: 'TIMEOUT');

    test('不可兜底错误优先于瞬时错误（顺序不限）', () {
      expect(SourceResolver.prioritizeError(transient, auth), same(auth));
      expect(SourceResolver.prioritizeError(auth, transient), same(auth));
      expect(SourceResolver.prioritizeError(null, auth), same(auth));
    });

    test('同为可兜底错误保留最近一次', () {
      final later = StateError('later');
      expect(SourceResolver.prioritizeError(transient, later), same(later));
    });
  });

  group('取链重试', () {
    test('鉴权错误不重试，直接抛出原始错误', () async {
      var calls = 0;
      final error = PluginCallException('未登录', code: 'AUTH_REQUIRED');
      await expectLater(
        resolver.getMediaSourceWithRetry(() async {
          calls++;
          throw error;
        }),
        throwsA(
          isA<PluginCallException>().having(
            (e) => e.code,
            'code',
            'AUTH_REQUIRED',
          ),
        ),
      );
      expect(calls, 1, reason: '鉴权错误重试多少次都不会成功');
    });

    test('瞬时错误仍重试一次', () async {
      var calls = 0;
      final result = await resolver.getMediaSourceWithRetry(() async {
        calls++;
        if (calls == 1) throw StateError('network');
        return null;
      });
      expect(result, isNull);
      expect(calls, 2);
    });

    test('首次成功不重试', () async {
      var calls = 0;
      await resolver.getMediaSourceWithRetry(() async {
        calls++;
        return null;
      });
      expect(calls, 1);
    });
  });
}

Future<PluginRepository> _emptyRepo() async {
  final db = LibraryDatabase.memory();
  PluginRepository.attachDatabase(db);
  PluginRepository.resetInstance();
  final repo = await PluginRepository.open();
  PluginRepository.resetInstance();
  return repo;
}
