import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track.dart';
import '../domain/plugin_record.dart';
import 'plugin_providers.dart';

/// 插件能力的完整清单（顺序即能力页的展示顺序）。
///
/// 与 MusicFree 官方方法集对齐，并包含宿主扩展；`method` 是插件里实际导出
/// 的函数名，能力页据此判断「支持 / 不支持」。
const List<({String method, String label, String desc})> kPluginAbilities = [
  (method: 'search', label: '搜索歌曲', desc: '按关键字搜索单曲 / 歌单 / 歌手 / 专辑'),
  (method: 'getMediaSource', label: '获取播放链接', desc: '解析可直接播放的地址（含请求头）'),
  (method: 'getLyric', label: '获取歌词', desc: '返回 LRC 歌词，可带翻译'),
  (method: 'getTopLists', label: '榜单列表', desc: '提供各平台排行榜入口'),
  (method: 'getTopListDetail', label: '榜单详情', desc: '展开某个榜单的歌曲'),
  (method: 'getRecommend', label: '首页推荐', desc: '提供每日推荐 / 最近收听等个性化入口'),
  (method: 'getRecommendSheetTags', label: '歌单标签', desc: '提供推荐歌单的分类标签'),
  (method: 'getRecommendSheetsByTag', label: '推荐歌单', desc: '按标签分页拉取推荐歌单'),
  (method: 'getMusicSheetInfo', label: '歌单详情', desc: '展开歌单曲目'),
  (method: 'importMusicSheet', label: '导入歌单', desc: '从分享链接导入歌单'),
  (method: 'importMusicItem', label: '导入单曲', desc: '从分享链接导入单曲'),
  (method: 'getArtistWorks', label: '歌手作品', desc: '按歌手查歌曲 / 专辑'),
  (method: 'getAlbumInfo', label: '专辑详情', desc: '展开专辑曲目'),
  (method: 'getMusicInfo', label: '歌曲详情', desc: '补全单曲元信息'),
  (method: 'getMusicComments', label: '歌曲评论', desc: '分页拉取评论列表'),
  (method: 'reportPlay', label: '播放上报', desc: '播放时向平台上报收听记录（最近收听 / 播放量）'),
];

/// 方法名 → 中文能力名（详情页等按需查表）。
///
/// 除标准能力外还覆盖 PM 的登录方法，避免它们作为「自定义方法」丢失说明。
final Map<String, String> kPluginAbilityNames = {
  for (final a in kPluginAbilities) a.method: a.label,
  'loginStart': '发起登录',
  'loginAction': '登录操作',
  'loginPoll': '查询登录状态',
  'loginLogout': '退出登录',
  'loginRefresh': '刷新登录凭证',
};

/// 方法名 → 能力描述（能力清单中不在标准目录里的方法用这里兜底）。
final Map<String, String> kPluginAbilityDescs = {
  for (final a in kPluginAbilities) a.method: a.desc,
  'loginStart': '扫码 / 表单登录入口',
  'loginAction': '提交验证码、密码等登录动作',
  'loginPoll': '轮询扫码或验证结果',
  'loginLogout': '退出并清除宿主托管的凭证',
  'loginRefresh': '凭证过期时由宿主自动续期',
};

/// 权限（PM 的 `permissions` 声明）→ 中文名与说明。
///
/// 权限是插件向宿主索要的资源，与 [kCapabilityLabels] 的功能分组是两回事。
const Map<String, ({String label, String desc})> kPermissionLabels = {
  'network': (label: '网络请求', desc: '向第三方接口发起 HTTP 请求'),
  'cache': (label: '运行时缓存', desc: '读写内存缓存，闲置后失效，不跨重启'),
  'storage': (label: '持久化存储', desc: '跨重启保存数据，有容量上限'),
  'auth': (label: '登录凭据', desc: '读取宿主托管的登录凭证'),
};

/// 能力（PM 的 `capabilities` 声明）→ 中文名。
///
/// 能力是插件向宿主提供的功能分组，一个分组对应 [kPluginAbilities] 里的若干方法。
const Map<String, String> kCapabilityLabels = {
  'search': '搜索',
  'playback': '取链播放',
  'lyric': '歌词',
  'trackInfo': '歌曲详情',
  'comment': '评论',
  'toplist': '榜单',
  'sheet': '歌单',
  'recommend': '推荐',
  'artist': '歌手',
  'album': '专辑',
  'import': '导入',
  'login': '登录',
  'report': '播放上报',
};

