import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/settings/domain/app_release.dart';

String _releaseJson({
  String tag = 'v0.17.0',
  String name = 'Pomelo 0.17.0',
  String? body = '## 更新内容\n- 修复若干问题',
  String htmlUrl = 'https://github.com/rangdl/pomelo/releases/tag/v0.17.0',
  Object? assets,
}) {
  return jsonEncode({
    'tag_name': tag,
    'name': name,
    'body': body,
    'html_url': htmlUrl,
    'assets':
        assets ??
        [
          {
            'name': 'pomelo-android-arm64-v8a.apk',
            'browser_download_url':
                'https://example.com/downloads/pomelo-android-arm64-v8a.apk',
          },
          {
            'name': 'pomelo-android-armeabi-v7a.apk',
            'browser_download_url':
                'https://example.com/downloads/pomelo-android-armeabi-v7a.apk',
          },
          {
            'name': 'pomelo-ios-unsigned.ipa',
            'browser_download_url':
                'https://example.com/downloads/pomelo-ios-unsigned.ipa',
          },
          {
            'name': 'pomelo-windows.zip',
            'browser_download_url':
                'https://example.com/downloads/pomelo-windows.zip',
          },
        ],
  });
}

void main() {
  group('parseAppRelease', () {
    test('解析完整 Release 响应', () {
      final release = parseAppRelease(_releaseJson());
      expect(release.tagName, 'v0.17.0');
      expect(release.version, '0.17.0');
      expect(release.title, 'Pomelo 0.17.0');
      expect(release.notes, '## 更新内容\n- 修复若干问题');
      expect(
        release.pageUrl,
        'https://github.com/rangdl/pomelo/releases/tag/v0.17.0',
      );
      expect(release.assets, hasLength(4));
    });

    test('tag 带前缀也能提取出版本号', () {
      expect(parseAppRelease(_releaseJson(tag: '0.17.0')).version, '0.17.0');
      expect(
        parseAppRelease(_releaseJson(tag: 'V1.2.3-beta.1')).version,
        '1.2.3',
      );
      expect(
        parseAppRelease(_releaseJson(tag: 'release-2.0.0')).version,
        '2.0.0',
      );
    });

    test('更新说明为空时归一化为 null', () {
      expect(parseAppRelease(_releaseJson(body: '   ')).notes, isNull);
      expect(parseAppRelease(_releaseJson(body: null)).notes, isNull);
    });

    test('标题为空时归一化为 null', () {
      expect(parseAppRelease(_releaseJson(name: '  ')).title, isNull);
    });

    test('损坏的资产条目只跳过，不影响其它字段', () {
      final release = parseAppRelease(
        _releaseJson(
          assets: [
            {
              'name': 'ok.apk',
              'browser_download_url': 'https://example.com/a.apk',
            },
            {'name': '', 'browser_download_url': 'https://example.com/b.apk'},
            {'name': 'bad-url.apk', 'browser_download_url': 'ftp://x'},
            'not-a-map',
            {'name': 'no-url.apk'},
          ],
        ),
      );
      expect(release.assets, hasLength(1));
      expect(release.assets.single.name, 'ok.apk');
    });

    test('非法响应抛 FormatException', () {
      expect(() => parseAppRelease('not json'), throwsFormatException);
      expect(() => parseAppRelease('[]'), throwsFormatException);
      expect(() => parseAppRelease('{}'), throwsFormatException);
      expect(
        () => parseAppRelease(_releaseJson(tag: 'latest')),
        throwsFormatException,
      );
      expect(
        () => parseAppRelease(_releaseJson(htmlUrl: 'javascript:alert(1)')),
        throwsFormatException,
      );
    });
  });

  group('版本比较', () {
    test('只有严格更新的版本才算有更新', () {
      final release = parseAppRelease(_releaseJson(tag: 'v0.17.0'));
      expect(release.isNewerThan('0.16.1'), isTrue);
      expect(release.isNewerThan('0.17.0'), isFalse);
      expect(release.isNewerThan('0.18.0'), isFalse);
      expect(release.isNewerThan('0.17.0+99'), isFalse);
    });

    test('逐段数字比较而不是字符串比较', () {
      final release = parseAppRelease(_releaseJson(tag: 'v0.10.0'));
      expect(release.isNewerThan('0.9.9'), isTrue);
    });
  });

  group('按平台挑下载地址', () {
    final release = parseAppRelease(_releaseJson());

    test('Android 优先 64 位 ARM 安装包', () {
      expect(
        release.downloadUrlFor(UpdatePlatform.android),
        'https://example.com/downloads/pomelo-android-arm64-v8a.apk',
      );
    });

    test('iOS 选 ipa，Windows 选 zip', () {
      expect(
        release.downloadUrlFor(UpdatePlatform.ios),
        'https://example.com/downloads/pomelo-ios-unsigned.ipa',
      );
      expect(
        release.downloadUrlFor(UpdatePlatform.windows),
        'https://example.com/downloads/pomelo-windows.zip',
      );
    });

    test('其它平台退回 Release 页面', () {
      expect(release.downloadUrlFor(UpdatePlatform.other), release.pageUrl);
    });

    test('没有匹配资产时退回 Release 页面', () {
      final noAssets = parseAppRelease(_releaseJson(assets: const []));
      expect(noAssets.downloadUrlFor(UpdatePlatform.android), noAssets.pageUrl);
      expect(noAssets.downloadUrlFor(UpdatePlatform.ios), noAssets.pageUrl);
      expect(noAssets.downloadUrlFor(UpdatePlatform.windows), noAssets.pageUrl);
    });

    test('只有 32 位包时 Android 退回 32 位包', () {
      final only32 = parseAppRelease(
        _releaseJson(
          assets: [
            {
              'name': 'pomelo-android-armeabi-v7a.apk',
              'browser_download_url': 'https://example.com/32.apk',
            },
          ],
        ),
      );
      expect(
        only32.downloadUrlFor(UpdatePlatform.android),
        'https://example.com/32.apk',
      );
    });
  });
}
