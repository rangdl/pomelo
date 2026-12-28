import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../plugins/presentation/library_providers.dart';
import '../domain/smart_playlist_rule.dart';
import 'playlist_providers.dart';

/// 规则编辑器入参：`playlistId == null` 表示新建智能歌单。
class SmartPlaylistEditorArgs {
  const SmartPlaylistEditorArgs({
    this.playlistId,
    this.name = '',
    this.rule = const SmartPlaylistRule(),
  });

  final int? playlistId;
  final String name;
  final SmartPlaylistRule rule;
}

/// 可选流派名称（编辑器用，覆盖整个媒体库，不受搜索词影响）。
final smartPlaylistGenresProvider = FutureProvider.autoDispose<List<String>>((
  ref,
) async {
  final repo = await ref.watch(trackLibraryRepositoryProvider.future);
  return repo.loadGenreNames();
});

/// 可选歌手名称（编辑器用）。
final smartPlaylistArtistsProvider = FutureProvider.autoDispose<List<String>>((
  ref,
) async {
  final repo = await ref.watch(trackLibraryRepositoryProvider.future);
  return repo.loadArtistNames();
});

/// 智能歌单规则编辑页（独立子页面：字段超过弹层可承载的表单量）。
class SmartPlaylistEditorScreen extends ConsumerStatefulWidget {
  const SmartPlaylistEditorScreen({super.key, required this.args});

  final SmartPlaylistEditorArgs? args;

  @override
  ConsumerState<SmartPlaylistEditorScreen> createState() =>
      _SmartPlaylistEditorScreenState();
}

