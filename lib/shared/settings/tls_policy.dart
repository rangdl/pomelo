import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../media/media_contract.dart';
import 'settings_store.dart';

/// 对证书校验异常的 CDN 如何处理。
///
/// 背景：部分音源/图床的 CDN 证书与域名不匹配（自签、证书过期、或压根没配
/// 泛域名），严格校验下会直接 `CERTIFICATE_VERIFY_FAILED`，表现为封面全空、
/// 个别音源播不了。是否放宽是**安全取舍**，所以交给用户决定而不是宿主写死。
enum TlsPolicy {
  /// 严格校验（默认）。证书不对就失败，最安全。
  strict('strict', '严格校验', '证书异常时直接失败（最安全）'),

  /// 仅放宽证书错误：连接仍加密，但不校验证书链。
  ///
  /// 适用于「明知这个 CDN 证书有问题，但要能用」的情况。仍加密传输，
  /// 但无法防御中间人，不比明文更差多少。
  insecure('insecure', '允许证书异常', '仍加密连接，但不校验证书（可防御不了中间人）');

  const TlsPolicy(this.key, this.label, this.description);

  final String key;
  final String label;
  final String description;

  bool get allowInvalidCertificate => this == TlsPolicy.insecure;

  static TlsPolicy fromKey(String? key) => TlsPolicy.values.firstWhere(
    (p) => p.key == key,
    orElse: () => TlsPolicy.strict,
  );
}

/// 启动时由 main() 注入已保存的策略。
final tlsPolicyInitializerProvider = Provider<TlsPolicy>(
  (ref) => TlsPolicy.strict,
);

class TlsPolicyNotifier extends Notifier<TlsPolicy> {
  @override
  TlsPolicy build() => ref.watch(tlsPolicyInitializerProvider);

  /// 恢复默认值并清掉持久化键（一键还原用）。
  ///
  /// 与 [set] 的区别：这里**删除**磁盘上的键，而不是写入默认值——
  /// 配置文件里不出现这个键，等价于用户从未改过它。
  Future<void> resetToDefault() async {
    state = TlsPolicy.strict;
    await ref.read(settingsStoreProvider).removeKeys(['tlsPolicy']);
  }

  Future<void> set(TlsPolicy policy) async {
    if (policy == state) return;
    state = policy;
    // 立刻生效：代理后续新建的 HttpClient 就按新策略走。
    mediaRuntimeHooks?.applyTlsPolicy(
      allowInvalidCertificate: policy.allowInvalidCertificate,
    );
    await ref.read(settingsStoreProvider).patch({'tlsPolicy': policy.key});
  }
}

final tlsPolicyProvider = NotifierProvider<TlsPolicyNotifier, TlsPolicy>(
  TlsPolicyNotifier.new,
);

/// 从设置里还原 TLS 策略。
TlsPolicy tlsPolicyFromStore(SettingsStore store) =>
    TlsPolicy.fromKey(store.read<String>('tlsPolicy'));
