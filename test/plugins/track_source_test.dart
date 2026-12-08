import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/compat/track_adapter.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 来源模型与落盘格式的单测。
///
/// 重点不是序列化本身，而是三条容易出错的语义：
/// 1. identity 规则（PM 共享 / 非 PM 私有 / 插件私有源）；
/// 2. 旧 JSON 的兼容读取；
/// 3. 合并时展示字段只补空、来源按 identity 去重。
void main() {
  group('TrackSource.identity', () {
    test('PM 共享源：sourceKey:id', () {
      const source = TrackSource(
        id: '42',
        pluginId: 'pm.kugou',
        sourceKey: 'kg',
        idSpace: SourceIdSpace.shared,
      );
      expect(source.identity, 'kg:42');
    });

    test('同 sourceKey 的两个 PM 插件得到同一个 identity', () {
      const a = TrackSource(
        id: '42',
        pluginId: 'pm.kugou-a',
        sourceKey: 'kg',
        idSpace: SourceIdSpace.shared,
      );
      const b = TrackSource(
        id: '42',
        pluginId: 'pm.kugou-b',
        sourceKey: 'kg',
        idSpace: SourceIdSpace.shared,
      );
      expect(a.identity, b.identity);
    });

    test('MusicFree / LX：pluginId:id', () {
      const source = TrackSource(id: 'abc', pluginId: 'mf.foo');
      expect(source.identity, 'mf.foo:abc');
    });

    test('PM 私有源：带插件 id 前缀', () {
      const source = TrackSource(
        id: 'abc',
        pluginId: 'pm.bar',
        sourceKey: 'demo',
        idSpace: SourceIdSpace.private,
      );
      expect(source.identity, 'pm.bar:demo:abc');
    });

    test('id 为空时 identity 为空串', () {
      const source = TrackSource(id: '', pluginId: 'p');
      expect(source.identity, '');
    });
  });

  group('音质档位', () {
    test('MusicFree 档位名映射到统一档位', () {
      expect(qualityKeyOf('low'), kQuality128k);
      expect(qualityKeyOf('standard'), kQuality320k);
      expect(qualityKeyOf('high'), kQualityFlac);
      expect(qualityKeyOf('super'), kQualityFlac24bit);
    });

    test('裸数字与 PM 档位名也识别', () {
      expect(qualityKeyOf('128'), kQuality128k);
      expect(qualityKeyOf('320k'), kQuality320k);
      expect(qualityKeyOf('flac24bit'), kQualityFlac24bit);
    });

    test('无法识别返回 null', () {
      expect(qualityKeyOf('viper_atmos'), isNull);
      expect(qualityKeyOf(''), isNull);
    });

    test('pickVariant 按偏好降级，跳过不可用档位', () {
      const source = TrackSource(
        id: '1',
        variants: [
          TrackVariant(qualityKey: kQuality128k),
          TrackVariant(qualityKey: kQuality320k),
          TrackVariant(qualityKey: kQualityFlac, available: false),
        ],
      );
      // 请求无损：flac 不可用 → 退到 320k
      expect(source.pickVariant(kQualityFlac24bit)?.qualityKey, kQuality320k);
      // 请求 320k：直接命中
      expect(source.pickVariant(kQuality320k)?.qualityKey, kQuality320k);
    });

    test('不声明档位时 pickVariant 返回 null', () {
      const source = TrackSource(id: '1');
      expect(source.pickVariant(kQualityFlac), isNull);
    });
  });

  group('落盘与兼容', () {
    test('新格式往返', () {
      const track = Track(
        id: '1',
        title: '晴天',
        artists: ['周杰伦'],
        album: '叶惠美',
        duration: Duration(seconds: 269),
        trackSources: [
          TrackSource(
            id: 'abc',
            pluginId: 'pm.kugou',
            sourceKey: 'kg',
            idSpace: SourceIdSpace.shared,
            raw: {'hash': 'abc'},
            variants: [
              TrackVariant(
                qualityKey: kQuality320k,
                bitrate: 320,
                format: 'mp3',
              ),
            ],
          ),
        ],
      );
      final restored = trackFromStored(trackToJson(track));
      expect(restored.id, '1');
      expect(restored.title, '晴天');
      expect(restored.trackSources.length, 1);
      expect(restored.identity, 'kg:abc');
      expect(restored.primarySource!.variants.single.qualityKey, kQuality320k);
    });

    test('旧扁平格式（有 raw、无 trackSources）能读出来', () {
      final restored = trackFromStored({
        'id': 'abc',
        'title': '晴天',
        'artists': ['周杰伦'],
        'pluginId': 'pm.kugou',
        'sourceKey': 'kg',
        'identity': 'kg:abc',
        'raw': {'hash': 'abc'},
      });
      expect(restored.trackSources.length, 1);
      // 旧 identity 形如 `kg:abc`，据此反推为共享源。
      expect(restored.primarySource!.idSpace, SourceIdSpace.shared);
      expect(restored.identity, 'kg:abc');
    });

    test('更旧的插件形状数据能迁移', () {
      final restored = trackFromStored({
        'id': '42',
        'title': 'a',
        '_pluginId': 'lx',
        '_identity': 'lx:42',
      });
      expect(restored.primarySource!.pluginId, 'lx');
      expect(restored.identity, 'lx:42');
    });
  });

  group('合并', () {
    test('第二个来源追加，展示字段只补空不覆盖', () {
      const base = Track(
        id: '1',
        title: '晴天',
        artists: ['周杰伦'],
        album: '叶惠美',
        trackSources: [
          TrackSource(
            id: 'abc',
            pluginId: 'pm.kugou',
            sourceKey: 'kg',
            idSpace: SourceIdSpace.shared,
          ),
        ],
      );
      const incoming = Track(
        id: '1',
        title: '晴天',
        artists: ['周杰伦'],
        album: '', // 空，应被 base 的「叶惠美」保留
        duration: Duration(seconds: 269), // base 没有，应补上
        trackSources: [
          TrackSource(
            id: 'xyz',
            pluginId: 'pm.qq',
            sourceKey: 'tx',
            idSpace: SourceIdSpace.shared,
          ),
        ],
      );
      final merged = base.mergeWith(incoming);
      expect(merged.album, '叶惠美');
      expect(merged.duration, const Duration(seconds: 269));
      expect(merged.trackSources.length, 2);
      expect(merged.trackSources.map((s) => s.identity).toSet(), {
        'kg:abc',
        'tx:xyz',
      });
    });

    test('同 identity 的来源不重复追加', () {
      const base = Track(
        id: '1',
        title: '晴天',
        trackSources: [
          TrackSource(
            id: 'abc',
            pluginId: 'pm.kugou',
            sourceKey: 'kg',
            idSpace: SourceIdSpace.shared,
          ),
        ],
      );
      const dup = Track(
        id: '1',
        title: '晴天',
        trackSources: [
          TrackSource(
            id: 'abc',
            pluginId: 'pm.kugou-2',
            sourceKey: 'kg',
            idSpace: SourceIdSpace.shared,
          ),
        ],
      );
      expect(base.mergeWith(dup).trackSources.length, 1);
    });
  });

  group('variantsOf', () {
    test('从 qualities map 解析档位并统一命名', () {
      final variants = variantsOf(const {
        'qualities': {
          'high': {'url': 'https://x/flac'},
          'standard': {'url': 'https://x/320.mp3'},
          'super': {'url': 'https://x/24bit.flac'},
        },
      });
      expect(variants.map((v) => v.qualityKey).toList(), [
        kQuality320k,
        kQualityFlac,
        kQualityFlac24bit,
      ]);
    });

    test('没有 qualities 时返回空列表，不伪造档位', () {
      expect(variantsOf(const {'id': '1'}), isEmpty);
    });
  });
}
