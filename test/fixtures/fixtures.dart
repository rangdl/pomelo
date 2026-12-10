/// 读取测试用插件脚本。
///
/// 脚本内容以 Dart 常量形式内联在 [fixture_scripts.dart] 里，而不是放在
/// `test/fixtures/*.js` 再由 `pubspec.yaml` 的 `assets:` 打包——那样会让
/// 测试夹具进正式安装包。详见 `fixture_scripts.dart` 的说明。
library;

import 'fixture_scripts.dart';

/// 按文件名取夹具脚本。
///
/// 保留按名查找的形态，是因为调用方（单元测试与集成测试）原本就按
/// `musicfree-fixture.js` 这类文件名引用；换成枚举式 API 只会让调用点
/// 更啰嗦，而文件名的语义（哪个格式）正是测试要表达的东西。
///
/// 未知文件名直接抛错，不做兜底——测试里写错名字应当立刻失败。
String readFixture(String name) => switch (name) {
  'musicfree-fixture.js' => musicFreeFixtureScript,
  'lx-fixture.js' => lxFixtureScript,
  'pm-fixture.js' => pmFixtureScript,
  _ => throw ArgumentError.value(name, 'name', '未知的测试夹具脚本'),
};
