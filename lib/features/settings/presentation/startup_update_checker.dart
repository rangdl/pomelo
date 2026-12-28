import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/app_keys.dart';
import '../../../shared/platform/platform_capabilities.dart';
import '../../../shared/settings/auto_check_update.dart';
import '../../../shared/widgets/top_toast.dart';
import '../application/app_update_controller.dart';
import '../domain/app_release.dart';
import 'app_update_dialog.dart';

/// 启动时自动检查更新（开关默认关闭）。
///
/// 挂在应用装配层（MaterialApp.builder 内）：首帧后检查一次，发现新版本时
/// 只弹一条可点击的提示，不打断用户；点「查看」再打开更新弹层。
class StartupUpdateChecker extends ConsumerStatefulWidget {
  const StartupUpdateChecker({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<StartupUpdateChecker> createState() =>
      _StartupUpdateCheckerState();
}

class _StartupUpdateCheckerState extends ConsumerState<StartupUpdateChecker> {
  bool _ran = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybeCheck());
  }

  Future<void> _maybeCheck() async {
    if (_ran || !mounted) return;
    _ran = true;
    if (!ref.read(autoCheckUpdateProvider)) return;
    final state = await ref.read(appUpdateControllerProvider.notifier).check();
    if (!mounted) return;
    final release = state.release;
    if (state.status != UpdateCheckStatus.available || release == null) return;
    final installed = state.installedVersion ?? '';
    TopToast.info(
      '发现新版本 ${release.version}',
      onTap: () => _showDialog(release, installed),
    );
  }

  void _showDialog(AppRelease release, String installed) {
    // 提示点击时应用可能已经销毁（如正在退出）：没有 Navigator 就跳过。
    final context = globalNavigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    unawaited(
      showAppUpdateDialog(
        context,
        release: release,
        installedVersion: installed,
        platform: updatePlatformOf(ref.read(platformCapabilitiesProvider)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
