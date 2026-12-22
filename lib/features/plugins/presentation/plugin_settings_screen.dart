import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import 'plugin_providers.dart';

/// 插件设置表单页。
///
/// 单独成页而不是弹层：字段个数由插件的 `settingsSchema` 决定，可能远超
/// 三个。弹层配上键盘后可用高度不够，输入框会被挤到屏幕外
/// （见 docs/pitfalls.md 第 1 条与 AGENTS.md 规则 5）。
class PluginSettingsScreen extends ConsumerStatefulWidget {
  const PluginSettingsScreen({super.key, required this.pluginId});

  final String pluginId;

  @override
  ConsumerState<PluginSettingsScreen> createState() =>
      _PluginSettingsScreenState();
}

class _PluginSettingsScreenState extends ConsumerState<PluginSettingsScreen> {
  List<Map<String, dynamic>> _schema = const [];
  final Map<String, TextEditingController> _controllers = {};
  final Map<String, bool> _bools = {};
  final Map<String, String> _selects = {};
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

    final schema = plugin.settingsSchema;
    final controllers = <String, TextEditingController>{};
    final bools = <String, bool>{};
    final selects = <String, String>{};
    for (final item in schema) {
      final key = '${item['key'] ?? ''}';
      if (key.isEmpty) continue;
      final value = plugin.settings[key] ?? item['default'];
      switch (item['type']) {
        case 'boolean':
          bools[key] = value == true;
          break;
        case 'select':
          final options = (item['options'] as List?)?.map((e) => '$e').toList();
          selects[key] = value is String && (options?.contains(value) ?? false)
              ? value
              : (options?.isNotEmpty == true ? options!.first : '');
          break;
        default:
          controllers[key] = TextEditingController(
            text: value == null ? '' : '$value',
          );
      }
    }
    setState(() {
      _schema = schema;
      _controllers
        ..clear()
        ..addAll(controllers);
      _bools
        ..clear()
        ..addAll(bools);
      _selects
        ..clear()
        ..addAll(selects);
    });
  }

  Map<String, dynamic> _collect() {
    final values = <String, dynamic>{};
    for (final item in _schema) {
      final key = '${item['key'] ?? ''}';
      if (key.isEmpty) continue;
      switch (item['type']) {
        case 'boolean':
          values[key] = _bools[key] ?? false;
          break;
        case 'select':
          values[key] = _selects[key] ?? '';
          break;
        default:
          values[key] = _controllers[key]?.text ?? '';
      }
    }
    return values;
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      final repo = await ref.read(pluginRepositoryProvider.future);
      await repo.setSettings(widget.pluginId, _collect());
      // 设置影响插件初始化，重载运行时后才会生效。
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

  Widget _buildField(Map<String, dynamic> item) {
    final key = '${item['key']}';
    final label = '${item['label'] ?? key}';
    final description = item['description'];
    final helper = (description is String && description.isNotEmpty)
        ? description
        : null;
    final required = item['required'] == true;

    switch (item['type']) {
      case 'boolean':
        final value = _bools[key] ?? false;
        return SettingsItem(
          icon: value ? Icons.toggle_on_rounded : Icons.toggle_off_rounded,
          title: label,
          subtitle: helper,
          showChevron: false,
          trailing: Switch(
            value: value,
            onChanged: (v) => setState(() => _bools[key] = v),
          ),
          onTap: () => setState(() => _bools[key] = !value),
        );
      case 'select':
        final options =
            (item['options'] as List?)?.map((e) => '$e').toList() ??
            const <String>[];
        final current = _selects[key];
        return DropdownButtonFormField<String>(
          initialValue: options.contains(current) ? current : null,
          decoration: InputDecoration(labelText: label, helperText: helper),
          items: [
            for (final o in options) DropdownMenuItem(value: o, child: Text(o)),
          ],
          onChanged: (v) => setState(() => _selects[key] = v ?? ''),
        );
      default:
        final isSecret = item['type'] == 'secret';
        return TextField(
          controller: _controllers[key],
          obscureText: isSecret,
          keyboardType: item['type'] == 'number'
              ? const TextInputType.numberWithOptions(decimal: true)
              : TextInputType.text,
          decoration: InputDecoration(
            labelText: required ? '$label *' : label,
            helperText: helper,
            hintText: required ? '必填' : null,
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('插件设置'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: AppSpacing.sm),
            child: FilledButton(
              onPressed: _schema.isEmpty || _saving ? null : _save,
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
      body: _schema.isEmpty
          ? const EmptyState(
              icon: Icons.settings_suggest_rounded,
              title: '该插件没有可配置项',
              message: '插件未声明 settingsSchema，无需配置。',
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
                  for (final item in _schema)
                    if ('${item['key'] ?? ''}'.isNotEmpty) ...[
                      _buildField(item),
                      const SizedBox(height: AppSpacing.md),
                    ],
                ],
              ),
            ),
    );
  }
}
