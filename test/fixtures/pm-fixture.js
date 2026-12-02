// 自写的 Pomelo 插件格式（PM v1）测试插件，不联网。
//
// 入口是顶层同步调用一次 `pm.definePlugin({...})`，区别于 MusicFree 的
// `module.exports` 与 LX 的 `lx.on/lx.send`。方法与参数统一 `(ctx, params)`。
//
// 用途：验证 PM 声明的解析、capabilities 白名单、分页 Page 形状、音质降档，
// 以及 search → getMediaSource → getLyric 链路。全部返回合成数据。

pm.definePlugin({
  id: 'pm.source.fixture',
  name: '离线测试音源',
  version: '1.0.0',
  apiVersion: 1,
  author: 'pomelo',
  description: '离线测试插件：固定曲目，不联网',

  capabilities: ['search', 'getMediaSource', 'getLyric', 'getTopLists'],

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
