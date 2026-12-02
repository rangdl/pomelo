import '../runtime/pomelo_plugin_runtime.dart';
import 'plugin_source.dart';

/// PM 支持的 API 版本。
const int kPmApiVersion = 1;

/// 14 个方法名，与 docs/plugin-format.md 第 6 节一致。
const List<String> kPmMethods = [
  'search',
  'getMediaSource',
  'getLyric',
  'getMusicInfo',
  'getMusicComments',
  'getTopLists',
  'getTopListDetail',
  'getRecommendSheetTags',
  'getRecommendSheetsByTag',
  'getMusicSheetInfo',
  'getArtistWorks',
  'getAlbumInfo',
  'importMusicSheet',
  'importMusicItem',
];

/// 可选的登录方法名，与 docs/plugin-format.md 6.1 一致。
const List<String> kPmLoginMethods = [
  'loginStart',
  'loginAction',
  'loginPoll',
  'loginLogout',
  'loginRefresh',
];

/// 标准方法与登录方法之外的可选扩展，与 docs/plugin-format.md 6.2 / 6.3 一致。
const List<String> kPmOptionalMethods = ['getRecommend', 'reportPlay'];

const List<String> kPmSearchTypes = ['music', 'sheet', 'artist', 'album'];

final RegExp _idPattern = RegExp(r'^pm\.[a-z0-9]+(\.[a-z0-9-]+)*$');
final RegExp _versionPattern = RegExp(r'^\d+\.\d+\.\d+$');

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

  final String id;
  final String name;
  final String version;
  final int apiVersion;
  final String? minHostVersion;
  final String author;
  final String description;
  final String? homepage;
  final String? icon;
  final String? updateUrl;
  final String? changelogUrl;

  /// 本次版本的更新说明（`update.log`），宿主发现新版本时展示。
  final String? updateLog;
  final List<String> capabilities;
  final List<PluginSource> sources;
  final List<Map<String, dynamic>> settingsSchema;
  final List<Map<String, dynamic>> loginMethods;
  final List<String> searchTypes;
  final String defaultSearchType;

  /// 非致命提示（例如同时写入了 module.exports）。
  final String? warning;

  /// 解析并校验运行时加载结果。[hostVersion] 为空时跳过 `minHostVersion` 检查。
  static PomeloDefinition from(
    PluginLoadResult result, {
    required String hostVersion,
  }) {
    final id = result.id.trim();
    if (!_idPattern.hasMatch(id) || id.length > 64) {
      throw StateError('插件 id 不合法：$id（需为 pm. 开头的反向域名形式）');
    }
    final name = result.platform.trim();
    if (name.isEmpty || name.length > 32) {
      throw StateError('插件 name 不合法：需为 1-32 个字符');
    }
    final version = result.version.trim();
    if (!_versionPattern.hasMatch(version)) {
      throw StateError('插件 version 不合法：$version（需为 x.y.z）');
    }

    final apiVersion = result.apiVersion;
    if (apiVersion != kPmApiVersion) {
      throw StateError('不支持的插件 API 版本：${apiVersion ?? '未声明'}，请升级 Pomelo');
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

    final capabilities = result.capabilities;
    if (capabilities.isEmpty) {
      throw StateError('插件必须声明至少一个能力（capabilities）');
    }
    for (final method in capabilities) {
      if (!kPmMethods.contains(method) &&
          !kPmLoginMethods.contains(method) &&
          !kPmOptionalMethods.contains(method)) {
        throw StateError('未知的能力名：$method');
      }
      if (!result.supportedMethods.contains(method)) {
        throw StateError('能力 $method 已在 capabilities 中声明，但插件未实现该方法');
      }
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
      if (!capabilities.contains('loginStart') ||
          !capabilities.contains('loginPoll')) {
        throw StateError('声明了 login 时必须实现 loginStart 与 loginPoll');
      }
      if (hasActions && !capabilities.contains('loginAction')) {
        throw StateError('登录方式包含动作，必须实现 loginAction');
      }
    } else if (capabilities.any(kPmLoginMethods.contains)) {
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
      id: id,
      name: name,
      version: version,
      apiVersion: apiVersion!,
      minHostVersion: minHost,
      author: result.author,
      description: result.description,
      homepage: result.homepage?.trim(),
      icon: result.icon?.trim(),
      updateUrl: (updateUrl?.isEmpty ?? true) ? null : updateUrl,
      changelogUrl: changelogUrl.isEmpty ? null : changelogUrl,
      updateLog: updateLog.isEmpty ? null : updateLog,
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
