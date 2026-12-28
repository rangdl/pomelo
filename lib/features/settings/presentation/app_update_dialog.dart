import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../shared/platform/platform_capabilities.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../domain/app_release.dart';

/// 把平台能力映射为检查更新用的平台分类（统一走 `platformCapabilitiesProvider`）。
UpdatePlatform updatePlatformOf(PlatformCapabilities caps) {
  if (caps.isAndroid) return UpdatePlatform.android;
  if (caps.isIOS) return UpdatePlatform.ios;
  if (caps.isWindows) return UpdatePlatform.windows;
  return UpdatePlatform.other;
}

/// 用外部浏览器/系统打开更新下载地址；返回是否成功打开。
Future<bool> openUpdateUrl(String url) async {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
    return false;
  }
  try {
    return await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (_) {
    return false;
  }
}

Future<void> _launchOrToast(String url) async {
  final ok = await openUpdateUrl(url);
  if (!ok) {
    TopToast.error('无法打开浏览器，请手动访问：$url');
  }
}

/// 发现新版本弹层：展示版本号、更新说明与下载链接。
Future<void> showAppUpdateDialog(
  BuildContext context, {
  required AppRelease release,
  required String installedVersion,
  required UpdatePlatform platform,
}) {
  final downloadUrl = release.downloadUrlFor(platform);
  return showAppModal<void>(
    context: context,
    title: '发现新版本 ${release.version}',
    scrollable: true,
    // 更新说明可能很长：按上限语义封顶，内容短时仍按内容高度收缩。
    maxHeightFactor: AppLayout.mobileSheetMaxHeightFactor,
    body: (ctx) {
      final scheme = Theme.of(ctx).colorScheme;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            installedVersion.isEmpty
                ? '最新版本 ${release.version}'
                : '当前版本 $installedVersion → ${release.version}',
            style: TextStyle(
              fontSize: AppText.rowSubtitle,
              color: scheme.onSurfaceVariant,
            ),
          ),
          if (release.title != null) ...[
            const SizedBox(height: AppSpacing.md),
            Text(
              release.title!,
              style: const TextStyle(
                fontSize: AppText.rowTitle,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.md),
          Text(
            release.notes ?? '暂无更新说明',
            style: const TextStyle(fontSize: AppText.rowTitle, height: 1.4),
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            '下载链接',
            style: TextStyle(
              fontSize: AppText.rowSubtitle,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          // 链接本身可点，也允许长按/选中复制。
          InkWell(
            mouseCursor: AppInteraction.clickCursor,
            borderRadius: AppRadius.badgeBorder,
            onTap: () => _launchOrToast(downloadUrl),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.open_in_new_rounded,
                    size: AppToast.iconSize,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Expanded(
                    child: SelectableText(
                      downloadUrl,
                      style: TextStyle(
                        fontSize: AppText.compact,
                        color: scheme.primary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    },
    actions: (ctx) => [
      TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('稍后')),
      FilledButton(
        onPressed: () {
          Navigator.pop(ctx);
          _launchOrToast(downloadUrl);
        },
        child: const Text('前往下载'),
      ),
    ],
  );
}
