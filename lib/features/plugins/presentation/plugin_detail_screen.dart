import 'package:flutter/material.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/layout/window_class.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../data/plugin_repository.dart';
import '../domain/fallback_chain.dart';
import '../domain/plugin_record.dart';
import '../domain/source_keys.dart';
import '../runtime/pomelo_plugin_runtime.dart';
import 'plugin_providers.dart';

/// 插件设置页：类型、音源标识、兜底相关开关与熔断状态。
///
/// 能力清单已拆到独立子页（`/plugin-abilities`）。
class PluginDetailScreen extends ConsumerStatefulWidget {
  const PluginDetailScreen({super.key, required this.pluginId});

  final String pluginId;

  @override
  ConsumerState<PluginDetailScreen> createState() => _PluginDetailScreenState();
}

class _PluginDetailScreenState extends ConsumerState<PluginDetailScreen> {
  bool _busy = false;

  PluginRecord? _find(List<PluginRecord> list) =>
      list.where((p) => p.id == widget.pluginId).firstOrNull;

  String _profileLabel(PluginRecord plugin) {
    final profile = plugin.authProfile;
    if (profile == null) return '已登录';
    final nickname = '${profile['nickname'] ?? ''}'.trim();
    if (nickname.isNotEmpty) return nickname;
    final userId = '${profile['userId'] ?? ''}'.trim();
    if (userId.isNotEmpty) return '用户 $userId';
    return '已登录';
  }

