/**
 * @name 测试音源（LX UserApi）
 * @description 离线测试脚本：声明多音源、把参数与签名回显到 url，不联网
 * @version 1.1.0
 * @author pomelo
 *
 * 协议：宿主只在 action 为 musicUrl 时调用 request。
 * 脚本返回 `fixture://` 开头的占位地址，宿主测试只断言参数传递与签名，
 * 不做真实请求。
 */

lx.on('request', async ({ source, action, info }) => {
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
      actions: ['musicUrl'],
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
