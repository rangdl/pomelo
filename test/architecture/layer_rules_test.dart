import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 架构分层约束的机器校验。
///
/// 规则写在 [ARCHITECTURE.md] 与 [AGENTS.md] 里，靠人审容易缓慢失守；
/// 这里把最容易退化的几条变成 CI 门槛。新增规则时**先写测试再接代码**，
/// 这样违规会在引入的那次提交就被挡下，而不是等到下一次重构才被发现。
///
/// 只解析源码文本里的 import 语句，不启动分析器：够用、快、零依赖。
void main() {
  final libDir = Directory('lib');
  final dartFiles = libDir
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'))
      // 生成代码（drift 的 *.g.dart）不是人写的分层代码：里面会有
      // `TrackSourcesCompanion.raw` 这类与 Track.raw 同名的字段，
      // 按文本匹配会误伤。分层规则只检查手写源码。
      .where((f) => !f.path.endsWith('.g.dart'))
      .toList();

  /// 在 `lib/` 内的相对路径（不含 `lib/` 前缀）。
  String relPath(File file) => file.path.replaceFirst(RegExp(r'^lib/'), '');

  /// 解析一个文件的所有相对 import 并规范化成 `lib/` 内的路径。
  ///
  /// 包内自引用（`package:pomelo/...`）与相对路径都会归一，
  /// 否则同一处违规可以换一种写法绕过检查。
  List<String> importsOf(File file) {
    final uri = file.uri;
    return RegExp(r"^\s*import\s+'([^']+)'", multiLine: true)
        .allMatches(file.readAsStringSync())
        .map((m) => m.group(1)!)
        .map<String?>((raw) {
          if (raw.startsWith('package:pomelo/')) {
            return raw.substring('package:pomelo/'.length);
          }
          if (raw.startsWith('package:')) return null;
          if (raw.startsWith('dart:')) return null;
          return uri
              .resolve(raw)
              .toFilePath()
              .replaceFirst(RegExp(r'^lib/'), '');
        })
        .whereType<String>()
        .toList();
  }

  /// 某个目录（含子目录）下所有 dart 文件的依赖边。
  List<({String from, String to})> depsFrom(String dirPrefix) {
    return [
      for (final file in dartFiles)
        if (relPath(file).startsWith(dirPrefix))
          for (final dep in importsOf(file)) (from: relPath(file), to: dep),
    ];
  }

  void expectNoDependency({
    required String from,
    required String to,
    required String message,
  }) {
    final violations = depsFrom(from).where((d) => d.to.startsWith(to)).toList()
      ..sort((a, b) => a.from.compareTo(b.from));
    expect(
      violations.map((v) => '${v.from} -> ${v.to}').toList(),
      isEmpty,
      reason: message,
    );
  }

  const features = [
    'backup',
    'home',
    'playback',
    'plugins',
    'search',
    'settings',
  ];

  group('分层依赖方向', () {
    test('shared/ 不得依赖 features/（底座不能反向依赖业务）', () {
      expectNoDependency(
        from: 'shared/',
        to: 'features/',
        message:
            'shared/ 是跨 feature 的底座，反向依赖会让任何 feature 都变成'
            '「shared 的依赖」，导致复用封面等通用组件时必须引入整个播放模块。',
      );
    });

    test('domain/ 不得依赖 presentation/ 或 application/（业务模型保持纯净）', () {
      for (final feature in features) {
        expectNoDependency(
          from: 'features/$feature/domain/',
          to: 'features/$feature/presentation/',
          message:
              'features/$feature 的 domain 层反向依赖 presentation：'
              '状态该下沉到 domain 或抽成接口，而不是让模型读 UI 的 provider。',
        );
        expectNoDependency(
          from: 'features/$feature/domain/',
          to: 'features/$feature/application/',
          message: 'features/$feature 的 domain 层不得依赖 application 层。',
        );
      }
    });

    test('data/ 不得依赖 presentation/ 或 application/', () {
      for (final feature in features) {
        expectNoDependency(
          from: 'features/$feature/data/',
          to: 'features/$feature/presentation/',
          message: 'features/$feature 的 data 层不得依赖 presentation 层。',
        );
        expectNoDependency(
          from: 'features/$feature/data/',
          to: 'features/$feature/application/',
          message: 'features/$feature 的 data 层不得依赖 application 层。',
        );
      }
    });
  });

  group('插件边界', () {
    test('只有 features/plugins/compat/ 可以读写 Track.raw', () {
      /// `raw` 是插件原始条目的透传口，按硬规则只能由兼容层碰。
      ///
      /// 只匹配宿主模型上的访问（`item.raw` / `track.raw` / `this.raw`），
      /// 不误伤其它对象同名字段——例如 LX 兼容层里 JS 响应对象的
      /// `resp.raw` 是响应体字节，与插件条目无关。
      /// 模型自身的字段声明与 `copyWith` 按目录排除。
      final rawAccess = RegExp(r'\b(item|track|this|other)\.raw\b');

      final violations = <String>[];
      for (final file in dartFiles) {
        final path = relPath(file);
        if (path.startsWith('shared/models/')) continue;
        if (path.startsWith('features/plugins/compat/')) continue;
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          if (line.trimLeft().startsWith('//')) continue;
          if (rawAccess.hasMatch(line)) {
            violations.add('$path:${i + 1}  ${line.trim()}');
          }
        }
      }
      expect(
        violations,
        isEmpty,
        reason:
            'UI / 播放 / 存储层直接读写 Track.raw 会绕过兼容层，'
            '插件格式一变就散落各处。请把取值逻辑收进 features/plugins/compat/。',
      );
    });

    test('runtime/ 不得依赖宿主 UI（presentation/）', () {
      expectNoDependency(
        from: 'features/plugins/runtime/',
        to: 'features/plugins/presentation/',
        message: '插件运行时跑在独立 isolate，不应知道宿主界面层的存在。',
      );
    });
  });

  group('全局约束', () {
    test('不得使用 StateProvider（Riverpod 3 已移除，统一用 NotifierProvider）', () {
      final violations = <String>[];
      for (final file in dartFiles) {
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          if (RegExp(r'\bStateProvider\b').hasMatch(lines[i])) {
            violations.add('${relPath(file)}:${i + 1}  ${lines[i].trim()}');
          }
        }
      }
      expect(
        violations,
        isEmpty,
        reason: '状态统一用 Riverpod 3 的 NotifierProvider。',
      );
    });

    test('页面层不得裸比较 MediaQuery 尺寸（断点只能来自 window_class.dart）', () {
      final pattern = RegExp(
        r'MediaQuery\.(sizeOf|size)\b|MediaQuery\.of\([\w.]*\)\.size\b',
      );
      final violations = <String>[];
      for (final file in dartFiles) {
        final path = relPath(file);
        if (path == 'shared/layout/window_class.dart') continue;
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          if (pattern.hasMatch(lines[i])) {
            violations.add('$path:${i + 1}  ${lines[i].trim()}');
          }
        }
      }
      expect(
        violations,
        isEmpty,
        reason:
            '断点只从 window_class.dart 来：用 WindowClassBuilder 或 '
            'context.windowClass，不要自己量窗口宽度。',
      );
    });
  });
}
