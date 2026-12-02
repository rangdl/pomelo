import 'dart:io';

/// 读取 `test/fixtures/` 下的自写测试脚本。
///
/// 测试里的插件脚本一律从这里取：既不是第三方真实脚本，也不联网。
/// 相对路径以仓库根为基准（`flutter test` 的工作目录就是仓库根）。
String readFixture(String name) =>
    File('test/fixtures/$name').readAsStringSync();
