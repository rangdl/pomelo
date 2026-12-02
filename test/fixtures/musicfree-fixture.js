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
