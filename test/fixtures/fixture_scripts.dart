/// 测试用插件脚本的**源码内联副本**。
///
/// 为什么不直接读 `test/fixtures/*.js` 文件：
/// 真机集成测试（`integration_test/`）跑在设备上，没有仓库源码目录，只能
/// 通过 `rootBundle` 读打包进 APK 的 assets。而把 `test/fixtures/` 声明进
/// `pubspec.yaml` 的 `assets:`，会让这三个测试脚本**无条件进入正式安装包**
/// ——发布产物里不该有测试夹具。
///
/// 改成内联常量后：
/// - 单元测试与集成测试都从这里取，不再依赖文件系统或 assets；
/// - `pubspec.yaml` 的 `assets:` 可以彻底去掉这三行，正式包干净；
/// - 脚本本身仍不联网，断言只看参数传递。
///
/// 三个脚本都不含 `'''`、反斜杠与 `$`，因此可以安全放进 Dart 原始字符串
/// （`r'''...'''`）。若将来修改脚本引入这些字符，请改用插值转义或拆成多段
/// 拼接，否则会编译失败——失败是显式的，不会静默改变脚本内容。
library;

/// MusicFree 格式：固定曲目 + 参数回显，验证「加载 → 反射元信息 → 搜索 → 取链」。
const String musicFreeFixtureScript = r'''
// 自写的 MusicFree 格式测试插件（不联网）。
//
// 协议：`module.exports = { platform, version, search, getMediaSource, ... }`。
// 运行时只提供 fetch 与 JS 内建对象，没有 require/axios/cheerio。
//
// 用途：在没有第三方真实插件的情况下，验证「加载 → 反射元信息 → 搜索 →
// 取播放地址」整条链路，以及音质参数是否被原样传递。
//
// 插件里**不发起任何网络请求**：搜索返回固定曲目，取链返回一个非 http
// 的占位地址（或由 `pomeloFixtureHost` 注入的本地地址），断言只看参数传递。

module.exports = {
  platform: 'pomelo-fixture',
  version: '1.0.0',
  author: 'pomelo',
  description: '离线测试插件：固定曲目，不联网',

  // 搜索结果项未单独声明 lxSource 时，宿主用它匹配 LX 音源。
  lxSource: 'kw',

  async search(query, page, type) {
    if (type !== 'music') return { isEnd: true, data: [] };
    // 空查询返回空结果，方便测试「无结果」分支。
    if (!query) return { isEnd: true, data: [] };
    return {
      isEnd: true,
      data: [
        {
          id: 'fixture-a',
          platform: 'pomelo-fixture',
          title: '测试曲目 A',
          artist: 'pomelo',
          album: 'fixture',
          artwork: '',
          duration: 210000,
          lxSource: 'kw',
        },
        {
          id: 'fixture-b',
          platform: 'pomelo-fixture',
          title: '测试曲目 B',
          artist: 'pomelo',
          album: 'fixture',
          artwork: '',
          duration: 180000,
          lxSource: 'kw',
        },
      ],
    };
  },

  // 把收到的曲目 id 与音质回显到 url，便于断言参数确实传到了插件。
  async getMediaSource(item, quality) {
    return {
      url: 'fixture://track/' + encodeURIComponent(item.id) + '?quality=' + quality,
      headers: { 'X-Fixture': 'yes' },
    };
  },

  // 用于验证「插件抛错 → 宿主兜底」：特定 id 触发同步异常。
  async getLyric(item) {
    if (item.id === 'fixture-a') throw new Error('fixture: no lyric');
    return { rawLrc: '[00:00.00]fixture lyric' };
  },
};
''';

