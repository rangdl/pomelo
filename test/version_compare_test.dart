import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/version_compare.dart';

void main() {
  test('逐段数字比较，不是字符串比较', () {
    expect(compareVersions('1.10.0', '1.9.9'), greaterThan(0));
    expect(compareVersions('2.0', '2.0.0'), 0);
    expect(compareVersions('1.0.1', '1.1.0'), lessThan(0));
  });

  test('只有严格更新的版本才算更新', () {
    expect(isNewerVersion('1.0.1', '1.0.0'), isTrue);
    expect(isNewerVersion('1.0.0', '1.0.0'), isFalse);
    expect(isNewerVersion('0.9.9', '1.0.0'), isFalse);
  });
}