class _SmartPlaylistEditorScreenState
    extends ConsumerState<SmartPlaylistEditorScreen> {
  late final TextEditingController _name;
  late String _genre;
  late String _artist;
  late String _lovedFilter;
  late int _minPlayCount;
  late int _playedWithinDays;
  late int _minDurationMinutes;
  late int _maxDurationMinutes;
  bool _saving = false;
  String? _nameError;
  String? _formError;

  SmartPlaylistEditorArgs get _args =>
      widget.args ?? const SmartPlaylistEditorArgs();

  bool get _isEdit => _args.playlistId != null;

  @override
  void initState() {
    super.initState();
    final args = _args;
    final rule = args.rule;
    _name = TextEditingController(text: args.name);
    _genre = rule.genre.trim();
    _artist = rule.artist.trim();
    _lovedFilter = rule.loved == null
        ? 'any'
        : (rule.loved! ? 'loved' : 'notLoved');
    _minPlayCount = rule.minPlayCount ?? 0;
    _playedWithinDays = rule.playedWithinDays ?? 0;
    _minDurationMinutes = rule.minDurationMinutes ?? 0;
    _maxDurationMinutes = rule.maxDurationMinutes ?? 0;
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() {
        _nameError = '请输入歌单名称';
        _formError = null;
      });
      return;
    }
    if (_minDurationMinutes > 0 &&
        _maxDurationMinutes > 0 &&
        _minDurationMinutes > _maxDurationMinutes) {
      setState(() {
        _nameError = null;
        _formError = '最短时长不能大于最长时长';
      });
      return;
    }
    final rule = SmartPlaylistRule(
      genre: _genre.trim(),
      artist: _artist.trim(),
      loved: switch (_lovedFilter) {
        'loved' => true,
        'notLoved' => false,
        _ => null,
      },
      minPlayCount: _minPlayCount > 0 ? _minPlayCount : null,
      playedWithinDays: _playedWithinDays > 0 ? _playedWithinDays : null,
      minDurationMs: _minDurationMinutes > 0
          ? _minDurationMinutes * Duration.millisecondsPerMinute
          : null,
      maxDurationMs: _maxDurationMinutes > 0
          ? _maxDurationMinutes * Duration.millisecondsPerMinute
          : null,
    );
    if (rule.isEmpty) {
      setState(() {
        _nameError = null;
        _formError = '至少设置一个筛选条件';
      });
      return;
    }

    setState(() {
      _saving = true;
      _nameError = null;
      _formError = null;
    });
    try {
      final notifier = ref.read(playlistsProvider.notifier);
      final id = _args.playlistId;
      if (id == null) {
        await notifier.createSmart(name, rule);
      } else {
        await notifier.rename(id, name);
        await notifier.updateRule(id, rule);
      }
      if (!mounted) return;
      TopToast.success(_isEdit ? '已保存规则' : '已创建智能歌单');
      final navigator = Navigator.of(context);
      if (navigator.canPop()) {
        navigator.pop();
        return;
      }
      setState(() => _saving = false);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _formError = '保存失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final genres = ref.watch(smartPlaylistGenresProvider).value ?? const [];
    final artists = ref.watch(smartPlaylistArtistsProvider).value ?? const [];
    final genreOptions = <SelectionOption<String>>[
      const SelectionOption(value: '', label: '不限'),
      for (final genre in genres)
        if (genre.trim().isNotEmpty)
          SelectionOption(value: genre, label: genre),
      if (_genre.isNotEmpty && !genres.contains(_genre))
        SelectionOption(value: _genre, label: _genre),
    ];
    final artistOptions = <SelectionOption<String>>[
      const SelectionOption(value: '', label: '不限'),
      for (final artist in artists)
        if (artist.trim().isNotEmpty)
          SelectionOption(value: artist, label: artist),
      if (_artist.isNotEmpty && !artists.contains(_artist))
        SelectionOption(value: _artist, label: _artist),
    ];

    return Scaffold(
      appBar: AppBar(title: Text(_isEdit ? '编辑智能歌单' : '新建智能歌单')),
      body: ContentFrame(
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            pageBottomPadding(context, ref),
          ),
          children: [
            const SectionHeader('基本信息'),
            GroupCard(
              children: [
                Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: TextField(
                    key: const ValueKey('smart-playlist-name'),
                    controller: _name,
                    textInputAction: TextInputAction.done,
                    decoration: InputDecoration(
                      labelText: '歌单名称',
                      hintText: '例如：夜跑歌单',
                      errorText: _nameError,
                    ),
                    onChanged: (_) {
                      if (_nameError != null) setState(() => _nameError = null);
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.lg),
            const SectionHeader('筛选条件'),
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.xs),
              child: Text(
                '所有启用的条件同时满足（AND），曲目从本地媒体库动态求值。',
                style: TextStyle(
                  fontSize: AppText.compact,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            GroupCard(
              children: [
                SettingsSelect<String>(
                  icon: Icons.category_rounded,
                  title: '流派',
                  current: _genre,
                  options: genreOptions,
                  onChanged: (value) => setState(() => _genre = value),
                ),
                SettingsSelect<String>(
                  icon: Icons.person_rounded,
                  title: '歌手',
                  current: _artist,
                  options: artistOptions,
                  onChanged: (value) => setState(() => _artist = value),
                ),
                SettingsSelect<String>(
                  icon: Icons.favorite_rounded,
                  title: '收藏',
                  current: _lovedFilter,
                  options: const [
                    SelectionOption(value: 'any', label: '不限'),
                    SelectionOption(value: 'loved', label: '已收藏'),
                    SelectionOption(value: 'notLoved', label: '未收藏'),
                  ],
                  onChanged: (value) => setState(() => _lovedFilter = value),
                ),
                StepperSettingItem(
                  icon: Icons.play_circle_outline_rounded,
                  title: '播放次数',
                  subtitle: '至少播放过多少次',
                  value: _minPlayCount.toDouble(),
                  min: 0,
                  max: 999,
                  step: 1,
                  labelOf: (v) => v.round() == 0 ? '不限' : '≥ ${v.round()} 次',
                  onChanged: (v) => setState(() => _minPlayCount = v.round()),
                ),
                SettingsSelect<int>(
                  icon: Icons.history_rounded,
                  title: '最近播放',
                  current: _playedWithinDays,
                  options: const [
                    SelectionOption(value: 0, label: '不限'),
                    SelectionOption(value: 7, label: '近 7 天播放过'),
                    SelectionOption(value: 30, label: '近 30 天播放过'),
                    SelectionOption(value: 90, label: '近 90 天播放过'),
                  ],
                  onChanged: (value) =>
                      setState(() => _playedWithinDays = value),
                ),
                StepperSettingItem(
                  icon: Icons.timer_outlined,
                  title: '最短时长',
                  value: _minDurationMinutes.toDouble(),
                  min: 0,
                  max: 180,
                  step: 1,
                  labelOf: (v) => v.round() == 0 ? '不限' : '≥ ${v.round()} 分钟',
                  onChanged: (v) =>
                      setState(() => _minDurationMinutes = v.round()),
                ),
                StepperSettingItem(
                  icon: Icons.timer_rounded,
                  title: '最长时长',
                  value: _maxDurationMinutes.toDouble(),
                  min: 0,
                  max: 180,
                  step: 1,
                  labelOf: (v) => v.round() == 0 ? '不限' : '≤ ${v.round()} 分钟',
                  onChanged: (v) =>
                      setState(() => _maxDurationMinutes = v.round()),
                ),
              ],
            ),
            if (_formError != null)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.sm),
                child: Text(
                  _formError!,
                  style: TextStyle(
                    fontSize: AppText.rowSubtitle,
                    color: scheme.error,
                  ),
                ),
              ),
            const SizedBox(height: AppSpacing.lg),
            FilledButton.icon(
              key: const ValueKey('smart-playlist-save'),
              onPressed: _saving ? null : _save,
              icon: const Icon(Icons.check_rounded, size: 20),
              label: Text(_saving ? '保存中…' : '保存'),
            ),
          ],
        ),
      ),
    );
  }
}
