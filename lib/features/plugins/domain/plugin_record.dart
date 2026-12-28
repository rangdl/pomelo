import 'plugin_definition.dart';
import 'plugin_source.dart';

/// 插件格式，安装探测时写入，之后只读。
enum PluginFormat {
  pm('pm'),
  musicfree('musicfree'),
  lx('lx');

  const PluginFormat(this.wire);

  final String wire;

  static PluginFormat? fromWire(String? value) {
    for (final f in values) {
      if (f.wire == value) return f;
    }
    return null;
  }
}

/// 插件未声明 `supportedSearchType` 时，UI 默认展示的搜索类型。
const List<String> kDefaultSearchTypes = ['music', 'sheet', 'artist', 'album'];

/// 插件的类型：由脚本初始化时实际走的那条兼容路线决定。
///
/// 有导出方法 → 按 MusicFree 插件运行；没有导出方法但注册了 LX 处理器 /
/// 上报过 inited → 按洛雪音源脚本运行。两者都不算“官方”，官方只是内置预装
/// 的来源，与类型无关。
enum PluginOrigin {
  /// Pomelo 自有格式（pm.definePlugin）。
  pm('PM'),

  /// MusicFree 格式插件（module.exports）。
  musicfree('MusicFree'),

  /// 洛雪音乐助手脚本（经 LX 兼容层运行）。
  lx('LX');

  const PluginOrigin(this.label);

  final String label;

  static PluginOrigin fromName(String? name) => values.firstWhere(
    (o) => o.name == name,
    orElse: () => PluginOrigin.musicfree,
  );
}

/// 解析落库的类型字段。
///
/// 旧版本曾把内置插件存成 `official`，该值已废弃：按 id 前缀（`lx:`）重新
/// 归类，其余视为 MusicFree，下次加载插件时会按实际兼容路线上报覆盖。
PluginOrigin? _originFromStored(String name, {required String? id}) {
  if (name == 'official') {
    return (id ?? '').startsWith('lx:')
        ? PluginOrigin.lx
        : PluginOrigin.musicfree;
  }
  return PluginOrigin.fromName(name);
}

/// 一个已安装的插件（元信息 + 源码 + 启用状态）。
///
/// 宿主不区分插件出身：自有格式插件与经 LX 兼容层包装的脚本都落在同一个模型里，
/// 差异只体现在 [supportedMethods] 与 [sourceKeys] 上。
class PluginRecord {
  PluginRecord({
    required this.id,
    required this.name,
    required this.platform,
    required this.version,
    this.description = '',
    this.author = '',
    this.enabled = true,
    required this.source,
    this.supportedMethods = const [],
    this.sourceKeys = const [],
    this.qualitys = const {},
    this.srcUrl,
    this.updateLog,
    this.allowFallback = false,
    this.disableResolve = false,
    this.origin,
    this.userSourceKeys,
    this.supportedSearchTypes = const [],
    this.defaultSearchType = '',
    this.cacheControl = '',
    this.hints = const {},
    this.userVariables = const {},
    this.userVariableDefs = const [],
    this.format,
    this.apiVersion,
    this.minHostVersion,
    this.permissions = const [],
    this.capabilities = const [],
    this.sources = const [],
    this.settingsSchema = const [],
    this.settings = const {},
    this.loginMethods = const [],
    this.auth,
    this.homepage,
    this.icon,
    this.changelogUrl,
  });

  /// 稳定 id：自有格式用 platform，LX 用 `lx:<脚本名>`。重名时替换而不是新增。
  String id;

  /// 显示名
  String name;

  /// 身份标识（自有格式=导出 platform，LX=脚本名）
  String platform;

  /// 界面展示名：优先用顶层 `name`，历史数据缺失时回退 `platform`。
  String get displayName => name.trim().isNotEmpty ? name : platform;

  String version;
  String description;
  String author;
  bool enabled;

  /// 原始 JS 源码
  String source;

  /// 从实例反射得到的可用方法
  List<String> supportedMethods;

  /// 可处理的音源 key 集合：自有格式为 `[platform]`，LX 为其声明的全部源。
  List<String> sourceKeys;

  /// 音源 key → 该源支持的音质列表（仅 LX 有值）。
  Map<String, List<String>> qualitys;

  /// 更新源地址（自有格式=srcUrl，LX=updateAlert.updateUrl）。
  String? srcUrl;

  /// 已发现的更新说明；非空表示"有更新"。
  String? updateLog;

  /// 是否允许其它插件缺少音源时调用本插件（默认允许）。
  bool allowFallback;

  /// 禁用本插件取链：播放时跳过它的 getMediaSource，直接走同音源兜底。
  bool disableResolve;

  /// 插件出身（官方 / MusicFree / 洛雪）。
  ///
  /// 为空表示老数据：按 id 前缀 `lx:` 识别洛雪，其余视为 MusicFree。
  PluginOrigin? origin;

  /// 用户手动指定的音源 key；非空时覆盖自动推断，插件更新不冲掉。
  List<String>? userSourceKeys;

