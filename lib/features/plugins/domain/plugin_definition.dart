import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'plugin_load_result.dart';
import 'plugin_source.dart';

/// PM 支持的插件 API 版本（三段式）。
///
/// 与宿主 App 版本无关：宿主在同一个 major 内向后兼容，插件声明更高的
/// minor 时要求升级 App，patch 位宿主忽略。
const String kPmApiVersion = '2.0.0';

/// 权限：插件**向宿主索要**的资源。安装时展示，运行时按声明放行。
///
/// - `network`：发起 HTTP 请求（`ctx.http`）
/// - `cache`：读写运行时缓存（`ctx.cache`，闲置即失效，不跨重启）
/// - `storage`：读写持久化存储（`ctx.storage`，跨重启保留，有配额）
/// - `auth`：读取登录凭据（`ctx.auth`）
const List<String> kPmPermissions = ['network', 'cache', 'storage', 'auth'];

/// 能力：插件**向宿主提供**的功能分组，每组对应若干方法。
///
/// 这是面向用户与 UI 的粗粒度概括（搜索、取链、歌词……），安装预览按它分组展示。
/// 组内方法实现任意一个即可声明该能力；`login` 例外，必须实现
/// `loginStart` 与 `loginPoll`（见 6.1 节）。
const Map<String, List<String>> kPmCapabilities = {
  'search': ['search'],
  'playback': ['getMediaSource'],
  'lyric': ['getLyric'],
  'trackInfo': ['getMusicInfo'],
  'comment': ['getMusicComments'],
  'toplist': ['getTopLists', 'getTopListDetail'],
  'sheet': [
    'getRecommendSheetTags',
    'getRecommendSheetsByTag',
    'getMusicSheetInfo',
  ],
  'recommend': ['getRecommend'],
  'artist': ['getArtistWorks'],
  'album': ['getAlbumInfo'],
  'import': ['importMusicSheet', 'importMusicItem'],
  'login': [
    'loginStart',
    'loginAction',
    'loginPoll',
    'loginLogout',
    'loginRefresh',
  ],
  'report': ['reportPlay'],
};

/// 所有方法名，即 [kPmCapabilities] 的并集，与规范第 6 节一致。
final List<String> kPmMethods = {
  for (final methods in kPmCapabilities.values) ...methods,
}.toList();

/// 可选的登录方法名，与规范 6.1 一致。
const List<String> kPmLoginMethods = [
  'loginStart',
  'loginAction',
  'loginPoll',
  'loginLogout',
  'loginRefresh',
];

/// 标准方法与登录方法之外的可选扩展，与规范 6.2 / 6.3 一致。
const List<String> kPmOptionalMethods = ['getRecommend', 'reportPlay'];

/// 允许的搜索类型。
///
/// `lyric` 不是「搜歌」而是「按歌名+歌手搜歌词版本」，返回
/// [LyricCandidate] 列表，供播放页的「选择歌词」弹窗使用。
const List<String> kPmSearchTypes = [
  'music',
  'sheet',
  'artist',
  'album',
  'lyric',
];

final RegExp _versionPattern = RegExp(r'^\d+\.\d+\.\d+$');

/// 插件身份：`name:author` 的 SHA-1 前 8 位，前缀 `pm.`。
///
/// 身份不再由插件自报：任何脚本都能自称 `pm.source.kg` 顶掉官方插件，
/// 也无法阻止两个作者用同一个 id 互相覆盖。改由名字与作者共同决定后，
/// 插件改名或换作者即视为另一个插件。
String pmPluginId(String name, String author) {
  final digest = sha1.convert(utf8.encode('$name:$author')).toString();
  return 'pm.${digest.substring(0, 8)}';
}

/// 校验并承载 PM 插件声明。
///
/// 校验顺序与规范第 4.3 节一致，任一步失败抛 [StateError]，文案直接展示给用户。
class PomeloDefinition {
  const PomeloDefinition({
    required this.id,
    required this.name,
    required this.version,
    required this.apiVersion,
    required this.author,
    required this.description,
    required this.permissions,
    required this.capabilities,
    required this.sources,
    required this.settingsSchema,
    this.loginMethods = const [],
    this.minHostVersion,
    this.homepage,
    this.icon,
    this.updateUrl,
    this.changelogUrl,
    this.updateLog,
    this.searchTypes = const [],
    this.defaultSearchType = 'music',
    this.warning,
  });

  /// 由 [name] 与 [author] 推导，见 [pmPluginId]。
  final String id;
  final String name;
  final String version;

  /// 三段式 API 版本，如 `2.0.0`。
  final String apiVersion;
  final String? minHostVersion;
  final String author;
  final String description;
  final String? homepage;
  final String? icon;
  final String? updateUrl;
  final String? changelogUrl;

  /// 本次版本的更新说明（`update.log`），宿主发现新版本时展示。
  final String? updateLog;

  /// 向宿主索要的资源，见 [kPmPermissions]。
  final List<String> permissions;

  /// 向宿主提供的功能分组，见 [kPmCapabilities]。
  final List<String> capabilities;

