import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../application/dlna_discovery_controller.dart';
import '../domain/dlna_device.dart';

/// 投送选择结果：用户选中的渲染器，或 null（取消）。
Future<DlnaDevice?> showDlnaDevicePicker(BuildContext context) {
  return showAppModal<DlnaDevice>(
    context: context,
    title: '投送到设备',
    body: (ctx) => const DlnaDeviceSheet(),
  );
}

/// DLNA 设备选择面板内容（由 [showDlnaDevicePicker] 包在 `showAppModal` 里）。
///
/// 进入时自动扫描一次并监听 SSDP NOTIFY；点击可用设备即通过弹层自己的
/// context 返回所选 [DlnaDevice]。
class DlnaDeviceSheet extends ConsumerStatefulWidget {
  const DlnaDeviceSheet({super.key});

  @override
  ConsumerState<DlnaDeviceSheet> createState() => _DlnaDeviceSheetState();
}

class _DlnaDeviceSheetState extends ConsumerState<DlnaDeviceSheet> {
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
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 460),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.sm),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    state.scanning ? '正在搜索局域网内的播放设备…' : '选择要投送的设备',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                TextButton.icon(
                  onPressed: state.scanning
                      ? null
                      : () => ref.read(dlnaDiscoveryProvider.notifier).scan(),
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('刷新'),
                ),
              ],
            ),
          ),
          Flexible(child: _buildBody(state)),
        ],
      ),
    );
  }

  Widget _buildBody(DlnaDiscoveryState state) {
    if (state.devices.isEmpty) {
      if (state.scanning) {
        return const Padding(
          padding: EdgeInsets.symmetric(vertical: AppSpacing.xxl),
          child: Center(child: CircularProgressIndicator()),
        );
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
    return ListView(
      shrinkWrap: true,
      padding: EdgeInsets.zero,
      children: [
        if (state.error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.sm),
            child: Text(
              state.error!,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          ),
        GroupCard(
          children: [
            for (final device in state.devices)
              SettingsItem(
                icon: Icons.speaker_rounded,
                title: device.friendlyName.isEmpty
                    ? device.udn
                    : device.friendlyName,
                subtitle: [
                  if (device.manufacturer?.trim().isNotEmpty == true)
                    device.manufacturer!.trim(),
                  if (device.modelName?.trim().isNotEmpty == true)
                    device.modelName!.trim(),
                  if (!device.available) '离线',
                ].join(' · '),
                onTap: device.available
                    ? () => Navigator.of(context).pop(device)
                    : null,
              ),
          ],
        ),
      ],
    );
  }
}
