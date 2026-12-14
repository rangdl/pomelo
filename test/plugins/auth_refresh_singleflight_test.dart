import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/runtime/pomelo_plugin_runtime.dart';

/// AUTH_EXPIRED 自动续期必须**单飞**。
///
/// 回归：原来用 `bool _refreshing` 互斥，并发请求里第一个去续期，
/// 其余看到别人正在刷新就 `return false`，于是「续期明明成功了，但它们
/// 自己的 AUTH_EXPIRED 仍被重抛」——批量取链时会随机几首失败。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 前两次 search 抛 AUTH_EXPIRED，之后（续期完成）正常返回。
  // loginRefresh 故意慢一点，保证并发的第二个请求落在续期窗口内。
  const source = r'''
var expired = 2;
function authError() {
  var e = new Error('授权已过期');
  e.code = 'AUTH_EXPIRED';
  return e;
}
pm.definePlugin({
  name: '续期竞态',
  version: '1.0.0',
  apiVersion: '2.0.0',
  author: 'pomelo',
  permissions: ['network'],
  capabilities: ['search', 'playback'],
  sources: [{ key: 'race', name: '竞态源', qualities: ['128k'] }],
  search: async function (ctx, params) {
    if (expired > 0) {
      expired--;
      throw authError();
    }
    return { items: [{ id: '1', title: '续期后的歌', artists: ['a'] }], hasMore: false };
  },
  loginRefresh: async function (ctx) {
    await new Promise(function (resolve) { setTimeout(resolve, 300); });
    return { status: 'confirmed', credentials: { token: 'new' } };
  },
});
''';

  test('并发的第二个 AUTH_EXPIRED 复用同一次续期，不各自失败', () async {
    final rt = await PomeloPluginRuntime.create();
    addTearDown(rt.dispose);
    var refreshes = 0;
    rt.onAuthRefreshed = (_, _) async => refreshes++;
    await rt.loadPlugin(source, name: 'auth-race.js');
    expect(rt.supportsLoginRefresh, isTrue);

    // 两个请求几乎同时发出，都撞上 AUTH_EXPIRED。
    final results = await Future.wait([rt.search('a'), rt.search('b')]);

    // 两个都应拿到续期后的正常结果，而不是其中一个抛异常。
    expect(results[0].data, isNotEmpty);
    expect(results[1].data, isNotEmpty);
    // 续期只发生一次（单飞），不是两个请求各刷一次。
    expect(refreshes, 1, reason: '并发续期应合并成一次');
  }, timeout: const Timeout(Duration(minutes: 2)));

  // MusicFree 格式：错误对象同样带 code，宿主要能识别出 AUTH_EXPIRED。
  const musicFreeSource = r'''
var expired = 1;
module.exports = {
  platform: 'mf-auth',
  version: '1.0.0',
  async search() {
    if (expired > 0) {
      expired--;
      var e = new Error('授权已过期');
      e.code = 'AUTH_EXPIRED';
      throw e;
    }
    return { isEnd: true, data: [{ id: '1', title: '续期后的歌', artist: 'a' }] };
  },
  async loginRefresh() {
    return { status: 'confirmed', credentials: { token: 'new' } };
  },
};
''';

  test('MusicFree 插件的 AUTH_EXPIRED 也能识别并续期', () async {
    // 回归：MusicFree 调用路径曾只回传 e.message，把 code 丢掉，
    // 于是这类插件的 AUTH_EXPIRED 永远识别不出来，续期链路形同虚设。
    final rt = await PomeloPluginRuntime.create();
    addTearDown(rt.dispose);
    var refreshes = 0;
    rt.onAuthRefreshed = (_, _) async => refreshes++;
    await rt.loadPlugin(musicFreeSource, name: 'mf-auth.js');
    expect(rt.supportsLoginRefresh, isTrue);

    final result = await rt.search('a');
    expect(result.data, isNotEmpty);
    expect(refreshes, 1);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
