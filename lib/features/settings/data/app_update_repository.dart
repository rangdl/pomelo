import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show consolidateHttpClientResponseBytes;

import '../../../shared/app_repository.dart';
import '../domain/app_release.dart';

/// 从 GitHub Release 拉取最新版本信息。
///
/// 只读公共接口，不带 token；请求与解析错误统一转成 [UpdateCheckException]，
/// 消息可直接展示给用户，不把堆栈/异常类名甩到界面上。
class AppUpdateRepository {
  AppUpdateRepository({
    String repository = kPomeloGithubRepo,
    String apiBase = kPomeloGithubApiBase,
    this.connectTimeout = const Duration(seconds: 10),
    this.readTimeout = const Duration(seconds: 15),
  }) : latestReleaseUri = Uri.parse(
         '${apiBase.replaceFirst(RegExp(r'/+$'), '')}'
         '/repos/$repository/releases/latest',
       );

  /// 实际请求的「最新 Release」地址（测试可用本地 mock 覆盖 apiBase）。
  final Uri latestReleaseUri;

  final Duration connectTimeout;
  final Duration readTimeout;

  /// Release 响应体上限：正常只有几 KB，超过按异常处理，避免被超大响应拖住。
  static const int _maxBodyBytes = 512 * 1024;

  Future<AppRelease> fetchLatestRelease() async {
    final (status, body) = await _get(latestReleaseUri);
    if (status == 200) {
      try {
        return parseAppRelease(body);
      } on FormatException {
        throw const UpdateCheckException('更新信息解析失败，请稍后重试');
      }
    }
    switch (status) {
      case 404:
        // GitHub 对「尚未发版」与「私有/不存在仓库」都返回 404，文案覆盖两种情况。
        throw const UpdateCheckException('暂时无法获取最新版本，可能尚未发布或仓库不可访问');
      case 403:
      case 429:
        throw const UpdateCheckException('更新服务请求过于频繁，请稍后再试');
      default:
        throw UpdateCheckException('检查更新失败（HTTP $status）');
    }
  }

  Future<(int, String)> _get(Uri uri) async {
    final client = HttpClient()..connectionTimeout = connectTimeout;
    try {
      final request = await client.getUrl(uri).timeout(connectTimeout);
      request.headers.set(HttpHeaders.userAgentHeader, 'pomelo');
      request.headers.set(
        HttpHeaders.acceptHeader,
        'application/vnd.github+json',
      );
      final response = await request.close().timeout(readTimeout);
      final length = response.contentLength;
      if (length > _maxBodyBytes) {
        throw const UpdateCheckException('更新信息过大，已取消');
      }
      final bytes = await consolidateHttpClientResponseBytes(response)
          .timeout(readTimeout);
      if (bytes.length > _maxBodyBytes) {
        throw const UpdateCheckException('更新信息过大，已取消');
      }
      return (response.statusCode, utf8.decode(bytes, allowMalformed: true));
    } on UpdateCheckException {
      rethrow;
    } on TimeoutException {
      throw const UpdateCheckException('连接更新服务器超时，请检查网络后重试');
    } on HandshakeException {
      throw const UpdateCheckException('无法建立安全连接，请检查网络或系统时间');
    } on SocketException {
      throw const UpdateCheckException('无法连接更新服务器，请检查网络后重试');
    } on HttpException {
      throw const UpdateCheckException('无法连接更新服务器，请检查网络后重试');
    } on IOException {
      throw const UpdateCheckException('检查更新失败，请稍后重试');
    } finally {
      client.close(force: true);
    }
  }
}
