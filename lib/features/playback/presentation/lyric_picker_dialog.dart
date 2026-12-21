import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/models/lyric_candidate.dart';
import '../../../shared/models/track.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/adaptive_dialog.dart';
import '../../plugins/application/plugin_content_service.dart';
import '../../plugins/domain/plugin_record.dart';
import 'playback_providers.dart';

/// 「选择歌词」弹窗：手动搜索 + 多版本选择 + 实时预览。
///
/// 布局对齐 EchoMusic 的 `LyricSourceDialog`：
///
/// ```
/// ┌ 选择歌词 ────────────────────────────────┐
/// │ 歌名 [_______]  歌手 [_______]  [搜索]    │
/// │ ┌ 歌词版本 (9 个) ─┐ ┌ 歌词预览 ────────┐ │
/// │ │ ▣ 智能推荐 ★★★★ │ │ 歌名   35 行     │ │
/// │ │   官方推荐 逐字   │ │ 来源 · 用户      │ │
/// │ │ ▢ 第二版          │ │ ──────────────── │ │
/// │ │ ...              │ │   逐行预览        │ │
/// │ └──────────────────┘ └─────────────────┘ │
/// │              [重新匹配] [恢复智能推荐] [应用] │
/// └──────────────────────────────────────────┘
/// ```
///
/// 三处刻意的设计：
/// 1. **搜索是手动的**，不是每敲一个字就搜——歌词搜索打的是第三方接口，
///    逐字触发会被限流，而且用户改歌名的中间状态会搜出一堆无关结果。
/// 2. **候选按 id 记，不按对象**。插件的私域数据（酷狗 accesskey）两次
///    请求之间会变，按整个候选记住会导致「刚选的又跳回默认」。
/// 3. **预览走真实取词**，不是拿候选的标题糊弄——用户选的就是要看的
///    那份歌词，预览与最终结果必须是同一份数据。
Future<void> showLyricPicker(BuildContext context, {required Track track}) {
  // 走共享自适应入口：移动端底部可滚动弹层，桌面端居中对话框（规范 §6.1）。
  return showAppCustomDialog<void>(
    context: context,
    builder: (_) => LyricPickerDialog(track: track),
  );
}

class LyricPickerDialog extends ConsumerStatefulWidget {
  const LyricPickerDialog({super.key, required this.track});

  final Track track;

  @override
  ConsumerState<LyricPickerDialog> createState() => _LyricPickerDialogState();
}

class _LyricPickerDialogState extends ConsumerState<LyricPickerDialog> {
  late final TextEditingController _titleController;
  late final TextEditingController _artistController;

  /// 候选列表（第一项可能是「条目内嵌」）。
  List<LyricCandidate> _candidates = const [];

  /// 当前选中的候选 key（`pluginId:id`）。
  String _selectedKey = '';

  /// 「智能推荐」那一条的 key，用来画推荐标记。
  String _autoKey = '';

  /// 当前预览到的歌词行；null 表示还没加载。
  List<String>? _previewLines;

  /// 预览是否带翻译/音译，用于画标签。
  bool _previewHasTranslation = false;
  bool _previewHasRomanization = false;

  bool _searching = false;
  bool _applying = false;
  String _searchError = '';

  /// 可用于歌词搜索的插件；只有一个时不显示切换器。
  List<PluginRecord> _plugins = const [];
  String? _pluginId;

  /// 请求序号：异步回来时校验，避免旧请求覆盖新状态。
  ///
  /// 用户可能连续点两次搜索或快速换选，慢的那个请求回来时不能覆盖新的结果。
  int _searchSerial = 0;
  int _previewSerial = 0;