  final List<PluginSource> sources;
  final List<Map<String, dynamic>> settingsSchema;
  final List<Map<String, dynamic>> loginMethods;
  final List<String> searchTypes;
  final String defaultSearchType;

  /// 非致命提示（例如同时写入了 module.exports）。
  final String? warning;

  /// 能力对应的实际方法名，用于安装预览与详情页展示。
  List<String> methodsOf(String capability) =>
      kPmCapabilities[capability] ?? const [];

  /// 解析并校验运行时加载结果。[hostVersion] 为空时跳过 `minHostVersion` 检查。
  static PomeloDefinition from(
    PluginLoadResult result, {
    required String hostVersion,
  }) {
    final name = result.platform.trim();
    if (name.isEmpty || name.length > 32) {
      throw StateError('插件 name 不合法：需为 1-32 个字符');
    }
    final author = result.author.trim();
    if (author.isEmpty) {
      throw StateError('插件必须声明 author');
    }

    final version = result.version.trim();
    if (!_versionPattern.hasMatch(version)) {
      throw StateError('插件 version 不合法：$version（需为 x.y.z）');
    }

    // API 版本：三段式，major 必须与宿主一致；minor 高于宿主说明插件比 App 新。
    final apiVersion = result.apiVersion?.trim() ?? '';
    if (!_versionPattern.hasMatch(apiVersion)) {
      throw StateError(
        '插件 apiVersion 必须是三段式版本号（如 $kPmApiVersion），当前：'
        '${apiVersion.isEmpty ? '未声明' : apiVersion}',
      );
    }
    final pluginParts = apiVersion.split('.').map(int.parse).toList();
    final hostParts = kPmApiVersion.split('.').map(int.parse).toList();
    if (pluginParts[0] != hostParts[0]) {
      throw StateError(
        '不支持的插件 API 版本：$apiVersion（宿主支持 $kPmApiVersion），请升级 Pomelo',
      );
    }
    if (pluginParts[1] > hostParts[1]) {
      throw StateError(
        '该插件需要 Pomelo API ≥ $apiVersion，当前 $kPmApiVersion，请升级 App',
      );
    }

    final minHost = result.minHostVersion?.trim();
    if (minHost != null &&
        minHost.isNotEmpty &&
        hostVersion.trim().isNotEmpty) {
      if (!_versionAtLeast(hostVersion.trim(), minHost)) {
        throw StateError('该插件要求 Pomelo ≥ $minHost，当前版本 $hostVersion');
      }
    }

    final sources = result.sources;
    if (sources.isEmpty) {
      throw StateError('插件必须声明至少一个音源（sources）');
    }
    final seen = <String>{};
    for (final source in sources) {
      if (source.key.trim().isEmpty) {
        throw StateError('音源 key 不能为空');
      }
      if (!seen.add(source.key)) {
        throw StateError('音源 key 重复：${source.key}');
      }
    }

    // 权限：只允许已知资源名，重复项去重。
    final permissions = <String>[];
    for (final permission in result.permissions) {
      final key = permission.trim();
      if (key.isEmpty) continue;
      if (!kPmPermissions.contains(key)) {
        throw StateError('未知的权限名：$key（只允许 ${kPmPermissions.join(' / ')}）');
      }
      if (!permissions.contains(key)) permissions.add(key);
    }

    // 能力：只允许已知分组名，且组内至少有一个方法真实导出。
    final capabilities = <String>[];
    for (final capability in result.capabilities) {
      final key = capability.trim();
      if (key.isEmpty) continue;
      final methods = kPmCapabilities[key];
      if (methods == null) {
        throw StateError(
          '未知的能力名：$key（只允许 ${kPmCapabilities.keys.join(' / ')}）',
        );
      }
      if (capabilities.contains(key)) continue;
      if (!methods.any(result.supportedMethods.contains)) {
        throw StateError('能力 $key 需要实现 ${methods.join(' / ')} 之一，但插件未导出');
      }
      if (key == 'login' &&
          !(result.supportedMethods.contains('loginStart') &&
              result.supportedMethods.contains('loginPoll'))) {
        throw StateError('登录能力必须实现 loginStart 与 loginPoll');
      }
      capabilities.add(key);
    }
    if (capabilities.isEmpty) {
      throw StateError('插件必须声明至少一个能力（capabilities）');
    }

    final loginMethods = result.loginMethods;
    if (loginMethods.isNotEmpty) {
      final loginIds = <String>{};
      var hasActions = false;
      for (final method in loginMethods) {
        final loginId = '${method['id'] ?? ''}'.trim();
        final type = '${method['type'] ?? ''}'.trim();
        if (loginId.isEmpty) throw StateError('登录方式缺少 id');
        if (!loginIds.add(loginId)) {
          throw StateError('登录方式 id 重复：$loginId');
        }
        if (!const ['qr', 'form', 'oauth'].contains(type)) {
          throw StateError('未知的登录类型：$type');
        }
        if (type != 'qr' &&
            (method['fields'] is! List || (method['fields'] as List).isEmpty)) {
          throw StateError('登录方式 $loginId 缺少 fields');
        }
        if (method['actions'] is List &&
            (method['actions'] as List).isNotEmpty) {
          hasActions = true;
        }
      }
      if (!capabilities.contains('login')) {
        throw StateError('声明了 login 时必须声明 login 能力');
      }
      if (hasActions && !result.supportedMethods.contains('loginAction')) {
        throw StateError('登录方式包含动作，必须实现 loginAction');
      }
    } else if (capabilities.contains('login')) {
      throw StateError('声明了登录能力，但未提供 login.methods');
    }

    final searchTypes = result.supportedSearchTypes;
    for (final type in searchTypes) {
      if (!kPmSearchTypes.contains(type)) {
        throw StateError('未知的搜索类型：$type');
      }
    }
    final defaultSearchType = result.defaultSearchType.trim().isEmpty
        ? 'music'
        : result.defaultSearchType.trim();
    if (searchTypes.isNotEmpty && !searchTypes.contains(defaultSearchType)) {
      throw StateError('默认搜索类型 $defaultSearchType 不在 searchTypes 内');
    }

    final update = result.update;
    final updateUrl = result.srcUrl?.trim();
    final changelogUrl = update is Map
        ? '${update['changelogUrl'] ?? ''}'.trim()
        : '';
    final updateLog = update is Map ? '${update['log'] ?? ''}'.trim() : '';

    return PomeloDefinition(
      id: pmPluginId(name, author),
      name: name,
      version: version,
      apiVersion: apiVersion,
      minHostVersion: minHost,
      author: author,
      description: result.description,
      homepage: result.homepage?.trim(),
      icon: result.icon?.trim(),
      updateUrl: (updateUrl?.isEmpty ?? true) ? null : updateUrl,
      changelogUrl: changelogUrl.isEmpty ? null : changelogUrl,
      updateLog: updateLog.isEmpty ? null : updateLog,
      permissions: permissions,
      capabilities: capabilities,
      sources: sources,
      settingsSchema: result.settingsSchema,
      loginMethods: loginMethods,
      searchTypes: searchTypes,
      defaultSearchType: defaultSearchType,
      warning: result.warning,
    );
  }