  /// 插件支持的搜索类型（music/sheet/artist/album/lyric）。
  ///
  /// 空列表表示「不限制」——与 MusicFree 一致：未声明即全部支持。
  List<String> supportedSearchTypes;

  /// 默认搜索类型；为空时回退 music。
  String defaultSearchType;

  /// 插件声明的缓存控制（`cache` / `no-cache` / `no-store`）。
  ///
  /// `no-store` 时不写宿主侧播放链接缓存（链接可复用性差）。
  String cacheControl;

  /// 用户为插件变量填写的值（键 → 值），加载插件时注入 `env.userVariables`。
  Map<String, String> userVariables;

  /// 插件声明的操作提示（`{ 方法名: [提示文本] }`）。
  ///
  /// 官方会在导入歌单/单曲前展示（如咪咕的版权说明、汽水的复制链接方式）。
  Map<String, List<String>> hints;

  /// 插件声明的变量定义（`[{key, name, hint}]`），用于渲染设置表单。
  List<Map<String, dynamic>> userVariableDefs;

  // ---- PM -------------------------------------------------------------

  /// 安装探测写入的格式；老数据为空。
  PluginFormat? format;

  /// PM API 版本（三段式，如 `2.0.0`）。
  String? apiVersion;

  /// PM 最低宿主版本。
  String? minHostVersion;

  /// PM 声明的权限：向宿主索要的资源（`network` / `cache` / `storage` / `auth`）。
  List<String> permissions;

  /// PM 声明的能力：面向用户的功能分组（`search` / `playback` / ...）。
  List<String> capabilities;

  /// PM 音源声明。
  List<PluginSource> sources;

  /// PM 设置表单 schema。
  List<Map<String, dynamic>> settingsSchema;

  /// PM 用户设置值（按 schema 类型存储）。
  Map<String, dynamic> settings;

  /// PM 登录方式声明（`login.methods`）。
  List<Map<String, dynamic>> loginMethods;

  /// 宿主托管的登录凭证：`{ credentials, profile, loggedAt }`；未登录为 null。
  Map<String, dynamic>? auth;

  /// 是否已登录。
  bool get isLoggedIn => auth != null;

  /// 登录凭证本体（注入插件 `ctx.auth`）。
  Map<String, dynamic>? get authCredentials {
    final value = auth?['credentials'];
    return value is Map ? value.cast<String, dynamic>() : null;
  }

  /// 登录资料（昵称/头像/用户 id）。
  Map<String, dynamic>? get authProfile {
    final value = auth?['profile'];
    return value is Map ? value.cast<String, dynamic>() : null;
  }

  String? homepage;
  String? icon;
  String? changelogUrl;

  /// 是否 PM 插件。
  bool get isPm => format == PluginFormat.pm;

  /// 取音源声明；PM 用 [sources]，后续可扩展其它格式。
  PluginSource? sourceOf(String key) {
    for (final s in sources) {
      if (s.key == key) return s;
    }
    return null;
  }

  /// 主源 key（PM 取第一个声明源）。
  String? get primarySourceKey => sources.isNotEmpty ? sources.first.key : null;

  /// 是否禁用宿主侧播放链接缓存。
  bool get disableLinkCache => cacheControl == 'no-store';

  /// 实际可用于 UI 的搜索类型：有声明按声明，没声明给出四种常规类型。
  List<String> get searchableTypes =>
      supportedSearchTypes.isEmpty ? kDefaultSearchTypes : supportedSearchTypes;

  /// 展示用的类型：老数据（含已废弃的“官方”）按 id 前缀就近归类。
  PluginOrigin get displayOrigin {
    if (format == PluginFormat.pm) return PluginOrigin.pm;
    if (origin != null) return origin!;
    if (id.startsWith('lx:')) return PluginOrigin.lx;
    return PluginOrigin.musicfree;
  }

  /// 是否为 LX 兼容脚本。
  bool get isLxCompat =>
      (origin ?? PluginOrigin.musicfree) == PluginOrigin.lx ||
      id.startsWith('lx:');

  /// 本插件能否提供播放链接。
  bool get canProvideMediaSource => supportedMethods.contains('getMediaSource');

  /// 本插件是否声明了 `library` 能力（媒体服务器只读库同步，PM 2.1.0+）。
  ///
  /// 同时要求实际导出 `getLibrary*` 方法之一：老数据或未声明能力但导出了
  /// 方法的插件，以实际导出的方法为准。
  bool get supportsLibrary =>
      capabilities.contains('library') ||
      supportedMethods.any(
        (m) => m.startsWith('getLibrary') && kPmMethods.contains(m),
      );

  /// 插件声明的 API 版本是否被当前宿主兼容（major 一致且 minor 不高于宿主）。
  ///
  /// 无法解析的版本号返回 false（老的非 PM 插件不参与此判断，见 [isPm]）。
  bool get isApiVersionSupported {
    final version = apiVersion?.trim() ?? '';
    final parts = version.split('.').map(int.tryParse).toList();
    if (parts.length != 3 || parts.any((p) => p == null)) return false;
    final host = kPmApiVersion.split('.').map(int.parse).toList();
    if (parts[0] != host[0]) return false;
    if (parts[1]! > host[1]) return false;
    return true;
  }

