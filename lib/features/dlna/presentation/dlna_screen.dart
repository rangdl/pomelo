import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../playback/presentation/playback_providers.dart';
import '../application/dlna_cast_controller.dart';
import '../application/dlna_discovery_controller.dart';
import '../domain/dlna_device.dart';

/// DLNA 设备发现页面：扫描并列出局域网内的 MediaRenderer。
///
/// 二级页面，从「设置 → 播放与投送 → DLNA 设备」进入。进入即扫描一次并
/// 开始监听 SSDP NOTIFY，离开页面后 provider 自动释放、停止监听。
class DlnaScreen extends ConsumerStatefulWidget {
  const DlnaScreen({super.key});

  @override
  ConsumerState<DlnaScreen> createState() => _DlnaScreenState();
}

class _DlnaScreenState extends ConsumerState<DlnaScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final notifier = ref.read(dlnaDiscoveryProvider.notifier);
      notifier.scan();
      notifier.startListening();
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(dlnaDiscoveryProvider);
    final bottomInset = pageBottomPadding(context, ref);
    return Scaffold(
      appBar: AppBar(
        title: const Text('DLNA 设备'),
        actions: [
          IconButton(
            tooltip: '重新扫描',
            onPressed: state.scanning
                ? null
                : () => ref.read(dlnaDiscoveryProvider.notifier).scan(),
            icon: state.scanning
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: _buildBody(state, bottomInset),
    );
  }

  Widget _buildBody(DlnaDiscoveryState state, double bottomInset) {
    if (state.devices.isEmpty) {
      if (state.scanning) {
        return const Center(child: CircularProgressIndicator());
      }
      return EmptyState(
        icon: Icons.cast_rounded,
        title: '没有发现 DLNA 设备',
        message: state.error ?? '请确认设备与音箱、电视连接在同一个局域网。',
        actions: [
          FilledButton.tonalIcon(
            onPressed: () => ref.read(dlnaDiscoveryProvider.notifier).scan(),
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重新扫描'),
          ),
        ],
      );
    }
    return ContentFrame(
      child: ListView(
        padding: EdgeInsets.fromLTRB(
          AppSpacing.page,
          AppSpacing.sm,
          AppSpacing.page,
          bottomInset,
        ),
        children: [
          if (state.error != null)
            Padding(
              padding: const EdgeInsets.only(
                left: AppSpacing.xs,
                right: AppSpacing.xs,
                bottom: AppSpacing.sm,
              ),
              child: Text(
                state.error!,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: Theme.of(context).colorScheme.error),
              ),
            ),
          const SectionHeader('已发现的设备'),
          GroupCard(
            children: [
              for (final device in state.devices)
                SettingsItem(
                  icon: Icons.speaker_rounded,
                  title: device.friendlyName.isEmpty
                      ? device.udn
                      : device.friendlyName,
                  subtitle: _subtitleOf(device),
                  showChevron: device.available,
                  onTap: device.available
                      ? () async {
                          final item = ref.read(nowPlayingProvider);
                          if (item == null) {
                            TopToast.info('当前没有可投送的曲目');
                            return;
                          }
                          final ok = await ref
                              .read(dlnaCastProvider.notifier)
                              .cast(item, device);
                          if (ok && context.mounted) {
                            TopToast.success('已投送到 ${device.friendlyName}');
                          }
                        }
                      : null,
                ),
            ],
          ),
        ],
      ),
    );
  }

  static String _subtitleOf(DlnaDevice device) {
    final parts = <String>[
      if (device.manufacturer?.trim().isNotEmpty == true)
        device.manufacturer!.trim(),
      if (device.modelName?.trim().isNotEmpty == true) device.modelName!.trim(),
      if (!device.available) '离线',
    ];
    return parts.join(' · ');
  }
}
