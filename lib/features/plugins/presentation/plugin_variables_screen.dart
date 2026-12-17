import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import 'plugin_providers.dart';

/// 插件变量设置页。
///
/// 单独成页而不是弹层：变量个数由插件声明决定，可能远超三个。弹层配上
/// 键盘后可用高度不够，输入框会被挤到屏幕外（见 docs/pitfalls.md 第 1 条）。
class PluginVariablesScreen extends ConsumerStatefulWidget {
  const PluginVariablesScreen({super.key, required this.pluginId});

  final String pluginId;

  @override
  ConsumerState<PluginVariablesScreen> createState() =>
      _PluginVariablesScreenState();
}

class _PluginVariablesScreenState extends ConsumerState<PluginVariablesScreen> {
  /// 变量定义来自插件自身声明，宿主不预设任何字段名。
  List<Map<String, dynamic>> _defs = const [];
  final Map<String, TextEditingController> _controllers = {};
  bool _loaded = false;
  bool _saving = false;

  @override
  void dispose() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loaded) return;
    _loaded = true;
    _loadFromPlugins();
  }

  Future<void> _loadFromPlugins() async {
    final repo = await ref.read(pluginRepositoryProvider.future);
    if (!mounted) return;
    final plugin = repo.plugins
        .where((p) => p.id == widget.pluginId)
        .firstOrNull;
    if (plugin == null) return;
    final defs = plugin.userVariableDefs
        .where((d) => '${d['key'] ?? ''}'.trim().isNotEmpty)
        .toList();
    // 先建好控制器再一次性 setState，避免在 build 阶段多次触发重建。
    final controllers = {
      for (final d in defs)
        '${d['key']}': TextEditingController(
          text: plugin.userVariables['${d['key']}'] ?? '',
        ),
    };
    setState(() {
      _defs = defs;
      _controllers
        ..clear()
        ..addAll(controllers);
    });
  }

  Future<void> _save() async {
    final values = {for (final e in _controllers.entries) e.key: e.value.text};
    setState(() => _saving = true);
    try {
      final repo = await ref.read(pluginRepositoryProvider.future);
      await repo.setUserVariables(widget.pluginId, values);
      // 变量影响插件初始化（如默认音源），重载后才会生效。
      ref.invalidate(pluginRuntimeProvider(widget.pluginId));
      if (!mounted) return;
      TopToast.success('已保存');
      Navigator.of(context).pop();
    } catch (e) {
      if (mounted) TopToast.error('保存失败：$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _clearAll() {
    for (final c in _controllers.values) {
      c.clear();
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('插件变量'),
        actions: [
          TextButton(
            onPressed: _defs.isEmpty || _saving ? null : _clearAll,
            child: const Text('全部清空'),
          ),
          Padding(
            padding: const EdgeInsets.only(right: AppSpacing.sm),
            child: FilledButton(
              onPressed: _defs.isEmpty || _saving ? null : _save,
              child: _saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('保存'),
            ),
          ),
        ],
      ),
      body: _defs.isEmpty
          ? const EmptyState(
              icon: Icons.tune_rounded,
              title: '该插件没有自定义变量',
              message: '插件未声明 userVariables，无需配置。',
            )
          : ContentFrame(
              child: ListView(
                // 二级页面：底部要避开迷你播放胶囊。
                padding: EdgeInsets.fromLTRB(
                  AppSpacing.page,
                  AppSpacing.md,
                  AppSpacing.page,
                  pageBottomPadding(context, ref),
                ),
                children: [
                  Text(
                    '由插件声明的自定义变量，留空表示使用插件默认值。',
                    style: TextStyle(
                      fontSize: AppText.rowSubtitle,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  for (final d in _defs) ...[
                    const SizedBox(height: AppSpacing.lg),
                    TextField(
                      controller: _controllers['${d['key']}'],
                      decoration: InputDecoration(
                        labelText:
                            '${(d['name'] as String?)?.isNotEmpty == true ? d['name'] : d['key']}',
                        helperText: (d['hint'] as String?)?.isNotEmpty == true
                            ? '${d['hint']}'
                            : null,
                        hintText: '${d['key']}',
                      ),
                    ),
                  ],
                ],
              ),
            ),
    );
  }
}
