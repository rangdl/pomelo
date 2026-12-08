import 'package:flutter/material.dart';

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/layout/window_class.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../data/plugin_repository.dart';
import '../domain/fallback_chain.dart';
import '../domain/plugin_record.dart';
import '../domain/source_keys.dart';
import 'plugin_login_dialog.dart';
import 'plugin_checker.dart';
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

  /// 「音源标识」弹层的输入框控制器。
  ///
  /// 由页面 State 持有并统一释放：弹层关闭动画期间 TextField 仍会重建，
  /// 在 showAppModal 返回后立刻 dispose 会抛
  /// "A TextEditingController was used after being disposed"。
  final _sourceKeysController = TextEditingController();

  @override
  void dispose() {
    _sourceKeysController.dispose();
    super.dispose();
  }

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
    final controller = _sourceKeysController..text = effective.join(', ');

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

  /// 编辑插件变量：输入框个数由插件声明决定，用子页面承载。
  void _editUserVariables(PluginRecord plugin) {
    context.push('/plugin-variables', extra: plugin.id);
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

  /// 编辑插件设置：字段个数由插件的 settingsSchema 决定，用子页面承载。
  ///
  /// 曾用 showAppModal 内嵌表单，字段一多移动端就会被键盘挤出屏幕
  /// （见 docs/pitfalls.md 第 1 条）。
  void _editSettings(PluginRecord plugin) {
    if (plugin.settingsSchema.isEmpty) return;
    context.push('/plugin-settings', extra: plugin.id);
  }

  /// 登录：宿主按插件声明的 login.methods 渲染统一登录弹窗。
  Future<void> _login(PluginRecord plugin) async {
    // 先确认运行时可用（失败直接提示，不进弹窗）。
    await ref.read(pluginRuntimeProvider(plugin.id).future);
    if (!mounted) return;
    // 例外说明：登录弹层不是「≤3 个输入框的简单表单」，而是带扫码轮询与
    // 多步骤状态的专用对话框（内部以 provider 自持运行时）。它的布局不随
    // 输入框数量变化，套 showAppModal 反而会破坏内部对 context 的假设，
    // 故这里保留 showDialog，并显式加宽以适配桌面。
    final outcome = await showDialog<LoginOutcome>(
      context: context,
      barrierDismissible: false,
      // 把 pluginId 而不是 runtime 实例传进去：弹窗内部用 ref.watch
      // 订阅 provider 自行取实例。
      //
      // 之前是 `ref.read(...future)` 取出 runtime 后按值传入，扫码轮询要持续
      // 几十秒，期间只要 provider 被 invalidate（例如别的操作触发了插件列表
      // 刷新），这个实例就被 dispose，后续 loginPoll 抛「插件运行时已关闭」。
      // 由弹窗自己订阅后，provider 有活跃监听者，不会再被顺手回收。
      builder: (ctx) => LoginDialog(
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
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已退出登录')));
      return;
    }

    final result = outcome.result;
    if (result == null) return;
    final credentials =
        (result['credentials'] as Map?)?.cast<String, dynamic>() ?? {};
    final profile = (result['profile'] as Map?)?.cast<String, dynamic>();
    await _run(
      (repo) =>
          repo.setAuth(plugin.id, credentials: credentials, profile: profile),
    );
    ref.invalidate(pluginRuntimeProvider(plugin.id));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('登录成功')));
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
      appBar: AppBar(title: Text(plugin.displayName)),
      body: CenteredMaxWidth(
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            pageBottomPadding(context, ref),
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
                if (plugin.isPm && plugin.capabilities.isNotEmpty)
                  SettingsItem(
                    icon: Icons.auto_awesome_rounded,
                    title: '能力',
                    subtitle: plugin.capabilities
                        .map(capabilityLabel)
                        .join(' · '),
                    showChevron: false,
                  ),
                if (plugin.isPm && plugin.permissions.isNotEmpty)
                  SettingsItem(
                    icon: Icons.shield_outlined,
                    title: '权限',
                    subtitle: plugin.permissions
                        .map(permissionLabel)
                        .join(' · '),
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
                    onTap: _busy ? null : () => _openUrl(plugin.changelogUrl!),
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