  Future<void> _run(Future<void> Function(PluginRepository repo) action) async {
    setState(() => _busy = true);
    try {
      final repo = await ref.read(pluginRepositoryProvider.future);
      await action(repo);
      ref.invalidate(pluginListProvider);
    } catch (e) {
      if (mounted) TopToast.error('操作失败: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 编辑用户手动指定的音源标识。
  ///
  /// 宿主不预设任何平台列表：标识由用户按插件实际情况自行输入，
  /// 逗号或空格分隔多个。
  Future<void> _editSourceKeys(PluginRecord plugin) async {
    final effective = effectiveSourceKeys(plugin);
    final controller = TextEditingController(text: effective.join(', '));

    final confirmed = await showAppModal<bool>(
      context: context,
      title: '音源标识',
      body: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '决定该插件参与哪条兜底链。留空表示使用插件自己声明的标识。',
            style: TextStyle(
              fontSize: AppText.rowSubtitle,
              color: Theme.of(ctx).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: '音源标识',
              hintText: '多个用逗号或空格分隔',
            ),
          ),
        ],
      ),
      actions: (ctx) => [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () {
            // 清空手动指定 = 恢复插件自报值。
            controller.clear();
            Navigator.pop(ctx, true);
          },
          child: const Text('恢复默认'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('保存'),
        ),
      ],
    );
    final raw = controller.text;
    controller.dispose();
    if (confirmed != true) return;
    await _run((repo) async {
      final keys =
          raw
              .split(RegExp(r'[,，\s]+'))
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty)
              .toSet()
              .toList()
            ..sort();
      await repo.setUserSourceKeys(plugin.id, keys.isEmpty ? null : keys);
    });
  }

  /// 编辑插件变量（注入到 `env.userVariables`）。
  ///
  /// 变量定义来自插件自身声明（`userVariables: [{key, name, hint}]`），
  /// 宿主不预设任何字段名。
  Future<void> _editUserVariables(PluginRecord plugin) async {
    final defs = plugin.userVariableDefs
        .where((d) => '${d['key'] ?? ''}'.trim().isNotEmpty)
        .toList();
    if (defs.isEmpty) return;
    final controllers = {
      for (final d in defs)
        '${d['key']}': TextEditingController(
          text: plugin.userVariables['${d['key']}'] ?? '',
        ),
    };

    final confirmed = await showAppModal<bool>(
      context: context,
      title: '插件变量',
      body: (ctx) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '由插件声明的自定义变量，留空表示使用插件默认值。',
              style: TextStyle(
                fontSize: AppText.rowSubtitle,
                color: Theme.of(ctx).colorScheme.onSurfaceVariant,
              ),
            ),
            for (final d in defs) ...[
              const SizedBox(height: AppSpacing.md),
              TextField(
                controller: controllers['${d['key']}'],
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
      actions: (ctx) => [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () {
            for (final c in controllers.values) {
              c.clear();
            }
            Navigator.pop(ctx, true);
          },
          child: const Text('全部清空'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('保存'),
        ),
      ],
    );
    final values = {
      for (final entry in controllers.entries) entry.key: entry.value.text,
    };
    for (final c in controllers.values) {
      c.dispose();
    }
    if (confirmed != true) return;
    await _run((repo) => repo.setUserVariables(plugin.id, values));
    // 变量影响插件初始化（如默认音源），重载后才会生效。
    ref.invalidate(pluginRuntimeProvider(plugin.id));
  }

  Future<void> _openUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      // 无法打开时静默，避免打断详情页。
    }
  }

  /// 按 PM 的 settings schema 渲染设置表单。
  Future<void> _editSettings(PluginRecord plugin) async {
    final schema = plugin.settingsSchema;
    if (schema.isEmpty) return;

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
          selects[key] =
              value is String && (options?.contains(value) ?? false)
              ? value
              : (options?.isNotEmpty == true ? options!.first : '');
          break;
        default:
          controllers[key] = TextEditingController(
            text: value == null ? '' : '$value',
          );
      }
    }

    final confirmed = await showAppModal<bool>(
      context: context,
      title: '插件设置',
      body: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final item in schema)
                if ('${item['key'] ?? ''}'.isNotEmpty) ...[
                  const SizedBox(height: AppSpacing.md),
                  _buildSettingField(
                    item,
                    controllers,
                    bools,
                    selects,
                    setModalState,
                  ),
                ],
            ],
          ),
        ),
      ),
      actions: (ctx) => [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('保存'),
        ),
      ],
    );

    final values = <String, dynamic>{};
    for (final item in schema) {
      final key = '${item['key'] ?? ''}';
      if (key.isEmpty) continue;
      switch (item['type']) {
        case 'boolean':
          values[key] = bools[key] ?? false;
          break;
        case 'select':
          values[key] = selects[key] ?? '';
          break;
        default:
          values[key] = controllers[key]?.text ?? '';
      }
    }
    for (final c in controllers.values) {
      c.dispose();
    }
    if (confirmed != true) return;
    await _run((repo) => repo.setSettings(plugin.id, values));
    ref.invalidate(pluginRuntimeProvider(plugin.id));
  }

  /// 登录：宿主按插件声明的 login.methods 渲染统一登录弹窗。
  Future<void> _login(PluginRecord plugin) async {
    // 先确认运行时可用（失败直接提示，不进弹窗）。
    await ref.read(pluginRuntimeProvider(plugin.id).future);
    if (!mounted) return;
    final outcome = await showDialog<_LoginOutcome>(
      context: context,
      barrierDismissible: false,
      // 把 pluginId 而不是 runtime 实例传进去：弹窗内部用 ref.watch
      // 订阅 provider 自行取实例。
      //
      // 之前是 `ref.read(...future)` 取出 runtime 后按值传入，扫码轮询要持续
      // 几十秒，期间只要 provider 被 invalidate（例如别的操作触发了插件列表
      // 刷新），这个实例就被 dispose，后续 loginPoll 抛「插件运行时已关闭」。
      // 由弹窗自己订阅后，provider 有活跃监听者，不会再被顺手回收。
      builder: (ctx) => _LoginDialog(
        pluginId: plugin.id,
        methods: plugin.loginMethods,
        loggedIn: plugin.isLoggedIn,
        profile: plugin.authProfile,
      ),
    );
    if (outcome == null || !mounted) return;

    if (outcome.logout) {
      await _run((repo) => repo.clearAuth(plugin.id));
      ref.invalidate(pluginRuntimeProvider(plugin.id));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已退出登录')),
      );
      return;
    }

    final result = outcome.result;
    if (result == null) return;
    final credentials =
        (result['credentials'] as Map?)?.cast<String, dynamic>() ?? {};
    final profile = (result['profile'] as Map?)?.cast<String, dynamic>();
    await _run(
      (repo) => repo.setAuth(
        plugin.id,
        credentials: credentials,
        profile: profile,
      ),
    );
    ref.invalidate(pluginRuntimeProvider(plugin.id));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('登录成功')),
    );
  }

  Widget _buildSettingField(
    Map<String, dynamic> item,
    Map<String, TextEditingController> controllers,
    Map<String, bool> bools,
    Map<String, String> selects,
    void Function(void Function()) setModalState,
  ) {
    final key = '${item['key']}';
    final label = '${item['label'] ?? key}';
    final description = item['description'];
    final helper = (description is String && description.isNotEmpty)
        ? description
        : null;
    final required = item['required'] == true;

    switch (item['type']) {
      case 'boolean':
        return SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(label),
          subtitle: helper == null ? null : Text(helper),
          value: bools[key] ?? false,
          onChanged: (v) => setModalState(() => bools[key] = v),
        );
      case 'select':
        final options =
            (item['options'] as List?)?.map((e) => '$e').toList() ??
            const <String>[];
        final current = selects[key];
        return DropdownButtonFormField<String>(
          initialValue: options.contains(current) ? current : null,
          decoration: InputDecoration(labelText: label, helperText: helper),
          items: [
            for (final o in options)
              DropdownMenuItem(value: o, child: Text(o)),
          ],
          onChanged: (v) => setModalState(() => selects[key] = v ?? ''),
        );
      default:
        final isSecret = item['type'] == 'secret';
        return TextField(
          controller: controllers[key],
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
    final list = ref.watch(pluginListProvider).value ?? const <PluginRecord>[];
    final plugin = _find(list);
    if (plugin == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('插件设置')),
        body: const EmptyState(
          icon: Icons.extension_off_rounded,
          title: '插件不存在',
          message: '它可能已被删除。',
        ),
      );
    }

    final breaker = ref.watch(circuitBreakerProvider);
    final effective = effectiveSourceKeys(plugin);

    return Scaffold(
      appBar: AppBar(title: Text(plugin.platform)),
      body: CenteredMaxWidth(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            AppSpacing.floatingPlayerInset,
          ),
          children: [
            const SectionHeader('概况'),
            GroupCard(
              children: [
                SettingsItem(
                  icon: Icons.badge_rounded,
                  title: '类型',
                  subtitle: plugin.displayOrigin.label,
                  showChevron: false,
                ),
                SettingsItem(
                  icon: Icons.info_outline_rounded,
                  title: '版本',
                  subtitle: plugin.version.isEmpty ? '未知' : plugin.version,
                  showChevron: false,
                ),
                // 顺序：先看插件自报什么，再看用户覆盖成什么——
                // 「声明 → 覆盖」符合阅读习惯，改动前把覆盖放在前面容易误读成默认值。
                // PM 插件用 sources[].name 展示（比 sourceKeys 的 key 更准确），
                // 所以此时不再重复显示「脚本自报音源」。
                if (plugin.isPm && plugin.sources.isNotEmpty)
                  SettingsItem(
                    icon: Icons.graphic_eq_rounded,
                    title: '插件声明的音源',
                    subtitle: plugin.sources
                        .map((s) => '${s.name}（${s.key}）')
                        .join('、'),
                    showChevron: false,
                  )
                else
                  SettingsItem(
                    icon: Icons.extension_rounded,
                    title: '脚本自报音源',
                    subtitle: plugin.sourceKeys.isEmpty
                        ? '无'
                        : plugin.sourceKeys.join(' · '),
                    showChevron: false,
                  ),
                SettingsItem(
                  icon: Icons.tag_rounded,
                  title: '音源标识',
                  subtitle: effective.isEmpty
                      ? '未识别'
                      : '${effective.map(sourceKeyLabel).join(' · ')}（覆盖上面）',
                  onTap: _busy ? null : () => _editSourceKeys(plugin),
                ),
                if (plugin.userVariableDefs.isNotEmpty)
                  SettingsItem(
                    icon: Icons.tune_rounded,
                    title: '插件变量',
                    subtitle: plugin.userVariables.isEmpty
                        ? '未设置（使用插件默认值）'
                        : '已设置 ${plugin.userVariables.length} 项',
                    onTap: _busy ? null : () => _editUserVariables(plugin),
                  ),
                if (plugin.isPm && plugin.settingsSchema.isNotEmpty)
                  SettingsItem(
                    icon: Icons.settings_suggest_rounded,
                    title: '插件设置',
                    subtitle: plugin.settings.isEmpty
                        ? '未设置（使用默认值）'
                        : '已设置 ${plugin.settings.length} 项',
                    onTap: _busy ? null : () => _editSettings(plugin),
                  ),
                if (plugin.loginMethods.isNotEmpty)
                  SettingsItem(
                    icon: plugin.isLoggedIn
                        ? Icons.account_circle_rounded
                        : Icons.login_rounded,
                    title: plugin.isLoggedIn ? '账号' : '登录',
                    subtitle: plugin.isLoggedIn
                        ? _profileLabel(plugin)
                        : '未登录 · ${plugin.loginMethods.length} 种方式',
                    onTap: _busy ? null : () => _login(plugin),
                  ),
                if (plugin.changelogUrl != null &&
                    plugin.changelogUrl!.isNotEmpty)
                  SettingsItem(
                    icon: Icons.article_rounded,
                    title: '查看更新日志',
                    subtitle: plugin.changelogUrl,
                    onTap: _busy
                        ? null
                        : () => _openUrl(plugin.changelogUrl!),
                  ),
                if (plugin.homepage != null && plugin.homepage!.isNotEmpty)
                  SettingsItem(
                    icon: Icons.public_rounded,
                    title: '项目主页',
                    subtitle: plugin.homepage,
                    onTap: _busy ? null : () => _openUrl(plugin.homepage!),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.xl),
            SectionHeader('能力与检查'),
            GroupCard(
              children: [
                SettingsItem(
                  icon: Icons.fact_check_rounded,
                  title: '查看能力清单',
                  subtitle: '按方法级列出该插件支持的能力，可运行检查',
                  onTap: () =>
                      context.push('/plugin-abilities', extra: plugin.id),
                ),
              ],
            ),
            if (plugin.canProvideMediaSource) ...[
              const SizedBox(height: AppSpacing.xl),
              const SectionHeader('取链与兜底'),
              GroupCard(
                children: [
                  _SwitchRow(
                    title: '允许作为兜底源',
                    subtitle: '其它插件失败时可调用本插件',
                    value: plugin.allowFallback,
                    onChanged: _busy
                        ? null
                        : (v) => _run(
                            (repo) => repo.setAllowFallback(plugin.id, v),
                          ),
                  ),
                  _SwitchRow(
                    title: '插件自行解析链接',
                    subtitle: '关闭后仅通过兜底链提供链接',
                    value: !plugin.disableResolve,
                    onChanged: _busy
                        ? null
                        : (v) => _run(
                            (repo) => repo.setDisableResolve(plugin.id, !v),
                          ),
                  ),
                  for (final key in effective)
                    _BreakerRow(
                      plugin: plugin,
                      sourceKey: key,
                      breaker: breaker,
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 某个插件+音源组合的熔断状态行。
class _BreakerRow extends StatelessWidget {
  const _BreakerRow({
    required this.plugin,
    required this.sourceKey,
    required this.breaker,
  });

  final PluginRecord plugin;
  final String sourceKey;
  final CircuitBreaker breaker;

  @override
  Widget build(BuildContext context) {
    final state = breaker.stateOf(BreakerKey(plugin.id, sourceKey));
    final now = DateTime.now();
    final open = state.isOpen(now);
    final scheme = Theme.of(context).colorScheme;

    final subtitle = open
        ? '熔断中 · 约 ${state.remaining(now).inMinutes + 1} 分钟后恢复'
        : (state.failures > 0 ? '连续失败 ${state.failures} 次' : '正常');

    return SettingsItem(
      icon: open ? Icons.flash_off_rounded : Icons.flash_on_rounded,
      title: '${sourceKeyLabel(sourceKey)} 取链状态',
      subtitle: subtitle,
      showChevron: false,
      trailing: open
          ? Icon(Icons.block_rounded, color: scheme.error)
          : (state.failures > 0
                ? Icon(Icons.warning_amber_rounded, color: scheme.tertiary)
                : null),
    );
  }
}

class _SwitchRow extends StatelessWidget {
  const _SwitchRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    return SettingsItem(
      icon: value ? Icons.toggle_on_rounded : Icons.toggle_off_rounded,
      title: title,
      subtitle: subtitle,
      showChevron: false,
      trailing: Switch(value: value, onChanged: onChanged),
      onTap: onChanged == null ? null : () => onChanged!(!value),
    );
  }
}

/// 登录弹窗的结果：要么登录成功带回 LoginResult，要么请求退出登录。
class _LoginOutcome {
  const _LoginOutcome.result(this.result) : logout = false;
  const _LoginOutcome.logout() : result = null, logout = true;

  final Map<String, dynamic>? result;
  final bool logout;
}

/// 通用登录弹窗：按插件声明的 login.methods 渲染二维码 / 表单 / 授权页，
/// 统一驱动 loginStart / loginAction / loginPoll 状态机。
class _LoginDialog extends ConsumerStatefulWidget {
  const _LoginDialog({
    required this.pluginId,
    required this.methods,
    required this.loggedIn,
    this.profile,
  });

  /// 由弹窗自己订阅 `pluginRuntimeProvider` 取运行时。
  final String pluginId;
  final List<Map<String, dynamic>> methods;
  final bool loggedIn;
  final Map<String, dynamic>? profile;

  @override
  ConsumerState<_LoginDialog> createState() => _LoginDialogState();
}

class _LoginDialogState extends ConsumerState<_LoginDialog> {
  Timer? _timer;
  Map<String, dynamic>? _method;
  List<Map<String, dynamic>> _fields = const [];
  List<Map<String, dynamic>> _actions = const [];
  final _controllers = <String, TextEditingController>{};
  String? _session;
  String? _image;
  String _message = '';
  bool _loading = false;
  bool _busy = false;

  /// 本次登录使用的运行时。
  ///
  /// 由本弹窗通过 `ref.watch` 订阅 provider 取得：订阅关系存在时 provider
  /// 不会被回收，扫码轮询可以安全地持续几十秒。早前是父页面 `ref.read`
  /// 取出实例传进来，provider 一旦被 invalidate，轮询就会打到已释放的实例。
  PomeloPluginRuntime? _runtime;

  @override
  void initState() {
    super.initState();
    // 订阅一次即可；build 里的 watch 保证 provider 存活。
    _runtime = ref.read(pluginRuntimeProvider(widget.pluginId)).value;
  }

  @override
  void dispose() {
    _timer?.cancel();
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  List<Map<String, dynamic>> _asList(dynamic value) => value is List
      ? value.whereType<Map>().map((e) => e.cast<String, dynamic>()).toList()
      : const [];

  Map<String, String> _inputs() {
    final out = <String, String>{};
    for (final f in _fields) {
      final key = '${f['key'] ?? ''}';
      if (key.isEmpty) continue;
      out[key] = _controllers[key]?.text.trim() ?? '';
    }
    return out;
  }

  void _setupFields(List<Map<String, dynamic>> fields) {
    _fields = fields;
    for (final f in fields) {
      final key = '${f['key'] ?? ''}';
      if (key.isEmpty) continue;
      _controllers.putIfAbsent(key, () => TextEditingController());
    }
  }

  void _selectMethod(Map<String, dynamic> method) {
    _timer?.cancel();
    _image = null;
    _session = null;
    _message = '';
    _method = method;
    _actions = _asList(method['actions']);
    _setupFields(_asList(method['fields']));
    if ('${method['type']}' == 'qr') {
      _start('${method['id']}');
    } else {
      setState(() {});
    }
  }

  Future<void> _start(String methodId) async {
    setState(() {
      _busy = true;
      _loading = true;
      _message = '正在发起登录...';
    });
    try {
      final runtime = _runtime;
      if (runtime == null) return;
      final raw = await runtime.invoke('loginStart', [
        {'method': methodId, 'inputs': _inputs()},
      ]);
      if (!mounted) return;
      _handle(raw as Map);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _loading = false;
        _message = '登录失败：$e';
      });
    }
  }

  Future<void> _submit() async {
    final method = _method;
    if (method == null) return;
    if (_session != null && _session!.isNotEmpty) {
      await _action('submit');
    } else {
      await _start('${method['id']}');
    }
  }

  Future<void> _action(String action) async {
    if (_method == null) return;
    setState(() {
      _busy = true;
      _loading = true;
    });
    try {
      final runtime = _runtime;
      if (runtime == null) return;
      final raw = await runtime.invoke('loginAction', [
        {'session': _session ?? '', 'action': action, 'inputs': _inputs()},
      ]);
      if (!mounted) return;
      _handle(raw as Map);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _loading = false;
        _message = '操作失败：$e';
      });
    }
  }

  void _handle(Map raw) {
    final map = raw.cast<String, dynamic>();
    final status = '${map['status'] ?? ''}';
    final method = _method;
    final interval = method?['pollIntervalMs'] is num
        ? (method!['pollIntervalMs'] as num).toInt()
        : 2000;

    switch (status) {
      case 'confirmed':
        _timer?.cancel();
        Navigator.pop(context, _LoginOutcome.result(map));
        return;
      case 'expired':
        _timer?.cancel();
        setState(() {
          _busy = false;
          _loading = false;
          _message = '${map['message'] ?? '已过期，请刷新后重试'}';
        });
        return;
      case 'error':
        _timer?.cancel();
        setState(() {
          _busy = false;
          _loading = false;
          _message = '${map['message'] ?? '登录失败'}';
        });
        return;
      case 'need_input':
      case 'need_action':
        final fields = _asList(map['fields']);
        if (fields.isNotEmpty) _setupFields(fields);
        final actions = _asList(map['actions']);
        if (actions.isNotEmpty) _actions = actions;
        setState(() {
          _busy = false;
          _loading = false;
          _message = '${map['message'] ?? ''}';
        });
        return;
      default:
        // waiting / scanned
        _session = '${map['session'] ?? _session ?? ''}';
        final image = '${map['image'] ?? ''}';
        if (image.isNotEmpty) _image = image;
        setState(() {
          _busy = false;
          _loading = false;
          _message = '${map['message'] ?? ''}';
        });
        _timer?.cancel();
        if (_session != null && _session!.isNotEmpty) {
          _timer = Timer.periodic(
            Duration(milliseconds: interval),
            (_) => _poll(),
          );
        }
    }
  }

  Future<void> _poll() async {
    final session = _session;
    if (session == null || session.isEmpty) return;
    try {
      final runtime = _runtime;
      if (runtime == null) return;
      final raw = await runtime.invoke('loginPoll', [
        {'session': session},
      ]);
      if (!mounted) return;
      _handle(raw as Map);
    } catch (_) {
      // 单次轮询失败忽略，下一轮继续。
    }
  }

  Future<void> _openUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      // 无法打开时静默。
    }
  }

  Widget _fieldWidget(Map<String, dynamic> field) {
    final key = '${field['key'] ?? ''}';
    final type = '${field['type'] ?? 'string'}';
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: TextField(
        controller: _controllers[key],
        obscureText: type == 'secret',
        keyboardType: type == 'number'
            ? TextInputType.number
            : (type == 'tel' ? TextInputType.phone : TextInputType.text),
        decoration: InputDecoration(
          labelText: '${field['label'] ?? key}',
          hintText: field['placeholder'] == null
              ? null
              : '${field['placeholder']}',
        ),
      ),
    );
  }

  Widget _body() {
    if (widget.loggedIn && _method == null) {
      final nickname = '${widget.profile?['nickname'] ?? ''}'.trim();
      final userId = '${widget.profile?['userId'] ?? ''}'.trim();
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.account_circle_rounded, size: 64),
          const SizedBox(height: 12),
          Text(
            nickname.isNotEmpty ? nickname : '已登录',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          if (userId.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text('用户 $userId', style: Theme.of(context).textTheme.bodySmall),
          ],
        ],
      );
    }

    final method = _method;
    if (method == null) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final m in widget.methods)
            ListTile(
              leading: Icon(
                m['type'] == 'qr'
                    ? Icons.qr_code_2_rounded
                    : (m['type'] == 'oauth'
                          ? Icons.open_in_browser_rounded
                          : Icons.password_rounded),
              ),
              title: Text('${m['label'] ?? m['id']}'),
              subtitle: '${m['description'] ?? ''}'.isEmpty
                  ? null
                  : Text('${m['description']}'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: _busy ? null : () => _selectMethod(m),
            ),
        ],
      );
    }

    final isQr = '${method['type']}' == 'qr';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.methods.length > 1)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: _busy
                  ? null
                  : () {
                      _timer?.cancel();
                      setState(() {
                        _method = null;
                        _image = null;
                        _session = null;
                        _message = '';
                      });
                    },
              child: const Text('‹ 其它方式'),
            ),
          ),
        if (isQr) ...[
          if (_loading)
            const SizedBox(
              width: 220,
              height: 220,
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_image != null && _image!.isNotEmpty)
            Center(child: _QrImage(dataUrl: _image!))
          else
            const SizedBox(
              width: 220,
              height: 220,
              child: Center(child: Icon(Icons.qr_code_2_rounded, size: 64)),
            ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: _busy ? null : () => _start('${method['id']}'),
            child: const Text('刷新二维码'),
          ),
        ] else ...[
          if ('${method['type']}' == 'oauth' &&
              '${method['authorizeUrl'] ?? ''}'.isNotEmpty)
            TextButton(
              onPressed: () => _openUrl('${method['authorizeUrl']}'),
              child: const Text('打开授权页'),
            ),
          for (final f in _fields) _fieldWidget(f),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              for (final a in _actions)
                TextButton(
                  onPressed: _busy ? null : () => _action('${a['id']}'),
                  child: Text('${a['label'] ?? a['id']}'),
                ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _busy ? null : _submit,
                child: _busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('登录'),
              ),
            ],
          ),
        ],
        if (_message.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(_message, textAlign: TextAlign.center),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    // 必须 watch：订阅关系存在期间 provider 不会被回收，
    // 扫码轮询（默认 2s 一次，可能持续几十秒）才能一直打到同一个运行时实例。
    _runtime = ref.watch(pluginRuntimeProvider(widget.pluginId)).value;
    final showAccount = widget.loggedIn && _method == null;
    return AlertDialog(
      title: Text(showAccount ? '账号' : '登录'),
      content: SingleChildScrollView(child: _body()),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        if (showAccount)
          TextButton(
            onPressed: () =>
                Navigator.pop(context, const _LoginOutcome.logout()),
            child: const Text('退出登录'),
          ),
      ],
    );
  }
}

class _QrImage extends StatelessWidget {
  const _QrImage({required this.dataUrl});

  final String dataUrl;

  @override
  Widget build(BuildContext context) {
    final index = dataUrl.indexOf(',');
    final encoded = index >= 0 ? dataUrl.substring(index + 1) : dataUrl;
    try {
      final bytes = base64Decode(encoded);
      return Image.memory(
        Uint8List.fromList(bytes),
        width: 220,
        height: 220,
        fit: BoxFit.contain,
        gaplessPlayback: true,
      );
    } catch (_) {
      return const SizedBox(
        width: 220,
        height: 220,
        child: Center(child: Text('二维码解析失败')),
      );
    }
  }
}