/// 权限名 → 中文名；未知权限原样返回，避免新增项在 UI 里消失。
String permissionLabel(String key) => kPermissionLabels[key]?.label ?? key;

/// 能力分组名 → 中文名；未知分组原样返回。
String capabilityLabel(String key) => kCapabilityLabels[key] ?? key;

/// 单条能力的探测结果。
class AbilityCheck {
  const AbilityCheck({required this.ability, required this.ok, this.detail});

  final String ability;
  final bool ok;
  final String? detail;
}

/// 某个插件的完整检查结果。
class PluginCheckReport {
  const PluginCheckReport({required this.pluginId, required this.results});

  final String pluginId;
  final List<AbilityCheck> results;

  int get passed => results.where((r) => r.ok).length;
  int get total => results.length;
}

/// 正在执行的检查（按插件 id 记录进度，避免整页闪烁）。
class CheckingPluginsNotifier extends Notifier<Set<String>> {
  @override
  Set<String> build() => const {};

  void add(String id) => state = {...state, id};

  void remove(String id) => state = {...state}..remove(id);
}

final checkingPluginsProvider =
    NotifierProvider<CheckingPluginsNotifier, Set<String>>(
      CheckingPluginsNotifier.new,
    );

/// 最近一次检查结果（仅内存，不落盘）。
class PluginCheckResultsNotifier
    extends Notifier<Map<String, PluginCheckReport>> {
  @override
  Map<String, PluginCheckReport> build() => const {};

  void put(PluginCheckReport report) =>
      state = {...state, report.pluginId: report};

  void clear(String pluginId) {
    final next = {...state}..remove(pluginId);
    state = next;
  }
}

final pluginCheckResultsProvider =
    NotifierProvider<
      PluginCheckResultsNotifier,
      Map<String, PluginCheckReport>
    >(PluginCheckResultsNotifier.new);

/// 对一个插件做能力探测。
///
/// 只做「安全」的探测：搜索、榜单、歌词、详情、评论等只读接口。
/// **不会**主动取播放链接——那会真的请求音乐平台且有风控风险，
/// 需要用户单独点「测试取链」。
class PluginChecker {
  PluginChecker(this._ref);

  final Ref _ref;

