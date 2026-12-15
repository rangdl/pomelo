import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/runtime/pomelo_plugin_runtime.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 验证 worker 的调用代数（generation）不会让上一次调用的结果污染下一次。
///
/// 完整复现「超时后旧 promise 迟到完成」需要触发杀 isolate，代价高且不稳定；
/// 这里覆盖可达的关键路径：同一运行时连续/交错的异步调用，每次结果都只对应
/// 自己的调用，不会返回上一次的结果。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const source = r'''
let n = 0;
module.exports = {
  platform: 'gen-test',
  version: '1.0.0',
  // 返回自增计数，用于检查每次调用拿到的是本次结果而非缓存的旧值。
  search: async () => {
    n += 1;
    await new Promise((r) => setTimeout(r, 20));
    return { isEnd: true, data: [{ id: String(n) }] };
  },
};
''';

  test('连续调用各自返回本次结果（代数不串台）', () async {
    final rt = await PomeloPluginRuntime.create();
    addTearDown(rt.dispose);
    await rt.loadPlugin(source, name: 'gen-test');

    final r1 = await rt.search('a');
    final r2 = await rt.search('b');
    final r3 = await rt.search('c');

    String idOf(({List<Object> data, bool isEnd}) r) =>
        (r.data.first as Track).primarySource?.id ?? '';
    expect(idOf(r1), '1');
    expect(idOf(r2), '2');
    expect(idOf(r3), '3');
  }, timeout: const Timeout(Duration(minutes: 2)));

  // 同步抛错必须在 await 之前就写入结果。若代数赋值晚于 IIFE，
  // 这里的错误会被吞成「调用超时」。
  const throwingSource = r'''
module.exports = {
  platform: 'throw-test',
  version: '1.0.0',
  getMediaSource: () => { throw new Error('请先登录'); },
};
''';

  test('插件同步抛错时保留原始错误信息（而不是超时）', () async {
    final rt = await PomeloPluginRuntime.create();
    addTearDown(rt.dispose);
    await rt.loadPlugin(throwingSource, name: 'throw-test');

    await expectLater(
      rt.getMediaSource(
        Track(
          title: 't',
          trackSources: [
            TrackSource(id: '1', raw: const {'id': '1'}),
          ],
        ),
        '320k',
      ),
      throwsA(
        predicate<Object>(
          (e) => '$e'.contains('请先登录') && !'$e'.contains('超时'),
          '错误信息应包含插件原文且不是超时',
        ),
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  // 注意：worker isolate 只能回传字符串，异常类型在跨 isolate 边界会退化成
  // StateError，这里只约束「快速失败且信息正确」，不约束异常类型。
  test('调用插件未实现的方法快速失败，而不是等到超时', () async {
    final rt = await PomeloPluginRuntime.create();
    addTearDown(rt.dispose);
    await rt.loadPlugin(throwingSource, name: 'throw-test');

    final started = DateTime.now();
    await expectLater(
      rt.invoke('methodThatDoesNotExist', const []),
      throwsA(
        predicate<Object>(
          (e) => '$e'.contains('Unsupported') && '$e'.contains('未实现'),
          '应报未实现而不是超时',
        ),
      ),
    );
    // 快速失败：远小于调用超时（默认 20 秒）。
    expect(DateTime.now().difference(started).inSeconds, lessThan(10));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
