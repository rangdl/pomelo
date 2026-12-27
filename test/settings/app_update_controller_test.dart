import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pomelo/features/settings/application/app_update_controller.dart';
import 'package:pomelo/features/settings/data/app_update_repository.dart';
import 'package:pomelo/features/settings/domain/app_release.dart';

/// 可控的假仓库：不联网，按用例返回结果或抛错。
class _FakeUpdateRepository implements AppUpdateRepository {
  _FakeUpdateRepository(this._fetch);

  final Future<AppRelease> Function() _fetch;
  int calls = 0;

  @override
  Future<AppRelease> fetchLatestRelease() {
    calls++;
    return _fetch();
  }

  @override
  Uri get latestReleaseUri => Uri.parse('https://example.invalid/latest');

  @override
  Duration get connectTimeout => Duration.zero;

  @override
  Duration get readTimeout => Duration.zero;
}

AppRelease _release(String version) => AppRelease(
  tagName: 'v$version',
  version: version,
  pageUrl: 'https://example.com/releases/v$version',
  notes: '更新说明',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'pomelo',
      packageName: 'io.github.rangdl.pomelo',
      version: '0.16.1',
      buildNumber: '65',
      buildSignature: '',
    );
  });

  ProviderContainer containerWith(AppUpdateRepository repo) {
    final container = ProviderContainer(
      overrides: [appUpdateRepositoryProvider.overrideWithValue(repo)],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('远端版本更新时进入 available 并带版本号与说明', () async {
    final repo = _FakeUpdateRepository(() async => _release('0.17.0'));
    final container = containerWith(repo);

    final state = await container
        .read(appUpdateControllerProvider.notifier)
        .check();

    expect(state.status, UpdateCheckStatus.available);
    expect(state.release?.version, '0.17.0');
    expect(state.release?.notes, '更新说明');
    expect(state.installedVersion, '0.16.1');
    expect(state.errorMessage, isNull);
  });

  test('远端版本相同或更低时进入 upToDate', () async {
    for (final version in ['0.16.1', '0.15.0']) {
      final repo = _FakeUpdateRepository(() async => _release(version));
      final container = containerWith(repo);

      final state = await container
          .read(appUpdateControllerProvider.notifier)
          .check();

      expect(state.status, UpdateCheckStatus.upToDate, reason: version);
      expect(state.release, isNull);
      expect(state.installedVersion, '0.16.1');
    }
  });

  test('仓库抛出 UpdateCheckException 时进入 failed 并透传友好文案', () async {
    final repo = _FakeUpdateRepository(
      () async => throw const UpdateCheckException('无法连接更新服务器，请检查网络后重试'),
    );
    final container = containerWith(repo);

    final state = await container
        .read(appUpdateControllerProvider.notifier)
        .check();

    expect(state.status, UpdateCheckStatus.failed);
    expect(state.errorMessage, '无法连接更新服务器，请检查网络后重试');
  });

  test('未预期异常也收敛成可读提示，不把异常抛给界面', () async {
    final repo = _FakeUpdateRepository(() async => throw StateError('boom'));
    final container = containerWith(repo);

    final state = await container
        .read(appUpdateControllerProvider.notifier)
        .check();

    expect(state.status, UpdateCheckStatus.failed);
    expect(state.errorMessage, '检查更新失败，请稍后重试');
  });

  test('检查进行中重复调用不会重复请求', () async {
    final completer = Completer<AppRelease>();
    final repo = _FakeUpdateRepository(() => completer.future);
    final container = containerWith(repo);
    final controller = container.read(appUpdateControllerProvider.notifier);

    final first = controller.check();
    // 让第一次 check 进入 checking 状态并发出请求。
    await Future<void>.delayed(Duration.zero);
    expect(
      container.read(appUpdateControllerProvider).status,
      UpdateCheckStatus.checking,
    );

    final second = await controller.check();
    expect(second.status, UpdateCheckStatus.checking);
    expect(repo.calls, 1);

    completer.complete(_release('0.17.0'));
    final firstState = await first;
    expect(firstState.status, UpdateCheckStatus.available);
  });
}
