import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/presentation/plugin_login_dialog.dart';

/// 插件登录动态多字段（>3）改为独立子页面后的回归：
/// 字段能渲染、回填初始值、点「确定」把结果返回给调用方。
void main() {
  testWidgets('动态多字段子页面渲染并返回填写结果', (tester) async {
    final fields = <Map<String, dynamic>>[
      for (var i = 0; i < 4; i++)
        {'key': 'f$i', 'label': '字段$i', 'type': 'string'},
    ];
    Map<String, String>? result;

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () async {
                  result = await Navigator.of(context)
                      .push<Map<String, String>>(
                        MaterialPageRoute(
                          builder: (_) => PluginLoginFieldsPage(
                            fields: fields,
                            initialValues: const {'f0': '初值'},
                          ),
                        ),
                      );
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.text('字段0'), findsOneWidget);
    expect(find.text('字段3'), findsOneWidget);
    expect(find.text('初值'), findsOneWidget);

    await tester.enterText(find.byType(TextField).at(1), 'hello');
    await tester.tap(find.text('确定').first);
    await tester.pumpAndSettle();

    expect(result, isNotNull);
    expect(result!['f0'], '初值');
    expect(result!['f1'], 'hello');
  });
}
