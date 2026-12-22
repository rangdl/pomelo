import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/platform/platform_capabilities.dart';
import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';

/// 开源许可页。
///
/// 没有直接用 Flutter 的 `showLicensePage`，原因有两条：
/// 1. 它会 push 一个**全屏路由**，盖住壳层的播放胶囊，但内容本身又按
///    全屏高度排版，底部最后一项会被胶囊压住；
/// 2. 它自带 AppBar，叠在二级页的 `ShellDetailScaffold` 之上会出现两层标题栏。
///
/// 这里自己读 `LicenseRegistry`，标题栏与底部留白都跟其它二级页一致。
class LicenseScreen extends ConsumerStatefulWidget {
  const LicenseScreen({super.key});

  @override
  ConsumerState<LicenseScreen> createState() => _LicenseScreenState();
}

class _LicenseScreenState extends ConsumerState<LicenseScreen> {
  /// 包名 → 该包的许可文本。
  ///
  /// 同一个包可能有多条许可记录（不同依赖树合并而来），按包名聚合后
  /// 一次展示，避免列表里出现大量重复的包名。
  Future<Map<String, String>>? _licenses;

  @override
  void initState() {
    super.initState();
    _licenses = _load();
  }

  Future<Map<String, String>> _load() async {
    final byPackage = <String, StringBuffer>{};
    await for (final entry in LicenseRegistry.licenses) {
      final text = entry.paragraphs
          .map((p) => p.text)
          .where((t) => t.trim().isNotEmpty)
          .join('\n\n');
      if (text.isEmpty) continue;
      for (final package in entry.packages) {
        if (package.trim().isEmpty) continue;
        final buffer = byPackage.putIfAbsent(package, StringBuffer.new);
        if (buffer.isNotEmpty) buffer.write('\n\n');
        buffer.write(text);
      }
    }
    final sorted = byPackage.keys.toList()..sort();
    return {for (final key in sorted) key: byPackage[key].toString()};
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bottomInset = pageBottomPadding(context, ref);
    return Scaffold(
      appBar: AppBar(title: const Text('开源许可')),
      body: FutureBuilder<Map<String, String>>(
        future: _licenses,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Center(
              child: Text(
                '读取许可失败：${snapshot.error}',
                style: TextStyle(
                  fontSize: AppText.rowSubtitle,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            );
          }
          final licenses = snapshot.data ?? const <String, String>{};
          if (licenses.isEmpty) {
            return const Center(child: Text('没有可显示的第三方许可'));
          }
          final packages = licenses.keys.toList();
          return ContentFrame(
            child: ListView.separated(
              padding: EdgeInsets.fromLTRB(
                AppSpacing.page,
                AppSpacing.sm,
                AppSpacing.page,
                bottomInset,
              ),
              itemCount: packages.length,
              separatorBuilder: (_, _) => Divider(
                height: 1,
                thickness: 0.5,
                color: scheme.outlineVariant.withValues(alpha: 0.4),
              ),
              itemBuilder: (context, i) {
                final name = packages[i];
                return _LicenseTile(packageName: name, text: licenses[name]!);
              },
            ),
          );
        },
      ),
    );
  }
}

/// 单个包的许可条目：包名 + 展开后的全文。
class _LicenseTile extends ConsumerWidget {
  const _LicenseTile({required this.packageName, required this.text});

  final String packageName;
  final String text;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final isIOS = ref.watch(platformCapabilitiesProvider).isIOS;
    return ExpansionTile(
      tilePadding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      childrenPadding: EdgeInsets.only(
        left: AppSpacing.sm,
        right: AppSpacing.sm,
        bottom: AppSpacing.md,
      ),
      title: Text(
        packageName,
        style: TextStyle(
          fontSize: AppText.rowTitle,
          fontWeight: FontWeight.w500,
          color: scheme.onSurface,
        ),
      ),
      children: [
        SelectionArea(
          child: Text(
            text,
            style: TextStyle(
              fontSize: AppText.compact,
              height: 1.5,
              color: scheme.onSurfaceVariant,
              fontFamily: isIOS ? 'Menlo' : 'monospace',
            ),
          ),
        ),
      ],
    );
  }
}
