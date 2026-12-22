import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 响应式 UI 规范（docs/responsive-ui-spec.md）§11 的机器守卫。
///
/// 只做源码文本检查：快、零依赖、不启动分析器。新增规则先加在这里。
void main() {
  final dartFiles = Directory('lib')
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'))
      .where((f) => !f.path.endsWith('.g.dart'))
      .toList();

  String relPath(File file) => file.path.replaceFirst(RegExp(r'^lib/'), '');

  /// 扫描每个文件中命中 [pattern] 的行；排除 [allowed] 里的路径前缀。
  List<String> scan(
    RegExp pattern, {
    Set<String> allowed = const {},
    bool Function(String path, int line, String text)? ignore,
  }) {
    final violations = <String>[];
    for (final file in dartFiles) {
      final path = relPath(file);
      if (allowed.any(path.startsWith)) continue;
      final lines = file.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final text = lines[i];
        if (pattern.hasMatch(text) &&
            !(ignore?.call(path, i + 1, text) ?? false)) {
          violations.add('$path:${i + 1}  ${text.trim()}');
        }
      }
    }
    return violations;
  }

  group('页面层平台能力分支', () {
    test('页面层不得直接出现 Platform.is*（统一走 shared/platform）', () {
      final violations = scan(
        RegExp(r'\bPlatform\.is[A-Z]'),
        allowed: {
          // 平台能力的唯一出口与平台适配层。
          'shared/platform/',
          'shared/settings/offline_library.dart',
          // data 层（平台相关 I/O）暂未迁移，登记为已知例外。
          'features/playback/data/',
          'main.dart',
        },
      );
      expect(
        violations,
        isEmpty,
        reason: '页面层不要直接判断平台：用 platformCapabilitiesProvider。',
      );
    });
  });

  group('弹层统一入口', () {
    test('页面层不得裸调 showDialog / showModalBottomSheet', () {
      final violations = scan(
        RegExp(
          r'\bshowDialog\s*<|\bshowDialog\s*\(|\bshowModalBottomSheet\s*<|\bshowModalBottomSheet\s*\(',
        ),
        // 弹层实现已下沉到框架 responsive_kit，应用层无白名单文件。
        allowed: const {},
        ignore: (path, line, text) {
          // 插件登录弹层：规范 §6.4 登记的例外（带扫码轮询的状态机）。
          if (path ==
              'features/plugins/presentation/plugin_detail_screen.dart') {
            return true;
          }
          return text.trimLeft().startsWith('//');
        },
      );
      expect(
        violations,
        isEmpty,
        reason:
            '弹层统一走 showAppModal / showAppCustomDialog / showSelectionSheet。',
      );
    });

    test('页面层不得裸调 showSnackBar（统一用 TopToast）', () {
      final violations = scan(
        RegExp(r'\bshowSnackBar\s*\('),
        allowed: {'shared/widgets/top_toast.dart'},
      );
      expect(violations, isEmpty, reason: '轻提示统一用 TopToast 四个级别。');
    });
  });

  group('动效令牌', () {
    test('动画时长不得写裸 Duration 字面量（统一用 AppMotion）', () {
      // 匹配 duration / transitionDuration / reverseTransitionDuration 后跟
      // 毫秒字面量的写法，兼容跨行（`Duration(\n  milliseconds: 300,`）。
      final pattern = RegExp(
        r'\b(?:duration|transitionDuration|reverseTransitionDuration)\s*[:=]\s*'
        r'(?:const\s+)?Duration\s*\(\s*milliseconds\s*:\s*\d',
      );
      final allowed = {
        // 动效令牌定义自身。
        'shared/ui/motion.dart',
        // 用户可调的导航动画风格预设（5 档时长），规范登记为例外。
        'shared/layout/nav_bar_capsule.dart',
      };
      final violations = <String>[];
      for (final file in dartFiles) {
        final path = relPath(file);
        if (allowed.any(path.startsWith)) continue;
        final source = file.readAsStringSync();
        for (final m in pattern.allMatches(source)) {
          final line = '\n'.allMatches(source.substring(0, m.start)).length + 1;
          final text = source.split('\n')[line - 1].trim();
          if (text.startsWith('//')) continue;
          violations.add('$path:$line  $text');
        }
      }
      expect(
        violations,
        isEmpty,
        reason: '动效时长统一走 AppMotion（shared/ui/motion.dart），不要写死毫秒字面量。',
      );
    });
  });

  group('列表控件配方', () {
    test('不得使用 SwitchListTile / CheckboxListTile（改 SettingsItem 配方）', () {
      final violations = scan(
        RegExp(r'\b(SwitchListTile|CheckboxListTile)\s*\('),
      );
      expect(violations, isEmpty);
    });

    test('不得使用 ChoiceChip / FilterChip（筛选统一纯文字横排）', () {
      final violations = scan(RegExp(r'\b(ChoiceChip|FilterChip)\s*\('));
      expect(violations, isEmpty);
    });
  });

  group('弹层与视觉约束', () {
    test('弹层内不得写死高度 ≥ 300 的 SizedBox', () {
      final violations = <String>[];
      for (final file in dartFiles) {
        final path = relPath(file);
        if (path == 'shared/widgets/adaptive_dialog.dart') continue;
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final m = RegExp(r'SizedBox\(\s*height:\s*(\d+(?:\.\d+)?)')
              .firstMatch(lines[i]);
          if (m == null) continue;
          final value = double.parse(m.group(1)!);
          if (value >= 300) {
            violations.add('$path:${i + 1}  ${lines[i].trim()}');
          }
        }
      }
      // 仅允许非弹层的页面级布局（当前为空）。
      expect(violations, isEmpty, reason: '弹层内容高度由约束驱动，不要写死像素高度。');
    });

    test('背景模糊只允许在共享 BlurredBackdrop 内使用', () {
      final violations = scan(
        RegExp(r'\b(ImageFiltered|BackdropFilter)\s*\('),
        allowed: {
          'features/playback/presentation/player_widgets.dart',
          'shared/widgets/',
        },
      );
      expect(violations, isEmpty);
    });
  });

  group('旧分级清理', () {
    test('阶段 2 后新代码不得引用 WindowClass / window_class.dart', () {
      final violations = scan(
        RegExp(r'\bWindowClass\b|window_class\.dart'),
        allowed: {
          // 迁移期桥接文件自身保留，供旧测试与外部引用平滑过渡。
          'shared/layout/window_class.dart',
          'shared/responsive/app_responsive.dart',
        },
      );
      expect(
        violations,
        isEmpty,
        reason: '交互按 context.tier，布局按 context.band，不再使用 WindowClass。',
      );
    });
  });

  group('桌面悬停与指针', () {
    test('所有 InkWell 必须显式设置 AppInteraction.clickCursor', () {
      final violations = <String>[];
      for (final file in dartFiles) {
        final path = relPath(file);
        final source = file.readAsStringSync();
        for (final m in RegExp(r'InkWell\(').allMatches(source)) {
          final start = m.end;
          var depth = 0;
          var end = start;
          for (var i = start; i < source.length; i++) {
            if (source[i] == '(') depth++;
            if (source[i] == ')') {
              depth--;
              if (depth == 0) {
                end = i;
                break;
              }
            }
          }
          final chunk = source.substring(start, end);
          if (chunk.contains('mouseCursor')) continue;
          final line = '\n'.allMatches(source.substring(0, m.start)).length + 1;
          violations.add(
            '$path:$line  InkWell 缺少 mouseCursor: AppInteraction.clickCursor',
          );
        }
      }
      expect(violations, isEmpty, reason: '桌面端可点击元素统一显示手型指针（Flutter 默认是箭头）。');
    });
  });

  group('无障碍', () {
    test('IconButton 必须提供 tooltip（player_popovers 为登记特例）', () {
      final violations = <String>[];
      for (final file in dartFiles) {
        final path = relPath(file);
        final source = file.readAsStringSync();
        for (final m in RegExp(r'IconButton\(').allMatches(source)) {
          final start = m.end - 1;
          var depth = 0;
          var end = start;
          for (var i = start; i < source.length; i++) {
            if (source[i] == '(') depth++;
            if (source[i] == ')') {
              depth--;
              if (depth == 0) {
                end = i;
                break;
              }
            }
          }
          final chunk = source.substring(start, end + 1);
          if (chunk.contains('tooltip')) continue;
          // 面板挂在 CompositedTransformFollower 上时 Tooltip 不可用，
          // 已用 Icon.semanticLabel 替代（规范登记特例）。
          if (path == 'features/playback/presentation/player_popovers.dart') {
            continue;
          }
          final line = '\n'.allMatches(source.substring(0, start)).length + 1;
          violations.add('$path:$line  IconButton 缺少 tooltip');
        }
      }
      expect(violations, isEmpty);
    });
  });
}
