import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/runtime/pomelo_plugin_runtime.dart';

/// MusicFree 协议契约回归：这些行为官方有、宿主曾缺失，补齐后需要长期锁定。
///
/// 全部用"回显型"脚本，不依赖外网，可以稳定跑在 CI 里。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// 加载一个脚本并返回运行时，失败信息带上 initError 便于定位。
  Future<PomeloPluginRuntime> load(
    String script, {
    String name = 'contract',
    Map<String, dynamic> userVariables = const {},
  }) async {
    final rt = await PomeloPluginRuntime.create();
    addTearDown(rt.dispose);
    await rt.loadPlugin(script, name: name, userVariables: userVariables);
    return rt;
  }

  test('沙箱注入 env.lang / env.os / process，形参与官方一致', () async {
    final rt = await load(r'''
module.exports = {
  platform: 'envtest',
  async inspect() {
    return {
      lang: env.lang,
      os: env.os,
      processPlatform: process.platform,
      processVersion: process.version,
      processEnvIsEnv: process.env === env,
    };
  },
};
''');

    final result = await rt.invoke('inspect', []) as Map;
    expect(result['lang'], 'zh-CN');
    expect(result['os'], 'android');
    expect(result['processPlatform'], 'android');
    expect(result['processVersion'], isA<String>());
    expect(result['processEnvIsEnv'], isTrue);
  });

  test('userVariables 注入到 env.getUserVariables()', () async {
    final rt = await load(
      r'''
module.exports = {
  platform: 'varstest',
  userVariables: [{key: 'musicSource', name: '音源', hint: '默认 netease'}],
  async inspect() {
    const v = env.getUserVariables();
    return {value: v.musicSource || null};
  },
};
''',
      userVariables: const {'musicSource': 'tidal'},
    );

    final result = await rt.invoke('inspect', []) as Map;
    expect(result['value'], 'tidal');
  });

  test('userVariables 定义与 cacheControl 被反射', () async {
    final rt = await PomeloPluginRuntime.create();
    addTearDown(rt.dispose);
    final loaded = await rt.loadPlugin(r'''
module.exports = {
  platform: 'reflecttest',
  cacheControl: 'no-store',
  userVariables: [
    {key: 'token', name: '令牌', hint: '必填'},
    {name: '没有 key 的会被丢弃'},
  ],
  async search() { return {isEnd: true, data: []}; },
};
''', name: 'reflecttest');

    expect(loaded.cacheControl, 'no-store');
    expect(loaded.disableLinkCache, isTrue);
    expect(loaded.userVariables, hasLength(1));
    expect(loaded.userVariables.first['key'], 'token');
    expect(loaded.userVariables.first['name'], '令牌');
    expect(loaded.userVariables.first['hint'], '必填');
  });

  test('未声明 cacheControl 时不禁用链接缓存', () async {
    final rt = await PomeloPluginRuntime.create();
    addTearDown(rt.dispose);
    final loaded = await rt.loadPlugin(r'''
module.exports = {
  platform: 'defaultcache',
  async search() { return {isEnd: true, data: []}; },
};
''', name: 'defaultcache');

    expect(loaded.cacheControl, '');
    expect(loaded.disableLinkCache, isFalse);
  });

  test('cheerio 可加载但调用时明确报错（不再静默返回空）', () async {
    final rt = await load(r'''
const cheerio = require('cheerio');
module.exports = {
  platform: 'cheeriotest',
  async search() {
    const $ = cheerio.load('<div><a href="/x">hi</a></div>');
    return {isEnd: true, data: [{id: $('a').attr('href')}]};
  },
};
''');

    await expectLater(
      rt.invoke('search', ['q', 1, 'music']),
      throwsA(
        predicate(
          (e) => '$e'.contains('cheerio 未实现'),
          '错误信息说明 cheerio 不可用',
        ),
      ),
    );
  });

  group('getRecommendSheetTags 结构适配', () {
    test('官方分组 + pinned 全部展平，且带分组名', () async {
      final rt = await load(r'''
module.exports = {
  platform: 'tagsgroup',
  async getRecommendSheetTags() {
    return {
      pinned: [{id: 'hot', title: '热门'}],
      data: [
        {title: '语种', data: [{id: 'cn', title: '华语'}, {id: 'en', title: '欧美'}]},
        {title: '风格', data: [{id: 'pop', title: '流行'}]},
      ],
    };
  },
};
''');

      final tags = await rt.getRecommendSheetTags();
      expect(tags.map((t) => t['id']), ['hot', 'cn', 'en', 'pop']);
      expect(tags.map((t) => t['_group']), ['推荐', '语种', '语种', '风格']);
    });

    test('平铺 {data: [tag]} 与裸数组仍然兼容', () async {
      final flat = await load(r'''
module.exports = {
  platform: 'tagsflat',
  async getRecommendSheetTags() {
    return {data: [{id: 'a', title: 'A'}, {id: 'b', title: 'B'}]};
  },
};
''');
      expect((await flat.getRecommendSheetTags()).map((t) => t['id']), [
        'a',
        'b',
      ]);

      final bare = await load(r'''
module.exports = {
  platform: 'tagsbare',
  async getRecommendSheetTags() {
    return [{id: 'x', title: 'X'}];
  },
};
''');
      expect((await bare.getRecommendSheetTags()).map((t) => t['id']), ['x']);
    });

    test('没有 id 的条目被丢弃（点了也没有意义）', () async {
      final rt = await load(r'''
module.exports = {
  platform: 'tagsnoid',
  async getRecommendSheetTags() {
    return {data: [{title: '分组但没有 id'}, {id: 'ok', title: '可用'}]};
  },
};
''');
      expect((await rt.getRecommendSheetTags()).map((t) => t['id']), ['ok']);
    });
  });

  test('defaultSearchType 被反射（未声明时为空，由宿主回退 music）', () async {
    final declared = await PomeloPluginRuntime.create();
    addTearDown(declared.dispose);
    final a = await declared.loadPlugin(r'''
module.exports = {
  platform: 'defaulttype',
  defaultSearchType: 'sheet',
  supportedSearchType: ['music', 'sheet'],
  async search() { return {isEnd: true, data: []}; },
};
''', name: 'defaulttype');
    expect(a.defaultSearchType, 'sheet');
    expect(a.supportedSearchTypes, ['music', 'sheet']);

    final absent = await PomeloPluginRuntime.create();
    addTearDown(absent.dispose);
    final b = await absent.loadPlugin(r'''
module.exports = {
  platform: 'notype',
  async search() { return {isEnd: true, data: []}; },
};
''', name: 'notype');
    expect(b.defaultSearchType, '');
  });

  test('hints 被反射，非字符串条目被过滤', () async {
    final rt = await PomeloPluginRuntime.create();
    addTearDown(rt.dispose);
    final loaded = await rt.loadPlugin(r'''
module.exports = {
  platform: 'hintstest',
  hints: {
    importMusicSheet: ['版权提示', 42, ''],
    importMusicItem: '单条提示',
    unknownMethod: ['无关心'],
  },
  async search() { return {isEnd: true, data: []}; },
};
''', name: 'hintstest');

    expect(loaded.hints['importMusicSheet'], ['版权提示']);
    expect(loaded.hints['importMusicItem'], ['单条提示']);
    expect(loaded.hints['unknownMethod'], ['无关心']);
  });

  test('未声明 hints 时为空表，不会抛错', () async {
    final rt = await PomeloPluginRuntime.create();
    addTearDown(rt.dispose);
    final loaded = await rt.loadPlugin(r'''
module.exports = {
  platform: 'nohints',
  async search() { return {isEnd: true, data: []}; },
};
''', name: 'nohints');
    expect(loaded.hints, isEmpty);
  });

  test('platform 注入后插件能读到 musicItem.platform', () async {
    final rt = await load(r'''
module.exports = {
  platform: 'platformecho',
  async echo(item) { return {platform: item.platform || null}; },
};
''');
    final result = await rt.invoke('echo', [
      {'id': '1', 'platform': 'platformecho'},
    ]) as Map;
    expect(result['platform'], 'platformecho');
  });
}
