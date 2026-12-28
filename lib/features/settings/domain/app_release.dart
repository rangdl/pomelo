import 'dart:convert';

import '../../../shared/version_compare.dart';

/// 检查更新面向的宿主平台：决定优先给出哪个安装包资产。
enum UpdatePlatform { android, ios, windows, other }

/// Release 里的一个下载资产。
class AppReleaseAsset {
  const AppReleaseAsset({required this.name, required this.downloadUrl});

  final String name;
  final String downloadUrl;
}

/// 从 GitHub Release API 解析出的最新版本信息。
class AppRelease {
  const AppRelease({
    required this.tagName,
    required this.version,
    required this.pageUrl,
    this.title,
    this.notes,
    this.assets = const [],
  });

  /// Release 的原始 tag（如 `v0.17.0`）。
  final String tagName;

  /// 归一化后的版本号（如 `0.17.0`），可直接交给版本比较。
  final String version;

  /// Release 页面地址（GitHub 上的发布页），没有匹配资产时的下载入口。
  final String pageUrl;

  /// Release 标题（没有时为 null）。
  final String? title;

  /// 更新说明（Markdown 原文，空内容归一化为 null）。
  final String? notes;

  final List<AppReleaseAsset> assets;

  /// 是否严格比已安装版本新（相等或更低都不提示更新）。
  bool isNewerThan(String installedVersion) =>
      isNewerVersion(version, installedVersion);

  /// 按平台挑下载地址：优先匹配对应安装包资产，找不到就退回 Release 页面。
  String downloadUrlFor(UpdatePlatform platform) =>
      _pickAsset(platform)?.downloadUrl ?? pageUrl;

  AppReleaseAsset? _pickAsset(UpdatePlatform platform) {
    AppReleaseAsset? first(bool Function(String name) test) {
      for (final asset in assets) {
        if (test(asset.name.toLowerCase())) return asset;
      }
      return null;
    }

    switch (platform) {
      case UpdatePlatform.android:
        // 发版说明里推荐绝大多数设备用 64 位 ARM 包，优先它；再退 32 位，
        // 最后退到任意 apk / 带 android 字样的资产。
        return first((n) => n.contains('android') && n.contains('arm64')) ??
            first((n) => n.endsWith('.apk') && n.contains('arm64')) ??
            first((n) => n.contains('android') && n.contains('armeabi')) ??
            first((n) => n.endsWith('.apk') && n.contains('armeabi')) ??
            first((n) => n.endsWith('.apk')) ??
            first((n) => n.contains('android'));
      case UpdatePlatform.ios:
        return first((n) => n.endsWith('.ipa') && n.contains('ios')) ??
            first((n) => n.endsWith('.ipa')) ??
            first((n) => n.contains('ios'));
      case UpdatePlatform.windows:
        return first((n) => n.endsWith('.zip') && n.contains('windows')) ??
            first((n) => n.endsWith('.zip')) ??
            first((n) => n.contains('windows'));
      case UpdatePlatform.other:
        return null;
    }
  }
}

/// 检查更新失败：消息直接面向用户（中文），不含技术细节。
class UpdateCheckException implements Exception {
  const UpdateCheckException(this.message);

  final String message;

  @override
  String toString() => 'UpdateCheckException: $message';
}

/// 解析 GitHub「获取最新 Release」接口的响应体。
///
/// 字段缺失或类型不符时抛 [FormatException]（由数据层转成用户可读提示）；
/// 单个资产条目损坏只跳过该条目，不影响整体解析。
AppRelease parseAppRelease(String body) {
  final Object? decoded;
  try {
    decoded = jsonDecode(body);
  } on FormatException {
    throw const FormatException('响应不是合法 JSON');
  }
  if (decoded is! Map) {
    throw const FormatException('响应不是 Release 对象');
  }

  final rawTag = decoded['tag_name'];
  final tagName = rawTag is String ? rawTag.trim() : '';
  if (tagName.isEmpty) {
    throw const FormatException('缺少 tag_name');
  }
  final version = _versionFromTag(tagName);
  if (version.isEmpty) {
    throw const FormatException('tag_name 中没有版本号');
  }

  final rawUrl = decoded['html_url'];
  final pageUrl = rawUrl is String ? rawUrl.trim() : '';
  if (!_isHttpUrl(pageUrl)) {
    throw const FormatException('缺少有效的 html_url');
  }

  final rawName = decoded['name'];
  final title = rawName is String && rawName.trim().isNotEmpty
      ? rawName.trim()
      : null;
  final rawBody = decoded['body'];
  final notes = rawBody is String && rawBody.trim().isNotEmpty
      ? rawBody.trim()
      : null;

  final assets = <AppReleaseAsset>[];
  final rawAssets = decoded['assets'];
  if (rawAssets is List) {
    for (final item in rawAssets) {
      if (item is! Map) continue;
      final rawAssetName = item['name'];
      final rawAssetUrl = item['browser_download_url'];
      if (rawAssetName is! String || rawAssetName.trim().isEmpty) continue;
      if (rawAssetUrl is! String || !_isHttpUrl(rawAssetUrl.trim())) continue;
      assets.add(
        AppReleaseAsset(
          name: rawAssetName.trim(),
          downloadUrl: rawAssetUrl.trim(),
        ),
      );
    }
  }

  return AppRelease(
    tagName: tagName,
    version: version,
    pageUrl: pageUrl,
    title: title,
    notes: notes,
    assets: List.unmodifiable(assets),
  );
}

final RegExp _versionPattern = RegExp(r'\d+(?:\.\d+)*');

/// 从 tag 中提取版本号：`v0.17.0` / `release-0.17.0` → `0.17.0`。
String _versionFromTag(String tag) {
  final match = _versionPattern.firstMatch(tag.trim());
  return match?.group(0) ?? '';
}

bool _isHttpUrl(String value) {
  final uri = Uri.tryParse(value);
  return uri != null && (uri.isScheme('http') || uri.isScheme('https'));
}