  Future<PluginCheckReport> run(
    PluginRecord plugin, {
    bool includeMedia = false,
  }) async {
    final results = <AbilityCheck>[];
    // 探测整体限时：单个插件卡住时不能让「检查」永远转圈。
    final rt = await _ref
        .read(pluginRuntimeProvider(plugin.id).future)
        .timeout(
          const Duration(seconds: 20),
          onTimeout: () => throw StateError('插件运行时启动超时'),
        );

    // 探测用的曲目：先搜一首，后续能力都基于它。
    Track? probeTrack;
    if (plugin.supportedMethods.contains('search')) {
      final sw = Stopwatch()..start();
      try {
        final res = await rt.search('周杰伦', page: 1);
        final tracks = res.data.whereType<Track>().toList();
        probeTrack = tracks.isEmpty ? null : tracks.first;
        results.add(
          AbilityCheck(
            ability: 'search',
            ok: probeTrack != null,
            detail: probeTrack == null
                ? '搜索无结果'
                : '${sw.elapsedMilliseconds}ms',
          ),
        );
      } catch (e) {
        results.add(AbilityCheck(ability: 'search', ok: false, detail: '$e'));
      }
    }

    if (plugin.supportedMethods.contains('getTopLists')) {
      final sw = Stopwatch()..start();
      try {
        final groups = await rt.getTopLists();
        final count = groups.fold<int>(
          0,
          (sum, group) => sum + group.items.length,
        );
        results.add(
          AbilityCheck(
            ability: 'getTopLists',
            ok: count > 0,
            detail: count == 0
                ? '返回空列表'
                : '$count 个 · ${sw.elapsedMilliseconds}ms',
          ),
        );
      } catch (e) {
        results.add(
          AbilityCheck(ability: 'getTopLists', ok: false, detail: '$e'),
        );
      }
    }

    if (plugin.supportedMethods.contains('getRecommend')) {
      final sw = Stopwatch()..start();
      try {
        final groups = await rt.getRecommend();
        final count = groups.fold<int>(0, (n, g) => n + g.items.length);
        results.add(
          AbilityCheck(
            ability: 'getRecommend',
            ok: groups.isNotEmpty,
            detail: groups.isEmpty
                ? '返回空列表'
                : '${groups.length} 组 / $count 项 · ${sw.elapsedMilliseconds}ms',
          ),
        );
      } catch (e) {
        results.add(
          AbilityCheck(ability: 'getRecommend', ok: false, detail: '$e'),
        );
      }
    }

    if (probeTrack != null) {
      if (plugin.supportedMethods.contains('getLyric')) {
        try {
          final lyric = await rt.getLyric(
            probeTrack,
            sourceKey: probeTrack.sourceKey,
            timeout: const Duration(seconds: 30),
          );
          final hasLyric = lyric != null && !lyric.isEmpty;
          results.add(
            AbilityCheck(
              ability: 'getLyric',
              ok: hasLyric,
              detail: !hasLyric
                  ? '无歌词'
                  : ((lyric.translation?.isNotEmpty ?? false)
                        ? '正常（含翻译）'
                        : '正常'),
            ),
          );
        } catch (e) {
          results.add(
            AbilityCheck(ability: 'getLyric', ok: false, detail: '$e'),
          );
        }
      }
      if (plugin.supportedMethods.contains('getMusicInfo')) {
        try {
          final info = await rt.getMusicInfo(probeTrack);
          results.add(
            AbilityCheck(
              ability: 'getMusicInfo',
              ok: info != null,
              detail: info == null ? '无数据' : '正常',
            ),
          );
        } catch (e) {
          results.add(
            AbilityCheck(ability: 'getMusicInfo', ok: false, detail: '$e'),
          );
        }
      }
      if (plugin.supportedMethods.contains('getMusicComments')) {
        try {
          final comments = await rt.getMusicComments(probeTrack, page: 1);
          results.add(
            AbilityCheck(
              ability: 'getMusicComments',
              ok: comments.data.isNotEmpty,
              detail: comments.data.isEmpty
                  ? '暂无评论'
                  : '${comments.data.length} 条',
            ),
          );
        } catch (e) {
          results.add(
            AbilityCheck(ability: 'getMusicComments', ok: false, detail: '$e'),
          );
        }
      }
    }

    // 取链探测可能慢且会打真实接口，只在用户显式要求时执行。
    if (includeMedia && probeTrack != null) {
      final sw = Stopwatch()..start();
      try {
        final source = await rt.getMediaSource(
          probeTrack,
          '320k',
          sourceKey: probeTrack.sourceKey,
        );
        final url = source?.url ?? '';
        final quality = source?.quality ?? '';
        final hasUa = source?.headers.keys.any(
          (k) => k.toLowerCase() == 'user-agent',
        );
        final notes = <String>[
          if (hasUa == true) 'UA',
          if (quality.isNotEmpty) '音质 $quality',
        ];
        results.add(
          AbilityCheck(
            ability: 'getMediaSource',
            ok: url.isNotEmpty,
            detail: url.isEmpty
                ? '未返回地址'
                : notes.isEmpty
                ? '${sw.elapsedMilliseconds}ms'
                : '${sw.elapsedMilliseconds}ms · ${notes.join(' · ')}',
          ),
        );
      } catch (e) {
        results.add(
          AbilityCheck(ability: 'getMediaSource', ok: false, detail: '$e'),
        );
      }
    }

    AppLogger.instance.info(
      LogModule.plugin,
      '能力检查完成',
      fields: {
        'plugin': plugin.platform,
        'passed': '${results.where((r) => r.ok).length}',
        'total': '${results.length}',
      },
    );

    return PluginCheckReport(pluginId: plugin.id, results: results);
  }
}

final pluginCheckerProvider = Provider<PluginChecker>(PluginChecker.new);
