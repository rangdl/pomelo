import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../paging/paged_controller.dart';
import '../ui/tokens.dart';
import 'empty_state.dart';

/// 分页列表的统一渲染：首屏加载 / 首屏失败 / 空数据 / 列表 + 加载更多。
///
/// 状态来自 [PagedController]（内部是 Riverpod 的 `AsyncValue`）。页面只提供
/// 列表布局，不再各自手写 `_loading` / `_error` 分支——新增列表页时直接复用，
/// 避免「加载失败 → 点重试」这段模板在多个页面里各抄一份。
///
/// [builder] 只负责把已加载条目排成列表；头部、网格、卡片等差异都在这里注入。
/// 需要包住 `CenteredMaxWidth` / `ListView` 的页面，把外壳放进 [builder]。
class PagedView<T> extends StatelessWidget {
  const PagedView({
    super.key,
    required this.controller,
    required this.builder,
    this.empty,
    this.loading = const Center(child: CircularProgressIndicator()),
    this.errorTitle = '加载失败',
    this.retryLabel = '重试',
    this.footer,
  });

  final PagedController<T> controller;

  /// 把当前条目渲染成页面内容（通常是一个 `ListView`）。
  final Widget Function(BuildContext context, PagedState<T> state) builder;

  /// 没有任何条目时的空状态；为空则不展示（由 [builder] 自行处理）。
  final Widget? empty;

  /// 首屏加载中的占位。
  final Widget loading;

  /// 首屏失败时的标题。
  final String errorTitle;

  final String retryLabel;

  /// 追加失败提示与「加载更多」之后的额外内容（如底部留白）。
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AsyncValue<PagedState<T>>>(
      valueListenable: controller,
      builder: (context, async, _) {
        // 用 value 而不是 when：翻页失败时 AsyncData 里仍带着已加载条目，
        // 不能因为一次追加失败就把整个列表退回错误页。
        final state = async.value;
        if (state == null) {
          if (async.hasError) {
            return EmptyState(
              icon: Icons.error_outline_rounded,
              title: errorTitle,
              message: '${async.error}',
              actions: [
                FilledButton.tonalIcon(
                  onPressed: controller.load,
                  icon: const Icon(Icons.refresh_rounded),
                  label: Text(retryLabel),
                ),
              ],
            );
          }
          return loading;
        }
        if (state.items.isEmpty) {
          if (state.loadingMore) return loading;
          return empty ?? const SizedBox.shrink();
        }
        return builder(context, state);
      },
    );
  }
}

/// 分页列表底部：追加失败的提示 + 「加载更多」。
///
/// 与 [PagedView] 配套使用，放进页面自己的 `ListView` 末尾。追加失败时保留
/// 已加载条目，只在这里给出重试入口。
class PagedFooter<T> extends StatelessWidget {
  const PagedFooter({super.key, required this.controller, required this.state});

  final PagedController<T> controller;
  final PagedState<T> state;

  @override
  Widget build(BuildContext context) {
    if (state.error != null) {
      return Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          children: [
            Text(
              '加载失败: ${state.error}',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: AppText.rowSubtitle,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            FilledButton.tonalIcon(
              onPressed: controller.load,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('重试'),
            ),
          ],
        ),
      );
    }
    if (!state.hasMore) return const SizedBox.shrink();
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        child: TextButton(
          onPressed: state.loadingMore ? null : controller.load,
          child: state.loadingMore
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('加载更多'),
        ),
      ),
    );
  }
}
