import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/platform/platform_capabilities.dart';
import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';

/// 日志筛选条件：级别下限 + 模块 + 链路 id。
class LogFilter {
  const LogFilter({this.minLevel = LogLevel.info, this.module, this.trace});

  final LogLevel minLevel;
  final LogModule? module;
  final String? trace;

  bool get isDefault => module == null && trace == null;

  LogFilter copyWith({
    LogLevel? minLevel,
    LogModule? module,
    String? trace,
    bool clearModule = false,
    bool clearTrace = false,
  }) => LogFilter(
    minLevel: minLevel ?? this.minLevel,
    module: clearModule ? null : (module ?? this.module),
    trace: clearTrace ? null : (trace ?? this.trace),
  );

  bool matches(LogRecord record) {
    if (record.level.severity < minLevel.severity) return false;
    if (module != null && record.module != module) return false;
    if (trace != null && record.trace != trace) return false;
    return true;
  }
}

/// 日志页的筛选状态。
class LogFilterNotifier extends Notifier<LogFilter> {
  @override
  LogFilter build() => const LogFilter();

  void set(LogFilter filter) => state = filter;
}

final logFilterProvider = NotifierProvider<LogFilterNotifier, LogFilter>(
  LogFilterNotifier.new,
);

/// 日志页刷新信号：AppLogger 追加时 +1，界面自动重建。
class LogRevisionNotifier extends Notifier<int> {
  @override
  int build() {
    final logger = AppLogger.instance;
    void onAppend() {
      if (!ref.mounted) return;
      state = state + 1;
    }

    logger.onAppended = onAppend;
    ref.onDispose(() {
      if (logger.onAppended == onAppend) logger.onAppended = null;
    });
    return 0;
  }

  /// 手动触发一次刷新（点右上角刷新按钮时用）。
  void bump() => state = state + 1;
}

final logRevisionProvider = NotifierProvider<LogRevisionNotifier, int>(
  LogRevisionNotifier.new,
);

/// 运行日志页：按级别/模块/链路筛选，支持复制、导出、清空。
class LogsScreen extends ConsumerStatefulWidget {
  const LogsScreen({super.key});

  @override
  ConsumerState<LogsScreen> createState() => _LogsScreenState();
}

class _LogsScreenState extends ConsumerState<LogsScreen> {
  bool _busy = false;

  void _toast(String message, {bool isError = false, bool isSuccess = false}) {
    if (isError) {
      TopToast.error(message);
    } else if (isSuccess) {
      TopToast.success(message);
    } else {
      TopToast.info(message);
    }
  }

  /// 当前筛选后的日志（旧 → 新）。
  List<LogRecord> _visible(LogFilter filter) {
    // watch 一次修订号，让界面随日志追加自动刷新。
    ref.watch(logRevisionProvider);
    return AppLogger.instance
        .memoryRecords()
        .where(filter.matches)
        .toList(growable: false);
  }

