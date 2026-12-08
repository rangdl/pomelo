import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/compat/media_adapter.dart';
import 'package:pomelo/features/plugins/compat/raw_utils.dart';
import 'package:pomelo/features/plugins/compat/track_adapter.dart';
import 'package:pomelo/features/plugins/domain/plugin_record.dart';
import 'package:pomelo/features/plugins/domain/plugin_source.dart';
import 'package:pomelo/features/plugins/domain/source_keys.dart';
import 'package:pomelo/shared/models/media_item.dart';

PluginRecord _plugin({
  String id = 'p',
  String platform = 'p',
  List<String> sourceKeys = const [],
  List<String>? userSourceKeys,
}) {
  return PluginRecord(
    id: id,
    name: platform,
    platform: platform,
    version: '1.0.0',
    source: '',
    sourceKeys: sourceKeys,
    userSourceKeys: userSourceKeys,
  );
}

void main() {
  group('effectiveSourceKeys', () {
    test('没有手动指定时直接用插件自报的值', () {
      final p = _plugin(sourceKeys: const ['kw', 'tx']);
      expect(effectiveSourceKeys(p), ['kw', 'tx']);
    });

    test('宿主不再按 platform 名推断音源', () {
      final p = _plugin(platform: '某插件·酷狗', sourceKeys: const []);
      expect(effectiveSourceKeys(p), isEmpty);
    });

    test('用户手动指定优先', () {
      final p = _plugin(sourceKeys: const ['kw'], userSourceKeys: const ['kg']);
      expect(effectiveSourceKeys(p), ['kg']);
    });

    test('userSourceKeys 能 JSON 往返', () {
      final p = _plugin(userSourceKeys: const ['kg', 'tx']);
      final restored = PluginRecord.fromJson(p.toJson());
      expect(restored.userSourceKeys, ['kg', 'tx']);
    });
  });

  group('primarySourceKey', () {
    test('唯一声明时采用它', () {
      expect(primarySourceKey(_plugin(sourceKeys: const ['kw'])), 'kw');
    });

    test('多声明（聚合插件）返回 null', () {
      expect(primarySourceKey(_plugin(sourceKeys: const ['kw', 'tx'])), isNull);
    });

    test('没有任何声明时返回 null', () {
      expect(primarySourceKey(_plugin()), isNull);
    });
  });

  group('trackFromPlugin 来源归一', () {
    test('条目自带 source 时以它为准', () {
      final p = _plugin(id: 'agg', sourceKeys: const ['kw', 'tx']);
      final track = trackFromPlugin({
        'title': 'a',
        'source': 'tx',
      }, origin: TrackOrigin.of(p));
      expect(track.sourceKey, 'tx');
      expect(track.pluginId, 'agg');
    });

    test('条目没有 source 时用插件声明的唯一 key', () {
      final p = _plugin(id: 'kwplugin', sourceKeys: const ['kw']);
      final track = trackFromPlugin({'title': 'a'}, origin: TrackOrigin.of(p));
      expect(track.sourceKey, 'kw');
    });

    test('宿主不做平台名翻译：无法确定时没有 sourceKey', () {
      final p = _plugin(id: 'x', platform: '某插件·酷狗');
      final track = trackFromPlugin({'title': 'a'}, origin: TrackOrigin.of(p));
      expect(track.sourceKey, isNull);
    });

    test('注入 MusicFree 的公开字段 platform', () {
      final p = _plugin(id: 'kwplugin', platform: '酷我音乐');
      final track = trackFromPlugin({
        'title': 'a',
        'platform': '旧平台',
      }, origin: TrackOrigin.of(p));
      // 以来源插件为准，覆盖上一跳残留的值。
      expect(track.raw['platform'], '酷我音乐');
      // 是公开字段：下发插件时不能剥掉。
      expect(trackPayload(track)['platform'], '酷我音乐');
      // 宿主内部标记不存在。
      expect(trackPayload(track).containsKey('_pluginId'), isFalse);
    });
  });

  group('mediaItemFromPlugin 条目归一', () {
    test('歌单/专辑/歌手条目也注入 platform 与插件 id', () {
      final p = _plugin(id: 'kwplugin', platform: '酷我音乐');
      final item = mediaItemFromPlugin(
        {'id': 's1', 'title': '歌单'},
        kind: MediaKind.sheet,
        origin: TrackOrigin.of(p),
      );
      expect(item.raw['platform'], '酷我音乐');
      expect(item.pluginId, 'kwplugin');
      // 集合类型不参与取链兜底，不打音源 key。
      expect(item.raw.containsKey('_sourceKey'), isFalse);
    });

    test('下发插件时平台保留、内部标记剥离', () {
      final p = _plugin(id: 'x', platform: '某平台');
      final payload = mediaItemToPlugin(
        mediaItemFromPlugin(
          {'id': '1'},
          kind: MediaKind.sheet,
          origin: TrackOrigin.of(p),
        ),
      );
      expect(payload['platform'], '某平台');
      expect(payload.containsKey('_pluginId'), isFalse);
    });
  });

  group('PM identity', () {
    PluginRecord pmPlugin({String id = 'pm.a', String idSpace = 'shared'}) {
      return PluginRecord(
        id: id,
        name: id,
        platform: 'Demo',
        version: '1.0.0',
        source: '',
        format: PluginFormat.pm,
        sourceKeys: const ['demo'],
        sources: [PluginSource(key: 'demo', name: 'Demo', idSpace: idSpace)],
      );
    }

    test('shared 源：identity = sourceKey:id，可跨插件合并', () {
      final track = trackFromPlugin({
        'id': '42',
        'title': 'a',
        'source': 'demo',
      }, origin: TrackOrigin.of(pmPlugin()));
      expect(track.identity, 'demo:42');
    });

    test('PM 源不区分 shared/private：identity 一律 sourceKey:id', () {
      // 规则已简化（见 docs/local-library-plan.md §2.2）：PM 插件的 sourceKey
      // 一律视为共享命名空间，同 sourceKey 的不同插件认为 id 语义一致。
      // 因此 private 源也得到 `demo:42`，不再带插件前缀。
      final track = trackFromPlugin({
        'id': '42',
        'title': 'a',
        'source': 'demo',
      }, origin: TrackOrigin.of(pmPlugin(id: 'pm.b', idSpace: 'private')));
      expect(track.identity, 'demo:42');
    });

    test('非 PM 插件 identity 用 pluginId:id', () {
      final track = trackFromPlugin({
        'id': '42',
      }, origin: TrackOrigin.of(_plugin(id: 'legacy')));
      expect(track.identity, 'legacy:42');
    });

    test('多源时第一个声明源为主源', () {
      final p = PluginRecord(
        id: 'pm.multi',
        name: 'multi',
        platform: 'Multi',
        version: '1.0.0',
        source: '',
        format: PluginFormat.pm,
        sources: const [
          PluginSource(key: 'a', name: 'A'),
          PluginSource(key: 'b', name: 'B'),
        ],
      );
      expect(primarySourceKey(p), 'a');
      final track = trackFromPlugin({'id': '1'}, origin: TrackOrigin.of(p));
      expect(track.sourceKey, 'a');
    });
  });

  test('sourceKeyLabel 原样返回 key', () {
    expect(sourceKeyLabel('kg'), 'kg');
    expect(sourceKeyLabel('任意自定义'), '任意自定义');
  });

  group('stripMarkup 去搜索高亮标签', () {
    test('去掉 <em> 标签', () {
      expect(stripMarkup('<em>晴天</em>'), '晴天');
    });

    test('去掉多个标签并保留内部文字', () {
      expect(stripMarkup('<em>爱</em>如<em>潮水</em>'), '爱如潮水');
    });

    test('还原常见 HTML 实体', () {
      expect(stripMarkup('A &amp; B'), 'A & B');
      expect(stripMarkup('&lt;test&gt;'), '<test>');
    });

    test('普通文本原样返回', () {
      expect(stripMarkup('普通歌名'), '普通歌名');
    });

    test('空串安全', () {
      expect(stripMarkup(''), '');
    });
  });
}
