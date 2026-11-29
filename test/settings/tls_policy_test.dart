import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/settings/tls_policy.dart';

void main() {
  group('TlsPolicy', () {
    test('默认严格校验，不放过非法证书', () {
      expect(TlsPolicy.strict.allowInvalidCertificate, isFalse);
    });

    test('放宽策略才允许非法证书', () {
      expect(TlsPolicy.insecure.allowInvalidCertificate, isTrue);
    });

    test('fromKey 往返', () {
      for (final policy in TlsPolicy.values) {
        expect(TlsPolicy.fromKey(policy.key), policy);
      }
    });

    test('未知/空值回退严格校验（安全默认）', () {
      expect(TlsPolicy.fromKey(null), TlsPolicy.strict);
      expect(TlsPolicy.fromKey(''), TlsPolicy.strict);
      expect(TlsPolicy.fromKey('nonsense'), TlsPolicy.strict);
    });

    test('每个策略都有非空文案，设置页不会显示空白', () {
      for (final policy in TlsPolicy.values) {
        expect(policy.label.trim(), isNotEmpty);
        expect(policy.description.trim(), isNotEmpty);
      }
    });
  });
}
