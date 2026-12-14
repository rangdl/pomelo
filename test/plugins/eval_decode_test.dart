import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/runtime/pomelo_plugin_runtime.dart';

/// JS 求值结果的解码必须只解一层。
///
/// 回归：`_evalRaw` 在 `JSON.stringify(expr)` 的结果上解一次后，又对
/// 「解出来还是字符串」的再 `jsonDecode` 一次。内容恰好是合法 JSON 的
/// 字符串（插件把错误信息写成 `{"code":1}` 之类）会被多解成 Map，
/// 调用方按 `is String` 判断时认不出来，真正的报错信息就此丢失。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('LX 加载错误的 message 是合法 JSON 字符串时，错误信息不丢失', () async {
    // 顶层抛出一个 message 为 JSON 文本的异常；宿主把它记进
    // `__lx_loadError`，随后由 _evalRaw 读回并当作加载失败原因上报。
    const source = r'''
throw new Error('{"code":401,"message":"授权已过期"}');
''';

    final rt = await PomeloPluginRuntime.create();
    addTearDown(rt.dispose);

    await expectLater(
      rt.loadPlugin(source, name: 'json-error.js'),
      throwsA(
        predicate<Object>((e) {
          final text = '$e';
          // 关键：原始报错文本要原样出现在异常里，而不是变成一个 Map
          // 或被替换成「无法识别插件格式」。
          return text.contains('401') || text.contains('授权已过期');
        }),
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
}