/// LX 格式：多音源声明 + md5 签名回显，验证 request 通道与加密桥。
const String lxFixtureScript = r'''
/**
 * @name 测试音源（LX UserApi）
 * @description 离线测试脚本：声明多音源、把参数与签名回显到 url，不联网
 * @version 1.1.0
 * @author pomelo
 *
 * 协议：宿主只在 action 为 musicUrl 时调用 request。
 * 脚本返回 `fixture://` 开头的占位地址，宿主测试只断言参数传递与签名，
 * 不做真实请求。kw 音源额外声明了 lyric action，用来验证宿主不导出它。
 */

lx.on('request', async ({ source, action, info }) => {
  // lyric 分支真实存在且能返回歌词：用来证明「脚本声明并实现了歌词，
  // 宿主仍然不导出 getLyric」——LX 脚本只负责取链。
  if (action === 'lyric') {
    return { lyric: '[00:00.00]lx fixture lyric' };
  }
  if (action !== 'musicUrl') throw new Error('unsupported action: ' + action);

  const musicInfo = (info && info.musicInfo) || {};
  const name = musicInfo.name || musicInfo.songmid || 'unknown';
  const quality = (info && info.type) || '128k';

  // 同步加密桥：验证 sendMessage('lxMd5') 可用（真实脚本常用于计算签名）。
  const sign = lx.utils.crypto.md5(source + '|' + name + '|' + quality);
  console.log('fixture resolve', source, quality, sign);

  return 'fixture://lx/' + encodeURIComponent(source)
    + '?name=' + encodeURIComponent(name)
    + '&quality=' + encodeURIComponent(quality)
    + '&sign=' + sign;
});

// 必须声明源，宿主按 source 精确匹配 LX 脚本。
lx.send('inited', {
  status: true,
  sources: {
    kw: {
      name: '测试音源-KW',
      type: 'music',
      actions: ['musicUrl', 'lyric'],
      qualitys: ['128k', '320k'],
    },
    tx: {
      name: '测试音源-TX',
      type: 'music',
      actions: ['musicUrl'],
      qualitys: ['128k', '320k', 'flac'],
    },
    wy: {
      name: '测试音源-WY',
      type: 'music',
      actions: ['musicUrl'],
      qualitys: ['128k', '320k', 'flac', 'flac24bit'],
    },
  },
});
''';

/// PM v1 格式：声明解析 + Page 契约 + 榜单，验证 capabilities 白名单与音质降档。
const String pmFixtureScript = r'''
// 自写的 Pomelo 插件格式（PM v1）测试插件，不联网。
//
// 入口是顶层同步调用一次 `pm.definePlugin({...})`，区别于 MusicFree 的
// `module.exports` 与 LX 的 `lx.on/lx.send`。方法与参数统一 `(ctx, params)`。
//
// 用途：验证 PM 声明的解析、capabilities 白名单、分页 Page 形状、音质降档，
// 以及 search → getMediaSource → getLyric 链路。全部返回合成数据。

pm.definePlugin({
  name: '离线测试音源',
  version: '1.0.0',
  apiVersion: '2.0.0',
  author: 'pomelo',
  description: '离线测试插件：固定曲目，不联网',

  permissions: ['cache'],
  capabilities: ['search', 'playback', 'lyric', 'toplist'],

  sources: [
    { key: 'fixture', name: '测试源', qualities: ['128k', '320k', 'flac'] },
  ],

  settings: [
    {
      key: 'token',
      type: 'secret',
      label: '访问令牌',
      default: '',
      description: '仅用于验证设置项 schema 渲染',
    },
    {
      key: 'region',
      type: 'select',
      label: '区域',
      options: ['cn', 'us'],
      default: 'cn',
    },
  ],

  async search(ctx, { query, page, type }) {
    // 非音乐类型返回空页，便于测试 tab 切换。
    if (type !== 'music') return { items: [], hasMore: false };
    if (!query) return { items: [], hasMore: false };
    // 第 2 页起返回空，验证 hasMore 分页契约。
    if (page > 1) return { items: [], hasMore: false };
    return {
      items: [
        {
          id: 'pm-fixture-a',
          title: '测试曲目 A',
          artists: ['pomelo'],
          album: 'fixture',
          duration: 210,
          source: 'fixture',
          extra: { region: ctx.settings.region },
        },
        {
          id: 'pm-fixture-b',
          title: '测试曲目 B',
          artists: ['pomelo'],
          album: 'fixture',
          duration: 180,
          source: 'fixture',
        },
      ],
      hasMore: false,
    };
  },

  // 把 track id 与音质回显到 url，断言参数传递；不发起真实请求。
  async getMediaSource(ctx, { track, quality }) {
    return {
      url:
        'fixture://pm/' +
        encodeURIComponent(track.id) +
        '?quality=' +
        quality +
        '&source=' +
        (ctx.sourceKey || 'fixture'),
      headers: { 'X-Fixture': 'yes' },
      quality,
    };
  },

  async getLyric(ctx, { track }) {
    if (track.id === 'pm-fixture-a') throw new Error('fixture: no lyric');
    return '[00:00.00]fixture lyric';
  },

  async getTopLists() {
    return [
      { id: 'fixture-top', title: '测试榜单', description: '离线榜单' },
    ];
  },
});
''';