  Future<void> _copy(List<LogRecord> records) async {
    if (records.isEmpty) {
      _toast('暂无日志可复制', isError: true);
      return;
    }
    final text = records.map((r) => r.formatLine()).join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) _toast('已复制 ${records.length} 条日志', isSuccess: true);
  }

  /// [origin] 是触发导出的控件在屏幕上的矩形，iPad 分享面板要锚在它上面，
  /// 否则系统会把 popover 丢到屏幕正中（老版本甚至直接无响应）。
  Future<void> _export({Rect? origin}) async {
    setState(() => _busy = true);
    try {
      final fileName =
          'pomelo-log-${DateTime.now().millisecondsSinceEpoch}.txt';

      if (_hasSaveDialog) {
        // 桌面端：系统「另存为」对话框，用户自己选位置。
        final location = await getSaveLocation(
          suggestedName: fileName,
          acceptedTypeGroups: const [
            // iOS 需要 UTI，只给 extensions 会抛参数错误。
            XTypeGroup(
              label: '文本文件',
              extensions: ['txt', 'log'],
              uniformTypeIdentifiers: ['public.plain-text'],
              mimeTypes: ['text/plain'],
            ),
          ],
        );
        if (location == null || !mounted) return;
        final count = await AppLogger.instance.exportTo(File(location.path));
        if (mounted) _toast('已导出 $count 行日志', isSuccess: true);
      } else {
        // 移动端没有「另存为」对话框（file_selector 在 Android/iOS 上
        // 根本没实现 getSaveLocation，调用会抛 UnimplementedError）。
        // 正确做法是先写到临时文件，再弹系统分享面板——用户在里面选
        // 「存储到文件」/ 发给自己 / 用其它 App 打开。
        final dir = await getTemporaryDirectory();
        final file = File('${dir.path}${Platform.pathSeparator}$fileName');
        final count = await AppLogger.instance.exportTo(file);
        if (!mounted) return;
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(file.path, mimeType: 'text/plain')],
            subject: '柚子音乐运行日志',
            sharePositionOrigin: origin,
          ),
        );
        if (mounted) _toast('已生成 $count 行日志', isSuccess: true);
      }
    } catch (e) {
      AppLogger.instance.error(
        LogModule.storage,
        '导出日志失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
      if (mounted) _toast('导出失败: $e', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 只有桌面端才有真正的「另存为」对话框。
  bool get _hasSaveDialog =>
      ref.read(platformCapabilitiesProvider).hasDesktopWindow;

  Future<void> _clear() async {
    final confirmed = await showAppConfirm(
      context: context,
      title: '清空日志',
      message: '清空后无法恢复，建议先导出需要保留的内容。',
      confirmLabel: '清空',
      danger: true,
    );
    if (!confirmed || !mounted) return;
    await AppLogger.instance.clear();
    if (!mounted) return;
    _toast('日志已清空', isSuccess: true);
  }

  @override
  Widget build(BuildContext context) {
    final filter = ref.watch(logFilterProvider);
    final visible = _visible(filter);
    final scheme = Theme.of(context).colorScheme;
    // 最新日志排在最上面，打开页面即可看到最近发生了什么。
    final reversed = visible.reversed.toList(growable: false);
    // 日志页是二级页面：壳层只叠迷你播放胶囊，没有导航胶囊。
    final bottomInset = pageBottomPadding(context, ref);

    return Scaffold(
      appBar: AppBar(
        title: const Text('运行日志'),
        actions: [
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: () => ref.read(logRevisionProvider.notifier).bump(),
          ),
          Builder(
            // 取菜单按钮自身的屏幕矩形，作为 iPad 分享面板的锚点。
            builder: (menuContext) => PopupMenuButton<String>(
              tooltip: '日志操作',
              position: PopupMenuPosition.under,
              enabled: !_busy,
              onSelected: (value) {
                switch (value) {
                  case 'copy':
                    _copy(reversed);
                  case 'export':
                    final box = menuContext.findRenderObject() as RenderBox?;
                    _export(
                      origin: box == null
                          ? null
                          : box.localToGlobal(Offset.zero) & box.size,
                    );
                  default:
                    _clear();
                }
              },
              itemBuilder: (context) => const [
                PopupMenuItem(value: 'copy', child: Text('复制当前筛选结果')),
                PopupMenuItem(value: 'export', child: Text('导出到文件')),
                PopupMenuDivider(),
                PopupMenuItem(value: 'clear', child: Text('清空日志')),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
        ],
      ),
      body: Column(
        children: [
          _FilterBar(
            filter: filter,
            visibleCount: visible.length,
            onChanged: (next) => ref.read(logFilterProvider.notifier).set(next),
          ),
          Expanded(
            child: reversed.isEmpty
                ? const EmptyState(
                    icon: Icons.article_outlined,
                    title: '暂无日志',
                    message: '运行中出现错误或重要事件时，会自动记录在这里。',
                  )
                : ContentFrame(
                    child: SelectionArea(
                      child: ListView.separated(
                        padding: EdgeInsets.fromLTRB(
                          AppSpacing.page,
                          AppSpacing.xs,
                          AppSpacing.page,
                          bottomInset,
                        ),
                        itemCount: reversed.length,
                        separatorBuilder: (_, _) => Divider(
                          height: 1,
                          thickness: 0.5,
                          color: scheme.outlineVariant.withValues(alpha: 0.4),
                        ),
                        itemBuilder: (context, index) => _LogTile(
                          record: reversed[index],
                          // 点链路标签可一键只显示这条链路。
                          onTraceTap: (trace) => ref
                              .read(logFilterProvider.notifier)
                              .set(filter.copyWith(trace: trace)),
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

/// 顶部筛选条：级别 + 模块 + 当前链路。
class _FilterBar extends StatelessWidget {
  const _FilterBar({
    required this.filter,
    required this.visibleCount,
    required this.onChanged,
  });

  final LogFilter filter;
  final int visibleCount;
  final ValueChanged<LogFilter> onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.page,
        AppSpacing.sm,
        AppSpacing.page,
        AppSpacing.xs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '$visibleCount 条',
                style: TextStyle(
                  fontSize: AppText.compact,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: AppSpacing.md),
              // 级别切换：默认只看 info 以上，排查时再放开 debug。
              SegmentedButton<LogLevel>(
                showSelectedIcon: false,
                style: ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  textStyle: WidgetStatePropertyAll(
                    Theme.of(context).textTheme.labelLarge
                        ?.copyWith(fontSize: AppText.compact),
                  ),
                ),
                segments: const [
                  ButtonSegment(value: LogLevel.debug, label: Text('全部')),
                  ButtonSegment(value: LogLevel.info, label: Text('信息')),
                  ButtonSegment(value: LogLevel.warn, label: Text('警告+')),
                  ButtonSegment(value: LogLevel.error, label: Text('仅错误')),
                ],
                selected: {filter.minLevel},
                onSelectionChanged: (s) =>
                    onChanged(filter.copyWith(minLevel: s.first)),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                _Chip(
                  label: '全部模块',
                  selected: filter.module == null,
                  onTap: () => onChanged(filter.copyWith(clearModule: true)),
                ),
                for (final module in LogModule.values)
                  _Chip(
                    label: module.label,
                    selected: filter.module == module,
                    onTap: () => onChanged(filter.copyWith(module: module)),
                  ),
                if (filter.trace != null)
                  _Chip(
                    label: '链路 ${filter.trace}',
                    selected: true,
                    onTap: () => onChanged(filter.copyWith(clearTrace: true)),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 日志模块筛选（纯文字横排，选中 primary + w600；最小热区 ≥ 40）。
class _Chip extends StatelessWidget {
  const _Chip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      child: Padding(
        padding: const EdgeInsets.only(right: AppSpacing.sm),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 40),
          child: InkWell(
            mouseCursor: AppInteraction.clickCursor,
            borderRadius: BorderRadius.circular(AppRadius.badge),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
              child: Center(
                widthFactor: 1,
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: AppText.rowTitle,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    color: selected ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 单条日志：左侧级别色条，右侧消息 + 字段 + 链路标签。
class _LogTile extends StatelessWidget {
  const _LogTile({required this.record, required this.onTraceTap});

  final LogRecord record;
  final ValueChanged<String> onTraceTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = switch (record.level) {
      LogLevel.error => scheme.error,
      LogLevel.warn => scheme.primary,
      LogLevel.info => scheme.onSurface,
      LogLevel.debug => scheme.onSurfaceVariant,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                formatLogTime(record.time),
                style: TextStyle(
                  fontSize: AppText.compact,
                  color: scheme.onSurfaceVariant,
                  fontFamily: 'monospace',
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              _Badge(
                text: record.level.code,
                color: color,
                background: color.withValues(alpha: 0.12),
              ),
              const SizedBox(width: 4),
              _Badge(
                text: record.module.label,
                color: scheme.onSurfaceVariant,
                background: scheme.surfaceContainerHighest,
              ),
              if (record.repeat > 1) ...[
                const SizedBox(width: 4),
                _Badge(
                  text: '×${record.repeat}',
                  color: scheme.onPrimaryContainer,
                  background: scheme.primaryContainer,
                ),
              ],
              if (record.trace != null) ...[
                const SizedBox(width: 4),
                // 用 Material 组件而不是 GestureDetector：SelectionArea 会
                // 吞掉子组件的裸手势，只有自绘 InkWell 的按钮才拿得到点击。
                SizedBox(
                  height: 18,
                  child: TextButton(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      backgroundColor: scheme.primaryContainer,
                      visualDensity: VisualDensity.compact,
                      shape: RoundedRectangleBorder(
                        borderRadius: AppRadius.badgeBorder,
                      ),
                    ),
                    onPressed: () => onTraceTap(record.trace!),
                    child: Text(
                      '链路 ${record.trace}',
                      style: TextStyle(
                        fontSize: AppText.compact,
                        color: scheme.onPrimaryContainer,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 2),
          Text(
            record.message,
            style: TextStyle(
              fontSize: AppText.rowTitle,
              height: 1.35,
              color: color,
            ),
          ),
          if (record.fields.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                record.fields.entries
                    .map((e) => '${e.key}=${e.value}')
                    .join('  '),
                style: TextStyle(
                  fontSize: AppText.compact,
                  height: 1.3,
                  color: scheme.onSurfaceVariant,
                  fontFamily: 'monospace',
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({
    required this.text,
    required this.color,
    required this.background,
  });

  final String text;
  final Color color;
  final Color background;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: background,
        borderRadius: AppRadius.badgeBorder,
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: AppText.compact, color: color, height: 1.4),
      ),
    );
  }
}