  /// 逐段数字比较：[current] 是否 ≥ [required]。
  static bool _versionAtLeast(String current, String required) {
    final a = current.split(RegExp(r'[.-]'));
    final b = required.split(RegExp(r'[.-]'));
    final len = a.length > b.length ? a.length : b.length;
    for (var i = 0; i < len; i++) {
      final x = i < a.length ? (int.tryParse(a[i]) ?? 0) : 0;
      final y = i < b.length ? (int.tryParse(b[i]) ?? 0) : 0;
      if (x != y) return x > y;
    }
    return true;
  }

  /// 按 schema 合并已有设置：同 key 且类型兼容保留旧值，否则回退默认值。
  static Map<String, dynamic> mergeSettings(
    Map<String, dynamic> old,
    List<Map<String, dynamic>> schema,
  ) {
    final next = <String, dynamic>{};
    for (final item in schema) {
      final key = item['key'];
      if (key is! String || key.isEmpty) continue;
      if (old.containsKey(key) && _valueFits(item['type'], old[key])) {
        next[key] = old[key];
      } else if (item.containsKey('default')) {
        next[key] = item['default'];
      }
    }
    return next;
  }

  /// 校验并转型用户提交的设置值。
  static Map<String, dynamic> sanitizeSettings(
    List<Map<String, dynamic>> schema,
    Map<String, dynamic> input,
  ) {
    final out = <String, dynamic>{};
    for (final item in schema) {
      final key = item['key'];
      if (key is! String || key.isEmpty) continue;
      final type = item['type'];
      final value = input[key];
      final label = '${item['label'] ?? key}';

      if (value == null || (value is String && value.trim().isEmpty)) {
        if (item['required'] == true) {
          throw StateError('请填写「$label」');
        }
        if (item.containsKey('default')) out[key] = item['default'];
        continue;
      }

      switch (type) {
        case 'number':
          final n = value is num ? value : num.tryParse('$value');
          if (n == null) throw StateError('「$label」必须是数字');
          final min = item['min'];
          final max = item['max'];
          if (min is num && n < min) throw StateError('「$label」不能小于 $min');
          if (max is num && n > max) throw StateError('「$label」不能大于 $max');
          out[key] = n;
          break;
        case 'boolean':
          if (value is bool) {
            out[key] = value;
          } else {
            out[key] = '$value' == 'true' || '$value' == '1';
          }
          break;
        case 'select':
          final options = (item['options'] as List?)?.map((e) => '$e').toList();
          if (options != null && !options.contains('$value')) {
            throw StateError('「$label」的值不在可选范围内');
          }
          out[key] = '$value';
          break;
        default:
          out[key] = '$value';
      }
    }
    return out;
  }

  static bool _valueFits(dynamic type, dynamic value) {
    if (value == null) return false;
    switch (type) {
      case 'number':
        return value is num;
      case 'boolean':
        return value is bool;
      case 'string':
      case 'secret':
      case 'select':
        return value is String;
      default:
        return true;
    }
  }
}