  /// 是否有待处理的更新。
  bool get hasUpdate => updateLog != null && updateLog!.isNotEmpty;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'platform': platform,
    'version': version,
    'description': description,
    'author': author,
    'enabled': enabled,
    'source': source,
    'supportedMethods': supportedMethods,
    'sourceKeys': sourceKeys,
    'qualitys': qualitys,
    'srcUrl': srcUrl,
    'updateLog': updateLog,
    'allowFallback': allowFallback,
    'disableResolve': disableResolve,
    'origin': origin?.name,
    'userSourceKeys': userSourceKeys,
    'supportedSearchTypes': supportedSearchTypes,
    'defaultSearchType': defaultSearchType,
    'cacheControl': cacheControl,
    'hints': hints,
    'userVariables': userVariables,
    'userVariableDefs': userVariableDefs,
    'format': format?.wire,
    'apiVersion': apiVersion,
    'minHostVersion': minHostVersion,
    'permissions': permissions,
    'capabilities': capabilities,
    'sources': [for (final s in sources) s.toJson()],
    'settingsSchema': settingsSchema,
    'settings': settings,
    'loginMethods': loginMethods,
    'auth': auth,
    'homepage': homepage,
    'icon': icon,
    'changelogUrl': changelogUrl,
  };

  static PluginRecord fromJson(Map<String, dynamic> json) {
    final rawQualitys = json['qualitys'];
    return PluginRecord(
      id: json['id'] as String,
      name: json['name'] as String? ?? '',
      platform: json['platform'] as String? ?? '',
      version: json['version'] as String? ?? '',
      description: json['description'] as String? ?? '',
      author: json['author'] as String? ?? '',
      enabled: json['enabled'] as bool? ?? true,
      source: json['source'] as String? ?? '',
      supportedMethods:
          (json['supportedMethods'] as List?)?.cast<String>() ?? const [],
      sourceKeys: (json['sourceKeys'] as List?)?.cast<String>() ?? const [],
      qualitys: rawQualitys is Map
          ? {
              for (final entry in rawQualitys.entries)
                '${entry.key}': (entry.value as List).map((e) => '$e').toList(),
            }
          : const {},
      srcUrl: json['srcUrl'] as String?,
      updateLog: json['updateLog'] as String?,
      allowFallback: json['allowFallback'] as bool? ?? false,
      disableResolve: json['disableResolve'] as bool? ?? false,
      origin: json['origin'] is String
          ? _originFromStored(
              json['origin'] as String,
              id: json['id'] as String?,
            )
          : null,
      userSourceKeys: (json['userSourceKeys'] as List?)?.cast<String>(),
      supportedSearchTypes:
          (json['supportedSearchTypes'] as List?)?.cast<String>() ?? const [],
      defaultSearchType: json['defaultSearchType'] as String? ?? '',
      cacheControl: json['cacheControl'] as String? ?? '',
      hints:
          (json['hints'] as Map?)?.map(
            (k, v) => MapEntry(
              '$k',
              (v as List?)?.map((e) => '$e').toList() ?? const <String>[],
            ),
          ) ??
          const {},
      userVariables:
          (json['userVariables'] as Map?)?.map(
            (k, v) => MapEntry('$k', '$v'),
          ) ??
          const {},
      userVariableDefs:
          (json['userVariableDefs'] as List?)
              ?.whereType<Map>()
              .map((e) => e.cast<String, dynamic>())
              .toList() ??
          const [],
      format: PluginFormat.fromWire(json['format'] as String?),
      apiVersion: json['apiVersion'] == null
          ? null
          : '${json['apiVersion']}'.trim(),
      minHostVersion: json['minHostVersion'] as String?,
      permissions: (json['permissions'] as List?)?.cast<String>() ?? const [],
      capabilities: (json['capabilities'] as List?)?.cast<String>() ?? const [],
      sources:
          (json['sources'] as List?)
              ?.map(PluginSource.fromJson)
              .whereType<PluginSource>()
              .toList() ??
          const [],
      settingsSchema:
          (json['settingsSchema'] as List?)
              ?.whereType<Map>()
              .map((e) => e.cast<String, dynamic>())
              .toList() ??
          const [],
      settings: (json['settings'] as Map?)?.cast<String, dynamic>() ?? const {},
      loginMethods:
          (json['loginMethods'] as List?)
              ?.whereType<Map>()
              .map((e) => e.cast<String, dynamic>())
              .toList() ??
          const [],
      auth: (json['auth'] as Map?)?.cast<String, dynamic>(),
      homepage: json['homepage'] as String?,
      icon: json['icon'] as String?,
      changelogUrl: json['changelogUrl'] as String?,
    );
  }
}
