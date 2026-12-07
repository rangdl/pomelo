/// 插件加载结果的宿主模型。
///
/// 从 runtime 层移到 domain：它是「插件解析完长什么样」的纯数据描述，
/// 不依赖 QuickJS，也不依赖任何界面。runtime 负责生产它，仓库、校验与
/// 安装预览消费它——依赖方向因此变成 domain ← runtime。
library;

import 'plugin_source.dart';

/// 插件加载结果。
///
/// 宿主只关心这份结果，不区分插件是自有格式还是 LX 脚本——LX 脚本已由兼容层
/// 包装成同形的 `getMediaSource`。
class PluginLoadResult {
  const PluginLoadResult({
    required this.isLxCompat,
    required this.platform,
    required this.version,
    required this.author,
    required this.description,
    required this.supportedMethods,
    this.srcUrl,
    this.sourceKeys = const [],
    this.qualitys = const {},
    this.updateAlert,
    this.supportedSearchTypes = const [],
    this.defaultSearchType = '',
    this.cacheControl = '',
    this.hints = const {},
    this.userVariables = const [],
    this.isPm = false,
    this.format = 'musicfree',
    this.id = '',
    this.apiVersion,
    this.minHostVersion,
    this.permissions = const [],
    this.capabilities = const [],
    this.sources = const [],
    this.settingsSchema = const [],
    this.loginMethods = const [],
    this.homepage,
    this.icon,
    this.update,
    this.warning,
  });

  /// 是否由 LX 兼容层包装而来。
  final bool isLxCompat;

  /// 插件格式：`pm` / `musicfree` / `lx`。
  final String format;

  /// 是否 PM 插件。
  final bool isPm;

  /// PM 声明的 id；其它格式为空。
  final String id;

  /// PM API 版本（三段式，如 `2.0.0`）。
  final String? apiVersion;

  /// PM 最低宿主版本。
  final String? minHostVersion;

  /// PM 向宿主索要的权限（`network` / `cache` / `storage` / `auth`）。
  final List<String> permissions;

  /// PM 向宿主提供的功能分组（`search` / `playback` / ...）。
  final List<String> capabilities;

  /// PM 声明的音源。
  final List<PluginSource> sources;

  /// PM 设置表单 schema。
  final List<Map<String, dynamic>> settingsSchema;

  /// PM 登录方式声明（`login.methods`）。
  final List<Map<String, dynamic>> loginMethods;

  final String? homepage;
  final String? icon;

  /// PM 的 update 声明（`{url, changelogUrl?}`）。
  final Map<dynamic, dynamic>? update;

  /// 非致命提示。
  final String? warning;

  /// 插件身份标识（自有格式=导出 platform，LX=脚本名）。
  final String platform;
  final String version;
  final String author;
  final String description;

  /// 插件实际实现的方法（LX 包装插件固定为 `getMediaSource`）。
  final List<String> supportedMethods;

  /// 更新源地址（自有格式=srcUrl，LX=updateAlert.updateUrl）。
  final String? srcUrl;

  /// 可处理的音源 key 集合：自有格式为 `[platform]`，LX 为其声明的全部源。
  final List<String> sourceKeys;

  /// 音源 key → 该源支持的音质列表（仅 LX 有值）。
  final Map<String, List<String>> qualitys;

  /// LX 脚本上报的更新提示（`{log, updateUrl}`），非空即"有更新"。
  final Map<String, dynamic>? updateAlert;

  /// 插件支持的搜索类型（`music`/`sheet`/`artist`/`album`/`lyric`）。
  ///
  /// 空列表表示「不限制」——与 MusicFree 的语义一致（未声明即全部支持）。
  final List<String> supportedSearchTypes;

  /// 默认搜索类型；为空时回退 `music`。
  final String defaultSearchType;

  /// MusicFree 的缓存控制：`cache` / `no-cache` / `no-store`。
  ///
  /// 空串表示未声明，按宿主默认行为（10 分钟链接缓存）处理。
  final String cacheControl;

  /// 插件声明的操作提示（`{ 方法名: [提示文本] }`），导入前展示。
  final Map<String, List<String>> hints;

  /// 插件声明的用户变量配置（`[{key, name, hint}]`），供设置页渲染表单。
  final List<Map<String, dynamic>> userVariables;

  /// 是否禁用宿主侧的播放链接缓存。
  ///
  /// 与 MusicFree 语义一致：`no-store` 表示链接可复用性差，不要缓存。
  bool get disableLinkCache => cacheControl == 'no-store';

  bool get hasUpdateAlert => updateAlert != null && updateAlert!.isNotEmpty;
}
