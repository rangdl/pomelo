import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../data/app_update_repository.dart';
import '../domain/app_release.dart';

/// 当前应用包信息（版本号、构建号）。启动后只读一次，多处共享。
final packageInfoProvider = FutureProvider<PackageInfo>((ref) async {
  return PackageInfo.fromPlatform();
});

/// 检查更新的数据源。测试里可覆写成指向本地 mock 服务器的实例。
final appUpdateRepositoryProvider = Provider<AppUpdateRepository>(
  (ref) => AppUpdateRepository(),
);

/// 一次检查更新的结果状态。
enum UpdateCheckStatus { idle, checking, upToDate, available, failed }

class UpdateCheckState {
  const UpdateCheckState({
    this.status = UpdateCheckStatus.idle,
    this.release,
    this.installedVersion,
    this.errorMessage,
  });

  final UpdateCheckStatus status;

  /// 仅 [UpdateCheckStatus.available] 时有值。
  final AppRelease? release;

  /// 已安装版本号（读到之后一直保留，方便界面展示「当前 → 新版本」）。
  final String? installedVersion;

  /// 仅 [UpdateCheckStatus.failed] 时有值，已是对用户友好的中文文案。
  final String? errorMessage;

  bool get isChecking => status == UpdateCheckStatus.checking;
}

final appUpdateControllerProvider =
    NotifierProvider<AppUpdateController, UpdateCheckState>(
      AppUpdateController.new,
    );

/// 应用内检查更新：取当前版本 → 拉最新 Release → 用版本比较决定是否提示。
class AppUpdateController extends Notifier<UpdateCheckState> {
  @override
  UpdateCheckState build() => const UpdateCheckState();

  /// 执行一次检查并更新状态。
  ///
  /// 检查进行中重复调用直接返回当前状态，避免连点发出多路请求。
  Future<UpdateCheckState> check() async {
    if (state.isChecking) return state;
    final installedBefore = state.installedVersion;
    state = UpdateCheckState(
      status: UpdateCheckStatus.checking,
      installedVersion: installedBefore,
      release: state.release,
    );

    String? installed;
    try {
      final info = await ref.read(packageInfoProvider.future);
      installed = info.version;
      final release = await ref
          .read(appUpdateRepositoryProvider)
          .fetchLatestRelease();
      if (!ref.mounted) return state;
      if (release.isNewerThan(installed)) {
        state = UpdateCheckState(
          status: UpdateCheckStatus.available,
          release: release,
          installedVersion: installed,
        );
      } else {
        state = UpdateCheckState(
          status: UpdateCheckStatus.upToDate,
          installedVersion: installed,
        );
      }
    } on UpdateCheckException catch (e) {
      if (!ref.mounted) return state;
      state = UpdateCheckState(
        status: UpdateCheckStatus.failed,
        errorMessage: e.message,
        installedVersion: installed ?? installedBefore,
      );
    } catch (_) {
      // 兜底：版本号读取失败或未预期异常也不能让界面崩，给一句可读提示。
      if (!ref.mounted) return state;
      state = UpdateCheckState(
        status: UpdateCheckStatus.failed,
        errorMessage: '检查更新失败，请稍后重试',
        installedVersion: installed ?? installedBefore,
      );
    }
    return state;
  }
}