  @override
  void initState() {
    super.initState();
    // 默认填曲目的歌名与歌手，用户改的是**搜索关键词**，不是曲目本身。
    _titleController = TextEditingController(text: widget.track.title);
    _artistController = TextEditingController(
      text: widget.track.artists.join(' '),
    );
    // 首帧后加载：需要读 provider。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _loadPlugins();
      _search();
    });
  }

  @override
  void dispose() {
    _titleController.dispose();
    _artistController.dispose();
    super.dispose();
  }

  /// 搜索关键词：`歌手 - 歌名`（与插件侧的自动匹配格式一致）。
  String get _keyword {
    final title = _titleController.text.trim();
    final artist = _artistController.text.trim();
    if (artist.isEmpty) return title;
    if (title.isEmpty) return artist;
    return '$artist - $title';
  }

  Future<void> _loadPlugins() async {
    final plugins = await ref
        .read(pluginContentServiceProvider)
        .listLyricSearchPlugins(widget.track);
    if (!mounted) return;
    setState(() {
      _plugins = plugins;
      _pluginId ??= plugins.isNotEmpty ? plugins.first.id : null;
    });
  }

  Future<void> _search() async {
    final serial = ++_searchSerial;
    setState(() {
      _searching = true;
      _searchError = '';
    });

    try {
      final found = await ref
          .read(pluginContentServiceProvider)
          .searchLyricCandidates(
            widget.track,
            keyword: _keyword,
            pluginId: _pluginId,
          );
      if (!mounted || serial != _searchSerial) return;
      setState(() {
        _candidates = found;
        _searching = false;
        _autoKey = found.isNotEmpty ? _keyOf(found.first) : '';
        // 选中项：保持用户当前选择，否则默认第一项。
        final stillExists = _candidates.any((c) => _keyOf(c) == _selectedKey);
        if (!stillExists) {
          _selectedKey = _candidates.isEmpty ? '' : _keyOf(_candidates.first);
        }
      });
      await _loadPreview();
    } catch (_) {
      if (!mounted || serial != _searchSerial) return;
      setState(() {
        _searching = false;
        _searchError = '歌词搜索失败，请重试';
      });
    }
  }

  static String _keyOf(LyricCandidate candidate) =>
      '${candidate.pluginId}:${candidate.id}';

  /// 加载当前选中候选的预览。
  ///
  /// 直接走真实取词（`getLyric` + 解析），保证预览与最终应用的是同一份
  /// 数据——用候选自带的标题/标签拼预览，用户看到和拿到的可能不是一回事。
  Future<void> _loadPreview() async {
    final serial = ++_previewSerial;
    final candidate = _candidates
        .where((c) => _keyOf(c) == _selectedKey)
        .firstOrNull;
    if (candidate == null) {
      setState(() => _previewLines = null);
      return;
    }
    setState(() => _previewLines = null);

    try {
      final doc = await ref
          .read(pluginContentServiceProvider)
          .fetchLyric(widget.track, pickedCandidate: candidate);
      if (!mounted || serial != _previewSerial) return;
      setState(() {
        _previewLines = doc == null ? const [] : _previewText(doc.content);
        _previewHasTranslation =
            doc?.translation != null && doc!.translation!.trim().isNotEmpty;
        _previewHasRomanization =
            doc?.romanization != null && doc!.romanization!.trim().isNotEmpty;
      });
    } catch (_) {
      if (!mounted || serial != _previewSerial) return;
      setState(() => _previewLines = const []);
    }
  }

  /// 把 LRC 文本剥成纯歌词行（预览不需要时间戳）。
  static List<String> _previewText(String raw) {
    final out = <String>[];
    for (final line in raw.split('\n')) {
      final text = line
          .replaceAll(RegExp(r'^\[[^\]]*\]'), '')
          .replaceAll(RegExp(r'<[^>]*>'), '')
          .trim();
      if (text.isEmpty) continue;
      // 元信息行（[ti:] / [ar:] 之类）剥掉标签后可能变成 key:value。
      if (RegExp(
        r'^(ti|ar|al|by|offset|id|hash|language):',
        caseSensitive: false,
      ).hasMatch(text)) {
        continue;
      }
      out.add(text);
    }
    return out;
  }

  Future<void> _apply() async {
    final candidate = _candidates
        .where((c) => _keyOf(c) == _selectedKey)
        .firstOrNull;
    if (candidate == null) return;
    setState(() => _applying = true);
    ref.read(pickedLyricCandidateProvider.notifier).select(candidate);
    if (!mounted) return;
    Navigator.pop(context);
  }

  /// 恢复自动匹配：清掉手动选择，重新走默认匹配。
  Future<void> _restoreAuto() async {
    ref.read(pickedLyricCandidateProvider.notifier).select(null);
    if (!mounted) return;
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final compact = context.tier == DeviceTier.mobile;
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _header(),
        Flexible(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.xl,
              0,
              AppSpacing.xl,
              AppSpacing.md,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _searchBar(compact),
                const SizedBox(height: AppSpacing.lg),
                Flexible(child: compact ? _candidateListOnly() : _wideLayout()),
              ],
            ),
          ),
        ),
        _footer(),
      ],
    );
    // 移动端走底部弹层（可滚动，高度不写死，按约束上限收缩）；
    // 桌面端保持居中对话框。高度交给布局约束，不按屏幕尺寸算断点。
    if (compact) {
      return LayoutBuilder(
        builder: (context, constraints) => ConstrainedBox(
          constraints: BoxConstraints(maxHeight: constraints.maxHeight * 0.9),
          child: content,
        ),
      );
    }
    return Dialog(
      insetPadding: const EdgeInsets.all(AppSpacing.xl),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 800),
        child: content,
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl,
        AppSpacing.lg,
        AppSpacing.sm,
        AppSpacing.md,
      ),
      child: Row(
        children: [
          const Expanded(
            child: Text(
              '选择歌词',
              style: TextStyle(
                fontSize: AppText.heading,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          IconButton(
            tooltip: '关闭',
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close_rounded),
          ),
        ],
      ),
    );
  }

  Widget _searchBar(bool compact) {
    // 歌名 / 歌手 / 插件 三个输入并排；窄屏竖排。
    final fields = <Widget>[
      _searchField(label: '歌名', controller: _titleController, hint: '输入歌名'),
      _searchField(label: '歌手', controller: _artistController, hint: '输入歌手'),
      if (_plugins.length > 1) _pluginPicker(),
    ];

    final searchButton = FilledButton(
      onPressed: _searching || _keyword.isEmpty ? null : _search,
      child: _searching
          ? const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Text('搜索'),
    );

    if (compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final field in fields) ...[
            field,
            const SizedBox(height: AppSpacing.sm),
          ],
          Align(alignment: Alignment.centerRight, child: searchButton),
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        for (final field in fields) ...[
          Expanded(
            flex: field == fields.last && fields.length > 2 ? 2 : 3,
            child: field,
          ),
          const SizedBox(width: AppSpacing.md),
        ],
        searchButton,
      ],
    );
  }

  Widget _searchField({
    required String label,
    required TextEditingController controller,
    required String hint,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.xs),
          child: Text(
            label,
            style: TextStyle(
              fontSize: AppText.rowSubtitle,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        TextField(
          controller: controller,
          decoration: InputDecoration(
            hintText: hint,
            isDense: true,
            border: const OutlineInputBorder(),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.sm,
            ),
          ),
          onSubmitted: (_) => _search(),
        ),
      ],
    );
  }

  /// 插件切换：只在有多个插件支持歌词搜索时出现。
  Widget _pluginPicker() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.xs),
          child: Text(
            '插件',
            style: TextStyle(
              fontSize: AppText.rowSubtitle,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        DropdownButtonFormField<String>(
          initialValue: _pluginId,
          isDense: true,
          decoration: const InputDecoration(
            isDense: true,
            border: OutlineInputBorder(),
            contentPadding: EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.sm,
            ),
          ),
          items: [
            for (final plugin in _plugins)
              DropdownMenuItem(value: plugin.id, child: Text(plugin.name)),
          ],
          onChanged: (value) {
            if (value == null) return;
            setState(() => _pluginId = value);
            _search();
          },
        ),
      ],
    );
  }

  /// 宽屏：左候选列表 + 右预览。
  Widget _wideLayout() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(flex: 9, child: _candidateListOnly()),
        const SizedBox(width: AppSpacing.lg),
        Expanded(flex: 11, child: _previewPane()),
      ],
    );
  }

  Widget _candidateListOnly() {
    if (_searching && _candidates.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(AppSpacing.xl),
          child: CircularProgressIndicator(),
        ),
      );
    }
    if (_candidates.isEmpty) {
      return _emptyState();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sectionHead('歌词版本', '${_candidates.length} 个'),
        const SizedBox(height: AppSpacing.sm),
        Expanded(
          child: ListView.separated(
            itemCount: _candidates.length,
            separatorBuilder: (_, _) => const SizedBox(height: AppSpacing.sm),
            itemBuilder: (context, index) {
              final candidate = _candidates[index];
              return _candidateTile(candidate);
            },
          ),
        ),
      ],
    );
  }

  Widget _sectionHead(String title, String trailing) {
    return Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: const TextStyle(
              fontSize: AppText.rowTitle,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        Text(
          trailing,
          style: TextStyle(
            fontSize: AppText.rowSubtitle,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Widget _emptyState() {
    final failed = _searchError.isNotEmpty;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              failed ? Icons.error_outline_rounded : Icons.search_off_rounded,
              size: 28,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              failed ? '歌词搜索失败' : '没有找到匹配的歌词',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              failed ? _searchError : '试试修改歌名或歌手后重新搜索',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: AppText.rowSubtitle,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _candidateTile(LyricCandidate candidate) {
    final scheme = Theme.of(context).colorScheme;
    final key = _keyOf(candidate);
    final selected = key == _selectedKey;
    final recommended = key == _autoKey;
    final diff = candidate.durationDiff(widget.track.duration);

    return Material(
      color: selected
          ? scheme.primary.withValues(alpha: 0.10)
          : scheme.surfaceContainerHighest.withValues(alpha: 0.5),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.card),
        side: BorderSide(
          color: selected
              ? scheme.primary.withValues(alpha: 0.45)
              : scheme.outlineVariant,
        ),
      ),
      child: InkWell(
        mouseCursor: AppInteraction.clickCursor,
        borderRadius: BorderRadius.circular(AppRadius.card),
        onTap: () {
          setState(() => _selectedKey = key);
          _loadPreview();
        },
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${candidate.titleOr(widget.track.title)}'
                      ' - ${candidate.artistsOr(widget.track.artist)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: AppText.rowTitle,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (selected)
                    Icon(
                      Icons.check_circle_rounded,
                      size: 18,
                      color: scheme.primary,
                    ),
                ],
              ),
              if (recommended || candidate.score != null) ...[
                const SizedBox(height: AppSpacing.xs),
                Row(
                  children: [
                    if (recommended)
                      _pill(
                        icon: Icons.auto_awesome_rounded,
                        label: '智能推荐',
                        color: scheme.primary,
                      ),
                    if (recommended && candidate.score != null)
                      const SizedBox(width: AppSpacing.sm),
                    if (candidate.score != null)
                      _stars(candidate.score!, scheme),
                  ],
                ),
              ],
              if (candidate.tags.isNotEmpty || diff != null) ...[
                const SizedBox(height: AppSpacing.sm),
                Wrap(
                  spacing: AppSpacing.xs,
                  runSpacing: AppSpacing.xs,
                  children: [
                    for (final tag in candidate.tags) _tag(tag),
                    if (diff != null)
                      Text(
                        '${diff.isNegative ? '' : '+'}${diff.inSeconds}s',
                        style: TextStyle(
                          fontSize: AppText.compact,
                          color:
                              candidate.hasLargeDurationDiff(
                                widget.track.duration,
                              )
                              ? scheme.error
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 星级：score 0-100 → 0~5 星，20 分一星（与 EchoMusic 一致）。
  Widget _stars(int score, ColorScheme scheme) {
    final filled = (score / 20).round().clamp(0, 5);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < 5; i++)
          Icon(
            i < filled ? Icons.star_rounded : Icons.star_border_rounded,
            size: 13,
            color: i < filled ? scheme.primary : scheme.outlineVariant,
          ),
      ],
    );
  }

  Widget _pill({
    required IconData icon,
    required String label,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: 2,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppRadius.badge),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: color),
          const SizedBox(width: 3),
          Text(
            label,
            style: TextStyle(fontSize: AppText.compact, color: color),
          ),
        ],
      ),
    );
  }

  Widget _tag(String label) {
    final scheme = Theme.of(context).colorScheme;
    // 官方推荐用主色、逐字用强调色，其余中性色——用户扫一眼就能分辨。
    final highlight = label == '官方推荐' || label == '逐字' || label == '官方推荐歌词';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: highlight
            ? scheme.primary.withValues(alpha: 0.12)
            : scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(AppRadius.badge),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: AppText.compact,
          color: highlight ? scheme.primary : scheme.onSurfaceVariant,
        ),
      ),
    );
  }

  Widget _previewPane() {
    final scheme = Theme.of(context).colorScheme;
    final lines = _previewLines;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sectionHead('歌词预览', lines == null ? '加载中' : '${lines.length} 行'),
        const SizedBox(height: AppSpacing.sm),
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              border: Border.all(color: scheme.outlineVariant),
              borderRadius: BorderRadius.circular(AppRadius.card),
            ),
            child: lines == null
                ? const Center(child: CircularProgressIndicator())
                : lines.isEmpty
                ? Center(
                    child: Text(
                      '暂无歌词预览',
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.md,
                    ),
                    itemCount: lines.length,
                    itemBuilder: (context, index) {
                      return Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.md,
                          vertical: 3,
                        ),
                        child: Text(
                          lines[index],
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: AppText.rowTitle),
                        ),
                      );
                    },
                  ),
          ),
        ),
        if (_previewHasTranslation || _previewHasRomanization) ...[
          const SizedBox(height: AppSpacing.sm),
          Wrap(
            spacing: AppSpacing.xs,
            children: [
              if (_previewHasTranslation) _tag('翻译'),
              if (_previewHasRomanization) _tag('音译'),
            ],
          ),
        ],
      ],
    );
  }

  Widget _footer() {
    final picked = ref.watch(pickedLyricCandidateProvider);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl,
        AppSpacing.sm,
        AppSpacing.xl,
        AppSpacing.lg,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          TextButton(
            onPressed: _searching || _applying ? null : _search,
            child: const Text('重新匹配'),
          ),
          if (picked != null) ...[
            const SizedBox(width: AppSpacing.sm),
            TextButton(
              onPressed: _applying ? null : _restoreAuto,
              child: const Text('恢复智能推荐'),
            ),
          ],
          const SizedBox(width: AppSpacing.sm),
          FilledButton(
            onPressed: _applying || _selectedKey.isEmpty ? null : _apply,
            child: _applying
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('应用'),
          ),
        ],
      ),
    );
  }
}
