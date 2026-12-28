import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../domain/library_task_result.dart';
import 'library_task_providers.dart';

/// 本地库后台任务（文件源扫描 / 边听边存归档）结果页。
///
/// 取代原来只在 toast 里报个数的做法：成功数、跳过数与失败文件列表都在
/// 这里展开看。从 Toast 点进来时只看那一条（[result]），从「本地」页入口
/// 进来时看本次会话的全部结果。
class LibraryTaskResultScreen extends ConsumerWidget {
  const LibraryTaskResultScreen({super.key, this.result});

  /// 单条结果；为空时展示本次会话的全部结果。
  final LibraryTaskResult? result;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final single = result;
    final results = single != null
        ? <LibraryTaskResult>[single]
        : ref.watch(libraryTaskResultsProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('任务结果')),
      body: results.isEmpty
          ? const EmptyState(
              icon: Icons.fact_check_outlined,
              title: '还没有任务结果',
              message: '扫描文件源或开启「边听边存」后，结果会显示在这里。',
            )
          : ContentFrame(
              child: ListView(
                padding: EdgeInsets.fromLTRB(
                  AppSpacing.page,
                  AppSpacing.sm,
                  AppSpacing.page,
                  pageBottomPadding(context, ref),
                ),
                children: [
                  for (final item in results) _TaskResultCard(result: item),
                ],
              ),
            ),
    );
  }
}

/// 任务结果的一行摘要（入口与结果页共用）。
String taskResultSummary(LibraryTaskResult result) {
  final parts = <String>[
    '成功 ${result.successCount} 首',
    if (result.kind == LibraryTaskKind.scan) '跳过 ${result.skippedCount} 个',
    if (result.hasFailures) '失败 ${result.failureCount} 个',
  ];
  return parts.join(' · ');
}

class _TaskResultCard extends StatelessWidget {
  const _TaskResultCard({required this.result});

  final LibraryTaskResult result;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final finishedAt = result.finishedAt;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(result.title),
          GroupCard(
            dividerIndent: AppSpacing.dividerIndentSettings,
            children: [
              ListTile(
                leading: Container(
                  width: AppIconBadge.size,
                  height: AppIconBadge.size,
                  decoration: BoxDecoration(
                    color: AppIconBadge.background(scheme),
                    borderRadius: AppRadius.badgeBorder,
                  ),
                  child: Icon(
                    result.hasFailures
                        ? Icons.error_outline_rounded
                        : Icons.task_alt_rounded,
                    size: AppIconBadge.glyphSize,
                    color: AppIconBadge.foreground(scheme),
                  ),
                ),
                title: Text(
                  taskResultSummary(result),
                  style: const TextStyle(
                    fontSize: AppText.rowTitle,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  finishedAt == null
                      ? '${result.kind.label}完成'
                      : '${result.kind.label}完成于 ${_formatTime(finishedAt)}',
                  style: TextStyle(
                    fontSize: AppText.rowSubtitle,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (!result.hasFailures)
                ListTile(
                  leading: Icon(
                    Icons.check_circle_outline_rounded,
                    size: 20,
                    color: scheme.primary,
                  ),
                  title: Text(
                    '没有失败文件',
                    style: TextStyle(
                      fontSize: AppText.rowTitle,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                )
              else
                for (final failure in result.failures)
                  ListTile(
                    leading: Icon(
                      Icons.error_outline_rounded,
                      size: 20,
                      color: scheme.error,
                    ),
                    title: Text(
                      failure.path.isEmpty ? '未定位到具体文件' : failure.path,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: AppText.rowTitle,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    subtitle: Text(
                      failure.message,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppText.rowSubtitle,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
            ],
          ),
        ],
      ),
    );
  }

  static String _formatTime(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} '
        '${two(d.hour)}:${two(d.minute)}';
  }
}
